"""Shared, dependency-free MCP catalog and device adapter (Python 3.9+)."""
import base64
import hashlib
import math
import re
import threading
import time

COORD = {"type": "number", "minimum": 0, "maximum": 1}
DURATION = {"type": "integer", "minimum": 40, "maximum": 5000, "default": 400}
OBSERVATION = {"type": "string", "pattern": "^[0-9a-f]{16}$"}
OBSERVATION_WAIT = {"type": "integer", "minimum": 1, "maximum": 2000,
                    "description": "Requires observation. Allow time for the entire observed frame to match exactly before input."}
INPUT_OPS = {"tap", "double_tap", "long_press", "swipe", "insert_text", "type_text"}


def tool(name, description, properties=None, required=None, read=True):
    properties = dict(properties or {})
    if name in INPUT_OPS:
        properties["observation"] = OBSERVATION
    return {"name": name, "description": description,
            "inputSchema": {"type": "object", "properties": properties,
                            "required": required or [], "additionalProperties": False},
            "annotations": {"readOnlyHint": read,
                            "destructiveHint": not read and name != "disconnect",
                            "idempotentHint": read or name == "disconnect",
                            "openWorldHint": not read and name != "disconnect"}}


TOOLS = [
    tool("get_device_info", "Read actual model, iOS, lock state and input readiness."),
    tool("get_screen_frame", "View a current JPEG screen image and get its observation token for input."),
    tool("get_orientation", "Read natural-portrait capture dimensions and orientation."),
    tool("get_connection_status", "Read this adapter's status without connecting to the phone."),
    tool("get_performance_stats", "Read capture, JPEG encoding and thermal telemetry."),
    tool("tap", "Tap a point in the latest image. With a fresh observation, use wait_for_observation_ms (up to 2000) for brief screen animation. Inspect the resulting screen.",
         {"x": COORD, "y": COORD, "wait_for_observation_ms": OBSERVATION_WAIT}, ["x", "y"], False),
    tool("double_tap", "Double tap an observed point, then inspect a fresh image.",
         {"x": COORD, "y": COORD}, ["x", "y"], False),
    tool("long_press", "Hold an observed point, then release and inspect a fresh image.",
         {"x": COORD, "y": COORD, "duration_ms": dict(DURATION, default=600)}, ["x", "y"], False),
    tool("swipe", "Swipe in normalized natural-portrait coordinates. With a fresh observation, use wait_for_observation_ms (up to 2000) for brief screen animation. Inspect the resulting screen.",
         {"x": COORD, "y": COORD, "to_x": COORD, "to_y": COORD, "duration_ms": DURATION,
          "wait_for_observation_ms": OBSERVATION_WAIT},
         ["x", "y", "to_x", "to_y"], False),
    tool("insert_text", "Insert literal Unicode into the observed focused field, bypassing IME composition. Prefer for ordinary text, Chinese and emoji. At most 1024 UTF-16 units. Does not press Return or require keyboard mode. Never replay an ambiguous result.",
         {"text": {"type": "string", "maxLength": 1024}}, ["text"], False),
    tool("type_text", "Legacy US-layout ASCII key simulation, affected by the active IME. Prefer insert_text for literal text.",
         {"text": {"type": "string", "maxLength": 1024}}, ["text"], False),
    tool("press_home", "Press Home, then inspect the resulting screen.", read=False),
    tool("launch_app", "Open a confirmed installed bundle ID and verify that it reaches the foreground. Inspect the screen before retrying after an error.",
         {"bundle_id": {"type": "string", "minLength": 1, "maxLength": 255}}, ["bundle_id"], False),
    tool("disconnect", "Release this adapter's device session.", read=False),
]
CATALOG = {entry["name"]: entry for entry in TOOLS}


def screen_image(value, *, decode=False):
    if not isinstance(value, dict) or value.get("mime") != "image/jpeg":
        raise ValueError("unexpected image response")
    encoded = value.get("base64")
    if not isinstance(encoded, str) or len(encoded) > 2000000:
        raise ValueError("screen image exceeds response limit")
    raw = base64.b64decode(encoded, validate=True)
    return raw if decode else encoded


def validate(name, arguments):
    if not isinstance(name, str) or name not in CATALOG:
        raise ValueError("unknown tool")
    schema = CATALOG[name]["inputSchema"]
    if not isinstance(arguments, dict):
        raise ValueError("arguments must be an object")
    if set(arguments) - set(schema["properties"]):
        raise ValueError("unknown tool argument")
    if set(schema["required"]) - set(arguments):
        raise ValueError("missing tool argument")
    if "wait_for_observation_ms" in arguments and "observation" not in arguments:
        raise ValueError("wait_for_observation_ms requires observation")
    result = dict(arguments)
    for key, spec in schema["properties"].items():
        if key not in result:
            if "default" in spec:
                result[key] = spec["default"]
            continue
        value = result[key]
        kind = spec["type"]
        if kind in ("number", "integer"):
            if type(value) not in (int, float) or (kind == "integer" and type(value) is not int):
                raise ValueError(key + " must be a " + kind)
            if not math.isfinite(value) or not spec["minimum"] <= value <= spec["maximum"]:
                raise ValueError(key + " is outside its allowed range")
        elif kind == "string":
            if not isinstance(value, str) or not spec.get("minLength", 0) <= len(value) <= spec.get("maxLength", len(value)):
                raise ValueError(key + " must be a bounded string")
            if "pattern" in spec and not re.fullmatch(spec["pattern"], value):
                raise ValueError(key + " does not match its required pattern")
            if name == "type_text" and not value.isascii():
                raise ValueError("type_text supports US-layout ASCII only")
            try:
                units = len(value.encode("utf-16-le")) // 2
            except UnicodeError as exc:
                raise ValueError("text must contain valid Unicode") from exc
            if name == "insert_text" and units > 1024:
                raise ValueError("text exceeds 1024 UTF-16 code units")
    return result


class DeviceAdapter:
    def __init__(self, config, control=False, factory=None):
        self.config, self.control, self.factory = config, control, factory
        self.client = None
        self.observation = None
        self._last_frame = None
        self.lock = threading.RLock()

    def close(self):
        with self.lock:
            client, self.client = self.client, None
            self.observation = None
            self._last_frame = None
            if client is not None:
                client.close()

    def request(self, name, **arguments):
        return self.call(name, arguments)

    def _device_checks_observation(self):
        info = getattr(self.client, "device", None)
        return isinstance(info, dict) and info.get("observation_supported") is True

    def call(self, name, arguments):
        arguments = validate(name, arguments)
        with self.lock:
            if name == "disconnect":
                self.close()
                return {"connected": False}
            if name == "get_connection_status":
                return {"connected": self.client is not None and not getattr(self.client, "error", None),
                        "device": getattr(self.client, "device", None), "input_requested": self.control}
            if not CATALOG[name]["annotations"]["readOnlyHint"] and not self.control:
                raise ValueError("input disabled; this adapter requires --control")
            if getattr(self.client, "error", None):
                self.close()
            if "wait_for_observation_ms" in arguments:
                device = getattr(self.client, "device", None)
                if not isinstance(device, dict) or device.get("observation_wait_supported") is not True:
                    raise ValueError("observation wait requires a current screenshot from a supported device")
            if name in INPUT_OPS and "observation" in arguments and not self._device_checks_observation():
                expected = arguments.pop("observation")
                if self.observation is None or expected != self.observation["hash"]:
                    raise ValueError("stale observation: capture a new frame")
            if self.client is None:
                factory = self.factory
                if factory is None:
                    from .client import BridgeClient
                    factory = BridgeClient
                self.client = factory(self.config, control=self.control, timeout=20)
                try:
                    self.client.connect()
                except BaseException:
                    self.close()
                    raise
            cached = self._last_frame if name == "get_screen_frame" else None
            if cached is not None:
                arguments["known_observation"] = cached["observation"]
            try:
                result = self.client.request(name, **arguments)
            except Exception:
                if getattr(self.client, "error", None):
                    self.close()
                raise  # Never replay a failed or ambiguous input operation.
            if name == "get_screen_frame":
                if isinstance(result, dict) and result.get("unchanged") is True:
                    if cached is None or result.get("observation") != cached["observation"]:
                        raise ValueError("invalid unchanged screen response")
                    return dict(cached)
                raw = screen_image(result, decode=True)
                if self._device_checks_observation():
                    token = result.get("observation")
                    if not isinstance(token, str) or not re.fullmatch(OBSERVATION["pattern"], token):
                        raise ValueError("invalid device observation")
                    if self.client.device.get("snapshot_revalidation") is True:
                        self._last_frame = dict(result)
                else:
                    digest = hashlib.sha256(raw).hexdigest()[:16]
                    self.observation = {"hash": digest, "at": time.monotonic()}
                    result = dict(result, observation=digest)
            return result

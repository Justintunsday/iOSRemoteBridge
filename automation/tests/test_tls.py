"""Real loopback TLS test. Simulates the protocol, not iOS private APIs."""
import json
import socket
import ssl
import subprocess
import tempfile
import threading
from concurrent.futures import ThreadPoolExecutor
import unittest
from pathlib import Path
from unittest.mock import patch
from automation import BridgeClient, BridgeError
from automation import protocol as p
from automation.client import MOBILE_USE_SERVICE, _jpeg_response
from automation.opencode import configuration
from tools.provision import provision

class TLSTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.folder = Path(cls.temp.name) / "pairing"
        cls.pin = provision("127.0.0.1", cls.folder)

    @classmethod
    def tearDownClass(cls): cls.temp.cleanup()

    def server(self, *, mobile_use_folder=None, drop_handshake=False, binary_snapshot=False):
        listener = socket.socket()
        listener.bind(("127.0.0.1", 0)); listener.listen(1); listener.settimeout(5)
        self.addCleanup(listener.close)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        folder = mobile_use_folder or self.folder
        context.load_cert_chain(folder / "server.crt", folder / "server.key")
        config = json.loads((folder / "client-config.json").read_text())
        if not mobile_use_folder:
            config.pop("service")
        config["port"] = listener.getsockname()[1]
        observed = {"auth": False, "error": None, "credit": threading.Event(),
                    "ping": threading.Event(), "deferred": threading.Event(), "credits": []}
        def handle():
            try:
                if drop_handshake:
                    dropped, _ = listener.accept()
                    with dropped:
                        dropped.settimeout(5)
                        dropped.recv(4096)
                raw, _ = listener.accept()
                with context.wrap_socket(raw, server_side=True) as sock:
                    sock.settimeout(5)
                    h = p.unpack(p.recv_exact(sock, 24)); auth = json.loads(p.recv_exact(sock, h.length))
                    observed["auth"] = True
                    observed["video_window"] = auth.get("video_window", 1)
                    if h.kind != p.AUTH or auth["token"] != config["token"]: return
                    def send(kind, seq, payload, pts=0, flags=0):
                        body = json.dumps(payload).encode() if isinstance(payload, dict) else payload
                        packet = p.Header(kind, flags, len(body), seq, pts).pack() + body
                        # Split both the header and payload across writes.
                        for i in range(0, len(packet), 7): sock.sendall(packet[i:i+7])
                    send(p.RESPONSE, 1, {"event": "authenticated"})
                    device = {"model": "SIMULATOR"}
                    if mobile_use_folder:
                        device["service"] = MOBILE_USE_SERVICE
                    if binary_snapshot:
                        device["binary_snapshot"] = True
                    send(p.RESPONSE, 2, {"event": "authorized", "device": device})
                    seq = 2
                    if not mobile_use_folder:
                        for offset in range(observed["video_window"]):
                            seq += 1; send(p.VIDEO, seq, b"\0\0\0\1fake-frame", 12345+offset)
                    while True:
                        h = p.unpack(p.recv_exact(sock, 24)); data = p.recv_exact(sock, h.length)
                        if h.kind == p.CREDIT:
                            observed["credits"].append(h.pts_us)
                            if len(observed["credits"]) == observed["video_window"]: observed["credit"].set()
                        elif h.kind == p.PING:
                            observed["ping"].set()
                            seq += 1; send(p.PONG, seq, data, h.pts_us)
                        elif h.kind == p.CONTROL:
                            request = json.loads(data)
                            if request["op"] == "defer": observed["deferred"].set(); continue
                            seq += 1
                            if request["op"] == "bad_sequence":
                                send(p.RESPONSE, seq+1, {"id": request["id"], "ok": True, "result": {}})
                            elif request["op"] == "reject":
                                send(p.RESPONSE, seq, {"id": request["id"], "ok": False, "error": "owner declined"})
                            elif request["op"] == "get_screen_frame" and mobile_use_folder:
                                result = {"mime": "image/jpeg"}
                                reply = {"id": request["id"], "op": request["op"], "ok": True, "result": result}
                                if binary_snapshot and request.get("jpeg_binary") is True:
                                    metadata = json.dumps(reply).encode()
                                    observed["binary_received"] = True
                                    send(p.RESPONSE, seq, len(metadata).to_bytes(4, "big") + metadata + b"\xff\xd8\xff\xd9",
                                         flags=p.BINARY_JPEG)
                                else:
                                    result["base64"] = "/9j/2Q=="
                                    send(p.RESPONSE, seq, reply)
                            else:
                                send(p.RESPONSE, seq, {"id": request["id"], "ok": True, "result": {"echo": request["op"]}})
            except (OSError, EOFError, ValueError) as exc: observed["error"] = type(exc).__name__
        thread = threading.Thread(target=handle, daemon=True); thread.start()
        self.addCleanup(lambda: thread.join(timeout=3))
        return config, observed

    def test_authenticated_fragmented_video_rpc_and_rejection(self):
        config, observed = self.server()
        with BridgeClient(config, timeout=5) as client:
            self.assertEqual(client.device["model"], "SIMULATOR")
            self.assertEqual(client.request("get_device_info"), {"echo": "get_device_info"})
            self.assertTrue(observed["auth"])
            self.assertTrue(observed["credit"].wait(2))
            self.assertEqual(observed["video_window"], 3)
            self.assertEqual(observed["credits"], [12345, 12346, 12347])
            with self.assertRaisesRegex(BridgeError, "owner declined"): client.request("reject")

    def test_legacy_single_frame_window(self):
        config, observed = self.server()
        with BridgeClient(config, timeout=5, video_window=1) as client:
            self.assertEqual(client.request("get_device_info"), {"echo": "get_device_info"})
            self.assertTrue(observed["credit"].wait(2))
            self.assertEqual(observed["credits"], [12345])

    def test_invalid_frame_window_rejected_before_network(self):
        config = json.loads((self.folder / "client-config.json").read_text())
        for value in (0, 4, True, 1.5, "2"):
            with self.assertRaisesRegex(ValueError, "video_window"):
                BridgeClient(config, video_window=value)

    def test_wrong_pin_sends_no_token(self):
        config, observed = self.server(); config["certificate_sha256"] = "0"*64
        with self.assertRaisesRegex(BridgeError, "pin mismatch"):
            BridgeClient(config, timeout=3).connect()
        self.assertFalse(observed["auth"])

    def test_retries_only_a_dropped_tls_handshake(self):
        config, observed = self.server(drop_handshake=True)
        with BridgeClient(config, timeout=5) as client:
            self.assertTrue(observed["auth"])
            self.assertEqual(client.request("get_device_info"), {"echo": "get_device_info"})

    def test_opencode_snapshot_disconnect_keeps_viewer_session(self):
        viewer, viewer_status = self.server()
        folder = Path(self.temp.name) / "mobile-use"
        provision("127.0.0.1", folder)
        mobile_use, mobile_status = self.server(mobile_use_folder=folder)
        self.assertNotEqual(viewer["certificate_sha256"], mobile_use["certificate_sha256"])
        self.assertNotEqual(viewer["token"], mobile_use["token"])
        pairing = folder / "client-config.json"
        pairing.write_text(json.dumps(mobile_use), encoding="utf-8")
        server = configuration(pairing)["mcp"]["servers"]["iosremote"]
        messages = [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-11-25"}},
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "get_screen_frame"}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "disconnect"}},
        ]
        with BridgeClient(viewer, timeout=5) as main:
            self.assertTrue(viewer_status["credit"].wait(2))
            process = subprocess.run(server["command"], cwd=server["cwd"], text=True, capture_output=True,
                                     input="\n".join(json.dumps(message) for message in messages) + "\n", timeout=10)
            self.assertEqual(process.returncode, 0, process.stderr)
            responses = [json.loads(line) for line in process.stdout.splitlines()]
            image, observation = responses[1]["result"]["content"]
            self.assertEqual(image, {"type": "image", "mimeType": "image/jpeg", "data": "/9j/2Q=="})
            self.assertEqual(observation["type"], "text")
            self.assertEqual(json.loads(observation["text"]), {"observation": "32461d5bd1773012"})
            self.assertFalse(responses[2]["result"]["isError"])
            self.assertTrue(mobile_status["auth"])
            self.assertEqual(mobile_status["credits"], [])
            self.assertEqual(main.request("get_device_info"), {"echo": "get_device_info"})

    def test_opencode_rejects_main_pairing_before_network(self):
        config = json.loads((self.folder / "client-config.json").read_text())
        config.pop("service")
        with patch("socket.create_connection") as connect:
            for invalid in (config, dict(config, service=MOBILE_USE_SERVICE, port=7443)):
                with self.assertRaisesRegex(ValueError, "requires its own pairing"):
                    BridgeClient(invalid, mobile_use=True).connect()
            connect.assert_not_called()

    def test_binary_snapshot_and_legacy_request_have_identical_results(self):
        folder = Path(self.temp.name) / "binary-snapshot"
        provision("127.0.0.1", folder)
        config, observed = self.server(mobile_use_folder=folder, binary_snapshot=True)
        with BridgeClient(config, mobile_use=True, timeout=5) as client:
            self.assertEqual(client.request("get_screen_frame"), {"mime": "image/jpeg", "base64": "/9j/2Q=="})
            self.assertTrue(observed["binary_received"])
            self.assertEqual(client.request("get_screen_frame", jpeg_binary=False),
                             {"mime": "image/jpeg", "base64": "/9j/2Q=="})

    def test_binary_screenshot_requires_bounded_metadata_and_jpeg_markers(self):
        reply = {"id": 1, "op": "get_screen_frame", "ok": True, "result": {"mime": "image/jpeg"}}
        metadata = json.dumps(reply).encode()
        prefix = len(metadata).to_bytes(4, "big")
        for payload in (b"", b"\xff" * 8, prefix + metadata + b"bad!", prefix + metadata + b"\xff\xd8\xff"):
            with self.assertRaises(BridgeError):
                _jpeg_response(payload)

    def test_out_of_order_response_fails_pending_rpc(self):
        config, _ = self.server()
        with BridgeClient(config, timeout=5) as client:
            with self.assertRaisesRegex(BridgeError, "sequence mismatch"): client.request("bad_sequence")

    def test_missing_pin_is_rejected_before_network(self):
        with self.assertRaises(ValueError): BridgeClient({"host": "127.0.0.1", "token": "1"*64})

    def test_concurrent_rpcs_and_heartbeat_share_one_tls_io_thread(self):
        config, observed = self.server()
        with BridgeClient(config, timeout=5) as client, ThreadPoolExecutor(max_workers=4) as workers:
            results = list(workers.map(lambda _: client.request("get_device_info"), range(100)))
            self.assertTrue(all(result == {"echo": "get_device_info"} for result in results))
            self.assertTrue(observed["credit"].wait(2))
            self.assertTrue(observed["ping"].wait(3))

    def test_close_cancels_a_pending_operation_without_replay(self):
        config, observed = self.server()
        with BridgeClient(config, timeout=5) as client, ThreadPoolExecutor(max_workers=1) as workers:
            pending = workers.submit(client.request, "defer")
            self.assertTrue(observed["deferred"].wait(2))
            client.close()
            with self.assertRaisesRegex(BridgeError, "connection closed"): pending.result(timeout=2)

    def test_provision_loopback_tls_flags_are_opt_in(self):
        default_dir = Path(self.temp.name) / "prov-default"
        provision("192.168.1.50", default_dir)
        default_cfg = json.loads((default_dir / "device-config.json").read_text())
        self.assertNotIn("allow_loopback_tls", default_cfg)
        self.assertNotIn("loopback_only", default_cfg)

        loopback_dir = Path(self.temp.name) / "prov-loopback"
        provision("127.0.0.1", loopback_dir, allow_loopback_tls=True)
        loopback_cfg = json.loads((loopback_dir / "device-config.json").read_text())
        self.assertIs(loopback_cfg["allow_loopback_tls"], True)
        self.assertNotIn("loopback_only", loopback_cfg)

        only_dir = Path(self.temp.name) / "prov-loopback-only"
        provision("127.0.0.1", only_dir, loopback_only=True)
        only_cfg = json.loads((only_dir / "device-config.json").read_text())
        self.assertIs(only_cfg["allow_loopback_tls"], True)
        self.assertIs(only_cfg["loopback_only"], True)

    def test_vphone_verify_script_validates_binary_snapshot_and_guards(self):
        from scripts.vphone_verify_ios26 import verify_live

        class MockClient:
            def __init__(self, config, *, control=False, mobile_use=False, timeout=15):
                self.device = {
                    "service": MOBILE_USE_SERVICE,
                    "observation_supported": True,
                    "snapshot_revalidation": True,
                    "binary_snapshot": True,
                    "observation_wait_supported": True,
                    "input_supported": True,
                    "direct_text_supported": True,
                    "launch_app_supported": True,
                    "lock_detection_supported": True,
                    "frontmost_detection_supported": True,
                    "frontmostBundleID": "com.apple.springboard",
                    "ios": "26.6.2",
                    "ios_build": "23G90",
                    "orientation": "natural_portrait",
                    "rotation": 0,
                }
                self.obs = "00000000000000ab"

            def __enter__(self): return self
            def __exit__(self, *args): pass

            def request(self, op, **params):
                if op == "get_device_info":
                    return dict(self.device)
                if op == "get_screen_frame":
                    if params.get("known_observation") == self.obs:
                        return {"unchanged": True, "observation": self.obs}
                    return {
                        "mime": "image/jpeg",
                        "width": 1179,
                        "height": 2556,
                        "orientation": "natural_portrait",
                        "rotation": 0,
                        "observation": self.obs,
                        "base64": "/9j/2Q==",
                    }
                if op == "insert_text":
                    text = params["text"]
                    if len(text.encode("utf-16-le")) // 2 > 1024:
                        raise BridgeError("insert_text requires valid Unicode (maximum 1024 UTF-16 code units)")
                    if "observation" in params and params["observation"] != self.obs:
                        raise BridgeError("stale_observation")
                    return {"state": "no_op" if not text else "submitted", "utf16_units": len(text.encode("utf-16-le")) // 2}
                raise BridgeError(f"unexpected op {op}")

        checks, degraded = verify_live({}, control=True, client_factory=MockClient)
        self.assertFalse(degraded)
        self.assertTrue(checks["tls_auth_and_device_info"]["passed"])
        self.assertTrue(checks["binary_snapshot"]["passed"])
        self.assertTrue(checks["stale_observation_guard"]["passed"])
        self.assertTrue(checks["valid_observation_noop_guard"]["passed"])
        self.assertTrue(checks["insert_text_boundary_reject"]["passed"])


if __name__ == "__main__": unittest.main()


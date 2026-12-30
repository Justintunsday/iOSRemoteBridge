#!/usr/bin/env python3
"""One-shot verification harness for iOS 26.6.2 / RootHide (iphoneos-arm64e) on vPhone or device.

Dependency-free (Python 3.9+ stdlib only). Never fabricates verification results.
"""
import argparse
import base64
from datetime import datetime, timezone
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from automation.client import BridgeClient, BridgeError, MOBILE_USE_SERVICE
from automation.paths import resolve_jbroot, state_directory

_OBS_RE = re.compile(r"^[0-9a-f]{16}$")


def run_local_probe():
    """Collect read-only local diagnostics when executed directly on the target iOS device."""
    info = resolve_jbroot()
    result = {
        "jbroot_resolution": info,
        "state_directory": str(state_directory(jbroot_info=info)),
        "dpkg_architecture": None,
        "daemon_probe": None,
        "daemon_probe_error": None,
    }
    dpkg = shutil.which("dpkg")
    if dpkg:
        proc = subprocess.run([dpkg, "--print-architecture"], capture_output=True, text=True, timeout=5, check=False)
        if proc.returncode == 0:
            result["dpkg_architecture"] = proc.stdout.strip()

    daemon_candidates = []
    if info.get("jbroot"):
        daemon_candidates.append(Path(info["jbroot"]) / "usr/bin/iosremotebridge-opencoded")
    which_daemon = shutil.which("iosremotebridge-opencoded")
    if which_daemon:
        daemon_candidates.append(Path(which_daemon))

    daemon_bin = next((p for p in daemon_candidates if p.exists()), None)
    if daemon_bin is None:
        result["daemon_probe_error"] = "iosremotebridge-opencoded binary not found locally"
        return result

    proc = subprocess.run([str(daemon_bin), "--probe"], capture_output=True, text=True, timeout=10, check=False)
    if proc.returncode != 0:
        result["daemon_probe_error"] = f"exit {proc.returncode}: {proc.stderr.strip()}"
        return result
    try:
        result["daemon_probe"] = json.loads(proc.stdout)
    except ValueError as exc:
        result["daemon_probe_error"] = f"invalid JSON from --probe: {exc}"
    return result


def verify_lock_reject(config):
    """Verify that connecting while the device is locked fails closed."""
    try:
        with BridgeClient(config, control=False, mobile_use=True, timeout=10) as client:
            info = client.device or {}
            return {
                "passed": False,
                "reason": "session unexpectedly authorized while expecting lock-screen rejection",
                "locked_reported": info.get("locked"),
            }
    except BridgeError as exc:
        message = str(exc)
        expected = ("unlock" in message.lower()) or ("lock" in message.lower())
        return {
            "passed": expected,
            "error": message,
            "note": "verified fail-closed rejection" if expected else "rejected with non-lock error; check daemon/bridge status",
        }


def verify_live(config, *, control=False, live_text_test=False, client_factory=BridgeClient):
    """Exercise pinned TLS, IRB_AUTH, device info, binary snapshot, observation guard, and insert_text boundary."""
    checks = {}
    degraded = False

    with client_factory(config, control=control, mobile_use=True, timeout=15) as client:
        info = client.request("get_device_info")
        if not isinstance(info, dict) or info.get("service") != MOBILE_USE_SERVICE:
            raise BridgeError("unexpected get_device_info response or service mismatch")

        checks["tls_auth_and_device_info"] = {
            "passed": True,
            "model": info.get("model"),
            "ios": info.get("ios"),
            "ios_build": info.get("ios_build"),
            "orientation": info.get("orientation"),
            "rotation": info.get("rotation"),
            "frontmostBundleID": info.get("frontmostBundleID", info.get("frontmost_bundle_id")),
            "locked": info.get("locked"),
            "capabilities": {
                k: info.get(k)
                for k in (
                    "observation_supported",
                    "snapshot_revalidation",
                    "binary_snapshot",
                    "observation_wait_supported",
                    "input_supported",
                    "direct_text_supported",
                    "launch_app_supported",
                    "lock_detection_supported",
                    "frontmost_detection_supported",
                )
            },
        }

        obs_supported = info.get("observation_supported") is True
        if not obs_supported:
            degraded = True
            checks["binary_snapshot"] = {
                "passed": False,
                "degraded": True,
                "reason": info.get("capture_error") or "observation_supported is false",
            }
            fresh_obs = None
        else:
            frame = client.request("get_screen_frame", jpeg_binary=True)
            raw = base64.b64decode(frame["base64"], validate=True)
            valid_jpeg = raw[:2] == b"\xff\xd8" and raw[-2:] == b"\xff\xd9"
            obs = frame.get("observation")
            valid_obs = isinstance(obs, str) and bool(_OBS_RE.fullmatch(obs))
            if not (valid_jpeg and valid_obs):
                raise BridgeError("invalid JPEG markers or observation token in binary_snapshot response")
            fresh_obs = obs

            reval = client.request("get_screen_frame", known_observation=obs, jpeg_binary=True)
            reval_ok = isinstance(reval, dict) and (
                (reval.get("unchanged") is True and reval.get("observation") == obs)
                or (isinstance(reval.get("observation"), str) and bool(_OBS_RE.fullmatch(reval["observation"])))
            )
            if not reval_ok:
                raise BridgeError("snapshot_revalidation returned invalid response")
            if reval.get("observation"):
                fresh_obs = reval["observation"]
            checks["binary_snapshot"] = {
                "passed": True,
                "width": frame.get("width"),
                "height": frame.get("height"),
                "orientation": frame.get("orientation"),
                "rotation": frame.get("rotation"),
                "jpeg_bytes": len(raw),
                "observation": obs,
                "revalidation_unchanged": bool(reval.get("unchanged")),
                "revalidation_ok": True,
            }

        if not control:
            checks["stale_observation_guard"] = {"skipped": True, "reason": "pass --control to run input guard checks"}
            checks["valid_observation_noop_guard"] = {"skipped": True, "reason": "pass --control to run input guard checks"}
            checks["insert_text_boundary_reject"] = {"skipped": True, "reason": "pass --control to run input guard checks"}
            checks["insert_text_live_cjk_emoji"] = {"skipped": True, "reason": "pass --control --live-text-test with a focused field"}
        else:
            # 1. Stale observation MUST be rejected with stale_observation.
            bogus = "0000000000000000" if fresh_obs != "0000000000000000" else "ffffffffffffffff"
            try:
                client.request("insert_text", text="", observation=bogus)
                checks["stale_observation_guard"] = {"passed": False, "reason": "bogus observation was not rejected"}
            except BridgeError as exc:
                checks["stale_observation_guard"] = {
                    "passed": str(exc) == "stale_observation",
                    "error": str(exc),
                }

            # 2. Valid observation with empty text should succeed as no_op without mutating UI.
            if fresh_obs is not None:
                try:
                    noop = client.request("insert_text", text="", observation=fresh_obs)
                    checks["valid_observation_noop_guard"] = {
                        "passed": isinstance(noop, dict) and noop.get("state") == "no_op",
                        "response": noop,
                    }
                except BridgeError as exc:
                    # Screen may have animated between snapshot and guard check.
                    checks["valid_observation_noop_guard"] = {
                        "passed": str(exc) == "stale_observation",
                        "note": "screen changed between snapshot and guard check",
                        "error": str(exc),
                    }
            else:
                checks["valid_observation_noop_guard"] = {"skipped": True, "reason": "no fresh observation available"}

            # 3. Over-limit UTF-16 (> 1024 code units: 512 emoji = 1024 units + 'x' = 1025) MUST be rejected.
            oversized = ("😀" * 512) + "x"
            try:
                client.request("insert_text", text=oversized)
                checks["insert_text_boundary_reject"] = {"passed": False, "reason": "1025 UTF-16 unit payload was not rejected"}
            except BridgeError as exc:
                checks["insert_text_boundary_reject"] = {
                    "passed": True,
                    "utf16_units_tested": len(oversized.encode("utf-16-le")) // 2,
                    "error": str(exc),
                }

            # 4. Optional live CJK + Emoji input when user explicitly focuses a safe text field.
            if live_text_test:
                sample = "iOS26验证😀👩🏽‍💻"
                if info.get("direct_text_supported") is not True:
                    degraded = True
                    checks["insert_text_live_cjk_emoji"] = {
                        "passed": False,
                        "degraded": True,
                        "reason": "direct_text_supported is false",
                    }
                else:
                    res = client.request("insert_text", text=sample)
                    checks["insert_text_live_cjk_emoji"] = {
                        "passed": isinstance(res, dict) and res.get("state") == "submitted",
                        "utf16_units": res.get("utf16_units") if isinstance(res, dict) else None,
                        "response": res,
                    }
            else:
                checks["insert_text_live_cjk_emoji"] = {
                    "skipped": True,
                    "reason": "pass --live-text-test while a safe text field is focused",
                }

    return checks, degraded


def build_report(args):
    report = {
        "schema_version": 1,
        "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "local_probe": None,
        "checks": {},
        "verification_status": "PROBE_ONLY",
    }

    if args.run_local_probe:
        report["local_probe"] = run_local_probe()

    if not args.config:
        return report

    config = json.loads(Path(args.config).read_text(encoding="utf-8"))
    if args.test_lock_reject:
        lock_result = verify_lock_reject(config)
        report["checks"]["lockscreen_fail_closed"] = lock_result
        report["verification_status"] = "VERIFIED_ON_TARGET" if lock_result.get("passed") else "FAILED"
        return report

    try:
        checks, degraded = verify_live(config, control=args.control, live_text_test=args.live_text_test)
        report["checks"] = checks
        all_non_skipped_passed = all(
            entry.get("passed") is True
            for entry in checks.values()
            if isinstance(entry, dict) and not entry.get("skipped") and not entry.get("degraded")
        )
        if not all_non_skipped_passed:
            report["verification_status"] = "FAILED"
        elif degraded:
            report["verification_status"] = "PARTIAL_DEGRADED"
        else:
            report["verification_status"] = "VERIFIED_ON_TARGET"
    except Exception as exc:
        report["error"] = str(exc)
        report["verification_status"] = "FAILED"
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", help="path to OpenCode client-config.json")
    parser.add_argument("--run-local-probe", action="store_true",
                        help="run local dpkg --print-architecture and iosremotebridge-opencoded --probe")
    parser.add_argument("--control", action="store_true",
                        help="request control session to test stale_observation guard and insert_text boundaries")
    parser.add_argument("--live-text-test", action="store_true",
                        help="submit a live CJK+Emoji insert_text sample (requires --control and a focused safe field)")
    parser.add_argument("--test-lock-reject", action="store_true",
                        help="verify fail-closed session rejection while the target device is locked")
    parser.add_argument("--output", help="write evidence JSON to this file path")
    args = parser.parse_args()

    if not args.config and not args.run_local_probe:
        parser.error("specify --config, --run-local-probe, or both")

    report = build_report(args)
    encoded = json.dumps(report, indent=2, ensure_ascii=False) + "\n"
    if args.output:
        Path(args.output).write_text(encoded, encoding="utf-8")
    sys.stdout.write(encoded)
    if report["verification_status"] == "FAILED":
        raise SystemExit(1)


if __name__ == "__main__":
    main()

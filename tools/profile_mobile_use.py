"""Profile the local 7444 RPC path. Run on the paired iPhone on a steady screen."""

import argparse
import json
import math
import statistics
import time

from automation import BridgeClient, BridgeError


def now_us():
    return time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW) // 1000


def call(client, name, **args):
    start = now_us()
    try:
        result = client.request(name, **args)
    except BridgeError as exc:
        if name != "insert_text" or str(exc) != "stale_observation":
            raise
        result = None
    return result, start, now_us()


def stages(profile, start, end):
    native_start, native_ready = profile["started_us"], profile["ready_us"]
    if not start <= native_start <= native_ready <= end:
        raise ValueError("profile and client must use the same device monotonic clock")
    parts = {key[:-3]: profile[key] for key in
             ("render_us", "lock_us", "pixels_us", "jpeg_us", "base64_us", "json_us")}
    parts["image"] = profile.get("image_us", profile.get("ci_us"))
    parts["capture_other"] = profile["capture_us"] - parts["render"]
    parts["native_other"] = native_ready - native_start - sum(parts.values())
    parts["request_transport"] = native_start - start
    parts["response_transport"] = end - native_ready
    parts["total"] = end - start
    return parts


def summary(records):
    return {
        key: {
            "mean_ms": round(statistics.mean(row[key] for row in records) / 1000, 3),
            "p50_ms": round(statistics.median(row[key] for row in records) / 1000, 3),
            "p95_ms": round(sorted(row[key] for row in records)[math.ceil(.95 * len(records)) - 1] / 1000, 3),
        }
        for key in records[0]
    }


def profile(client, samples, snapshot_args):
    groups = {name: [] for name in ("full", "unchanged", "changed", "guard_ok", "guard_stale")}
    versions = set()
    data_sizes = []
    for i in range(samples + 3):
        full, start, end = call(client, "get_screen_frame", **snapshot_args)
        full_stages = stages(client.request("get_performance_stats")["snapshot_profile"], start, end)
        checked, start, end = call(client, "get_screen_frame", known_observation=full["observation"], **snapshot_args)
        check_stages = stages(client.request("get_performance_stats")["snapshot_profile"], start, end)
        guard, start, end = call(client, "insert_text", text="", observation=checked["observation"])
        guard_stages = stages(client.request("get_performance_stats")["guard_profile"], start, end)
        if guard is not None and guard.get("state") != "no_op":
            raise RuntimeError("empty-text guard should generate no input")
        if i >= 3:
            groups["full"].append(full_stages)
            groups["unchanged" if checked.get("unchanged") else "changed"].append(check_stages)
            groups["guard_ok" if guard is not None else "guard_stale"].append(guard_stages)
            versions.add(full["observation"])
            data_sizes.append(len(full["base64"]))
    return {
        "distinct_full_versions": len(versions),
        "full_base64_chars_median": statistics.median(data_sizes),
        "groups": {name: {"samples": len(rows), **summary(rows)} for name, rows in groups.items() if rows},
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", required=True)
    parser.add_argument("--samples", type=int, default=32)
    parser.add_argument("--legacy-wire", action="store_true", help="request Base64 JSON from a binary-capable device")
    args = parser.parse_args()
    if args.samples < 1:
        parser.error("--samples must be positive")
    with BridgeClient(args.config, control=True, mobile_use=True, timeout=15) as client:
        args_for_snapshot = {"jpeg_binary": False} if args.legacy_wire else {}
        print(json.dumps(profile(client, args.samples, args_for_snapshot)), flush=True)


if __name__ == "__main__":
    main()

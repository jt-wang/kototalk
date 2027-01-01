#!/usr/bin/env python3
"""250ms multi-process + DMA-BUF memory sampler for KotoTalk Android benchmarks.

Emits `kotobench/1` `memory_250ms` JSON. Strict rule: unreadable counters are
serialized as JSON `null`, NEVER faked as `0`.

Usage:
  python3 scripts/mem_sampler.py --duration 10 --out mem.json
  python3 scripts/mem_sampler.py --serial <adb-serial> --duration 30
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import time
from typing import Any


TARGET_PATTERNS = {
    "kototalk": "dev.kototalk.app",
    "voice_service": "VoiceUserService",
    "local_asr": "com.google.android.as",
}


def adb_shell(cmd: str, serial: str | None = None, timeout: float = 3.0) -> str | None:
    args = ["adb"]
    if serial:
        args += ["-s", serial]
    args += ["shell", cmd]
    try:
        out = subprocess.check_output(args, stderr=subprocess.DEVNULL, timeout=timeout)
        return out.decode("utf-8", errors="replace")
    except Exception:
        return None


def parse_kb_field(text: str, key: str) -> float | None:
    m = re.search(rf"^{re.escape(key)}:\s+(\d+)\s+kB", text, re.M)
    if not m:
        return None
    return round(int(m.group(1)) / 1024.0, 2)


def sample_once(serial: str | None) -> dict[str, Any]:
    # Single round-trip shell snapshot for ~250ms cadence.
    script = (
        "cat /proc/meminfo | grep -E '^(MemTotal|MemAvailable):'; "
        "echo '---PROCS---'; "
        "for p in /proc/[0-9]*; do "
        "  pid=${p#/proc/}; "
        "  cmd=$(tr '\\0' ' ' < $p/cmdline 2>/dev/null); "
        "  case \"$cmd\" in "
        "    *dev.kototalk.app*|*VoiceUserService*|*com.google.android.as*) "
        "      echo \"PID=$pid CMD=$cmd\"; "
        "      grep -E '^(VmRSS|VmHWM|VmSwap):' $p/status 2>/dev/null; "
        "      grep -E '^Pss:' $p/smaps_rollup 2>/dev/null; "
        "      echo '---ENDPROC---'; "
        "    ;; "
        "  esac; "
        "done; "
        "echo '---DMABUF---'; "
        "dumpsys meminfo --local dev.kototalk.app 2>/dev/null | "
        "  grep -E '(Graphics|EGL mtrack|GL mtrack|TOTAL PSS|TOTAL RSS)' || true"
    )
    raw = adb_shell(script, serial=serial)
    if raw is None:
        return {"ok": False}

    mem_total_mb = parse_kb_field(raw, "MemTotal")
    mem_avail_mb = parse_kb_field(raw, "MemAvailable")

    procs: dict[str, dict[str, Any]] = {}
    if "---PROCS---" in raw:
        body = raw.split("---PROCS---", 1)[1].split("---DMABUF---", 1)[0]
        for block in body.split("---ENDPROC---"):
            block = block.strip()
            if not block:
                continue
            m = re.search(r"PID=(\d+)\s+CMD=(.+)", block)
            if not m:
                continue
            pid = int(m.group(1))
            cmd = m.group(2).strip()
            role = None
            for k, pat in TARGET_PATTERNS.items():
                if pat in cmd:
                    role = k
                    break
            if role is None:
                continue
            procs[role] = {
                "pid": pid,
                "rss_mb": parse_kb_field(block, "VmRSS"),
                "rss_peak_mb": parse_kb_field(block, "VmHWM"),
                "pss_mb": parse_kb_field(block, "Pss"),
                "swap_mb": parse_kb_field(block, "VmSwap"),
            }

    dmabuf_mb: float | None = None
    if "---DMABUF---" in raw:
        dma_part = raw.split("---DMABUF---", 1)[1]
        # Sum Graphics / EGL / GL mtrack as accelerator buffer proxy when /sys/kernel/dmabuf is restricted.
        gfx_vals = []
        for label in ("Graphics:", "EGL mtrack:", "GL mtrack:"):
            gm = re.search(rf"{re.escape(label)}\s+(\d+)", dma_part)
            if gm:
                gfx_vals.append(int(gm.group(1)))
        if gfx_vals:
            dmabuf_mb = round(sum(gfx_vals) / 1024.0, 2)

    return {
        "ok": True,
        "ts_ms": int(time.monotonic() * 1000),
        "mem_total_mb": mem_total_mb,
        "mem_available_mb": mem_avail_mb,
        "accelerator_dmabuf_mb": dmabuf_mb,
        "processes": procs,
    }


def summarize(samples: list[dict[str, Any]]) -> dict[str, Any]:
    valid = [s for s in samples if s.get("ok")]
    if not valid:
        return {
            "sample_count": 0,
            "interval_ms": 250,
            "mem_available_before_mb": None,
            "mem_available_min_mb": None,
            "mem_available_after_mb": None,
            "accelerator_dmabuf_peak_mb": None,
            "processes": {},
        }

    avails = [s["mem_available_mb"] for s in valid if s.get("mem_available_mb") is not None]
    dmas = [s["accelerator_dmabuf_mb"] for s in valid if s.get("accelerator_dmabuf_mb") is not None]

    proc_summary: dict[str, dict[str, Any]] = {}
    for role in TARGET_PATTERNS:
        rows = [s["processes"][role] for s in valid if role in s.get("processes", {})]
        if not rows:
            proc_summary[role] = {
                "pid": None,
                "rss_peak_mb": None,
                "pss_peak_mb": None,
                "swap_peak_mb": None,
            }
            continue
        rss_vals = [r["rss_peak_mb"] or r["rss_mb"] for r in rows if (r["rss_peak_mb"] or r["rss_mb"]) is not None]
        pss_vals = [r["pss_mb"] for r in rows if r["pss_mb"] is not None]
        swap_vals = [r["swap_mb"] for r in rows if r["swap_mb"] is not None]
        proc_summary[role] = {
            "pid": rows[-1]["pid"],
            "rss_peak_mb": max(rss_vals) if rss_vals else None,
            "pss_peak_mb": max(pss_vals) if pss_vals else None,
            "swap_peak_mb": max(swap_vals) if swap_vals else None,
        }

    return {
        "sample_count": len(valid),
        "interval_ms": 250,
        "mem_total_mb": valid[-1].get("mem_total_mb"),
        "mem_available_before_mb": avails[0] if avails else None,
        "mem_available_min_mb": min(avails) if avails else None,
        "mem_available_after_mb": avails[-1] if avails else None,
        "accelerator_dmabuf_peak_mb": max(dmas) if dmas else None,
        "processes": proc_summary,
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="250ms Android memory + DMA-BUF sampler (kotobench/1)")
    ap.add_argument("--serial", default=None, help="Optional adb device serial")
    ap.add_argument("--duration", type=float, default=5.0, help="Sampling duration in seconds")
    ap.add_argument("--interval-ms", type=int, default=250, help="Cadence in ms (default 250)")
    ap.add_argument("--out", default=None, help="Optional path to write JSON summary")
    args = ap.parse_args()

    samples: list[dict[str, Any]] = []
    end_at = time.monotonic() + max(0.25, args.duration)
    interval_s = max(0.1, args.interval_ms / 1000.0)
    while time.monotonic() < end_at:
        t0 = time.monotonic()
        samples.append(sample_once(args.serial))
        sleep_s = interval_s - (time.monotonic() - t0)
        if sleep_s > 0:
            time.sleep(sleep_s)

    report = summarize(samples)
    encoded = json.dumps(report, indent=2)
    if args.out:
        with open(args.out, "w", encoding="utf-8") as f:
            f.write(encoded + "\n")
    else:
        print(encoded)
    return 0


if __name__ == "__main__":
    sys.exit(main())

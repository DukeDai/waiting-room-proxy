#!/usr/bin/env python3
"""Summarise the load-test output and check the waiting-room invariants.

Usage: _load_report.py <curl-output-file> <max_active>
"""
import sys


def main():
    if len(sys.argv) != 3:
        print(__doc__)
        return 2

    path = sys.argv[1]
    max_active = int(sys.argv[2])

    codes = {}
    latencies = []
    with open(path) as fh:
        for line in fh:
            parts = line.split()
            if len(parts) < 2:
                continue
            codes[parts[0]] = codes.get(parts[0], 0) + 1
            try:
                latencies.append(float(parts[1]) * 1000)
            except ValueError:
                pass

    latencies.sort()
    total = sum(codes.values())
    admitted = codes.get("200", 0)
    queued = codes.get("302", 0)
    other = total - admitted - queued

    def pct(p):
        if not latencies:
            return 0.0
        return latencies[min(len(latencies) - 1, int(len(latencies) * p))]

    print("  requests   : %d" % total)
    print("  200 admit  : %d" % admitted)
    print("  302 queue  : %d" % queued)
    print("  other      : %d" % other)
    print("  latency ms : p50=%.1f p95=%.1f p99=%.1f max=%.1f"
          % (pct(.50), pct(.95), pct(.99), latencies[-1] if latencies else 0))

    if other != 0:
        print("  FAIL: %d requests were answered with an unexpected status" % other)
        return 1
    if admitted > max_active:
        print("  FAIL: admitted %d > max_active %d" % (admitted, max_active))
        return 1
    print("  OK: every request was answered, admissions respected max_active")
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""Compare crowd_bench.mjs logs: main thread against the crowd Worker at one crowd count.

Usage: w11_compare.py --count 100 --main a.log b.log ... --worker c.log d.log ...
Reads the "| <count> | <median> | <p90> | ..." rows that crowd_bench.mjs prints and pairs the i-th main log with the
i-th worker log (one round each).
"""
import argparse
import re
import statistics


def median_at(path: str, count: int) -> float | None:
    for line in open(path, encoding="utf-8"):
        m = re.match(r"^\|\s*(\d+)\s*\|\s*([\d.]+)\s*\|", line)
        if m and int(m.group(1)) == count:
            return float(m.group(2))
    return None


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--count", type=int, default=100)
    ap.add_argument("--main", nargs="+", required=True)
    ap.add_argument("--worker", nargs="+", required=True)
    a = ap.parse_args()
    mains = [median_at(p, a.count) for p in a.main]
    workers = [median_at(p, a.count) for p in a.worker]
    print("| round | main ms | worker ms | worker - main |")
    print("|---:|---:|---:|---:|")
    wins = 0
    for i, (m, w) in enumerate(zip(mains, workers, strict=True), 1):
        d = None if m is None or w is None else w - m
        wins += d is not None and d < 0
        print(f"| {i} | {m} | {w} | {d:+.1f} |" if d is not None else f"| {i} | {m} | {w} | - |")
    ok_m = [m for m in mains if m is not None]
    ok_w = [w for w in workers if w is not None]
    if ok_m and ok_w:
        print(f"mean main {statistics.mean(ok_m):.1f} ms, mean worker {statistics.mean(ok_w):.1f} ms, "
              f"worker lower in {wins} of {len(mains)} rounds")


if __name__ == "__main__":
    main()

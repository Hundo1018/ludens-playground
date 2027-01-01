#!/usr/bin/env python3
"""Compare avoidance methods for the `?crowd=` crowd on its own lanes (#183): the runs, the numbers and the video.

    python3 scripts/crowd_methods.py sweep  <method>                 random settings of one method on four scenes
    python3 scripts/crowd_methods.py refine <method>                 as many again near the six best of the sweep
    python3 scripts/crowd_methods.py top    [method ...]             the best settings tried
    python3 scripts/crowd_methods.py compare                         the settings in benchmarks/crowd_methods.json on every scene
    python3 scripts/crowd_methods.py time                            the same settings' time per tick in wasm64, one at a time
    python3 scripts/crowd_methods.py table                           compare's and time's results as Markdown, with the settling check

scripts/crowd_video.py draws the same runs. Build first, with the library paths of scripts/test_native.sh and scripts/build_crowd.sh:
benchmarks/crowd_methods.mojo with `--target native` to build/crowd_methods and, for `time`, with `--export crowd_methods_csv` to
build/crowd_methods.wasm. Every run's second-by-second csv stays in build/crowd_runs/<binary's sha256>/, so a run is made once per
build and later questions are answered from the files.
"""
import argparse
import concurrent.futures as futures
import csv
import hashlib
import json
import math
import pathlib
import random
import statistics
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
BINARY = ROOT / "build" / "crowd_methods"
WASM = ROOT / "build" / "crowd_methods.wasm"
CHOSEN = ROOT / "benchmarks" / "crowd_methods.json"
# (members, seed, pillars). Seed 0 starts as the page does; others move every start by up to 0.1 m, and place the pillars.
SWEEP = [(200, 0, "hub"), (2000, 0, "hub"), (2000, 3, "6"), (4096, 0, "hub")]
COMPARE = [(n, seed, pillars) for n in (64, 200, 500, 2000, 4096)
           for seed, pillars in ((0, "hub"), (1, "hub"), (2, "none"), (3, "6"), (4, "6"), (5, "9"))]
# the settings a sweep draws from: (low, high, how)
RANGES = {
    "push": {"push": (2, 10, "log"), "reach": (0.55, 1.1, "flat")},
    "orca": {"body": (0.2, 0.32, "flat"), "horizon": (0.2, 4, "log"), "reach": (1, 3, "flat"), "neighbours": (5, 16, "int")},
    "rvo": {"body": (0.2, 0.32, "flat"), "horizon": (0.5, 3, "log"), "reach": (1, 2, "flat"), "neighbours": (4, 8, "int"), "rings": (1, 3, "int"),
            "dirs": (8, 16, "int"), "weight": (0.3, 8, "log")},
    "force": {"tau": (0.15, 1, "log"), "a": (1, 30, "log"), "b": (0.05, 0.4, "log"), "reach": (0.8, 2, "flat"),
              "neighbours": (5, 16, "int")},
    "powerlaw": {"body": (0.2, 0.32, "flat"), "k": (0.2, 4, "log"), "t0": (0.7, 5, "log"), "tau": (0.2, 1, "log"), "most": (4, 30, "log"),
                 "reach": (1, 3, "flat"), "neighbours": (5, 16, "int")},
    "heuristic": {"body": (0.2, 0.32, "flat"), "tau": (0.15, 1, "log"), "see": (1.5, 10, "log"), "contact": (10, 300, "log"), "half_angle": (30, 90, "flat"),
                  "each_side": (4, 9, "int"), "reach": (1, 3, "flat"), "neighbours": (5, 16, "int")},
}
# A setting is as good as the share of the members that show a fault in its worst scene. All four are shares of the members, so
# they add up without weights: nearer than two bodies to somebody, barely moving, walking against the lane, turning at once.
FAULTS = ("near50", "still", "against", "sudden")


def version() -> str:
    return hashlib.sha256(BINARY.read_bytes()).hexdigest()[:12]


def run(method: str, scene: tuple, seconds: int, settings: dict, trace: pathlib.Path | None = None) -> list[dict]:
    """The rows of one run, from its file when this build has made it."""
    members, seed, pillars = scene
    given = [f"{k}={settings[k]:g}" for k in sorted(settings)]
    folder = BINARY.parent / "crowd_runs" / version()
    folder.mkdir(parents=True, exist_ok=True)
    out = folder / ("_".join([method, str(members), str(seed), pillars, str(seconds), *given]) + ".csv")
    if not out.exists() or trace:
        part = out.with_suffix(".part")
        subprocess.run([BINARY, method, str(members), str(seed), pillars, str(seconds), part, *([trace] if trace else []), *given], check=True)
        part.replace(out)
    with out.open(encoding="utf-8") as f:
        return [{k: float(v) for k, v in row.items()} for row in csv.DictReader(f)]


def summary(rows: list[dict]) -> dict:
    """What a run came to: the worst second for the two counts #183 limits by the second, the mean for the rest."""
    out = {k: statistics.fmean(r[k] for r in rows) for k in ("standing", "against", "sudden", "slip", "speed", "ms_tick")}
    out |= {k: max(r[k] for r in rows) for k in ("near30", "near50", "still", "longest")}
    out["least"] = min(r["least"] for r in rows)
    out["fault"] = sum(out[k] for k in FAULTS)
    return out


def draw(rng: random.Random, method: str) -> dict:
    out = {}
    for name, (low, high, how) in RANGES[method].items():
        if how == "int":
            out[name] = rng.randint(low, high)
        else:
            v = rng.uniform(low, high) if how == "flat" else math.exp(rng.uniform(math.log(low), math.log(high)))
            out[name] = float(f"{v:.3g}")
    return out


def near(rng: random.Random, method: str, settings: dict) -> dict:
    """Settings drawn close to given ones: a fifth of each range's width, within the range."""
    out = {}
    for name, (low, high, how) in RANGES[method].items():
        if how == "log":
            v = settings[name] * math.exp(rng.gauss(0, math.log(high / low) / 10))
        else:
            v = settings[name] + rng.gauss(0, (high - low) / 10)
        v = min(max(v, low), high)
        out[name] = round(v) if how == "int" else float(f"{v:.3g}")
    return out


def tried(method: str) -> list[dict]:
    return json.loads((BINARY.parent / "crowd_runs" / f"tried_{method}.json").read_text())


def inside(r: dict) -> bool:
    """Within the limits of tests/crowd_native.mojo (#183): 1 % nearer than 0.3 m to somebody (2 % past the 2,000 members that #183
    speaks of), 5 % barely moving, nobody for 5 s in a row, 1.25 m/s on average."""
    return r["near30"] <= (0.01 if r["scene"][0] <= 2000 else 0.02) and r["still"] <= 0.05 and r["longest"] < 5 and r["speed"] >= 1.25


def try_one(method: str, settings: dict, seconds: int) -> list[dict]:
    """The scenes in order, until one is out of the limits: a setting that fails at 200 is not tried at 4,096."""
    rows = []
    for scene in SWEEP:
        rows.append({"build": version(), "seconds": seconds, "settings": settings, "scene": scene,
                     **summary(run(method, scene, seconds, settings)[seconds // 2:])})
        if not inside(rows[-1]):
            break
    return rows


def try_all(method: str, settings: list[dict], seconds: int, workers: int, before: list[dict]) -> None:
    with futures.ThreadPoolExecutor(workers) as pool:
        done = list(pool.map(lambda s: try_one(method, s, seconds), settings))
    out = BINARY.parent / "crowd_runs" / f"tried_{method}.json"
    out.write_text(json.dumps(before + [r for rows in done for r in rows], indent=1))
    print(f"{method}: {sum(map(len, done))} runs of {len(settings)} settings -> {out.relative_to(ROOT)}", flush=True)


def ranked(rows: list[dict]) -> list[tuple[int, float, dict, list[dict]]]:
    """Settings by how many scenes they keep #183's limits in, then by the fault of their worst scene."""
    by = {}
    for r in rows:
        by.setdefault(json.dumps(r["settings"], sort_keys=True), {})[tuple(r["scene"])] = r
    out = [(sum(map(inside, d.values())), max(r["fault"] for r in d.values()), json.loads(key), list(d.values())) for key, d in by.items()]
    return sorted(out, key=lambda t: (-t[0], t[1]))


def line(r: dict) -> str:
    return (f"{100 * r['near30']:5.1f} {100 * r['near50']:5.1f} {r['least']:.2f} | {100 * r['still']:5.1f} {r['longest']:2.0f} {100 * r['standing']:5.2f} {r['speed']:.3f} | "
            f"{100 * r['against']:5.2f} {100 * r['sudden']:5.2f} {r['slip']:.3f} | {r['ms_tick']:.2f}")


def top(methods: list[str], show: int) -> None:
    print("per scene: <0.3 m %, <0.5 m %, least m | barely move %, longest s, standing %, m/s | against %, sudden %, slip m/s | ms")
    for m in methods:
        order = ranked(tried(m))
        print(f"\n{m}: {sum(t[0] == len(SWEEP) for t in order)} of {len(order)} settings inside #183's limits in all scenes")
        for scenes, fault, settings, rs in order[:show]:
            print(f"  fault {100 * fault:.2f} % {scenes} of {len(SWEEP)} scenes: {' '.join(f'{k}={v:g}' for k, v in settings.items())}")
            for r in rs:
                print(f"      {r['scene'][0]:5d} {r['scene'][2]:4s} {line(r)}")


SECONDS = 120  # of a compare run; the measures are of the last half


def chosen() -> list[dict]:
    """The settings that compare runs: {"name", "method", "settings"}."""
    return json.loads(CHOSEN.read_text())


def compare(workers: int, names: list[str]) -> None:
    jobs = [(c, scene) for c in chosen() if not names or c["name"] in names for scene in COMPARE]
    jobs.sort(key=lambda j: -j[1][0])
    with futures.ThreadPoolExecutor(workers) as pool:
        for _ in pool.map(lambda j: run(j[0]["method"], j[1], SECONDS, j[0]["settings"]), jobs):
            pass
    print(f"compare: {len(jobs)} runs in build/crowd_runs/{version()}")


def time_wasm(names: list[str]) -> None:
    """Milliseconds a tick in wasm64: the median second of 20, the middle one of three runs, with nothing else running."""
    host = subprocess.run([sys.executable, "-c", "import ludens_wasm_rt as m; print(m.HOST_MJS)"], check=True, capture_output=True, text=True).stdout.strip()
    out = BINARY.parent / "crowd_runs" / version() / "wasm_ms.json"
    took = json.loads(out.read_text()) if out.exists() else {}
    for c in chosen():
        if names and c["name"] not in names:
            continue
        for n in sorted({scene[0] for scene in COMPARE}):
            words = [c["method"], str(n), "0", "hub", "20", *(f"{k}={v:g}" for k, v in c["settings"].items())]
            runs = []
            for _ in range(3):
                text = subprocess.run(["node", ROOT / "scripts" / "crowd_methods_wasm.mjs", host, WASM, *words], check=True, capture_output=True, text=True).stdout
                runs.append(statistics.median(float(row["ms_tick"]) for row in csv.DictReader(text.strip().splitlines())))
            took.setdefault(c["name"], {})[str(n)] = runs
            print(f"{c['name']} {n}: {' '.join(f'{v:.3f}' for v in runs)} ms a tick", flush=True)
            out.write_text(json.dumps(took, indent=1))


def table(names: list[str]) -> None:
    """One row per setting and crowd: the mean over the six scenes of that size and, for what #183 limits, the worst."""
    print("| method | members | < 0.3 m, worst | < 0.5 m | < 0.5 m, worst | least distance | barely move | barely move, worst | longest | m/s "
          "| against the lane | sudden turns | foot slide m/s | ms a tick, wasm64 |")
    print("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
    drift = []
    took = json.loads((BINARY.parent / "crowd_runs" / version() / "wasm_ms.json").read_text())
    for c in chosen():
        if names and c["name"] not in names:
            continue
        for n in sorted({scene[0] for scene in COMPARE}):
            runs = [run(c["method"], scene, SECONDS, c["settings"])[SECONDS // 2:] for scene in COMPARE if scene[0] == n]
            mean = {k: statistics.fmean(r[k] for rows in runs for r in rows) for k in runs[0][0]}
            worst = {k: max(r[k] for rows in runs for r in rows) for k in ("near30", "near50", "still", "longest")}
            least = min(r["least"] for rows in runs for r in rows)
            print(f"| {c['name']} | {n:,} | {100 * worst['near30']:.1f} % | {100 * mean['near50']:.1f} % | {100 * worst['near50']:.1f} % | {least:.2f} m | "
                  f"{100 * mean['still']:.1f} % | {100 * worst['still']:.1f} % | {worst['longest']:.0f} s | {mean['speed']:.3f} | {100 * mean['against']:.2f} % | "
                  f"{100 * mean['sudden']:.2f} % | {mean['slip']:.3f} | {statistics.median(took[c['name']][str(n)]):.2f} |")
            # settled: the third and the last quarter of the run give the same numbers
            quarter = SECONDS // 4
            for k in ("near50", "still", "speed", "slip"):
                a, b = (statistics.fmean(r[k] for rows in runs for r in rows[lo:lo + quarter]) for lo in (0, quarter))
                drift.append((abs(b - a), c["name"], n, k, a, b))
    print()
    for k, unit in (("near50", "of the members"), ("still", "of the members"), ("speed", "m/s"), ("slip", "m/s")):
        d = max(t for t in drift if t[3] == k)
        print(f"{k}: seconds {SECONDS // 2} to {3 * SECONDS // 4} against the rest differ by at most {d[0]:.4f} {unit} ({d[1]}, {d[2]:,} members: {d[4]:.4f}, {d[5]:.4f})")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="what", required=True)
    for name, tries in (("sweep", 40), ("refine", 40)):
        p = sub.add_parser(name)
        p.add_argument("method", choices=list(RANGES))
        p.add_argument("--tries", type=int, default=tries)
        p.add_argument("--seconds", type=int, default=40)
        p.add_argument("--workers", type=int, default=4)
    p = sub.add_parser("top")
    p.add_argument("methods", nargs="*", default=list(RANGES))
    p.add_argument("--show", type=int, default=5)
    for name in ("compare", "time", "table"):
        p = sub.add_parser(name)
        p.add_argument("names", nargs="*")
        p.add_argument("--workers", type=int, default=4)
    a = ap.parse_args()
    if a.what == "sweep":
        rng = random.Random(f"{a.method} 183")
        try_all(a.method, [draw(rng, a.method) for _ in range(a.tries)], a.seconds, a.workers, [])
    elif a.what == "refine":
        rng = random.Random(f"{a.method} 183 again")
        best = [t[2] for t in ranked(tried(a.method))[:6]]
        try_all(a.method, best + [near(rng, a.method, best[k % 6]) for k in range(a.tries - len(best))], a.seconds, a.workers, tried(a.method))
    elif a.what == "top":
        top(a.methods, a.show)
    elif a.what == "compare":
        compare(a.workers, a.names)
    elif a.what == "time":
        time_wasm(a.names)
    elif a.what == "table":
        table(a.names)
    return 0


if __name__ == "__main__":
    sys.exit(main())

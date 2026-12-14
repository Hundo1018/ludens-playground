#!/usr/bin/env python3
"""The Frontier scenes (tests/solver_compare_native.mojo) before and after a ludens-core solver change, side by side.

    python3 scripts/solver_compare.py --core before=/path/to/core-a --core after=/path/to/core-b [--run 4x4 --run 2x4 --run 2x4p]

Each `--core LABEL=DIR` builds the test against that ludens-core checkout (the other deps stay at deps.lock); each
`--run ITERSxSUBSTEPS[p]` runs it with those solver settings (`p`: island-parallel). Without `--core` the pinned core is
used. Prints a markdown table, one row per metric, one column per (core, run). Run from the engine's wasm environment
(AGENTS.md "Build and check"). Written for ludens-core issue #154 (ROADMAP 17.100's playground comparison)."""
import argparse
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TEST = "tests/solver_compare_native.mojo"


def build(label: str, core: Path) -> Path:
    deps = ROOT / "build/deps"
    ma = deps / "miniaudio-mojo"
    exe = ROOT / f"build/solver_compare_{label}"
    cmd = [sys.executable, "-m", "ludens_wasm_rt.build_wasm"]
    for lib in (core, deps / "wgpu-mojo", ma, deps / "ludens-engine", ROOT):
        cmd += ["--lib", str(lib)]
    for inc in (core, deps / "wgpu-mojo", ma, ma / "examples/web", deps / "ludens-engine", ROOT):
        cmd += ["-I", str(inc)]
    cmd += [TEST, "--target", "native", "-o", str(exe)]
    p = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, check=False)
    if p.returncode:
        sys.exit(f"build against {core} failed:\n" + p.stdout[-2000:] + p.stderr[-4000:])
    return exe


def run(exe: Path, spec: str) -> dict[str, str]:
    m = re.fullmatch(r"(\d+)x(\d+)(p?)", spec)
    if not m:
        sys.exit(f"bad --run {spec!r}: want ITERSxSUBSTEPS or ITERSxSUBSTEPSp")
    out = subprocess.run([str(exe), m[1], m[2], "1" if m[3] else "0"], capture_output=True, text=True, check=True).stdout
    return dict(re.findall(r"^metric (\S+) (\S+)$", out, re.M))


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--core", action="append", default=[], help="LABEL=DIR, repeatable")
    ap.add_argument("--run", action="append", default=[], help="ITERSxSUBSTEPS[p], repeatable (default 2x4)")
    a = ap.parse_args()
    subprocess.run(["bash", "scripts/deps.sh"], cwd=ROOT, check=True, stdout=subprocess.DEVNULL)
    subprocess.run([sys.executable, "scripts/native_libs.py"], cwd=ROOT, check=True, stdout=subprocess.DEVNULL)
    cores = [c.split("=", 1) for c in a.core] or [["pinned", str(ROOT / "build/deps/ludens-core")]]
    runs = a.run or ["2x4"]
    cols: list[tuple[str, dict[str, str]]] = []
    for label, d in cores:
        exe = build(label, Path(d).resolve())
        for spec in runs:
            cols.append((f"{label} {spec}", run(exe, spec)))
    names = list(dict.fromkeys(k for _, c in cols for k in c))
    print("| metric | " + " | ".join(h for h, _ in cols) + " |")
    print("|---|" + "---:|" * len(cols))
    for n in names:
        cells = []
        for _, c in cols:
            v = c.get(n)
            if v is None:
                cells.append("-")
            elif n.endswith(".hash"):
                cells.append(v)
            else:
                x = float(v)
                cells.append(f"{x:.0f}" if x == int(x) else f"{x:.4g}")
        print(f"| {n} | " + " | ".join(cells) + " |")
    return 0


if __name__ == "__main__":
    sys.exit(main())

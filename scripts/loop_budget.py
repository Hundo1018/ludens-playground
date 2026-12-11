#!/usr/bin/env python3
"""The hub's per-frame CPU on the engine's loop (ludens-engine #126), native and wasm64, against the frame budget.

    python3 scripts/loop_budget.py            (from the engine's wasm environment, like build_wasm.sh)

Builds app/loop_budget.mojo natively (its main prints the native rows) and as wasm64 (export playground_loop_budget,
run in node through ludens_wasm_rt's host), then prints one markdown table: the Frontier walking, FrameLoop.advance +
interpolated items + camera per display frame, at 60 and 144 Hz against a 60 Hz tick; medians over 3 s after 1 s."""
import json
import re
import subprocess
import sys
from pathlib import Path

import ludens_wasm_rt

ROOT = Path(__file__).resolve().parent.parent
RATES = [60, 144]
LIBS = ["build/deps/ludens-core", "build/deps/wgpu-mojo", "build/deps/miniaudio-mojo", "build/deps/ludens-engine", "."]
INCS = LIBS[:3] + ["build/deps/miniaudio-mojo/examples/web", "build/deps/ludens-engine", "."]


def build(*extra: str) -> None:
    cmd = [sys.executable, "-m", "ludens_wasm_rt.build_wasm"]
    for lib in LIBS:
        cmd += ["--lib", lib]
    for inc in INCS:
        cmd += ["-I", inc]
    cmd += ["app/loop_budget.mojo", *extra]
    proc = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, check=False)
    if proc.returncode:
        sys.exit(proc.stdout + proc.stderr)


def native() -> dict[int, tuple[int, int, int]]:
    build("--target", "native", "-o", "build/loop_budget")
    out = subprocess.run([str(ROOT / "build/loop_budget")], capture_output=True, text=True, check=True).stdout
    pat = r"native budget hz (\d+) tick_frames (\d+) tick_ns (\d+) all_ns (\d+)"
    return {int(h): (int(n), int(t), int(a)) for h, n, t, a in re.findall(pat, out)}


def wasm() -> dict[int, tuple[int, int, int]]:
    build("-o", "build/loop_budget.wasm", "--export", "playground_*")
    js = f"""import('{ludens_wasm_rt.HOST_MJS}').then(async m => {{
      const rt = await m.instantiate(require('fs').readFileSync('{ROOT / 'build/loop_budget.wasm'}'));
      const p = rt.alloc(24); const out = {{}};
      for (const hz of {json.dumps(RATES)}) {{
        if (rt.call('playground_loop_budget', hz, 3, p) !== 0) throw new Error('playground_loop_budget failed');
        out[hz] = Array.from(new BigUint64Array(rt.mem(), Number(p), 3), Number);
      }}
      console.log(JSON.stringify(out));
    }})"""
    r = subprocess.run(["node", "-e", js], capture_output=True, text=True, check=False)
    if r.returncode:
        sys.exit(r.stdout + r.stderr[-1500:])
    return {int(k): tuple(v) for k, v in json.loads(r.stdout).items()}


def main() -> int:
    subprocess.run(["bash", "scripts/deps.sh"], cwd=ROOT, check=True, stdout=subprocess.DEVNULL)
    subprocess.run([sys.executable, "scripts/native_libs.py"], cwd=ROOT, check=True, stdout=subprocess.DEVNULL)
    n, w = native(), wasm()
    print("| display Hz | native, frame with a tick | native, median frame | wasm64, frame with a tick | wasm64, median frame | frame budget |")
    print("|---:|---:|---:|---:|---:|---:|")
    for hz in RATES:
        print(f"| {hz} | {n[hz][1] / 1e6:.3f} ms | {n[hz][2] / 1e6:.3f} ms | {w[hz][1] / 1e6:.3f} ms | {w[hz][2] / 1e6:.3f} ms | {1000 / hz:.2f} ms |")
    return 0


if __name__ == "__main__":
    sys.exit(main())

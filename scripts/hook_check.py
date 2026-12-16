"""Check every playground game through the engine's `window.game` hook under node (ludens-engine #115).

For each game (the six small ones and Ember) this builds a wasm64 module that is the engine's shell (`build/deps/ludens-engine/app/main.mojo`, its
`AppOf`) around the game's `GameMode` instead of the engine's demo, then checks:

1. two runs of the engine's `scripts/game_run.mjs`, 600 ticks with the same seed and key script, print the same lines
   (hash and `state()` every tick);
2. every `state()` is a JSON object with a "hash" field equal to the hook's hash, and the hash changes during the run;
3. a game that takes seeds gives other states for another seed; a game without seeds refuses a nonzero seed;
4. an unknown scene name is refused;
5. `reset()` in the middle of play (`scripts/hook_run.mjs`, a configure at tick 300) gives the same lines afterwards as
   a fresh run from tick 0, so no state survives a reset;
6. two seeds at the extremes (1 and 2^64 - 1) run 600 ticks without a trap;
7. a game whose sound events name clips from files (Ember, `AUDIO_DIRS`): without the files the events wait and are
   named by app_audio_waiting; with them, handed over before the start or in the middle of play, nothing waits, sound is
   rendered, and the simulation is the same as without sound (engine #390).

Run in the engine's wasm environment (ludens_wasm_rt and node 24 on PATH):
    pixi run --manifest-path build/deps/ludens-engine/pixi.toml -e wasm python3 scripts/hook_check.py [game ...]
        [--no-build] [--ticks 600] [--out build/hook]
HOOK_ENGINE=<dir> uses another ludens-engine checkout instead of build/deps/ludens-engine, to try an engine change
before deps.lock moves to it. Exit status 0 when every check of every game passes; a JSON summary per game is printed and written to
<out>/summary.json.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DEPS = ROOT / "build" / "deps"
ENGINE = Path(os.environ.get("HOOK_ENGINE") or DEPS / "ludens-engine").resolve()
CORE = DEPS / "ludens-core"
WGPU = DEPS / "wgpu-mojo"
MA = DEPS / "miniaudio-mojo"

# game -> (module, struct, takes seeds)
GAMES: dict[str, tuple[str, str, bool]] = {
    "arena": ("arena.arena_mode", "ArenaMode", True),
    "frontier": ("frontier.mode", "FrontierMode", True),
    "delve": ("delve.mode", "DelveMode", True),
    "hop": ("hop.mode", "HopMode", False),
    "bastion": ("bastion.mode", "BastionMode", False),
    "lantern": ("lantern.mode", "LanternMode", False),
    # Ember's `audio_events` name clips its own host loads from files (app/ember_host.mojo); since ludens-engine #390
    # (PR #392) the shell lets those events wait for their clips, so Ember runs in the plain engine shell too.
    "ember": ("ember.mode", "EmberMode", True),
}

# Games whose sound events name clips their own host loads from files: the check hands those files over the way a host does
# (app_load_audio) and expects every event to stop waiting (engine #390). Ember's are written by scripts/ember_audio.py.
AUDIO_DIRS: dict[str, Path] = {"ember": ROOT / "build" / "ember" / "assets"}

SEED_A = 12345
SEED_B = 987654321
SEED_MAX = 2**64 - 1


def key_script(ticks: int) -> list[dict]:
    """Holds and taps that every game reads some of: WASD and arrows to move, Space and Enter to act, R in the middle."""
    script: list[dict] = []
    taps = ["KeyD", "KeyS", "Space", "KeyA", "KeyW", "ArrowDown", "Space", "ArrowUp", "KeyJ", "KeyK", "Enter"]
    for i, t in enumerate(range(3, ticks, 9)):
        script.append({"tick": t, "press": taps[i % len(taps)]})
    for key, start, end in (("KeyD", 20, 140), ("Space", 60, 64), ("KeyW", 150, 230), ("KeyA", 240, 330),
                            ("ArrowRight", 340, 420), ("ShiftLeft", 350, 380), ("KeyS", 430, 470)):
        if end < ticks:
            script.append({"tick": start, "hold": key})
            script.append({"tick": end, "release": key})
    return script


def quiet_tick(script: list[dict], near: int) -> int:
    """The last tick at or before `near` with no key held and no tap in the 3 ticks before it: the shell's key state is
    not the game's, so a reset with a key down would differ from a fresh start for a reason outside `reset()`."""
    for t in range(near, 0, -1):
        held = set()
        for e in sorted(script, key=lambda e: e["tick"]):
            if e["tick"] >= t:
                break
            if "hold" in e:
                held.add(e["hold"])
            if "release" in e:
                held.discard(e["release"])
        if not held and not any("press" in e and t - 3 <= e["tick"] <= t for e in script):
            return t
    raise SystemExit("hook_check: the key script leaves no quiet tick for the reset check")


def main_source(module: str, struct: str) -> tuple[str, str | None]:
    """The engine's app/main.mojo with the demo game swapped for `struct` from `module`, and the text of a
    `shell_game.mojo` beside it when the engine picks its game through that module (ludens-engine after the editor shell:
    `from shell_game import ShellGame`, found on the include path); None when main.mojo names `DemoMode` itself."""
    src = (ENGINE / "app" / "main.mojo").read_text()
    if re.search(r"^from shell_game import ShellGame", src, re.M):
        return src, f"from {module} import {struct}\n\ncomptime ShellGame = {struct}\n"
    imp = "from game.demo_mode import DemoMode"
    if imp not in src:
        raise SystemExit("hook_check: the engine's app/main.mojo imports neither shell_game nor DemoMode")
    src = src.replace(imp, f"{imp}\nfrom {module} import {struct}", 1)
    app = re.search(r"^comptime App = AppOf\[DemoMode,", src, re.M)
    if app is None:
        raise SystemExit("hook_check: the engine's app/main.mojo no longer builds App from DemoMode")
    return src[: app.start()] + f"comptime App = AppOf[{struct}," + src[app.end():], None


def build(game: str, out: Path) -> Path:
    module, struct, _ = GAMES[game]
    d = out / game
    d.mkdir(parents=True, exist_ok=True)
    main, shell_game = main_source(module, struct)
    (d / "main.mojo").write_text(main)
    if shell_game is not None:
        (d / "shell_game.mojo").write_text(shell_game)
    wasm = d / f"{game}.wasm"
    libs = [str(CORE), str(WGPU), str(MA), str(ENGINE), "."]
    inc = [str(d), str(CORE), str(WGPU), str(MA), str(MA / "examples" / "web"), str(ENGINE), "."]
    cmd = [sys.executable, "-m", "ludens_wasm_rt.build_wasm"]
    for lib in libs:
        cmd += ["--lib", lib]
    for i in inc:
        cmd += ["-I", i]
    cmd += [str(d / "main.mojo"), "-o", str(wasm), "--export", "app_*"]
    subprocess.run(cmd, cwd=ROOT, check=True)
    return wasm


def host_mjs() -> str:
    import ludens_wasm_rt

    return str(Path(ludens_wasm_rt.__file__).parent / "host.mjs")


def node(script: Path, args: list[str], job: dict, jobfile: Path) -> tuple[int, list[dict], str]:
    jobfile.write_text(json.dumps(job))
    cmd = ["node", "--experimental-strip-types", "--no-warnings", str(script), *args, str(jobfile)]
    p = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, check=False)
    lines = [json.loads(x) for x in p.stdout.splitlines() if x.startswith("{")]
    return p.returncode, lines, p.stderr[-2000:]


def check(game: str, wasm: Path, out: Path, ticks: int) -> dict:
    _, _, seeded = GAMES[game]
    host = host_mjs()
    game_run = ENGINE / "scripts" / "game_run.mjs"
    hook_run = ROOT / "scripts" / "hook_run.mjs"
    run_args = [str(wasm), host, str(WGPU), str(MA)]
    hook_args = [str(wasm), host, str(ENGINE), str(WGPU), str(MA)]
    d = out / game
    script = key_script(ticks)
    seed = SEED_A if seeded else 0
    res: dict = {"game": game, "seeded": seeded, "ticks": ticks, "checks": {}, "fail": []}
    c = res["checks"]

    def need(name: str, ok: bool, detail: object = None) -> None:
        c[name] = {"ok": bool(ok), **({"detail": detail} if detail is not None else {})}
        if not ok:
            res["fail"].append(name)

    job = {"ticks": ticks, "seed": seed, "scene": "", "script": script}
    rc1, a, err1 = node(game_run, run_args, job, d / "job_a.json")
    rc2, b, err2 = node(game_run, run_args, job, d / "job_b.json")
    need("runs", rc1 == 0 and rc2 == 0 and len(a) == ticks + 1, {"rc": [rc1, rc2], "lines": len(a), "err": err1 or err2})
    if res["fail"]:
        return res
    diff = next((i for i, (x, y) in enumerate(zip(a, b, strict=False)) if x != y), None)
    need("same_twice", a == b, {"first_diff_tick": diff, "last_hash": a[-1]["hash"]})
    bad_json = [ln["tick"] for ln in a if not isinstance(ln.get("state"), dict) or "hash" not in ln["state"]]
    need("state_json", not bad_json, {"bad_ticks": bad_json[:5]})
    mism = [ln["tick"] for ln in a if str(ln["state"].get("hash")) != ln["hash"]]
    need("state_hash_matches", not mism, {"ticks": mism[:5], "tick0": [a[0]["hash"], a[0]["state"].get("hash")]})
    distinct = len({ln["hash"] for ln in a})
    need("hash_changes", distinct > 1, {"distinct_hashes": distinct})
    res["hash_600"] = a[-1]["hash"]

    if seeded:
        rc, other, err = node(game_run, run_args, {**job, "seed": SEED_B}, d / "job_seed.json")
        differ = rc == 0 and any(x["state"] != y["state"] for x, y in zip(a, other, strict=False))
        need("other_seed_differs", differ, {"rc": rc, "err": err})
        for name, s in (("seed_1", 1), ("seed_max", SEED_MAX)):
            rc, ext, err = node(game_run, run_args, {**job, "seed": str(s)}, d / f"job_{name}.json")
            need(name, rc == 0 and len(ext) == ticks + 1, {"rc": rc, "err": err})
    else:
        rc, _, err = node(game_run, run_args, {**job, "seed": 7}, d / "job_seed.json")
        need("refuses_seed", rc != 0 and "configure" in err, {"rc": rc, "err": err[-300:]})
    rc, _, err = node(game_run, run_args, {**job, "scene": "no_such_scene"}, d / "job_scene.json")
    need("refuses_scene", rc != 0 and "configure" in err, {"rc": rc, "err": err[-300:]})

    # reset in the middle of play: configure at tick `half`, then the fresh run's script shifted by `half`
    half = quiet_tick(script, ticks // 2)
    shifted = [{**e, "tick": e["tick"] + half} for e in script if e["tick"] + half < ticks]
    early = [e for e in script if e["tick"] < half]
    mid_job = {"ticks": ticks, "seed": seed, "scene": "",
               "script": early + [{"tick": half, "configure": [seed, ""]}] + shifted}
    rc, mid, err = node(hook_run, hook_args, mid_job, d / "job_reset.json")
    after = [ln for ln in mid if "configured" not in ln and "error" not in ln and ln["tick"] > half]
    fresh = a[1: ticks - half + 1]
    same = rc == 0 and len(after) == len(fresh) and all(x["hash"] == y["hash"] and x["state"] == y["state"]
                                                        for x, y in zip(after, fresh, strict=False))
    first = next((i for i, (x, y) in enumerate(zip(after, fresh, strict=False)) if x["state"] != y["state"]), None)
    need("reset_mid_play", same, {"rc": rc, "err": err, "at": half, "compared": len(after), "first_diff": first,
                                  "diff": None if first is None else [after[first]["state"], fresh[first]["state"]]})
    # a refused reset must leave the game running: configure with a bad scene at tick half, then keep going
    bad_job = {"ticks": ticks, "seed": seed, "scene": "", "script": early + [{"tick": half, "configure": [seed, "nope"]}]}
    rc, bad, err = node(hook_run, hook_args, bad_job, d / "job_bad_reset.json")
    errs = [ln for ln in bad if "error" in ln]
    need("bad_reset_reported", rc == 0 and len(errs) == 1 and len(bad) == ticks + 2, {"rc": rc, "err": err})
    if game in AUDIO_DIRS:
        audio_checks(AUDIO_DIRS[game], job, a, half, hook_run, hook_args, d, need)
    return res


def audio_checks(adir: Path, job: dict, a: list[dict], late: int, hook_run: Path, hook_args: list[str], d: Path, need) -> None:
    """engine #390: the game's events wait for clips that come as files, and the files make them play.

    - no files: app_audio_waiting names the waiting events and the game is silent;
    - every `.lsound` before configure: none fails, nothing waits, the sound is not silent, and the simulation (hash and
      state every tick) is the run without sound;
    - the files only at tick `late` (in the middle of play): nothing waits afterwards, the simulation is the same."""
    if not any(adir.glob("*.lsound")):
        need("clips_from_files", False, {"err": f"no .lsound files in {adir}; run scripts/ember_audio.py (after fetch_assets.py)"})
        return

    def run(tag: str, tick: int) -> tuple[int, list[dict], dict, str]:
        rc, lines, err = node(hook_run, hook_args, {**job, "audio": {"dir": str(adir), "tick": tick}, "render": True}, d / f"job_audio_{tag}.json")
        info = next((ln["audio"] for ln in lines if "audio" in ln), {})
        return rc, [ln for ln in lines if "tick" in ln], info, err

    def same_sim(lines: list[dict]) -> bool:
        return len(lines) == len(a) and all(x["hash"] == y["hash"] and x["state"] == y["state"] for x, y in zip(lines, a, strict=False))

    rc, lines, info, err = run("none", 10**9)
    need("events_wait_without_files", rc == 0 and info.get("waiting_before", "") != "" and info.get("rms") == 0 and same_sim(lines),
         {"rc": rc, "err": err, "waiting": info.get("waiting_before", "")[:400], "rms": info.get("rms")})
    rc, lines, info, err = run("first", -1)
    need("clips_from_files", rc == 0 and info.get("files", 0) > 0 and not info.get("failed") and info.get("waiting_after") == ""
         and info.get("rms", 0) > 0 and same_sim(lines),
         {"rc": rc, "err": err, "files": info.get("files"), "failed": info.get("failed"), "waiting_after": info.get("waiting_after"),
          "rms": info.get("rms"), "peak": info.get("peak"), "same_simulation": same_sim(lines)})
    rc, lines, info, err = run("late", late)
    need("clips_arrive_late", rc == 0 and not info.get("failed") and info.get("waiting_after") == "" and same_sim(lines),
         {"rc": rc, "err": err, "at": late, "rms": info.get("rms"), "same_simulation": same_sim(lines)})


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("games", nargs="*", default=list(GAMES), help=f"games to check (default all: {' '.join(GAMES)})")
    ap.add_argument("--no-build", action="store_true", help="reuse <out>/<game>/<game>.wasm")
    ap.add_argument("--ticks", type=int, default=600)
    ap.add_argument("--out", default="build/hook")
    a = ap.parse_args()
    out = (ROOT / a.out).resolve()
    if not ENGINE.exists():
        raise SystemExit("hook_check: run scripts/deps.sh first")
    results = []
    for g in a.games:
        if g not in GAMES:
            raise SystemExit(f"hook_check: unknown game {g!r}")
        wasm = out / g / f"{g}.wasm"
        if not a.no_build:
            wasm = build(g, out)
        r = check(g, wasm, out, a.ticks)
        r["wasm_bytes"] = os.path.getsize(wasm)
        print(json.dumps(r), flush=True)
        results.append(r)
    (out / "summary.json").write_text(json.dumps(results, indent=1))
    bad = [r["game"] for r in results if r["fail"]]
    print(f"hook_check: {len(results) - len(bad)}/{len(results)} games pass" + (f"; failing: {bad}" if bad else ""))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())

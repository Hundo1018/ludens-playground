# The arena and the Frontier on the engine's loop (ludens-engine #126, `game/loop.mojo`). Checks:
# 1. `step` (now `run_frame` over the loop calls) gives the same world hash every frame as the games' own `update`;
# 2. `FrameLoop.advance` at a 60 Hz display gives the same hashes too (each frame runs the ticks the world's clock owes);
# 3. at a 144 Hz display the drawn camera moves every frame with interpolation, and not without it;
# and prints the per-frame CPU time of the Frontier at 144 Hz (the hub's budget row; 6.94 ms a frame).
from harness.runner import Suite
from arena.arena import Arena
from arena.arena_mode import ArenaMode
from frontier.mode import FrontierMode
from frontier.world import Frontier
from game.intent import Intent
from game.loop import FrameLoop
from geometry.vec import Real, Vec3
from std.time import perf_counter_ns

comptime FRAMES = 600


def script(f: Int, with_pause: Bool) -> Intent:
    """A scripted input: walk, turn, jump three times, pause and resume (arena), restart (Frontier)."""
    var fwd = Real(1.0) if f >= 10 and f < 220 else Real(0.0)
    var right = Real(0.5) if f >= 300 and f < 360 else Real(0.0)
    var look = Real(3.0) if f >= 100 and f < 130 else Real(0.0)
    var jump = f == 30 or f == 90 or f == 150
    var pause = with_pause and (f == 250 or f == 280)
    var restart = (not with_pause) and f == 420
    return Intent(fwd, right, look, 0, jump, pause, restart)


def moved(a: Vec3, b: Vec3) -> Bool:
    var d = b - a
    return Float64(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]) > 1e-12


def median(mut v: List[Int]) -> Int:
    if len(v) == 0:
        return 0
    for i in range(1, len(v)):  # insertion sort: a few hundred values
        var x = v[i]
        var j = i - 1
        while j >= 0 and v[j] > x:
            v[j + 1] = v[j]
            j -= 1
        v[j + 1] = x
    return v[len(v) // 2]


def main() raises:
    var s = Suite("loop_native")
    var dt60 = 1.0 / 60.0

    # --- arena: update == step == FrameLoop.advance at 60 Hz
    var a0 = Arena()
    var a1 = ArenaMode()
    var a2 = ArenaMode()
    var lp = FrameLoop()
    var same_step = 0
    var same_loop = 0
    for f in range(FRAMES):
        var it = script(f, True)
        a0.update(it, dt60)
        a1.step(it, dt60)
        _ = lp.advance(a2, it, dt60)
        if a1.hash() == a0.hash():
            same_step += 1
        if a2.hash() == a0.hash():
            same_loop += 1
    print("arena 600 frames: update", a0.hash(), "step", a1.hash(), "loop", a2.hash())
    s.check(same_step == FRAMES, "arena: step == update every frame (" + String(same_step) + " / " + String(FRAMES) + ")")
    s.check(same_loop == FRAMES, "arena: FrameLoop.advance at 60 Hz == update every frame (" + String(same_loop) + " / " + String(FRAMES) + ")")

    # --- Frontier: the same
    var w0 = Frontier()
    var w1 = FrontierMode()
    var w2 = FrontierMode()
    var lw = FrameLoop()
    same_step = 0
    same_loop = 0
    for f in range(FRAMES):
        var it = script(f, False)
        w0.update(it, dt60)
        w1.step(it, dt60)
        _ = lw.advance(w2, it, dt60)
        if w1.hash() == w0.hash():
            same_step += 1
        if w2.hash() == w0.hash():
            same_loop += 1
    print("frontier 600 frames: update", w0.hash(), "step", w1.hash(), "loop", w2.hash())
    s.check(same_step == FRAMES, "frontier: step == update every frame (" + String(same_step) + " / " + String(FRAMES) + ")")
    s.check(same_loop == FRAMES, "frontier: FrameLoop.advance at 60 Hz == update every frame (" + String(same_loop) + " / " + String(FRAMES) + ")")

    # --- 144 Hz display, 60 Hz ticks: frames whose drawn camera does not move while the player walks
    var dt144 = 1.0 / 144.0
    for interp in range(2):
        var m = FrontierMode()
        var l = FrameLoop()
        l.interpolate = interp == 1
        var last = l.camera(m).position
        var still = 0
        var walking = 0
        for f in range(144 * 3):
            var it = Intent(Real(1.0) if f >= 72 else Real(0.0), 0, 0, 0, False, False, False)
            _ = l.advance(m, it, dt144)
            _ = l.items(m)
            var c = l.camera(m).position
            if f >= 144:  # one second in: the player is walking at full speed
                walking += 1
                if not moved(last, c):
                    still += 1
            last = c
        print("frontier 144 Hz display, interpolate", interp == 1, ": camera still in", still, "of", walking, "frames")
        if interp == 1:
            s.check(still == 0, "144 Hz with interpolation: the camera moves every frame (" + String(still) + " still)")
        else:
            s.check(still > 0, "144 Hz without interpolation: some frames do not move (" + String(still) + " still), as before #126")

    # --- the hub's 144 Hz CPU budget: advance + items + camera per frame, Frontier walking
    var m = FrontierMode()
    var l = FrameLoop()
    var all_ns = List[Int]()
    var tick_ns = List[Int]()
    for f in range(144 * 4):
        var it = Intent(1.0, 0, 0, 0, False, False, False)
        var t0 = perf_counter_ns()
        var n = l.advance(m, it, dt144)
        _ = l.items(m)
        _ = l.camera(m)
        var t = Int(perf_counter_ns() - t0)
        if f >= 144:
            all_ns.append(t)
            if n > 0:
                tick_ns.append(t)
    var med_all = median(all_ns)
    var med_tick = median(tick_ns)
    print("budget frontier 144 Hz: frames with a tick median", med_tick, "ns; all frames median", med_all, "ns; budget 6944444 ns")
    s.check(len(tick_ns) > 0 and len(tick_ns) < len(all_ns), "144 Hz: some frames run a tick, some do not (" + String(len(tick_ns)) + " of " + String(len(all_ns)) + ")")
    s.finish()

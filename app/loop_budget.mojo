"""The hub's per-frame CPU on the engine's loop (ludens-engine #126): the Frontier walking, `FrameLoop.advance` + the
interpolated `items` + `camera` each display frame, at a display rate against its 60 Hz tick. `scripts/loop_budget.py`
builds this natively and as wasm64 and prints both against the frame budget (6.94 ms at 144 Hz)."""
from frontier.mode import FrontierMode
from game.intent import Intent
from game.loop import FrameLoop
from geometry.vec import Real
from std.time import perf_counter_ns


def _median(mut v: List[Int]) -> Int:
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


def budget(hz: Int, seconds: Int) raises -> Tuple[Int, Int, Int]:
    """(frames with a tick, median ns of those frames, median ns of all frames); the first second is not counted."""
    var m = FrontierMode()
    var l = FrameLoop()
    var all_ns = List[Int]()
    var tick_ns = List[Int]()
    var dt = 1.0 / Float64(hz)
    for f in range(hz * (seconds + 1)):
        var it = Intent(Real(1.0), 0, 0, 0, False, False, False)
        var t0 = perf_counter_ns()
        var n = l.advance(m, it, dt)
        _ = l.items(m)
        _ = l.camera(m)
        var t = Int(perf_counter_ns() - t0)
        if f >= hz:
            all_ns.append(t)
            if n > 0:
                tick_ns.append(t)
    var n_tick = len(tick_ns)
    return (n_tick, _median(tick_ns), _median(all_ns))


@export
def playground_loop_budget(hz: Int32, seconds: Int32, out_ptr: UInt64) abi("C") -> Int32:
    """Write (frames with a tick, median ns of those, median ns of all frames) to `out`; 0 ok, 1 on failure."""
    try:
        var r = budget(Int(hz), Int(seconds))
        var out = Pointer[UInt64, MutUnsafeUntrackedOrigin](unsafe_from_address=Int(out_ptr))
        out.unsafe_offset(0)[] = UInt64(r[0])
        out.unsafe_offset(1)[] = UInt64(r[1])
        out.unsafe_offset(2)[] = UInt64(r[2])
        return 0
    except e:
        print("playground_loop_budget:", e)
        return 1


def main() raises:
    for hz in [60, 144]:
        var r = budget(hz, 3)
        print("native budget hz", hz, "tick_frames", r[0], "tick_ns", r[1], "all_ns", r[2])

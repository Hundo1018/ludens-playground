# Step 8 (docs/design/step8-netcode.md), native: the Frontier's simulation over ludens-core's SnapshotServer and
# SnapshotClient, through SimLink (latency, jitter, loss), converges to the server's state and the reference run's hash;
# and a lag-compensated shot is tested against the targets as the shooter saw them.
from harness.runner import Suite
from gameplay.netcode import PlayerInput
from app.net_frontier import FrontierSim, TargetScene, shot_hits, run_session, run_shot_session, NP
from geometry.vec import Real


def main() raises:
    var s = Suite("frontier_net_native")
    var T = 120

    var a = run_session(3, 0, Real(0), UInt64(11), T)
    s.check(a[0], "clean link (latency 3): every client reaches tick " + String(T) + " in " + String(a[3]) + " frames")
    s.check(a[1], "clean link: every client and the server equal the reference run's hash")

    var b = run_session(4, 3, Real(0.1), UInt64(2026), T)
    s.check(b[0], "jitter 3 and 10 % loss: every client still reaches tick " + String(T) + " (" + String(b[3]) + " frames)")
    s.check(b[1], "jitter 3 and 10 % loss: every client and the server equal the reference run's hash")
    print("NET check", b[2])

    # Lag-compensated shots over the link: client 0 shoots at player 1 while showing an older tick (latency), and the
    # server tests the shot at that tick (compensated) and at its own current tick (not compensated).
    var lag = run_shot_session(4, 3, Real(0.1), UInt64(2026), T)
    print("shot over the lossy link: client 0 shows tick", lag.seen, "server at", lag.now, "| player 1 ahead:", lag.ahead_seen, "mm then", lag.ahead_now, "mm, off the line by", lag.off_now, "mm at", lag.now)
    s.check(lag.found, "a shot frame exists: client 0 shows an older tick and player 1 has left the shot's line since")
    s.check(lag.found and lag.seen < lag.now, "the shooter's view is behind the server (latency is in the shot)")
    s.check(lag.found and lag.hit_seen, "rewind_ray_cast at the seen tick (the compensated shot) hits player 1's collider")
    s.check(lag.found and not lag.hit_now, "the same shot tested at the server's current tick misses: without compensation the hit is lost")

    # Lag-compensated hits through ludens-core's rewind_ray_cast: the shooter (player 1) stands at the origin; target 0
    # walks sideways along +x at 100 mm per tick, 3000 mm ahead. The shooter sees tick 4 (its latency), when the target
    # is at x = 400 mm, and aims there; by tick 10 it is at x = 1000 mm, 1000 mm off the line, past its 400 mm half width.
    var ts = TargetScene(2, 8)
    for t in range(11):
        var xs = List[Int]()
        var zs = List[Int]()
        xs.append(100 * t)
        zs.append(3000)
        xs.append(0)
        zs.append(0)
        ts.record(t, xs, zs)
    s.check(shot_hits(ts, 4, 1, 0, 0, 0, 400, 3000), "a shot at the tick the shooter saw (4) hits the target's collider there")
    s.check(not shot_hits(ts, 10, 1, 0, 0, 0, 400, 3000), "the same shot tested at the current tick (10) misses")
    # the shooter's own collider is ignored: a shot from inside it still reaches the target
    s.check(shot_hits(ts, 10, 1, 0, 0, 0, 1000, 3000), "the shooter's own collider does not stop its shot (tick 10, aimed at x = 1000 mm)")
    # a third collider in the line takes the hit first
    var ts3 = TargetScene(3, 8)
    var bx = List[Int]()
    var bz = List[Int]()
    bx.append(0)
    bz.append(3000)
    bx.append(0)
    bz.append(0)
    bx.append(0)
    bz.append(1500)
    ts3.record(0, bx, bz)
    s.check(not shot_hits(ts3, 0, 1, 0, 0, 0, 0, 3000), "a player standing in the line takes the shot, not the target behind it")
    # capacity 8 and ticks 0..10 recorded: tick 2 shares slot 2 with tick 10, so it has left the ring
    var raised = False
    try:
        _ = shot_hits(ts, 2, 1, 0, 0, 0, 400, 3000)
    except:
        raised = True
    s.check(raised, "a shooter older than the history (tick 2 after tick 10) is refused, not tested against the wrong pose")
    s.finish()

# tier: unit
"""Step 8 prediction-error bound (docs/frontier_plan.md line 430), natively: SimLink(9, 2, 0.0, 55) (about 150 ms, no
loss), 600 ticks, the walk stops at tick 540. Per snapshot tick, the predicted client's player-0 x must be within
750 mm of the server's truth at the same tick; after 60 idle ticks within 10 mm; at T, player 0's tick, x and z and the
whole world hash equal the server's. The predicted sim reconciles with each snapshot and replays its own inputs. The
shown client must trail the predicted sim by more than 500 mm. The 9-tick rewind: a shot aimed at the target as the
shooter saw it hits, and the same shot at the server's current tick misses (run_shot_session, the same link).
The measured numbers are printed, not tuned to the bound.
"""
from harness.runner import Suite
from app.net_predict import run_predict, run_predict_coupled, run_predict_coupled_dr, PREDICT_T, PREDICT_SEED, SEEN_HISTORY
from app.net_frontier import run_shot_session
from geometry.vec import Real


def main() raises:
    var s = Suite("net_predict_native")
    var r = run_predict(9, 2, Real(0.0), PREDICT_SEED, PREDICT_T)
    print("predict: frames", len(r.frames), "ticks checked", r.ticks_checked)
    print("predict: worst per-tick error (mm)", r.worst_predicted_mm, " after idle (mm)", r.worst_idle_mm)
    print("predict: worst shown lag (mm)", r.worst_lag_mm)
    s.check(r.ticks_checked >= 500, "the predicted and truth positions are compared on at least 500 ticks")
    s.check(r.worst_predicted_mm < 750, "per-tick predicted error under 750 mm (got " + String(r.worst_predicted_mm) + ")")
    s.check(r.worst_idle_mm < 10, "predicted error under 10 mm after 60 idle ticks (got " + String(r.worst_idle_mm) + ")")
    s.check(r.p0_equal_at_end, "player 0 equal to the truth at T (tick, x and z)")
    s.check(r.world_equal_at_end, "the predicted world hash equals the server's at T")
    s.check(r.worst_lag_mm > 500, "the shown client trails the predicted sim (lag over 500 mm)")
    # the hard case: player 0's moves are refused near the others, so its motion depends on them (the coupled sim)
    var c = run_predict_coupled(9, 2, Real(0.0), PREDICT_SEED, PREDICT_T)
    print("coupled, positions now: closest approach (mm)", c.closest_mm)
    print("coupled: refused moves", c.blocks, " worst per-tick error (mm)", c.worst_predicted_mm, " after idle (mm)", c.worst_idle_mm)
    s.check(c.blocks > 0, "player 0's moves are refused near the others (" + String(c.blocks) + " refused)")
    s.check(c.worst_predicted_mm > 0, "the coupled predicted error is above zero: the bound now tests something")
    # the bound is reported, not asserted: under coupling the predicted client, which cannot see the others' inputs,
    # misses it. The number stands as measured (docs/PLAN.md, step 8).
    var verdict = "MET" if c.worst_predicted_mm < 750 else "NOT MET"
    print("coupled: 750 mm bound", verdict, "at", c.worst_predicted_mm, "mm")
    s.check(c.worst_idle_mm < 10, "coupled error under 10 mm after 60 idle ticks (got " + String(c.worst_idle_mm) + ")")
    s.check(c.world_equal_at_end, "coupled: the world hash equals the server's at T")
    s.check(c.p0_equal_at_end, "coupled: player 0 equals the server at T")
    # the same coupled run with dead reckoning for the remote players: their velocity from the last two snapshots
    var d = run_predict_coupled_dr(9, 2, Real(0.0), PREDICT_SEED, PREDICT_T)
    print("coupled, dead reckoning: refused moves", d.blocks, " worst per-tick error (mm)", d.worst_predicted_mm, " after idle (mm)", d.worst_idle_mm)
    var dverdict = "MET" if d.worst_predicted_mm < 750 else "NOT MET"
    print("coupled, dead reckoning: 750 mm bound", dverdict, "at", d.worst_predicted_mm, "mm")
    s.check(d.worst_idle_mm < 10, "dead reckoning: error under 10 mm after 60 idle ticks (got " + String(d.worst_idle_mm) + ")")
    s.check(d.world_equal_at_end, "dead reckoning: the world hash equals the server's at T")
    # #147: the server blocks player 0 by the others where its client saw them when it made the input (the age of its
    # newest snapshot travels with the input), so the predicted client resolves each refused move as the server does;
    # the bound is asserted for this rule on the plan's link and on harder ones, up to the page's slider limits
    var lat: List[Int] = [9, 9, 9, 15, 20, 30]
    var jit: List[Int] = [2, 2, 2, 4, 6, 10]
    var permille: List[Int] = [0, 100, 300, 0, 50, 500]
    for c in range(len(lat)):
        var k = run_predict_coupled(lat[c], jit[c], Real(Float64(permille[c]) / 1000.0), PREDICT_SEED, PREDICT_T, SEEN_HISTORY)
        var link = "SimLink(" + String(lat[c]) + ", " + String(jit[c]) + ", loss " + String(permille[c]) + " permille)"
        print("coupled, seen positions on", link, ": refused moves", k.blocks, " worst per-tick error (mm)", k.worst_predicted_mm, " after idle (mm)", k.worst_idle_mm, " longest replay (ticks)", k.worst_ahead, " closest approach (mm)", k.closest_mm)
        s.check(k.blocks > 0, link + ": player 0's moves are still refused near the others (" + String(k.blocks) + " refused)")
        s.check(k.worst_predicted_mm < 750, link + ": per-tick predicted error under 750 mm (got " + String(k.worst_predicted_mm) + ")")
        s.check(k.worst_idle_mm < 10, link + ": error under 10 mm after 60 idle ticks (got " + String(k.worst_idle_mm) + ")")
        s.check(k.world_equal_at_end and k.p0_equal_at_end, link + ": the world hash and player 0 equal the server's at T")
    var shot = run_shot_session(9, 2, Real(0.0), PREDICT_SEED, PREDICT_T)
    print("shot at 9 ticks: found", shot.found, "shooter sees tick", shot.seen, "server at", shot.now)
    s.check(shot.found, "a shot frame exists at 9 ticks: the shooter sees an older tick and the target has moved")
    s.check(shot.found and shot.seen < shot.now, "the shooter's view is behind the server by the link")
    s.check(shot.found and shot.hit_seen, "the compensated shot hits the target at the tick the shooter saw")
    s.check(shot.found and not shot.hit_now, "the same shot at the server's current tick misses")
    s.finish()

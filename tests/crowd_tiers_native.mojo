# Crowd tiers with hysteresis (#155, app/crowd_tiers.mojo): budgets at every crowd size, the nearest first, a slot changes
# hands only when the other member is 20 % closer, and a camera that shakes across the boundaries does not make members
# trade tiers. The stateless ranking (a fresh CrowdTiers each frame) runs on the same input to show the test can fail.
from std.math import cos, sin, sqrt
from harness.runner import Suite
from app.crowd_tiers import CrowdTiers, Tier, NEAR_TIER, MID_TIER, BINS_PER_M


def everyone(n: Int) -> List[Int]:
    var out = List[Int]()
    for k in range(n):
        out.append(k)
    return out^


def distances(n: Int, ex: Float64, ez: Float64) -> List[Float64]:
    """n members on a 40 m square (a fixed scatter), seen from (ex, ez)."""
    var out = List[Float64]()
    for k in range(n):
        var x = Float64((k * 7919) % 4001) / 100.0 - 20.0
        var z = Float64((k * 6101) % 3989) / 100.0 - 20.0
        out.append(sqrt((x - ex) * (x - ex) + (z - ez) * (z - ez)))
    return out^


def changes(a: List[Tier], b: List[Tier]) -> Int:
    var n = 0
    for k in range(len(a)):
        if a[k] != b[k]:
            n += 1
    return n


def held(tiers: List[Tier], slot: Tier) -> Int:
    var n = 0
    for t in tiers:
        if t == slot:
            n += 1
    return n


def main() raises:
    var s = Suite("crowd_tiers_native")

    var budgets = True
    var nearest = True
    var complete = True
    for n in [0, 1, 39, 40, 41, 159, 160, 161, 2000, 4096]:
        var t = CrowdTiers()
        var d = distances(n, 3.0, 25.0)
        t.rank(d)
        var order = t.draw_order(everyone(n))
        budgets = budgets and t.near == min(n, NEAR_TIER) and t.mid == min(max(n - NEAR_TIER, 0), MID_TIER) and t.near + t.mid + t.far == n
        var seen = List[Int](length=n, fill=0)
        for k in order:
            seen[k] += 1
        for c in seen:
            complete = complete and c == 1
        complete = complete and len(order) == n
        # the farthest of a tier is no farther than the nearest of the next one, to one bin
        var far_of = [0.0, 0.0]
        var near_of = [1e9, 1e9]
        for i in range(len(order)):
            var dk = d[order[i]]
            if i < t.near:
                far_of[0] = max(far_of[0], dk)
            elif i < t.near + t.mid:
                near_of[0] = min(near_of[0], dk)
                far_of[1] = max(far_of[1], dk)
            else:
                near_of[1] = min(near_of[1], dk)
        for b in range(2):
            nearest = nearest and far_of[b] <= near_of[b] + 1.0 / Float64(BINS_PER_M)
    s.check(budgets, "0 to 4096 members: near is min(n, 40), mid the next 120, far the rest")
    s.check(complete, "every member in view is in the order once")
    s.check(nearest, "a new crowd is ranked nearest first, to 1/16 m")

    # one slot, one challenger: 40 members at 10 m hold the near tier
    var t = CrowdTiers()
    var d = List[Float64](length=41, fill=10.0)
    d[40] = 20.0
    t.rank(d)
    s.check(t.tier[40] == .mid, "the farthest of 41 is mid")
    d[40] = 8.2
    t.rank(d)
    s.check(t.tier[40] == .mid and held(t.tier, .near) == 40, "a member 18 % closer than the holders does not take a near slot")
    d[40] = 7.8
    t.rank(d)
    s.check(t.tier[40] == .near and held(t.tier, .near) == 40, "a member 22 % closer does, and one holder leaves")
    d[40] = 12.2
    t.rank(d)
    s.check(t.tier[40] == .near, "it keeps the slot at 22 % farther than the member it replaced")
    d[40] = 13.0
    t.rank(d)
    s.check(t.tier[40] == .mid, "and gives it back at 30 % farther")

    # ties and the last bin: all members at one distance, and all past 64 m, then a change smaller than HOLD
    var still = True
    for far in [5.0, 500.0]:
        var u = CrowdTiers()
        u.rank(List[Float64](length=2000, fill=far))
        var first = u.tier.copy()
        var closer = List[Float64](length=2000, fill=far)
        for k in range(1000, 2000):
            closer[k] = far * 0.95
        u.rank(closer)
        still = still and changes(first, u.tier) == 0 and held(u.tier, .near) == NEAR_TIER and held(u.tier, .mid) == MID_TIER
    s.check(still, "2000 members at one distance (5 m, 500 m) keep their tiers when the half without a slot comes 5 % closer")

    # the view decides what is drawn, not who holds a slot
    var v = CrowdTiers()
    v.rank(distances(2000, 0.0, 0.0))
    var all_tiers = v.tier.copy()
    var odd = List[Int]()
    for k in range(1, 2000, 2):
        odd.append(k)
    var drawn = v.draw_order(odd)
    s.check(changes(all_tiers, v.tier) == 0 and len(drawn) == 1000 and v.near + v.mid + v.far == 1000 and v.near < NEAR_TIER,
        "half the crowd in view: 1000 drawn, " + String(v.near) + " near, " + String(v.mid) + " mid, no tier changes")
    _ = v.draw_order(List[Int]())
    s.check(v.near + v.mid + v.far == 0 and changes(all_tiers, v.tier) == 0, "nobody in view: none drawn, the tiers stay")
    v.rank(distances(12, 0.0, 0.0))
    s.check(len(v.tier) == 12 and held(v.tier, .near) == 12, "a crowd of another size starts afresh")

    # a camera that shakes by 0.1 m about a point, 300 frames, 2000 members: distances swing by up to 0.2 m, less than
    # HOLD of the near boundary's 3.6 m
    var kept = CrowdTiers()
    var fresh_prev = List[Tier]()
    var held_changes = 0
    var fresh_changes = 0
    for f in range(300):
        var a = 2.1 * Float64(f)
        var dd = distances(2000, 3.0 + 0.1 * cos(a), 12.0 + 0.1 * sin(a))
        var before = kept.tier.copy()
        kept.rank(dd)
        var fresh = CrowdTiers()
        fresh.rank(dd)
        if f > 0:
            held_changes += changes(before, kept.tier)
            fresh_changes += changes(fresh_prev, fresh.tier)
        fresh_prev = fresh.tier.copy()
    s.check(held_changes <= 40, "a 0.1 m shake settles: " + String(held_changes) + " tier changes in 300 frames")
    s.check(fresh_changes > 20 * held_changes + 1000, "the same input without memory: " + String(fresh_changes) + " tier changes")

    # a walk of 16 m through the crowd and back: members go near and far again
    var w = CrowdTiers()
    var up = 0
    var down = 0
    for f in range(600):
        var z = 8.0 - 16.0 * (Float64(f) / 300.0 if f < 300 else 2.0 - Float64(f) / 300.0)
        var before = w.tier.copy()
        w.rank(distances(2000, 0.0, z))
        budgets = budgets and held(w.tier, .near) == NEAR_TIER and held(w.tier, .mid) == MID_TIER
        for k in range(len(before)):
            if before[k] == .far and w.tier[k] == .mid:
                up += 1
            if before[k] == .mid and w.tier[k] == .far:
                down += 1
    s.check(budgets and up > 100 and up == down, "a walk through the crowd: " + String(up) + " far to mid, " + String(down) + " mid to far, budgets kept")
    s.finish()

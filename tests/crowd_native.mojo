# Step 7 (docs/PLAN.md) and W4: the crowd as ecs entities, walking round four corners
# in lanes and keeping apart (#183). Checks:
# members loop (every member arrives at corners, none gathers at the centre, all stay on the floor); the sparse-set and
# naive backends agree exactly; a switch in the middle of a run does not change the result.
from std.math import cos, pi, sqrt
from harness.runner import Suite
from geometry.vec import Real, Vec3
from app.crowd import CrowdRow, SPEED, TURN, new_crowd
from frontier.world import Frontier, StaticBox


def mean_distance(rows: List[CrowdRow]) -> Real:
    var s = Real(0)
    for r in rows:
        s += sqrt(r.x * r.x + r.z * r.z)
    return s / Real(len(rows))


def by_member(rows: List[CrowdRow]) -> List[CrowdRow]:
    """Sorted by member number, so two backends' rows compare index by index."""
    var out = rows.copy()
    for i in range(len(out)):
        for j in range(i + 1, len(out)):
            if out[j].member < out[i].member:
                var t = out[i]
                out[i] = out[j]
                out[j] = t
    return out^


def same(a: List[CrowdRow], b: List[CrowdRow]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i].member != b[i].member or a[i].x != b[i].x or a[i].z != b[i].z or any(a[i].heading.ne(b[i].heading)):
            return False
    return True


def check_all_walk(mut s: Suite, n: Int, boxes: List[StaticBox], ticks: Int) raises:
    """#181: every member starts on the floor, outside every pillar, at a spot of its own, and walks: over the last 120 of
    `ticks` ticks nobody stands. A free walker covers 2.8 m in them. Since #183 a member gives way to others: up to 200
    members everybody still makes nine tenths of that, in a larger crowd a quarter; check_apart limits how many are slow and for how long."""
    var c = new_crowd(n, boxes)
    var start = by_member(c.positions())
    var off = 0
    var shared = 0
    var spots = Dict[Int, Int]()
    for r in start:
        if not c.mesh.find_span(Vec3(r.x, Real(0), r.z, Real(0))):
            off += 1
        for b in boxes:
            if abs(r.x - b.c[0]) < b.h[0] and abs(r.z - b.c[2]) < b.h[2]:
                off += 1
        var key = Int(Float64(r.x) * 100.0 + 5000.5) * 10000 + Int(Float64(r.z) * 100.0 + 5000.5)
        if key in spots:
            shared += 1
        spots[key] = 1
    s.check(len(start) == n and off == 0, String(t"{n} members: every one starts on the walkable floor ({off} do not)"))
    s.check(shared == 0, String(t"{n} members: no two start at the same spot ({shared} do)"))
    for _ in range(ticks - 120):
        c.step(Real(1.0 / 60.0))
    var way = List[Real](length=n, fill=Real(0))
    var last = c.positions()
    for _ in range(120):
        c.step(Real(1.0 / 60.0))
        var now = c.positions()
        for k in range(n):
            var dx = now[k].x - last[k].x
            var dz = now[k].z - last[k].z
            way[k] += sqrt(dx * dx + dz * dz)
        last = now^
    var walking = 0
    var least = Real(1e9)
    for w in way:
        least = min(least, w)
        if w > (Real(2.5) if n <= 200 else Real(0.7)):
            walking += 1
    s.check(walking == n, String(t"{n} members: {walking} walk, ticks {ticks - 120} to {ticks} (the least way {least} m of 2.8)"))


def check_apart(mut s: Suite, n: Int, boxes: List[StaticBox], naive: Bool = False) raises -> List[CrowdRow]:
    """#183, over 40 s: in every second at most 1 % of the members (2 % past 2,000) have a neighbour within 0.3 m, in the last 20 s at most
    5 % move less than 0.7 m in a second and nobody does so for 5 s in a row, the crowd walks at 1.25 m/s or more, everybody
    stays on the walkable floor and nobody goes faster than SPEED. Every tick, everybody walks the way they face and turns no
    faster than TURN. Returns the members after 40 s."""
    var c = new_crowd(n, boxes)
    if naive:
        c.switch()
    var close = 0
    var still = 0
    var off = 0
    var fast = 0
    var aside = 0
    var spun = 0
    var turn = cos(TURN * Real(1.001 * pi / 180.0 / 60.0))
    var way = 0.0
    var stands = List[Int](length=n, fill=0)  # seconds in a row a member barely moves
    var longest = 0
    var last = c.positions()
    for sec in range(1, 41):
        var tick = c.positions()
        for _ in range(60):
            c.step(Real(1.0 / 60.0))
            var now = c.positions()
            for k in range(n):
                var dx = now[k].x - tick[k].x
                var dz = now[k].z - tick[k].z
                var d = sqrt(dx * dx + dz * dz)
                way += Float64(d)
                fast += Int(d > SPEED * Real(1.001 / 60.0))
                # pushed along a wall a member goes where the floor lets it; the rounding of a place is a few micrometres
                var h = now[k].heading
                aside += Int(d > Real(0.2 / 60.0) and dx * h[0] + dz * h[1] < d * Real(0.999))
                spun += Int(h[0] * tick[k].heading[0] + h[1] * tick[k].heading[1] < turn)
            tick = now^
        var close_now = 0
        var still_now = 0
        for i in range(n):
            for j in range(n):
                var dx = tick[i].x - tick[j].x
                var dz = tick[i].z - tick[j].z
                if i != j and dx * dx + dz * dz < Real(0.09):
                    close_now += 1
                    break
            var mx = tick[i].x - last[i].x
            var mz = tick[i].z - last[i].z
            var stood = mx * mx + mz * mz < Real(0.49)
            still_now += Int(stood)
            stands[i] = stands[i] + 1 if stood else 0
            longest = max(longest, stands[i])
            off += Int(not c.mesh.find_span(Vec3(tick[i].x, Real(0), tick[i].z, Real(0))))
            for b in boxes:
                off += Int(abs(tick[i].x - b.c[0]) < b.h[0] and abs(tick[i].z - b.c[2]) < b.h[2])
        close = max(close, close_now)
        if sec > 20:
            still = max(still, still_now)
        last = tick^
    var allowed = n // 100 if n <= 2000 else n // 50  # #183 sets 1 % up to 2,000; 4,096 have 0.35 m2 each
    s.check(close <= allowed, String(t"{n} members, 40 s: at most {close} with a neighbour within 0.3 m in any second ({allowed} allowed)"))
    s.check(still * 20 <= n, String(t"{n} members, 40 s: at most {still} barely move in any of the last 20 s (5 % allowed)"))
    s.check(longest < 5, String(t"{n} members, 40 s: nobody barely moves for 5 s in a row (at most {longest} s)"))
    var speed = way / Float64(n * 40)
    s.check(speed >= 1.25, String(t"{n} members, 40 s: {speed} m/s on average (1.25 or more; a free walker has 1.4)"))
    s.check(off == 0, String(t"{n} members, 40 s: {off} times somebody off the walkable floor or in a pillar"))
    s.check(aside * 1000 <= n * 2400, String(t"{n} members, 40 s: {aside} steps of {n * 2400} not along the heading (0.1 % allowed, at the pillars)"))
    s.check(spun == 0, String(t"{n} members, 40 s: {spun} turns faster than {TURN} degrees a second"))
    s.check(fast == 0, String(t"{n} members, 40 s: {fast} times a step longer than a walker's"))
    return by_member(last)


def main() raises:
    var s = Suite("crowd_native")
    var dt = Real(1.0 / 60.0)

    var f = Frontier()
    var pillars = f.static_boxes(-20.0, -20.0, 20.0, 20.0, 1.0)
    var sparse = new_crowd(64, pillars)
    for _ in range(2400):
        sparse.step(dt)
    var d1 = mean_distance(sparse.positions())
    s.check(sparse.arrivals >= 64, "every member reaches a corner in 40 s: " + String(sparse.arrivals) + " arrivals")
    s.check(d1 > Real(5.0), "members loop, they do not gather at the centre: mean distance " + String(d1) + " m after 40 s")
    var inside = True
    for r in sparse.positions():
        if abs(r.x) > Real(20.0) or abs(r.z) > Real(20.0):
            inside = False
    s.check(inside, "every member stays on the floor (inside 20 m on each axis)")
    var in_pillar = 0
    for r in sparse.positions():
        for b in pillars:
            if abs(r.x - b.c[0]) < b.h[0] + Real(0.3) and abs(r.z - b.c[2]) < b.h[2] + Real(0.3):
                in_pillar += 1
    s.check(in_pillar == 0, "no member stands inside a hub pillar after 40 s (" + String(in_pillar) + " inside)")
    s.check(len(sparse.positions()) == 64, "all 64 members are entities after the walk")

    # Parity: the naive backend, from the same start, ends in the same state.
    var naive = new_crowd(64, pillars)
    naive.switch()
    for _ in range(2400):
        naive.step(dt)
    s.check(same(by_member(sparse.positions()), by_member(naive.positions())), "sparse-set and naive backends agree exactly after 2400 ticks")

    # A switch mid-run: 150 ticks on one backend, switch, 150 more; the same as 300 ticks on one backend.
    var mixed = new_crowd(64, pillars)
    for _ in range(1200):
        mixed.step(dt)
    mixed.switch()
    for _ in range(1200):
        mixed.step(dt)
    s.check(same(by_member(sparse.positions()), by_member(mixed.positions())), "a backend switch at tick 1200 leaves the crowd where it was")
    s.check(mixed.backend_name() == "naive", "the switch made naive the live backend")

    # #183: apart, moving and on the floor; the crowded ones on both backends, whose entities come in different orders.
    for n in [2, 64, 200, 500, 1000, 4096]:
        _ = check_apart(s, n, pillars)
    s.check(same(check_apart(s, 2000, pillars), check_apart(s, 2000, pillars, naive=True)), "2,000 members: the backends agree exactly after 40 s")
    _ = check_apart(s, 2000, List[StaticBox]())
    # Two wide pillars near each other (scripts/crowd_methods.py, seed 4): members used to turn on the spot before them.
    var near = List[StaticBox]()
    near.append(StaticBox(Vec3(2.33, 1.5, -14.51, 0.0), Vec3(0.86, 1.5, 0.86, 0.0)))
    near.append(StaticBox(Vec3(4.57, 1.5, -9.24, 0.0), Vec3(0.65, 1.5, 0.65, 0.0)))
    _ = check_apart(s, 200, near)

    # #181: who walks, from the smallest crowd to the largest the page takes (4096) and past it, where the 0.3 m points start. 268 and 432 are the first members the old
    # placement put inside a pillar's hole and off the floor.
    for n in [1, 16, 17, 200, 268, 269, 432, 433, 500, 1000, 2000, 4096, 5000]:
        check_all_walk(s, n, pillars, 120)
    check_all_walk(s, 2000, pillars, 2400)
    check_all_walk(s, 2000, List[StaticBox](), 120)
    # a pillar 1.9 m wide round a start spot: the navmesh has floor in it
    var wide = List[StaticBox]()
    wide.append(StaticBox(Vec3(6.0, 1.5, 3.6, 0.0), Vec3(0.95, 1.5, 0.95, 0.0)))
    check_all_walk(s, 500, wide, 120)
    # The members before the first pillar stay where the recorded runs of up to 200 had them.
    var moved = 0
    for r in new_crowd(268, pillars).positions():
        var k = r.member
        if r.x != Real(Float64(k % 16) - 8.0) * Real(1.2) or r.z != Real(Float64(k // 16) * 1.2) - Real(12.0):
            moved += 1
    s.check(moved == 0, String(t"members 0 to 267 start on the 16 wide grid ({moved} do not)"))
    var refused = False
    try:
        _ = new_crowd(100000, pillars)
    except e:
        refused = "has room for" in String(e)
    s.check(refused, "a crowd the floor has no room for is refused, not stacked")
    s.finish()

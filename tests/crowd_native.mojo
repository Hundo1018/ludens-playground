# Step 7 (docs/PLAN.md) and W4: the crowd as ecs entities, moved by the engine's flow fields round four corners. Checks:
# members loop (every member arrives at corners, none gathers at the centre, all stay on the floor); the sparse-set and
# naive backends agree exactly; a switch in the middle of a run does not change the result.
from std.math import sqrt
from harness.runner import Suite
from geometry.vec import Real, Vec3
from app.crowd import CrowdState, CrowdRow
from frontier.world import Frontier, StaticBox


def mean_distance(rows: List[CrowdRow]) -> Real:
    var s = Real(0)
    for r in rows:
        s += sqrt(r.x * r.x + r.z * r.z)
    return s / Real(len(rows))


def by_offset(rows: List[CrowdRow]) -> List[CrowdRow]:
    """Sorted by offset (offsets are unique), so two backends' rows compare index by index."""
    var out = rows.copy()
    for i in range(len(out)):
        for j in range(i + 1, len(out)):
            if out[j].offset < out[i].offset:
                var t = out[i]
                out[i] = out[j]
                out[j] = t
    return out^


def same(a: List[CrowdRow], b: List[CrowdRow]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i].offset != b[i].offset or a[i].x != b[i].x or a[i].z != b[i].z:
            return False
    return True


def check_all_walk(mut s: Suite, n: Int, boxes: List[StaticBox], ticks: Int) raises:
    """#181: every member starts on the floor, outside every pillar, at a spot of its own, and walks: over the last 120 of
    `ticks` ticks each covers the way of a walker (2.8 m; a corner taken in one tick may cost a little)."""
    var c = CrowdState(n, boxes)
    var start = by_offset(c.positions())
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
        if w > Real(2.7):
            walking += 1
    s.check(walking == n, String(t"{n} members: {walking} walk, ticks {ticks - 120} to {ticks} (the least way {least} m of 2.8)"))


def main() raises:
    var s = Suite("crowd_native")
    var dt = Real(1.0 / 60.0)

    var f = Frontier()
    var pillars = f.static_boxes(-20.0, -20.0, 20.0, 20.0, 1.0)
    var sparse = CrowdState(64, pillars)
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
    var naive = CrowdState(64, pillars)
    naive.switch()
    for _ in range(2400):
        naive.step(dt)
    s.check(same(by_offset(sparse.positions()), by_offset(naive.positions())), "sparse-set and naive backends agree exactly after 2400 ticks")

    # A switch mid-run: 150 ticks on one backend, switch, 150 more; the same as 300 ticks on one backend.
    var mixed = CrowdState(64, pillars)
    for _ in range(1200):
        mixed.step(dt)
    mixed.switch()
    for _ in range(1200):
        mixed.step(dt)
    s.check(same(by_offset(sparse.positions()), by_offset(mixed.positions())), "a backend switch at tick 1200 leaves the crowd where it was")
    s.check(mixed.backend_name() == "naive", "the switch made naive the live backend")

    # #181: who walks, from the smallest crowd to the largest the page takes (4096) and past it, where the 0.3 m points start. 268 and 432 are the first members the old
    # placement put inside a pillar's hole and off the floor.
    for n in [1, 16, 17, 200, 268, 269, 432, 433, 500, 1000, 2000, 4096, 5000]:
        check_all_walk(s, n, pillars, 120)
    check_all_walk(s, 2000, pillars, 2400)
    check_all_walk(s, 2000, List[StaticBox](), 120)
    # The members before the first pillar stay where the recorded runs of up to 200 had them.
    var moved = 0
    for r in CrowdState(268, pillars).positions():
        var k = r.offset // 7
        if r.x != Real(Float64(k % 16) - 8.0) * Real(1.2) or r.z != Real(Float64(k // 16) * 1.2) - Real(12.0):
            moved += 1
    s.check(moved == 0, String(t"members 0 to 267 start on the 16 wide grid ({moved} do not)"))
    var refused = False
    try:
        _ = CrowdState(100000, pillars)
    except e:
        refused = "has room for" in String(e)
    s.check(refused, "a crowd the floor has no room for is refused, not stacked")
    s.finish()

"""What the page drew for each crowd member, for scripts/crowd_tier_check.mjs (#155) and scripts/crowd_walk_check.mjs
(#183): the tier, the position, the heading and a few skinned vertices, computed from the palette the frame uses. Off unless a
check asks for it (playground_host_crowd_probe).

A tier change must not show, so the check compares what is seen: the same vertices of the same member in two frames. One
vertex per joint (the one that joint moves most) covers hands, feet and head without skinning all 3,273, and the heel and
ball of each sole show whether a planted foot stays where it is."""
from geometry.vec import Real, Vec2
from app.assets import Character
from app.crowd_tiers import CrowdTiers
from app.gait import foot_vertices, skinned
from app.heading import turned_by, yaw_of
from app.motion_match import FEET_A, FEET_B
from app.crowd import CrowdRow

comptime PROBE_HEAD = 6  # floats before a member's vertices: tier, x, z, palette base (-1 not drawn), heading x, z


def _up(c: Character, v: Int) -> Float32:
    """A vertex's height in CesiumMan's own file, whose z points up and whose x points forward."""
    return c.positions[3 * v + 2]


def _ahead(c: Character, v: Int) -> Float32:
    return c.positions[3 * v]


def probe_vertices(c: Character) -> List[Int]:
    """The heel and the ball of each foot's sole (left heel, left ball, right heel, right ball), then one vertex per joint: the
    one with the largest weight for it (the first of equals); a joint that moves no vertex has none."""
    var out = List[Int]()
    for toe in [FEET_A, FEET_B]:
        var foot = foot_vertices(c, toe)
        var low = Float32(1e9)
        for v in foot:
            low = min(low, _up(c, v))
        var heel = -1
        var ball = -1
        for v in foot:
            if _up(c, v) > low + Float32(0.01):
                continue
            if heel < 0 or _ahead(c, v) < _ahead(c, heel):
                heel = v
            if ball < 0 or _ahead(c, v) > _ahead(c, ball):
                ball = v
        out.append(heel)
        out.append(ball)
    var nv = len(c.positions) // 3
    for j in range(c.joint_count):
        var best = -1
        var most = Float32(0)
        for v in range(nv):
            for k in range(4):
                if Int(c.joints[4 * v + k]) == j and c.weights[4 * v + k] > most:
                    most = c.weights[4 * v + k]
                    best = v
        if best >= 0:
            out.append(best)
    return out^


def probe_rows(
    c: Character, verts: List[Int], palette: List[Float32], rows: List[CrowdRow], drawn: List[Int], bases: List[Int],
    tiers: CrowdTiers, clip_yaw: Real,
) -> List[Float32]:
    """PROBE_HEAD + 3 * len(verts) floats per member, in the crowd's order. `drawn` holds the drawn members' rows and
    `bases` their palette bases. The vertices are in world metres; a member that is not drawn has none."""
    var stride = PROBE_HEAD + 3 * len(verts)
    var out = List[Float32](length=stride * len(rows), fill=0.0)
    for k in range(len(rows)):
        out[stride * k] = Float32(0 if tiers.tier[k] == .near else (1 if tiers.tier[k] == .mid else 2))
        out[stride * k + 3] = -1.0
        out[stride * k + 1] = Float32(rows[k].x)
        out[stride * k + 2] = Float32(rows[k].z)
        out[stride * k + 4] = Float32(rows[k].heading[0])
        out[stride * k + 5] = Float32(rows[k].heading[1])
    for i in range(len(drawn)):
        var o = stride * drawn[i]
        out[o + 3] = Float32(bases[i])
        var turn = yaw_of(rows[drawn[i]].heading) - clip_yaw
        for p in range(len(verts)):
            var at = skinned(c, palette, verts[p], bases[i])
            var on = turned_by(Vec2(at[0], at[2]), turn)
            out[o + PROBE_HEAD + 3 * p] = Float32(rows[drawn[i]].x + on[0])
            out[o + PROBE_HEAD + 3 * p + 1] = Float32(at[1])
            out[o + PROBE_HEAD + 3 * p + 2] = Float32(rows[drawn[i]].z + on[1])
    return out^

"""What the page drew for each crowd member, for scripts/crowd_tier_check.mjs (#155): the tier, the position and a few skinned
vertices, computed from the palette the frame uses. Off unless a check asks for it (playground_host_crowd_probe).

A tier change must not show, so the check compares what is seen: the same vertices of the same member in two frames. One
vertex per joint (the one that joint moves most) covers hands, feet and head without skinning all 3,273."""
from app.assets import Character
from app.crowd_tiers import CrowdTiers
from crowd import CrowdRow

comptime PROBE_HEAD = 4  # floats before a member's vertices: tier, x, z, palette base (-1 not drawn)


def probe_vertices(c: Character) -> List[Int]:
    """One vertex per joint: the one with the largest weight for it (the first of equals); a joint that moves no vertex has
    none, so the list can be shorter than the skeleton."""
    var out = List[Int]()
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
    tiers: CrowdTiers,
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
    for i in range(len(drawn)):
        var o = stride * drawn[i]
        out[o + 3] = Float32(bases[i])
        for p in range(len(verts)):
            var v = verts[p]
            for axis in range(3):
                var sum = Float32(0)
                for w in range(4):
                    var m = 16 * (bases[i] + Int(c.joints[4 * v + w]))
                    var at = palette[m + 12 + axis]
                    for d in range(3):
                        at += palette[m + 4 * d + axis] * c.positions[3 * v + d]
                    sum += c.weights[4 * v + w] * at
                out[o + PROBE_HEAD + 3 * p + axis] = sum
            out[o + PROBE_HEAD + 3 * p] += out[o + 1]
            out[o + PROBE_HEAD + 3 * p + 2] += out[o + 2]
    return out^

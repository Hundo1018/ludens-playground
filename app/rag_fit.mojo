"""Audit A2: the knocked-down guard's bodies fitted to CesiumMan's mesh (ludens-core's gameplay.skin_link.fit_group_boxes),
instead of laid out by hand.

The figure has nine bodies over joint groups (`joint_body`, the order app/rag_skin.mojo binds the mesh in): pelvis {0},
torso {1, 2}, head {3, 4}, left thigh {11}, right thigh {12}, left arm {5, 7, 9}, right arm {6, 8, 10}, left shin and
foot {13, 15, 17}, right shin and foot {14, 16, 18}. The hand layout it replaces had six (the right arm in the torso, each
leg one body), and its small boxes held 318 of the mesh's 3,273 vertices; these hold 3,258. The mesh is skinned on the CPU to the standing pose (the slow walk, frame 0, in the figure's frame: y up,
the ground at y 0, as the palette places it), and each body is the axis-aligned box round the vertices its joints own
with weight >= 0.5 (fit_group_boxes with an identity bind pose, so the boxes come out in that frame). The ball joints
sit at the skeleton's own joints: the torso's on joint 1, the head's on joint 3, the thighs' on 11 and 12, the arms'
on 5 and 6, the knees on 13 and 14, each anchor given from both bodies' centres.
"""
from geometry.mat import Mat4, transform_point4
from geometry.vec import Real, Vec3
from embed.ragdoll import RagdollSpec
from gameplay.skin_link import fit_group_boxes
from procedural.anim_graph import Pose
from app.assets import Character
from app.foot_ik import _model_mats
from app.skin_pass import palette_to_mats

comptime RAG_BODIES = 9


def rag_mass(b: Int) -> Float64:
    """The bodies' masses, kg: pelvis 12, torso 16, head 5, thighs 7, arms 4, shins 4 (the hand layout's 12, 20, 5, 7, 7, 4,
    with its torso's 20 split with the right arm, and a shin added to each leg)."""
    if b == 0:
        return 12.0
    if b == 1:
        return 16.0
    if b == 2:
        return 5.0
    if b == 3 or b == 4:
        return 7.0
    return 4.0


def joint_body(j: Int) -> Int:
    """The figure's body a CesiumMan joint follows (see the module comment); -1 for none."""
    if j == 0:
        return 0
    if j == 1 or j == 2:
        return 1
    if j == 3 or j == 4:
        return 2
    if j == 11:
        return 3
    if j == 12:
        return 4
    if j == 5 or j == 7 or j == 9:
        return 5
    if j == 6 or j == 8 or j == 10:
        return 6
    if j == 13 or j == 15 or j == 17:
        return 7
    if j == 14 or j == 16 or j == 18:
        return 8
    return -1


def standing_vertices(c: Character, clip: List[Float32], frame: Int) raises -> List[Vec3]:
    """The mesh skinned on the CPU to the clip frame, in the figure's frame (linear blend skinning, 4 weights)."""
    var model = _model_mats(c, clip, Float64(frame))
    var ibm = palette_to_mats(c.ibm)
    var skin = List[Mat4]()
    for j in range(c.joint_count):
        skin.append(model[j].copy() * ibm[j].copy())
    var out = List[Vec3]()
    var n = len(c.positions) // 3
    for v in range(n):
        var p = Vec3(Real(Float64(c.positions[3 * v])), Real(Float64(c.positions[3 * v + 1])), Real(Float64(c.positions[3 * v + 2])), Real(0))
        var acc = Vec3(0, 0, 0, 0)
        for k in range(4):
            var w = Real(Float64(c.weights[4 * v + k]))
            if w > Real(0):
                acc = acc + transform_point4(skin[Int(c.joints[4 * v + k])], p) * w
        out.append(acc)
    return out^


def fitted_ragdoll_spec(c: Character, clip: List[Float32], frame: Int) raises -> RagdollSpec:
    """The nine-body figure fitted to the mesh in the clip frame's pose (see the module comment)."""
    var verts = standing_vertices(c, clip, frame)
    var idx = List[Int]()
    var w = List[Real]()
    for i in range(len(c.joints)):
        idx.append(Int(c.joints[i]))
        w.append(Real(Float64(c.weights[i])))
    var body_of = List[Int]()
    for j in range(c.joint_count):
        body_of.append(joint_body(j))
    var frame_of: List[Int] = [0, 1, 3, 11, 12, 5, 6, 13, 14]
    var fit = fit_group_boxes(Pose(c.joint_count), verts, idx, w, 4, body_of, frame_of)
    var halves = fit[0].copy()
    var centres = fit[1].copy()
    var s = RagdollSpec()
    for b in range(RAG_BODIES):
        if not (halves[b][0] > 0 and halves[b][1] > 0 and halves[b][2] > 0):
            raise Error("fitted_ragdoll_spec: body " + String(b) + " owns no vertex")
        _ = s.box(centres[b], halves[b], Real(rag_mass(b)))
    var model = _model_mats(c, clip, Float64(frame))
    # (parent body, child body, the skeleton joint between them)
    var links: List[Tuple[Int, Int, Int]] = [(0, 1, 1), (1, 2, 3), (0, 3, 11), (0, 4, 12), (1, 5, 5), (1, 6, 6), (3, 7, 13), (4, 8, 14)]
    for l in links:
        var a = l[0]
        var b = l[1]
        var m = model[l[2]].copy()
        var at = Vec3(m.get(0, 3), m.get(1, 3), m.get(2, 3), Real(0))
        s.ball(a, b, at - centres[a], at - centres[b])
    return s^

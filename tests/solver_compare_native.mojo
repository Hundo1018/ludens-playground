# ludens-core 17.100 (issue #154): the Frontier scenes before and after a solver change. The same program is built against
# two ludens-core checkouts (scripts/solver_compare.py), or run with other solver settings, and prints one `metric NAME
# VALUE` line per measurement; the script puts the runs side by side. Scenes, each in its own Frontier:
#   quarry (B1, W7): the player walks up, the fractured wall and the 2000 kg pendulum are added, 600 ticks (10 s);
#   camp (B2, B3): the rope with its 5 kg ball and the banner, 900 ticks (15 s);
#   ragdoll (B4): a nine-body figure (the masses and joints of app/rag_fit.mojo; boxes sized by hand, since the fitted
#     sizes need the converted CesiumMan asset) pushed over on flat ground, 600 ticks;
#   player: the character standing in the hub, 600 ticks.
# Usage: build/solver_compare_native <iters> <substeps> <par 0|1>
from std.sys import argv
from std.math import sqrt
from geometry.vec import Real, Vec3
from game.intent import Intent
from embed.ragdoll import RagdollSpec
from frontier.world import (
    Frontier, QUARRY_WALL, CAMP_CENTER, STAT_FREE_FRAGMENTS, STAT_FRAGMENTS, STAT_BOB_Z_MM, STAT_ROPE_LEN_PERMILLE,
    STAT_ROPE_SWING_MM, STAT_FLAG_CORNER_MM, STAT_FLAG_PIN_UM, STAT_RAG_PELVIS_MM,
)


def metric(name: String, v: Float64):
    print("metric", name, v)


def setup(mut f: Frontier, iters: Int, substeps: Int, par: Bool) raises:
    f.world.set_solver(iters, substeps)
    f.world.cfg.parallel = par


def speed(f: Frontier, h: Int64) raises -> Float64:
    var v = f.world.state(h).vel
    return Float64(sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]))


def idle() -> Intent:
    return Intent(0.0, 0.0, 0.0, 0.0, False, False, False)


def quarry(iters: Int, substeps: Int, par: Bool) raises:
    var f = Frontier()
    setup(f, iters, substeps, par)
    f.teleport(QUARRY_WALL[0], QUARRY_WALL[2] + 14.0)
    var bob_min_z = Float64(1e9)
    var bob_max_speed = Float64(0)
    for _ in range(600):
        f.fixed_tick(idle(), False)
        if f.pendulum_bob >= 0:
            bob_min_z = min(bob_min_z, Float64(f.stat(STAT_BOB_Z_MM)))
            bob_max_speed = max(bob_max_speed, speed(f, f.pendulum_bob))
    metric("quarry.fragments", Float64(f.stat(STAT_FRAGMENTS)))
    metric("quarry.free_fragments_10s", Float64(f.stat(STAT_FREE_FRAGMENTS)))
    metric("quarry.bob_min_z_mm", bob_min_z)
    metric("quarry.bob_max_speed", bob_max_speed)
    metric("quarry.bob_speed_10s", speed(f, f.pendulum_bob))
    metric("quarry.bob_z_10s_mm", Float64(f.stat(STAT_BOB_Z_MM)))
    print("metric quarry.hash", f.world.hash())


def camp(iters: Int, substeps: Int, par: Bool) raises:
    var f = Frontier()
    setup(f, iters, substeps, par)
    f.teleport(CAMP_CENTER[0] + 3.0, CAMP_CENTER[2] + 3.0)
    var len_max = Float64(-1)
    var len_min = Float64(1e9)
    var pin_max = Float64(-1)
    var swing_max = Float64(-1)
    for t in range(900):
        f.fixed_tick(idle(), False)
        var l = f.stat(STAT_ROPE_LEN_PERMILLE)
        if l >= 0:
            if t >= 60:  # after the first second (the push)
                len_max = max(len_max, Float64(l))
                len_min = min(len_min, Float64(l))
            swing_max = max(swing_max, Float64(f.stat(STAT_ROPE_SWING_MM)))
            pin_max = max(pin_max, Float64(f.stat(STAT_FLAG_PIN_UM)))
    metric("camp.rope_len_permille_max", len_max)
    metric("camp.rope_len_permille_min", len_min)
    metric("camp.rope_swing_max_mm", swing_max)
    metric("camp.rope_swing_15s_mm", Float64(f.stat(STAT_ROPE_SWING_MM)))
    metric("camp.ball_speed_15s", speed(f, f.rope_ball))
    metric("camp.flag_corner_15s_mm", Float64(f.stat(STAT_FLAG_CORNER_MM)))
    metric("camp.flag_pin_max_um", pin_max)
    print("metric camp.hash", f.world.hash())


def figure() -> RagdollSpec:
    """Nine boxes for a 1.75 m figure standing on y = 0, the masses and ball joints of app/rag_fit.mojo."""
    var s = RagdollSpec()
    _ = s.box(Vec3(0.0, 0.95, 0.0, 0.0), Vec3(0.16, 0.10, 0.10, 0.0), 12.0)  # 0 pelvis
    _ = s.box(Vec3(0.0, 1.27, 0.0, 0.0), Vec3(0.18, 0.22, 0.11, 0.0), 16.0)  # 1 torso
    _ = s.box(Vec3(0.0, 1.62, 0.0, 0.0), Vec3(0.10, 0.12, 0.11, 0.0), 5.0)  # 2 head
    _ = s.box(Vec3(-0.09, 0.66, 0.0, 0.0), Vec3(0.07, 0.19, 0.07, 0.0), 7.0)  # 3 left thigh
    _ = s.box(Vec3(0.09, 0.66, 0.0, 0.0), Vec3(0.07, 0.19, 0.07, 0.0), 7.0)  # 4 right thigh
    _ = s.box(Vec3(-0.45, 1.40, 0.0, 0.0), Vec3(0.25, 0.05, 0.05, 0.0), 4.0)  # 5 left arm
    _ = s.box(Vec3(0.45, 1.40, 0.0, 0.0), Vec3(0.25, 0.05, 0.05, 0.0), 4.0)  # 6 right arm
    _ = s.box(Vec3(-0.09, 0.24, 0.02, 0.0), Vec3(0.06, 0.23, 0.08, 0.0), 4.0)  # 7 left shin and foot
    _ = s.box(Vec3(0.09, 0.24, 0.02, 0.0), Vec3(0.06, 0.23, 0.08, 0.0), 4.0)  # 8 right shin and foot
    var c = s.centre.copy()
    # (parent, child, the joint's position in the figure's frame)
    var links: List[Tuple[Int, Int, Vec3]] = [
        (0, 1, Vec3(0.0, 1.05, 0.0, 0.0)), (1, 2, Vec3(0.0, 1.50, 0.0, 0.0)), (0, 3, Vec3(-0.09, 0.85, 0.0, 0.0)),
        (0, 4, Vec3(0.09, 0.85, 0.0, 0.0)), (1, 5, Vec3(-0.20, 1.40, 0.0, 0.0)), (1, 6, Vec3(0.20, 1.40, 0.0, 0.0)),
        (3, 7, Vec3(-0.09, 0.47, 0.0, 0.0)), (4, 8, Vec3(0.09, 0.47, 0.0, 0.0)),
    ]
    for l in links:
        s.ball(l[0], l[1], l[2] - c[l[0]], l[2] - c[l[1]])
    return s^


def ragdoll(iters: Int, substeps: Int, par: Bool) raises:
    var f = Frontier()
    setup(f, iters, substeps, par)
    f.rag_spec = figure()
    var at = Vec3(5.0, 0.0, 5.0, 0.0)
    f.knock_down(at, Vec3(1.0, 0.0, 0.0, 0.0))
    var gap_max = Float64(0)
    var low = Float64(1e9)
    for _ in range(600):
        f.fixed_tick(idle(), False)
        for j in range(len(f.rag_spec.joint_a)):
            var a = f.world.state(f.rag.bodies[f.rag_spec.joint_a[j]])
            var b = f.world.state(f.rag.bodies[f.rag_spec.joint_b[j]])
            var pa = a.pos + a.rot.rotate(f.rag_spec.anchor_a[j])
            var pb = b.pos + b.rot.rotate(f.rag_spec.anchor_b[j])
            var d = pa - pb
            gap_max = max(gap_max, Float64(sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2])))
        for i in range(len(f.rag.bodies)):
            low = min(low, Float64(f.world.state(f.rag.bodies[i]).pos[1]))
    var vmax = Float64(0)
    for i in range(len(f.rag.bodies)):
        vmax = max(vmax, speed(f, f.rag.bodies[i]))
    metric("ragdoll.joint_gap_max_mm", gap_max * 1000.0)
    metric("ragdoll.lowest_centre_mm", low * 1000.0)
    metric("ragdoll.pelvis_10s_mm", Float64(f.stat(STAT_RAG_PELVIS_MM)))
    metric("ragdoll.max_speed_10s", vmax)
    print("metric ragdoll.hash", f.world.hash())


def player(iters: Int, substeps: Int, par: Bool) raises:
    var f = Frontier()
    setup(f, iters, substeps, par)
    for _ in range(60):
        f.fixed_tick(idle(), False)
    var y0 = Float64(f.player_pos()[1])
    var drift = Float64(0)
    for _ in range(600):
        f.fixed_tick(idle(), False)
        drift = max(drift, abs(Float64(f.player_pos()[1]) - y0))
    metric("player.rest_drift_mm", drift * 1000.0)
    print("metric player.hash", f.world.hash())


def main() raises:
    var args = argv()
    var iters = Int(args[1]) if len(args) > 1 else 2
    var substeps = Int(args[2]) if len(args) > 2 else 4
    var par = len(args) > 3 and args[3] == "1"
    quarry(iters, substeps, par)
    camp(iters, substeps, par)
    ragdoll(iters, substeps, par)
    player(iters, substeps, par)

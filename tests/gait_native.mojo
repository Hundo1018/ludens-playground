# How the page's crowd walks (#183): the heading (app/heading.mojo) and the stride taken from CesiumMan's walk clip
# (app/gait.mojo). Needs build/assets/converted/CesiumMan.lcharacter (scripts/build_page.sh).
from std.math import cos, pi, sin, sqrt
from app.assets import parse_character
from app.crowd import CrowdRow, SPEED
from app.gait import CrowdGait, Stride, foot_vertices, skinned, stride_for, PHASE_STEP, WALKS
from app.heading import between, turned, turned_by, yaw_of
from app.motion_match import FEET_A, FEET_B
from geometry.vec import Real, Vec2, Vec3
from harness.runner import Suite


def read_file(path: String) raises -> List[UInt8]:
    with open(path, "r") as f:
        return f.read_bytes()


def check_heading(mut s: Suite):
    var step = Real(3.0 * pi / 180.0)
    var c = cos(step)
    var n = sin(step)
    var h = Vec2(0, 1)
    var ticks = 0
    while h[0] < Real(0.999999) and ticks < 100:
        h = turned(h, Vec2(5, 0), c, n)
        ticks += 1
    s.check(ticks == 30, String(t"90 degrees at 3 a tick take 30 ticks ({ticks})"))
    s.almost(Float64(yaw_of(h)), pi / 2, "a heading of +x is a yaw of 90 degrees", tol=1e-3)
    var back = turned(Vec2(0, 1), Vec2(-1, Real(0.5)), c, n)
    s.check(back[0] < Real(0) and back[1] < Real(1), "it turns the short way, to the right for a way on the right")
    var still = turned(h, Vec2(0), c, n)
    s.check(still[0] == h[0] and still[1] == h[1], "nowhere to go turns nobody")
    var reverse = turned(Vec2(0, 1), Vec2(0, -1), c, n)
    s.almost(Float64(reverse[1]), cos(3.0 * pi / 180.0), "straight behind is a turn like any other, 3 degrees", tol=1e-5)
    var mid = between(Vec2(0, 1), Vec2(1, 0), Real(0.5))
    s.almost(Float64(yaw_of(mid)), pi / 4, "half way between two headings", tol=1e-5)
    var on = turned_by(Vec2(0, 1), yaw_of(mid))
    s.check(abs(on[0] - mid[0]) + abs(on[1] - mid[1]) < Real(1e-5), "turned_by a heading's yaw gives the heading")


def main() raises:
    var s = Suite("gait_native")
    check_heading(s)

    var c = parse_character(read_file("build/assets/converted/CesiumMan.lcharacter"), 101)
    for k in range(min(WALKS, len(c.motion))):
        var one = Stride(c, c.motion[k])
        print("walk", 101 + k, "cycle", one.cycle(), "m in", len(one.at) - 1, "frames,", one.natural, "m/s by the clock; yaw", one.yaw)
    var stride = stride_for(c, SPEED)
    print("the crowd's walk:", stride.natural, "m/s by the clock,", len(stride.poses), "poses of", stride.cycle() / Real(len(stride.poses)), "m")
    s.check(stride.cycle() > Real(0.8) and stride.cycle() < Real(2.0), "a walk cycle is 0.8 to 2 m")
    var rising = True
    for f in range(len(stride.at) - 1):
        rising = rising and stride.at[f + 1] > stride.at[f]
    s.check(rising, "every frame of the walk goes forward")

    # Walk the crowd's own way at four speeds, one after the other: the sole that is on the floor stays there. A vertex is
    # planted while it stays lowest and within 1 cm of its height for 6 ticks (scripts/crowd_walk_check.mjs does the same).
    var soles = foot_vertices(c, FEET_A)
    soles.extend(foot_vertices(c, FEET_B))
    # Half a pose comes on top: a planted foot is drawn up to that far off.
    var half_pose = Float64(stride.cycle()) / Float64(len(stride.poses)) * 0.5 * 10.0
    for speed in [Real(1.4), Real(0.7), Real(0.2), Real(0.0)]:
        var gait = CrowdGait()
        var heading = Vec2(Real(0.6), Real(0.8))
        var slides = List[Float64]()
        var past = List[List[Vec3]]()
        for t in range(240):
            var w = speed * Real(t) / Real(60.0)
            var at = heading * w
            gait.advance([CrowdRow(at[0], at[1], heading, 3)], stride)
            ref pose = stride.poses[stride.pose(gait.walked[0])]
            var now = List[Vec3]()
            for v in soles:
                var p = skinned(c, pose, v)
                var on = turned_by(Vec2(p[0], p[2]), yaw_of(heading) - stride.yaw) + at
                now.append(Vec3(on[0], p[1], on[1], Real(0)))
            past.append(now^)
            if len(past) <= 6:
                continue
            var best = 0
            var low = Real(1e9)
            for v in range(len(soles)):
                var most = Real(-1e9)
                for p in past:
                    most = max(most, p[v][1])
                if most < low:
                    low = most
                    best = v
            var least = Real(1e9)
            for p in past:
                least = min(least, p[best][1])
            if low - least <= Real(0.01):
                var d = past[6][best] - past[0][best]
                slides.append(Float64(sqrt(d[0] * d[0] + d[2] * d[2])) * 10.0)
            _ = past.pop(0)
        sort(slides)
        var median = slides[len(slides) // 2]
        var p95 = slides[len(slides) * 95 // 100]
        print("slide: at", speed, "m/s median", median, "p95", p95, "m/s over", len(slides), "windows")
        s.check(median <= 0.1 * Float64(speed) + half_pose, String(t"at {speed} m/s the planted sole slides at {median} m/s in the median (a tenth of the speed and half a pose allowed)"))
        s.check(p95 <= 0.25 * Float64(speed) + half_pose, String(t"at {speed} m/s, {p95} m/s or less for 95 % (a quarter and half a pose allowed)"))

    var gait = CrowdGait()
    gait.advance([CrowdRow(0, 0, Vec2(0, 1), 0), CrowdRow(0, 0, Vec2(0, 1), 1)], stride)
    s.check(gait.walked[1] == stride.at[PHASE_STEP], "two members start at two places of the stride")
    var before = gait.walked[0]
    gait.advance([CrowdRow(0, 9, Vec2(0, 1), 0), CrowdRow(0, Real(0.5), Vec2(0, 1), 1)], stride)
    s.check(gait.walked[0] == before, "a member put 9 m away has not walked there")
    s.almost(Float64(gait.walked[1]), Float64(stride.at[PHASE_STEP]) + 0.5, "one that went 0.5 m has walked 0.5 m", tol=1e-5)
    gait.advance([CrowdRow(0, 9, Vec2(0, 1), 0), CrowdRow(0, Real(0.5), Vec2(0, 1), 1), CrowdRow(1, 1, Vec2(0, 1), 2)], stride)
    s.check(len(gait.walked) == 3, "a crowd of another size starts anew")
    s.finish()

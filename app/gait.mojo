"""A walk whose feet stay where they are put: the clip is played by the way walked, not by the clock.

A clip that plays in place moves the planted foot backwards under the body. `Stride` reads that motion off the clip's own
vertices, frame by frame: what the foot goes back is what the body must go forward for the foot to rest on the floor. So a
member that has walked w metres shows the frame at which the clip has walked w metres (Unreal calls this distance matching),
and one that is held up takes its steps slower instead of sliding.

`CrowdGait` keeps each member's way walked, from the positions and headings as they are drawn: with frames between two ticks,
a Worker's replies between two snapshots and a crowd that catches up, the legs follow what is seen.

The poses are shared (ludens-engine's PaletteTable): a stride has `Stride.poses` of them, baked once."""
from std.math import atan2, sqrt
from geometry.vec import Real, Vec2, Vec3
from app.assets import Character, pose_palette_blend, pose_palette_clip
from app.crowd import CrowdRow
from app.motion_match import FEET_A, FEET_B

comptime SOLE = Real(0.01)  # metres above the lowest vertex of the planted foot that still count as its sole
comptime POSES = 160  # of a stride, about 1 cm of way apart, so a foot is drawn at most half of that off. They fit the page's
# 4,096 palette matrices (19 each) beside the town's 25 figures, the player's two and the three of the slope and the fall
comptime PHASE_STEP = 7  # clip frames between one member's start and the next's, so neighbours are out of step
comptime WALKS = 3  # the first clips of CesiumMan that loop: walk, slow walk, brisk walk (scripts/build_page.sh)
comptime JUMP = Real(1.0)  # a member that is drawn this far from its last place was put there and did not walk


def skinned(c: Character, palette: List[Float32], v: Int, base: Int = 0) -> Vec3:
    """Vertex v under the pose at matrix `base` of a palette (16 floats a matrix, column-major)."""
    var out = Vec3(0)
    for w in range(4):
        var m = 16 * (base + Int(c.joints[4 * v + w]))
        var weight = c.weights[4 * v + w]
        for axis in range(3):
            var at = palette[m + 12 + axis]
            for d in range(3):
                at += palette[m + 4 * d + axis] * c.positions[3 * v + d]
            out[axis] += Real(weight * at)
    return out


def foot_vertices(c: Character, toe: Int) -> List[Int]:
    """The vertices that the toe's joint or its parent, the ankle, moves most."""
    var out = List[Int]()
    for v in range(len(c.positions) // 3):
        var most = 0
        for w in range(1, 4):
            if c.weights[4 * v + w] > c.weights[4 * v + most]:
                most = w
        var j = Int(c.joints[4 * v + most])
        if j == toe or j == c.parents[toe]:
            out.append(v)
    return out^


struct Stride(Movable):
    """How far a looping walk clip has walked at each of its frames, which way it walks, and its poses."""

    var at: List[Real]  # metres walked when frame f shows; one more entry than frames, the last is the whole cycle
    var yaw: Real  # the turn about +Y from +z to the way the clip walks, in the model's space
    var natural: Real  # metres a second when the clip plays by the clock
    var poses: List[List[Float32]]  # skinning palettes at equal steps of the way

    def __init__(out self, c: Character, clip: List[Float32]) raises:
        """`clip` is one of the character's, looping."""
        var frames = len(clip) // (10 * c.joint_count)
        self.at = List[Real]()
        self.natural = Real(0)
        self.yaw = Real(0)
        self.poses = List[List[Float32]]()
        var feet = [foot_vertices(c, FEET_A), foot_vertices(c, FEET_B)]
        var palettes = List[List[Float32]]()
        for f in range(frames):
            palettes.append(pose_palette_clip(c, clip, f))
        # the motion of the lowest foot's sole from each frame to the next
        var moves = List[Vec2]()
        var whole = Vec2(0)
        for f in range(frames):
            ref now = palettes[f]
            ref then = palettes[(f + 1) % frames]
            var low = Real(1e9)
            var planted = 0
            for k in range(2):
                for v in feet[k]:
                    var y = skinned(c, now, v)[1]
                    if y < low:
                        low = y
                        planted = k
            var sum = Vec2(0)
            var count = 0
            for v in feet[planted]:
                var p = skinned(c, now, v)
                if p[1] <= low + SOLE:
                    var q = skinned(c, then, v)
                    sum += Vec2(q[0] - p[0], q[2] - p[2])
                    count += 1
            moves.append(sum / Real(count))
            whole -= moves[f]
        var way = sqrt(whole[0] * whole[0] + whole[1] * whole[1])
        if way < Real(0.1):
            raise Error("Stride: the clip's planted foot goes back only " + String(way) + " m in a cycle: not a walk in place")
        whole /= way
        self.yaw = atan2(whole[0], whole[1])
        self.at.append(Real(0))
        for f in range(frames):  # a frame in which the sole does not go back takes a tenth of a millimetre, so `at` rises
            self.at.append(self.at[f] + max(-(moves[f][0] * whole[0] + moves[f][1] * whole[1]), Real(1e-4)))
        self.natural = self.cycle() * Real(c.fps) / Real(frames)
        for k in range(POSES):
            var f = self.frame(self.cycle() * Real(k) / Real(POSES))
            self.poses.append(pose_palette_blend(c, clip, f))

    def cycle(self) -> Real:
        """Metres walked in the whole clip."""
        return self.at[len(self.at) - 1]

    def frame(self, walked: Real) -> Float64:
        """The clip's frame, with its fraction, after `walked` metres of a cycle (0 to `cycle`, the end left out)."""
        var lo = 0
        var hi = len(self.at) - 1
        while hi - lo > 1:
            var mid = (lo + hi) // 2
            if self.at[mid] <= walked:
                lo = mid
            else:
                hi = mid
        return Float64(lo) + Float64(min((walked - self.at[lo]) / (self.at[lo + 1] - self.at[lo]), Real(0.9999)))

    def pose(self, walked: Real) -> Int:
        """The nearest of `poses` after `walked` metres of a cycle."""
        return Int(walked / self.cycle() * Real(len(self.poses)) + Real(0.5)) % len(self.poses)


def stride_for(c: Character, speed: Real) raises -> Stride:
    """The stride of the character's looping walk that is made for a speed nearest to `speed`: played by the way walked, a slow
    walk takes hurried little steps at a fast one."""
    var best = Stride(c, c.motion[0])
    for k in range(1, min(WALKS, len(c.motion))):
        var s = Stride(c, c.motion[k])
        if abs(s.natural - speed) < abs(best.natural - speed):
            best = s^
    return best^


struct CrowdGait(Movable):
    """The way each member has walked within its stride, from one drawn frame to the next."""

    var walked: List[Real]  # metres, 0 to the stride's cycle
    var last: List[Vec2]  # where each member was drawn last

    def __init__(out self):
        self.walked = List[Real]()
        self.last = List[Vec2]()

    def advance(mut self, rows: List[CrowdRow], stride: Stride):
        """Take the rows of the frame to draw: another number of members is another crowd, which starts anew."""
        if len(self.last) != len(rows):
            self.walked.clear()
            self.last.clear()
            for r in rows:
                self.walked.append(stride.at[r.member * PHASE_STEP % (len(stride.at) - 1)])
                self.last.append(Vec2(r.x, r.z))
            return
        for k in range(len(rows)):
            var d = Vec2(rows[k].x, rows[k].z) - self.last[k]
            self.last[k] = Vec2(rows[k].x, rows[k].z)
            var ahead = d[0] * rows[k].heading[0] + d[1] * rows[k].heading[1]
            if ahead <= Real(0) or ahead > JUMP:
                continue
            var w = self.walked[k] + ahead
            while w >= stride.cycle():
                w -= stride.cycle()
            self.walked[k] = w

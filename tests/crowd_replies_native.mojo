# The Worker's crowd as drawn (#179, app/crowd_replies.mojo): frames of 0.4 to 12 ticks and replies 1 to 30 ticks late.
# Every member walks 1 along x a tick, so its x is the drawn time: a frame may not move it farther than the time that
# passed (long frames), or than twice that when a reply is late, and never back.
from harness.runner import Suite
from app.crowd import CrowdRow
from app.crowd_replies import CrowdReplies, ASK_MAX, BEHIND_MAX, DELAY, LEAD
from geometry.vec import Real, Vec2


struct Rig(Movable):
    """The page's order: the frame's ticks, the replies that have come, the draw, the next request."""

    var r: CrowdReplies
    var time: Float64  # world time in ticks
    var worker: Int  # the Worker's step count
    var out: Bool  # a request is out
    var due: Float64  # the time its reply arrives
    var x: Float64  # the last drawn x; -1 before the first
    var behind: Float64  # wanted minus drawn time in the last frame
    var step: Float64  # the last frame's move
    var still: Int  # frames in a row the crowd has stood
    var still_most: Int
    var start: Int  # the world tick of the first request, where the Worker's crowd starts

    def __init__(out self, start: Int):
        self.r = CrowdReplies()
        self.time = Float64(start)
        self.worker = 0
        self.out = False
        self.due = 0.0
        self.x = -1.0
        self.behind = 0.0
        self.step = 0.0
        self.still = 0
        self.still_most = 0
        self.start = start

    def frame(mut self, dt: Float64, late: Float64):
        """`late`: ticks from a request sent in this frame to its reply (0: before the next frame); negative: -late ticks
        for each step asked for."""
        self.time += dt
        if self.out and self.due <= self.time:
            self.out = False
            var rows = self.r.take_list()
            for _ in range(3):
                rows.append(CrowdRow(Real(self.start + self.worker), Real(0), Vec2(1, 0), 0))
            self.r.feed(rows^)
        var tick = Int(self.time)
        self.r.advance(tick, self.time - Float64(tick), True)
        var rows = self.r.rows()
        self.step = 0.0
        if len(rows) > 0:
            var x = Float64(rows[2].x)
            if self.x >= 0.0:
                self.step = x - self.x
                self.still = self.still + 1 if self.step < 0.01 else 0
                self.still_most = max(self.still_most, self.still)
            self.x = x
            self.behind = Float64(tick - DELAY) + (self.time - Float64(tick)) - x  # against the world, not the crowd's clock
        if not self.out:
            if self.worker == 0:
                self.start = tick
            var n = self.r.request(tick)
            if n > 0:
                self.worker += n
                self.out = True
                self.due = self.time + (late if late >= 0.0 else -late * Float64(n))


def main() raises:
    var s = Suite("crowd_replies")

    # long frames, replies before the next frame: the drawn time is the wanted time
    var dts: List[Float64] = [0.41, 1.0, 1.02, 2.0, 3.0, 3.99, 4.0, 5.3, 6.0]
    for dt in dts:
        var g = Rig(1000)
        var worst = 0.0
        var back = 0.0
        var off = 0.0
        for f in range(400):
            g.frame(dt, 0.0)
            worst = max(worst, g.step - dt)
            back = min(back, g.step)
            if Float64(f) * dt > 40.0:
                off = max(off, abs(g.behind))
        s.check(worst < 0.01 and back >= 0.0 and off < 0.01 and g.x > 1100.0, String(t"frames of {dt} ticks: excess {worst}, back {back}, behind {off}"))

    # one tick a frame with single long frames (a stall: the page passes at most 0.1 s, 6 ticks, on)
    var g = Rig(0)
    var worst = 0.0
    var back = 0.0
    for f in range(1200):
        var dt = 6.0 if f % 97 == 96 else 1.0
        g.frame(dt, 0.0)
        worst = max(worst, g.step - dt)
        back = min(back, g.step)
    s.check(worst < 0.01 and back >= 0.0 and abs(g.behind) < 0.01, String(t"stalls: excess {worst}, back {back}"))

    # one tick a frame, every reply late by 1 to 8 ticks, whole and in between: never behind once the lead is built
    for k in range(1, 17):
        var late = 0.5 * Float64(k)
        var h = Rig(77)
        var most = 0.0
        var off = 0.0
        back = 0.0
        for f in range(600):
            h.frame(1.0, late)
            most = max(most, h.step)
            back = min(back, h.step)
            if f > 60:
                off = max(off, abs(h.behind))
        s.check(most < 2.01 and back >= 0.0 and off < 0.01, String(t"replies {late} ticks late: step {most}, behind {off}"))

    # both at once: frames of 6 ticks and every reply 8 ticks late
    var both = Rig(9)
    worst = 0.0
    var off_both = 0.0
    for f in range(300):
        both.frame(6.0, 8.0)
        worst = max(worst, both.step - 6.0)
        if f > 20:
            off_both = max(off_both, abs(both.behind))
    s.check(worst < 0.01 and off_both < 0.01, String(t"6-tick frames, replies 8 ticks late: excess {worst}, behind {off_both}"))

    # one reply so late that the replies run out: the crowd waits, then comes back at no more than two steps a frame
    for late in [25.0, 30.0, 45.0]:
        var h = Rig(5)
        for _ in range(100):
            h.frame(1.0, 0.0)
        var most = 0.0
        var waited = 0
        var back_at = -1
        var arrived = -1
        back = 0.0
        h.frame(1.0, late)
        for f in range(200):
            h.frame(1.0, 0.0)
            most = max(most, h.step)
            back = min(back, h.step)
            if h.step < 0.01:
                waited += 1
            if h.out == False and arrived < 0:
                arrived = f
            if abs(h.behind) < 0.01 and waited > 0 and back_at < 0:
                back_at = f
        s.check(waited > 0, String(t"a reply {late} ticks late: the replies do run out ({waited} still frames)"))
        s.check(most < 2.01 and back >= 0.0, String(t"a reply {late} ticks late: step {most}"))
        s.check(back_at >= 0 and back_at - Int(late) <= 30, String(t"a reply {late} ticks late: back at the wanted time {back_at - Int(late)} frames after it"))

    # a Worker at half speed (each step takes two ticks) falls behind for good: slower, not jumping, not going back
    var slow = Rig(0)
    var most = 0.0
    back = 0.0
    for _ in range(2000):
        slow.frame(1.0, -2.0)
        most = max(most, slow.step)
        back = min(back, slow.step)
    s.check(slow.x > 800.0, String(t"a Worker at half speed still walks: {slow.x} of 2000"))
    s.check(most < 2.01 and back >= 0.0, String(t"a Worker at half speed: step {most}, back {back}"))
    s.check(slow.still_most <= 2 * ASK_MAX, String(t"a Worker at half speed: at most {slow.still_most} still frames in a row"))
    s.check(slow.r.slip > 0 and slow.r.wanted - slow.x < Float64(BEHIND_MAX + LEAD), String(t"a Worker at half speed: {slow.r.slip} ticks dropped"))

    # drawn no later than before (three ticks behind the world), and nothing before the first reply or after a reset
    var h = Rig(0)
    s.check(len(h.r.rows()) == 0, "no reply: no rows")
    for _ in range(100):
        h.frame(1.0, 0.0)
    s.almost(h.time - h.x, Float64(DELAY), "drawn three ticks behind the world", tol=1e-3)
    s.check(len(h.r.hist) <= LEAD + DELAY + 2, String(t"replies kept: {len(h.r.hist)}"))
    h.r.reset()
    s.check(len(h.r.rows()) == 0 and h.r.request(500) == 1, "a reset starts over")
    s.finish()

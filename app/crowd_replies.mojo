"""The Worker's crowd as the page draws it (#146, #179): the replies kept, the request to send next and the drawn time.

The crowd reads nothing from the page after its start (the pillars are fixed), so the Worker steps ahead of the world:
a reply is a snapshot of a tick the page has not drawn yet, and a long frame or a late reply still finds the snapshots on
both sides of its drawn time. Without the lead a frame held the reply to the frame before's request, and one that ran more
than three ticks (below 20 frames a second) wanted a time past it: the crowd stopped short and made the distance up later,
up to 50 mm too far in a frame (#179).

Should the replies run out all the same, the crowd waits at the last one and then plays at no more than twice the speed
until it is back at its time (Mirror's snapshot interpolation catches up by playback speed too); it never jumps and never
goes back. A Worker that falls more than BEHIND_MAX ticks behind the world cannot keep up: the rest is dropped, and the
crowd is that much later from then on."""
from std.math import floor

from app.crowd import CrowdRow

comptime DELAY = 3  # world ticks the crowd is drawn behind the world, as before #179
# Ticks the Worker runs ahead. One request at a time: the snapshot in hand was asked for up to two reply times before the next
# one comes, and the draw then wants that much less DELAY, plus one. 14 is enough for replies 8 ticks late at one tick a
# frame, 16 for the same at the longest frames (6 ticks, FrameLoop's 0.1 s), 20 leaves some room.
comptime LEAD = 20
comptime ASK_MAX = 16  # steps in one request: twice what 8 ticks of lateness use, and a slow Worker still answers in pieces
comptime BEHIND_MAX = 60  # ticks the Worker's crowd may be behind the world before the rest is dropped
comptime CATCH_UP = 1.0  # extra ticks a frame when behind, and never more than the frame's own


struct CrowdReplies(Movable):
    var hist: List[List[CrowdRow]]  # oldest first; those before the drawn time are given back to `spare`
    var ticks: List[Int]  # the crowd tick of each
    var spare: List[List[CrowdRow]]  # lists to refill, so a reply allocates nothing once the buffer is full
    var asked: Int  # the crowd tick the last request brings the Worker to; -1 before the first
    var slip: Int  # world ticks the crowd dropped: crowd tick = world tick - slip
    var wanted: Float64  # the last frame's wanted time, in crowd ticks
    var shown: Float64  # the last frame's drawn time; -1 before the first

    def __init__(out self):
        self.hist = List[List[CrowdRow]]()
        self.ticks = List[Int]()
        self.spare = List[List[CrowdRow]]()
        self.asked = -1
        self.slip = 0
        self.wanted = 0.0
        self.shown = -1.0

    def reset(mut self):
        """Forget everything: the replies of an earlier crowd or Worker are not blended with the next one's."""
        self = CrowdReplies()

    def request(mut self, world_tick: Int) -> Int:
        """The steps to ask the Worker for at the end of a frame, 0 for none. The first request is one step, so that the
        second reply has one to blend from."""
        if self.asked < 0:
            self.asked = world_tick + 1
            return 1
        var behind = world_tick - self.slip - self.asked
        if behind > BEHIND_MAX:
            self.slip += behind - BEHIND_MAX
        var n = world_tick - self.slip + LEAD - self.asked
        if self.shown >= 0.0:  # before that, the second request builds the whole lead
            n = min(n, ASK_MAX)
        if n <= 0:
            return 0
        self.asked += n
        return n

    def take_list(mut self) -> List[CrowdRow]:
        """An empty list to fill with a reply's rows."""
        if len(self.spare) == 0:
            return List[CrowdRow]()
        var l = self.spare.pop()
        l.clear()
        return l^

    def feed(mut self, var rows: List[CrowdRow]):
        """The reply to the last request."""
        self.hist.append(rows^)
        self.ticks.append(self.asked)

    def latest(self) -> Int:
        return self.ticks[len(self.ticks) - 1] if len(self.ticks) > 0 else -1

    def advance(mut self, world_tick: Int, alpha: Float64, blend: Bool):
        """Move the drawn time to this frame's. Without `blend` it is the world's own tick. The crowd appears with the
        second reply, at its time at once: with one there is nothing to walk to."""
        if self.shown < 0.0 and len(self.ticks) < 2:
            return
        var w = Float64(world_tick - self.slip - DELAY) + alpha if blend else Float64(world_tick - self.slip)
        var passed = max(0.0, w - self.wanted)
        self.wanted = w
        var t = w
        if self.shown >= 0.0:
            t = min(t, self.shown + passed + min(CATCH_UP, passed))
        t = min(t, Float64(self.latest()))
        if not blend:
            t = floor(t)
        self.shown = max(t, self.shown if self.shown >= 0.0 else Float64(self.ticks[0]))
        while len(self.ticks) >= 2 and Float64(self.ticks[1]) <= self.shown:
            self.spare.append(self.hist.pop(0))
            _ = self.ticks.pop(0)

    def rows(self) -> List[CrowdRow]:
        """The crowd at the drawn time, between the replies on its two sides; none before the second reply."""
        if self.shown < 0.0:
            return List[CrowdRow]()
        if len(self.hist) == 1 or self.shown <= Float64(self.ticks[0]):
            return self.hist[0].copy()
        ref a = self.hist[0]
        ref b = self.hist[1]
        var u = (self.shown - Float64(self.ticks[0])) / Float64(self.ticks[1] - self.ticks[0])
        var out = List[CrowdRow](capacity=len(b))
        for k in range(len(b)):
            var row = b[k]
            row.x = a[k].x + (b[k].x - a[k].x) * type_of(row.x)(u)
            row.z = a[k].z + (b[k].z - a[k].z) * type_of(row.z)(u)
            out.append(row)
        return out^

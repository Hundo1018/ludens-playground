"""The Frontier's simulation for the engine's netcode (step 8, docs/design/step8-netcode.md).

FrontierSim implements ludens-core's NetSim: N players, each a position on the arena floor, moved by its input each
tick. Positions are integers in millimetres, so the state, its hash and its bytes are exact on native and wasm alike.
SnapshotServer and SnapshotClient (ludens-core gameplay/netcode) carry it; this module adds nothing to the transport.

Lag-compensated hits (docs/frontier_plan.md line 430, #147): the server keeps each player as a standing box collider in
a ludens-core ContactScene6 and records the colliders' poses every tick in a PoseRing (TargetScene); a shot is
ludens-core's rewind_ray_cast against the poses of the tick the shooter saw, not the current tick.
"""
from std.math import sqrt
from geometry.vec import Real, Vec3
from geometry.quat import Quat
from physics.rigid6 import Inertia3, QuatBody6, Pose6
from physics.solver6 import ContactScene6
from physics.body_set import BodyId
from collision.world_query import QueryFilter
from gameplay.netcode import NetSim, PlayerInput, SnapshotServer, SnapshotClient, SimLink, PoseRing, rewind_ray_cast

comptime NP = 3  # players in the session the page and the native test run

comptime MM_PER_STEP = 50  # a move of 127 is 6.35 m per tick at full stick; the tick is 1/60 s in the page
comptime BOUND = 10000  # the arena floor is -10 m .. 10 m on each axis
comptime FNV_OFFSET = UInt64(0xCBF29CE484222325)
comptime FNV_PRIME = UInt64(0x100000001B3)


struct FrontierSim(NetSim):
    var count: Int
    var now: Int
    var x: List[Int]  # millimetres, one per player
    var z: List[Int]

    def __init__(out self, count: Int):
        self.count = count
        self.now = 0
        self.x = List[Int](length=count, fill=0)
        self.z = List[Int](length=count, fill=0)
        # spread the players on a circle of radius 4 m, so the tests see distinct positions
        for p in range(count):
            self.x[p] = (p * 2000) - (count - 1) * 1000
            self.z[p] = 0

    def players(self) -> Int:
        return self.count

    def tick(self) -> Int:
        return self.now

    def step(mut self, inputs: List[PlayerInput]) raises:
        for p in range(self.count):
            var i = inputs[p]
            var nx = self.x[p] + Int(i.mx) * MM_PER_STEP
            var nz = self.z[p] + Int(i.mz) * MM_PER_STEP
            self.x[p] = max(-BOUND, min(BOUND, nx))
            self.z[p] = max(-BOUND, min(BOUND, nz))
        self.now += 1

    def save(self) -> List[UInt8]:
        var out = List[UInt8]()
        _put(out, self.now)
        for p in range(self.count):
            _put(out, self.x[p])
            _put(out, self.z[p])
        return out^

    def load(mut self, data: List[UInt8]) raises:
        var pos = 0
        self.now = _get(data, pos)
        for p in range(self.count):
            self.x[p] = _get(data, pos)
            self.z[p] = _get(data, pos)

    def hash(self) -> UInt64:
        var h = FNV_OFFSET
        h = _fnv(h, self.now)
        for p in range(self.count):
            h = _fnv(h, self.x[p])
            h = _fnv(h, self.z[p])
        return h


def _put(mut out: List[UInt8], v: Int):
    """An Int as 8 little-endian bytes (two's complement)."""
    var u = UInt64(v)
    for k in range(8):
        out.append(UInt8((u >> UInt64(8 * k)) & UInt64(255)))


def _get(data: List[UInt8], mut pos: Int) raises -> Int:
    if pos + 8 > len(data):
        raise Error("frontier sim: state bytes end early")
    var u = UInt64(0)
    for k in range(8):
        u |= UInt64(data[pos + k]) << UInt64(8 * k)
    pos += 8
    return Int(u)


def _fnv(h: UInt64, v: Int) -> UInt64:
    var out = h
    var u = UInt64(v)
    for k in range(8):
        out = (out ^ ((u >> UInt64(8 * k)) & UInt64(255))) * FNV_PRIME
    return out


comptime BODY_HX = 0.4  # a standing player's collider: 0.8 m wide and deep, 1.8 m tall, centre 0.9 m up
comptime BODY_HY = 0.9
comptime SHOT_RANGE = 200.0  # metres: farther than the arena's diagonal


struct TargetScene(Movable):
    """The server's history for lag compensation: one box collider per player in a ContactScene6 (never stepped: the
    netcode sim moves the players, the scene only holds where they stood), and a PoseRing of the colliders' poses for
    the last `capacity` ticks."""

    var scene: ContactScene6[QuatBody6]
    var ids: List[BodyId]
    var ring: PoseRing

    def __init__(out self, players: Int, capacity: Int):
        self.scene = ContactScene6[QuatBody6]()
        self.ids = List[BodyId]()
        for _ in range(players):
            self.ids.append(self.scene.add(QuatBody6.at_rest(Vec3(0, BODY_HY, 0, 0), Inertia3.box(80, BODY_HX, BODY_HY, BODY_HX)),
                                           Vec3(BODY_HX, BODY_HY, BODY_HX, 0), False))
        self.ring = PoseRing(capacity)

    def record(mut self, tick: Int, xs: List[Int], zs: List[Int]) raises:
        """The players at (x, z) millimetres, as they stand at `tick`."""
        for p in range(len(self.ids)):
            self.scene.teleport(self.ids[p], Pose6(Vec3(Real(Float64(xs[p]) / 1000.0), BODY_HY, Real(Float64(zs[p]) / 1000.0), 0), Quat.identity()))
        self.ring.record(tick, self.scene.query_poses())

    def has(self, tick: Int) -> Bool:
        return self.ring.has(tick)

    def body(self, p: Int) -> Int:
        return self.ids[p].index()


def shot_hits(ts: TargetScene, tick: Int, shooter: Int, target: Int, ox: Int, oz: Int, ax: Int, az: Int) raises -> Bool:
    """Whether a shot fired by `shooter` from (ox, oz) toward the point (ax, az) (millimetres, at chest height) first
    hits player `target`'s collider as the players stood at `tick`: ludens-core's rewind_ray_cast, the shooter's own
    collider ignored. Raises when the tick has left the ring, so a shooter older than the history is refused rather than
    tested against the wrong pose."""
    var dx = Float64(ax - ox)
    var dz = Float64(az - oz)
    var n = sqrt(dx * dx + dz * dz)
    if n == 0.0:
        raise Error("shot_hits: the aim point is the origin")
    var origin = Vec3(Real(Float64(ox) / 1000.0), BODY_HY, Real(Float64(oz) / 1000.0), 0)
    var dir = Vec3(Real(dx / n), 0, Real(dz / n), 0)
    var h = rewind_ray_cast(ts.scene, ts.ring, tick, origin, dir, SHOT_RANGE, QueryFilter.ignoring(ts.body(shooter)))
    return h.hit and h.body == ts.body(target)


def off_ray_mm(ox: Int, oz: Int, ax: Int, az: Int, px: Int, pz: Int) -> Int:
    """Distance in millimetres from (px, pz) to the ray from (ox, oz) through (ax, az); a point behind the origin
    counts its distance to the origin."""
    var dx = Float64(ax - ox)
    var dz = Float64(az - oz)
    var n2 = dx * dx + dz * dz
    var u = (Float64(px - ox) * dx + Float64(pz - oz) * dz) / n2 if n2 > 0 else 0.0
    if u < 0:
        u = 0
    var cx = Float64(ox) + u * dx - Float64(px)
    var cz = Float64(oz) + u * dz - Float64(pz)
    return Int(sqrt(cx * cx + cz * cz))


def script(p: Int, t: Int) -> PlayerInput:
    """A deterministic input per player and tick: a slow walk that turns every few ticks."""
    var mx = Int8(((t + p) % 5 - 2) * 30)
    var mz = Int8(((t * 2 + p) % 7 - 3) * 25)
    return PlayerInput(t, p, mx, mz, 0)


def reference(until: Int) raises -> FrontierSim:
    """The same inputs stepped in one process: the state every peer must reach."""
    var sim = FrontierSim(NP)
    for t in range(until):
        var ins = List[PlayerInput]()
        for p in range(NP):
            ins.append(script(p, t))
        sim.step(ins)
    return sim^


def run_session(latency: Int, jitter: Int, loss: Real, seed: UInt64, T: Int) raises -> Tuple[Bool, Bool, Int, Int]:
    """One server and NP clients. Returns (every client at tick T, every client's hash equals the reference, the
    reference hash, the frames it took)."""
    var srv = SnapshotServer[FrontierSim](FrontierSim(NP), 3)
    var clients = List[SnapshotClient[FrontierSim]]()
    var up = List[SimLink]()
    var down = List[SimLink]()
    for p in range(NP):
        clients.append(SnapshotClient[FrontierSim](FrontierSim(NP), p))
        up.append(SimLink(latency, jitter, loss, seed + UInt64(p) * 7919))
        down.append(SimLink(latency, jitter, loss, seed + UInt64(p) * 104729 + 1))
    var f = 0
    while f < 5000:
        for p in range(NP):
            if clients[p].newest < T:
                clients[p].submit(script(p, f))
        for p in range(NP):
            up[p].send(f, clients[p].outgoing(NP))
        for p in range(NP):
            for m in up[p].deliver(f):
                srv.receive(p, m)
        srv.update(min(f + 1, T))
        for p in range(NP):
            down[p].send(f, srv.outgoing(p))
        for p in range(NP):
            for m in down[p].deliver(f):
                clients[p].receive(NP, m)
        var done = True
        for p in range(NP):
            if clients[p].newest < T:
                done = False
        if done:
            break
        f += 1
    var want = reference(T)
    var all_at_T = True
    var all_equal = True
    for p in range(NP):
        if clients[p].newest != T:
            all_at_T = False
        if clients[p].world_hash() != want.hash():
            all_equal = False
    if srv.world_hash() != want.hash():
        all_equal = False
    return (all_at_T, all_equal, Int(want.hash() % UInt64(1000000007)), f)


@fieldwise_init
struct ShotCheck(Copyable, ImplicitlyCopyable, Movable):
    """What run_shot_session measured: the tick client 0 was showing (`seen`), the server's tick (`now`), the target's
    distance from the shooter at each (`ahead_seen`, `ahead_now`, mm), how far the target stood from the shot's line at
    `now` (`off_now`, mm), and the two results of rewind_ray_cast."""

    var found: Bool
    var seen: Int
    var now: Int
    var ahead_seen: Int
    var ahead_now: Int
    var off_now: Int
    var hit_seen: Bool
    var hit_now: Bool


def run_shot_session(latency: Int, jitter: Int, loss: Real, seed: UInt64, T: Int) raises -> ShotCheck:
    """One server and NP clients over lossy SimLinks, as run_session, plus the server's target history: every player's
    collider pose on every tick (TargetScene, capacity 64). Client 0 shoots at player 1 as it shows them: from its own
    position at `seen` toward player 1's position at `seen`. The shot is made on the first frame where client 0 shows an
    older tick than the server's (`now`), player 1 has left the shot's line by more than a collider's half diagonal
    (600 mm) by `now`, and player 2 is not within 600 mm of the line at `seen`. The server tests the shot with
    rewind_ray_cast at `seen` (compensated: hits) and at `now` (not compensated: misses). Found = false if no frame
    qualifies, which the caller treats as a failure."""
    var srv = SnapshotServer[FrontierSim](FrontierSim(NP), 3)
    var clients = List[SnapshotClient[FrontierSim]]()
    var up = List[SimLink]()
    var down = List[SimLink]()
    for p in range(NP):
        clients.append(SnapshotClient[FrontierSim](FrontierSim(NP), p))
        up.append(SimLink(latency, jitter, loss, seed + UInt64(p) * 7919))
        down.append(SimLink(latency, jitter, loss, seed + UInt64(p) * 104729 + 1))
    var ts = TargetScene(NP, 64)
    var out = ShotCheck(False, -1, -1, 0, 0, 0, False, False)
    var f = 0
    while f < 5000:
        for p in range(NP):
            if clients[p].newest < T:
                clients[p].submit(script(p, f))
        for p in range(NP):
            up[p].send(f, clients[p].outgoing(NP))
        for p in range(NP):
            for m in up[p].deliver(f):
                srv.receive(p, m)
        srv.update(min(f + 1, T))
        var now = srv.sim.tick()
        if now > 0:
            ts.record(now, srv.sim.x, srv.sim.z)
        for p in range(NP):
            down[p].send(f, srv.outgoing(p))
        for p in range(NP):
            for m in down[p].deliver(f):
                clients[p].receive(NP, m)
        var seen = clients[0].newest
        if not out.found and seen > 0 and now > seen and ts.has(seen) and ts.has(now):
            # the positions as client 0 shows them: its own snapshot of tick `seen`
            ref cs = clients[0].sim
            var ox = cs.x[0]
            var oz = cs.z[0]
            var tx = cs.x[1]
            var tz = cs.z[1]
            var off_now = off_ray_mm(ox, oz, tx, tz, srv.sim.x[1], srv.sim.z[1])
            var clear = off_ray_mm(ox, oz, tx, tz, cs.x[2], cs.z[2]) > 600
            if (tx != ox or tz != oz) and off_now > 600 and clear:
                out.found = True
                out.seen = seen
                out.now = now
                out.ahead_seen = Int(sqrt(Float64(tx - ox) ** 2 + Float64(tz - oz) ** 2))
                out.ahead_now = Int(sqrt(Float64(srv.sim.x[1] - ox) ** 2 + Float64(srv.sim.z[1] - oz) ** 2))
                out.off_now = off_now
                out.hit_seen = shot_hits(ts, seen, 0, 1, ox, oz, tx, tz)
                out.hit_now = shot_hits(ts, now, 0, 1, ox, oz, tx, tz)
        var done = True
        for p in range(NP):
            if clients[p].newest < T:
                done = False
        if done:
            break
        f += 1
    return out^

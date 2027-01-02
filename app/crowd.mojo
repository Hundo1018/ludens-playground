"""The crowd (step 7, docs/PLAN.md): entities in ludens-core's ecs.World, moved by a flow field over a navmesh
of the floor, drawn as instanced skinned CesiumMan. Two worlds hold the same crowd, one per storage backend, and a HUD
switch picks which one is simulated and drawn (the other is rebuilt from it on switch).

The floor is the arena's (game/arena.mojo: 40 m square, two triangles), baked with the arena's navigation settings.
Members loop round four street corners (plan W4, the user's choice of a loop). A corner is an area, not a point (#183):
a member is at corner i once it crosses the diagonal there, wherever that is on its own lane. With points, everybody had
to come within 0.6 m of the same four and walked through each other.

One tick (`step_members`), everything read from the state before it:
1. `LoopFlow` gives the way round the loop at the member's place, bent round the pillars, and pulls it to its lane;
2. ludens-core's avoidance (`nav.crowd`, SocialForce for the page) turns that and the neighbours' places and velocities into
   the velocity the member wants. It starts from the member's last velocity, so a push does not turn anybody at once;
3. the member turns towards it, by TURN at most, and walks forwards only, as fast as the wanted velocity goes that way;
4. the move slides along the navmesh's edge.
"""
from ecs.component import ComponentType
from ecs.naive_backend import NaiveBackend
from ecs.storage import StorageBackend
from ecs.sparse_backend import SparseSetBackend
from ecs.world import World
from std.math import pi, sqrt
from geometry.trig import cos, sin
from geometry.vec import Real, Vec2, Vec3
from spatial.cell_sort import CellSort
from nav.crowd import Avoidance, Avoider, CrowdParams, SocialForce
from nav.heightfield import NavBakeConfig
from nav.navmesh import NavMesh, bake_navmesh
from nav.nav_input import nav_tri, nav_box
from frontier.world import StaticBox
from app.heading import between, turned

comptime SPEED = Real(1.4)  # metres per second
comptime TURN = Real(180.0)  # degrees a second a member turns at most: the peak of healthy adults turning round while walking
# (181.6 +- 30.0, Sensors 22 (2022) 9322, doi 10.3390/s22239322)
comptime LANE_PULL = Real(0.8)  # how much of the way is towards the member's lane, per metre away from it
comptime FLOOR = Real(20.0)  # the floor is -20 .. 20 m on each axis
comptime ROUTE_R = Real(12.0)  # the loop's middle lane is this far from the centre on each axis
comptime LANE_IN = Real(4.0)  # the innermost and outermost lane a crowd may use; on smaller lanes members circle a point
comptime LANE_OUT = Real(18.6)
comptime BAND = Real(2.5)  # the loop is at least this wide to each side of the middle lane
comptime ROOM = Real(1.6)  # floor per member (m2) that the band is widened for, while there is floor
comptime PILLAR_REACH = Real(5.0)  # the way bends from this far off a pillar; with 2.5, 4,096 members jammed at one for 27 s
comptime PILLAR_KEEP = Real(1.1)  # nearer than this to a pillar the way also leads off it: the navmesh ends
# 0.6 to 0.8 m off one, in steps of its cells, and a member pressed into such a step stands still
comptime PASS_BY = Real(0.3)  # metres
comptime ROUTES = 4


def loop_radius(x: Real, z: Real) -> Real:
    """Which lane a place is on: 0 at the centre, r on the square of half side r with rounded corners (the 8-norm; square
    roots only, which native and wasm64 round alike)."""
    var a = x * x * x * x
    var b = z * z * z * z
    return sqrt(sqrt(sqrt(a * a + b * b)))


def corner_ahead(x: Real, z: Real) -> Int:
    """The corner a member at (x, z) walks to: 1 on the side z < 0, then 2, 3, 0 round the loop."""
    if -z >= abs(x):
        return 1
    if x >= abs(z):
        return 2
    return 3 if z >= abs(x) else 0


@fieldwise_init
struct CrowdPos(ComponentType):
    comptime ID: Int = 40
    var x: Real
    var z: Real


@fieldwise_init
struct CrowdWalk(ComponentType):
    """How the member moves: its velocity over the last tick and the way it faces."""
    comptime ID: Int = 43
    var vel: Vec2
    var heading: Vec2


@fieldwise_init
struct CrowdMember(ComponentType):
    comptime ID: Int = 41
    var number: Int  # 0 to n - 1, in the order the members start


@fieldwise_init
struct CrowdRoute(ComponentType):
    comptime ID: Int = 42
    var goal: Int  # the corner the member walks to now, 0 to ROUTES - 1; it advances on arrival


comptime SparseWorld = World[SparseSetBackend[CrowdPos, CrowdWalk, CrowdMember, CrowdRoute]]
comptime NaiveWorld = World[NaiveBackend[CrowdPos, CrowdWalk, CrowdMember, CrowdRoute]]


@fieldwise_init
struct CrowdRow(Copyable, ImplicitlyCopyable, Movable):
    """A member as others see it: where it is and which way it faces."""
    var x: Real
    var z: Real
    var heading: Vec2
    var member: Int


def floor_mesh(boxes: List[StaticBox]) raises -> NavMesh:
    """The 40 m floor with each box as an obstacle (the hub's pillars: plan W5), baked with the arena's settings."""
    var verts = List[Vec3]()
    var tris = List[Int]()
    nav_tri(verts, tris, Vec3(-20.0, 0.0, -20.0, 0.0), Vec3(-20.0, 0.0, 20.0, 0.0), Vec3(20.0, 0.0, -20.0, 0.0))
    nav_tri(verts, tris, Vec3(20.0, 0.0, -20.0, 0.0), Vec3(-20.0, 0.0, 20.0, 0.0), Vec3(20.0, 0.0, 20.0, 0.0))
    for bx in boxes:
        nav_box(verts, tris, bx.c, bx.h)
    return bake_navmesh(verts, tris, NavBakeConfig(0.25, 0.1, 1.8, 0.3, 0.4, 45.0, 16))


def _add_spots(mut out: List[Vec3], n: Int, mesh: NavMesh, boxes: List[StaticBox], first: Float64, z0: Float64, cols: Int, rows: Int, skip_first: Bool):
    """Add the points of a 1.2 m grid that a member can walk from, row by row, until there are n. The grid's first column is
    `first` spacings from the middle, its first row at z0."""
    for i in range(cols * rows):
        if len(out) >= n:
            return
        if skip_first and i % cols >= 8 and i % cols < 24 and i // cols >= 6:
            continue  # the first grid has it
        var p = Vec3(Real(Float64(i % cols) + first) * Real(1.2), Real(0.0), Real(Float64(i // cols) * 1.2) + Real(z0), Real(0.0))
        var inside = False  # a box is hollow to the navmesh: a wide one has floor in it that nobody can leave
        for b in boxes:
            inside = inside or (abs(p[0] - b.c[0]) < b.h[0] and abs(p[2] - b.c[2]) < b.h[2])
        if not inside and mesh.find_span(p):
            out.append(p)


def start_spots(n: Int, mesh: NavMesh, boxes: List[StaticBox]) raises -> List[Vec3]:
    """Where n members start (#181): points on the walkable floor, all different, the same for the same n and pillars. The
    first grid is 16 wide in the middle of the floor; a larger crowd fills the rest of the floor at 1.2 m (1,070 members on
    the hub's floor), then the points halfway between (0.85 m, then 0.6 m apart), then a quarter of the way (0.3 m). The
    floor keeps its 40 m: 2,000 members have 0.8 m2 each."""
    var out = List[Vec3](capacity=n)
    _add_spots(out, n, mesh, boxes, -8.0, -12.0, 16, 27, False)
    _add_spots(out, n, mesh, boxes, -16.0, -19.2, 33, 33, True)
    for shift in [(0.5, 0.6), (0.5, 0.0), (0.0, 0.6)]:
        _add_spots(out, n, mesh, boxes, -16.0 + shift[0], -19.2 + shift[1], 33, 33, False)
    for k in range(16):
        if k % 4 % 2 == 1 or k // 4 % 2 == 1:
            _add_spots(out, n, mesh, boxes, -16.0 + 0.25 * Float64(k % 4), -19.2 + 0.3 * Float64(k // 4), 33, 33, False)
    if len(out) < n:
        raise Error("crowd: the floor has room for " + String(len(out)) + " members, not " + String(n))
    return out^


def lanes(spots: List[Vec3], boxes: List[StaticBox]) -> List[Real]:
    """The lane of each member: the crowd spreads over a band round ROUTE_R, wide enough for ROOM m2 each while there is
    floor. Members keep the order they start in, from the centre out, so they need not cross to reach their lanes. No lane
    is nearer than PASS_BY to one that ends at a pillar: where the ways part before the pillar a member would be led to
    the parting, and stay there."""
    var n = len(spots)
    var half = max(BAND, Real(n) * ROOM / (Real(16.0) * ROUTE_R))  # the band's area is about 4 (outer^2 - inner^2)
    var outer = min(ROUTE_R + half, LANE_OUT)
    var inner = max(ROUTE_R - half, LANE_IN)
    var by_radius = CellSort()
    var cid = List[Int](capacity=n)
    for p in spots:
        cid.append(min(Int(loop_radius(p[0], p[2]) * Real(50.0)), 1499))
    by_radius.build(cid, 1500)
    var out = List[Real](length=n, fill=ROUTE_R)
    for i in range(n):
        var f = (Real(i) + Real(0.5)) / Real(n)
        var lane = sqrt(inner * inner + f * (outer * outer - inner * inner))
        for b in boxes:
            var ends = Wall(b).lane
            if abs(lane - ends) < PASS_BY:
                lane = ends + PASS_BY if lane > ends else ends - PASS_BY
        out[by_radius.items[i]] = lane
    return out^


def populate[Bk: StorageBackend](mut w: World[Bk], spots: List[Vec3], lane: List[Real], flow: LoopFlow):
    """Spawn a member at each spot, walking already."""
    for k in range(len(spots)):
        var way = flow.way(spots[k][0], spots[k][2], lane[k])
        var e = w.spawn()
        w.set(e, CrowdPos(spots[k][0], spots[k][2]))
        w.set(e, CrowdWalk(Vec2(way[0], way[1]) * SPEED, Vec2(way[0], way[1])))
        w.set(e, CrowdMember(k))
        w.set(e, CrowdRoute(corner_ahead(spots[k][0], spots[k][2])))


struct Wall(ImplicitlyCopyable, Movable):
    """A pillar as the way sees it: its middle, half sizes, and the lane that ends at it. One with less than PASS of floor
    between it and the floor's edge reaches to the edge, and every lane goes by on its inner side."""

    comptime PASS = Real(3.0)
    var x: Real
    var z: Real
    var hx: Real
    var hz: Real
    var lane: Real

    def __init__(out self, b: StaticBox):
        self.x = b.c[0]
        self.z = b.c[2]
        self.hx = b.h[0]
        self.hz = b.h[2]
        self.lane = loop_radius(self.x, self.z)
        if abs(self.x) + self.hx > FLOOR - Self.PASS:
            var inner = abs(self.x) - self.hx
            self.hx = (FLOOR - inner) * Real(0.5)
            self.x = (FLOOR + inner) * Real(0.5) if self.x > Real(0) else -(FLOOR + inner) * Real(0.5)
            self.lane = FLOOR
        if abs(self.z) + self.hz > FLOOR - Self.PASS:
            var inner = abs(self.z) - self.hz
            self.hz = (FLOOR - inner) * Real(0.5)
            self.z = (FLOOR + inner) * Real(0.5) if self.z > Real(0) else -(FLOOR + inner) * Real(0.5)
            self.lane = FLOOR


struct LoopFlow(Movable):
    """The way round the loop at each place of the floor. The lanes are the level lines of a function of the place
    (`loop_radius`); near a pillar the function is blended to one value on the pillar's edge, so the level lines, and with
    them the way, go round it (the obstacle rule of curl noise, Bridson, Hourihan and Nordenstam 2007). Sampled once per
    0.25 m."""

    comptime CELL = Real(0.25)
    comptime SIDE = 161  # -20 .. 20 m
    var lane: List[Real]  # the blended function
    var gx: List[Real]  # its gradient's direction: away from the centre
    var gz: List[Real]
    var offx: List[Real]  # the way off a near pillar, 0 where none is near
    var offz: List[Real]

    def __init__(out self, boxes: List[StaticBox]):
        var walls = List[Wall]()
        for b in boxes:
            walls.append(Wall(b))
        self.lane = List[Real](capacity=Self.SIDE * Self.SIDE)
        self.gx = List[Real](length=Self.SIDE * Self.SIDE, fill=Real(0))
        self.gz = List[Real](length=Self.SIDE * Self.SIDE, fill=Real(0))
        self.offx = List[Real](length=Self.SIDE * Self.SIDE, fill=Real(0))
        self.offz = List[Real](length=Self.SIDE * Self.SIDE, fill=Real(0))
        for i in range(Self.SIDE * Self.SIDE):
            var x = Real(i % Self.SIDE) * Self.CELL - FLOOR
            var z = Real(i // Self.SIDE) * Self.CELL - FLOOR
            # the weighted mean of the place's own lane and the lanes of the pillars near it. A pillar d of PILLAR_REACH away
            # weighs (1 - d) / d against 1, so on its edge only it counts, however near another one is
            var v = loop_radius(x, z)
            var weight = Real(1)
            for b in walls:
                var ox = max(abs(x - b.x) - b.hx, Real(0))
                var oz = max(abs(z - b.z) - b.hz, Real(0))
                var away = sqrt(ox * ox + oz * oz)
                var d = max(away - Real(0.6), Real(0)) / PILLAR_REACH
                if d < Real(1):
                    var w = (Real(1) - d) / max(d, Real(1e-4))
                    v += (b.lane - v) * (w / (weight + w))
                    weight += w
                if away < PILLAR_KEEP and away > Real(0):
                    var f = (PILLAR_KEEP - away) / (away * Real(0.3))  # as strong as the way itself at 0.8 m
                    self.offx[i] += ox * f if x > b.x else -ox * f
                    self.offz[i] += oz * f if z > b.z else -oz * f
            self.lane.append(v)
        for i in range(Self.SIDE * Self.SIDE):
            var cx = min(max(i % Self.SIDE, 1), Self.SIDE - 2)
            var cz = min(max(i // Self.SIDE, 1), Self.SIDE - 2)
            var at = cx + cz * Self.SIDE
            var dx = self.lane[at + 1] - self.lane[at - 1]
            var dz = self.lane[at + Self.SIDE] - self.lane[at - Self.SIDE]
            var l = sqrt(dx * dx + dz * dz)
            if l > Real(1e-6):
                self.gx[i] = dx / l
                self.gz[i] = dz / l

    def way(self, x: Real, z: Real, lane: Real) -> Tuple[Real, Real]:
        """The unit direction a member on `lane` walks at (x, z)."""
        var fx = min(max((x + FLOOR) / Self.CELL, Real(0)), Real(Self.SIDE) - Real(1.001))
        var fz = min(max((z + FLOOR) / Self.CELL, Real(0)), Real(Self.SIDE) - Real(1.001))
        var i = Int(fx) + Int(fz) * Self.SIDE
        var u = fx - Real(Int(fx))
        var v = fz - Real(Int(fz))
        var ax = Self._mix(self.gx, i, u, v)
        var az = Self._mix(self.gz, i, u, v)
        var pull = min(max((lane - Self._mix(self.lane, i, u, v)) * LANE_PULL, Real(-1)), Real(1))
        var dx = -az + ax * pull + Self._mix(self.offx, i, u, v)
        var dz = ax + az * pull + Self._mix(self.offz, i, u, v)
        var l = sqrt(dx * dx + dz * dz)
        if l < Real(1e-6):
            return (Real(1), Real(0))  # the exact centre, where every direction leads outwards
        return (dx / l, dz / l)

    @staticmethod
    def _mix(a: List[Real], i: Int, u: Real, v: Real) -> Real:
        var near = a[i] * (Real(1) - u) + a[i + 1] * u
        var far = a[i + Self.SIDE] * (Real(1) - u) + a[i + Self.SIDE + 1] * u
        return near * (Real(1) - v) + far * v


struct Steering[A: Avoidance](Movable):
    """What a tick reads and writes besides the entities, by member number, so the order in which a backend lists its
    entities changes nothing."""

    var avoider: Avoider[Self.A]
    var lane: List[Real]
    var pos: List[Vec2]
    var vel: List[Vec2]
    var heading: List[Vec2]
    var pref: List[Vec2]
    var body: List[Real]
    var speed: List[Real]

    def __init__(out self, var avoid: Self.A, params: CrowdParams, body: Real, var lane: List[Real]):
        var n = len(lane)
        self.avoider = Avoider[Self.A](avoid^, params)
        self.lane = lane^
        self.pos = List[Vec2](length=n, fill=Vec2(0))
        self.vel = List[Vec2](length=n, fill=Vec2(0))
        self.heading = List[Vec2](length=n, fill=Vec2(0))
        self.pref = List[Vec2](length=n, fill=Vec2(0))
        self.body = List[Real](length=n, fill=body)
        self.speed = List[Real](length=n, fill=SPEED)


def step_members[Bk: StorageBackend, A: Avoidance](
    mut w: World[Bk], flow: LoopFlow, mut st: Steering[A], mesh: NavMesh, dt: Real
) raises -> Int:
    """One tick (the module's docstring has the rule). Returns how many members came to a corner this tick."""
    var arrivals = 0
    var turn_cos = cos(TURN * Real(pi / 180.0) * dt)
    var turn_sin = sin(TURN * Real(pi / 180.0) * dt)
    for e in w.query2[CrowdPos, CrowdMember]():
        var p = w.get[CrowdPos](e)
        var m = w.get[CrowdWalk](e)
        var k = w.get[CrowdMember](e).number
        var way = flow.way(p.x, p.z, st.lane[k])
        st.pos[k] = Vec2(p.x, p.z)
        st.vel[k] = m.vel
        st.heading[k] = m.heading
        st.pref[k] = Vec2(way[0], way[1]) * SPEED
    st.avoider.solve(Vec2(-FLOOR, -FLOOR), Vec2(2 * FLOOR, 2 * FLOOR), st.pos, st.vel, st.body, st.speed, st.pref, dt)
    for e in w.query2[CrowdPos, CrowdMember]():
        var k = w.get[CrowdMember](e).number
        var r = w.get[CrowdRoute](e)
        var want = st.avoider.vel[k]
        var h = turned(st.heading[k], want, turn_cos, turn_sin)
        var v = h * max(want[0] * h[0] + want[1] * h[1], Real(0))
        var at = Vec3(st.pos[k][0], Real(0.0), st.pos[k][1], Real(0.0))
        var to = at + Vec3(v[0], Real(0.0), v[1], Real(0.0)) * dt
        if not mesh.find_span(to):
            to = mesh.move_along(at, to)
            v = Vec2(to[0] - at[0], to[2] - at[2]) / dt
        w.set(e, CrowdPos(to[0], to[2]))
        w.set(e, CrowdWalk(v, h))
        if corner_ahead(to[0], to[2]) == (r.goal + 1) % ROUTES:
            r.goal = (r.goal + 1) % ROUTES
            arrivals += 1
            w.set(e, r)
    return arrivals


def rows[Bk: StorageBackend](w: World[Bk]) -> List[CrowdRow]:
    var out = List[CrowdRow]()
    for e in w.query2[CrowdPos, CrowdMember]():
        var p = w.get[CrowdPos](e)
        out.append(CrowdRow(p.x, p.z, w.get[CrowdWalk](e).heading, w.get[CrowdMember](e).number))
    return out^


def rows_between(a: List[CrowdRow], b: List[CrowdRow], u: Real) -> List[CrowdRow]:
    """The rows `u` of the way from a to b, two states of one crowd in the same order."""
    var out = List[CrowdRow](capacity=len(b))
    for k in range(len(b)):
        var x = a[k].x + (b[k].x - a[k].x) * u
        var z = a[k].z + (b[k].z - a[k].z) * u
        out.append(CrowdRow(x, z, between(a[k].heading, b[k].heading, u), b[k].member))
    return out^


def positions_hash(rows: List[CrowdRow]) -> UInt64:
    """A hash of the members' positions (quantised to mm), headings (to a thousandth) and numbers, in the order given. W11:
    the worker and the page compute it the same way, so equal hashes mean equal crowds."""
    var acc = UInt64(0)
    for r in rows:
        for v in [r.x, r.z, r.heading[0], r.heading[1]]:
            var f = Float64(v) * 1000.0
            var i = Int(f + 0.5) if f >= 0 else Int(f - 0.5)
            acc = (acc * UInt64(1000003) + UInt64(i + 1000000)) % UInt64(1000000007)
        acc = (acc * UInt64(1000003) + UInt64(r.member)) % UInt64(1000000007)
    return acc


comptime ROW_FLOATS = 5


def pack(r: CrowdRow, mut out: List[Float32]):
    """A row as the Worker sends it to the page: x, z, heading x, heading z, number."""
    for v in [r.x, r.z, r.heading[0], r.heading[1]]:
        out.append(Float32(v))
    out.append(Float32(r.member))


def unpack(at: Pointer[Float32, MutUnsafeUntrackedOrigin]) -> CrowdRow:
    """The row that `pack` wrote at an address."""
    var f = SIMD[DType.float32, 4](at[], at.unsafe_offset(1)[], at.unsafe_offset(2)[], at.unsafe_offset(3)[])
    return CrowdRow(Real(f[0]), Real(f[1]), Vec2(Real(f[2]), Real(f[3])), Int(at.unsafe_offset(4)[]))


def _copied[From: StorageBackend, To: StorageBackend](src: World[From], mut to: World[To]):
    for e in src.query2[CrowdPos, CrowdMember]():
        var c = to.spawn()
        to.set(c, src.get[CrowdPos](e))
        to.set(c, src.get[CrowdWalk](e))
        to.set(c, src.get[CrowdMember](e))
        to.set(c, src.get[CrowdRoute](e))


struct CrowdSim[A: Avoidance](Movable):
    """The crowd in both backends, the way round the loop, and which backend is live."""

    var sparse: SparseWorld
    var naive: NaiveWorld
    var mesh: NavMesh
    var flow: LoopFlow
    var steer: Steering[Self.A]
    var use_naive: Bool
    var n: Int
    var arrivals: Int  # corner arrivals over the whole run, both backends

    def __init__(
        out self, spots: List[Vec3], var mesh: NavMesh, boxes: List[StaticBox], var avoid: Self.A, params: CrowdParams, body: Real
    ) raises:
        self.sparse = SparseWorld()
        self.naive = NaiveWorld()
        self.mesh = mesh^
        self.flow = LoopFlow(boxes)
        var lane = lanes(spots, boxes)
        populate(self.sparse, spots, lane, self.flow)
        populate(self.naive, spots, lane, self.flow)
        self.steer = Steering[Self.A](avoid^, params, body, lane^)
        self.use_naive = False
        self.n = len(spots)
        self.arrivals = 0

    def backend_name(self) -> String:
        return "naive" if self.use_naive else "sparse-set"

    def step(mut self, dt: Real) raises:
        if self.use_naive:
            self.arrivals += step_members(self.naive, self.flow, self.steer, self.mesh, dt)
        else:
            self.arrivals += step_members(self.sparse, self.flow, self.steer, self.mesh, dt)

    def positions(self) raises -> List[CrowdRow]:
        if self.use_naive:
            return rows(self.naive)
        return rows(self.sparse)

    def switch(mut self) raises:
        """Flip the live backend. The newly live world is rebuilt from the old one, so the crowd does not jump."""
        if self.use_naive:
            self.sparse = SparseWorld()
            _copied(self.naive, self.sparse)
        else:
            self.naive = NaiveWorld()
            _copied(self.sparse, self.naive)
        self.use_naive = not self.use_naive


comptime CrowdState = CrowdSim[SocialForce]


def new_crowd(n: Int, boxes: List[StaticBox]) raises -> CrowdState:
    """The page's crowd of n members on the floor with these pillars. The method and its numbers come from
    scripts/crowd_methods.py; docs/design/step7-crowd.md has the comparison."""
    var params = CrowdParams.default()
    params.neighbor_dist = 0.9
    params.max_neighbors = 8
    var mesh = floor_mesh(boxes)
    var spots = start_spots(n, mesh, boxes)
    return CrowdState(spots, mesh^, boxes, SocialForce(tau=0.2, a=4.0, b=0.1), params, body=0.25)

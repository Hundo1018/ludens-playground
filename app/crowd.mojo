"""The crowd (step 7, docs/PLAN.md): entities in ludens-core's ecs.World, moved by a flow field over a navmesh
of the floor, drawn as instanced skinned CesiumMan. Two worlds hold the same crowd, one per storage backend, and a HUD
switch picks which one is simulated and drawn (the other is rebuilt from it on switch).

The floor is the arena's (game/arena.mojo: 40 m square, two triangles), baked with the arena's navigation settings.
Members loop round four street corners (plan W4, the user's choice of a loop). A corner is an area, not a point (#183):
a member is at corner i once it crosses the diagonal there, wherever that is on its own lane. With points, everybody had
to come within 0.6 m of the same four and walked through each other.

One tick (`step_members`):
1. `LoopFlow` gives the way round the loop at the member's place, bent round the pillars, and pulls it to its lane;
2. neighbours closer than SEPARATE push it away (a uniform grid, all from the positions before the tick);
3. the sum is cut to SPEED, so no member moves farther than a walker does, and the move slides along the navmesh's edge.
"""
from ecs.component import ComponentType
from ecs.naive_backend import NaiveBackend
from ecs.storage import StorageBackend
from ecs.sparse_backend import SparseSetBackend
from ecs.world import World
from std.math import sqrt
from geometry.vec import Real, Vec3
from spatial.cell_sort import CellSort
from nav.heightfield import NavBakeConfig
from nav.navmesh import NavMesh, bake_navmesh
from nav.nav_input import nav_tri, nav_box
from frontier.world import StaticBox

comptime SPEED = Real(1.4)  # metres per second
comptime SEPARATE = Real(0.7)  # metres between two members below which they push each other
comptime PUSH = Real(4.0)  # metres per second of push for a neighbour at distance 0, falling to 0 at SEPARATE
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
comptime ROUTES = 4
comptime PHASE_STEP = 7  # clip frames between one member's phase and the next's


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
struct CrowdPhase(ComponentType):
    comptime ID: Int = 41
    var offset: Int  # the member's clip frame is (the clock's frame + offset) mod the clip's length

    def member(self) -> Int:
        """The member's number: offsets are PHASE_STEP apart."""
        return self.offset // PHASE_STEP


@fieldwise_init
struct CrowdRoute(ComponentType):
    comptime ID: Int = 42
    var goal: Int  # the corner the member walks to now, 0 to ROUTES - 1; it advances on arrival


comptime SparseWorld = World[SparseSetBackend[CrowdPos, CrowdPhase, CrowdRoute]]
comptime NaiveWorld = World[NaiveBackend[CrowdPos, CrowdPhase, CrowdRoute]]


@fieldwise_init
struct CrowdRow(Copyable, ImplicitlyCopyable, Movable):
    var x: Real
    var z: Real
    var offset: Int
    var goal: Int


def floor_mesh(boxes: List[StaticBox]) raises -> NavMesh:
    """The 40 m floor with each box as an obstacle (the hub's pillars: plan W5), baked with the arena's settings."""
    var verts = List[Vec3]()
    var tris = List[Int]()
    nav_tri(verts, tris, Vec3(-20.0, 0.0, -20.0, 0.0), Vec3(-20.0, 0.0, 20.0, 0.0), Vec3(20.0, 0.0, -20.0, 0.0))
    nav_tri(verts, tris, Vec3(20.0, 0.0, -20.0, 0.0), Vec3(-20.0, 0.0, 20.0, 0.0), Vec3(20.0, 0.0, 20.0, 0.0))
    for bx in boxes:
        nav_box(verts, tris, bx.c, bx.h)
    return bake_navmesh(verts, tris, NavBakeConfig(0.25, 0.1, 1.8, 0.3, 0.4, 45.0, 16))


def _add_spots(mut out: List[Vec3], n: Int, mesh: NavMesh, first: Float64, z0: Float64, cols: Int, rows: Int, skip_first: Bool):
    """Add the points of a 1.2 m grid that a member can walk from, row by row, until there are n. The grid's first column is
    `first` spacings from the middle, its first row at z0."""
    for i in range(cols * rows):
        if len(out) >= n:
            return
        if skip_first and i % cols >= 8 and i % cols < 24 and i // cols >= 6:
            continue  # the first grid has it
        var p = Vec3(Real(Float64(i % cols) + first) * Real(1.2), Real(0.0), Real(Float64(i // cols) * 1.2) + Real(z0), Real(0.0))
        if mesh.find_span(p):
            out.append(p)


def start_spots(n: Int, mesh: NavMesh) raises -> List[Vec3]:
    """Where n members start (#181): points on the walkable floor, all different, the same for the same n and pillars. The
    first grid is 16 wide in the middle of the floor; a larger crowd fills the rest of the floor at 1.2 m (1,070 members on
    the hub's floor), then the points halfway between (0.85 m, then 0.6 m apart), then a quarter of the way (0.3 m). The
    floor keeps its 40 m: 2,000 members have 0.8 m2 each."""
    var out = List[Vec3](capacity=n)
    _add_spots(out, n, mesh, -8.0, -12.0, 16, 27, False)
    _add_spots(out, n, mesh, -16.0, -19.2, 33, 33, True)
    for shift in [(0.5, 0.6), (0.5, 0.0), (0.0, 0.6)]:
        _add_spots(out, n, mesh, -16.0 + shift[0], -19.2 + shift[1], 33, 33, False)
    for k in range(16):
        if k % 4 % 2 == 1 or k // 4 % 2 == 1:
            _add_spots(out, n, mesh, -16.0 + 0.25 * Float64(k % 4), -19.2 + 0.3 * Float64(k // 4), 33, 33, False)
    if len(out) < n:
        raise Error("crowd: the floor has room for " + String(len(out)) + " members, not " + String(n))
    return out^


def lanes(spots: List[Vec3]) -> List[Real]:
    """The lane of each member: the crowd spreads over a band round ROUTE_R, wide enough for ROOM m2 each while there is
    floor. Members keep the order they start in, from the centre out, so they need not cross to reach their lanes."""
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
        out[by_radius.items[i]] = sqrt(inner * inner + f * (outer * outer - inner * inner))
    return out^


def populate[Bk: StorageBackend](mut w: World[Bk], spots: List[Vec3]):
    """Spawn a member at each spot, phases spread by 7 frames."""
    for k in range(len(spots)):
        var e = w.spawn()
        w.set(e, CrowdPos(spots[k][0], spots[k][2]))
        w.set(e, CrowdPhase(PHASE_STEP * k))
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
            var v = loop_radius(x, z)
            for b in walls:
                var ox = max(abs(x - b.x) - b.hx, Real(0))
                var oz = max(abs(z - b.z) - b.hz, Real(0))
                var away = sqrt(ox * ox + oz * oz)
                var d = max(away - Real(0.6), Real(0)) / PILLAR_REACH
                if d < Real(1):
                    var at = b.lane
                    v = at + (v - at) * d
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


struct Neighbours(Movable):
    """A uniform grid over the floor, cells of SEPARATE: the members near a place."""

    comptime SIDE = 58  # cells of 0.7 m over -20 .. 20 m, and one to spare
    var cells: CellSort
    var cid: List[Int]
    var x: List[Real]  # by member number, so the order in which a backend lists its entities changes nothing
    var z: List[Real]

    def __init__(out self):
        self.cells = CellSort()
        self.cid = List[Int]()
        self.x = List[Real]()
        self.z = List[Real]()

    def build(mut self):
        self.cid.clear()
        for k in range(len(self.x)):
            self.cid.append(Self._cell(self.x[k]) + Self._cell(self.z[k]) * Self.SIDE)
        self.cells.build(self.cid, Self.SIDE * Self.SIDE)

    @staticmethod
    def _cell(v: Real) -> Int:
        return min(max(Int((v + FLOOR) / SEPARATE), 0), Self.SIDE - 1)

    def push(self, k: Int) -> Tuple[Real, Real]:
        """The velocity the neighbours of member k push it with."""
        var px = Real(0)
        var pz = Real(0)
        var cx = Self._cell(self.x[k])
        var cz = Self._cell(self.z[k])
        for iz in range(max(cz - 1, 0), min(cz + 2, Self.SIDE)):
            var row = iz * Self.SIDE
            for at in range(self.cells.start[row + max(cx - 1, 0)], self.cells.start[row + min(cx + 1, Self.SIDE - 1) + 1]):
                var j = self.cells.items[at]
                var dx = self.x[k] - self.x[j]
                var dz = self.z[k] - self.z[j]
                var d2 = dx * dx + dz * dz
                if j == k or d2 >= SEPARATE * SEPARATE:
                    continue
                var d = sqrt(d2)
                if d < Real(1e-4):  # at the same place: apart along x, the lower number to the left
                    px += -PUSH if k < j else PUSH
                    continue
                var f = PUSH * (Real(1) / d - Real(1) / SEPARATE)
                px += dx * f
                pz += dz * f
        return (px, pz)


def step_members[Bk: StorageBackend](
    mut w: World[Bk], flow: LoopFlow, mut near: Neighbours, lane: List[Real], mesh: NavMesh, dt: Real
) raises -> Int:
    """One tick (the module's docstring has the rule). Returns how many members came to a corner this tick."""
    var arrivals = 0
    for e in w.query2[CrowdPos, CrowdPhase]():
        var p = w.get[CrowdPos](e)
        var k = w.get[CrowdPhase](e).member()
        near.x[k] = p.x
        near.z[k] = p.z
    near.build()
    for e in w.query2[CrowdPos, CrowdPhase]():
        var k = w.get[CrowdPhase](e).member()
        var r = w.get[CrowdRoute](e)
        var x = near.x[k]
        var z = near.z[k]
        var way = flow.way(x, z, lane[k])
        var push = near.push(k)
        var vx = way[0] * SPEED + push[0]
        var vz = way[1] * SPEED + push[1]
        var speed = sqrt(vx * vx + vz * vz)
        if speed > SPEED:
            vx *= SPEED / speed
            vz *= SPEED / speed
        var to = Vec3(x + vx * dt, Real(0.0), z + vz * dt, Real(0.0))
        if not mesh.find_span(to):
            to = mesh.move_along(Vec3(x, Real(0.0), z, Real(0.0)), to)
        w.set(e, CrowdPos(to[0], to[2]))
        if corner_ahead(to[0], to[2]) == (r.goal + 1) % ROUTES:
            r.goal = (r.goal + 1) % ROUTES
            arrivals += 1
            w.set(e, r)
    return arrivals


def rows[Bk: StorageBackend](w: World[Bk]) -> List[CrowdRow]:
    var out = List[CrowdRow]()
    for e in w.query2[CrowdPos, CrowdPhase]():
        var p = w.get[CrowdPos](e)
        var ph = w.get[CrowdPhase](e)
        var rt = w.get[CrowdRoute](e)
        out.append(CrowdRow(p.x, p.z, ph.offset, rt.goal))
    return out^


def positions_hash(rows: List[CrowdRow]) -> UInt64:
    """A hash of the members' positions (quantised to mm), offsets, in the order given. W11: the worker and the page
    compute it the same way, so equal hashes mean equal crowds."""
    var acc = UInt64(0)
    for r in rows:
        var x = Float64(r.x)
        var z = Float64(r.z)
        var xi = Int(x * 1000.0 + 0.5) if x >= 0 else Int(x * 1000.0 - 0.5)
        var zi = Int(z * 1000.0 + 0.5) if z >= 0 else Int(z * 1000.0 - 0.5)
        acc = (acc * UInt64(1000003) + UInt64(xi + 1000000)) % UInt64(1000000007)
        acc = (acc * UInt64(1000003) + UInt64(zi + 1000000)) % UInt64(1000000007)
        acc = (acc * UInt64(1000003) + UInt64(r.offset)) % UInt64(1000000007)
    return acc


def _rebuild[Bk: StorageBackend](mut w: World[Bk], src: List[CrowdRow]):
    for r in src:
        var e = w.spawn()
        w.set(e, CrowdPos(r.x, r.z))
        w.set(e, CrowdPhase(r.offset))
        w.set(e, CrowdRoute(r.goal))


struct CrowdState(Movable):
    """The crowd in both backends, the way round the loop, and which backend is live."""

    var sparse: SparseWorld
    var naive: NaiveWorld
    var mesh: NavMesh
    var flow: LoopFlow
    var near: Neighbours
    var lane: List[Real]  # by member number
    var use_naive: Bool
    var n: Int
    var arrivals: Int  # corner arrivals over the whole run, both backends

    def __init__(out self, n: Int, boxes: List[StaticBox]) raises:
        self.sparse = SparseWorld()
        self.naive = NaiveWorld()
        self.mesh = floor_mesh(boxes)
        var spots = start_spots(n, self.mesh)
        self.lane = lanes(spots)
        populate(self.sparse, spots)
        populate(self.naive, spots)
        self.flow = LoopFlow(boxes)
        self.near = Neighbours()
        self.near.x = List[Real](length=n, fill=Real(0))
        self.near.z = List[Real](length=n, fill=Real(0))
        self.use_naive = False
        self.n = n
        self.arrivals = 0

    def backend_name(self) -> String:
        return "naive" if self.use_naive else "sparse-set"

    def step(mut self, dt: Real) raises:
        if self.use_naive:
            self.arrivals += step_members(self.naive, self.flow, self.near, self.lane, self.mesh, dt)
        else:
            self.arrivals += step_members(self.sparse, self.flow, self.near, self.lane, self.mesh, dt)

    def positions(self) raises -> List[CrowdRow]:
        if self.use_naive:
            return rows(self.naive)
        return rows(self.sparse)

    def switch(mut self) raises:
        """Flip the live backend. The newly live world is rebuilt from the old one, so the crowd does not jump."""
        var keep = self.positions()
        if self.use_naive:
            self.sparse = SparseWorld()
            _rebuild(self.sparse, keep)
        else:
            self.naive = NaiveWorld()
            _rebuild(self.naive, keep)
        self.use_naive = not self.use_naive

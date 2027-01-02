"""One run of the `?crowd=` crowd with one avoidance method, for scripts/crowd_methods.py (#183).

Same lanes, same starts, same walker for every method; only `Avoidance` and its numbers differ. ludens-core's `Orca`,
`SampledRvo` and `SocialForce` are used as they are. Three more are here, because nothing in core does them:

- `Push`: what `app/crowd.mojo` did before (4 m/s x (1 - d / 0.7 m) from every neighbour, no memory of the last velocity).
- `PowerLaw`: Karamouzas, Skinner, Guy, "Universal power law governing pedestrian interactions", PRL 113, 238701 (2014):
  a force from the time to collision, energy k / t^2 e^(-t / t0).
- `Heuristic`: Moussaid, Helbing, Theraulaz, "How simple rules determine pedestrian behavior and crowd disasters", PNAS 108
  (2011): walk in the direction that leaves the least way to go given the first collision, no faster than reaches it in tau.

    crowd_methods <method> <members> <seed> <pillars: hub, none, or a count placed by the seed> <seconds> <out.csv> [trace.f32] [name=value ...]

In wasm64 (scripts/crowd_methods.py time) the same words up to the seconds, and the settings, go to the export `crowd_methods_csv`,
which prints the csv. The csv has a row per second. The trace is little-endian float32: the number of members, the number of
pillars, x, z, half width, half depth of each pillar, then x, z, heading x, heading z of every member, 10 times a second."""
from std.math import exp, sqrt
from std.sys import argv
from std.time import perf_counter_ns
from geometry.trig import cos, sin
from geometry.vec import Real, Vec2, Vec3
from nav.crowd import Avoidance, CrowdParams, Orca, SampledRvo, SocialForce
from app.crowd import CrowdSim, CrowdRow, SPEED, floor_mesh, start_spots
from frontier.world import Frontier, StaticBox
from spatial.cell_sort import CellSort

comptime DT = Real(1.0 / 60.0)
comptime TRACE_EVERY = 6


def _dot(a: Vec2, b: Vec2) -> Real:
    return a[0] * b[0] + a[1] * b[1]


def _capped(v: Vec2, most: Real) -> Vec2:
    var l = sqrt(_dot(v, v))
    return v * (most / l) if l > most else v


@fieldwise_init
struct Push(Avoidance):
    var push: Real
    var reach: Real

    def velocity(
        mut self, i: Int, pos: List[Vec2], vel: List[Vec2], radius: List[Real], neigh: List[Int], pref: Vec2, max_speed: Real,
        params: CrowdParams, dt: Real,
    ) -> Vec2:
        var v = pref
        for j in neigh:
            var d = pos[i] - pos[j]
            var l = sqrt(_dot(d, d))
            if l >= self.reach:
                continue
            if l < Real(1e-4):
                v[0] += -self.push if i < j else self.push
                continue
            v += d * (self.push * (Real(1) / l - Real(1) / self.reach))
        return _capped(v, max_speed)


@fieldwise_init
struct PowerLaw(Avoidance):
    var k: Real
    var t0: Real
    var tau: Real  # relaxation towards the preferred velocity (s)
    var most: Real  # the largest acceleration (m/s2)

    def velocity(
        mut self, i: Int, pos: List[Vec2], vel: List[Vec2], radius: List[Real], neigh: List[Int], pref: Vec2, max_speed: Real,
        params: CrowdParams, dt: Real,
    ) -> Vec2:
        var f = (pref - vel[i]) / self.tau
        for j in neigh:
            var w = pos[j] - pos[i]
            var v = vel[i] - vel[j]
            var r = radius[i] + radius[j]
            var d2 = _dot(w, w)
            if d2 < r * r:  # touching already: the time until they would be this much nearer still
                r = max(sqrt(d2) * Real(0.99), Real(1e-3))
            var a = _dot(v, v)
            var b = _dot(w, v)
            var disc = b * b - a * (d2 - r * r)
            if disc <= Real(0) or a < Real(1e-6):
                continue
            var root = sqrt(disc)
            var t = (b - root) / a
            if t <= Real(1e-3) or t > Real(1e6):
                continue
            f += (v - (v * b - w * a) / root) * (-self.k * exp(-t / self.t0) / (a * t * t) * (Real(2) / t + Real(1) / self.t0))
        return _capped(vel[i] + _capped(f, self.most) * dt, max_speed)


struct Heuristic(Avoidance):
    var tau: Real  # time kept to the first collision, and of the relaxation (s)
    var see: Real  # how far ahead a way counts (m)
    var contact: Real  # acceleration per metre of overlap (1/s2)
    var ways: List[Vec2]  # cosine and sine of the directions tried

    def __init__(out self, tau: Real, see: Real, contact: Real, half_angle: Real, each_side: Int):
        self.tau = tau
        self.see = see
        self.contact = contact
        self.ways = List[Vec2]()
        for k in range(-each_side, each_side + 1):
            var a = half_angle * Real(k) / Real(each_side) * Real(3.14159265 / 180.0)
            self.ways.append(Vec2(cos(a), sin(a)))

    def velocity(
        mut self, i: Int, pos: List[Vec2], vel: List[Vec2], radius: List[Real], neigh: List[Int], pref: Vec2, max_speed: Real,
        params: CrowdParams, dt: Real,
    ) -> Vec2:
        var goal = pref / max(sqrt(_dot(pref, pref)), Real(1e-6))
        var best = goal
        var best_cost = Real(1e30)
        var best_free = self.see
        for w in self.ways:
            var dir = Vec2(goal[0] * w[0] - goal[1] * w[1], goal[0] * w[1] + goal[1] * w[0])
            var free = self.see
            for j in neigh:
                var p = pos[j] - pos[i]
                var v = dir * max_speed - vel[j]
                var r = radius[i] + radius[j]
                var c = _dot(p, p) - r * r
                var b = _dot(p, v)
                if b <= Real(0):
                    continue
                if c <= Real(0):
                    free = Real(0)
                    break
                var a = _dot(v, v)
                var disc = b * b - a * c
                if disc <= Real(0):
                    continue
                free = min(free, max_speed * (b - sqrt(disc)) / a)
            var cost = self.see * self.see + free * free - Real(2) * self.see * free * w[0]
            if cost < best_cost:
                best_cost = cost
                best = dir
                best_free = free
        var f = (best * min(max_speed, best_free / self.tau) - vel[i]) / self.tau
        for j in neigh:
            var d = pos[i] - pos[j]
            var l = sqrt(_dot(d, d))
            var over = radius[i] + radius[j] - l
            if over > Real(0) and l > Real(1e-4):
                f += d * (self.contact * over / l)
        return _capped(vel[i] + f * dt, max_speed)


struct Rand(Movable):
    """A small generator (Park and Miller's), so a seed means the same everywhere."""
    var s: Int

    def __init__(out self, seed: Int):
        self.s = seed * 7919 + 1

    def next(mut self) -> Real:
        self.s = self.s * 48271 % 2147483647
        return Real(Float64(self.s) / 2147483647.0)


def pillars_of(kind: String, mut rnd: Rand) raises -> List[StaticBox]:
    if kind == "none":
        return List[StaticBox]()
    if kind == "hub":
        var f = Frontier()
        return f.static_boxes(-20.0, -20.0, 20.0, 20.0, 1.0)
    # `count` pillars of the hub's size, at least 3.6 m between their edges and 2 m from the floor's edge (two pillars nearer
    # than 2.5 m trap the lanes, whatever the avoidance: docs/design/step7-crowd.md)
    var out = List[StaticBox]()
    while len(out) < Int(kind):
        var h = Real(0.5) + rnd.next() * Real(0.5)
        var x = (rnd.next() - Real(0.5)) * Real(32)
        var z = (rnd.next() - Real(0.5)) * Real(32)
        var clear = True
        for b in out:
            clear = clear and max(abs(b.c[0] - x) - b.h[0], abs(b.c[2] - z) - b.h[2]) - h > Real(3.6)
        if clear:
            out.append(StaticBox(Vec3(x, Real(1.5), z, Real(0)), Vec3(h, Real(1.5), h, Real(0))))
    return out^


def add_float(v: Real, mut out: List[UInt8]):
    var bits = UInt32(Float32(v).to_bits())
    for b in range(4):
        out.append(UInt8((bits >> UInt32(8 * b)) & UInt32(255)))


struct Options(Movable):
    var given: Dict[String, Float64]
    var used: Dict[String, Bool]

    def __init__(out self, words: List[String]) raises:
        self.given = Dict[String, Float64]()
        self.used = Dict[String, Bool]()
        for w in words:
            var kv = w.split("=")
            if len(kv) != 2:
                raise Error("want name=value, got " + w)
            self.given[String(kv[0])] = atof(kv[1])

    def get(mut self, name: String, default: Float64) raises -> Real:
        self.used[name] = True
        return Real(self.given[name] if name in self.given else default)

    def check(self) raises:
        for k in self.given.keys():
            if k not in self.used:
                raise Error("unknown setting " + k)


def nearest(rows: List[CrowdRow], mut cells: CellSort) -> List[Real]:
    """The distance of each member's nearest neighbour, looked for within 1 m."""
    var cid = List[Int](capacity=len(rows))
    for r in rows:
        cid.append(min(max(Int(r.x + Real(20)), 0), 39) + 40 * min(max(Int(r.z + Real(20)), 0), 39))
    cells.build(cid, 1600)
    var out = List[Real](length=len(rows), fill=Real(1))
    for i in range(len(rows)):
        var cx = cid[i] % 40
        var cz = cid[i] // 40
        for z in range(max(cz - 1, 0), min(cz + 2, 40)):
            for at in range(cells.start[40 * z + max(cx - 1, 0)], cells.start[40 * z + min(cx + 1, 39) + 1]):
                var j = cells.items[at]
                if j != i:
                    var dx = rows[i].x - rows[j].x
                    var dz = rows[i].z - rows[j].z
                    out[i] = min(out[i], sqrt(dx * dx + dz * dz))
    return out^


def run[A: Avoidance](var avoid: A, params: CrowdParams, mut opt: Options, job: List[String], tracing: Bool, mut trace: List[UInt8]) raises -> String:
    """The csv of one run; `job` is method, members, seed, pillars, seconds."""
    var n = Int(job[1])
    var seed = Int(job[2])
    var rnd = Rand(seed)
    var boxes = pillars_of(job[3], rnd)
    var seconds = Int(job[4])
    var body = opt.get("body", 0.25)
    opt.check()
    var mesh = floor_mesh(boxes)
    var spots = start_spots(n, mesh, boxes)
    if seed > 0:  # seed 0 starts as the page does
        for k in range(n):
            var p = spots[k] + Vec3((rnd.next() - Real(0.5)) * Real(0.2), Real(0), (rnd.next() - Real(0.5)) * Real(0.2), Real(0))
            if mesh.find_span(p):
                spots[k] = p
    var c = CrowdSim[A](spots, mesh^, boxes, avoid^, params, body)
    add_float(Real(n), trace)
    add_float(Real(len(boxes)), trace)
    for b in boxes:
        for v in [b.c[0], b.c[2], b.h[0], b.h[2]]:
            add_float(v, trace)
    var out = String("second,near30,near50,least,still,longest,standing,speed,against,sudden,off_heading_deg,slip,ms_tick,arrivals\n")
    var cells = CellSort()
    var before = c.positions()
    var last = before.copy()
    var stands = List[Int](length=n, fill=0)  # seconds in a row a member has barely moved
    var went = List[Vec2](length=n, fill=Vec2(0))  # each member's velocity over the last tick, as the rows show it
    for s in range(seconds):
        var ns = Int(0)
        var way = 0.0
        var against = 0
        var sudden = 0
        var off = 0.0
        var slip = 0.0
        var standing = 0
        var moving = 0
        for t in range(60):
            if tracing and t % TRACE_EVERY == 0:
                for r in last:
                    for v in [r.x, r.z, r.heading[0], r.heading[1]]:
                        add_float(v, trace)
            var t0 = perf_counter_ns()
            c.step(DT)
            ns += Int(perf_counter_ns() - t0)
            var now = c.positions()
            for k in range(n):
                var v = Vec2(now[k].x - last[k].x, now[k].z - last[k].z) / DT
                var speed = sqrt(_dot(v, v))
                way += Float64(speed)
                var lane = c.flow.way(last[k].x, last[k].z, c.steer.lane[now[k].member])
                against += Int(v[0] * lane[0] + v[1] * lane[1] < Real(0))
                standing += Int(speed < Real(0.2))
                var u = went[k]
                went[k] = v
                var both = sqrt(_dot(u, u)) * speed
                if both > Real(0.04):
                    moving += 1
                    # a turn of more than 180 degrees a second: 3 degrees in a tick
                    sudden += Int(_dot(u, v) < both * Real(0.99862953))
                    off += Float64(abs(now[k].heading[0] * v[1] - now[k].heading[1] * v[0]) / speed)
                # how fast a planted foot moves over the floor when the legs follow the way walked forwards: what goes
                # across the heading, and the turn of the body about a foot 0.25 m from its middle
                var across = now[k].heading[0] * v[1] - now[k].heading[1] * v[0]
                var spin = (last[k].heading[0] * now[k].heading[1] - last[k].heading[1] * now[k].heading[0]) / DT * Real(0.25)
                slip += Float64(sqrt(across * across + spin * spin))
            last = now^
        var near30 = 0
        var near50 = 0
        var least = Real(1)
        for d in nearest(last, cells):
            near30 += Int(d < Real(0.3))
            near50 += Int(d < Real(0.5))
            least = min(least, d)
        var still = 0
        var longest = 0
        for k in range(n):
            var dx = last[k].x - before[k].x
            var dz = last[k].z - before[k].z
            var stood = dx * dx + dz * dz < Real(0.49)
            still += Int(stood)
            stands[k] = stands[k] + 1 if stood else 0
            longest = max(longest, stands[k])
        before = last.copy()
        var steps = Float64(n * 60)
        out += String(t"{s + 1},{Float64(near30) / Float64(n)},{Float64(near50) / Float64(n)},{least},{Float64(still) / Float64(n)},{longest},")
        out += String(t"{Float64(standing) / steps},{way / steps},{Float64(against) / steps},{Float64(sudden) / steps},")
        out += String(t"{off / Float64(max(moving, 1)) * 57.29578},{slip / steps},{Float64(ns) / 60.0e6},{c.arrivals}\n")
    return out^


def measure(job: List[String], settings: List[String], tracing: Bool, mut trace: List[UInt8]) raises -> String:
    var opt = Options(settings)
    var m = job[0]
    var p = CrowdParams.default()
    p.neighbor_dist = opt.get("reach", 0.7 if m == "push" else 2.0)
    p.max_neighbors = Int(opt.get("neighbours", 64.0 if m == "push" else 10.0))
    p.time_horizon = opt.get("horizon", 2.0)
    if m == "push":
        return run(Push(opt.get("push", 4.0), p.neighbor_dist), p, opt, job, tracing, trace)
    elif m == "orca":
        return run(Orca(), p, opt, job, tracing, trace)
    elif m == "rvo":
        return run(SampledRvo(Int(opt.get("rings", 4.0)), Int(opt.get("dirs", 24.0)), opt.get("weight", 6.0)), p, opt, job, tracing, trace)
    elif m == "force":
        return run(SocialForce(opt.get("tau", 0.5), opt.get("a", 8.0), opt.get("b", 0.3)), p, opt, job, tracing, trace)
    elif m == "powerlaw":
        return run(PowerLaw(opt.get("k", 1.5), opt.get("t0", 3.0), opt.get("tau", 0.54), opt.get("most", 20.0)), p, opt, job, tracing, trace)
    elif m == "heuristic":
        return run(Heuristic(opt.get("tau", 0.5), opt.get("see", 8.0), opt.get("contact", 60.0), opt.get("half_angle", 75.0), Int(opt.get("each_side", 7.0))), p, opt, job, tracing, trace)
    raise Error("unknown method " + m)


def main() raises:
    var words = List[String]()
    for w in argv():
        words.append(String(w))
    var tracing = len(words) > 7 and "=" not in words[7]
    var trace = List[UInt8]()
    var csv = measure(List(words[1:6]), List(words[8 if tracing else 7:]), tracing, trace)
    with open(words[6], "w") as f:
        f.write(csv)
    if tracing:
        with open(words[7], "w") as f:
            f.write_bytes(trace)


@export
def crowd_methods_csv(text: UInt64, length: Int32) abi("C"):
    """Print the csv of the run that `text` (UTF-8) asks for."""
    var words = List[String]()
    var at = Pointer[UInt8, MutUnsafeUntrackedOrigin](unsafe_from_address=Int(text))
    var word = String()
    for i in range(Int(length)):
        var c = at.unsafe_offset(i)[]
        if c == UInt8(32):
            words.append(word)
            word = String()
        else:
            word += chr(Int(c))
    words.append(word)
    var trace = List[UInt8]()
    try:
        print(measure(List(words[:5]), List(words[5:]), False, trace))
    except e:
        print("crowd_methods_csv:", e)

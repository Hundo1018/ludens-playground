"""Ember's rooms: side-view tile rooms made from a run seed (ludens-playground #131).

A run is `RUN_ROOMS` rooms in a fixed order of kinds (`room_kind`): a shrine, combat rooms that get harder, a second
shrine, more combat, the boss. Each room is made from `sub_seed(run_seed, index, purpose)`, so the floor, the
platforms and the enemies of room 4 do not change when room 2's generator draws one more number (the roguelike and
procedural-gen skills: one run seed, a sub-seed per purpose).

A combat room, left to right:
  * the floor: `procedural.noise.perlin2` along x, held for at least `MIN_RUN` columns and stepped by at most 2 tiles,
    flat for `FLAT_ENDS` columns at both ends (the doors);
  * one-way platforms (`physics2d.tile2d.TILE_ONE_WAY`) 3 tiles above the highest floor under them, some with a
    second one 3 tiles higher: 3 tiles is inside the measured single jump (tests/ember_native.mojo), so the generator
    never makes a ledge the player cannot reach;
  * enemy spots on the floor and on platforms, bought from a budget that grows with the room's tier;
  * torches on the back wall every 7 to 10 columns: where the lights, the 3D sconces and the candle sprites go.

`unreachable(room)` walks the surfaces with the same 3-tile rule and counts the spots and doors it cannot reach; the
native test runs it over 300 seeds.
"""

from geometry.vec import Real, Vec2
from scheduler.rng import Pcg32, SplitMix64, range_i
from procedural.noise import perlin2
from physics2d.tile2d import TileGrid2, TILE_SOLID, TILE_ONE_WAY

comptime RUN_ROOMS = 7

comptime ROOM_H = 20
comptime COMBAT_W = 64
comptime SHRINE_W = 36
comptime BOSS_W = 44
comptime MIN_RUN = 4
comptime FLAT_ENDS = 9
comptime RISE = 3  # tiles a platform sits above the surface below it

comptime PURPOSE_FLOOR: UInt64 = 1
comptime PURPOSE_PLATFORMS: UInt64 = 2
comptime PURPOSE_ENEMIES: UInt64 = 3
comptime PURPOSE_DECOR: UInt64 = 4
comptime PURPOSE_BOONS: UInt64 = 5
comptime PURPOSE_DROPS: UInt64 = 6
comptime PURPOSE_AI: UInt64 = 7


enum RoomKind(Equatable, ImplicitlyCopyable, Writable):
    """What a room of the run is for."""

    case shrine
    case combat
    case boss


enum FoeKind(Equatable, ImplicitlyCopyable, Writable):
    """The enemies of the run."""

    case ghoul
    case wizard
    case seraph


def sub_seed(run_seed: UInt64, index: Int, purpose: UInt64) -> UInt64:
    """The seed of one purpose in one room of a run."""
    var s = SplitMix64(run_seed ^ (UInt64(index + 1) * 0x9E3779B97F4A7C15) ^ (purpose * 0xD1B54A32D192ED03))
    return s.next_u64()


def room_kind(index: Int) -> RoomKind:
    if index == 0 or index == 3:
        return RoomKind.shrine
    if index >= RUN_ROOMS - 1:
        return RoomKind.boss
    return RoomKind.combat


def room_tier(index: Int) -> Int:
    """How hard a combat room is, 1 .. 4: the count of combat rooms up to and including this one."""
    var t = 0
    for i in range(index + 1):
        if room_kind(i) == RoomKind.combat:
            t += 1
    return t


@fieldwise_init
struct Platform(Copyable, ImplicitlyCopyable, Movable):
    var x0: Int
    var x1: Int  # one past the last column
    var row: Int  # the one-way tile row; the surface is at row + 1


@fieldwise_init
struct Spot(Copyable, ImplicitlyCopyable, Movable):
    var foe: FoeKind
    var x: Real
    var y: Real  # the surface the enemy stands on (a seraph: where it hovers)
    var surface: Int  # -1 the floor, else an index into Room.plats


struct Room(Copyable, Movable):
    var kind: RoomKind
    var index: Int
    var seed: UInt64
    var width: Int
    var height: Int
    var grid: TileGrid2
    var floor: List[Int]  # solid rows per column: the floor's surface is at y = floor[c]
    var plats: List[Platform]
    var spots: List[Spot]
    var torches: List[Vec2]
    var windows: List[Vec2]
    var entry: Vec2  # the player's feet when the room starts
    var exit_x: Real  # the door's centre column; it stands on the floor there
    var keeper_x: Real  # a shrine's keeper; -1 elsewhere

    def __init__(out self, kind: RoomKind, index: Int, seed: UInt64, width: Int) raises:
        self.kind = kind
        self.index = index
        self.seed = seed
        self.width = width
        self.height = ROOM_H
        self.grid = TileGrid2(Vec2(0, 0), 1, width, ROOM_H)
        self.floor = List[Int](length=width, fill=3)
        self.plats = List[Platform]()
        self.spots = List[Spot]()
        self.torches = List[Vec2]()
        self.windows = List[Vec2]()
        self.entry = Vec2(3.5, 3)
        self.exit_x = Real(width) - 3.5
        self.keeper_x = -1

    def floor_at(self, x: Real) -> Real:
        var c = Int(x)
        if c < 0:
            c = 0
        if c >= self.width:
            c = self.width - 1
        return Real(self.floor[c])

    def _bake(mut self) raises:
        """Write the floor, the walls, the ceiling and the platforms into the tile grid."""
        for c in range(self.width):
            var top = self.floor[c]
            if c == 0 or c == self.width - 1:
                top = self.height
            for r in range(top):
                self.grid.set(c, r, TILE_SOLID)
            self.grid.set(c, self.height - 1, TILE_SOLID)
        for p in self.plats:
            for c in range(p.x0, p.x1):
                self.grid.set(c, p.row, TILE_ONE_WAY)

    def _torches(mut self, mut rng: Pcg32):
        var c = range_i(rng, 4, 7)
        while c < self.width - 3:
            self.torches.append(Vec2(Real(c) + 0.5, Real(self.floor[c]) + 3.4))
            if range_i(rng, 0, 3) == 0 and c + 4 < self.width - 3:
                self.windows.append(Vec2(Real(c) + 4.0, Real(self.floor[c + 4]) + 5.5))
            c += range_i(rng, 7, 11)


def _shrine(index: Int, seed: UInt64) raises -> Room:
    var room = Room(RoomKind.shrine, index, seed, SHRINE_W)
    room.keeper_x = 21.5
    room.plats.append(Platform(8, 13, 5))
    room._bake()
    var rng = Pcg32.seeded(sub_seed(seed, index, PURPOSE_DECOR))
    room._torches(rng)
    return room^


def _boss(index: Int, seed: UInt64) raises -> Room:
    var room = Room(RoomKind.boss, index, seed, BOSS_W)
    room.plats.append(Platform(6, 12, 5))
    room.plats.append(Platform(32, 38, 5))
    room.plats.append(Platform(17, 27, 8))
    room.spots.append(Spot(FoeKind.seraph, 30.0, 10.0, -1))
    room._bake()
    var rng = Pcg32.seeded(sub_seed(seed, index, PURPOSE_DECOR))
    room._torches(rng)
    return room^


def _combat(index: Int, seed: UInt64) raises -> Room:
    var room = Room(RoomKind.combat, index, seed, COMBAT_W)
    var w = room.width
    # floor: noise along x, held and stepped
    var fseed = Int(sub_seed(seed, index, PURPOSE_FLOOR) & 0x7FFFFFFF)
    var cur = 3
    var run = 0
    for c in range(w):
        if c >= FLAT_ENDS and c < w - FLAT_ENDS:
            var n = perlin2(Real(c) * 0.13, 0.37, fseed)
            var want = 3 + Int(n * 3.2 + 100.5) - 100
            want = max(2, min(want, 5))
            if run >= MIN_RUN and want != cur:
                cur += max(-2, min(want - cur, 2))
                run = 0
        room.floor[c] = cur
        run += 1
    # platforms
    var prng = Pcg32.seeded(sub_seed(seed, index, PURPOSE_PLATFORMS))
    var x = 10 + range_i(prng, 0, 4)
    while x < w - 12:
        var n = range_i(prng, 4, 9)
        if x + n > w - 10:
            n = w - 10 - x
        var gap = range_i(prng, 2, 6)
        if n >= 3 and range_i(prng, 0, 100) < 62:
            var base = 0
            for c in range(x, x + n):
                base = max(base, room.floor[c])
            var row = base + RISE - 1
            room.plats.append(Platform(x, x + n, row))
            if n >= 5 and row + RISE + 4 < ROOM_H and range_i(prng, 0, 100) < 45:
                room.plats.append(Platform(x + 1, x + n - 1, row + RISE))
        x += n + gap
    # enemies: a budget spent on spots at least 4 columns apart
    var erng = Pcg32.seeded(sub_seed(seed, index, PURPOSE_ENEMIES))
    var tier = room_tier(index)
    var budget = 3 + 2 * tier
    var cand = List[Spot]()
    var c = 16
    while c < w - 9:
        cand.append(Spot(FoeKind.ghoul, Real(c) + 0.5, Real(room.floor[c]), -1))
        c += 4
    for i in range(len(room.plats)):
        var p = room.plats[i]
        if p.x0 >= 14:
            cand.append(Spot(FoeKind.wizard, Real(p.x0 + p.x1) * 0.5, Real(p.row + 1), i))
    # Fisher-Yates with the room's own generator
    var i = len(cand) - 1
    while i > 0:
        var j = range_i(erng, 0, i + 1)
        var t = cand[i]
        cand[i] = cand[j]
        cand[j] = t
        i -= 1
    for s in cand:
        if budget <= 0:
            break
        var foe = s.foe
        if foe == FoeKind.ghoul and tier >= 2 and range_i(erng, 0, 100) < 25:
            foe = FoeKind.wizard  # a caster on the ground
        var cost = 2 if foe == FoeKind.wizard else 1
        if cost > budget:
            foe = FoeKind.ghoul
            cost = 1
            if s.surface >= 0:
                continue  # ghouls patrol the floor only
        room.spots.append(Spot(foe, s.x, s.y, s.surface))
        budget -= cost
    room._bake()
    var drng = Pcg32.seeded(sub_seed(seed, index, PURPOSE_DECOR))
    room._torches(drng)
    return room^


def make_room(run_seed: UInt64, index: Int) raises -> Room:
    var kind = room_kind(index)
    if kind == RoomKind.shrine:
        return _shrine(index, run_seed)
    if kind == RoomKind.boss:
        return _boss(index, run_seed)
    return _combat(index, run_seed)


def unreachable(room: Room) -> Int:
    """Spots and doors the player cannot walk and jump to from the entry, with jumps of at most `RISE` tiles up."""
    var w = room.width
    var col = List[Bool](length=w, fill=False)
    var plat = List[Bool](length=len(room.plats), fill=False)
    col[Int(room.entry[0])] = True
    var changed = True
    while changed:
        changed = False
        for c in range(1, w - 1):
            if not col[c]:
                continue
            for d in [-1, 1]:
                var n = c + d
                if n >= 1 and n < w - 1 and not col[n] and room.floor[n] - room.floor[c] <= RISE:
                    col[n] = True
                    changed = True
        for i in range(len(room.plats)):
            var p = room.plats[i]
            var top = p.row + 1
            if not plat[i]:
                for c in range(max(1, p.x0 - 1), min(w - 1, p.x1 + 1)):
                    if col[c] and top - room.floor[c] <= RISE:
                        plat[i] = True
                for j in range(len(room.plats)):
                    var q = room.plats[j]
                    if plat[j] and q.x0 < p.x1 + 1 and p.x0 < q.x1 + 1 and top - (q.row + 1) <= RISE:
                        plat[i] = True
                if plat[i]:
                    changed = True
            else:
                # dropping off a platform reaches the floor under and beside it
                for c in range(max(1, p.x0 - 1), min(w - 1, p.x1 + 1)):
                    if not col[c]:
                        col[c] = True
                        changed = True
    var bad = 0
    for s in room.spots:
        if s.foe == FoeKind.seraph:
            continue
        if s.surface < 0:
            if not col[Int(s.x)]:
                bad += 1
        elif not plat[s.surface]:
            bad += 1
    if not col[Int(room.exit_x)]:
        bad += 1
    return bad

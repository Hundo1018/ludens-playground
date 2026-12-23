"""Delve: a turn-based roguelike, the roguelike acceptance game of ludens-playground #125.

Started from the prompt "做一款回合制肉鴿：永久死亡、用種子隨機生成地牢、存檔保留解鎖", which the engine's UserPromptSubmit
hook routed to the external skills gamedev/roguelike, gamedev/procedural-gen and gamedev/save-systems (ludens-engine
`docs/external-skills.toml`). What each skill asks for, and where it went:

  * one run seed, a sub-seed per floor and purpose (generation never shares a stream with combat): `sub_seed` over
    ludens-core `scheduler.rng` (`SplitMix64`, `Pcg32`).
  * floors from BSP rooms and corridors, accepted only when every floor cell and the stairs are reachable from the
    spawn: ludens-core `procedural.levelgen` (`bsp_rooms`, `Grid.reachable`).
  * an energy scheduler for turn order (game rules, `_run_until_player`): each actor gains `speed` energy per tick and
    acts at `ENERGY`; ties go to the lower index, so the order is the same on every target.
  * loot from a weighted drop table: ludens-core `gameplay.inventory` (`LootTable`, `Inventory`).
  * run state apart from profile state: permadeath wipes the run and keeps the profile (`gameplay.flow.Flags`: runs,
    deepest floor, kills). `save_run` / `save_profile` are two sections written with `gameplay.save.SaveWriter`.

Gaps the skills hit (ludens-core #174, grid tools): no shadowcasting field of view and no A* on a tile grid. Monsters
see the player within `SIGHT` tiles (Chebyshev distance, walls ignored) and step greedily; the test bot walks to the
stairs by a breadth-first search over the `Grid` (`grid_next_step`), to be replaced by #174's grid A*.
"""

from procedural.levelgen import bsp_rooms, Grid, Room
from scheduler.rng import Pcg32, SplitMix64, range_i
from gameplay.inventory import Inventory, LootTable
from gameplay.flow import Flags, FlagKind
from gameplay.save import SaveWriter, SaveReader

comptime W = 40
comptime H = 24
comptime MIN_LEAF = 8
comptime ENERGY = 100
comptime SIGHT = 7
comptime PLAYER_HP = 30

comptime P_FLOOR = 1
comptime P_SPAWN = 2
comptime P_LOOT = 3
comptime P_COMBAT = 4

comptime ITEM_POTION = 0
comptime ITEM_GOLD = 1
comptime ITEM_KEY = 2


def sub_seed(run_seed: UInt64, floor: Int, purpose: Int) -> UInt64:
    """A seed for one (floor, purpose): changing how often combat rolls never changes floor 3's layout."""
    var sm = SplitMix64.seeded(run_seed ^ (UInt64(floor) * 0x9E3779B97F4A7C15) ^ (UInt64(purpose) << 56))
    return sm.next_u64()


@fieldwise_init
struct Actor(Copyable, ImplicitlyCopyable, Movable):
    var x: Int
    var y: Int
    var hp: Int
    var atk: Int
    var speed: Int
    var energy: Int


def _put(mut b: List[UInt8], v: Int):
    var u = UInt64(v)
    for k in range(8):
        b.append(UInt8((u >> UInt64(8 * k)) & 0xFF))


def _get(b: List[UInt8], mut at: Int) raises -> Int:
    if at + 8 > len(b):
        raise Error("delve: truncated save")
    var u = UInt64(0)
    for k in range(8):
        u |= UInt64(b[at + k]) << UInt64(8 * k)
    at += 8
    return Int(u)


def grid_next_step(g: Grid, sx: Int, sy: Int, gx: Int, gy: Int) -> Tuple[Int, Int]:
    """First step of a shortest 4-connected path from (sx, sy) to (gx, gy) on floor cells; (0, 0) when none.
    Breadth-first search in fixed neighbour order (+x, +y, -x, -y), so the path is the same on every target.
    A stand-in for ludens-core #174 (grid A* and flow fields)."""
    if sx == gx and sy == gy:
        return (0, 0)
    var n = g.w * g.h
    var prev = List[Int](length=n, fill=-1)
    var q = List[Int]()
    var start = sy * g.w + sx
    var goal = gy * g.w + gx
    prev[start] = start
    q.append(start)
    var head = 0
    while head < len(q):
        var k = q[head]
        head += 1
        if k == goal:
            break
        var x = k % g.w
        var y = k // g.w
        for d in range(4):
            var nx = x + (1 if d == 0 else (-1 if d == 2 else 0))
            var ny = y + (1 if d == 1 else (-1 if d == 3 else 0))
            if nx < 0 or ny < 0 or nx >= g.w or ny >= g.h:
                continue
            var nk = ny * g.w + nx
            if prev[nk] < 0 and g.c[nk] != 0:
                prev[nk] = k
                q.append(nk)
    if prev[goal] < 0:
        return (0, 0)
    var k = goal
    while prev[k] != start:
        k = prev[k]
    return ((k % g.w) - sx, (k // g.w) - sy)


struct Delve(Movable):
    var run_seed: UInt64
    var floor: Int
    var grid: Grid
    var rooms: List[Room]
    var actors: List[Actor]  # [0] is the player
    var stairs_x: Int
    var stairs_y: Int
    var inv: Inventory
    var loot: LootTable
    var combat: Pcg32
    var turns: Int
    var profile: Flags
    var f_runs: Int
    var f_deepest: Int
    var f_kills: Int
    var deaths: Int

    def __init__(out self, seed: UInt64) raises:
        self.run_seed = seed
        self.floor = 0
        self.grid = Grid(1, 1)
        self.rooms = List[Room]()
        self.actors = List[Actor]()
        self.stairs_x = 0
        self.stairs_y = 0
        self.inv = Inventory(8, [5, 999, 1])
        self.loot = LootTable()
        self.loot.add(ITEM_GOLD, 6, 1, 10)
        self.loot.add(ITEM_POTION, 3)
        self.loot.add(ITEM_KEY, 1)
        self.combat = Pcg32.seeded(sub_seed(seed, 0, P_COMBAT))
        self.turns = 0
        self.profile = Flags()
        self.f_runs = self.profile.declare("runs", FlagKind.int)
        self.f_deepest = self.profile.declare("deepest", FlagKind.int)
        self.f_kills = self.profile.declare("kills", FlagKind.int)
        self.deaths = 0
        self.actors.append(Actor(0, 0, PLAYER_HP, 4, 10, ENERGY))
        self.enter_floor(1)

    def __init__(out self, *, deinit move: Self):
        self.run_seed = move.run_seed
        self.floor = move.floor
        self.grid = move.grid^
        self.rooms = move.rooms^
        self.actors = move.actors^
        self.stairs_x = move.stairs_x
        self.stairs_y = move.stairs_y
        self.inv = move.inv^
        self.loot = move.loot^
        self.combat = move.combat^
        self.turns = move.turns
        self.profile = move.profile^
        self.f_runs = move.f_runs
        self.f_deepest = move.f_deepest
        self.f_kills = move.f_kills
        self.deaths = move.deaths

    # ---- floors -------------------------------------------------------------------------------------------------

    def floor_accepted(self) -> Bool:
        """The procedural-gen skill's acceptance check: every floor cell, and so the stairs, reachable from the spawn."""
        var r0 = self.rooms[0]
        return self.grid.reachable(r0.cx(), r0.cy()) == self.grid.count(1) and self.grid.at(self.stairs_x, self.stairs_y) != 0

    def enter_floor(mut self, floor: Int) raises:
        self.floor = floor
        var gen = bsp_rooms(W, H, MIN_LEAF, Int(sub_seed(self.run_seed, floor, P_FLOOR) >> 1))
        self.grid = gen[0].copy()
        self.rooms = gen[1].copy()
        var last = self.rooms[len(self.rooms) - 1]
        self.stairs_x = last.cx()
        self.stairs_y = last.cy()
        var p = self.actors[0]
        p.x = self.rooms[0].cx()
        p.y = self.rooms[0].cy()
        p.energy = ENERGY
        var keep = List[Actor]()
        keep.append(p)
        self.actors = keep^
        var spawn = Pcg32.seeded(sub_seed(self.run_seed, floor, P_SPAWN))
        for i in range(1, len(self.rooms)):
            var r = self.rooms[i]
            var count = range_i(spawn, 0, 2) + (1 if floor >= 3 else 0)
            for _ in range(count):
                var x = r.x + range_i(spawn, 0, max(1, r.w))
                var y = r.y + range_i(spawn, 0, max(1, r.h))
                if self.grid.at(x, y) != 0 and self._actor_at(x, y) < 0 and not (x == self.stairs_x and y == self.stairs_y):
                    self.actors.append(Actor(x, y, 4 + floor, 1 + floor // 2, 8 + range_i(spawn, 0, 5), 0))
        if floor > self.profile.get(self.f_deepest):
            self.profile.set(self.f_deepest, floor)

    def _actor_at(self, x: Int, y: Int) -> Int:
        for i in range(len(self.actors)):
            if self.actors[i].hp > 0 and self.actors[i].x == x and self.actors[i].y == y:
                return i
        return -1

    # ---- turns --------------------------------------------------------------------------------------------------

    def _hit(mut self, attacker: Int, target: Int) raises:
        var dmg = self.actors[attacker].atk + range_i(self.combat, 0, 3)
        self.actors[target].hp -= dmg
        if self.actors[target].hp > 0:
            return
        if target == 0:
            self._die()
            return
        self.profile.set(self.f_kills, self.profile.get(self.f_kills) + 1)
        var seed = sub_seed(self.run_seed, self.floor, P_LOOT) ^ UInt64(self.turns * 131 + target)
        for drop in self.loot.roll(seed, 1):
            _ = self.inv.add(drop[0], drop[1])

    def _die(mut self) raises:
        """Permadeath: the run is gone, the profile (runs, deepest, kills) stays; the next run gets a new seed."""
        self.deaths += 1
        self.profile.set(self.f_runs, self.profile.get(self.f_runs) + 1)
        var next_seed = sub_seed(self.run_seed, 1000 + self.deaths, P_FLOOR)
        self.run_seed = next_seed
        self.combat = Pcg32.seeded(sub_seed(next_seed, 0, P_COMBAT))
        self.inv = Inventory(8, [5, 999, 1])
        self.turns = 0
        self.actors[0] = Actor(0, 0, PLAYER_HP, 4, 10, ENERGY)
        self.enter_floor(1)

    def _monster_act(mut self, i: Int) raises:
        var m = self.actors[i]
        var p = self.actors[0]
        var dx = p.x - m.x
        var dy = p.y - m.y
        if abs(dx) + abs(dy) == 1:
            self._hit(i, 0)
            return
        if max(abs(dx), abs(dy)) > SIGHT:
            return
        var sx = 1 if dx > 0 else (-1 if dx < 0 else 0)
        var sy = 1 if dy > 0 else (-1 if dy < 0 else 0)
        if abs(dx) >= abs(dy):
            if self._free(m.x + sx, m.y):
                self.actors[i].x += sx
            elif self._free(m.x, m.y + sy):
                self.actors[i].y += sy
        else:
            if self._free(m.x, m.y + sy):
                self.actors[i].y += sy
            elif self._free(m.x + sx, m.y):
                self.actors[i].x += sx

    def _free(self, x: Int, y: Int) -> Bool:
        return x >= 0 and y >= 0 and x < W and y < H and self.grid.at(x, y) != 0 and self._actor_at(x, y) < 0

    def _run_until_player(mut self) raises:
        """The energy scheduler: monsters with energy act (lowest index first); when nobody can act, everyone alive gains
        `speed`. Returns when the player can act."""
        var rounds = 0
        while self.actors[0].energy < ENERGY:
            var acted = False
            for i in range(1, len(self.actors)):
                if self.actors[i].hp > 0 and self.actors[i].energy >= ENERGY:
                    self.actors[i].energy -= ENERGY
                    self._monster_act(i)
                    acted = True
                    if self.actors[0].energy >= ENERGY:  # the player died and a new run started
                        return
            if not acted:
                for i in range(len(self.actors)):
                    if self.actors[i].hp > 0:
                        self.actors[i].energy += self.actors[i].speed
            rounds += 1
            if rounds > 10000:
                raise Error("delve: scheduler did not reach the player")

    def act(mut self, dx: Int, dy: Int) raises:
        """One player action: move, bump-attack, or wait (0, 0). Taking the stairs is moving onto them."""
        self.turns += 1
        var p = self.actors[0]
        var tx = p.x + dx
        var ty = p.y + dy
        var who = self._actor_at(tx, ty) if (dx != 0 or dy != 0) else -1
        self.actors[0].energy -= ENERGY
        if who > 0:
            self._hit(0, who)
        elif (dx != 0 or dy != 0) and self._free(tx, ty):
            self.actors[0].x = tx
            self.actors[0].y = ty
            if tx == self.stairs_x and ty == self.stairs_y:
                self.enter_floor(self.floor + 1)
                return
        self._run_until_player()

    def bot_step(self) -> Tuple[Int, Int]:
        """The test player: attack an adjacent monster, else walk toward the stairs."""
        var p = self.actors[0]
        for i in range(1, len(self.actors)):
            var m = self.actors[i]
            if m.hp > 0 and abs(m.x - p.x) + abs(m.y - p.y) == 1:
                return (m.x - p.x, m.y - p.y)
        return grid_next_step(self.grid, p.x, p.y, self.stairs_x, self.stairs_y)

    # ---- saves --------------------------------------------------------------------------------------------------

    def save_run(self) -> List[UInt8]:
        """Run state: seed, floor, turns, the actors and the inventory. The floor itself is rebuilt from the seed."""
        var b = List[UInt8]()
        _put(b, Int(self.run_seed))
        _put(b, self.floor)
        _put(b, self.turns)
        _put(b, self.deaths)
        _put(b, len(self.actors))
        for a in self.actors:
            for v in [a.x, a.y, a.hp, a.atk, a.speed, a.energy]:
                _put(b, v)
        for k in range(len(self.inv.item)):
            _put(b, self.inv.item[k])
            _put(b, self.inv.count[k])
        var w = SaveWriter()
        w.add_raw("run", b)
        w.add_raw("profile", self.profile.to_bytes())
        return w.bytes()

    def load_run(mut self, data: List[UInt8]) raises:
        var r = SaveReader(data.copy())
        if not r.has("run"):
            raise Error("delve: no run section")
        var b = r.raw("run")
        var at = 0
        self.run_seed = UInt64(_get(b, at))
        var floor = _get(b, at)
        self.turns = _get(b, at)
        self.deaths = _get(b, at)
        self.enter_floor(floor)
        var n = _get(b, at)
        var actors = List[Actor]()
        for _ in range(n):
            var x = _get(b, at)
            var y = _get(b, at)
            var hp = _get(b, at)
            var atk = _get(b, at)
            var speed = _get(b, at)
            var energy = _get(b, at)
            actors.append(Actor(x, y, hp, atk, speed, energy))
        self.actors = actors^
        for k in range(len(self.inv.item)):
            self.inv.item[k] = _get(b, at)
            self.inv.count[k] = _get(b, at)
        self.combat = Pcg32.seeded(sub_seed(self.run_seed, 0, P_COMBAT) ^ UInt64(self.turns))
        if r.has("profile"):
            self.profile.load(r.raw("profile"))

    def copy_stats(self) -> Tuple[Int, Int, Int, Int]:
        """Floor, player hit points, kills and deepest floor: what the HUD shows."""
        return (self.floor, self.actors[0].hp, self.profile.get(self.f_kills), self.profile.get(self.f_deepest))

    def hash(self) -> UInt64:
        var h = UInt64(14695981039346656037)
        for v in [Int(self.run_seed), self.floor, self.turns, self.deaths, self.stairs_x, self.stairs_y,
                  self.profile.get(self.f_runs), self.profile.get(self.f_deepest), self.profile.get(self.f_kills)]:
            h = (h ^ UInt64(v)) * 0x100000001B3
        for a in self.actors:
            for v in [a.x, a.y, a.hp, a.energy]:
                h = (h ^ UInt64(v)) * 0x100000001B3
        for k in range(len(self.inv.item)):
            h = (h ^ UInt64(self.inv.item[k] + 7 * self.inv.count[k])) * 0x100000001B3
        return h

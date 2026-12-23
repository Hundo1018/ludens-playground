"""Bastion: a grid tower defense, the tower-defense acceptance game of ludens-playground #125.

Started from the prompt "做一款塔防：敵人按波次沿路徑前進，玩家放置防禦塔", which the prompt hook routed to the external
skills gamedev/tower-defense and gamedev/game-ai (ludens-engine `docs/external-skills.toml`). Where each thing the
skills ask for went:

  * towers, enemies and waves as data: two ludens-engine `game.table` tables (`TOWERS_*`, `WAVES_*` below), checked
    against their schemas when loaded.
  * spawn spacing on the game clock: ludens-core `scheduler.timers.TimerHeap`, one repeating timer per wave, ticked
    with the simulation (never the wall clock).
  * enemies follow the path without stopping at corners: ludens-core `ai.steering.follow_path` over the cell centres
    of the current path.
  * targeting rule "first" (the enemy nearest the exit) and the gold economy: game rules.

Gaps the skills hit (ludens-core #174, grid tools): no A* or flow field on a tile grid and no occupancy grid, so
`grid_path` is a breadth-first search here, and a tower that would cut the last path is refused by running it again
("maze placement keeps a path"); sprites came with ludens-engine #191: the
games page draws bastion/art.mojo.
"""

from game.table import Table, table_load
from scheduler.timers import TimerHeap, TimerFire, TimerQueue
from ai.steering import follow_path
from geometry.vec import Real, Vec3, length

comptime GW = 16
comptime GH = 9
comptime ENTRY_X = 0
comptime ENTRY_Y = 4
comptime EXIT_X = 15
comptime EXIT_Y = 4
comptime TICK: Real = 1.0 / 30.0
comptime LIVES = 10
comptime START_GOLD = 120
comptime WAVE_GAP_TICKS = 150

comptime TOWERS_SCHEMA = """ludens-schema 1
towers.schema.version = 1
towers.schema.cost.kind = integer
towers.schema.cost.required = true
towers.schema.range.kind = real
towers.schema.range.required = true
towers.schema.damage.kind = integer
towers.schema.damage.required = true
towers.schema.cooldown.kind = integer
towers.schema.cooldown.required = true
towers.schema.cooldown.doc = "ticks between shots"
"""
comptime TOWERS_TABLE = """ludens-table 1 schema 1
towers.archer.cost = 40
towers.archer.range = 2.6
towers.archer.damage = 2
towers.archer.cooldown = 12
towers.cannon.cost = 90
towers.cannon.range = 2.0
towers.cannon.damage = 7
towers.cannon.cooldown = 36
"""
comptime WAVES_SCHEMA = """ludens-schema 1
waves.schema.version = 1
waves.schema.count.kind = integer
waves.schema.count.required = true
waves.schema.spacing.kind = integer
waves.schema.spacing.required = true
waves.schema.spacing.doc = "ticks between two enemies"
waves.schema.hp.kind = integer
waves.schema.hp.required = true
waves.schema.speed.kind = real
waves.schema.speed.required = true
waves.schema.bounty.kind = integer
waves.schema.bounty.required = true
"""
comptime WAVES_TABLE = """ludens-table 1 schema 1
waves.w1.count = 6
waves.w1.spacing = 24
waves.w1.hp = 6
waves.w1.speed = 1.2
waves.w1.bounty = 6
waves.w2.count = 10
waves.w2.spacing = 18
waves.w2.hp = 8
waves.w2.speed = 1.4
waves.w2.bounty = 6
waves.w3.count = 8
waves.w3.spacing = 30
waves.w3.hp = 22
waves.w3.speed = 1.0
waves.w3.bounty = 12
waves.w4.count = 16
waves.w4.spacing = 12
waves.w4.hp = 10
waves.w4.speed = 1.8
waves.w4.bounty = 5
waves.w5.count = 12
waves.w5.spacing = 20
waves.w5.hp = 30
waves.w5.speed = 1.3
waves.w5.bounty = 10
"""
comptime WAVE_COUNT = 5


enum TowerKind(Equatable, ImplicitlyCopyable, Writable):
    """The towers a player can build."""

    case archer
    case cannon


def tower_id(kind: TowerKind) -> String:
    return "archer" if kind == TowerKind.archer else "cannon"


def wave_id(w: Int) -> String:
    return String("w") + String(w + 1)


def grid_path(blocked: List[Bool]) -> List[Int]:
    """Cells of a shortest 4-connected path from the entry to the exit, entry first; empty when none. Breadth-first
    search in fixed neighbour order, so every target finds the same path. A stand-in for ludens-core #174."""
    var n = GW * GH
    var prev = List[Int](length=n, fill=-1)
    var start = ENTRY_Y * GW + ENTRY_X
    var goal = EXIT_Y * GW + EXIT_X
    if blocked[start] or blocked[goal]:
        return List[Int]()
    var q = List[Int]()
    q.append(start)
    prev[start] = start
    var head = 0
    while head < len(q):
        var k = q[head]
        head += 1
        if k == goal:
            break
        var x = k % GW
        var y = k // GW
        for d in range(4):
            var nx = x + (1 if d == 0 else (-1 if d == 2 else 0))
            var ny = y + (1 if d == 1 else (-1 if d == 3 else 0))
            if nx < 0 or ny < 0 or nx >= GW or ny >= GH:
                continue
            var nk = ny * GW + nx
            if prev[nk] < 0 and not blocked[nk]:
                prev[nk] = k
                q.append(nk)
    if prev[goal] < 0:
        return List[Int]()
    var rev = List[Int]()
    var k = goal
    while k != start:
        rev.append(k)
        k = prev[k]
    rev.append(start)
    var out = List[Int]()
    for i in range(len(rev) - 1, -1, -1):
        out.append(rev[i])
    return out^


def cell_pos(k: Int) -> Vec3:
    return Vec3(Real(k % GW), 0, Real(k // GW), 0)


@fieldwise_init
struct Enemy(Copyable, ImplicitlyCopyable, Movable):
    var pos: Vec3
    var vel: Vec3
    var hp: Int
    var speed: Real
    var bounty: Int
    var alive: Bool


@fieldwise_init
struct Tower(Copyable, ImplicitlyCopyable, Movable):
    var cell: Int
    var kind: TowerKind
    var ready: Int  # tick the tower can fire again


struct Bastion(Movable):
    var towers_t: Table
    var waves_t: Table
    var blocked: List[Bool]
    var path: List[Vec3]
    var towers: List[Tower]
    var enemies: List[Enemy]
    var timers: TimerHeap
    var tick_n: Int
    var wave: Int  # waves started
    var spawned: List[Int]  # per wave
    var gold: Int
    var lives: Int
    var kills: Int
    var leaks: Int
    var shots: Int
    var refused: Int  # placements refused because they cut the path

    def __init__(out self) raises:
        self.towers_t = table_load(TOWERS_SCHEMA, "bastion/towers.schema", TOWERS_TABLE, "bastion/towers.table")
        self.waves_t = table_load(WAVES_SCHEMA, "bastion/waves.schema", WAVES_TABLE, "bastion/waves.table")
        self.blocked = List[Bool](length=GW * GH, fill=False)
        self.path = List[Vec3]()
        self.towers = List[Tower]()
        self.enemies = List[Enemy]()
        self.timers = TimerHeap()
        self.tick_n = 0
        self.wave = 0
        self.spawned = List[Int](length=WAVE_COUNT, fill=0)
        self.gold = START_GOLD
        self.lives = LIVES
        self.kills = 0
        self.leaks = 0
        self.shots = 0
        self.refused = 0
        self._repath()
        for w in range(WAVE_COUNT):
            _ = self.timers.schedule(WAVE_GAP_TICKS * (w + 1) + 400 * w, 1000 + w)

    def __init__(out self, *, deinit move: Self):
        self.towers_t = move.towers_t^
        self.waves_t = move.waves_t^
        self.blocked = move.blocked^
        self.path = move.path^
        self.towers = move.towers^
        self.enemies = move.enemies^
        self.timers = move.timers^
        self.tick_n = move.tick_n
        self.wave = move.wave
        self.spawned = move.spawned^
        self.gold = move.gold
        self.lives = move.lives
        self.kills = move.kills
        self.leaks = move.leaks
        self.shots = move.shots
        self.refused = move.refused

    def _repath(mut self):
        var cells = grid_path(self.blocked)
        self.path = List[Vec3]()
        for k in cells:
            self.path.append(cell_pos(k))

    def place(mut self, x: Int, y: Int, kind: TowerKind) raises -> Bool:
        """Build a tower: refused when the cell is taken, gold is short, or no path to the exit would be left."""
        var k = y * GW + x
        var cost = self.towers_t.get_int(tower_id(kind), "cost")
        if x < 0 or y < 0 or x >= GW or y >= GH or self.blocked[k] or self.gold < cost:
            return False
        self.blocked[k] = True
        if len(grid_path(self.blocked)) == 0:
            self.blocked[k] = False
            self.refused += 1
            return False
        for e in self.enemies:
            if e.alive and Int(e.pos[0] + 0.5) == x and Int(e.pos[2] + 0.5) == y:
                self.blocked[k] = False
                return False
        self.gold -= cost
        self.towers.append(Tower(k, kind, 0))
        self._repath()
        return True

    def done(self) -> Bool:
        if self.lives <= 0:
            return True
        if self.wave < WAVE_COUNT:
            return False
        for e in self.enemies:
            if e.alive:
                return False
        var total = 0
        for w in range(WAVE_COUNT):
            total += self.spawned[w]
        return total == self._planned()

    def _planned(self) -> Int:
        var n = 0
        for w in range(WAVE_COUNT):
            try:
                n += self.waves_t.get_int(wave_id(w), "count")
            except:
                pass
        return n

    def step(mut self) raises:
        """One tick of 1/30 s: timers fire (wave starts, spawns), enemies steer along the path, towers shoot."""
        if self.lives <= 0:
            return
        self.tick_n += 1
        var fired = List[TimerFire]()
        self.timers.advance(1, fired)
        for f in fired:
            if f.id >= 1000:  # a wave starts: one repeating spawn timer
                var w = f.id - 1000
                self.wave = max(self.wave, w + 1)
                _ = self.timers.schedule(1, w, self.waves_t.get_int(wave_id(w), "spacing"))
            else:
                var w = f.id
                if self.spawned[w] < self.waves_t.get_int(wave_id(w), "count"):
                    self.spawned[w] += 1
                    var id = wave_id(w)
                    self.enemies.append(Enemy(cell_pos(ENTRY_Y * GW + ENTRY_X), Vec3(0, 0, 0, 0),
                                              self.waves_t.get_int(id, "hp"), Real(self.waves_t.get_real(id, "speed")),
                                              self.waves_t.get_int(id, "bounty"), True))
                else:
                    self.timers.cancel(f.handle)
        var exit = cell_pos(EXIT_Y * GW + EXIT_X)
        for i in range(len(self.enemies)):
            if not self.enemies[i].alive:
                continue
            var e = self.enemies[i]
            var acc = follow_path(e.pos, e.vel, self.path, 0.6, e.speed) * Real(4.0)
            var v = e.vel + acc * TICK
            var s = length(v)
            if s > e.speed:
                v = v * (e.speed / s)
            e.vel = v
            e.pos = e.pos + v * TICK
            if length(e.pos - exit) < 0.35:
                e.alive = False
                self.lives -= 1
                self.leaks += 1
            self.enemies[i] = e
        for t in range(len(self.towers)):
            var tw = self.towers[t]
            if self.tick_n < tw.ready:
                continue
            var id = tower_id(tw.kind)
            var reach = Real(self.towers_t.get_real(id, "range"))
            var best = -1
            var best_d = Real(1e30)
            for i in range(len(self.enemies)):
                var e = self.enemies[i]
                if not e.alive or length(e.pos - cell_pos(tw.cell)) > reach:
                    continue
                var d = length(e.pos - exit)  # "first": nearest the exit
                if d < best_d:
                    best_d = d
                    best = i
            if best < 0:
                continue
            self.shots += 1
            self.towers[t].ready = self.tick_n + self.towers_t.get_int(id, "cooldown")
            self.enemies[best].hp -= self.towers_t.get_int(id, "damage")
            if self.enemies[best].hp <= 0:
                self.enemies[best].alive = False
                self.kills += 1
                self.gold += self.enemies[best].bounty

    def bot_build(mut self) raises:
        """The test player: a maze of archers in columns that leave one gap, alternating top and bottom, then cannons
        beside the path; builds whatever the gold allows each tick."""
        for c in range(2, 14, 2):
            for y in range(GH):
                var gap_at = GH - 1 if (c // 2) % 2 == 0 else 0
                if y == gap_at:
                    continue
                var k = y * GW + c
                if not self.blocked[k]:
                    var kind = TowerKind.cannon if (y == 4 and self.gold >= 90 and c >= 6) else TowerKind.archer
                    _ = self.place(c, y, kind)
                    return

    def hash(self) -> UInt64:
        var h = UInt64(14695981039346656037)
        for v in [self.tick_n, self.wave, self.gold, self.lives, self.kills, self.leaks, self.shots, len(self.towers),
                  len(self.path), self.refused]:
            h = (h ^ UInt64(v)) * 0x100000001B3
        for e in self.enemies:
            for v in [Int(e.pos[0] * 1000), Int(e.pos[2] * 1000), e.hp, 1 if e.alive else 0]:
                h = (h ^ UInt64(v)) * 0x100000001B3
        return h

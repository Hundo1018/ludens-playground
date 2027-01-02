"""Ember: a side-view action roguelite (ludens-playground #131). The rules; no drawing, no sound, no wall clock.

A monk clears a haunted church room by room: run, jump (coyote time, buffer, variable height, double jump), dash with
invulnerable frames, a three-hit combo (palm blast, sweep, rising kick) and an air dive kick that bounces off what it
hits. Rooms come from a run seed (ember/level.mojo). Death ends the run; the embers collected are banked in a profile
that outlives it.

Where the pieces come from (the genre and discipline skills routed by ludens-engine `docs/external-skills.toml`):

  * 2D bodies, tiles, one-way platforms, queries: ludens-core `physics2d` (`World2`, `TileGrid2`, `raycast`,
    `distance`); the player and the ghouls are `gameplay.character2d.Character2` (move and slide, `JumpFeel`).
  * enemy senses: `ai.perception.Perception` (sight cone, hearing, memory with a last known position); line of sight
    is a `physics2d.query2d.raycast` against the tiles. The cone is tested in the perception module's XZ plane, so the
    game's (x, y) goes in as (x, 0, y).
  * enemy behaviour: one `procedural.fsm.StateMachine` per enemy kind holds the states and transitions (a hierarchy:
    `HIT` and `LOST` are caught by composite states); an enemy stores only its current leaf.
  * the seraph's flight: `ai.steering.arrive`.
  * seeds: `scheduler.rng` (`Pcg32` streams from `level.sub_seed`); boons: `gameplay.inventory.LootTable`.
  * flags the keeper's dialogue reads and writes: `gameplay.flow.Flags`; saves: `gameplay.save` (`SaveWriter`
    sections matched by field name).
  * embers are dynamic circles of the `World2` (restitution, friction and damping tuned in `_drop`), pulled to the
    player when near.

Feel numbers are derived, not guessed (the platformer and physics-tuning skills): `JUMP_H` metres in `JUMP_T` seconds
give `GRAVITY` and `JUMP_SPEED`; tests/ember_native.mojo measures the jump and the reach they produce and checks the
generator's 3-tile rule against them.

Enemies, fireballs and embers are entities of a ludens-core `ecs` world (`World[SparseSetBackend[Place, Health, Foe,
Shot, Bit]]`): `Place` (position, velocity) and `Health` are shared, the rest say what the entity is. Each system is a
query (`_shots`: Place + Shot; `_fade`: Health; the enemy systems: Place + Foe); what dies is despawned through a
`CommandBuffer` at the end of the tick, so no system sees a list change under it.

Everything a player sees or hears about a tick is an `Ev` in `events` (kind, place, strength): ember/mode.mojo turns
them into hitstop, shake, rumble, particles, lights and sound. The rules never wait on them.
"""

from diag.bytes import FNV_OFFSET, fold
from std.math import sqrt
from geometry.vec import Real, Vec2, Vec3
from geometry.trig import sin, cos
from scheduler.rng import Pcg32, range_i
from physics2d.shape2d import Poly2, len2
from physics2d.motion import Motion
from physics2d.world2d import World2, BodyId2
from physics2d.distance2d import distance
from physics2d.query2d import raycast
from gameplay.character2d import Character2, CharConfig2
from gameplay.jump_feel import JumpConfig
from gameplay.inventory import LootTable
from gameplay.flow import Flags, FlagKind
from gameplay.save import SaveWriter, SaveReader
from ai.perception import Perception, SenseConfig
from ai.steering import arrive
from procedural.fsm import EventId, StateId, StateMachine
from ecs.world import World
from ecs.sparse_backend import SparseSetBackend
from ecs.component import ComponentType
from ecs.entity import Entity
from ecs.commands import CommandBuffer
from ember.level import (
    Room, make_room, sub_seed, room_kind, room_tier, RUN_ROOMS, RoomKind, FoeKind, PURPOSE_BOONS, PURPOSE_DROPS,
    PURPOSE_AI,
)

comptime TICK: Real = 1.0 / 60.0
# jump: 3.5 m up in 0.36 s -> g = 2 h / t^2, v0 = 2 h / t
comptime JUMP_H: Real = 3.5
comptime JUMP_T: Real = 0.36
comptime GRAVITY: Real = 2.0 * JUMP_H / (JUMP_T * JUMP_T)
comptime JUMP_SPEED: Real = 2.0 * JUMP_H / JUMP_T
comptime RUN_SPEED: Real = 9.0
comptime DASH_SPEED: Real = 26.0
comptime DASH_TICKS = 9
comptime DASH_COOLDOWN = 38
comptime BUFFER_TICKS = 8  # an attack or dash pressed this many ticks early still comes out
comptime HURT_TICKS = 16
comptime INVULN_TICKS = 70
comptime DIVE_VX: Real = 15.0
comptime DIVE_VY: Real = 19.0
comptime POGO_SPEED: Real = 15.0
comptime START_HP = 5

comptime CAT_PLAYER: UInt32 = 1
comptime CAT_FOE: UInt32 = 2
comptime CAT_EMBER: UInt32 = 4

# enemy events for the state machines
comptime E_SEE = EventId(0)
comptime E_READY = EventId(1)
comptime E_NEAR = EventId(2)
comptime E_DONE = EventId(3)
comptime E_LOST = EventId(4)
comptime E_HIT = EventId(5)
comptime E_RECOVERED = EventId(6)


enum PlayerState(Equatable, ImplicitlyCopyable, Writable):
    """What the player's body is doing. `code` is the number in `Ember.hash`."""

    case free
    case attack
    case dash
    case hurt
    case land  # the squat after a dive kick
    case dead

    def code(self) -> Int:
        match self:
            case .free:
                return 0
            case .attack:
                return 1
            case .dash:
                return 2
            case .hurt:
                return 3
            case .land:
                return 4
            case .dead:
                return 5


enum Strike(Equatable, ImplicitlyCopyable, Writable):
    """The player's attacks; the first three chain in this order. `code` is the number in `Ember.hash`."""

    case palm
    case sweep
    case kick
    case dive

    def code(self) -> Int:
        match self:
            case .palm:
                return 0
            case .sweep:
                return 1
            case .kick:
                return 2
            case .dive:
                return 3

    def next(self) -> Optional[Self]:
        """The attack that may follow this one on the ground."""
        match self:
            case .palm:
                return Self.sweep
            case .sweep:
                return Self.kick
            case .kick:
                return None
            case .dive:
                return None

    def heavy(self) -> Bool:
        """The rising kick and the dive: `Boon.fury` adds to them, and they shake the picture more."""
        return self == .kick or self == .dive


enum Phase(Equatable, ImplicitlyCopyable, Writable):
    """The phases of a run. `code` is the number in `Ember.hash` and in `ember_stat`."""

    case play
    case boon  # the simulation waits for one of three boons
    case talk  # the keeper is speaking (ember/keeper.mojo)
    case dead
    case won

    def code(self) -> Int:
        match self:
            case .play:
                return 0
            case .boon:
                return 1
            case .talk:
                return 2
            case .dead:
                return 3
            case .won:
                return 4


enum Boon(Equatable, ImplicitlyCopyable, Writable):
    """The gifts of a cleared room. `code` is the index in `Ember.boons` and the place of its count in a save."""

    case vigor  # +1 heart, healed
    case fury  # the rising kick and the dive hit 1 harder
    case swift  # dash ready sooner
    case feather  # one more air jump
    case siphon  # every fifth kill heals a heart
    case bolt  # the palm blast throws a bolt
    case thorns  # dashing through an enemy hurts it
    case magnet  # embers come from farther and are worth more

    def code(self) -> Int:
        match self:
            case .vigor:
                return 0
            case .fury:
                return 1
            case .swift:
                return 2
            case .feather:
                return 3
            case .siphon:
                return 4
            case .bolt:
                return 5
            case .thorns:
                return 6
            case .magnet:
                return 7

    @staticmethod
    def all() -> List[Self]:
        """Every boon in the order of `code`."""
        return [Self.vigor, Self.fury, Self.swift, Self.feather,
            Self.siphon, Self.bolt, Self.thorns, Self.magnet]


comptime BOON_COUNT = 8


union What(Equatable, ImplicitlyCopyable, Writable):
    """What happened. `code` (1 .. `EVENT_KINDS`) is the index in `Stage.counts`."""

    case jump()
    case air_jump()
    case land(Real, Bool)  # speed at touchdown; the seraph fell
    case dash(Real)  # the direction, -1 or 1
    case swing(Strike)
    case hit(Strike, Int)  # an enemy was hit: by what, damage
    case kill(FoeKind)
    case hurt()  # the player was hit
    case die()
    case alert()  # an enemy noticed the player
    case lunge()
    case cast()  # a wizard starts a spell
    case shoot()
    case shot_end(Bool)  # a fireball hit a wall; it was an enemy's
    case reflect()  # the player hit a fireball back
    case blink()  # a wizard vanishes or appears
    case ember()  # an ember was collected
    case clear()  # the room's last enemy fell
    case room()  # a new room starts
    case boon()  # one was taken
    case telegraph(Bool)  # the seraph winds up: a burst, else a swoop
    case swoop()
    case burst()
    case phase()  # the seraph's second phase
    case stagger()
    case win()
    case heal()
    case step()  # a footfall
    case dive_land()
    case talk()

    def code(self) -> Int:
        match self:
            case .jump():
                return 1
            case .air_jump():
                return 2
            case .land(_, _):
                return 3
            case .dash(_):
                return 4
            case .swing(_):
                return 5
            case .hit(_, _):
                return 6
            case .kill(_):
                return 7
            case .hurt():
                return 8
            case .die():
                return 9
            case .alert():
                return 10
            case .lunge():
                return 11
            case .cast():
                return 12
            case .shoot():
                return 13
            case .shot_end(_):
                return 14
            case .reflect():
                return 15
            case .blink():
                return 16
            case .ember():
                return 17
            case .clear():
                return 18
            case .room():
                return 19
            case .boon():
                return 20
            case .telegraph(_):
                return 21
            case .swoop():
                return 22
            case .burst():
                return 23
            case .phase():
                return 24
            case .stagger():
                return 25
            case .win():
                return 26
            case .heal():
                return 27
            case .step():
                return 28
            case .dive_land():
                return 29
            case .talk():
                return 30


comptime EVENT_KINDS = 30


@fieldwise_init
struct Ev(Copyable, ImplicitlyCopyable, Movable):
    var what: What
    var x: Real
    var y: Real


@fieldwise_init
struct Pad(Copyable, ImplicitlyCopyable, Movable):
    """One tick of input."""
    var move_x: Real  # -1 .. 1
    var down: Bool
    var up: Bool  # held: enter a door, speak to the keeper
    var jump: Bool  # went down this tick
    var jump_held: Bool
    var attack: Bool  # went down this tick
    var dash: Bool  # went down this tick

    @staticmethod
    def idle() -> Self:
        return Self(0, False, False, False, False, False, False)


@fieldwise_init
struct Attack(Copyable, ImplicitlyCopyable, Movable):
    var total: Int  # ticks
    var active0: Int  # first and one past the last tick the hit box is out
    var active1: Int
    var cancel: Int  # from this tick the next attack, a dash or a jump may start
    var damage: Int
    var kb_x: Real  # knockback, m/s
    var kb_y: Real
    var x0: Real  # the hit box from the feet, facing right
    var x1: Real
    var y0: Real
    var y1: Real
    var lunge: Real  # forward speed in the first ticks
    var stop: Int  # hitstop ticks the mode asks for


def attack_def(a: Strike) -> Attack:
    if a == Strike.palm:
        return Attack(20, 4, 10, 11, 1, 5, 3, 0.2, 3.1, 0.9, 2.3, 5, 3)
    if a == Strike.sweep:
        return Attack(22, 4, 11, 12, 1, 3, 9, 0.2, 3.4, 0.0, 1.3, 4, 3)
    if a == Strike.kick:
        return Attack(30, 6, 14, 18, 2, 16, 10, 0.0, 3.0, 0.4, 3.7, 7, 6)
    return Attack(999, 0, 999, 999, 2, 9, -2, -0.4, 1.7, -0.7, 1.3, 0, 4)


@fieldwise_init
struct FoeDef(Copyable, ImplicitlyCopyable, Movable):
    var hp: Int
    var radius: Real
    var half: Real  # centre to head; a flyer: its radius again
    var speed: Real
    var embers: Int


def foe_def(kind: FoeKind) -> FoeDef:
    if kind == FoeKind.ghoul:
        return FoeDef(3, 0.42, 1.0, 6.2, 3)
    if kind == FoeKind.wizard:
        return FoeDef(3, 0.45, 1.05, 0, 4)
    return FoeDef(40, 1.5, 1.5, 8.5, 30)


@fieldwise_init
struct Place(ComponentType):
    """Where an entity is and how fast it moves: enemies (feet; a seraph: centre) and fireballs."""
    comptime ID: Int = 0
    var pos: Vec2
    var vel: Vec2


@fieldwise_init
struct Health(ComponentType):
    comptime ID: Int = 1
    var hp: Int
    var flash: Int  # ticks left of the hit flash (drawing only, but part of the state)


struct Foe(ComponentType):
    """An enemy's mind. Its body is a `Place` and a `Health`."""
    comptime ID: Int = 2
    var kind: FoeKind
    var facing: Int
    var state: StateId  # leaf of the kind's state machine
    var t: Int  # ticks in the state
    var ch: Int  # index into Ember.chars, -1 without a character body
    var obs: Int  # observer id in the perception module
    var home_x: Real
    var dir: Int  # patrol direction
    var stuck: Int
    var cool: Int  # ticks until the next blink / the next attack choice
    var hurt_ticks: Int
    var tx: Real  # where it is going: last known player position, dive target
    var ty: Real
    var pain: Int  # damage since the last stagger (seraph)
    var phase: Int

    def __init__(out self, kind: FoeKind, pos: Vec2):
        self.kind = kind
        self.facing = -1
        self.state = StateId(0)
        self.t = 0
        self.ch = -1
        self.obs = -1
        self.home_x = pos[0]
        self.dir = -1
        self.stuck = 0
        self.cool = 0
        self.hurt_ticks = 0
        self.tx = pos[0]
        self.ty = pos[1]
        self.pain = 0
        self.phase = 0


def foe_centre(kind: FoeKind, pos: Vec2) -> Vec2:
    if kind == FoeKind.seraph:
        return pos
    return pos + Vec2(0, foe_def(kind).half)


def foe_shape(kind: FoeKind, pos: Vec2) -> Poly2:
    var d = foe_def(kind)
    if kind == FoeKind.seraph:
        return Poly2.circle(pos, d.radius)
    var h = d.half - d.radius
    var c = pos + Vec2(0, d.half)
    return Poly2.capsule(c + Vec2(0, -h), c + Vec2(0, h), d.radius)


@fieldwise_init
struct Shot(ComponentType):
    """A fireball or a bolt; it moves by its `Place`."""
    comptime ID: Int = 3
    var hostile: Bool  # an enemy's; else the player's (a bolt or a fireball hit back)
    var life: Int
    var damage: Int


@fieldwise_init
struct Bit(ComponentType):
    """An ember on the floor: a dynamic circle of the 2D world."""
    comptime ID: Int = 4
    var body: BodyId2
    var age: Int
    var value: Int


comptime Store = SparseSetBackend[Place, Health, Foe, Shot, Bit]


# the ghoul's machine: ids are fixed by the order of add_state in ghoul_machine()
comptime G_ALIVE = StateId(0)
comptime G_CALM = StateId(1)
comptime G_PATROL = StateId(2)
comptime G_AWARE = StateId(3)
comptime G_ALERT = StateId(4)
comptime G_CHASE = StateId(5)
comptime G_WINDUP = StateId(6)
comptime G_LUNGE = StateId(7)
comptime G_RECOVER = StateId(8)
comptime G_HURT = StateId(9)


def ghoul_machine() -> StateMachine:
    var m = StateMachine()
    _ = m.add_state()  # ALIVE
    _ = m.add_state(G_ALIVE)  # CALM
    _ = m.add_state(G_CALM)  # PATROL
    _ = m.add_state(G_ALIVE)  # AWARE
    _ = m.add_state(G_AWARE)  # ALERT
    _ = m.add_state(G_AWARE)  # CHASE
    _ = m.add_state(G_AWARE)  # WINDUP
    _ = m.add_state(G_AWARE)  # LUNGE
    _ = m.add_state(G_AWARE)  # RECOVER
    _ = m.add_state(G_ALIVE)  # HURT
    m.set_initial(G_ALIVE, G_CALM)
    m.set_initial(G_CALM, G_PATROL)
    m.set_initial(G_AWARE, G_ALERT)
    m.add_transition(G_CALM, E_SEE, G_AWARE)
    m.add_transition(G_ALERT, E_READY, G_CHASE)
    m.add_transition(G_CHASE, E_NEAR, G_WINDUP)
    m.add_transition(G_WINDUP, E_READY, G_LUNGE)
    m.add_transition(G_LUNGE, E_DONE, G_RECOVER)
    m.add_transition(G_RECOVER, E_READY, G_CHASE)
    m.add_transition(G_AWARE, E_LOST, G_CALM)  # from any aware state
    m.add_transition(G_ALIVE, E_HIT, G_HURT)  # from any state
    m.add_transition(G_HURT, E_RECOVERED, G_CHASE)
    m.start(G_ALIVE)
    return m^


comptime W_ALIVE = StateId(0)
comptime W_IDLE = StateId(1)
comptime W_CAST = StateId(2)
comptime W_COOL = StateId(3)
comptime W_OUT = StateId(4)
comptime W_IN = StateId(5)
comptime W_HURT = StateId(6)


def wizard_machine() -> StateMachine:
    var m = StateMachine()
    _ = m.add_state()  # ALIVE
    _ = m.add_state(W_ALIVE)  # IDLE
    _ = m.add_state(W_ALIVE)  # CAST
    _ = m.add_state(W_ALIVE)  # COOL
    _ = m.add_state(W_ALIVE)  # OUT (blinking out)
    _ = m.add_state(W_ALIVE)  # IN
    _ = m.add_state(W_ALIVE)  # HURT
    m.set_initial(W_ALIVE, W_IDLE)
    m.add_transition(W_IDLE, E_SEE, W_CAST)
    m.add_transition(W_CAST, E_READY, W_COOL)
    m.add_transition(W_COOL, E_SEE, W_CAST)
    m.add_transition(W_COOL, E_LOST, W_IDLE)
    m.add_transition(W_IDLE, E_NEAR, W_OUT)
    m.add_transition(W_CAST, E_NEAR, W_OUT)
    m.add_transition(W_COOL, E_NEAR, W_OUT)
    m.add_transition(W_OUT, E_DONE, W_IN)
    m.add_transition(W_IN, E_READY, W_COOL)
    m.add_transition(W_ALIVE, E_HIT, W_HURT)
    m.add_transition(W_HURT, E_RECOVERED, W_OUT)
    m.start(W_ALIVE)
    return m^


comptime S_ALIVE = StateId(0)
comptime S_HOVER = StateId(1)
comptime S_SWOOP_WIND = StateId(2)
comptime S_SWOOP = StateId(3)
comptime S_RISE = StateId(4)
comptime S_BURST_WIND = StateId(5)
comptime S_BURST = StateId(6)
comptime S_STAGGER = StateId(7)


def seraph_machine() -> StateMachine:
    var m = StateMachine()
    _ = m.add_state()  # ALIVE
    for _ in range(7):
        _ = m.add_state(S_ALIVE)
    m.set_initial(S_ALIVE, S_HOVER)
    m.add_transition(S_HOVER, E_NEAR, S_SWOOP_WIND)
    m.add_transition(S_HOVER, E_SEE, S_BURST_WIND)
    m.add_transition(S_SWOOP_WIND, E_READY, S_SWOOP)
    m.add_transition(S_SWOOP, E_DONE, S_RISE)
    m.add_transition(S_RISE, E_READY, S_HOVER)
    m.add_transition(S_BURST_WIND, E_READY, S_BURST)
    m.add_transition(S_BURST, E_DONE, S_HOVER)
    m.add_transition(S_ALIVE, E_HIT, S_STAGGER)  # from any state: enough pain drops it
    m.add_transition(S_STAGGER, E_RECOVERED, S_RISE)
    m.start(S_ALIVE)
    return m^


@fieldwise_init
struct ProfileRec(Copyable, ImplicitlyCopyable, Movable):
    """What outlives a run. Read back by field name (gameplay.save), so a later build may add fields."""
    var embers: Int
    var runs: Int
    var wins: Int
    var best_room: Int
    var kills: Int

    @staticmethod
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0)


@fieldwise_init
struct RunRec(Copyable, ImplicitlyCopyable, Movable):
    """A run at the door of a room: enough to make the same room again."""
    var seed: Int
    var room: Int
    var hp: Int
    var max_hp: Int
    var embers: Int
    var kills: Int
    var boon_bits: Int  # 4 bits of count per boon


def _sign(x: Real) -> Int:
    return 1 if x > 0 else (-1 if x < 0 else 0)


def _fnv(h: UInt64, v: Int) -> UInt64:
    return fold(h, UInt64(v))


struct Ember(Movable):
    var seed: UInt64
    var ticks: Int
    var phase: Phase
    var phase_t: Int
    var room: Room
    var w: World2
    # the player
    var pc: Character2
    var hp: Int
    var max_hp: Int
    var facing: Int
    var state: PlayerState
    var state_t: Int
    var attack: Strike
    var atk_buf: Int  # ticks since attack was pressed
    var dash_buf: Int
    var dash_cd: Int
    var air_dash: Bool
    var invuln: Int
    var swing_hit: List[Int]  # enemies this swing has already hit
    var walk_t: Int
    var fall_speed: Real
    # the room
    var ents: World[Store]  # enemies, fireballs, embers
    var cmd: CommandBuffer  # despawns wait here for the end of the tick
    var chars: List[Character2]  # the ghouls' bodies, by Foe.ch
    var senses: Perception
    var ghoul_sm: StateMachine
    var wizard_sm: StateMachine
    var seraph_sm: StateMachine
    var ai_rng: Pcg32
    var drop_rng: Pcg32
    var door_open: Bool
    var cleared_t: Int  # tick the room was cleared, -1 before
    # the run
    var boons: List[Int]  # count per boon, by `Boon.code`
    var offer: List[Boon]  # the three boons on offer in `Phase.boon`
    var pick: Int
    var pick_axis: Int
    var embers: Int
    var kills: Int
    var siphon: Int
    var flags: Flags
    var profile: ProfileRec
    var events: List[Ev]
    # counters the tests read
    var hits_landed: Int
    var hits_taken: Int
    var reflected: Int

    def __init__(out self, seed: UInt64, profile: ProfileRec = ProfileRec.empty()) raises:
        self.seed = seed
        self.ticks = 0
        self.phase = Phase.play
        self.phase_t = 0
        self.room = make_room(seed, 0)
        self.w = World2(Vec2(0, -GRAVITY))
        self.pc = Character2(self.w, Vec2(0, 0), Ember.player_config(0))
        self.hp = START_HP
        self.max_hp = START_HP
        self.facing = 1
        self.state = PlayerState.free
        self.state_t = 0
        self.attack = .palm
        self.atk_buf = 1000
        self.dash_buf = 1000
        self.dash_cd = 0
        self.air_dash = True
        self.invuln = 0
        self.swing_hit = List[Int]()
        self.walk_t = 0
        self.fall_speed = 0
        self.ents = World[Store]()
        self.cmd = CommandBuffer()
        self.chars = List[Character2]()
        self.senses = Perception()
        self.ghoul_sm = ghoul_machine()
        self.wizard_sm = wizard_machine()
        self.seraph_sm = seraph_machine()
        self.ai_rng = Pcg32.seeded(1)
        self.drop_rng = Pcg32.seeded(1)
        self.door_open = False
        self.cleared_t = -1
        self.boons = List[Int](length=BOON_COUNT, fill=0)
        self.offer = List[Boon]()
        self.pick = 0
        self.pick_axis = 0
        self.embers = 0
        self.kills = 0
        self.siphon = 0
        self.flags = Flags()
        _ = self.flags.declare("met_keeper", FlagKind.int)
        _ = self.flags.declare("rested", FlagKind.int)
        _ = self.flags.declare("wagered", FlagKind.int)
        # what the keeper's dialogue reads (set when a talk starts) and writes (ember/keeper.mojo)
        for name in ["gift", "hurt", "hearts", "wins"]:
            _ = self.flags.declare(String(name), FlagKind.int)
        self.profile = profile
        self.events = List[Ev]()
        self.hits_landed = 0
        self.hits_taken = 0
        self.reflected = 0
        # what the profile has bought: a sixth heart at 40 banked embers, a seventh at 120
        if profile.embers >= 40:
            self.max_hp += 1
        if profile.embers >= 120:
            self.max_hp += 1
        self.hp = self.max_hp
        self._enter(0)

    @staticmethod
    def player_config(feathers: Int) -> CharConfig2:
        var jump = JumpConfig(JUMP_SPEED, 0.45, 6, 7, 2 + feathers)
        # radius, half height, speed, accel, air accel, max fall, max slope, skin, snap, push force, drop ticks, jump
        return CharConfig2(0.4, 1.05, RUN_SPEED, 110, 70, 28, Real(0.8726646), 0.01, 0.15, 200, 12, jump)

    # ---- rooms -------------------------------------------------------------------------------------------------

    def _enter(mut self, index: Int) raises:
        """Build room `index` and put the player at its entry. The player's hearts, boons and embers stay."""
        self.room = make_room(self.seed, index)
        self.w = World2(Vec2(0, -GRAVITY))
        self.w.set_tiles(self.room.grid.copy())
        var start = self.room.entry + Vec2(0, 1.07)
        self.pc = Character2(self.w, start, Ember.player_config(self.boons[Boon.feather.code()]))
        self.pc.mask = 0
        self.w.set_filter(self.pc.body, CAT_PLAYER, 0)
        self.state = PlayerState.free
        self.state_t = 0
        self.facing = 1
        self.invuln = 0
        self.ents = World[Store]()
        self.cmd = CommandBuffer()
        self.chars = List[Character2]()
        self.senses = Perception()
        _ = self.senses.add_target(Vec3(start[0], 0, start[1], 0), 0)
        self.ai_rng = Pcg32.seeded(sub_seed(self.seed, index, PURPOSE_AI))
        self.drop_rng = Pcg32.seeded(sub_seed(self.seed, index, PURPOSE_DROPS))
        for s in self.room.spots:
            var f = Foe(s.foe, Vec2(s.x, s.y))
            var d = foe_def(s.foe)
            var sense = SenseConfig(16, 150, 1.5, 240, 0)
            if s.foe == FoeKind.ghoul:
                var cfg = CharConfig2(
                    d.radius, d.half, d.speed, 40, 20, 28, Real(0.8726646), 0.01, 0.15, 0, 12, JumpConfig(13.5, 1.0, 0, 0, 1)
                )
                var ch = Character2(self.w, Vec2(s.x, s.y + d.half + 0.02), cfg)
                ch.mask = 0
                self.w.set_filter(ch.body, CAT_FOE, 0)
                f.ch = len(self.chars)
                self.chars.append(ch.copy())
                f.state = G_PATROL
                f.dir = 1 if range_i(self.ai_rng, 0, 2) == 0 else -1
            elif s.foe == FoeKind.wizard:
                f.state = W_IDLE
                sense = SenseConfig(22, 360, 1.5, 120, 0)
                f.cool = range_i(self.ai_rng, 0, 40)
            else:
                f.state = S_HOVER
                sense = SenseConfig(60, 360, 1, 600, 0)
                f.cool = 90
            f.obs = self.senses.add_observer(Vec3(s.x, 0, s.y + d.half, 0), Vec3(-1, 0, 0, 0), 1, sense)
            var e = self.ents.spawn2(Place(Vec2(s.x, s.y), Vec2(0, 0)), Health(d.hp, 0))
            self.ents.set(e, f)
        self.door_open = len(self.room.spots) == 0
        self.cleared_t = -1
        self.phase = Phase.play
        self.phase_t = 0
        self.profile.best_room = max(self.profile.best_room, index)
        self.events.append(Ev(What.room(), start[0], start[1]))

    def foes(self) -> List[Entity]:
        """The living enemies. One killed this tick keeps its entity until the tick ends, with no hearts left."""
        var out = List[Entity]()
        for e in self.ents.query3[Place, Health, Foe]():
            if self.ents.get[Health](e).hp > 0:
                out.append(e)
        return out^

    def alive_foes(self) -> Int:
        return len(self.foes())

    def engaged_foes(self) -> Int:
        """Living enemies that are fighting: a ghoul from alert on (alert, chase, wind-up, lunge, recover, hurt), a wizard
        that is not idle, any seraph."""
        var n = 0
        for e in self.foes():
            ref f = self.ents.get[Foe](e)
            if f.kind == FoeKind.seraph:
                n += 1
            elif f.kind == FoeKind.wizard:
                if f.state != W_IDLE and f.state != W_ALIVE:
                    n += 1
            elif f.state.index >= G_ALERT.index:
                n += 1
        return n

    def intensity(self) -> Int:
        """How hard the fight is, 0 to 3, for the layered music (ludens-playground#131): 0 no enemy alive, 1 enemies
        alive but none fighting, 2 one or two fighting, 3 three or more fighting, or any fighting while the player has
        one heart left."""
        if self.phase != Phase.play or self.alive_foes() == 0:
            return 0
        var n = self.engaged_foes()
        if n == 0:
            return 1
        if n >= 3 or self.hp <= 1:
            return 3
        return 2

    def shots(self) -> List[Entity]:
        return self.ents.query2[Place, Shot]()

    def bits(self) -> List[Entity]:
        return self.ents.query1[Bit]()

    # ---- the player ----------------------------------------------------------------------------------------------

    def px(self) -> Real:
        return self.pc.pos[0]

    def feet(self) -> Vec2:
        return self.pc.feet()

    def attack_frame_active(self) -> Bool:
        if self.state != PlayerState.attack:
            return False
        var a = attack_def(self.attack)
        return self.state_t >= a.active0 and self.state_t < a.active1

    def hit_box(self) -> Poly2:
        var a = attack_def(self.attack)
        var f = self.feet()
        var cx = (a.x0 + a.x1) * 0.5 * Real(self.facing)
        var hx = (a.x1 - a.x0) * 0.5
        return Poly2.box(hx, (a.y1 - a.y0) * 0.5, Vec2(f[0] + cx, f[1] + (a.y0 + a.y1) * 0.5))

    def dash_cooldown(self) -> Int:
        return max(12, DASH_COOLDOWN - 9 * self.boons[Boon.swift.code()])

    def _start_attack(mut self, a: Strike):
        self.state = PlayerState.attack
        self.state_t = 0
        self.attack = a
        self.atk_buf = 1000
        self.swing_hit.clear()
        var f = self.feet()
        self.events.append(Ev(What.swing(a), f[0], f[1] + 1.2))

    def _start_dash(mut self):
        self.state = PlayerState.dash
        self.state_t = 0
        self.dash_buf = 1000
        self.dash_cd = self.dash_cooldown()
        self.swing_hit.clear()
        if not self.pc.on_ground:
            self.air_dash = False
        var f = self.feet()
        self.events.append(Ev(What.dash(Real(self.facing)), f[0], f[1] + 1.0))

    def _player(mut self, pad: Pad) raises:
        if self.invuln > 0:
            self.invuln -= 1
        if self.dash_cd > 0:
            self.dash_cd -= 1
        self.atk_buf = 0 if pad.attack else min(self.atk_buf + 1, 1000)
        self.dash_buf = 0 if pad.dash else min(self.dash_buf + 1, 1000)
        var grounded = self.pc.on_ground
        if grounded:
            self.air_dash = True
        var wish = pad.move_x
        var jump = pad.jump
        var held = pad.jump_held
        var want_attack = self.atk_buf <= BUFFER_TICKS
        var want_dash = self.dash_buf <= BUFFER_TICKS and self.dash_cd == 0 and (grounded or self.air_dash)
        var dir = _sign(wish)
        if self.state == PlayerState.hurt:
            wish = 0
            jump = False
            self.state_t += 1
            if self.state_t >= HURT_TICKS:
                self.state = PlayerState.free
        elif self.state == PlayerState.land:
            wish = 0
            jump = False
            self.state_t += 1
            if self.state_t >= 8:
                self.state = PlayerState.free
        elif self.state == PlayerState.dash:
            self.pc.vel = Vec2(Real(self.facing) * DASH_SPEED, 0)
            wish = Real(self.facing)
            jump = False
            self.state_t += 1
            if self.boons[Boon.thorns.code()] > 0:
                self._thorns()
            if self.state_t >= DASH_TICKS:
                self.state = PlayerState.free
                self.pc.vel = Vec2(Real(self.facing) * RUN_SPEED, 0)
        elif self.state == PlayerState.attack:
            var a = attack_def(self.attack)
            if self.attack == Strike.dive:
                self.pc.vel = Vec2(Real(self.facing) * DIVE_VX, -DIVE_VY)
                wish = Real(self.facing)
                jump = False
            else:
                wish = 0
                if self.state_t < 5:
                    self.pc.vel = Vec2(Real(self.facing) * a.lunge, self.pc.vel[1])
                var can = self.state_t >= a.cancel
                if can and want_dash:
                    if dir != 0:
                        self.facing = dir
                    self._start_dash()
                elif can and want_attack and self.attack.next():
                    if dir != 0:
                        self.facing = dir
                    self._start_attack(self.attack.next().value())
                elif can and jump:
                    self.state = PlayerState.free
                else:
                    jump = False
            if self.state == PlayerState.attack:
                self.state_t += 1
                if self.state_t >= a.total:
                    self.state = PlayerState.free
        if self.state == PlayerState.free:
            if dir != 0:
                self.facing = dir
            if want_dash:
                self._start_dash()
            elif want_attack:
                self._start_attack(Strike.palm if grounded else Strike.dive)
        var jumps_before = self.pc.jump.jumps
        var vy_before = self.pc.vel[1]
        self.pc.update(self.w, wish, jump, held, pad.down, TICK)
        var f = self.feet()
        if self.pc.jump.jumps > jumps_before:
            self.events.append(Ev(What.jump() if self.pc.jump.jumps == 1 else What.air_jump(), f[0], f[1]))
        if self.pc.on_ground and not grounded:
            if self.state == PlayerState.attack and self.attack == Strike.dive:
                self.state = PlayerState.land
                self.state_t = 0
                self.events.append(Ev(What.dive_land(), f[0], f[1]))
            else:
                self.events.append(Ev(What.land(-vy_before, False), f[0], f[1]))
        if self.pc.on_ground and self.state == PlayerState.free and abs(self.pc.vel[0]) > 2.0:
            self.walk_t += 1
            if self.walk_t % 17 == 0:
                self.events.append(Ev(What.step(), f[0], f[1]))
        else:
            self.walk_t = 8
        self.fall_speed = -self.pc.vel[1]
        if self.attack_frame_active():
            self._swing()
        if self.state == PlayerState.attack and self.attack == Strike.palm and self.state_t == 6 and self.boons[Boon.bolt.code()] > 0:
            _ = self.ents.spawn2(
                Place(Vec2(f[0] + Real(self.facing) * 2.4, f[1] + 1.5), Vec2(Real(self.facing) * 18, 0)), Shot(False, 40, 1)
            )

    def _thorns(mut self) raises:
        var body = self.pc.shape()
        for e in self.foes():
            if e.id in self.swing_hit:
                continue
            if distance(body, foe_shape(self.ents.get[Foe](e).kind, self.ents.get[Place](e).pos)).overlap:
                self.swing_hit.append(e.id)
                self._damage(e, 1, Real(self.facing) * 4, 6, Strike.palm)

    def _swing(mut self) raises:
        var a = attack_def(self.attack)
        var box = self.hit_box()
        var hit_any = False
        var foes = self.foes()
        for e in foes:
            if e.id in self.swing_hit:
                continue
            var f = self.ents.get[Foe](e)
            if f.kind == FoeKind.wizard and (f.state == W_OUT or f.state == W_IN):
                continue
            if distance(box, foe_shape(f.kind, self.ents.get[Place](e).pos)).overlap:
                self.swing_hit.append(e.id)
                var dmg = a.damage
                if self.attack.heavy():
                    dmg += self.boons[Boon.fury.code()]
                self._damage(e, dmg, Real(self.facing) * a.kb_x, a.kb_y, self.attack)
                hit_any = True
        for e in self.shots():
            var s = self.ents.get[Shot](e)
            var pl = self.ents.get[Place](e)
            if s.life > 0 and s.hostile and distance(box, Poly2.circle(pl.pos, 0.4)).overlap:
                # hit back at the nearest enemy, or straight ahead
                var aim = Vec2(Real(self.facing), 0.1)
                var best = Real(1e9)
                for fe in foes:
                    var d = foe_centre(self.ents.get[Foe](fe).kind, self.ents.get[Place](fe).pos) - pl.pos
                    var l = len2(d)
                    if l < best and l > 0.01:
                        best = l
                        aim = d / l
                self.ents.set(e, Place(pl.pos, aim * 20))
                self.ents.set(e, Shot(False, 90, 2))
                self.reflected += 1
                self.events.append(Ev(What.reflect(), pl.pos[0], pl.pos[1]))
        if hit_any and self.attack == Strike.dive:
            # the dive bounces off what it hits and may be used again
            self.pc.vel = Vec2(Real(self.facing) * 3, POGO_SPEED)
            self.pc.on_ground = False
            self.state = PlayerState.free
            self.air_dash = True
            self.pc.jump.jumps = 1

    def _damage(mut self, e: Entity, dmg: Int, kb_x: Real, kb_y: Real, attack: Strike) raises:
        var f = self.ents.get[Foe](e)
        var pl = self.ents.get[Place](e)
        var hl = self.ents.get[Health](e)
        if hl.hp <= 0:
            return
        var c = foe_centre(f.kind, pl.pos)
        hl.hp -= dmg
        hl.flash = 8
        self.hits_landed += 1
        self.events.append(Ev(What.hit(attack, dmg), c[0], c[1]))
        # a hit is heard: enemies nearby turn to it
        _ = self.senses.hear(Vec3(c[0], 0, c[1], 0), 9, 0, 0, self.ticks)
        if hl.hp <= 0:
            hl.hp = 0
            self.kills += 1
            self.profile.kills += 1
            self.events.append(Ev(What.kill(f.kind), c[0], c[1]))
            if f.ch >= 0:
                self.w.remove_body(self.chars[f.ch].body)
            self.senses.set_observer(f.obs, Vec3(-1000, 0, -1000, 0), Vec3(1, 0, 0, 0))
            self.cmd.despawn(e)
            self._drop(c, foe_def(f.kind).embers)
            if self.boons[Boon.siphon.code()] > 0:
                self.siphon += 1
                if self.siphon >= 5 and self.hp < self.max_hp:
                    self.siphon = 0
                    self.hp += 1
                    self.events.append(Ev(What.heal(), self.px(), self.feet()[1] + 1))
        elif f.kind == FoeKind.ghoul:
            self.ghoul_sm.current = f.state
            _ = self.ghoul_sm.fire(E_HIT)
            f.state = self.ghoul_sm.current.value()
            f.t = 0
            f.hurt_ticks = 20 if attack == Strike.kick else 14
            self.chars[f.ch].vel = Vec2(kb_x, kb_y)
            self.chars[f.ch].on_ground = False
        elif f.kind == FoeKind.wizard:
            self.wizard_sm.current = f.state
            _ = self.wizard_sm.fire(E_HIT)
            f.state = self.wizard_sm.current.value()
            f.t = 0
            f.hurt_ticks = 16
        else:
            f.pain += dmg
            if f.phase == 0 and hl.hp <= foe_def(FoeKind.seraph).hp // 2:
                f.phase = 1
                self.events.append(Ev(What.phase(), c[0], c[1]))
            if f.pain >= 9 and f.state != S_STAGGER:
                f.pain = 0
                self.seraph_sm.current = f.state
                _ = self.seraph_sm.fire(E_HIT)
                f.state = self.seraph_sm.current.value()
                f.t = 0
                pl.vel = Vec2(0, 0)
                self.events.append(Ev(What.stagger(), c[0], c[1]))
        self.ents.set(e, f)
        self.ents.set(e, pl)
        self.ents.set(e, hl)

    def _drop(mut self, at: Vec2, n: Int) raises:
        """Embers: light circles that bounce (restitution 0.45), slide little (friction 0.8) and lose speed in the air
        (linear damping 0.6), so they scatter about a metre and come to rest in under a second."""
        var count = n + (n // 2 if self.boons[Boon.magnet.code()] > 0 else 0)
        for _ in range(count):
            var b = self.w.add_circle(at, 0.16, Motion.dynamic, 0.5)
            self.w.set_filter(b, CAT_EMBER, 0)
            self.w.set_restitution(b, 0.45)
            self.w.set_friction(b, 0.8)
            self.w.set_damping(b, 0.6, 0.6)
            var vx = Real(range_i(self.drop_rng, -60, 61)) * 0.1
            var vy = Real(range_i(self.drop_rng, 50, 130)) * 0.1
            self.w.set_velocity(b, Vec2(vx, vy))
            _ = self.ents.spawn1(Bit(b, 0, 1))

    def _hurt(mut self, dmg: Int, from_x: Real) raises:
        if self.invuln > 0 or self.state == PlayerState.dash or self.state == PlayerState.dead:
            return
        self.hp -= dmg
        self.hits_taken += 1
        var f = self.feet()
        self.invuln = INVULN_TICKS
        var away = Real(1) if f[0] >= from_x else Real(-1)
        self.pc.vel = Vec2(away * 9, 9)
        self.pc.on_ground = False
        self.state = PlayerState.hurt
        self.state_t = 0
        self.events.append(Ev(What.hurt(), f[0], f[1] + 1.1))
        if self.hp <= 0:
            self.hp = 0
            self.state = PlayerState.dead
            self.phase = Phase.dead
            self.phase_t = 0
            self.profile.embers += self.embers
            self.profile.runs += 1
            self.events.append(Ev(What.die(), f[0], f[1] + 1.1))

    # ---- enemies -------------------------------------------------------------------------------------------------

    def _see(mut self) raises:
        """Every fourth tick: the perception module lists the pairs in range and in cone, the tiles decide which are
        seen (a ray from eye to the player's chest; one-way platforms do not block sight)."""
        var c = self.pc.pos
        self.senses.set_target(0, Vec3(c[0], 0, c[1], 0))
        for e in self.foes():
            var f = self.ents.get[Foe](e)
            var eye = foe_centre(f.kind, self.ents.get[Place](e).pos)
            self.senses.set_observer(f.obs, Vec3(eye[0], 0, eye[1], 0), Vec3(Real(f.facing), 0, 0, 0))
        if self.ticks % 4 != 0:
            return
        var n = self.senses.sight_candidates()
        var visible = List[Bool]()
        for k in range(n):
            var a = self.senses.ray_from[k]
            var b = self.senses.ray_to[k]
            var h = raycast(self.w, Vec2(a[0], a[2]), Vec2(b[0] - a[0], b[2] - a[2]), 0, -1, True, False)
            visible.append(not h.hit)
        self.senses.commit_sight(visible, self.ticks)
        self.senses.forget(self.ticks)

    def _known(self, obs: Int) -> Tuple[Bool, Bool, Vec2]:
        """(remembers the player, sees it now, where it last was)."""
        var i = self.senses.best_target(obs)
        if i < 0:
            return (False, False, Vec2(0, 0))
        var m = self.senses.memory[obs][i]
        return (True, self.ticks - m.tick <= 4, Vec2(m.pos[0], m.pos[2]))

    def _touch(mut self, kind: FoeKind, pos: Vec2, dmg: Int) raises:
        if self.invuln > 0 or self.state == PlayerState.dash:
            return
        if distance(self.pc.shape(), foe_shape(kind, pos)).overlap:
            self._hurt(dmg, pos[0])

    def _ghoul(mut self, e: Entity) raises:
        var f = self.ents.get[Foe](e)
        var ch = self.chars[f.ch].copy()
        var k = self._known(f.obs)
        var wish = Real(0)
        var jump = False
        var x = ch.pos[0]
        var ev = Optional[EventId]()
        f.t += 1
        if f.state == G_PATROL:
            wish = Real(f.dir) * 0.3
            f.facing = f.dir
            if f.stuck >= 6 or abs(x - f.home_x) > 6:
                f.dir = -1 if x > f.home_x else 1
                if f.stuck >= 6:
                    f.dir = -f.facing
                    f.home_x = x
                f.stuck = 0
            if k[1]:
                ev = E_SEE
                self.events.append(Ev(What.alert(), x, ch.pos[1] + 1.6))
            elif k[0]:
                ev = E_SEE  # heard something
        elif f.state == G_ALERT:
            f.facing = 1 if k[2][0] > x else -1
            if f.t >= 20:
                ev = E_READY
        elif f.state == G_CHASE:
            if not k[0]:
                ev = E_LOST
                f.home_x = x
            else:
                var dx = k[2][0] - x
                f.facing = 1 if dx > 0 else -1
                if abs(dx) > 0.6:
                    wish = Real(f.facing)
                if f.stuck >= 3 and ch.on_ground:
                    jump = True
                if k[1] and abs(dx) < 3.0 and abs(k[2][1] - ch.pos[1]) < 1.6 and ch.on_ground:
                    ev = E_NEAR
        elif f.state == G_WINDUP:
            if f.t >= 16:
                ev = E_READY
                self.events.append(Ev(What.lunge(), x, ch.pos[1]))
        elif f.state == G_LUNGE:
            ch.vel = Vec2(Real(f.facing) * 15, ch.vel[1])
            wish = Real(f.facing)
            if f.t >= 12:
                ev = E_DONE
        elif f.state == G_RECOVER:
            if f.t >= 28:
                ev = E_READY
        elif f.state == G_HURT:
            if f.t >= f.hurt_ticks:
                ev = E_RECOVERED
        if case .some(event) = ev:
            self.ghoul_sm.current = f.state
            if self.ghoul_sm.fire(event):
                f.state = self.ghoul_sm.current.value()
                f.t = 0
        ch.update(self.w, wish, jump, jump, False, TICK)
        if wish != 0 and abs(ch.pos[0] - x) < 0.004:
            f.stuck += 1
        else:
            f.stuck = 0
        self.chars[f.ch] = ch.copy()
        self.ents.set(e, f)
        self.ents.set(e, Place(ch.feet(), ch.vel))
        if f.state != G_HURT:
            self._touch(f.kind, ch.feet(), 1)

    def _blink_to(mut self, from_: Vec2) -> Vec2:
        """A platform or a floor column about ten metres from the player (never the far end of the room: a wizard that
        always flees cannot be caught)."""
        var best = from_
        var best_d = Real(1e9)
        var px = self.px()
        for p in self.room.plats:
            var c = Vec2(Real(p.x0 + p.x1) * 0.5, Real(p.row + 1))
            var d = abs(abs(c[0] - px) - 10) + Real(range_i(self.ai_rng, 0, 30)) * 0.1
            if d < best_d and abs(c[0] - from_[0]) > 3:
                best_d = d
                best = c
        var col = 8
        while col < self.room.width - 6:
            var c = Vec2(Real(col) + 0.5, Real(self.room.floor[col]))
            var d = abs(abs(c[0] - px) - 10) + Real(range_i(self.ai_rng, 0, 30)) * 0.1
            if d < best_d and abs(c[0] - from_[0]) > 3:
                best_d = d
                best = c
            col += 7
        return best

    def _fire(mut self, at: Vec2, dir: Vec2, speed: Real):
        var l = len2(dir)
        if l < 1e-4:
            return
        _ = self.ents.spawn2(Place(at, dir * (speed / l)), Shot(True, 240, 1))

    def _wizard(mut self, e: Entity) raises:
        var f = self.ents.get[Foe](e)
        var pl = self.ents.get[Place](e)
        var k = self._known(f.obs)
        var ev = Optional[EventId]()
        var c = foe_centre(f.kind, pl.pos)
        var pc = self.pc.pos
        f.t += 1
        if f.cool > 0:
            f.cool -= 1
        if k[0]:
            f.facing = 1 if k[2][0] > pl.pos[0] else -1
        var near = len2(pc - c) < 3.4 and f.cool == 0
        if f.state == W_IDLE:
            if near:
                ev = E_NEAR
            elif k[1]:
                ev = E_SEE
                self.events.append(Ev(What.cast(), c[0], c[1]))
        elif f.state == W_CAST:
            if near:
                ev = E_NEAR
            elif f.t >= 48:
                ev = E_READY
                var hand = c + Vec2(Real(f.facing) * 0.9, 0.5)
                var aim = pc - hand
                self._fire(hand, aim, 9.5)
                if room_tier(self.room.index) >= 3:
                    self._fire(hand, Vec2(aim[0] - aim[1] * 0.3, aim[1] + aim[0] * 0.3), 9.5)
                    self._fire(hand, Vec2(aim[0] + aim[1] * 0.3, aim[1] - aim[0] * 0.3), 9.5)
                self.events.append(Ev(What.shoot(), hand[0], hand[1]))
        elif f.state == W_COOL:
            if near:
                ev = E_NEAR
            elif f.t >= 54:
                if k[1]:
                    ev = E_SEE
                    self.events.append(Ev(What.cast(), c[0], c[1]))
                else:
                    ev = E_LOST
        elif f.state == W_OUT:
            if f.t == 1:
                self.events.append(Ev(What.blink(), c[0], c[1]))
            if f.t >= 12:
                ev = E_DONE
                pl.pos = self._blink_to(pl.pos)
                f.cool = 300  # five seconds in which it can be caught
                var c2 = foe_centre(f.kind, pl.pos)
                self.events.append(Ev(What.blink(), c2[0], c2[1]))
        elif f.state == W_IN:
            if f.t >= 14:
                ev = E_READY
        elif f.state == W_HURT:
            if f.t >= f.hurt_ticks:
                ev = E_RECOVERED
                f.cool = 0
        if case .some(event) = ev:
            self.wizard_sm.current = f.state
            if self.wizard_sm.fire(event):
                f.state = self.wizard_sm.current.value()
                f.t = 0
        self.ents.set(e, f)
        self.ents.set(e, pl)

    def _seraph(mut self, e: Entity) raises:
        var f = self.ents.get[Foe](e)
        var pl = self.ents.get[Place](e)
        var pc = self.pc.pos
        var ev = Optional[EventId]()
        var fast = f.phase == 1
        var floor = self.room.floor_at(pl.pos[0])
        f.t += 1
        if f.state != S_SWOOP:
            f.facing = 1 if pc[0] > pl.pos[0] else -1
        if f.state == S_HOVER or f.state == S_RISE:
            # hold a place to one side of the player and above it
            var side = Real(-7) if pl.pos[0] < pc[0] else Real(7)
            var goal = Vec2(pc[0] + side, floor + 8.5)
            goal[0] = max(Real(5), min(goal[0], Real(self.room.width) - 5))
            var speed = foe_def(FoeKind.seraph).speed * (Real(1.3) if fast else Real(1))
            var steer = arrive(Vec3(pl.pos[0], pl.pos[1], 0, 0), Vec3(pl.vel[0], pl.vel[1], 0, 0), Vec3(goal[0], goal[1], 0, 0), speed, 4)
            pl.vel = pl.vel + Vec2(steer[0], steer[1]) * (4 * TICK)
            pl.pos = pl.pos + pl.vel * TICK
            if f.state == S_RISE:
                if f.t >= 40:
                    ev = E_READY
                    f.cool = 60 if fast else 100
            else:
                f.cool -= 1
                if f.cool <= 0:
                    var burst = range_i(self.ai_rng, 0, 100) < 45
                    ev = E_SEE if burst else E_NEAR
                    self.events.append(Ev(What.telegraph(burst), pl.pos[0], pl.pos[1]))
        elif f.state == S_SWOOP_WIND:
            pl.vel = pl.vel * 0.9
            pl.pos = pl.pos + pl.vel * TICK
            f.tx = pc[0]
            f.ty = pc[1]
            if f.t >= (26 if fast else 36):
                ev = E_READY
                var d = Vec2(f.tx, f.ty) - pl.pos
                var l = max(len2(d), Real(0.01))
                pl.vel = d * (Real(26 if fast else 22) / l)
                f.facing = 1 if d[0] > 0 else -1
                self.events.append(Ev(What.swoop(), pl.pos[0], pl.pos[1]))
        elif f.state == S_SWOOP:
            pl.pos = pl.pos + pl.vel * TICK
            if f.t >= 44 or pl.pos[1] < floor + 1.7 or pl.pos[0] < 3 or pl.pos[0] > Real(self.room.width) - 3:
                ev = E_DONE
                pl.vel = Vec2(pl.vel[0] * 0.3, 6)
        elif f.state == S_BURST_WIND:
            pl.vel = pl.vel * 0.9
            pl.pos = pl.pos + pl.vel * TICK
            if f.t >= (30 if fast else 42):
                ev = E_READY
        elif f.state == S_BURST:
            if f.t == 1 or (fast and f.t == 22):
                var n = 12 if fast else 8
                var off = Real(0.26) if f.t > 1 else Real(0)
                for j in range(n):
                    var a = Real(j) * (Real(6.2831853) / Real(n)) + off
                    self._fire(pl.pos, Vec2(cos(a), sin(a)), 7.5)
                self.events.append(Ev(What.burst(), pl.pos[0], pl.pos[1]))
            if f.t >= (30 if fast else 12):
                ev = E_DONE
                f.cool = 70 if fast else 110
        elif f.state == S_STAGGER:
            # it falls and lies open
            if pl.pos[1] > floor + 1.5:
                pl.vel = Vec2(0, pl.vel[1] - GRAVITY * TICK)
                pl.pos = pl.pos + pl.vel * TICK
                if pl.pos[1] <= floor + 1.5:
                    pl.pos = Vec2(pl.pos[0], floor + 1.5)
                    self.events.append(Ev(What.land(20, True), pl.pos[0], floor))
            if f.t >= 110:
                ev = E_RECOVERED
                pl.vel = Vec2(0, 5)
        if case .some(event) = ev:
            self.seraph_sm.current = f.state
            if self.seraph_sm.fire(event):
                f.state = self.seraph_sm.current.value()
                f.t = 0
        self.ents.set(e, f)
        self.ents.set(e, pl)
        if f.state != S_STAGGER:
            self._touch(f.kind, pl.pos, 2 if f.state == S_SWOOP else 1)

    def _shots(mut self) raises:
        """Place + Shot: move, stop at walls, hit the player or an enemy."""
        var body = self.pc.shape()
        for e in self.shots():
            var s = self.ents.get[Shot](e)
            var pl = self.ents.get[Place](e)
            s.life -= 1
            var step = pl.vel * TICK
            var h = raycast(self.w, pl.pos, step, 0, -1, True, False)
            if h.hit or s.life <= 0:
                self.events.append(Ev(What.shot_end(s.hostile), pl.pos[0], pl.pos[1]))
                self.cmd.despawn(e)
                continue
            pl.pos = pl.pos + step
            var ball = Poly2.circle(pl.pos, 0.32)
            var spent = False
            if s.hostile:
                if self.invuln == 0 and self.state != PlayerState.dash and distance(ball, body).overlap:
                    spent = True
                    self._hurt(s.damage, pl.pos[0] - pl.vel[0])
            else:
                for fe in self.foes():
                    if distance(ball, foe_shape(self.ents.get[Foe](fe).kind, self.ents.get[Place](fe).pos)).overlap:
                        spent = True
                        self._damage(fe, s.damage, Real(_sign(pl.vel[0])) * 6, 4, Strike.palm)
                        break
            if spent:
                self.cmd.despawn(e)
            else:
                self.ents.set(e, s)
                self.ents.set(e, pl)

    def _bits(mut self) raises:
        """Bit: embers near the player fly to it and are collected."""
        var c = self.pc.pos
        var reach = Real(8) if self.boons[Boon.magnet.code()] > 0 else Real(4.5)
        for e in self.bits():
            var b = self.ents.get[Bit](e)
            b.age += 1
            var p = self.w.position(b.body)
            var d = c - p
            var l = len2(d)
            if b.age > 24 and l < 0.9:
                self.w.remove_body(b.body)
                self.embers += b.value
                self.events.append(Ev(What.ember(), p[0], p[1]))
                self.cmd.despawn(e)
                continue
            if b.age > 24 and l < reach:
                self.w.set_velocity(b.body, d * (Real(16) / max(l, Real(0.01))))
            self.ents.set(e, b)

    def _fade(mut self):
        """Health: the hit flash runs out."""
        for e in self.ents.query1[Health]():
            var hl = self.ents.get[Health](e)
            if hl.flash > 0:
                hl.flash -= 1
                self.ents.set(e, hl)

    def _sync(mut self) raises:
        """The end of a tick: what the systems marked dead leaves the world."""
        self.cmd.apply(self.ents)

    # ---- the run -------------------------------------------------------------------------------------------------

    def _offer(mut self) raises:
        """Three different boons for this room, drawn from a weighted table with the room's own seed."""
        var table = LootTable()
        var all = Boon.all()
        for b in all:
            var taken = self.boons[b.code()]
            var weight = 10
            if b == Boon.vigor:
                weight = 14
            if (taken >= 1 and (b == .feather or b == .bolt or b == .thorns or b == .magnet)) or (taken >= 2 and b == .swift):
                weight = 0  # taken as often as it helps
            table.add(b.code(), weight)
        self.offer.clear()
        var seed = sub_seed(self.seed, self.room.index, PURPOSE_BOONS)
        for pair in table.roll(seed, 24):
            var b = all[pair[0]]
            if not (b in self.offer):
                self.offer.append(b)
            if len(self.offer) == 3:
                break
        self.pick = 0
        self.pick_axis = 0

    def take_boon(mut self, b: Boon) raises:
        self.boons[b.code()] += 1
        if b == Boon.vigor:
            self.max_hp += 1
            self.hp = min(self.hp + 1, self.max_hp)
        if b == Boon.feather:
            self.pc.cfg.jump.max_jumps += 1
            self.pc.jump.cfg.max_jumps += 1
        self.events.append(Ev(What.boon(), self.px(), self.feet()[1] + 2))

    def _boon_phase(mut self, pad: Pad) raises:
        self.phase_t += 1
        var axis = _sign(pad.move_x)
        if axis != 0 and self.pick_axis == 0:
            self.pick = (self.pick + axis + len(self.offer)) % len(self.offer)
        self.pick_axis = axis
        if self.phase_t > 20 and (pad.attack or pad.jump):
            self.take_boon(self.offer[self.pick])
            self.phase = Phase.play
            self.phase_t = 0

    def talk_done(mut self) raises:
        """The keeper's dialogue ended (ember/keeper.mojo) and left its answer in the flag `gift`: 0 nothing, 1 rest
        (hearts refilled), 2 wager (a heart given up for a boon to choose)."""
        var gift = self.flags.get(self.flags.find("gift").value())
        self.flags.set(self.flags.find("met_keeper").value(), 1)
        self.phase = Phase.play
        self.phase_t = 0
        if gift == 1:
            self.flags.set(self.flags.find("rested").value(), self.flags.get(self.flags.find("rested").value()) + 1)
            if self.hp < self.max_hp:
                self.hp = self.max_hp
                self.events.append(Ev(What.heal(), self.px(), self.feet()[1] + 1))
        elif gift == 2 and self.max_hp > 2:
            self.flags.set(self.flags.find("wagered").value(), self.flags.get(self.flags.find("wagered").value()) + 1)
            self.max_hp -= 1
            self.hp = min(self.hp, self.max_hp)
            self._offer()
            self.phase = Phase.boon

    def near_keeper(self) -> Bool:
        return self.room.keeper_x >= 0 and abs(self.px() - self.room.keeper_x) < 2.6 and self.pc.on_ground

    def at_door(self) -> Bool:
        return self.door_open and abs(self.px() - self.room.exit_x) < 1.3 and self.pc.on_ground

    def tick(mut self, pad: Pad) raises:
        """One fixed tick of 1 / 60 s."""
        self.ticks += 1
        if self.phase == Phase.boon:
            self._boon_phase(pad)
            return
        if self.phase == Phase.talk:
            self.phase_t += 1
            return
        if self.phase == Phase.dead or self.phase == Phase.won:
            self.phase_t += 1
            self.w.step(TICK)
            self._bits()
            self._sync()
            return
        self.phase_t += 1
        self._player(pad)
        self._see()
        self._fade()
        for e in self.foes():
            var kind = self.ents.get[Foe](e).kind
            if kind == FoeKind.ghoul:
                self._ghoul(e)
            elif kind == FoeKind.wizard:
                self._wizard(e)
            else:
                self._seraph(e)
        self._shots()
        self.w.step(TICK)
        self._bits()
        self._sync()
        if self.phase != Phase.play:
            return
        if not self.door_open and self.alive_foes() == 0:
            self.door_open = True
            self.cleared_t = self.ticks
            var f = self.feet()
            self.events.append(Ev(What.clear(), f[0], f[1]))
            if self.room.kind == RoomKind.boss:
                self.phase = Phase.won
                self.phase_t = 0
                self.profile.wins += 1
                self.profile.runs += 1
                self.profile.embers += self.embers + len(self.bits())
                self.events.append(Ev(What.win(), f[0], f[1]))
                return
        if self.cleared_t >= 0 and self.room.kind == RoomKind.combat and self.ticks - self.cleared_t == 50:
            self._offer()
            self.phase = Phase.boon
            self.phase_t = 0
            return
        if pad.up and self.near_keeper() and self.state == PlayerState.free:
            self.phase = Phase.talk
            self.phase_t = 0
            self.flags.set(self.flags.find("gift").value(), 0)
            self.flags.set(self.flags.find("hurt").value(), self.max_hp - self.hp)
            self.flags.set(self.flags.find("hearts").value(), self.max_hp)
            self.flags.set(self.flags.find("wins").value(), self.profile.wins)
            self.events.append(Ev(What.talk(), self.room.keeper_x, self.feet()[1] + 2))
            return
        if pad.up and self.at_door() and self.state == PlayerState.free and self.room.index + 1 < RUN_ROOMS:
            self._enter(self.room.index + 1)

    def take_events(mut self) -> List[Ev]:
        var out = List[Ev]()
        swap(out, self.events)
        return out^

    # ---- saving --------------------------------------------------------------------------------------------------

    def run_record(self) -> RunRec:
        var bits = 0
        for b in range(BOON_COUNT):
            bits |= min(self.boons[b], 15) << (4 * b)
        return RunRec(Int(self.seed), self.room.index, self.hp, self.max_hp, self.embers, self.kills, bits)

    def save(self) -> List[UInt8]:
        """The profile, and the run as it stood at the door of the current room. A dead or finished run saves the
        profile alone: loading it starts a new run (permadeath)."""
        var w = SaveWriter()
        var p = List[ProfileRec]()
        p.append(self.profile)
        w.add[ProfileRec]("profile", p)
        if self.phase != Phase.dead and self.phase != Phase.won:
            var r = List[RunRec]()
            r.append(self.run_record())
            w.add[RunRec]("run", r)
        w.add_raw("flags", self.flags.to_bytes())
        return w.bytes()

    @staticmethod
    def load(data: List[UInt8], fresh_seed: UInt64) raises -> Ember:
        """The game a save describes: its run at the door of its room, or a new run from `fresh_seed` with the saved
        profile."""
        var r = SaveReader(data.copy())
        var ps = List[ProfileRec]()
        _ = r.read[ProfileRec]("profile", ProfileRec.empty(), ps)
        var profile = ps[0] if len(ps) > 0 else ProfileRec.empty()
        var rs = List[RunRec]()
        _ = r.read[RunRec]("run", RunRec(0, 0, 0, 0, 0, 0, 0), rs)
        if len(rs) == 0:
            return Ember(fresh_seed, profile)
        var rec = rs[0]
        var e = Ember(UInt64(rec.seed), profile)
        for b in range(BOON_COUNT):
            e.boons[b] = (rec.boon_bits >> (4 * b)) & 15
        e.max_hp = rec.max_hp
        e.hp = rec.hp
        e.embers = rec.embers
        e.kills = rec.kills
        if r.has("flags"):
            e.flags.load(r.raw("flags"))
        e.events.clear()
        e._enter(rec.room)
        return e^

    def hash(self) -> UInt64:
        var h = FNV_OFFSET
        var p = self.pc.pos
        for v in [
            self.ticks, self.phase.code(), self.room.index, Int(p[0] * 1000), Int(p[1] * 1000), Int(self.pc.vel[0] * 1000),
            Int(self.pc.vel[1] * 1000), self.hp, self.max_hp, self.state.code(), self.state_t, self.attack.code(), self.facing,
            self.invuln, self.dash_cd, self.embers, self.kills, len(self.shots()), len(self.bits()), self.hits_landed,
            self.hits_taken,
        ]:
            h = _fnv(h, v)
        for e in self.foes():
            var pl = self.ents.get[Place](e)
            h = _fnv(h, self.ents.get[Health](e).hp)
            h = _fnv(h, self.ents.get[Foe](e).state.index)
            h = _fnv(h, Int(pl.pos[0] * 1000))
            h = _fnv(h, Int(pl.pos[1] * 1000))
        for e in self.shots():
            var pl = self.ents.get[Place](e)
            h = _fnv(h, Int(pl.pos[0] * 1000))
            h = _fnv(h, Int(pl.pos[1] * 1000))
        for b in range(BOON_COUNT):
            h = _fnv(h, self.boons[b])
        return h ^ self.w.hash()

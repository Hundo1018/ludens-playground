"""Ember's stage: everything seen, heard and felt, made from the rules' events (ember/ember.mojo `Ev`). No GPU, no
device: the host (app/ember_host.mojo) draws what `items`, `sprites` and `lights` return and plays what `take_sounds`
returns, so tests/ember_native.mojo can count it.

The stage is a second ludens-core `ecs` world (`World[SparseSetBackend[Spot, Drift, Life, Look, Glow, Swing, Chunk]]`).
Its entities are the things that move without being part of the rules:

  * torches and chandeliers: `Spot` + `Glow` (a light that flickers by `procedural.noise.perlin2`), a chandelier also
    `Swing` (a damped pendulum; a dive landing, a burst or a death nearby pushes it, so the lights and their shadows
    move with the fight);
  * banners: `Spot` + `Swing`;
  * strike arcs, flashes, the death burst, dash afterimages: `Spot` + `Life` + `Look` (a sprite that grows, turns and
    fades), some with a `Glow` that dies with them;
  * rubble: `Spot` + `Drift` + `Life` + `Chunk` (a 3D box that falls, bounces on the room's floor and spins).

Systems are queries over those components (`_move`, `_swing`, `_age`); what ends is despawned through a `CommandBuffer`
at the end of the tick. Particles are ludens-engine's `ParticleSystem` (flames, embers, dust in the window light, and
pools of burst emitters the events aim and fire).

Feel (the game-feel skill): `TimeControl` freezes the rules for a few real ticks on a hit (`Attack.stop`) and slows
them at a kill, a death and a room cleared; `CameraShake` takes trauma per event; `Rumbler` holds the gamepad patterns;
`Camera2D` follows with a dead zone and a look-ahead and stays inside the room. `lens` carries four numbers to the
host's last post stage (colour fringing, a red edge when hurt, loss of colour at death, a white flash).

The picture is two kinds of thing on one camera: the room is 3D boxes on the engine's lit pipeline (z = 0 is the plane
the game is played in; the wall is 7 m behind it), the characters are sprites. A perspective camera `CAM_DIST` metres
in front of the plane with `tan(fov / 2) * CAM_DIST = half_height` shows the plane exactly as the sprite pass's
orthographic camera does, so the two line up and everything behind the plane moves less (real parallax).
"""

from std.math import sqrt, tan, atan2
from geometry.vec import Real, Vec2, Vec3
from geometry.quat import Quat
from geometry.trig import sin, cos
from scheduler.rng import Pcg32, range_i
from procedural.noise import perlin2
from procedural.camera_math import CameraPose
from ecs.world import World
from ecs.sparse_backend import SparseSetBackend
from ecs.component import ComponentType
from ecs.entity import Entity
from ecs.commands import CommandBuffer
from game.draw_item import DrawItem, MAT_COLOR, MAT_TRIPLANAR, MAT_PBR, MAT_SKY
from game.sprites import Sprite, DrawLayers, Blend
from game.sprite_atlas import SpriteAtlas
from game.lights2d import Light2D, Lights2D
from game.particles import ParticleSystem
from game.particles_table import ParticlesRow, particles_default_table, particles_row
from game.feel import TimeControl, Rumbler
from game.camera_shake import CameraShake
from game.camera2d import Camera2D, RoomChange
from ember.level import Room, RoomKind, FoeKind, RUN_ROOMS
from ember.ember import (
    Ember, Ev, Place, Health, Foe, Shot, Bit, foe_centre, foe_def, attack_def, TICK, PlayerState, Strike, Phase,
    G_WINDUP, G_LUNGE, G_HURT, G_ALERT, W_CAST, W_OUT, W_IN, W_HURT, S_SWOOP_WIND, S_SWOOP, S_BURST_WIND, S_BURST,
    S_STAGGER, EVENT_KINDS,
)

comptime PPU: Float64 = 20.0  # atlas pixels per metre (scripts/ember_art.py)
comptime HALF_H: Float64 = 7.2  # metres from the camera centre to the top edge
comptime FOV: Real = 0.5236  # 30 degrees
comptime WALL_Z: Real = -7.0
comptime FRONT_Z: Real = 1.6

# sprite layers, back to front
comptime L_UNDER = 0  # glows behind the characters
comptime L_WORLD = 1  # the characters, lit by the 2D lights
comptime L_FX = 2  # arcs, flashes, embers
comptime L_FORE = 3  # columns between the camera and the stage

# texture array layers the host loads (app/ember_host.mojo)
comptime TEX_BRICK = 2
comptime TEX_BLOCKS = 3
comptime TEX_PLANKS = 4
comptime TEX_PLASTER = 5
comptime TEX_LAYERS = 6

# sound cues (ember/sound.mojo gives each its event)
comptime SND_JUMP = 0
comptime SND_AIR_JUMP = 1
comptime SND_LAND = 2
comptime SND_LAND_HARD = 3
comptime SND_STEP = 4
comptime SND_DASH = 5
comptime SND_SWING = 6
comptime SND_HIT = 7
comptime SND_HIT_HEAVY = 8
comptime SND_KILL = 9
comptime SND_HURT = 10
comptime SND_DIE = 11
comptime SND_GROWL = 12
comptime SND_LUNGE = 13
comptime SND_CAST = 14
comptime SND_SHOOT = 15
comptime SND_FIZZ = 16
comptime SND_REFLECT = 17
comptime SND_BLINK = 18
comptime SND_EMBER = 19  # .. SND_EMBER + 5: six steps of a rising scale
comptime SND_CLEAR = 25
comptime SND_DOOR = 26
comptime SND_BOON = 27
comptime SND_HEAL = 28
comptime SND_WAIL = 29
comptime SND_SWOOP = 30
comptime SND_BURST = 31
comptime SND_ROAR = 32
comptime SND_STAGGER = 33
comptime SND_WIN = 34
comptime SND_TALK = 35
comptime SND_UI_MOVE = 36
comptime SND_UI_PICK = 37
comptime SND_CRACK = 38
comptime SND_COUNT = 39



enum Track(Equatable, ImplicitlyCopyable, Writable):
    """The music of a room."""

    case calm
    case fight
    case deep
    case boss
    case end

    def code(self) -> Int:
        """Its number for the page and the state hash."""
        match self:
            case .calm:
                return 0
            case .fight:
                return 1
            case .deep:
                return 2
            case .boss:
                return 3
            case .end:
                return 4

    @staticmethod
    def from_code(code: Int) -> Optional[Self]:
        """None for a number no case has."""
        match code:
            case 0:
                return Self.calm
            case 1:
                return Self.fight
            case 2:
                return Self.deep
            case 3:
                return Self.boss
            case 4:
                return Self.end
            case _:
                return None

    def streamed(self) -> Bool:
        """A stream; the fight rooms are the layered loop (ember/sound.mojo)."""
        return self != .fight and self != .deep



# burst emitter pools
comptime FX_SPARK = 0  # a blow: white and cyan
comptime FX_ASH = 1  # an enemy falls: orange into grey
comptime FX_DUST = 2  # feet on stone
comptime FX_MAGIC = 3  # violet
comptime FX_GOLD = 4  # embers taken, a boon
comptime FX_FIRE = 5  # a fireball ends, the seraph's burst
comptime FX_KINDS = 6
comptime FX_POOL = 4


@fieldwise_init
struct Spot(ComponentType):
    comptime ID: Int = 0
    var pos: Vec3


@fieldwise_init
struct Drift(ComponentType):
    comptime ID: Int = 1
    var vel: Vec3
    var gravity: Real
    var drag: Real  # share of the speed lost per second
    var bounce: Real  # share of the speed kept at the floor; negative: the floor is not felt


@fieldwise_init
struct Life(ComponentType):
    comptime ID: Int = 2
    var age: Int
    var ttl: Int


struct Look(ComponentType):
    """A sprite: `frames` atlas frames from `frame`, `per` ticks each (0: the first only), growing by `grow` a tick,
    turning by `spin`, its alpha falling to 0 over the entity's life when `fade`."""
    comptime ID: Int = 3
    var frame: Int
    var frames: Int
    var per: Int
    var size_x: Real
    var size_y: Real
    var grow: Real
    var angle: Real
    var spin: Real
    var r: Float32
    var g: Float32
    var b: Float32
    var a: Float32
    var fade: Bool
    var add: Bool
    var layer: Int
    var flip: Bool

    def __init__(out self, frame: Int, size: Real, r: Float32, g: Float32, b: Float32, a: Float32, add: Bool, layer: Int):
        self.frame = frame
        self.frames = 1
        self.per = 0
        self.size_x = size
        self.size_y = size
        self.grow = 0
        self.angle = 0
        self.spin = 0
        self.r = r
        self.g = g
        self.b = b
        self.a = a
        self.fade = True
        self.add = add
        self.layer = layer
        self.flip = False


@fieldwise_init
struct Glow(ComponentType):
    """A light. `flicker` is the share of `power` the noise moves; `decay` multiplies `power` every tick."""
    comptime ID: Int = 4
    var radius: Real
    var r: Real
    var g: Real
    var b: Real
    var power: Real
    var flicker: Real
    var phase: Int
    var decay: Real
    var shadow: Bool


@fieldwise_init
struct Swing(ComponentType):
    """A pendulum from `anchor`; the entity's `Spot` is its bob. kind 0: a chandelier, 1: a banner."""
    comptime ID: Int = 5
    var anchor: Vec3
    var length: Real
    var angle: Real
    var omega: Real
    var kind: Int


@fieldwise_init
struct Chunk(ComponentType):
    """A box of rubble."""
    comptime ID: Int = 6
    var half: Real
    var r: Real
    var g: Real
    var b: Real
    var angle: Real
    var spin: Real


comptime Vis = SparseSetBackend[Spot, Drift, Life, Look, Glow, Swing, Chunk]


@fieldwise_init
struct Snd(Copyable, ImplicitlyCopyable, Movable):
    var cue: Int
    var x: Real
    var y: Real
    var gain_db: Real


@fieldwise_init
struct StageLight(Copyable, ImplicitlyCopyable, Movable):
    var pos: Vec3
    var radius: Real
    var color: Vec3
    var power: Real
    var shadow: Bool


struct Art(Copyable, Movable):
    """Frame numbers of ember.latlas by what they show (scripts/ember_art.py names them)."""
    var idle: List[Int]
    var walk: List[Int]
    var jump: List[Int]
    var fall: List[Int]
    var punch: List[Int]
    var kick: List[Int]
    var crouch: List[Int]
    var sweep: List[Int]
    var dive: List[Int]
    var hurt: List[Int]
    var ghoul: List[Int]
    var wizard_idle: List[Int]
    var wizard_fire: List[Int]
    var angel_idle: List[Int]
    var angel_attack: List[Int]
    var fireball: List[Int]
    var death: List[Int]
    var column: Int
    var white: Int
    var glow: Int
    var arc: Int

    @staticmethod
    def _run(atlas: SpriteAtlas, prefix: String, n: Int) raises -> List[Int]:
        var out = List[Int]()
        for i in range(1, n + 1):
            out.append(atlas.frame_index(prefix + String(i)))
        return out^

    def __init__(out self, atlas: SpriteAtlas) raises:
        self.idle = Art._run(atlas, "monk_idle", 4)
        self.walk = Art._run(atlas, "monk_walk", 6)
        self.jump = Art._run(atlas, "monk_jump", 2)
        self.fall = Art._run(atlas, "monk_fall", 2)
        self.punch = Art._run(atlas, "monk_punch", 6)
        self.kick = Art._run(atlas, "monk_kick", 5)
        self.crouch = Art._run(atlas, "monk_crouch", 2)
        self.sweep = Art._run(atlas, "monk_crouch_kick", 5)
        self.dive = Art._run(atlas, "monk_flying_kick", 2)
        self.hurt = Art._run(atlas, "monk_hurt", 2)
        self.ghoul = Art._run(atlas, "ghoul", 8)
        self.wizard_idle = Art._run(atlas, "wizard_idle", 5)
        self.wizard_fire = Art._run(atlas, "wizard_fire", 10)
        self.angel_idle = Art._run(atlas, "angel_idle", 8)
        self.angel_attack = Art._run(atlas, "angel_attack", 3)
        self.fireball = Art._run(atlas, "fireball", 3)
        self.death = Art._run(atlas, "death", 9)
        self.column = atlas.frame_index("column")
        self.white = atlas.frame_index("white")
        self.glow = atlas.frame_index("glow")
        self.arc = atlas.frame_index("arc")

    @staticmethod
    def blank() -> Self:
        """Frame 0 everywhere: a stage without an atlas (tests) still runs."""
        var a = SpriteAtlas(0, 0)
        return Art(a, 0)

    def __init__(out self, atlas: SpriteAtlas, zero: Int):
        self.idle = List[Int](length=4, fill=zero)
        self.walk = List[Int](length=6, fill=zero)
        self.jump = List[Int](length=2, fill=zero)
        self.fall = List[Int](length=2, fill=zero)
        self.punch = List[Int](length=6, fill=zero)
        self.kick = List[Int](length=5, fill=zero)
        self.crouch = List[Int](length=2, fill=zero)
        self.sweep = List[Int](length=5, fill=zero)
        self.dive = List[Int](length=2, fill=zero)
        self.hurt = List[Int](length=2, fill=zero)
        self.ghoul = List[Int](length=8, fill=zero)
        self.wizard_idle = List[Int](length=5, fill=zero)
        self.wizard_fire = List[Int](length=10, fill=zero)
        self.angel_idle = List[Int](length=8, fill=zero)
        self.angel_attack = List[Int](length=3, fill=zero)
        self.fireball = List[Int](length=3, fill=zero)
        self.death = List[Int](length=9, fill=zero)
        self.column = zero
        self.white = zero
        self.glow = zero
        self.arc = zero


def _row(base: String, rate: Float64, life0: Float64, life1: Float64, speed0: Float64, speed1: Float64, cone: Float64,
         grav: Float64, drag: Float64, s0: Float64, s1: Float64, cap: Int) raises -> ParticlesRow:
    var r = particles_row(particles_default_table(), base)
    r.burst_count = 0
    r.rate = rate
    r.lifetime_min = life0
    r.lifetime_max = life1
    r.speed_min = speed0
    r.speed_max = speed1
    r.cone_deg = cone
    r.gravity = [0.0, grav, 0.0]
    r.drag = drag
    r.size_curve = [s0, (s0 + s1) * 0.5, s1]
    r.max_particles = cap
    r.lod_far = 0.0
    r.direction = [0.0, 1.0, 0.0]
    return r^


def _tint(mut r: ParticlesRow, a: List[Float64], b: List[Float64], c: List[Float64]):
    r.color_start = a.copy()
    r.color_mid = b.copy()
    r.color_end = c.copy()


def _zrot(angle: Real) -> Quat:
    return Quat(0, 0, sin(angle * 0.5), cos(angle * 0.5))


def _box(x0: Real, x1: Real, y0: Real, y1: Real, z0: Real, z1: Real, color: Vec3, material: Int, layer: Int,
         rough: Float32 = 0.85, metal: Float32 = 0.0) -> DrawItem:
    return DrawItem(
        0, Vec3((x0 + x1) * 0.5, (y0 + y1) * 0.5, (z0 + z1) * 0.5, 0), 0.0, 0.0, 0.0, 1.0,
        Vec3((x1 - x0) * 0.5, (y1 - y0) * 0.5, (z1 - z0) * 0.5, 0), color, -1, -1, material, layer, rough, metal,
    )


struct Stage(Movable):
    var art: Art
    var vis: World[Vis]
    var cmd: CommandBuffer
    var parts: ParticleSystem
    var torch_fx: List[Int]  # emitter of each torch flame, then of each chandelier
    var fx: List[Int]  # FX_KINDS x FX_POOL burst emitters
    var fx_next: List[Int]
    var time: TimeControl
    var shake: CameraShake
    var rumble: Rumbler
    var cam: Camera2D
    var aspect: Float64
    var zoom: Float64  # added to HALF_H; a heavy hit pulls it in, it springs back
    var statics: List[DrawItem]  # the room's boxes, rebuilt on `What.room`
    var sounds: List[Snd]
    var track: Track
    var lens: SIMD[DType.float32, 4]  # fringe, hurt edge, grey, flash
    var fade: Real  # 1: black (a room starts), falls to 0
    var flare: Real  # every torch burns higher: a room cleared
    var crimson: Real  # the seraph's second phase tints the lights
    var squash: Real  # the player's sprite: > 0 taller and thinner, < 0 flatter
    var ticks: Int  # real ticks
    var ember_run: Int  # embers taken in a row: the pickup's pitch
    var ember_last: Int
    var step_alt: Int
    var after: Int  # dash afterimages still to leave
    var room_index: Int
    var counts: List[Int]  # events seen by kind (tests, the HUD's counters)
    var rng: Pcg32

    def __init__(out self, art: Art, aspect: Float64) raises:
        self.art = art.copy()
        self.vis = World[Vis]()
        self.cmd = CommandBuffer()
        self.parts = ParticleSystem(9000)
        self.torch_fx = List[Int]()
        self.fx = List[Int]()
        self.fx_next = List[Int](length=FX_KINDS, fill=0)
        self.time = TimeControl()
        self.shake = CameraShake(11)
        self.rumble = Rumbler()
        _ = self.rumble.add("tap", [18, 90])
        _ = self.rumble.add("hit", [30, 170], 0, 2)
        _ = self.rumble.add("heavy", [45, 255, 60, 120], 0, 4)
        _ = self.rumble.add("hurt", [70, 255, 50, 0, 70, 200], 0, 10)
        _ = self.rumble.add("land", [35, 140], 0, 6)
        _ = self.rumble.add("boom", [120, 255, 160, 140, 200, 60], 0, 20)
        self.aspect = aspect
        self.cam = Camera2D(HALF_H, aspect, 60, 0.12)
        self.cam.set_dead_zone(1.6, 1.2)
        self.cam.set_lead(2.8, 0.0, 2.0)
        self.zoom = 0.0
        self.statics = List[DrawItem]()
        self.sounds = List[Snd]()
        self.track = .calm
        self.lens = SIMD[DType.float32, 4](0.0)
        self.fade = 1.0
        self.flare = 0.0
        self.crimson = 0.0
        self.squash = 0.0
        self.ticks = 0
        self.ember_run = 0
        self.ember_last = -1000
        self.step_alt = 0
        self.after = 0
        self.room_index = -1
        self.counts = List[Int](length=EVENT_KINDS + 1, fill=0)  # by `What.code`
        self.rng = Pcg32.seeded(77)

    # ---- the room ---------------------------------------------------------------------------------------------------

    def _burst_rows(mut self) raises:
        self.fx.clear()
        for kind in range(FX_KINDS):
            for k in range(FX_POOL):
                var r = _row("spark", 0, 0.25, 0.6, 5, 13, 38, -22, 1.5, 0.16, 0.02, 260)
                if kind == FX_SPARK:
                    _tint(r, [2.6, 3.0, 3.4, 1.0], [0.5, 1.8, 2.6, 0.9], [0.1, 0.4, 1.0, 0.0])
                elif kind == FX_ASH:
                    r = _row("spark", 0, 0.5, 1.3, 2, 8, 170, -9, 1.2, 0.22, 0.05, 320)
                    _tint(r, [3.0, 1.6, 0.4, 1.0], [1.6, 0.45, 0.1, 0.9], [0.25, 0.2, 0.2, 0.0])
                elif kind == FX_DUST:
                    r = _row("dust", 0, 0.35, 0.8, 0.8, 3.2, 70, 0.6, 3.0, 0.18, 0.5, 200)
                    _tint(r, [0.75, 0.7, 0.85, 0.5], [0.6, 0.56, 0.7, 0.3], [0.5, 0.48, 0.6, 0.0])
                elif kind == FX_MAGIC:
                    r = _row("spark", 0, 0.4, 1.0, 1.5, 6, 180, 2.0, 2.0, 0.2, 0.03, 260)
                    _tint(r, [2.4, 0.8, 3.2, 1.0], [1.2, 0.2, 2.2, 0.9], [0.3, 0.0, 0.8, 0.0])
                elif kind == FX_GOLD:
                    r = _row("spark", 0, 0.4, 0.9, 1.5, 5, 180, 3.0, 2.5, 0.12, 0.02, 200)
                    _tint(r, [3.2, 2.4, 0.8, 1.0], [2.2, 1.2, 0.2, 0.9], [0.8, 0.3, 0.0, 0.0])
                else:
                    r = _row("spark", 0, 0.4, 1.1, 3, 11, 180, -6, 1.0, 0.3, 0.04, 420)
                    _tint(r, [3.4, 2.2, 0.8, 1.0], [2.4, 0.7, 0.1, 0.9], [0.5, 0.05, 0.0, 0.0])
                self.fx.append(self.parts.add(r^, 0.0, -100.0, 0.0, UInt64(900 + kind * 16 + k)))

    def dress(mut self, room: Room) raises:
        """The room in boxes, lights and emitters. Everything follows from the room, so the same room looks the same."""
        self.vis = World[Vis]()
        self.cmd = CommandBuffer()
        self.parts = ParticleSystem(9000)
        self.torch_fx.clear()
        self._burst_rows()
        self.statics.clear()
        self.room_index = room.index
        self.crimson = 0.0
        self.flare = 0.0
        var boss = room.kind == RoomKind.boss
        var shrine = room.kind == RoomKind.shrine
        var w = Real(room.width)
        var stone = Vec3(0.62, 0.58, 0.72, 0)
        var dark = Vec3(0.36, 0.33, 0.44, 0)
        # the floor: one box per run of columns at one height, from below the view to its top, wall to front
        var c0 = 0
        for c in range(1, room.width + 1):
            if c == room.width or room.floor[c] != room.floor[c0]:
                var top = Real(room.floor[c0])
                self.statics.append(_box(Real(c0), Real(c), -14, top, WALL_Z, FRONT_Z, stone, MAT_TRIPLANAR, TEX_BLOCKS))
                # a worn edge course along the front of the step
                self.statics.append(_box(Real(c0), Real(c), top - 0.28, top + 0.02, FRONT_Z - 0.02, FRONT_Z + 0.12, dark, MAT_TRIPLANAR, TEX_BRICK))
                c0 = c
        # the galleries (one-way platforms): planks from the wall to just past the plane, on stone corbels
        for p in room.plats:
            var y = Real(p.row + 1)
            self.statics.append(_box(Real(p.x0), Real(p.x1 + 1), y - 0.22, y, WALL_Z, 0.7, Vec3(0.55, 0.42, 0.34, 0), MAT_TRIPLANAR, TEX_PLANKS))
            self.statics.append(_box(Real(p.x0), Real(p.x0) + 0.3, y - 0.9, y - 0.22, WALL_Z, -0.6, dark, MAT_TRIPLANAR, TEX_BRICK))
            self.statics.append(_box(Real(p.x1 + 1) - 0.3, Real(p.x1 + 1), y - 0.9, y - 0.22, WALL_Z, -0.6, dark, MAT_TRIPLANAR, TEX_BRICK))
        # the back wall with its windows: the wall is built around each opening so the sun comes through
        var top_y = Real(room.height) + 6
        var x = Real(-8)
        var open = List[Vec2]()
        for wv in room.windows:
            open.append(wv)
        for k in range(len(open) + 1):
            var x1 = w + 8
            if k < len(open):
                x1 = open[k][0] - 1.3
            self.statics.append(_box(x, x1, -14, top_y, WALL_Z - 1.2, WALL_Z, stone, MAT_TRIPLANAR, TEX_BRICK))
            if k < len(open):
                var wy = open[k][1]
                var wx = open[k][0]
                self.statics.append(_box(wx - 1.3, wx + 1.3, -14, wy - 2.6, WALL_Z - 1.2, WALL_Z, stone, MAT_TRIPLANAR, TEX_BRICK))
                self.statics.append(_box(wx - 1.3, wx + 1.3, wy + 3.4, top_y, WALL_Z - 1.2, WALL_Z, stone, MAT_TRIPLANAR, TEX_BRICK))
                # the sill, the bars of the window, the night behind it
                self.statics.append(_box(wx - 1.6, wx + 1.6, wy - 2.85, wy - 2.6, WALL_Z - 1.2, WALL_Z + 0.35, dark, MAT_TRIPLANAR, TEX_BLOCKS))
                self.statics.append(_box(wx - 0.07, wx + 0.07, wy - 2.6, wy + 3.4, WALL_Z - 0.7, WALL_Z - 0.55, Vec3(0.08, 0.07, 0.1, 0), MAT_COLOR, 0))
                for j in range(3):
                    var by = wy - 1.4 + Real(j) * 1.6
                    self.statics.append(_box(wx - 1.3, wx + 1.3, by - 0.06, by + 0.06, WALL_Z - 0.7, WALL_Z - 0.55, Vec3(0.08, 0.07, 0.1, 0), MAT_COLOR, 0))
                self.statics.append(_box(wx - 3, wx + 3, wy - 5, wy + 6, WALL_Z - 9, WALL_Z - 8.5, Vec3(1, 1, 1, 0), MAT_SKY, 0))
                x = wx + 1.3
                # dust in the light that falls through
                var dust = _row("dust", 16, 5.0, 8.0, 0.25, 0.7, 28, -0.03, 0.4, 0.05, 0.08, 160)
                _tint(dust, [0.9, 0.95, 1.3, 0.0], [0.9, 0.95, 1.3, 0.55], [0.8, 0.85, 1.2, 0.0])
                dust.direction = [0.25, -0.6, 0.75]
                dust.blend = .add
                _ = self.parts.add(dust^, Float64(wx), Float64(wy + 1.5), Float64(WALL_Z + 0.5), UInt64(4000 + k))
        # the ends of the room
        self.statics.append(_box(-9, 0, -14, top_y, WALL_Z, FRONT_Z, stone, MAT_TRIPLANAR, TEX_BRICK))
        self.statics.append(_box(w, w + 9, -14, top_y, WALL_Z, FRONT_Z, stone, MAT_TRIPLANAR, TEX_BRICK))
        # the ceiling and its beams
        self.statics.append(_box(-9, w + 9, Real(room.height), top_y, WALL_Z, FRONT_Z, dark, MAT_TRIPLANAR, TEX_BRICK))
        var bx = Real(3)
        while bx < w:
            self.statics.append(_box(bx - 0.35, bx + 0.35, Real(room.height) - 0.9, Real(room.height), WALL_Z, FRONT_Z, Vec3(0.3, 0.22, 0.18, 0), MAT_TRIPLANAR, TEX_PLANKS))
            bx += 6
        # a pilaster behind every torch, the sconce, the flame and its light
        var n = 0
        for t in room.torches:
            var fl = room.floor_at(t[0])
            self.statics.append(_box(t[0] - 0.55, t[0] + 0.55, fl, Real(room.height), WALL_Z, WALL_Z + 0.7, stone, MAT_TRIPLANAR, TEX_BLOCKS))
            self.statics.append(_box(t[0] - 0.75, t[0] + 0.75, fl, fl + 0.5, WALL_Z, WALL_Z + 0.9, dark, MAT_TRIPLANAR, TEX_BLOCKS))
            self.statics.append(_box(t[0] - 0.75, t[0] + 0.75, t[1] + 4.2, t[1] + 4.6, WALL_Z, WALL_Z + 0.9, dark, MAT_TRIPLANAR, TEX_BLOCKS))
            self.statics.append(_box(t[0] - 0.12, t[0] + 0.12, t[1] - 0.5, t[1] - 0.1, WALL_Z + 0.7, WALL_Z + 1.15, Vec3(0.12, 0.1, 0.09, 0), MAT_PBR, 0, 0.45, 1.0))
            var at = Vec3(t[0], t[1], WALL_Z + 1.0, 0)
            var cool = boss and n % 2 == 1
            var e = self.vis.spawn2(Spot(at), Glow(11, Real(0.45) if cool else Real(1.0), Real(0.6) if cool else Real(0.55), Real(1.0) if cool else Real(0.22), 2.6, 0.35, 37 * n, 1.0, n % 3 == 0))
            var flame = _row("spark", 46, 0.25, 0.5, 0.9, 1.9, 16, 1.5, 0.8, 0.3, 0.05, 60)
            if cool:
                _tint(flame, [0.9, 1.6, 3.2, 1.0], [0.3, 0.8, 2.4, 0.8], [0.05, 0.1, 0.6, 0.0])
            else:
                _tint(flame, [3.2, 2.0, 0.6, 1.0], [2.4, 0.8, 0.12, 0.85], [0.5, 0.06, 0.0, 0.0])
            self.torch_fx.append(self.parts.add(flame^, Float64(at[0]), Float64(at[1]), Float64(at[2]), UInt64(100 + n)))
            var spit = _row("spark", 2.2, 1.6, 3.2, 0.5, 1.4, 30, 0.5, 0.6, 0.06, 0.02, 24)
            _tint(spit, [3.0, 1.8, 0.5, 1.0], [2.2, 0.7, 0.1, 0.9], [0.4, 0.05, 0.0, 0.0])
            _ = self.parts.add(spit^, Float64(at[0]), Float64(at[1] + 0.2), Float64(at[2]), UInt64(300 + n))
            _ = e
            n += 1
        # chandeliers between the torches, banners on every other pilaster
        for i in range(len(room.torches) - 1):
            var mx = (room.torches[i][0] + room.torches[i + 1][0]) * 0.5
            var fl = room.floor_at(mx)
            var length = Real(room.height) - fl - 8.5 - Real(i % 2)
            if length > 2 and not shrine:
                var anchor = Vec3(mx, Real(room.height) - 0.9, -3.0, 0)
                var a0 = Real(0.12) * (Real(1) if i % 2 == 0 else Real(-1))
                var e = self.vis.spawn2(Spot(anchor + Vec3(0, -length, 0, 0)), Swing(anchor, length, a0, 0, 0))
                self.vis.set(e, Glow(14, 1.0, 0.62, 0.3, 3.2, 0.22, 91 * i + 5, 1.0, True))
                var flame = _row("spark", 60, 0.2, 0.45, 0.5, 1.2, 40, 1.2, 0.8, 0.22, 0.04, 70)
                _tint(flame, [3.2, 2.2, 0.8, 1.0], [2.4, 0.9, 0.15, 0.85], [0.5, 0.06, 0.0, 0.0])
                self.torch_fx.append(self.parts.add(flame^, Float64(mx), Float64(anchor[1] - length), -3.0, UInt64(500 + i)))
            if i % 2 == 0:
                var bx0 = room.torches[i][0] + 2.2
                var by0 = room.floor_at(bx0) + 9.5
                var e = self.vis.spawn2(Spot(Vec3(bx0, by0 - 3.6, WALL_Z + 0.25, 0)), Swing(Vec3(bx0, by0, WALL_Z + 0.25, 0), 3.6, 0.05, 0, 1))
                _ = e
                self.statics.append(_box(bx0 - 0.85, bx0 + 0.85, by0, by0 + 0.12, WALL_Z, WALL_Z + 0.45, Vec3(0.2, 0.16, 0.1, 0), MAT_PBR, 0, 0.4, 1.0))
        # the door: two posts and a lintel just behind the plane
        var dx = room.exit_x
        var dfl = room.floor_at(dx)
        self.statics.append(_box(dx - 1.45, dx - 1.05, dfl, dfl + 3.6, -1.6, -0.9, dark, MAT_TRIPLANAR, TEX_BLOCKS))
        self.statics.append(_box(dx + 1.05, dx + 1.45, dfl, dfl + 3.6, -1.6, -0.9, dark, MAT_TRIPLANAR, TEX_BLOCKS))
        self.statics.append(_box(dx - 1.65, dx + 1.65, dfl + 3.6, dfl + 4.1, -1.7, -0.8, dark, MAT_TRIPLANAR, TEX_BLOCKS))
        self.statics.append(_box(dx - 1.05, dx + 1.05, dfl, dfl + 3.6, -1.75, -1.6, Vec3(0.05, 0.04, 0.06, 0), MAT_COLOR, 0))
        if room.keeper_x >= 0:
            # the altar and its candles
            var kx = room.keeper_x
            var kf = room.floor_at(kx)
            self.statics.append(_box(kx - 1.8, kx + 1.8, kf, kf + 0.35, -4.2, -1.6, stone, MAT_TRIPLANAR, TEX_BLOCKS))
            self.statics.append(_box(kx - 1.2, kx + 1.2, kf + 0.35, kf + 1.5, -3.8, -2.2, Vec3(0.75, 0.72, 0.8, 0), MAT_TRIPLANAR, TEX_PLASTER))
            for s in range(2):
                var cx = kx - 0.9 + Real(s) * 1.8
                var at = Vec3(cx, kf + 2.0, -3.0, 0)
                _ = self.vis.spawn2(Spot(at), Glow(8, 0.5, 0.8, 1.0, 2.2, 0.25, 700 + s, 1.0, False))
                var flame = _row("spark", 30, 0.25, 0.5, 0.4, 0.9, 12, 1.2, 0.8, 0.16, 0.03, 40)
                _tint(flame, [0.8, 2.2, 3.2, 1.0], [0.2, 1.2, 2.4, 0.8], [0.0, 0.2, 0.6, 0.0])
                self.torch_fx.append(self.parts.add(flame^, Float64(cx), Float64(kf + 1.6), -3.0, UInt64(800 + s)))
        # motes over the whole room: slow, long-lived, in three depths
        var mx = Real(4)
        var mi = 0
        while mx < w:
            var mote = _row("dust", 5, 7.0, 11.0, 0.15, 0.5, 180, 0.02, 0.3, 0.035, 0.05, 60)
            _tint(mote, [1.2, 1.0, 0.8, 0.0], [1.2, 1.0, 0.8, 0.5], [1.0, 0.8, 0.6, 0.0])
            mote.blend = .add
            _ = self.parts.add(mote^, Float64(mx), Float64(room.floor_at(mx) + 4.5), Float64(-5.0 + Real(mi % 3) * 2.6), UInt64(2000 + mi))
            mx += 7
            mi += 1
        self.cam.set_room(0.0, -2.0, Float64(w), Float64(room.height), RoomChange.cut)
        self.track = Track.calm if shrine else (Track.boss if boss else (Track.fight if room.index < 3 else Track.deep))
        self.fade = 1.0

    # ---- events -----------------------------------------------------------------------------------------------------

    def _sound(mut self, cue: Int, x: Real, y: Real, gain_db: Real = 0):
        self.sounds.append(Snd(cue, x, y, gain_db))

    def _fx(mut self, kind: Int, x: Real, y: Real, n: Int, dir_x: Real = 0, dir_y: Real = 1, z: Real = 0.5):
        var k = self.fx[kind * FX_POOL + self.fx_next[kind]]
        self.fx_next[kind] = (self.fx_next[kind] + 1) % FX_POOL
        self.parts.emitters[k].origin = [Float64(x), Float64(y), Float64(z)]
        var l = sqrt(dir_x * dir_x + dir_y * dir_y)
        if l > 1e-4:
            self.parts.emitters[k].axis = [Float64(dir_x / l), Float64(dir_y / l), 0.0]
        self.parts.emitters[k].burst(n)

    def _flash(mut self, x: Real, y: Real, radius: Real, r: Real, g: Real, b: Real, power: Real, ttl: Int, size: Real):
        """A light that dies in `ttl` ticks, with a glow sprite of the same colour."""
        var e = self.vis.spawn2(Spot(Vec3(x, y, 0.6, 0)), Life(0, ttl))
        self.vis.set(e, Glow(radius, r, g, b, power, 0, 0, 0.78, False))
        var look = Look(self.art.glow, size, Float32(r), Float32(g), Float32(b), 0.9, True, L_FX)
        look.grow = size * 0.06
        self.vis.set(e, look)

    def _rubble(mut self, x: Real, y: Real, n: Int, r: Real, g: Real, b: Real, speed: Real):
        for _ in range(n):
            var vx = Real(range_i(self.rng, -100, 101)) * 0.01 * speed
            var vy = Real(range_i(self.rng, 30, 130)) * 0.01 * speed
            var vz = Real(range_i(self.rng, -60, 100)) * 0.01 * speed * 0.4
            var half = Real(range_i(self.rng, 5, 14)) * 0.01
            var e = self.vis.spawn2(Spot(Vec3(x, y, 0.2, 0)), Drift(Vec3(vx, vy, vz, 0), -32, 0.3, 0.42))
            self.vis.set(e, Life(0, range_i(self.rng, 70, 150)))
            self.vis.set(e, Chunk(half, r, g, b, 0, Real(range_i(self.rng, -90, 91)) * 0.1))

    def _push(mut self, x: Real, strength: Real):
        """A blast at x: every pendulum swings away from it, more the nearer it hangs."""
        for e in self.vis.query2[Spot, Swing]():
            var s = self.vis.get[Swing](e)
            var d = self.vis.get[Spot](e).pos[0] - x
            var near = strength / (Real(1) + d * d * 0.03)
            s.omega += (near if d >= 0 else -near) * (Real(1.6) if s.kind == 1 else Real(1))
            self.vis.set(e, s)

    def _ghost(mut self, g: Ember, r: Float32, gr: Float32, b: Float32):
        var f = g.pc.feet()
        var look = Look(self.monk_frame(g), 1, r, gr, b, 0.55, True, L_UNDER)
        look.flip = g.facing < 0
        look.fade = True
        var e = self.vis.spawn2(Spot(Vec3(f[0], f[1], 0, 0)), Life(0, 14))
        self.vis.set(e, look)

    def on_event(mut self, ev: Ev, g: Ember) raises:
        self.counts[ev.what.code()] += 1
        match ev.what:
            case .jump():
                self._sound(SND_JUMP, ev.x, ev.y, -4)
                self._fx(FX_DUST, ev.x, ev.y + 0.1, 8, 0, 1)
                self.squash = 0.28
            case .air_jump():
                self._sound(SND_AIR_JUMP, ev.x, ev.y, -3)
                self._fx(FX_SPARK, ev.x, ev.y, 14, 0, -1)
                self._flash(ev.x, ev.y, 4, 0.4, 0.8, 1.0, 1.2, 8, 1.6)
                self.squash = 0.3
            case .land(speed, giant):
                var hard = speed > 19
                self._sound(SND_LAND_HARD if hard else SND_LAND, ev.x, ev.y, Real(0) if hard else Real(-3))
                self._fx(FX_DUST, ev.x - 0.3, ev.y + 0.05, 10 if hard else 5, -1, 0.5)
                self._fx(FX_DUST, ev.x + 0.3, ev.y + 0.05, 10 if hard else 5, 1, 0.5)
                self.squash = Real(-0.3) if hard else Real(-0.16)
                if hard:
                    self.shake.add(0.16)
                    _ = self.rumble.trigger(self.rumble.find("land").value())
                if giant:  # the seraph falls
                    self.shake.add(0.6)
                    self._push(ev.x, 1.4)
                    self._rubble(ev.x, ev.y + 0.3, 14, 0.5, 0.47, 0.6, 9)
                    self._sound(SND_CRACK, ev.x, ev.y, 2)
            case .step():
                self.step_alt += 1
                self._sound(SND_STEP, ev.x, ev.y, -14)
                self._fx(FX_DUST, ev.x, ev.y + 0.05, 2, -Real(g.facing), 0.6)
            case .dash(dir):
                self._sound(SND_DASH, ev.x, ev.y, -5)
                self.after = 5
                self._fx(FX_DUST, ev.x, ev.y - 0.9, 8, -dir, 0.3)
                self.zoom = -0.12
            case .swing(strike):
                self._sound(SND_SWING, ev.x, ev.y, -7)
                var a = attack_def(strike)
                var look = Look(self.art.arc, 0.045 * (a.x1 - a.x0 + 1.4), 0.5, 0.95, 1.0, 0.85, True, L_FX)
                look.flip = g.facing < 0
                look.grow = 0.01
                look.size_y = look.size_x * (Real(0.55) if strike == Strike.sweep else Real(1))
                look.angle = (Real(0.9) if strike == Strike.kick else (Real(-0.5) if strike == Strike.dive else Real(0))) * Real(g.facing)
                var e = self.vis.spawn2(Spot(Vec3(ev.x + Real(g.facing) * 1.1, ev.y + (a.y0 + a.y1) * 0.5 - 1.2, 0.3, 0)), Life(0, 9))
                self.vis.set(e, look)
            case .hit(strike, dmg):
                var heavy = strike.heavy() or dmg >= 2
                self.time.hitstop(attack_def(strike).stop)
                self.shake.add(Float32(0.3) if heavy else Float32(0.16))
                self._sound(SND_HIT_HEAVY if heavy else SND_HIT, ev.x, ev.y, 0)
                self._fx(FX_SPARK, ev.x, ev.y, 26 if heavy else 14, Real(g.facing), 0.35)
                self._flash(ev.x, ev.y, Real(6) if heavy else Real(4), 0.6, 0.9, 1.0, Real(2.4) if heavy else Real(1.5), 7, Real(2.6) if heavy else Real(1.7))
                _ = self.rumble.trigger(self.rumble.find("heavy" if heavy else "hit").value())
                if heavy:
                    self.zoom = -0.3
                    self.lens[0] = max(self.lens[0], 0.6)
            case .kill(foe):
                self.time.hitstop(5)
                self.shake.add(0.34)
                self._sound(SND_KILL, ev.x, ev.y, 1)
                self._fx(FX_ASH, ev.x, ev.y, 60 if foe != FoeKind.seraph else 220, 0, 1)
                self._flash(ev.x, ev.y, 9, 1.0, 0.55, 0.2, 3.0, 12, 3.4)
                var burst = Look(self.art.death[0], Real(1.5) if foe != FoeKind.seraph else Real(4.0), 1, 1, 1, 1, False, L_FX)
                burst.frames = 9
                burst.per = 3
                burst.fade = False
                var e = self.vis.spawn2(Spot(Vec3(ev.x, ev.y, 0.2, 0)), Life(0, 27))
                self.vis.set(e, burst)
                if foe == FoeKind.ghoul:
                    self._rubble(ev.x, ev.y, 7, 0.32, 0.18, 0.2, 7)
                elif foe == FoeKind.wizard:
                    self._rubble(ev.x, ev.y, 7, 0.36, 0.1, 0.4, 7)
                    self._fx(FX_MAGIC, ev.x, ev.y, 40)
                else:
                    self._rubble(ev.x, ev.y, 30, 0.8, 0.8, 0.9, 12)
                    self._push(ev.x, 2.2)
                self._push(ev.x, 0.35)
                self.lens[0] = max(self.lens[0], 0.5)
            case .hurt():
                self.time.hitstop(8)
                self.shake.add(0.6)
                self._sound(SND_HURT, ev.x, ev.y, 2)
                self._fx(FX_FIRE, ev.x, ev.y, 24)
                self.lens[1] = 1.0
                self.lens[0] = 1.0
                _ = self.rumble.trigger(self.rumble.find("hurt").value())
            case .die():
                self.time.slow_motion(1, 4, 90)
                self._sound(SND_DIE, ev.x, ev.y, 3)
                self.shake.add(0.8)
                _ = self.rumble.trigger(self.rumble.find("boom").value())
            case .alert():
                self._sound(SND_GROWL, ev.x, ev.y, -4)
                self._flash(ev.x, ev.y + 0.6, 3, 1.0, 0.3, 0.1, 1.0, 14, 0.9)
            case .lunge():
                self._sound(SND_LUNGE, ev.x, ev.y, -3)
                self._fx(FX_DUST, ev.x, ev.y + 0.05, 8, 0, 1)
            case .cast():
                self._sound(SND_CAST, ev.x, ev.y, -5)
                self._fx(FX_MAGIC, ev.x, ev.y + 0.4, 18)
            case .shoot():
                self._sound(SND_SHOOT, ev.x, ev.y, -6)
                self._flash(ev.x, ev.y, 6, 1.0, 0.5, 0.15, 2.2, 8, 2.0)
            case .shot_end(hostile):
                self._sound(SND_FIZZ, ev.x, ev.y, -8)
                if hostile:
                    self._fx(FX_FIRE, ev.x, ev.y, 16)
                    self._flash(ev.x, ev.y, 5, 1.0, 0.5, 0.15, 1.6, 8, 1.6)
                else:
                    self._fx(FX_SPARK, ev.x, ev.y, 16)
                    self._flash(ev.x, ev.y, 5, 0.4, 0.8, 1.0, 1.6, 8, 1.6)
            case .reflect():
                self.time.hitstop(4)
                self.shake.add(0.25)
                self._sound(SND_REFLECT, ev.x, ev.y, 0)
                self._fx(FX_SPARK, ev.x, ev.y, 30, Real(g.facing), 0.2)
                self._flash(ev.x, ev.y, 8, 0.5, 0.9, 1.0, 3.0, 9, 2.8)
                _ = self.rumble.trigger(self.rumble.find("hit").value())
            case .blink():
                self._sound(SND_BLINK, ev.x, ev.y, -9)
                self._fx(FX_MAGIC, ev.x, ev.y, 34)
                self._flash(ev.x, ev.y, 6, 0.7, 0.2, 1.0, 2.0, 12, 2.4)
            case .ember():
                if self.ticks - self.ember_last > 40:
                    self.ember_run = 0
                self._sound(SND_EMBER + min(self.ember_run, 5), ev.x, ev.y, -8)
                self.ember_run += 1
                self.ember_last = self.ticks
                self._fx(FX_GOLD, ev.x, ev.y, 6)
                _ = self.rumble.trigger(self.rumble.find("tap").value())
            case .clear():
                self._sound(SND_CLEAR, ev.x, ev.y + 2, 0)
                self.time.slow_motion(1, 3, 40)
                self.flare = 1.0
                self.lens[3] = 0.35
                self._sound(SND_DOOR, g.room.exit_x, ev.y, -2)
                self._fx(FX_GOLD, g.room.exit_x, g.room.floor_at(g.room.exit_x) + 1.8, 50)
            case .room():
                self.dress(g.room)
                var f = g.pc.feet()
                self.cam.reset(Float64(f[0]), Float64(f[1]) + 2.5)
                self._sound(SND_DOOR, ev.x, ev.y, -4)
            case .boon():
                self._sound(SND_BOON, ev.x, ev.y, 0)
                self._fx(FX_GOLD, ev.x, ev.y - 1, 70)
                self._flash(ev.x, ev.y - 1, 10, 1.0, 0.8, 0.3, 3.0, 20, 4.0)
                self.lens[3] = 0.25
            case .telegraph(burst):
                self._sound(SND_WAIL, ev.x, ev.y, 0)
                self._flash(ev.x, ev.y, 12, 1.0, Real(0.7) if burst else Real(0.25), 0.2, 3.0, 30, 4.5)
                self.shake.add(0.12)
            case .swoop():
                self._sound(SND_SWOOP, ev.x, ev.y, 0)
                self._fx(FX_FIRE, ev.x, ev.y, 30)
            case .burst():
                self._sound(SND_BURST, ev.x, ev.y, 1)
                self.shake.add(0.4)
                self._fx(FX_FIRE, ev.x, ev.y, 90)
                self._flash(ev.x, ev.y, 16, 1.0, 0.55, 0.2, 4.0, 14, 5.0)
                self._push(ev.x, 0.9)
                _ = self.rumble.trigger(self.rumble.find("heavy").value())
            case .phase():
                self._sound(SND_ROAR, ev.x, ev.y, 3)
                self.time.slow_motion(1, 3, 50)
                self.shake.add(0.7)
                self.crimson = 1.0
                self.lens[3] = 0.5
                self._push(ev.x, 1.8)
                _ = self.rumble.trigger(self.rumble.find("boom").value())
            case .stagger():
                self._sound(SND_STAGGER, ev.x, ev.y, 1)
                self.shake.add(0.4)
                self._fx(FX_SPARK, ev.x, ev.y, 60)
            case .win():
                self._sound(SND_WIN, ev.x, ev.y, 2)
                self.time.slow_motion(1, 4, 120)
                self.lens[3] = 0.9
                self.track = .end
                self.flare = 1.0
            case .heal():
                self._sound(SND_HEAL, ev.x, ev.y, -2)
                self._fx(FX_GOLD, ev.x, ev.y, 30)
                self._flash(ev.x, ev.y, 6, 0.4, 1.0, 0.5, 2.0, 16, 2.4)
            case .dive_land():
                self._sound(SND_CRACK, ev.x, ev.y, 0)
                self.shake.add(0.42)
                self._fx(FX_DUST, ev.x - 0.4, ev.y + 0.05, 16, -1, 0.35)
                self._fx(FX_DUST, ev.x + 0.4, ev.y + 0.05, 16, 1, 0.35)
                self._rubble(ev.x, ev.y + 0.1, 6, 0.5, 0.47, 0.6, 6)
                self._push(ev.x, 0.7)
                self.squash = -0.34
                var ring = Look(self.art.glow, 0.6, 0.6, 0.9, 1.0, 0.7, True, L_UNDER)
                ring.grow = 0.5
                ring.size_y = 0.25
                var e = self.vis.spawn2(Spot(Vec3(ev.x, ev.y + 0.15, 0.1, 0)), Life(0, 12))
                self.vis.set(e, ring)
                _ = self.rumble.trigger(self.rumble.find("heavy").value())
            case .talk():
                self._sound(SND_TALK, ev.x, ev.y, -4)

        # ---- one real tick ----------------------------------------------------------------------------------------------

    def _move(mut self, room: Room):
        for e in self.vis.query2[Spot, Drift]():
            var s = self.vis.get[Spot](e)
            var d = self.vis.get[Drift](e)
            var keep = Real(1) - d.drag * TICK
            d.vel = Vec3(d.vel[0] * keep, (d.vel[1] + d.gravity * TICK) * keep, d.vel[2] * keep, 0)
            s.pos = s.pos + d.vel * TICK
            if d.bounce >= 0:
                var fl = room.floor_at(s.pos[0]) + 0.1
                if s.pos[1] < fl and d.vel[1] < 0:
                    s.pos = Vec3(s.pos[0], fl, s.pos[2], 0)
                    d.vel = Vec3(d.vel[0] * 0.7, -d.vel[1] * d.bounce, d.vel[2] * 0.7, 0)
                    if self.vis.has[Chunk](e):
                        var c = self.vis.get[Chunk](e)
                        c.spin *= 0.6
                        self.vis.set(e, c)
                if s.pos[2] < WALL_Z + 0.2 or s.pos[2] > FRONT_Z - 0.2:
                    d.vel = Vec3(d.vel[0], d.vel[1], -d.vel[2] * 0.5, 0)
            self.vis.set(e, s)
            self.vis.set(e, d)
        for e in self.vis.query1[Chunk]():
            var c = self.vis.get[Chunk](e)
            c.angle += c.spin * TICK
            self.vis.set(e, c)

    def _swing(mut self):
        var k = 0
        for e in self.vis.query2[Spot, Swing]():
            var s = self.vis.get[Swing](e)
            # gravity, a little damping, and a draught that never lets it hang still
            var draught = perlin2(Real(self.ticks) * 0.006, Real(e.id) * 3.7, 5) * (Real(0.9) if s.kind == 1 else Real(0.25))
            s.omega += (-(Real(18) / s.length) * sin(s.angle) + draught) * TICK
            s.omega *= Real(1) - 0.35 * TICK
            s.angle += s.omega * TICK
            s.angle = max(Real(-1.1), min(s.angle, Real(1.1)))
            self.vis.set(e, s)
            var bob = s.anchor + Vec3(sin(s.angle) * s.length, -cos(s.angle) * s.length, 0, 0)
            self.vis.set(e, Spot(bob))
            k += 1

    def _age(mut self) raises:
        for e in self.vis.query1[Life]():
            var l = self.vis.get[Life](e)
            l.age += 1
            if l.age >= l.ttl:
                self.cmd.despawn(e)
            else:
                self.vis.set(e, l)
        for e in self.vis.query1[Look]():
            var lk = self.vis.get[Look](e)
            if lk.grow != 0 or lk.spin != 0:
                lk.size_x += lk.grow
                lk.size_y += lk.grow * (lk.size_y / max(lk.size_x, Real(0.001)))
                lk.angle += lk.spin
                self.vis.set(e, lk)
        for e in self.vis.query1[Glow]():
            var gl = self.vis.get[Glow](e)
            if gl.decay != 1.0:
                gl.power *= gl.decay
                self.vis.set(e, gl)
        self.cmd.apply(self.vis)

    def tick(mut self, g: Ember) raises:
        """One real tick (1 / 60 s), after the rules ran 0 or more of their own (`time.advance`)."""
        self.ticks += 1
        self.shake.step(TICK)
        self.rumble.tick()
        self._move(g.room)
        self._swing()
        self._age()
        if self.after > 0 and self.ticks % 2 == 0:
            self.after -= 1
            self._ghost(g, 0.3, 0.9, 1.0)
        # flames follow what carries them: the chandeliers swing
        var ti = len(g.room.torches)
        for e in self.vis.query3[Spot, Swing, Glow]():
            if ti < len(self.torch_fx):
                var p = self.vis.get[Spot](e).pos
                self.parts.emitters[self.torch_fx[ti]].origin = [Float64(p[0]), Float64(p[1] + 0.25), Float64(p[2])]
            ti += 1
        var f = g.pc.feet()
        self.cam.step(Float64(f[0]), Float64(f[1]) + 2.5, Float64(g.pc.vel[0]), 0.0)
        self.parts.step(Float64(TICK), self.cam.view_x(0.0), self.cam.view_y(0.0), Float64(self.cam_dist()))
        self.zoom *= 0.86
        self.squash *= 0.8
        self.fade = max(Real(0), self.fade - 0.035)
        self.flare *= 0.985
        for i in range(4):
            self.lens[i] = self.lens[i] * 0.9
        if g.phase == Phase.dead:
            self.lens[2] = min(Float32(1), self.lens[2] / 0.9 + 0.02)
        if g.hp == 1 and g.phase == Phase.play:
            self.lens[1] = max(self.lens[1], Float32(0.25) + 0.1 * Float32(sin(Real(self.ticks) * 0.12)))

    # ---- what the host draws ----------------------------------------------------------------------------------------

    def lens_out(self, g: Ember) -> SIMD[DType.float32, 4]:
        """`lens` for the host's last stage. Its w is the white flash, or below 0 the darkening: the fade when a room
        starts and the dimming behind the end screens (up to 0.6 over 90 ticks)."""
        var out = self.lens
        var dim = Float32(self.fade)
        if g.phase == Phase.dead or g.phase == Phase.won:
            dim = max(dim, Float32(0.6) * min(Float32(1), Float32(g.phase_t) / 90))
        if dim > 0.01 and dim > out[3]:
            out[3] = -dim
        return out

    def half_height(self) -> Float64:
        return HALF_H + self.zoom

    def cam_dist(self) -> Real:
        return Real(self.half_height()) / tan(FOV * 0.5)

    def camera(self) -> CameraPose:
        var amp = 1.6
        var x = self.cam.view_x(Float64(self.shake.offset_x(Float32(amp))))
        var y = self.cam.view_y(Float64(self.shake.offset_y(Float32(amp))))
        var roll = self.shake.roll(1.0, 0.02)
        return CameraPose(Vec3(Real(x), Real(y), self.cam_dist(), 0), _zrot(Real(roll)), FOV, Real(self.aspect), 0.5, 120.0)

    def view_xy(self) -> Tuple[Float64, Float64]:
        var c = self.camera()
        return (Float64(c.position[0]), Float64(c.position[1]))

    def layers(self) -> DrawLayers:
        var l = DrawLayers()
        _ = l.add("under")
        var world = l.add("world")
        l.set_lit(world, True)
        _ = l.add("fx")
        _ = l.add("fore", parallax_x=1.35, parallax_y=1.1)
        return l^

    def lights(self) -> List[StageLight]:
        """Every light this frame: the room's (flickering), the flashes, a light on every fireball."""
        var out = List[StageLight]()
        var red = self.crimson
        for e in self.vis.query2[Spot, Glow]():
            var gl = self.vis.get[Glow](e)
            var n = perlin2(Real(self.ticks) * 0.09, Real(gl.phase) * 0.37, 3)
            var n2 = perlin2(Real(self.ticks) * 0.31, Real(gl.phase) * 0.11, 9)
            var power = gl.power * (Real(1) + gl.flicker * (n * 0.7 + n2 * 0.5)) * (Real(1) + self.flare * 0.9)
            var col = Vec3(gl.r, gl.g * (Real(1) - 0.6 * red), gl.b * (Real(1) - 0.75 * red), 0)
            out.append(StageLight(self.vis.get[Spot](e).pos, gl.radius, col, power, gl.shadow))
        return out^

    def shot_lights(self, g: Ember) -> List[StageLight]:
        var out = List[StageLight]()
        for e in g.shots():
            var p = g.ents.get[Place](e).pos
            var mine = not g.ents.get[Shot](e).hostile
            out.append(StageLight(Vec3(p[0], p[1], 0.3, 0), 5.5, Vec3(0.4, 0.8, 1.0, 0) if mine else Vec3(1.0, 0.5, 0.15, 0), 1.8, False))
        return out^

    def items(self, g: Ember) -> List[DrawItem]:
        """The 3D things this frame: the room, what hangs and swings in it, the rubble, and a dark box inside every
        character so the lights throw its shadow."""
        var out = List[DrawItem]()
        for it in self.statics:
            out.append(it.copy())
        var iron = Vec3(0.1, 0.09, 0.08, 0)
        for e in self.vis.query2[Spot, Swing]():
            var s = self.vis.get[Swing](e)
            var q = _zrot(s.angle)
            var bob = self.vis.get[Spot](e).pos
            var mid = (s.anchor + bob) * 0.5
            if s.kind == 0:
                out.append(DrawItem(0, mid, 0.0, 0.0, Float64(q.z), Float64(q.w), Vec3(0.04, s.length * 0.5, 0.04, 0), iron, -1, -1, MAT_PBR, 0, 0.5, 1.0))
                out.append(DrawItem(0, bob, 0.0, 0.0, Float64(q.z), Float64(q.w), Vec3(0.95, 0.07, 0.95, 0), iron, -1, -1, MAT_PBR, 0, 0.4, 1.0))
                out.append(DrawItem(0, bob + Vec3(0, 0.16, 0, 0), 0.0, 0.0, Float64(q.z), Float64(q.w), Vec3(0.5, 0.1, 0.5, 0), Vec3(0.85, 0.8, 0.7, 0), -1, -1, MAT_COLOR, 0))
            else:
                # three lengths of cloth, each lagging the one above
                var top = s.anchor
                for j in range(3):
                    var a = s.angle * (Real(0.5) + 0.5 * Real(j)) + perlin2(Real(self.ticks) * 0.02 + Real(j), Real(e.id), 2) * 0.08
                    var qj = _zrot(a)
                    var seg = s.length / 3
                    var end = top + Vec3(sin(a) * seg, -cos(a) * seg, 0, 0)
                    var red = Vec3(0.5 - 0.06 * Real(j), 0.06, 0.09, 0)
                    out.append(DrawItem(0, (top + end) * 0.5, 0.0, 0.0, Float64(qj.z), Float64(qj.w), Vec3(0.8, seg * 0.5, 0.03, 0), red, -1, -1, MAT_COLOR, 0))
                    top = end
        for e in self.vis.query2[Spot, Chunk]():
            var c = self.vis.get[Chunk](e)
            var q = Quat(sin(c.angle * 0.5) * 0.577, sin(c.angle * 0.5) * 0.577, sin(c.angle * 0.5) * 0.577, cos(c.angle * 0.5))
            out.append(DrawItem(0, self.vis.get[Spot](e).pos, Float64(q.x), Float64(q.y), Float64(q.z), Float64(q.w), Vec3(c.half, c.half, c.half, 0), Vec3(c.r, c.g, c.b, 0), -1, -1, MAT_COLOR, 0))
        # shadow bodies
        var black = Vec3(0.03, 0.03, 0.04, 0)
        if g.state != PlayerState.dead:
            var f = g.pc.feet()
            out.append(_box(f[0] - 0.16, f[0] + 0.16, f[1] + 0.05, f[1] + 1.7, -0.12, 0.12, black, MAT_COLOR, 0))
        for e in g.foes():
            var kind = g.ents.get[Foe](e).kind
            var p = g.ents.get[Place](e).pos
            if kind == FoeKind.seraph:
                out.append(_box(p[0] - 0.5, p[0] + 0.5, p[1] - 1.2, p[1] + 1.0, -0.15, 0.15, black, MAT_COLOR, 0))
            else:
                out.append(_box(p[0] - 0.16, p[0] + 0.16, p[1] + 0.05, p[1] + 1.6, -0.12, 0.12, black, MAT_COLOR, 0))
        # the door's light when it is open
        if g.door_open:
            var dx = g.room.exit_x
            var dfl = g.room.floor_at(dx)
            out.append(_box(dx - 1.0, dx + 1.0, dfl, dfl + 3.5, -1.6, -1.55, Vec3(2.2, 1.5, 0.6, 0), MAT_SKY, 0))
        return out^

    def monk_frame(self, g: Ember) -> Int:
        var s = g.state
        if s == PlayerState.attack:
            if g.attack == Strike.palm:
                return self.art.punch[min(g.state_t * 6 // 20, 5)]
            if g.attack == Strike.sweep:
                return self.art.sweep[min(g.state_t * 5 // 22, 4)]
            if g.attack == Strike.kick:
                return self.art.kick[min(g.state_t * 5 // 30, 4)]
            return self.art.dive[(g.ticks // 4) % 2]
        if s == PlayerState.dash:
            return self.art.walk[(g.state_t // 2) % 6]
        if s == PlayerState.hurt:
            return self.art.hurt[0 if g.state_t < 8 else 1]
        if s == PlayerState.land:
            return self.art.crouch[min(g.state_t // 4, 1)]
        if s == PlayerState.dead:
            return self.art.hurt[1]
        if not g.pc.on_ground:
            if g.pc.vel[1] > 0:
                return self.art.jump[0 if g.pc.vel[1] > 7 else 1]
            return self.art.fall[(g.ticks // 6) % 2]
        if abs(g.pc.vel[0]) > 1.0:
            return self.art.walk[(g.walk_t // 4) % 6]
        return self.art.idle[(g.ticks // 9) % 4]

    def _put(self, mut out: List[Sprite], x: Real, y: Real, layer: Int, frame: Int, order: Int = 0) -> Int:
        out.append(Sprite(len(out), Float64(x), Float64(y), layer, 0, frame, order))
        return len(out) - 1

    def _glow(self, mut out: List[Sprite], x: Real, y: Real, size: Real, r: Float32, g: Float32, b: Float32, a: Float32, layer: Int = L_FX):
        var i = self._put(out, x, y, layer, self.art.glow)
        out[i].scale_x = Float64(size * 20 / 64)
        out[i].scale_y = Float64(size * 20 / 64)
        out[i].r = r
        out[i].g = g
        out[i].b = b
        out[i].a = a
        out[i].blend = Blend.add

    def sprites(self, g: Ember) raises -> List[Sprite]:
        var out = List[Sprite]()
        var t = g.ticks
        # the keeper: a pale shade at the altar
        if g.room.keeper_x >= 0:
            var kx = g.room.keeper_x
            var ky = g.room.floor_at(kx) + 0.2 * sin(Real(self.ticks) * 0.04)
            self._glow(out, kx, ky + 1.3, 5.0, 0.3, 0.7, 1.0, 0.5, L_UNDER)
            var i = self._put(out, kx, ky + 0.1, L_FX, self.art.wizard_idle[(self.ticks // 9) % 5])
            out[i].r = 0.6
            out[i].g = 0.95
            out[i].b = 1.3
            out[i].a = 0.8
            out[i].flip_x = g.pc.pos[0] > kx
        # embers on the floor
        for e in g.bits():
            var b = g.ents.get[Bit](e)
            var p = g.w.position(b.body)
            var pulse = Float32(0.75 + 0.25 * sin(Real(t + e.id * 13) * 0.2))
            self._glow(out, p[0], p[1], 1.3, 1.0, 0.5, 0.12, 0.8 * pulse)
            self._glow(out, p[0], p[1], 0.42, 1.0, 0.95, 0.7, 1.0)
        # enemies
        for e in g.foes():
            var f = g.ents.get[Foe](e)
            var p = g.ents.get[Place](e).pos
            var hl = g.ents.get[Health](e)
            var frame: Int
            var flip = f.facing > 0  # the pack's enemies look left
            var a = Float32(1)
            var sx = Float64(1)
            var red = Float32(0)
            if f.kind == FoeKind.ghoul:
                var rate = 3 if f.state == G_LUNGE else 6
                frame = self.art.ghoul[(t // rate) % 8]
                if f.state == G_WINDUP:
                    frame = self.art.ghoul[0]
                    red = Float32(f.t) / 16
                self._glow(out, p[0] - Real(f.facing) * 0.2, p[1] + 1.7, 2.6, 1.0, 0.45, 0.1, 0.55, L_UNDER)
            elif f.kind == FoeKind.wizard:
                frame = self.art.wizard_idle[(t // 8) % 5]
                if f.state == W_CAST:
                    frame = self.art.wizard_fire[min(f.t * 10 // 48, 9)]
                    self._glow(out, p[0] + Real(f.facing) * 0.9, p[1] + 1.5, 1.0 + Real(f.t) * 0.05, 1.0, 0.5, 0.15, 0.8)
                elif f.state == W_OUT:
                    a = max(Float32(0), 1 - Float32(f.t) / 12)
                    sx = Float64(a)
                elif f.state == W_IN:
                    a = min(Float32(1), Float32(f.t) / 14)
                    sx = Float64(a)
            else:
                frame = self.art.angel_idle[(t // 6) % 8]
                if f.state == S_SWOOP_WIND or f.state == S_BURST_WIND:
                    frame = self.art.angel_attack[0]
                    red = Float32(f.t) / 40
                elif f.state == S_SWOOP or f.state == S_BURST:
                    frame = self.art.angel_attack[1 + (t // 4) % 2]
                self._glow(out, p[0], p[1], 9.0, 1.0, 0.85 - 0.5 * Float32(self.crimson), 0.7 - 0.6 * Float32(self.crimson), 0.35, L_UNDER)
                if f.state == S_STAGGER:
                    a = 0.8
            var i = self._put(out, p[0], p[1], L_WORLD, frame, 1)
            out[i].flip_x = flip
            out[i].a = a
            out[i].scale_x = sx
            out[i].g = 1 - 0.6 * min(red, Float32(1))
            out[i].b = 1 - 0.6 * min(red, Float32(1))
            if f.kind == FoeKind.seraph and f.state == S_STAGGER:
                out[i].angle = 1.2
                out[i].r = 0.7
                out[i].g = 0.7
                out[i].b = 0.8
            if hl.flash > 0:
                # the hit flash: the same frame twice more, added
                for _ in range(2):
                    var j = self._put(out, p[0], p[1], L_FX, frame)
                    out[j].flip_x = flip
                    out[j].blend = Blend.add
                    out[j].a = Float32(hl.flash) / 8
        # fireballs and bolts
        for e in g.shots():
            var pl = g.ents.get[Place](e)
            var mine = not g.ents.get[Shot](e).hostile
            if mine:
                self._glow(out, pl.pos[0], pl.pos[1], 2.4, 0.3, 0.8, 1.0, 0.9)
                self._glow(out, pl.pos[0], pl.pos[1], 0.9, 0.9, 1.0, 1.0, 1.0)
            else:
                self._glow(out, pl.pos[0], pl.pos[1], 2.6, 1.0, 0.45, 0.1, 0.8)
                var i = self._put(out, pl.pos[0], pl.pos[1], L_FX, self.art.fireball[(t // 4) % 3])
                out[i].angle = Float64(atan2(pl.vel[1], pl.vel[0])) + 3.14159
        # the stage's own sprites
        for e in self.vis.query2[Spot, Look]():
            var lk = self.vis.get[Look](e)
            var p = self.vis.get[Spot](e).pos
            var frame = lk.frame
            var alpha = lk.a
            if self.vis.has[Life](e):
                var l = self.vis.get[Life](e)
                if lk.per > 0:
                    frame = lk.frame + min(l.age // lk.per, lk.frames - 1)
                if lk.fade:
                    alpha = lk.a * (1 - Float32(l.age) / Float32(max(l.ttl, 1)))
            var i = self._put(out, p[0], p[1], lk.layer, frame)
            var unit = Float64(1)
            if lk.frame == self.art.glow:
                unit = 20.0 / 64.0
            out[i].scale_x = Float64(lk.size_x) * unit
            out[i].scale_y = Float64(lk.size_y) * unit
            out[i].angle = Float64(lk.angle)
            out[i].flip_x = lk.flip
            out[i].r = lk.r
            out[i].g = lk.g
            out[i].b = lk.b
            out[i].a = alpha
            if lk.add:
                out[i].blend = Blend.add
        # the monk
        if not (g.invuln > 0 and g.state != PlayerState.hurt and (self.ticks // 3) % 2 == 0):
            var f = g.pc.feet()
            var i = self._put(out, f[0], f[1], L_WORLD, self.monk_frame(g), 2)
            out[i].flip_x = g.facing < 0
            var sq = Float64(self.squash)
            out[i].scale_x = 1.0 - sq * 0.6
            out[i].scale_y = 1.0 + sq
            if g.state == PlayerState.dash:
                out[i].scale_x = 1.3
                out[i].scale_y = 0.86
            if g.state == PlayerState.dead:
                out[i].angle = 1.4 * Float64(g.facing)
                out[i].a = max(Float32(0.3), 1 - Float32(g.phase_t) / 120)
            if g.state == PlayerState.attack:
                self._glow(out, f[0] + Real(g.facing) * 1.4, f[1] + 1.3, 3.2, 0.3, 0.8, 1.0, 0.35, L_UNDER)
        # moonlight through each window: three soft beams drawn additively behind the characters, each breathing at its
        # own rate. The wall is 7 m behind the plane, so a window appears nearer the view's centre by D / (D + 7).
        var vc = self.view_xy()
        var dk = Float64(self.cam_dist()) / (Float64(self.cam_dist()) - Float64(WALL_Z))
        var wn = 0
        for wv in g.room.windows:
            var bx = vc[0] + (Float64(wv[0]) - vc[0]) * dk
            var by = vc[1] + (Float64(wv[1]) + 0.4 - vc[1]) * dk
            for j in range(3):
                var ph = Float64(self.ticks) * (0.011 + 0.004 * Float64(j)) + Float64(wn) * 1.7 + Float64(j) * 2.1
                var i = self._put(out, Real(bx + 1.3 + 0.5 * Float64(j - 1)), Real(by - 3.4), L_UNDER, self.art.glow)
                out[i].scale_x = (1.9 + 0.5 * Float64(j)) * 20.0 / 64.0
                out[i].scale_y = 10.5 * 20.0 / 64.0
                out[i].angle = 0.36 + 0.05 * Float64(j - 1)
                out[i].r = 0.42
                out[i].g = 0.58
                out[i].b = 1.0
                out[i].a = Float32(0.24 + 0.08 * sin(ph))
                out[i].blend = Blend.add
            wn += 1
        # columns between the camera and the stage, dark against the light. The pack's column is 114 x 190 px: 7.1 x
        # 11.9 m at 1.25 (its shaft hides 1.9 m of the stage; the pivot is the frame's centre). The view is 14.4 m tall
        # and the camera rises with the player, so a plinth below and the vault's mass above continue it out of view.
        var cx = Real(6)
        var low = Real(g.room.height)
        for fy in g.room.floor:
            low = min(low, Real(fy))
        while cx < Real(g.room.width):
            var base = (low - 0.6) * 1.1
            var i = self._put(out, cx * 1.35, base + 5.94, L_FORE, self.art.column)
            out[i].scale_x = 1.25
            out[i].scale_y = 1.25
            out[i].r = 0.3
            out[i].g = 0.26
            out[i].b = 0.4
            var p = self._put(out, cx * 1.35, base - 6.0, L_FORE, self.art.white)  # 3.6 x 12 m, a 4 px frame
            out[p].scale_x = 3.6 * 20.0 / 4.0
            out[p].scale_y = 12.0 * 20.0 / 4.0
            var v = self._put(out, cx * 1.35, base + 11.8 + 7.0, L_FORE, self.art.white)  # 7.1 x 14 m
            out[v].scale_x = 7.1 * 20.0 / 4.0
            out[v].scale_y = 14.0 * 20.0 / 4.0
            for k in [p, v]:
                out[k].r = 0.045
                out[k].g = 0.035
                out[k].b = 0.09
            cx += 19
        return out^

    def lights2d(self, g: Ember) -> Lights2D:
        """The same lights for the lit sprite layer: a character near a torch is warm on that side."""
        var l = Lights2D()
        var red = Float32(self.crimson)
        l.set_ambient(0.42 + 0.2 * red, 0.4 - 0.1 * red, 0.52 - 0.2 * red)
        var all = self.lights()
        for s in self.shot_lights(g):
            all.append(s)
        var vx = Real(self.cam.view_x(0.0))
        for s in all:
            if abs(s.pos[0] - vx) > 24 or len(l.lights) >= 60:
                continue
            # a light behind the plane reaches it weaker
            var depth = Real(1) / (Real(1) + abs(s.pos[2]) * 0.18)
            l.lights.append(Light2D(Float64(s.pos[0]), Float64(s.pos[1]), Float64(s.radius), Float32(s.color[0]), Float32(s.color[1]), Float32(s.color[2]), Float32(s.power * depth * 0.55)))
        l.enabled = True
        return l^

    def take_sounds(mut self) -> List[Snd]:
        var out = List[Snd]()
        swap(out, self.sounds)
        return out^

    def hash(self) -> UInt64:
        """What the stage holds, for the native and wasm64 comparison: counts and the particles' state."""
        var h = UInt64(14695981039346656037)
        for v in [self.ticks, self.vis.entity_count(), len(self.statics), self.track.code(), self.parts.live_total, Int(self.shake.trauma * 1000)]:
            h = (h ^ UInt64(v)) * 0x100000001B3
        for c in self.counts:
            h = (h ^ UInt64(c)) * 0x100000001B3
        return h ^ self.parts.state_hash()

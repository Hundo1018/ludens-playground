"""Hop: a side-scrolling platformer, the platformer acceptance game of ludens-playground #125.

Started from the prompt "做一款平台跳躍：土狼時間、二段跳、跳躍緩衝、落地時畫面震動和停頓", which the prompt hook routed to
the external skills gamedev/platformer and gamedev/game-feel (ludens-engine `docs/external-skills.toml`). Where each
thing the skills ask for went:

  * coyote time, jump buffer, variable jump height, double jump: ludens-core `gameplay.movement` (`Mover`,
    `MoveConfig`: `coyote_ticks`, `buffer_ticks`, `jump_cut`, `max_jumps = 2`), counted in ticks.
  * a fixed physics tick with input latched per tick: `TICK` steps of 1/60 s; a jump pressed in a frame is held for
    that frame's first tick (`Hop.step`).
  * feel targets from jump height and time to apex: `JUMP_SPEED` and `GRAVITY` give 1.28 m and 0.51 s per jump.
  * landing shake from decaying trauma: ludens-engine `game.camera_shake.CameraShake`; a hard landing also freezes
    the player for `LAND_FREEZE` ticks with ludens-core `gameplay.combat.HitStop`.
  * level sized to measured reach: `tests/hop_native.mojo` records the farthest single and double jump and checks
    every gap in `LEVEL` against them.

Gaps the skills hit: no 2D physics or plane constraint (ludens-core #173), so the 3D capsule's z is put back to 0
after each tick; no one-way platforms (#173); no wall jump (ludens-core #175); sprites came with ludens-engine
#191: the games page draws hop/art.mojo.
"""

from diag.bytes import FNV_OFFSET, fold
from geometry.vec import Real, Vec3
from physics.rigid6 import QuatBody6, Inertia3
from physics.solver6 import ContactScene6
from physics.fields import WaterVolume
from gameplay.character import CharacterController
from gameplay.movement import Mover, MoveConfig, MoveModel
from gameplay.combat import HitStop
from game.camera_shake import CameraShake

comptime TICK: Real = 1.0 / 60.0
comptime GRAVITY = Vec3(0, -9.8, 0, 0)
comptime RUN: Real = 4.0
comptime JUMP_SPEED: Real = 5.0
comptime HARD_LANDING: Real = 6.0  # m/s downward at touchdown that shakes and freezes
comptime LAND_FREEZE = 4
comptime GOAL_X: Real = 40.0
comptime FALL_Y: Real = -6.0
# A capsule rising while it pushes into a wall stops rising (the sweep starts inside the controller's skin and hits the
# wall it slides along): measured 1.55 m against 2.22 m for the same jump. Hop drops the push on the tick after one that
# did not move and steps the player back 1.5 skins. ludens-core #185.
comptime WALL_STALL = True


struct Platform(Copyable, ImplicitlyCopyable, Movable):
    var x0: Real
    var x1: Real
    var top: Real

    def __init__(out self, x0: Real, x1: Real, top: Real):
        self.x0 = x0
        self.x1 = x1
        self.top = top


def level() -> List[Platform]:
    """Left to right: a 2.5 m gap (one jump), a 1 m step up, a 6.2 m gap down 1 m (needs the double jump), a 2 m wall
    (needs the double jump to climb), the goal platform."""
    var out = List[Platform]()
    out.append(Platform(-2.0, 8.0, 0.0))
    out.append(Platform(10.5, 16.0, 1.0))
    out.append(Platform(22.2, 28.0, 0.0))
    out.append(Platform(28.0, 44.0, 2.0))
    return out^


struct Hop(Movable):
    var sc: ContactScene6[QuatBody6]
    var mover: Mover
    var platforms: List[Platform]
    var shake: CameraShake
    var stop: HitStop
    var ticks: Int
    var landings: Int
    var hard_landings: Int
    var falls: Int
    var won_tick: Int
    var was_ground: Bool
    var last_vy: Real
    var held: Bool
    var blocked: Bool  # the last tick pushed into a wall without moving
    var wall_x: Real  # where the player was stepped back to (WALL_STALL)

    def __init__(out self) raises:
        self.sc = ContactScene6[QuatBody6]()
        self.platforms = level()
        for p in self.platforms:
            var hx = (p.x1 - p.x0) * 0.5
            # a solid column down to y = -4, so a step up is a wall and nothing is hit from below
            var hy = (p.top + 4.0) * 0.5
            _ = self.sc.add(QuatBody6.at_rest(Vec3(p.x0 + hx, p.top - hy, 0, 0), Inertia3.box(1, hx, hy, 2)),
                            Vec3(hx, hy, 2, 0), True)
        var cfg = MoveConfig.default()
        cfg.model = MoveModel.accel
        cfg.max_jumps = 2
        cfg.jump_speed = JUMP_SPEED
        self.mover = Mover(CharacterController(Vec3(0, 0.92, 0, 0)), cfg)
        self.shake = CameraShake(7)
        self.stop = HitStop(1)
        self.ticks = 0
        self.landings = 0
        self.hard_landings = 0
        self.falls = 0
        self.won_tick = -1
        self.was_ground = False
        self.last_vy = 0
        self.held = False
        self.blocked = False
        self.wall_x = -1e9

    def __init__(out self, *, deinit move: Self):
        self.sc = move.sc^
        self.mover = move.mover^
        self.platforms = move.platforms^
        self.shake = move.shake^
        self.stop = move.stop^
        self.ticks = move.ticks
        self.landings = move.landings
        self.hard_landings = move.hard_landings
        self.falls = move.falls
        self.won_tick = move.won_tick
        self.was_ground = move.was_ground
        self.last_vy = move.last_vy
        self.held = move.held
        self.blocked = move.blocked
        self.wall_x = move.wall_x

    def tick(mut self, run: Real, jump_pressed: Bool, jump_held: Bool):
        """One fixed tick. `run` is -1 .. 1 along x."""
        self.ticks += 1
        self.shake.step(Float32(TICK))
        var frozen = self.stop.scale(0) == 0
        self.stop.tick()
        if frozen:
            return
        var none = List[WaterVolume]()
        var wish = run * RUN
        if WALL_STALL and self.blocked and not self.mover.cc.on_ground and self.mover.cc.velocity[1] > 0:
            # stop pushing and step a skin and a half back from the wall, so the upward sweep does not start touching it
            wish = 0
            self.mover.vel = Vec3(0, 0, 0, 0)  # the model velocity would keep pushing into the wall
            var p = self.mover.cc.position
            var back = Real(1.5) * self.mover.cc.cfg.skin * (Real(-1) if run > 0 else Real(1))
            if abs(p[0] - self.wall_x) > Real(0.5) * self.mover.cc.cfg.skin:
                self.mover.cc.position = Vec3(p[0] + back, p[1], 0, 0)
                self.wall_x = self.mover.cc.position[0]
        var x_before = self.mover.cc.position[0]
        self.mover.update(self.sc, Vec3(wish, 0, 0, 0), jump_pressed, jump_held, TICK, GRAVITY, none)
        self.blocked = run != 0 and abs(self.mover.cc.position[0] - x_before) < 1e-4
        if not self.blocked:
            self.wall_x = -1e9
        self.mover.cc.position = Vec3(self.mover.cc.position[0], self.mover.cc.position[1], 0, 0)  # gap #173
        var ground = self.mover.cc.on_ground
        if ground and not self.was_ground:
            self.landings += 1
            if -self.last_vy >= HARD_LANDING:
                self.hard_landings += 1
                self.shake.add(Float32(min(-self.last_vy / 12.0, 1.0)))
                self.stop.freeze(0, LAND_FREEZE)
        self.was_ground = ground
        self.last_vy = self.mover.cc.velocity[1]
        if self.won_tick < 0 and self.mover.cc.position[0] >= GOAL_X - 0.5 and ground:
            self.won_tick = self.ticks
        if self.mover.cc.position[1] < FALL_Y:
            self.falls += 1
            self.mover.cc.position = Vec3(0, 0.92, 0, 0)
            self.mover.cc.velocity = Vec3(0, 0, 0, 0)
            self.mover.vel = Vec3(0, 0, 0, 0)

    def x(self) -> Real:
        return self.mover.cc.position[0]

    def y(self) -> Real:
        return self.mover.cc.position[1]

    def bot(mut self) -> Tuple[Real, Bool, Bool]:
        """The test player: run right; jump at the edge of a platform or the foot of a wall, jump again at the top of
        the first jump when the next landing is out of reach. Returns (run, pressed, held)."""
        var x = self.x()
        var g = self.mover.cc.on_ground
        var press = False
        var here = -1
        for i in range(len(self.platforms)):
            if x >= self.platforms[i].x0 and x < self.platforms[i].x1:
                here = i
        if g and here >= 0 and here + 1 < len(self.platforms):
            var nxt = self.platforms[here + 1]
            var edge = self.platforms[here].x1
            if (nxt.x0 > edge and x > edge - 0.45) or (nxt.top > self.platforms[here].top + 0.3 and x > edge - 1.2):
                press = True
        if not g and self.mover.jumps == 1 and self.mover.cc.velocity[1] < 0.5:
            # second jump when the first one will not reach the next platform: its top is too high, or it is far
            for i in range(len(self.platforms)):
                var p = self.platforms[i]
                if p.x0 > x:
                    if p.top > self.y() - 0.9 or p.x0 - x > 2.0:
                        press = True
                    break
        var held = press or (self.held and self.mover.cc.velocity[1] > 0)
        self.held = held
        return (Real(1.0), press, held)

    def hash(self) -> UInt64:
        var h = FNV_OFFSET
        var p = self.mover.cc.position
        for v in [Int(p[0] * 1000), Int(p[1] * 1000), self.ticks, self.landings, self.hard_landings, self.falls,
                  self.won_tick, Int(self.shake.trauma * 1000)]:
            h = fold(h, UInt64(v))
        return h

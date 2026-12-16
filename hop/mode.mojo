"""Hop as a `GameMode`: the platformer in hop/hop.mojo on the engine's game seam, seen from the side.

Left and right run, Space jumps (twice in the air), R restarts. Wall time is cut into fixed 1/60 s ticks; a jump
pressed in a frame goes to that frame's first tick. `Intent` carries the press but not the release, so the jump counts
as held for `HOLD_TICKS` ticks (a short hop needs `step_input` and the action map; not done here). The camera follows
the player with the landing shake applied."""
from hop.hop import Hop, TICK, GOAL_X
from game.draw_item import DrawItem
from game.intent import Intent
from hop.art import HopArt, setup as art_setup, draw as art_draw
from game.scene2d import Scene2D
from game.sprite_atlas import SpriteAtlas
from game.mode import GameMode
from geometry.quat import Quat
from geometry.vec import Real, Vec3
from procedural.camera_math import CameraPose
from ui.draw import Color, DrawList
from ui.geom import Rect


def _num(v: Float64) -> String:
    """A number for `state()`: `String(Float64)`, so equal states give equal text (ludens-engine docs/automation.md)."""
    return String(v)


def _vec(v: Vec3) -> String:
    return "[" + _num(Float64(v[0])) + "," + _num(Float64(v[1])) + "," + _num(Float64(v[2])) + "]"

comptime HOLD_TICKS = 12

comptime TICK_S: Float64 = 1.0 / 60.0  # TICK in Float64: wall time is Float64, Real is Float32


struct HopMode(GameMode):
    var art: Optional[HopArt]  # bound by the page host once the atlas is loaded (bind_art)
    var atlas: Optional[SpriteAtlas]  # the atlas bind_art got, for GameMode.sprite_atlases
    var frames: Int  # frames stepped, for display-only animation
    var game: Hop
    var acc: Float64
    var since_press: Int

    def __init__(out self) raises:
        self.art = None
        self.atlas = None
        self.frames = 0
        self.game = Hop()
        self.acc = 0
        self.since_press = 1000

    @staticmethod
    def create() raises -> Self:
        return Self()

    def __init__(out self, *, deinit move: Self):
        self.art = move.art^
        self.atlas = move.atlas^
        self.frames = move.frames
        self.game = move.game^
        self.acc = move.acc
        self.since_press = move.since_press

    def step(mut self, intent: Intent, frame_dt: Float64) raises:
        self.frames += 1
        if intent.restart:
            self.game = Hop()
            return
        self.acc += frame_dt
        var first = True
        var run = Real(intent.right)
        while self.acc >= TICK_S - 1e-9:  # a frame of exactly one tick runs one tick
            self.acc -= TICK_S
            var press = first and intent.jump
            if press:
                self.since_press = 0
            self.game.tick(run, press, self.since_press < HOLD_TICKS)
            self.since_press += 1
            first = False

    def scene(mut self) raises -> List[DrawItem]:
        var out = List[DrawItem]()
        for p in self.game.platforms:
            var hx = (p.x1 - p.x0) * 0.5
            out.append(DrawItem(0, Vec3(p.x0 + hx, p.top - 0.5, 0, 0), 0, 0, 0, 1, Vec3(hx, 0.5, 1.5, 0),
                                Vec3(0.3, 0.55, 0.35, 0)))
        out.append(DrawItem(0, Vec3(GOAL_X, 3.0, 0, 0), 0, 0, 0, 1, Vec3(0.1, 1.0, 0.1, 0), Vec3(0.95, 0.85, 0.2, 0)))
        var c = self.game.mover.cc.position
        out.append(DrawItem(1, c, 0, 0, 0, 1, Vec3(0.4, 0.4, 0.4, 0), Vec3(0.2, 0.6, 1.0, 0)))
        return out^

    def camera(self) -> CameraPose:
        var c = self.game.mover.cc.position
        var pose = CameraPose(Vec3(c[0], c[1] + 1.5, 14.0, 0), Quat.identity(), 0.9, 1.78, 0.1, 200.0)
        return self.game.shake.apply(pose, 1.0)

    def cues(mut self) -> List[Int]:
        return List[Int]()

    def sounds(self, rate: Int) -> List[List[Float32]]:
        return List[List[Float32]]()

    def hud(self, width: Float32, height: Float32, frame_ms: Float32) raises -> DrawList:
        var dl = DrawList()
        var t = String("Landings ") + String(self.game.landings) + "  Falls " + String(self.game.falls)
        if self.game.won_tick >= 0:
            t += "  Goal!"
        dl.fill(Rect(8, 8, 300, 32), Color(0.05, 0.06, 0.1, 0.9))
        dl.text(Rect(16, 14, 284, 20), t, Color(1.0, 1.0, 1.0, 1.0), 18)
        return dl^

    def bind_art(mut self, atlas: SpriteAtlas) raises:
        """Look up the frames this game draws in its atlas (hop/art.mojo); fails if one is missing."""
        self.atlas = atlas.copy()
        self.art = HopArt(atlas)

    def setup2d(self, mut f: Scene2D):
        art_setup(f)

    def draw2d(mut self, mut f: Scene2D) raises:
        """The game as sprites and 2D lights (hop/art.mojo); nothing before bind_art."""
        if self.art:
            art_draw(self.game, self.art.value(), f)

    def sprite_atlases(self) raises -> List[SpriteAtlas]:
        """GameMode hook (ludens-engine #191): the atlas given to bind_art; none before it."""
        var out = List[SpriteAtlas]()
        if self.atlas:
            out.append(self.atlas.value().copy())
        return out^

    def scene2d(mut self, mut s: Scene2D) raises:
        """GameMode hook (ludens-engine #191): layers, lights and camera settings, then this frame's sprites."""
        self.setup2d(s)
        self.draw2d(s)

    def hash(self) -> UInt64:
        return self.game.hash()

    def state(self) -> String:
        """The run as JSON (ludens-engine #115): ticks, the player's position and velocity, grounded, landings (hard
        ones too), falls, the tick the goal was reached (-1 before), the hash."""
        ref cc = self.game.mover.cc
        return (
            '{"ticks":' + String(self.game.ticks) + ',"pos":' + _vec(cc.position) + ',"vel":' + _vec(cc.velocity)
            + ',"grounded":' + ("true" if self.game.was_ground else "false") + ',"landings":' + String(self.game.landings)
            + ',"hard_landings":' + String(self.game.hard_landings) + ',"falls":' + String(self.game.falls)
            + ',"won_tick":' + String(self.game.won_tick) + ',"hash":"' + String(self.hash()) + '"}'
        )

    def reset(mut self, seed: UInt64, scene: String) raises -> Bool:
        """Start over (ludens-engine #115). Hop has one level and no random draws, so only seed 0 and the default scene
        exist; any other seed or scene is an error rather than a run that silently ignores it."""
        if scene.byte_length() > 0:
            raise Error("hop: no scene `" + scene + "` (the game has one level: use \"\")")
        if seed != 0:
            raise Error("hop: seed " + String(seed) + ": the game draws nothing at random, so only seed 0 exists")
        self.game = Hop()
        self.acc = 0
        self.since_press = 1000
        self.frames = 0
        return True


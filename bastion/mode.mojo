"""Bastion as a `GameMode`: the tower defense in bastion/bastion.mojo on the engine's game seam, seen from above.

A cursor moves one cell per press (WASD or the stick), Space builds an archer at the cursor (Space twice on the same
cell within one second builds a cannon instead of nothing), R restarts. Fixed 1/30 s ticks."""
from bastion.bastion import Bastion, GW, GH, TICK, TowerKind, EXIT_X, EXIT_Y, ENTRY_X, ENTRY_Y
from game.draw_item import DrawItem
from game.intent import Intent
from bastion.art import BastionArt, setup as art_setup, draw as art_draw
from game.scene2d import Scene2D
from game.sprite_atlas import SpriteAtlas
from game.mode import GameMode
from geometry.vec import Real, Vec3
from procedural.camera_math import CameraPose, look_rotation
from ui.draw import Color, DrawList
from ui.geom import Rect


def _num(v: Float64) -> String:
    """A number for `state()`: `String(Float64)`, so equal states give equal text (ludens-engine docs/automation.md)."""
    return String(v)


def _vec(v: Vec3) -> String:
    return "[" + _num(Float64(v[0])) + "," + _num(Float64(v[1])) + "," + _num(Float64(v[2])) + "]"

comptime TICK_S: Float64 = 1.0 / 30.0  # TICK in Float64: wall time is Float64, Real is Float32


struct BastionMode(GameMode):
    var art: Optional[BastionArt]  # bound by the page host once the atlas is loaded (bind_art)
    var atlas: Optional[SpriteAtlas]  # the atlas bind_art got, for GameMode.sprite_atlases
    var frames: Int  # frames stepped, for display-only animation
    var game: Bastion
    var acc: Float64
    var cx: Int
    var cy: Int
    var held: Bool
    var last_build_tick: Int

    def __init__(out self) raises:
        self.art = None
        self.atlas = None
        self.frames = 0
        self.game = Bastion()
        self.acc = 0
        self.cx = 2
        self.cy = 2
        self.held = False
        self.last_build_tick = -1000

    @staticmethod
    def create() raises -> Self:
        return Self()

    def __init__(out self, *, deinit move: Self):
        self.art = move.art^
        self.atlas = move.atlas^
        self.frames = move.frames
        self.game = move.game^
        self.acc = move.acc
        self.cx = move.cx
        self.cy = move.cy
        self.held = move.held
        self.last_build_tick = move.last_build_tick

    def step(mut self, intent: Intent, frame_dt: Float64) raises:
        self.frames += 1
        if intent.restart:
            self.game = Bastion()
            return
        var f = Float64(intent.forward)
        var r = Float64(intent.right)
        var moving = abs(f) >= 0.5 or abs(r) >= 0.5
        if moving and not self.held:
            if abs(r) >= abs(f):
                self.cx = min(GW - 1, max(0, self.cx + (1 if r > 0 else -1)))
            else:
                self.cy = min(GH - 1, max(0, self.cy + (-1 if f > 0 else 1)))
        self.held = moving
        if intent.jump:
            if not self.game.place(self.cx, self.cy, TowerKind.archer) and self.game.tick_n - self.last_build_tick < 30:
                _ = self.game.place(self.cx, self.cy, TowerKind.cannon)
            self.last_build_tick = self.game.tick_n
        self.acc += frame_dt
        while self.acc >= TICK_S - 1e-9:  # a frame of exactly one tick runs one tick
            self.acc -= TICK_S
            self.game.step()

    def scene(mut self) raises -> List[DrawItem]:
        var out = List[DrawItem]()
        out.append(DrawItem(0, Vec3(Real(GW) * 0.5 - 0.5, -0.05, Real(GH) * 0.5 - 0.5, 0), 0, 0, 0, 1,
                            Vec3(Real(GW) * 0.5, 0.05, Real(GH) * 0.5, 0), Vec3(0.2, 0.3, 0.2, 0)))
        for p in self.game.path:
            out.append(DrawItem(0, Vec3(p[0], 0.01, p[2], 0), 0, 0, 0, 1, Vec3(0.45, 0.02, 0.45, 0), Vec3(0.5, 0.45, 0.35, 0)))
        for t in self.game.towers:
            var col = Vec3(0.3, 0.5, 0.9, 0) if t.kind == TowerKind.archer else Vec3(0.6, 0.3, 0.8, 0)
            out.append(DrawItem(0, Vec3(Real(t.cell % GW), 0.4, Real(t.cell // GW), 0), 0, 0, 0, 1, Vec3(0.35, 0.4, 0.35, 0), col))
        for e in self.game.enemies:
            if e.alive:
                out.append(DrawItem(1, Vec3(e.pos[0], 0.25, e.pos[2], 0), 0, 0, 0, 1, Vec3(0.25, 0.25, 0.25, 0), Vec3(0.9, 0.2, 0.2, 0)))
        out.append(DrawItem(0, Vec3(Real(self.cx), 0.05, Real(self.cy), 0), 0, 0, 0, 1, Vec3(0.5, 0.03, 0.5, 0), Vec3(1.0, 1.0, 0.3, 0)))
        return out^

    def camera(self) -> CameraPose:
        var target = Vec3(Real(GW) * 0.5, 0, Real(GH) * 0.5, 0)
        var pos = target + Vec3(0, 14, 7, 0)
        return CameraPose(pos, look_rotation(target - pos, Vec3(0, 1, 0, 0)), 0.9, 1.78, 0.1, 200.0)

    def cues(mut self) -> List[Int]:
        return List[Int]()

    def sounds(self, rate: Int) -> List[List[Float32]]:
        return List[List[Float32]]()

    def hud(self, width: Float32, height: Float32, frame_ms: Float32) raises -> DrawList:
        var dl = DrawList()
        var t = String("Wave ") + String(self.game.wave) + "  Gold " + String(self.game.gold) + "  Lives " + String(self.game.lives)
        dl.fill(Rect(8, 8, 320, 32), Color(0.05, 0.06, 0.1, 0.9))
        dl.text(Rect(16, 14, 304, 20), t, Color(1.0, 1.0, 1.0, 1.0), 18)
        return dl^

    def bind_art(mut self, atlas: SpriteAtlas) raises:
        """Look up the frames this game draws in its atlas (bastion/art.mojo); fails if one is missing."""
        self.atlas = atlas.copy()
        self.art = BastionArt(atlas)

    def setup2d(self, mut f: Scene2D):
        art_setup(f)

    def draw2d(mut self, mut f: Scene2D) raises:
        """The game as sprites and 2D lights (bastion/art.mojo); nothing before bind_art."""
        if self.art:
            art_draw(self.game, self.art.value(), self.cx, self.cy, f)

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
        """The defence as JSON (ludens-engine #115): tick, waves started, gold, lives, kills, leaks, shots, refused
        placements, towers, enemies alive, the cursor cell, the hash."""
        var alive = 0
        for e in self.game.enemies:
            if e.alive:
                alive += 1
        return (
            '{"tick":' + String(self.game.tick_n) + ',"wave":' + String(self.game.wave) + ',"gold":' + String(self.game.gold)
            + ',"lives":' + String(self.game.lives) + ',"kills":' + String(self.game.kills) + ',"leaks":' + String(self.game.leaks)
            + ',"shots":' + String(self.game.shots) + ',"refused":' + String(self.game.refused) + ',"towers":'
            + String(len(self.game.towers)) + ',"enemies":' + String(alive) + ',"cursor":[' + String(self.cx) + ","
            + String(self.cy) + '],"hash":"' + String(self.hash()) + '"}'
        )

    def reset(mut self, seed: UInt64, scene: String) raises -> Bool:
        """Start over (ludens-engine #115). Bastion has one level and no random draws, so only seed 0 and the default scene
        exist; any other seed or scene is an error rather than a run that silently ignores it."""
        if scene.byte_length() > 0:
            raise Error("bastion: no scene `" + scene + "` (the game has one level: use \"\")")
        if seed != 0:
            raise Error("bastion: seed " + String(seed) + ": the game draws nothing at random, so only seed 0 exists")
        self.game = Bastion()
        self.acc = 0
        self.cx = 2
        self.cy = 2
        self.held = False
        self.last_build_tick = -1000
        self.frames = 0
        return True


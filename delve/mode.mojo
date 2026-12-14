"""Delve as a `GameMode`: the turn-based roguelike in delve/delve.mojo on the engine's game seam, drawn top-down.

A move is taken on the frame the stick or key goes from rest to a direction (one tile per press), Space waits a turn,
R starts a new run on the next seed. In the games page it is drawn as 32 px dungeon tiles (delve/art.mojo); `scene` keeps the
box-and-sphere view for the 3D shell. The HUD shows the
floor, hit points, kills and the deepest floor of the profile."""
from delve.delve import Delve, W, H
from game.draw_item import DrawItem
from game.intent import Intent
from delve.art import DelveArt, setup as art_setup, draw as art_draw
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


def _dir(intent: Intent) -> Tuple[Int, Int]:
    """The tile step of an intent: the larger axis wins; forward is -y on the map (up the screen)."""
    var f = Float64(intent.forward)
    var r = Float64(intent.right)
    if abs(f) < 0.5 and abs(r) < 0.5:
        return (0, 0)
    if abs(r) >= abs(f):
        return (1 if r > 0 else -1, 0)
    return (0, -1 if f > 0 else 1)


struct DelveMode(GameMode):
    var art: Optional[DelveArt]  # bound by the page host once the atlas is loaded (bind_art)
    var atlas: Optional[SpriteAtlas]  # the atlas bind_art got, for GameMode.sprite_atlases
    var frames: Int  # frames stepped, for display-only animation
    var game: Delve
    var seed: UInt64
    var held: Bool

    def __init__(out self) raises:
        self.art = None
        self.atlas = None
        self.frames = 0
        self.seed = 1
        self.game = Delve(self.seed)
        self.held = False

    @staticmethod
    def create() raises -> Self:
        return Self()

    def __init__(out self, *, deinit move: Self):
        self.art = move.art^
        self.atlas = move.atlas^
        self.frames = move.frames
        self.game = move.game^
        self.seed = move.seed
        self.held = move.held

    def step(mut self, intent: Intent, frame_dt: Float64) raises:
        self.frames += 1
        if intent.restart:
            self.seed += 1
            self.game = Delve(self.seed)
            return
        var d = _dir(intent)
        var moving = d[0] != 0 or d[1] != 0
        if moving and not self.held:
            self.game.act(d[0], d[1])
        elif intent.jump:
            self.game.act(0, 0)
        self.held = moving

    def scene(mut self) raises -> List[DrawItem]:
        var out = List[DrawItem]()
        var wall = Vec3(0.35, 0.33, 0.4, 0.0)
        for y in range(H):
            for x in range(W):
                if self.game.grid.at(x, y) == 0:
                    out.append(DrawItem(0, Vec3(Real(x), 0.5, Real(y), 0.0), 0, 0, 0, 1, Vec3(0.5, 0.5, 0.5, 0.0), wall))
        out.append(DrawItem(0, Vec3(Real(W) * 0.5 - 0.5, -0.05, Real(H) * 0.5 - 0.5, 0.0), 0, 0, 0, 1,
                            Vec3(Real(W) * 0.5, 0.05, Real(H) * 0.5, 0.0), Vec3(0.12, 0.12, 0.14, 0.0)))
        out.append(DrawItem(1, Vec3(Real(self.game.stairs_x), 0.3, Real(self.game.stairs_y), 0.0), 0, 0, 0, 1,
                            Vec3(0.3, 0.3, 0.3, 0.0), Vec3(0.9, 0.8, 0.2, 0.0)))
        for i in range(len(self.game.actors)):
            var a = self.game.actors[i]
            if a.hp <= 0:
                continue
            var col = Vec3(0.2, 0.7, 1.0, 0.0) if i == 0 else Vec3(0.9, 0.25, 0.2, 0.0)
            out.append(DrawItem(1, Vec3(Real(a.x), 0.4, Real(a.y), 0.0), 0, 0, 0, 1, Vec3(0.4, 0.4, 0.4, 0.0), col))
        return out^

    def camera(self) -> CameraPose:
        var p = self.game.actors[0]
        var target = Vec3(Real(p.x), 0.0, Real(p.y), 0.0)
        var pos = target + Vec3(0.0, 18.0, 6.0, 0.0)
        return CameraPose(pos, look_rotation(target - pos, Vec3(0.0, 1.0, 0.0, 0.0)), 1.0, 1.78, 0.1, 200.0)

    def cues(mut self) -> List[Int]:
        return List[Int]()

    def sounds(self, rate: Int) -> List[List[Float32]]:
        return List[List[Float32]]()

    def hud(self, width: Float32, height: Float32, frame_ms: Float32) raises -> DrawList:
        var dl = DrawList()
        var g = self.game.copy_stats()
        var text = String("Floor ") + String(g[0]) + "  HP " + String(g[1]) + "  Kills " + String(g[2]) + "  Deepest " + String(g[3])
        dl.fill(Rect(8, 8, 360, 32), Color(0.05, 0.06, 0.1, 0.9))
        dl.text(Rect(16, 14, 344, 20), text, Color(1.0, 1.0, 1.0, 1.0), 18)
        return dl^

    def bind_art(mut self, atlas: SpriteAtlas) raises:
        """Look up the frames this game draws in its atlas (delve/art.mojo); fails if one is missing."""
        self.atlas = atlas.copy()
        self.art = DelveArt(atlas)

    def setup2d(self, mut f: Scene2D):
        art_setup(f)

    def draw2d(mut self, mut f: Scene2D) raises:
        """The game as sprites and 2D lights (delve/art.mojo); nothing before bind_art."""
        if self.art:
            art_draw(self.game, self.art.value(), self.frames, f)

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
        """The run as JSON (ludens-engine #115, `window.game.state()`): seed, floor, turns, the player's tile and hit
        points, kills, the deepest floor, deaths, the stairs, the monsters left alive, the hash."""
        var g = self.game.copy_stats()
        var alive = 0
        for i in range(1, len(self.game.actors)):
            if self.game.actors[i].hp > 0:
                alive += 1
        var p = self.game.actors[0]
        return (
            '{"seed":"' + String(self.seed) + '","floor":' + String(g[0]) + ',"turns":' + String(self.game.turns)
            + ',"hp":' + String(g[1]) + ',"kills":' + String(g[2]) + ',"deepest":' + String(g[3]) + ',"deaths":'
            + String(self.game.deaths) + ',"player":[' + String(p.x) + "," + String(p.y) + '],"stairs":['
            + String(self.game.stairs_x) + "," + String(self.game.stairs_y) + '],"monsters":' + String(alive)
            + ',"hash":"' + String(self.hash()) + '"}'
        )

    def reset(mut self, seed: UInt64, scene: String) raises -> Bool:
        """Start a run (ludens-engine #115): seed 0 is the game's fixed run (run seed 1, what it starts with), any other
        seed is the run seed itself (delve/delve.mojo draws every floor and every combat roll from it). One dungeon,
        so the only scene is the default \"\"."""
        if scene.byte_length() > 0:
            raise Error("delve: no scene `" + scene + "` (one dungeon: use \"\")")
        self.seed = 1 if seed == 0 else seed
        self.game = Delve(self.seed)
        self.frames = 0
        self.held = False
        return True

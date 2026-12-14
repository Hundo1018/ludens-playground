"""Lantern as a `GameMode`: the visual novel in lantern/lantern.mojo on the engine's game seam, all HUD.

Up and down move the highlight over the open choices, Space picks it, R starts over. The line is drawn whole: the
typewriter reveal, backlog and skip-read of the visual-novel skill wait for ludens-engine #216. The games page draws the
background and Mira as sprites (lantern/art.mojo); `scene` keeps one dim floor for the 3D shell."""
from lantern.lantern import Lantern
from game.draw_item import DrawItem
from game.intent import Intent
from lantern.art import LanternArt, setup as art_setup, draw as art_draw
from game.scene2d import Scene2D
from game.sprite_atlas import SpriteAtlas
from game.mode import GameMode
from geometry.quat import Quat
from geometry.vec import Real, Vec3
from procedural.camera_math import CameraPose
from ui.draw import Color, DrawList
from ui.geom import Rect


struct LanternMode(GameMode):
    var art: Optional[LanternArt]  # bound by the page host once the atlas is loaded (bind_art)
    var atlas: Optional[SpriteAtlas]  # the atlas bind_art got, for GameMode.sprite_atlases
    var frames: Int  # frames stepped, for display-only animation
    var game: Lantern
    var pick: Int
    var held: Bool

    def __init__(out self) raises:
        self.art = None
        self.atlas = None
        self.frames = 0
        self.game = Lantern()
        self.pick = 0
        self.held = False

    @staticmethod
    def create() raises -> Self:
        return Self()

    def __init__(out self, *, deinit move: Self):
        self.art = move.art^
        self.atlas = move.atlas^
        self.frames = move.frames
        self.game = move.game^
        self.pick = move.pick
        self.held = move.held

    def step(mut self, intent: Intent, frame_dt: Float64) raises:
        self.frames += 1
        if intent.restart:
            self.game = Lantern()
            self.pick = 0
            return
        if self.game.st.done:
            return
        var n = len(self.game.options())
        var f = Float64(intent.forward)
        var moving = abs(f) >= 0.5
        if moving and not self.held:
            self.pick = (self.pick + (n - 1 if f > 0 else 1)) % n
        self.held = moving
        if intent.jump:
            self.game.choose(self.pick)
            self.pick = 0

    def scene(mut self) raises -> List[DrawItem]:
        var out = List[DrawItem]()
        out.append(DrawItem(0, Vec3(0, -0.5, 0, 0), 0, 0, 0, 1, Vec3(10, 0.5, 10, 0), Vec3(0.1, 0.1, 0.15, 0)))
        return out^

    def camera(self) -> CameraPose:
        return CameraPose(Vec3(0, 2, 8, 0), Quat.identity(), 1.0, 1.78, 0.1, 100.0)

    def cues(mut self) -> List[Int]:
        return List[Int]()

    def sounds(self, rate: Int) -> List[List[Float32]]:
        return List[List[Float32]]()

    def hud(self, width: Float32, height: Float32, frame_ms: Float32) raises -> DrawList:
        var dl = DrawList()
        var white = Color(1.0, 1.0, 1.0, 1.0)
        var box = Rect(24, height - 200, width - 48, 176)
        dl.fill(box, Color(0.05, 0.06, 0.1, 0.92))
        if self.game.st.done:
            dl.text(Rect(40, height - 184, width - 80, 24), String("The end (") + self.game.ending() + "). R starts over.", white, 20)
            return dl^
        dl.text(Rect(40, height - 184, width - 80, 24), self.game.speaker(), Color(1.0, 0.85, 0.4, 1.0), 18)
        dl.text(Rect(40, height - 156, width - 80, 48), self.game.line(), white, 20)
        var o = self.game.options()
        for i in range(len(o)):
            var t = self.game.script.text_of(self.game.script.graph.choices[o[i]].text)
            var col = Color(0.5, 0.9, 1.0, 1.0) if i == self.pick else Color(0.8, 0.8, 0.8, 1.0)
            dl.text(Rect(56, height - 100 + Float32(i) * 26, width - 112, 24), String("> ") + t, col, 18)
        return dl^

    def bind_art(mut self, atlas: SpriteAtlas) raises:
        """Look up the frames this game draws in its atlas (lantern/art.mojo); fails if one is missing."""
        self.atlas = atlas.copy()
        self.art = LanternArt(atlas)

    def setup2d(self, mut f: Scene2D):
        art_setup(f)

    def draw2d(mut self, mut f: Scene2D) raises:
        """The game as sprites and 2D lights (lantern/art.mojo); nothing before bind_art."""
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
        """The story as JSON (ludens-engine #115): the node, lines read, open choices, the highlighted one, the flags
        `trust` and `lamp`, whether it ended and which ending ("" while playing), the hash."""
        return (
            '{"node":' + String(self.game.st.node) + ',"steps":' + String(self.game.steps) + ',"choices":'
            + String(len(self.game.options())) + ',"pick":' + String(self.pick) + ',"trust":' + String(self.game.flag("trust"))
            + ',"lamp":' + String(self.game.flag("lamp")) + ',"done":' + ("true" if self.game.st.done else "false")
            + ',"ending":"' + self.game.ending() + '","hash":"' + String(self.hash()) + '"}'
        )

    def reset(mut self, seed: UInt64, scene: String) raises -> Bool:
        """Start over (ludens-engine #115). Lantern has one level and no random draws, so only seed 0 and the default scene
        exist; any other seed or scene is an error rather than a run that silently ignores it."""
        if scene.byte_length() > 0:
            raise Error("lantern: no scene `" + scene + "` (the game has one level: use \"\")")
        if seed != 0:
            raise Error("lantern: seed " + String(seed) + ": the game draws nothing at random, so only seed 0 exists")
        self.game = Lantern()
        self.pick = 0
        self.held = False
        self.frames = 0
        return True


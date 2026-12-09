"""Delve as a `GameMode`: the turn-based roguelike in delve/delve.mojo on the engine's game seam, drawn top-down.

A move is taken on the frame the stick or key goes from rest to a direction (one tile per press), Space waits a turn,
R starts a new run on the next seed. Walls are boxes, the player, monsters and stairs are spheres; the HUD shows the
floor, hit points, kills and the deepest floor of the profile."""
from delve.delve import Delve, W, H
from game.draw_item import DrawItem
from game.intent import Intent
from game.mode import GameMode
from geometry.vec import Real, Vec3
from procedural.camera_math import CameraPose, look_rotation
from ui.draw import Color, DrawList
from ui.geom import Rect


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
    var game: Delve
    var seed: UInt64
    var held: Bool

    def __init__(out self) raises:
        self.seed = 1
        self.game = Delve(self.seed)
        self.held = False

    @staticmethod
    def create() raises -> Self:
        return Self()

    def __init__(out self, *, deinit move: Self):
        self.game = move.game^
        self.seed = move.seed
        self.held = move.held

    def step(mut self, intent: Intent, frame_dt: Float64) raises:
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

    def hash(self) -> UInt64:
        return self.game.hash()

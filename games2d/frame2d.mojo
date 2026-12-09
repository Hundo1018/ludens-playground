"""What a 2D game hands the sprite pass each frame: sprites, sort layers, 2D lights and the 2D camera.

The four acceptance games (delve, hop, bastion, lantern; docs/skill-games.md) each fill one of these from their state
in `<game>/art.mojo`, and `app/games_host.mojo` copies it into ludens-engine's `SpritePass`. The fields are the ones of
the `Scene2D` the engine's GameMode hook will carry (ludens-engine #191, the 2D thread's next PR); when it lands, the
games fill that instead and this file goes.

`frame_hash` folds every sprite and light into one number with integer arithmetic on quantised values (1/1024 world
unit), so the native tests and the wasm64 module can compare what was drawn without a GPU."""
from game.sprite_atlas import AtlasFrame, SpriteAtlas
from game.sprites import DrawLayers, Sprite
from game.lights2d import Lights2D
from geometry.trig import cos as tcos, sin as tsin

comptime TURN_STEPS = 64
comptime TAU: Float64 = 6.283185307179586


struct Frame2D(Movable):
    var sprites: List[Sprite]
    var layers: DrawLayers
    var lights: Lights2D
    var cam_x: Float64
    var cam_y: Float64
    var half_height: Float64  # world units from the camera centre to the top edge
    var ppu: Float64  # atlas pixels per world unit
    var snap: Bool
    var next_id: Int

    def __init__(out self):
        self.sprites = List[Sprite]()
        self.layers = DrawLayers.standard()
        self.lights = Lights2D()
        self.cam_x = 0.0
        self.cam_y = 0.0
        self.half_height = 5.0
        self.ppu = 32.0
        self.snap = False
        self.next_id = 0

    def __init__(out self, *, deinit move: Self):
        self.sprites = move.sprites^
        self.layers = move.layers^
        self.lights = move.lights^
        self.cam_x = move.cam_x
        self.cam_y = move.cam_y
        self.half_height = move.half_height
        self.ppu = move.ppu
        self.snap = move.snap
        self.next_id = move.next_id

    def begin(mut self):
        """Empties the sprites and lights; layers and camera stay."""
        self.sprites.clear()
        self.lights.lights.clear()
        self.next_id = 0

    def put(mut self, x: Float64, y: Float64, layer: Int, frame: Int, order: Int = 0) -> Int:
        """A sprite of atlas 0 at (x, y); returns its index in `sprites` so the caller can set scale, tint or flip."""
        self.sprites.append(Sprite(self.next_id, x, y, layer, 0, frame, order))
        self.next_id += 1
        return len(self.sprites) - 1


def _q(v: Float64) -> UInt64:
    return UInt64(Int(v * 1024.0 + (0.5 if v >= 0 else -0.5)))


def _mix(h: UInt64, v: UInt64) -> UInt64:
    return (h ^ v) * UInt64(0x100000001B3)


def frame_hash(f: Frame2D) -> UInt64:
    var h = UInt64(0xCBF29CE484222325)
    for s in f.sprites:
        h = _mix(h, UInt64(s.layer * 1000003 + s.frame * 31 + s.order))
        h = _mix(h, _q(s.x))
        h = _mix(h, _q(s.y))
        h = _mix(h, _q(s.scale_x))
        h = _mix(h, _q(s.scale_y))
        h = _mix(h, _q(s.angle))
        h = _mix(h, _q(Float64(s.r)) ^ (_q(Float64(s.g)) << 16) ^ (_q(Float64(s.b)) << 32) ^ (_q(Float64(s.a)) << 48))
        h = _mix(h, UInt64(Int(s.flip_x) + 2 * Int(s.visible) + 4 * s.blend))
    for l in f.lights.lights:
        h = _mix(h, _q(l.x) ^ (_q(l.y) << 24))
        h = _mix(h, _q(l.radius) ^ (_q(Float64(l.intensity)) << 24))
    h = _mix(h, _q(f.cam_x) ^ (_q(f.cam_y) << 24))
    return h


def test_atlas(names: List[String]) -> SpriteAtlas:
    """An atlas with one 32 x 32 frame per name and no pixels worth drawing: what the native tests bind the art to."""
    var a = SpriteAtlas(32, 32)
    for n in names:
        _ = a.add_frame(n, AtlasFrame(0, 0, 32, 32, 16, 16, 100))
    return a^


def dir_angle(dx: Float64, dy: Float64) -> Float64:
    """The angle of (dx, dy) rounded to one of `TURN_STEPS` directions, radians counter-clockwise from +x. Picked by
    the largest dot product with ludens-core's own sine and cosine, so native and wasm64 give the same step (no libm
    atan2). (0, 0) gives 0."""
    if dx == 0.0 and dy == 0.0:
        return 0.0
    var best = 0
    var best_d = -1e30
    for k in range(TURN_STEPS):
        var a = TAU * Float64(k) / Float64(TURN_STEPS)
        var d = dx * Float64(tcos(a)) + dy * Float64(tsin(a))
        if d > best_d:
            best_d = d
            best = k
    return TAU * Float64(best) / Float64(TURN_STEPS)

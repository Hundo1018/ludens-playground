"""Helpers the four acceptance games (delve, hop, bastion, lantern; docs/skill-games.md) share to fill ludens-engine's
`Scene2D` (game/scene2d.mojo) in `GameMode.scene2d`: `begin`, `put`, a hash of what was drawn, a placeholder atlas for
the native tests, and a deterministic direction for turrets.

`frame_hash` folds every sprite and light into one number with integer arithmetic on quantised values (1/1024 world
unit), so the native tests and the wasm64 module can compare what was drawn without a GPU."""
from game.sprite_atlas import AtlasFrame, SpriteAtlas
from game.scene2d import Scene2D
from game.sprites import Sprite
from geometry.trig import cos as tcos, sin as tsin

comptime TURN_STEPS = 64
comptime TAU: Float64 = 6.283185307179586


def begin(mut s: Scene2D):
    """Empties the sprites, meshes and lights; layers and camera stay. The art draws its lights again every frame."""
    s.begin_frame()
    s.lights.lights.clear()


def put(mut s: Scene2D, x: Float64, y: Float64, layer: Int, frame: Int, order: Int = 0) -> Int:
    """A sprite of atlas 0 at (x, y), its id the order it was put in; returns its index in `sprites` so the caller can
    set scale, tint or flip."""
    var i = len(s.sprites)
    s.sprites.append(Sprite(i, x, y, layer, 0, frame, order))
    return i


def _q(v: Float64) -> UInt64:
    return UInt64(Int(v * 1024.0 + (0.5 if v >= 0 else -0.5)))


def _mix(h: UInt64, v: UInt64) -> UInt64:
    return (h ^ v) * UInt64(0x100000001B3)


def frame_hash(f: Scene2D) -> UInt64:
    var h = UInt64(0xCBF29CE484222325)
    for s in f.sprites:
        h = _mix(h, UInt64(s.layer * 1000003 + s.frame * 31 + s.order))
        h = _mix(h, _q(s.x))
        h = _mix(h, _q(s.y))
        h = _mix(h, _q(s.scale_x))
        h = _mix(h, _q(s.scale_y))
        h = _mix(h, _q(s.angle))
        h = _mix(h, _q(Float64(s.r)) ^ (_q(Float64(s.g)) << 16) ^ (_q(Float64(s.b)) << 32) ^ (_q(Float64(s.a)) << 48))
        h = _mix(h, UInt64(Int(s.flip_x) + 2 * Int(s.visible) + 4 * s.blend.code()))
    for l in f.lights.lights:
        h = _mix(h, _q(l.x) ^ (_q(l.y) << 24))
        h = _mix(h, _q(l.radius) ^ (_q(Float64(l.intensity)) << 24))
    h = _mix(h, _q(f.cam_x) ^ (_q(f.cam_y) << 24))
    return h


def test_atlas[n: Int](names: Array[StaticString, n]) -> SpriteAtlas:
    """An atlas with one 32 x 32 frame per name and no pixels worth drawing: what the native tests bind the art to."""
    var a = SpriteAtlas(32, 32)
    for name in names:
        _ = a.add_frame(String(name), AtlasFrame(0, 0, 32, 32, 16, 16, 100))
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

"""Hop's look: Kenney's flat cartoon platformer art (Platformer Art Complete Pack, CC0; assets/manifest.toml
`sprite_kenney_platformer`, packed by scripts/game_art.py into hop.latlas), 70 px tiles at 1 tile per metre, linear
sampling.

Layers back to front: the sky tile (parallax 0.15), clouds (parallax 0.4), plants on the platforms, the world (the
platforms, the goal flag, the player), and nothing lit: daylight is the art's own. A platform is one row of grass tiles
(end caps at its edges) over grass-centre tiles down to the column's foot at y = -4; a platform whose width is not a
whole number of tiles stretches its tiles evenly. The player shows the stand, the 11-frame walk at 60 ms a frame
(by the game's tick count) and the jump frame, faces the way it last ran, and the camera follows it with the landing
shake (game/camera_shake.mojo) added."""
from hop.hop import Hop, GOAL_X
from game.scene2d import Scene2D
from games2d.draw2d import begin, put
from game.sprite_atlas import SpriteAtlas
from game.sprites import DrawLayers
from geometry.quat import Quat
from geometry.vec import Vec3
from procedural.camera_math import CameraPose

comptime FOOT_TO_CENTRE: Float64 = 0.92  # hop.mojo: the capsule centre stands 0.92 m above the feet
comptime COLUMN_FOOT: Float64 = -4.0
comptime L_SKY = 0
comptime L_CLOUD = 1
comptime L_DECO = 2
comptime L_WORLD = 3

# every frame of hop.latlas this file draws from (scripts/game_art.py packs them)
comptime ART: Array[StaticString, 29] = [
    "grassMid", "grassLeft", "grassRight", "grassCenter", "p1_stand", "p1_jump", "p1_hurt", "flagGreen", "flagGreen2",
    "cloud1", "cloud2", "cloud3", "bush", "plant", "rock", "mushroomRed", "bg", "white", "p1_walk01", "p1_walk02",
    "p1_walk03", "p1_walk04", "p1_walk05", "p1_walk06", "p1_walk07", "p1_walk08", "p1_walk09", "p1_walk10",
    "p1_walk11",
]


struct HopArt(Copyable, Movable):
    var mid: Int
    var left: Int
    var right: Int
    var centre: Int
    var stand: Int
    var jump: Int
    var walk: List[Int]
    var flag: List[Int]
    var clouds: List[Int]
    var deco: List[Int]
    var sky: Int
    var facing_left: Bool

    def __init__(out self, atlas: SpriteAtlas) raises:
        self.mid = atlas.frame_index("grassMid")
        self.left = atlas.frame_index("grassLeft")
        self.right = atlas.frame_index("grassRight")
        self.centre = atlas.frame_index("grassCenter")
        self.stand = atlas.frame_index("p1_stand")
        self.jump = atlas.frame_index("p1_jump")
        self.walk = List[Int]()
        for i in range(1, 12):
            self.walk.append(atlas.frame_index("p1_walk" + ("0" if i < 10 else "") + String(i)))
        self.flag = List[Int]()
        self.flag.append(atlas.frame_index("flagGreen"))
        self.flag.append(atlas.frame_index("flagGreen2"))
        self.clouds = List[Int]()
        for s in ["cloud1", "cloud2", "cloud3"]:
            self.clouds.append(atlas.frame_index(String(s)))
        self.deco = List[Int]()
        for s in ["bush", "plant", "rock", "mushroomRed"]:
            self.deco.append(atlas.frame_index(String(s)))
        self.sky = atlas.frame_index("bg")
        self.facing_left = False


def setup(mut f: Scene2D):
    f.ppu = 70.0
    f.snap = False
    f.half_height = 4.5
    var l = DrawLayers()
    _ = l.add("sky", parallax_x=0.15, parallax_y=0.15)
    _ = l.add("clouds", parallax_x=0.4, parallax_y=0.3)
    _ = l.add("deco")
    _ = l.add("world")
    f.layers = l^


def _floor_div(a: Float64, b: Float64) -> Int:
    var q = Int(a / b)
    if Float64(q) * b > a:
        q -= 1
    return q


def draw(g: Hop, mut art: HopArt, mut f: Scene2D):
    begin(f)
    var c = g.mover.cc.position
    var pose = g.shake.apply(CameraPose(Vec3(c[0], c[1] + 1.2, 14.0, 0), Quat.identity(), 0.9, 1.78, 0.1, 200.0), 1.0)
    f.cam_x = Float64(pose.position[0])
    f.cam_y = max(Float64(pose.position[1]), -0.5)
    # sky: 256 px tiles (3.66 m) around where the camera sits in the sky layer's own space
    var tile = 256.0 / 70.0
    var sx = f.cam_x * 0.15
    var sy = f.cam_y * 0.15
    var x0 = _floor_div(sx - 9.0, tile)
    var y0 = _floor_div(sy - 6.0, tile)
    for j in range(5):
        for i in range(7):
            _ = put(f, Float64(x0 + i) * tile + tile * 0.5, Float64(y0 + j) * tile + tile * 0.5, L_SKY, art.sky)
    # clouds: a fixed row in the cloud layer's space
    for k in range(9):
        var s = put(f, -4.0 + Float64(k) * 6.3, 3.2 + Float64((k * 5) % 3) * 0.7, L_CLOUD, art.clouds[k % 3])
        f.sprites[s].a = 0.95
    for pi in range(len(g.platforms)):
        var p = g.platforms[pi]
        var w = Float64(p.x1 - p.x0)
        var n = max(Int(w + 0.5), 1)
        var tw = w / Float64(n)
        var top = Float64(p.top)
        for i in range(n):
            var x = Float64(p.x0) + tw * (Float64(i) + 0.5)
            var fr = art.left if i == 0 else (art.right if i == n - 1 else art.mid)
            var s = put(f, x, top - 0.5, L_WORLD, fr, 1)
            f.sprites[s].scale_x = tw * 1.002  # no seam between stretched tiles
            var y = top - 1.5
            while y > COLUMN_FOOT - 0.5:
                var s2 = put(f, x, y, L_WORLD, art.centre, 0)
                f.sprites[s2].scale_x = tw * 1.002
                y -= 1.0
        # plants on the platform, two per platform, away from its edges
        for k in range(2):
            var dx = Float64(p.x0) + w * (0.3 + 0.4 * Float64(k)) + Float64(pi % 2) * 0.4
            var d = art.deco[(pi * 2 + k) % 4]
            _ = put(f, dx, top + 0.5, L_DECO, d)
    _ = put(f, Float64(GOAL_X), Float64(g.platforms[len(g.platforms) - 1].top) + 0.5, L_WORLD, art.flag[(g.ticks // 18) % 2], 2)
    var vx = Float64(g.mover.vel[0])
    if vx < -0.1:
        art.facing_left = True
    elif vx > 0.1:
        art.facing_left = False
    var fr = art.stand
    if not g.mover.cc.on_ground:
        fr = art.jump
    elif abs(vx) > 0.3:
        fr = art.walk[(g.ticks * 1000 // 60 // 60) % 11]
    var feet = Float64(c[1]) - FOOT_TO_CENTRE
    var s = put(f, Float64(c[0]), feet + 92.0 / 70.0 * 0.5, L_WORLD, fr, 3)
    f.sprites[s].flip_x = art.facing_left

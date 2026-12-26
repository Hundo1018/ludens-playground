"""Bastion's look: Kenney's flat top-down tower-defense tiles (Tower Defense (top-down), CC0; assets/manifest.toml
`sprite_kenney_tower_defense`, packed by scripts/game_art.py into bastion.latlas), 64 px tiles at one tile per cell,
linear sampling.

The field is grass in three variants with bushes and rocks on some free cells; the current path (it moves when a
tower is placed) is dirt road, running on past the entry and the exit. A tower is a stone base with a turret, green
for the archer, red for the cannon, turned toward the enemy it would shoot (the same "first" rule as the game, in
one of 64 directions, games2d/draw2d.mojo `dir_angle`), with a muzzle flash for three ticks after a shot. Enemies are
soldiers facing where they walk; the build cursor is the tile frame. Grid row y is drawn at world y = -y."""
from bastion.bastion import Bastion, GW, GH, ENTRY_X, ENTRY_Y, EXIT_X, EXIT_Y, TowerKind, tower_id, cell_pos
from game.scene2d import Scene2D
from games2d.draw2d import begin, put, dir_angle
from game.sprite_atlas import SpriteAtlas
from game.sprites import Blend
from geometry.trig import cos as tcos, sin as tsin
from geometry.vec import Real, length

comptime L_GROUND = 0
comptime L_UNITS = 1
comptime L_FX = 2
comptime L_UI = 3
comptime HALF_PI: Float64 = 1.5707963267948966

# every frame of bastion.latlas this file draws from (scripts/game_art.py packs them)
comptime ART: Array[StaticString, 20] = [
    "grass_0", "grass_1", "grass_2", "road", "bush_big", "bush", "rock_0", "rock_1", "base", "turret_archer",
    "turret_cannon", "soldier_0", "soldier_1", "soldier_2", "soldier_3", "shot", "shell", "flash", "cursor", "white",
]


struct BastionArt(Copyable, Movable):
    var grass: List[Int]
    var road: Int
    var deco: List[Int]
    var base: Int
    var turret: List[Int]
    var soldier: List[Int]
    var flash: Int
    var cursor: Int

    def __init__(out self, atlas: SpriteAtlas) raises:
        self.grass = List[Int]()
        for i in range(3):
            self.grass.append(atlas.frame_index("grass_" + String(i)))
        self.road = atlas.frame_index("road")
        self.deco = List[Int]()
        for s in ["bush_big", "bush", "rock_0", "rock_1"]:
            self.deco.append(atlas.frame_index(String(s)))
        self.base = atlas.frame_index("base")
        self.turret = List[Int]()
        self.turret.append(atlas.frame_index("turret_archer"))
        self.turret.append(atlas.frame_index("turret_cannon"))
        self.soldier = List[Int]()
        for i in range(4):
            self.soldier.append(atlas.frame_index("soldier_" + String(i)))
        self.flash = atlas.frame_index("flash")
        self.cursor = atlas.frame_index("cursor")


def setup(mut f: Scene2D):
    f.ppu = 64.0
    f.snap = False
    f.half_height = Float64(GH) * 0.5 + 0.35
    f.cam_x = Float64(GW) * 0.5 - 0.5
    f.cam_y = -(Float64(GH) * 0.5 - 0.5)


def _h(x: Int, y: Int, salt: Int) -> Int:
    var h = UInt64(x * 73856093) ^ UInt64(y * 19349663) ^ UInt64(salt * 83492791)
    h = (h ^ (h >> 13)) * UInt64(0x5BD1E995)
    return Int((h ^ (h >> 15)) & UInt64(0x7FFFFFFF))


def draw(g: Bastion, art: BastionArt, cursor_x: Int, cursor_y: Int, mut f: Scene2D) raises:
    begin(f)
    var on_path = List[Bool](length=GW * GH, fill=False)
    for p in g.path:
        var k = Int(p[2] + 0.5) * GW + Int(p[0] + 0.5)
        if k >= 0 and k < GW * GH:
            on_path[k] = True
    for y in range(-1, GH + 1):
        for x in range(-2, GW + 2):
            var road: Bool
            if x >= 0 and x < GW and y >= 0 and y < GH:
                road = on_path[y * GW + x]
            else:
                road = (y == ENTRY_Y and x < ENTRY_X) or (y == EXIT_Y and x > EXIT_X)
            _ = put(f, Float64(x), -Float64(y), L_GROUND, art.road if road else art.grass[_h(x, y, 1) % 3])
            var inside = x >= 0 and x < GW and y >= 0 and y < GH
            if not road and (not inside or not g.blocked[y * GW + x]) and _h(x, y, 2) % 11 == 0:
                _ = put(f, Float64(x), -Float64(y), L_GROUND, art.deco[_h(x, y, 3) % 4], 1)
    var exit = cell_pos(EXIT_Y * GW + EXIT_X)
    for tw in g.towers:
        var tx = Float64(tw.cell % GW)
        var ty = -Float64(tw.cell // GW)
        _ = put(f, tx, ty, L_UNITS, art.base, 0)
        var id = tower_id(tw.kind)
        var reach = Real(g.towers_t.get_real(id, "range"))
        var best = -1
        var best_d = Real(1e30)
        for i in range(len(g.enemies)):
            var e = g.enemies[i]
            if not e.alive or length(e.pos - cell_pos(tw.cell)) > reach:
                continue
            var d = length(e.pos - exit)
            if d < best_d:
                best_d = d
                best = i
        var ang = HALF_PI  # idle turrets point up the screen
        if best >= 0:
            var e = g.enemies[best]
            ang = dir_angle(Float64(e.pos[0]) - tx, -Float64(e.pos[2]) - ty)
        var t = put(f, tx, ty, L_UNITS, art.turret[0 if tw.kind == TowerKind.archer else 1], 1)
        f.sprites[t].angle = ang - HALF_PI  # the turret art points up (+y)
        var fired = tw.ready - g.towers_t.get_int(id, "cooldown")
        if tw.ready > 0 and g.tick_n - fired < 3:
            var s = put(f, tx + 0.45 * Float64(tcos(ang)), ty + 0.45 * Float64(tsin(ang)), L_FX, art.flash)
            f.sprites[s].blend = Blend.add
            f.sprites[s].angle = ang - HALF_PI
            f.sprites[s].scale_x = 0.6
            f.sprites[s].scale_y = 0.6
    for e in g.enemies:
        if not e.alive:
            continue
        var s = put(f, Float64(e.pos[0]), -Float64(e.pos[2]), L_UNITS, art.soldier[e.bounty % 4], 2)
        f.sprites[s].angle = dir_angle(Float64(e.vel[0]), -Float64(e.vel[2]))
    var c = put(f, Float64(cursor_x), -Float64(cursor_y), L_UI, art.cursor)
    f.sprites[c].g = 1.0
    f.sprites[c].b = 0.4


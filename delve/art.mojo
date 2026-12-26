"""Delve's look: 32 px pixel-art dungeon tiles (Dungeon Crawl Stone Soup, CC0; assets/manifest.toml
`sprite_dcss_tiles`, packed by scripts/game_art.py into delve.latlas), sampled nearest and snapped to whole pixels.

The dungeon is dark: ludens-engine 2D lights (game/lights2d.mojo) give a low blue ambient, the player carries a light
that reaches `SIGHT` tiles, and torches on some walls flicker through their five frames with a warm light each. A
wall tile is drawn only where it borders a floor, so solid rock stays black. Map y grows down the screen; world y is
up, so a cell (x, y) is drawn at (x, -y)."""
from delve.delve import Delve, W, H, SIGHT
from game.scene2d import Scene2D
from games2d.draw2d import begin, put
from game.lights2d import Light2D
from game.sprite_atlas import SpriteAtlas

comptime MONSTERS: Array[StaticString, 7] = ["rat", "jackal", "bat", "kobold", "goblin", "orc", "orc_warrior"]

# every frame of delve.latlas this file draws from (scripts/game_art.py packs them)
comptime ART: Array[StaticString, 23] = [
    "floor_0", "wall_0", "floor_1", "wall_1", "floor_2", "wall_2", "floor_3", "wall_3", "torch_0", "torch_1",
    "torch_2", "torch_3", "torch_4", "stairs", "player", "rat", "jackal", "bat", "kobold", "goblin", "orc",
    "orc_warrior", "white",
]


def _cell_hash(x: Int, y: Int, salt: Int) -> Int:
    var h = UInt64(x * 73856093) ^ UInt64(y * 19349663) ^ UInt64(salt * 83492791)
    h = (h ^ (h >> 13)) * UInt64(0x5BD1E995)
    return Int((h ^ (h >> 15)) & UInt64(0x7FFFFFFF))


struct DelveArt(Copyable, Movable):
    var floor: List[Int]
    var wall: List[Int]
    var torch: List[Int]
    var stairs: Int
    var player: Int
    var monsters: List[Int]
    var white: Int

    def __init__(out self, atlas: SpriteAtlas) raises:
        self.floor = List[Int]()
        self.wall = List[Int]()
        self.torch = List[Int]()
        for i in range(4):
            self.floor.append(atlas.frame_index("floor_" + String(i)))
            self.wall.append(atlas.frame_index("wall_" + String(i)))
        for i in range(5):
            self.torch.append(atlas.frame_index("torch_" + String(i)))
        self.stairs = atlas.frame_index("stairs")
        self.player = atlas.frame_index("player")
        self.monsters = List[Int]()
        for s in materialize[MONSTERS]():
            self.monsters.append(atlas.frame_index(String(s)))
        self.white = atlas.frame_index("white")


def _floorish(g: Delve, x: Int, y: Int) -> Bool:
    return x >= 0 and y >= 0 and x < W and y < H and g.grid.at(x, y) != 0


def setup(mut f: Scene2D):
    f.ppu = 32.0
    f.snap = True
    f.half_height = 7.5
    f.layers.set_lit(0, True)
    f.layers.set_lit(1, True)
    f.lights.enabled = True
    f.lights.set_ambient(0.22, 0.21, 0.3)


def draw(g: Delve, art: DelveArt, frame_n: Int, mut f: Scene2D):
    """Fills `f` from the game state; `frame_n` only drives the torch flicker (a display counter, not game state)."""
    begin(f)
    var p = g.actors[0]
    f.cam_x = Float64(p.x)
    f.cam_y = -Float64(p.y)
    # solid rock is black: one quad over the view, behind the tiles (the renderer clears to sky blue)
    var void = put(f, f.cam_x, f.cam_y, 0, art.white, -1)
    f.sprites[void].scale_x = 64.0 * 32.0 / 4.0
    f.sprites[void].scale_y = 32.0 * 32.0 / 4.0
    f.sprites[void].r = 0.0
    f.sprites[void].g = 0.0
    f.sprites[void].b = 0.0
    for y in range(H):
        for x in range(W):
            if g.grid.at(x, y) != 0:
                _ = put(f, Float64(x), -Float64(y), 0, art.floor[_cell_hash(x, y, g.floor) % 4])
                continue
            var edge = False
            for dy in range(-1, 2):
                for dx in range(-1, 2):
                    if _floorish(g, x + dx, y + dy):
                        edge = True
            if not edge:
                continue
            _ = put(f, Float64(x), -Float64(y), 0, art.wall[_cell_hash(x, y, 7) % 4])
            # a torch on a wall whose cell below is floor, on about one such wall in six
            if _floorish(g, x, y + 1) and _cell_hash(x, y, g.floor + 11) % 6 == 0:
                var t = (frame_n // 7 + x) % 5
                _ = put(f, Float64(x), -Float64(y), 0, art.torch[t], 1)
                var flick = Float32(0.9 + 0.1 * Float64((frame_n // 5 + x * 3) % 4) / 3.0)
                f.lights.lights.append(Light2D(Float64(x), -Float64(y) - 0.4, 4.0, 1.0, 0.62, 0.3, 1.3 * flick))
    _ = put(f, Float64(g.stairs_x), -Float64(g.stairs_y), 0, art.stairs, 1)
    for i in range(1, len(g.actors)):
        var a = g.actors[i]
        if a.hp <= 0:
            continue
        var kind = (i * 3 + g.floor * 2 + a.atk) % len(art.monsters)
        _ = put(f, Float64(a.x), -Float64(a.y), 1, art.monsters[kind])
    _ = put(f, Float64(p.x), -Float64(p.y), 1, art.player)
    f.lights.lights.append(Light2D(Float64(p.x), -Float64(p.y), Float64(SIGHT) + 1.5, 1.0, 0.92, 0.78, 1.25))

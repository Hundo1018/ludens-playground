"""What the four acceptance games draw (delve/art.mojo, hop/art.mojo, bastion/art.mojo, lantern/art.mojo). Native only,
no GPU: the art is bound to an atlas of placeholder frames with the real frame names (games2d/draw2d.mojo
`test_atlas`), so a renamed or missing frame fails here, and the sprites and lights are checked as data.

    pixi run --manifest-path build/deps/ludens-engine/pixi.toml -e wasm bash scripts/test_native.sh tests/games_art_native.mojo

The real atlases come from scripts/game_art.py; the pictures are checked in the browser by scripts/games_check.mjs."""
from delve.delve import Delve
from delve.mode import DelveMode
from hop.hop import Hop
from bastion.bastion import Bastion
from lantern.lantern import Lantern
from game.scene2d import Scene2D
from games2d.draw2d import frame_hash, test_atlas, dir_angle, TAU
from game.intent import Intent
import delve.art as delve_art
import hop.art as hop_art
import bastion.art as bastion_art
import lantern.art as lantern_art


struct Check:
    var passed: Int
    var failed: Int

    def __init__(out self):
        self.passed = 0
        self.failed = 0

    def ok(mut self, cond: Bool, label: String):
        if cond:
            self.passed += 1
        else:
            self.failed += 1
            print("FAIL", label)


def count_frame(f: Scene2D, frame: Int) -> Int:
    var n = 0
    for s in f.sprites:
        if s.frame == frame:
            n += 1
    return n


def lantern_ending(want: String) raises -> Lantern:
    """The first of the 256 pick sequences (bit i of the mask: the first or the last open choice at step i) that
    reaches the ending `want`."""
    for mask in range(256):
        var g = Lantern()
        var i = 0
        while not g.st.done:
            var n = len(g.options())
            g.choose(0 if (mask >> i) & 1 == 0 else n - 1)
            i += 1
        if g.ending() == want:
            return g^
    raise Error("no pick sequence reaches " + want)


def main() raises:
    var c = Check()

    # direction steps: 64 per turn, from core's sine and cosine
    c.ok(dir_angle(1.0, 0.0) == 0.0, "dir_angle +x is 0")
    c.ok(abs(dir_angle(0.0, 1.0) - TAU / 4.0) < 1e-12, "dir_angle +y is a quarter turn")
    c.ok(abs(dir_angle(-1.0, -1.0) - TAU * 40.0 / 64.0) < 1e-12, "dir_angle (-1, -1) is step 40")

    # delve: every floor tile, walls only at floor edges, the player lit, torches lit and flickering
    var d = Delve(42)
    for _ in range(50):
        var s = d.bot_step()
        d.act(s[0], s[1])
    var da = delve_art.DelveArt(test_atlas(materialize[delve_art.ART]()))
    var f = Scene2D()
    delve_art.setup(f)
    delve_art.draw(d, da, 0, f)
    var floors = 0
    for y in range(24):
        for x in range(40):
            if d.grid.at(x, y) != 0:
                floors += 1
    var floor_sprites = 0
    for i in range(4):
        floor_sprites += count_frame(f, da.floor[i])
    c.ok(floor_sprites == floors, "delve: one floor sprite per floor cell")
    var walls = 0
    for i in range(4):
        walls += count_frame(f, da.wall[i])
    c.ok(walls > 0 and walls < 40 * 24 - floors, "delve: walls only at floor edges")
    c.ok(count_frame(f, da.player) == 1 and count_frame(f, da.stairs) == 1, "delve: one player, one stairs")
    var torches = 0
    for i in range(5):
        torches += count_frame(f, da.torch[i])
    c.ok(torches > 0 and len(f.lights.lights) == torches + 1, "delve: a light per torch and one on the player")
    var h0 = frame_hash(f)
    delve_art.draw(d, da, 35, f)
    c.ok(frame_hash(f) != h0, "delve: torches flicker with the frame counter")
    print("native art delve sprites", len(f.sprites), "lights", len(f.lights.lights), "torches", torches, h0)

    # hop: platforms as tiles, the player walks, faces where it ran, jumps
    var h = Hop()
    var ha = hop_art.HopArt(test_atlas(materialize[hop_art.ART]()))
    var fh = Scene2D()
    hop_art.setup(fh)
    var walked = False
    var jumped = False
    var flipped: Bool
    for _ in range(700):
        var b = h.bot()
        h.tick(b[0], b[1], b[2])
        hop_art.draw(h, ha, fh)
        var p = fh.sprites[len(fh.sprites) - 1]
        for w in ha.walk:
            if p.frame == w:
                walked = True
        if p.frame == ha.jump:
            jumped = True
    for _ in range(30):
        h.tick(-1.0, False, False)
    hop_art.draw(h, ha, fh)
    flipped = fh.sprites[len(fh.sprites) - 1].flip_x
    c.ok(walked and jumped, "hop: the player shows walk and jump frames over the bot's run")
    c.ok(flipped, "hop: running left flips the player")
    c.ok(count_frame(fh, ha.left) == 4 and count_frame(fh, ha.right) == 4, "hop: each platform has two end caps")
    print("native art hop sprites", len(fh.sprites), frame_hash(fh))

    # bastion: road on the path, a base and a turret per tower, turrets turn to their target
    var bs = Bastion()
    var ba = bastion_art.BastionArt(test_atlas(materialize[bastion_art.ART]()))
    var fb = Scene2D()
    bastion_art.setup(fb)
    var flashes = 0
    var ticks = 0
    for _ in range(2700):  # until a wave is under fire
        bs.bot_build()
        bs.step()
        ticks += 1
        bastion_art.draw(bs, ba, 3, 2, fb)
        flashes = count_frame(fb, ba.flash)
        if flashes > 0:
            break
    c.ok(flashes > 0, "bastion: a muzzle flash after a shot")
    c.ok(count_frame(fb, ba.road) >= len(bs.path), "bastion: the path is road")
    c.ok(count_frame(fb, ba.base) == len(bs.towers) and len(bs.towers) > 0, "bastion: a base per tower")
    var turned = 0
    for s in fb.sprites:
        if (s.frame == ba.turret[0] or s.frame == ba.turret[1]) and s.angle != 0.0:
            turned += 1
    var alive = 0
    for e in bs.enemies:
        if e.alive:
            alive += 1
    c.ok(alive == 0 or turned > 0, "bastion: a turret with an enemy in reach turns toward it")
    c.ok(count_frame(fb, ba.cursor) == 1, "bastion: the build cursor")
    print("native art bastion tick", ticks, "sprites", len(fb.sprites), "flashes", flashes, "towers", len(bs.towers), "enemies", alive, "turned", turned, frame_hash(fb))

    # lantern: Mira's four layers at one point, her face per section, light per mood, fog overlay only in fog
    var la = lantern_art.LanternArt(test_atlas(materialize[lantern_art.ART]()))
    var fl = Scene2D()
    lantern_art.setup(fl)
    var g = Lantern()
    g.choose(0)  # the narrator's line
    g.choose(1)  # "missed the boat": Mira laughs
    lantern_art.draw(g, la, fl)
    c.ok(len(fl.sprites) == 5, "lantern: background and four Mira layers")
    c.ok(fl.sprites[3].frame == la.faces[0] and fl.sprites[1].x == fl.sprites[4].x, "lantern: face 1 in 'missed', layers share a point")
    var keeper = lantern_ending("keeper")
    lantern_art.draw(keeper, la, fl)
    c.ok(fl.lights.ambient_r > 1.0 and len(fl.sprites) == 5, "lantern: the keeper ending is lit by dawn, Mira laughing")
    var fog = lantern_ending("fog")
    lantern_art.draw(fog, la, fl)
    c.ok(len(fl.sprites) == 2 and fl.sprites[1].frame == la.white, "lantern: fog has no Mira and a grey overlay")
    print("native art lantern endings", keeper.ending(), fog.ending(), frame_hash(fl))

    # the modes draw nothing before their atlas is bound, then the same as the art functions
    var m = DelveMode()
    var fm = Scene2D()
    m.setup2d(fm)
    m.draw2d(fm)
    c.ok(len(fm.sprites) == 0, "mode: nothing before bind_art")
    c.ok(len(m.sprite_atlases()) == 0, "mode: no atlas for the engine before bind_art")
    m.bind_art(test_atlas(materialize[delve_art.ART]()))
    m.draw2d(fm)
    c.ok(len(fm.sprites) > 100, "mode: sprites after bind_art")
    c.ok(len(m.sprite_atlases()) == 1, "mode: GameMode.sprite_atlases hands the bound atlas to the engine")
    var hook = Scene2D()
    m.scene2d(hook)
    c.ok(frame_hash(hook) == frame_hash(fm), "mode: GameMode.scene2d draws what setup2d + draw2d draw")

    print("games art:", c.passed, "passed,", c.failed, "failed")
    if c.failed:
        raise Error("games art native test failed")

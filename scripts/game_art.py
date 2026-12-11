#!/usr/bin/env python3
"""Pack the art of the four acceptance games (docs/skill-games.md) into one `.latlas` per game.

Each game has its own style, from its own source in assets/manifest.toml:

  delve    32 px pixel-art dungeon tiles      sprite_dcss_tiles            nearest sampling, dark, torch-lit
  hop      70 px flat cartoon platformer      sprite_kenney_platformer     bright sky, clouds, grass
  bastion  64 px flat top-down tower defense  sprite_kenney_tower_defense  green field, dirt road, turrets
  lantern  painted visual-novel scene         sprite_vn_characters_set1 +  a night lighthouse, Mira in layers
                                              sprite_lighthouse_background

Usage:
  python3 scripts/game_art.py [--src build/assets/src] [--out build/games/assets]   pack all four
  python3 scripts/game_art.py --only hop                                           one game
  python3 scripts/game_art.py --list                                               the frames each atlas gets

The sources are read from the downloaded archives (scripts/fetch_assets.py puts them in build/assets/src); nothing is
extracted to disk except the prepared frames in build/games/art/<game>/. Packing is ludens-engine's
scripts/assets/pack_atlas.py at the pinned rev (build/deps/ludens-engine), so the same sources give the same bytes.
Frame names are what the game code looks up (`<game>/art.mojo`); a missing source file fails here, not in the game.
Needs Pillow (pinned in ludens-engine's pixi.toml)."""
import argparse
import io
import pathlib
import subprocess
import sys
import zipfile

from PIL import Image

ROOT = pathlib.Path(__file__).resolve().parent.parent
PACK = ROOT / "build" / "deps" / "ludens-engine" / "scripts" / "assets" / "pack_atlas.py"

DCSS = "Dungeon Crawl Stone Soup Full/"
PLAT = "Base pack/"
TD = "PNG/Default size/towerDefense_tile"


class Zip:
    def __init__(self, path: pathlib.Path):
        if not path.exists():
            sys.exit(f"game_art: {path} is missing; run scripts/fetch_assets.py first")
        self.z = zipfile.ZipFile(path)
        self.names = {n.replace("\\", "/"): n for n in self.z.namelist()}

    def image(self, name: str) -> Image.Image:
        for key, real in self.names.items():
            if key == name or key.endswith("/" + name):
                return Image.open(io.BytesIO(self.z.read(real))).convert("RGBA")
        sys.exit(f"game_art: {name} is not in {self.z.filename}")


def white(size: int = 4) -> Image.Image:
    """A plain white frame: overlays and bars tinted in the game (a shape, not art)."""
    return Image.new("RGBA", (size, size), (255, 255, 255, 255))


def delve(src: pathlib.Path) -> dict[str, Image.Image]:
    z = Zip(src / "dcss_full.zip")
    out: dict[str, Image.Image] = {}
    for i in range(4):
        out[f"floor_{i}"] = z.image(f"{DCSS}dungeon/floor/limestone_{i}.png")
        out[f"wall_{i}"] = z.image(f"{DCSS}dungeon/wall/brick_gray_{i}.png")
    for i in range(5):
        out[f"torch_{i}"] = z.image(f"{DCSS}dungeon/wall/torches/torch_{i}.png")
    out["stairs"] = z.image(f"{DCSS}dungeon/gateways/stone_stairs_down.png")
    # the player: the paperdoll layers in the order the tile game draws them
    p = z.image(f"{DCSS}player/base/human_male.png")
    for layer in ("player/legs/belt_redbrown.png", "player/body/leather_armor.png", "player/hand_right/long_sword.png",
                  "player/hand_left/buckler_round_2.png"):
        p.alpha_composite(z.image(DCSS + layer))
    out["player"] = p
    for name, path in (("rat", "monster/animals/rat.png"), ("jackal", "monster/animals/jackal_new.png"),
                       ("bat", "monster/animals/giant_bat.png"), ("kobold", "monster/kobold_new.png"),
                       ("goblin", "monster/goblin_new.png"), ("orc", "monster/orc_new.png"),
                       ("orc_warrior", "monster/orc_warrior_new.png")):
        out[name] = z.image(DCSS + path)
    out["white"] = white()
    return out


def hop(src: pathlib.Path) -> dict[str, Image.Image]:
    z = Zip(src / "kenney_platformer_complete.zip")
    out: dict[str, Image.Image] = {}
    for t in ("grassMid", "grassLeft", "grassRight", "grassCenter", "grassCliffLeft", "grassCliffRight"):
        out[t] = z.image(f"{PLAT}Tiles/{t}.png")
    for t in ("p1_stand", "p1_jump", "p1_hurt", "p1_front"):
        out[t] = z.image(f"{PLAT}Player/{t}.png")
    for i in range(1, 12):
        out[f"p1_walk{i:02d}"] = z.image(f"{PLAT}Player/p1_walk/PNG/p1_walk{i:02d}.png")
    for t in ("flagGreen", "flagGreen2", "cloud1", "cloud2", "cloud3", "bush", "plant", "rock", "mushroomRed", "coinGold"):
        out[t] = z.image(f"{PLAT}Items/{t}.png")
    out["bg"] = z.image(f"{PLAT}bg.png")
    out["white"] = white()
    return out


# Kenney tower defense tile numbers (PNG/Default size/towerDefense_tileNNN.png, 64 x 64)
TD_TILES = {
    "grass_0": 24, "grass_1": 157, "grass_2": 162,
    "road": 50,
    "bush_big": 130, "bush": 131, "rock_0": 135, "rock_1": 136,
    "base": 181,
    "turret_archer": 249, "turret_cannon": 250,
    "soldier_0": 245, "soldier_1": 246, "soldier_2": 247, "soldier_3": 248,
    "shot": 272, "shell": 274, "flash": 295,
    "cursor": 15,
}


def bastion(src: pathlib.Path) -> dict[str, Image.Image]:
    z = Zip(src / "kenney_tower_defense.zip")
    out = {name: z.image(f"{TD}{n:03d}.png") for name, n in TD_TILES.items()}
    out["white"] = white()
    return out


MIRA = {"body": 1, "skin": 4, "hair": "hair2_color1"}
VN_SCALE = 0.27
FIGURE = (0, 90, 1078, 2460)  # the union of every body, hair and face layer of the set, pixels of the 1078 x 2559 canvas
FACE = (396, 180, 680, 542)  # the union of faces 1-9


def lantern(src: pathlib.Path) -> dict[str, Image.Image]:
    z = Zip(src / "vn_set1_madameberry.zip")
    out: dict[str, Image.Image] = {}

    def fit(im: Image.Image, box: tuple[int, int, int, int]) -> Image.Image:
        c = im.crop(box)
        return c.resize((round(c.width * VN_SCALE), round(c.height * VN_SCALE)), Image.LANCZOS)

    b = MIRA["body"]
    out["mira_skin"] = fit(z.image(f"Set1_body{b}_skin{MIRA['skin']}.png"), FIGURE)
    out["mira_outline"] = fit(z.image(f"Set1_body{b}_outline.png"), FIGURE)
    out["mira_hair"] = fit(z.image(f"{MIRA['hair']}.png"), FIGURE)
    for i in range(1, 10):
        out[f"mira_face{i}"] = fit(z.image(f"face{i}.png"), FACE)
    bg = src / "lighthouse_0.png"
    if not bg.exists():
        sys.exit(f"game_art: {bg} is missing; run scripts/fetch_assets.py first")
    im = Image.open(bg).convert("RGBA")
    h = im.width * 9 // 16
    top = 0
    out["night"] = im.crop((0, top, im.width, top + h)).resize((1152, 648), Image.LANCZOS)
    out["white"] = white()
    return out


GAMES = {"delve": (delve, 32), "hop": (hop, 70), "bastion": (bastion, 64), "lantern": (lantern, 100)}

# Mira's layers share one pivot, the figure's centre on the source canvas, so the game draws them at one point
FIG_PIVOT = ((FIGURE[0] + FIGURE[2]) // 2, (FIGURE[1] + FIGURE[3]) // 2)


def _vn_pivot(box: tuple[int, int, int, int]) -> tuple[int, int]:
    return round((FIG_PIVOT[0] - box[0]) * VN_SCALE), round((FIG_PIVOT[1] - box[1]) * VN_SCALE)


# frame pivots that are not the centre: (x, y) in pixels from the frame's top-left
PIVOTS = {
    "lantern": {**{f"mira_{n}": _vn_pivot(FIGURE) for n in ("skin", "outline", "hair")},
                **{f"mira_face{i}": _vn_pivot(FACE) for i in range(1, 10)}},
}

ANIMS = {
    "delve": [("torch", [f"torch_{i}" for i in range(5)], "loop", 120)],
    "hop": [("walk", [f"p1_walk{i:02d}" for i in range(1, 12)], "loop", 60), ("flag", ["flagGreen", "flagGreen2"], "loop", 300)],
}


def write(game: str, frames: dict[str, Image.Image], out_dir: pathlib.Path) -> pathlib.Path:
    art = ROOT / "build" / "games" / "art" / game
    art.mkdir(parents=True, exist_ok=True)
    for old in art.glob("*.png"):
        old.unlink()
    lines = []
    anim_frames = {f: ms for _, fs, _, ms in ANIMS.get(game, []) for f in fs}
    for name in sorted(frames):
        frames[name].save(art / f"{name}.png")
        lines += ["[[image]]", f'file = "{name}.png"']
        if name in PIVOTS.get(game, {}):
            px, py = PIVOTS[game][name]
            lines.append(f"pivot = [{px}, {py}]")
        if name in anim_frames:
            lines.append(f"duration_ms = {anim_frames[name]}")
        lines.append("")
    for name, fs, mode, _ in ANIMS.get(game, []):
        lines += ["[[anim]]", f'name = "{name}"', "frames = [" + ", ".join(f'"{f}"' for f in fs) + "]", f'mode = "{mode}"', ""]
    (art / "atlas.toml").write_text("\n".join(lines), encoding="utf-8")
    out_dir.mkdir(parents=True, exist_ok=True)
    dest = out_dir / f"{game}.latlas"
    subprocess.run([sys.executable, str(PACK), str(dest), "--manifest", str(art / "atlas.toml"), "--png",
                    str(art.parent / f"{game}_page.png")], check=True)
    return dest


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--src", type=pathlib.Path, default=ROOT / "build" / "assets" / "src")
    ap.add_argument("--out", type=pathlib.Path, default=ROOT / "build" / "games" / "assets")
    ap.add_argument("--only", choices=sorted(GAMES))
    ap.add_argument("--list", action="store_true")
    a = ap.parse_args()
    if not PACK.exists():
        sys.exit(f"game_art: {PACK} is missing; run scripts/deps.sh first")
    for game, (make, ppu) in GAMES.items():
        if a.only and game != a.only:
            continue
        frames = make(a.src)
        if a.list:
            print(game, ppu, " ".join(sorted(frames)))
            continue
        dest = write(game, frames, a.out)
        print(f"game_art: {dest} ({dest.stat().st_size} bytes, {len(frames)} frames, {ppu} px per unit)")
    return 0


if __name__ == "__main__":
    sys.exit(main())

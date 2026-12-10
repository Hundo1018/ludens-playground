#!/usr/bin/env python3
"""Pack Ember's sprites (ember/art.mojo) into build/ember/assets/ember.latlas.

Source: the Gothicvania Church pack by Luis Zuno (ansimuz), CC0 (assets/manifest.toml `sprite_gothicvania_church`):
the monk (44 frames), the burning ghoul, the wizard, the angel, the fireball and the enemy-death burst, and the column
used as a foreground silhouette. Characters are 20 atlas pixels per metre: the monk's 44 px figure is 2.2 m.

Three frames are shapes computed here, not art: `white` (bars and flashes), `glow` (a light's falloff,
(1 - r^2)^2, drawn additively around embers, fireballs and torches) and `arc` (the same falloff along a 120 degree
ring segment, the trail of a strike).

Usage:
  python3 scripts/ember_art.py [--src build/assets/src] [--out build/ember/assets]
  python3 scripts/ember_art.py --list

Uses scripts/game_art.py's archive reader and atlas writer, so the packing is ludens-engine's pack_atlas.py at the
pinned rev. Needs Pillow (ludens-engine's pixi.toml)."""
import argparse
import math
import pathlib
import sys

from PIL import Image

import game_art

ROOT = pathlib.Path(__file__).resolve().parent.parent
PPU = 20
PACK = "gothicvania church files/"

PLAYER = {"idle": 4, "walk": 6, "jump": 2, "fall": 2, "punch": 6, "kick": 5, "crouch": 2, "crouch-kick": 5,
          "flying-kick": 2, "hurt": 2}
# (frame name in the atlas, path in the archive with {i}, count)
SETS = [
    ("ghoul", "SPRITES/burning-ghoul/sprites/v1/burning-ghoul-{i}.png", 8),
    ("wizard_idle", "SPRITES/wizard/idle-sprites/wizard-idle-{i}.png", 5),
    ("wizard_fire", "SPRITES/wizard/fire-sprites/fire{i}.png", 10),
    ("angel_idle", "SPRITES/angel/sprites/idle/angel{i}.png", 8),
    ("angel_attack", "SPRITES/angel/sprites/angel-attack/angel-attack-{i}.png", 3),
    ("fireball", "SPRITES/fx/fireball/fireball-sprites/fireball{i}.png", 3),
    ("death", "SPRITES/fx/enemy-death/enemy-death-sprites/enemy-death{i}.png", 9),
]
# frame time in ms and play mode of each animation (ember/art.mojo picks frames by tick itself for the attacks)
ANIMS = {"idle": (150, "loop"), "walk": (70, "loop"), "ghoul": (90, "loop"), "wizard_idle": (140, "loop"),
         "angel_idle": (100, "loop"), "fireball": (70, "loop"), "death": (60, "once")}


def glow(size: int = 64) -> Image.Image:
    im = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    px = im.load()
    c = (size - 1) / 2
    for y in range(size):
        for x in range(size):
            r2 = ((x - c) ** 2 + (y - c) ** 2) / (c * c)
            if r2 < 1:
                a = (1 - r2) ** 2
                px[x, y] = (255, 255, 255, round(255 * a))
    return im


def arc(size: int = 96) -> Image.Image:
    """A ring segment from -60 to +60 degrees about +x, brightest at its leading edge (the top)."""
    im = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    px = im.load()
    c = (size - 1) / 2
    for y in range(size):
        for x in range(size):
            dx, dy = (x - c) / c, (c - y) / c
            r = math.hypot(dx, dy)
            ang = math.degrees(math.atan2(dy, dx))
            if abs(ang) < 60 and 0.55 < r < 1:
                across = 1 - abs((r - 0.8) / 0.22) ** 2
                along = (ang + 60) / 120
                a = max(0.0, across) * along * along
                px[x, y] = (255, 255, 255, round(255 * a))
    return im


def frames(src: pathlib.Path) -> tuple[dict[str, Image.Image], dict[str, tuple[int, int]]]:
    z = game_art.Zip(src / "gothicvania_church.zip")
    out: dict[str, Image.Image] = {}
    pivots: dict[str, tuple[int, int]] = {}
    for name, n in PLAYER.items():
        for i in range(1, n + 1):
            key = f"monk_{name.replace('-', '_')}{i}"
            out[key] = z.image(f"{PACK}SPRITES/player/sprites/{name}{i}.png")
            pivots[key] = (40, 60)  # between the feet (the figure spans x 29..52 of the 82 x 60 frame)
    for name, path, n in SETS:
        for i in range(1, n + 1):
            key = f"{name}{i}"
            im = z.image(PACK + path.format(i=i))
            out[key] = im
            if name == "ghoul":
                pivots[key] = (23, 60)
            elif name.startswith("wizard"):
                pivots[key] = (im.width // 2, im.height)
    out["column"] = z.image(f"{PACK}ENVIRONMENT/column.png")
    out["white"] = game_art.white()
    out["glow"] = glow()
    out["arc"] = arc()
    return out, pivots


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--src", type=pathlib.Path, default=ROOT / "build" / "assets" / "src")
    ap.add_argument("--out", type=pathlib.Path, default=ROOT / "build" / "ember" / "assets")
    ap.add_argument("--list", action="store_true")
    a = ap.parse_args()
    fr, pivots = frames(a.src)
    if a.list:
        print("ember", PPU, " ".join(sorted(fr)))
        return 0
    anims = []
    for name, (ms, mode) in ANIMS.items():
        prefix = f"monk_{name}" if name in PLAYER else name
        names = sorted((k for k in fr if k.startswith(prefix) and k[len(prefix):].isdigit()), key=lambda k: int(k[len(prefix):]))
        anims.append((prefix, names, mode, ms))
    game_art.PIVOTS["ember"] = pivots
    game_art.ANIMS["ember"] = anims
    dest = game_art.write("ember", fr, a.out)
    print(f"ember_art: {dest} ({dest.stat().st_size} bytes, {len(fr)} frames, {PPU} px per unit)")
    return 0


if __name__ == "__main__":
    sys.exit(main())

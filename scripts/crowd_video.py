#!/usr/bin/env python3
"""The crowd's avoidance methods side by side, seen from above (#183): the settings of benchmarks/crowd_methods.json.

    python3 scripts/crowd_video.py -o methods.mp4 [--members 2000] [--seed 0] [--pillars hub] [--from 20] [--seconds 30]
                                   [--view X Z SIDE] [--columns 3] [name ...]

Each member is an ellipse as wide as the shoulders (0.5 m) with a line to where it faces. Blue: ordinary. Orange: nearer than
two bodies (0.5 m) to somebody. Red: made less than 0.7 m in the second around the frame. The positions are a run's own
(build/crowd_methods, 10 a second), drawn 20 times a second with straight lines between them.

Needs numpy, Pillow and ffmpeg. Build build/crowd_methods first (scripts/crowd_methods.py says how).
"""
import argparse
import functools
import multiprocessing
import pathlib
import subprocess
import sys
import tempfile

import numpy as np
from PIL import Image, ImageDraw, ImageFont

from crowd_methods import chosen, run

RATE = 10  # positions a second in a trace
FPS = 20
PANEL = 480  # pixels a side
TITLE = 56
OVER = 2  # drawn this much larger, then scaled down: smooth edges
ORDINARY, NEAR, STILL = (66, 108, 176), (240, 140, 30), (205, 35, 45)
FLOOR, PILLAR, INK = (244, 244, 241), (150, 150, 146), (30, 30, 30)


def read(trace: pathlib.Path) -> tuple[np.ndarray, np.ndarray]:
    """The pillars (x, z, half width, half depth) and the members (time, member, x z hx hz)."""
    f = np.fromfile(trace, "<f4")
    n, boxes = int(f[0]), int(f[1])
    return f[2:2 + 4 * boxes].reshape(-1, 4), f[2 + 4 * boxes:].reshape(-1, n, 4)


def nearest(p: np.ndarray) -> np.ndarray:
    """Each member's distance to its nearest neighbour."""
    out = np.empty(len(p))
    for lo in range(0, len(p), 512):
        d = np.linalg.norm(p[lo:lo + 512, None] - p[None], axis=2)
        d[np.arange(len(d)), np.arange(lo, lo + len(d))] = np.inf
        out[lo:lo + 512] = d.min(axis=1)
    return out


def panel(title: str, font: ImageFont.FreeTypeFont, view: tuple, boxes: np.ndarray, rows: np.ndarray, near: np.ndarray,
          still: np.ndarray) -> Image.Image:
    cx, cz, side = view
    k = PANEL * OVER / side
    im = Image.new("RGB", (PANEL * OVER, (PANEL + TITLE) * OVER), FLOOR)
    d = ImageDraw.Draw(im)
    top = TITLE * OVER

    def at(x: np.ndarray, z: np.ndarray) -> np.ndarray:
        return np.stack([(x - cx + side / 2) * k, (z - cz + side / 2) * k + top], axis=-1)

    for x, z, hx, hz in boxes:
        d.rectangle([*at(x - hx, z - hz), *at(x + hx, z + hz)], fill=PILLAR)
    round_ = np.linspace(0, 2 * np.pi, 12, endpoint=False)
    inside = (abs(rows[:, 0] - cx) < side / 2 + 0.5) & (abs(rows[:, 1] - cz) < side / 2 + 0.5)
    for i in np.nonzero(inside)[0]:
        x, z, hx, hz = rows[i]
        fore, across = 0.14 * np.cos(round_), 0.25 * np.sin(round_)
        d.polygon([tuple(q) for q in at(x + hx * fore - hz * across, z + hz * fore + hx * across)],
                  fill=STILL if still[i] else NEAR if near[i] else ORDINARY)
        d.line([tuple(at(x, z)), tuple(at(x + 0.3 * hx, z + 0.3 * hz))], fill=INK, width=max(1, round(0.05 * k)))
    d.rectangle([0, 0, PANEL * OVER, top], fill=(255, 255, 255))
    d.text((10 * OVER, top / 2), title, fill=INK, font=font, anchor="lm")
    d.rectangle([0, 0, PANEL * OVER - 1, (PANEL + TITLE) * OVER - 1], outline=(190, 190, 190), width=OVER)
    return im.resize((PANEL, PANEL + TITLE), Image.Resampling.LANCZOS)


def draw(runs: list, font: str, view: tuple, columns: int, start: int, f: int) -> bytes:
    """Frame f of the video: a panel a run."""
    t = start * RATE + f * RATE / FPS
    k, u = int(t), t - int(t)
    half = RATE // 2
    frame = Image.new("RGB", (PANEL * columns, (PANEL + TITLE) * -(-len(runs) // columns)), (255, 255, 255))
    for i, (title, boxes, rows) in enumerate(runs):
        now = rows[k] * (1 - u) + rows[k + 1] * u
        near = nearest(now[:, :2]) < 0.5
        still = np.linalg.norm(rows[k + half, :, :2] - rows[k - half, :, :2], axis=1) < 0.7
        text = f"{title}\n< 0.5 m：{100 * near.mean():.1f} %　幾乎不動：{100 * still.mean():.1f} %"
        frame.paste(panel(text, ImageFont.truetype(font, 18 * OVER), view, boxes, now, near, still), (PANEL * (i % columns), (PANEL + TITLE) * (i // columns)))
    return frame.tobytes()


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("names", nargs="*", help="of benchmarks/crowd_methods.json; default: those with a title")
    ap.add_argument("-o", "--out", required=True)
    ap.add_argument("--members", type=int, default=2000)
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--pillars", default="hub")
    ap.add_argument("--from", dest="start", type=int, default=20, help="seconds of the run left out")
    ap.add_argument("--seconds", type=int, default=30)
    ap.add_argument("--view", type=float, nargs=3, default=(0.0, 0.0, 40.0), metavar=("X", "Z", "SIDE"))
    ap.add_argument("--columns", type=int, default=3)
    ap.add_argument("--font", default="/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc")
    a = ap.parse_args()
    shown = [c for c in chosen() if (c["name"] in a.names if a.names else "title" in c)]
    runs = []
    with tempfile.TemporaryDirectory() as tmp:
        for i, c in enumerate(shown):
            trace = pathlib.Path(tmp) / f"{i}.f32"
            run(c["method"], (a.members, a.seed, a.pillars), a.start + a.seconds + 1, c["settings"], trace)
            boxes, rows = read(trace)
            runs.append((c.get("title", c["name"]), boxes, rows))
    size = (PANEL * a.columns, (PANEL + TITLE) * -(-len(runs) // a.columns))
    enc = subprocess.Popen(["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{size[0]}x{size[1]}", "-r", str(FPS),
                            "-i", "-", "-c:v", "libx264", "-crf", "27", "-pix_fmt", "yuv420p", "-movflags", "+faststart", a.out], stdin=subprocess.PIPE)
    with multiprocessing.Pool() as pool:
        for frame in pool.imap(functools.partial(draw, runs, a.font, tuple(a.view), a.columns, a.start), range(a.seconds * FPS)):
            enc.stdin.write(frame)
    enc.stdin.close()
    return enc.wait()


if __name__ == "__main__":
    sys.exit(main())

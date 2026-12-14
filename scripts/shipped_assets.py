#!/usr/bin/env python3
"""Write assets/shipped.toml: every asset file the Frontier page, the showcase, the games page and Ember ship, with
the license record ludens-engine's scripts/third_party.py needs (ludens-engine #219; this repo's issue #151).

The records come from assets/manifest.toml (license, author, source page) through build() below, which says
which manifest entries each built file comes from. Ember's sound effects come from two packs; which pack each clip
comes from is read from scripts/ember_audio.py's CLIPS, so a clip moved to another pack moves here too.

  python3 scripts/shipped_assets.py            # write assets/shipped.toml
  python3 scripts/shipped_assets.py --check    # exit 1 if assets/shipped.toml is not what this script writes
  python3 scripts/shipped_assets.py --selftest

`built` is a path relative to each site's root (third_party.py --built <site>), first match wins, so the specific
entries come before the globs.
"""
from __future__ import annotations

import argparse
import ast
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MANIFEST = ROOT / "assets/manifest.toml"
OUT = ROOT / "assets/shipped.toml"
EMBER_AUDIO = ROOT / "scripts/ember_audio.py"

LICENSE_FILES = {
    "CC0-1.0": "assets/licenses/CC0-1.0.txt",
    "CC-BY-4.0": "assets/licenses/CC-BY-4.0.txt",
    "CMU-MOCAP": "assets/licenses/CMU-MOCAP.txt",
}
# CesiumMan.lcharacter holds a CC BY 4.0 model and CMU motion: its entry names one file with both texts, written here
BOTH = "assets/licenses/CC-BY-4.0-and-CMU-MOCAP.txt"


def both_text() -> str:
    return ("CesiumMan.lcharacter: the model under CC BY 4.0, then the motion clips under the CMU database's terms.\n\n"
            + (ROOT / LICENSE_FILES["CC-BY-4.0"]).read_text(encoding="utf-8") + "\n\n"
            + (ROOT / LICENSE_FILES["CMU-MOCAP"]).read_text(encoding="utf-8"))
LICENSE_NAMES = {
    "CC0-1.0": "CC0 1.0 Universal (public domain dedication)",
    "CC-BY-4.0": "Creative Commons Attribution 4.0 International",
    "CMU-MOCAP": "CMU Graphics Lab Motion Capture Database terms (free for all uses; not to be resold as data)",
}
POLY_HAVEN = ["concrete_wall_003", "rocks_ground_01", "medieval_blocks_02", "castle_brick_07", "plastered_wall_02",
              "brown_planks_03", "bark_brown_02", "hessian_230", "rusty_metal_02"]
CMU = ["motion_cmu_07", "motion_cmu_07_01_walk", "motion_cmu_07_04_slow_walk", "motion_cmu_07_12_brisk_walk",
       "motion_cmu_38", "motion_cmu_38_01_walk", "motion_cmu_38_02_walk", "motion_cmu_38_04_walk_turns",
       "motion_cmu_16", "motion_cmu_16_55_run"]

FONT = {
    "built": "assets/NotoSansTC-Regular-24.lfont",
    "what": "HUD and dialogue font: Noto Sans TC Regular, subset, as an SDF atlas (ludens-engine assets/fonts/)",
    "source": "https://github.com/notofonts/noto-cjk (ludens-engine assets/fonts/README.md has the download URL)",
    "license": "SIL Open Font License 1.1",
    "copyright": "Copyright 2014-2021 Adobe (http://www.adobe.com/). Noto is a trademark of Google Inc.",
    "license_file": "assets/fonts/OFL.txt",  # ludens-engine's copy (third_party.py also looks in the engine)
}


def ember_clips(path: Path = EMBER_AUDIO) -> dict[str, str]:
    """scripts/ember_audio.py's CLIPS as clip name -> archive file name (RETRO / RPG resolved)."""
    tree = ast.parse(path.read_text(encoding="utf-8"))
    names: dict[str, str] = {}
    clips: dict[str, str] = {}
    for node in tree.body:
        if isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name):
            target = node.targets[0].id
            if isinstance(node.value, ast.Constant) and isinstance(node.value.value, str):
                names[target] = node.value.value
            elif target == "CLIPS" and isinstance(node.value, ast.Dict):
                for k, v in zip(node.value.keys, node.value.values, strict=True):
                    assert isinstance(k, ast.Constant) and isinstance(v, ast.Tuple)
                    arc = v.elts[0]
                    clips[k.value] = names[arc.id] if isinstance(arc, ast.Name) else arc.value
    if not clips:
        raise SystemExit(f"shipped_assets: no CLIPS table in {path}")
    return clips


def entry(built: str, what: str, records: list[dict], license_id: str | None = None) -> dict:
    """One shipped.toml entry from manifest records that share a license."""
    lic = license_id or records[0]["license"]
    for r in records:
        if r["license"] != lic:
            raise SystemExit(f"shipped_assets: {built}: {r['id']} is {r['license']}, the entry is {lic}")
    authors = list(dict.fromkeys(r["author"] for r in records))
    pages = list(dict.fromkeys(r.get("source_page") or r["url"] for r in records))
    return {"built": built, "what": what, "source": "; ".join(pages), "license": LICENSE_NAMES[lic],
            "copyright": "; ".join(authors), "license_file": LICENSE_FILES[lic]}


def build(manifest: Path = MANIFEST, ember_audio: Path = EMBER_AUDIO) -> list[dict]:
    recs = {a["id"]: a for a in tomllib.loads(manifest.read_text(encoding="utf-8"))["asset"]}
    out: list[dict] = []
    cesium, fox = recs["char_cesiumman"], recs["char_fox"]
    # CesiumMan carries the retargeted CMU clips: two licenses, both texts in the notices
    cm = entry("assets/CesiumMan.lcharacter", "CesiumMan: mesh, skin and rest pose from the glTF sample (CC BY 4.0), "
               "with motion clips retargeted from the CMU motion capture database (" + ", ".join(CMU) + "; CMU terms, "
               "assets/licenses/CMU-MOCAP.txt)", [cesium])
    cm["copyright"] += "; motion: CMU Graphics Lab Motion Capture Database (mocap.cs.cmu.edu, NSF EIA-0196217)"
    cm["source"] += "; http://mocap.cs.cmu.edu/"
    cm["license"] += "; motion clips: " + LICENSE_NAMES["CMU-MOCAP"]
    cm["license_file"] = BOTH
    out.append(cm)
    out.append(entry("assets/cesium_base.ltexture", "CesiumMan's base colour texture, mipmapped. The glTF sample's README "
                     "puts the Cesium logo on it under LicenseRef-LegalMark-Cesium, not CC BY 4.0 (this repo's #144)",
                     [cesium]))
    out.append(entry("assets/Fox.lcharacter", "Fox: mesh, skin and clips from the glTF sample", [fox]))
    out.append(entry("assets/fox_base.ltexture", "Fox's base colour texture, mipmapped", [fox]))
    for t in POLY_HAVEN:
        out.append(entry(f"assets/{t}.ltexture", f"Poly Haven texture {t}, resized to 256 and mipmapped",
                         [recs[f"tex_{t}"]]))
    retro, rpg = recs["sound_essential_retro_512"], recs["sound_rpg_sound_pack"]
    out.append(entry("assets/sfx_*.lsound", "Frontier sound effects from The Essential Retro Video Game Sound Effects "
                     "Collection, resampled to 48 kHz", [retro]))
    for clip, arc in sorted(ember_clips(ember_audio).items()):
        rec = rpg if "rpg" in arc else retro
        pack = "RPG Sound Pack" if rec is rpg else "The Essential Retro Video Game Sound Effects Collection"
        out.append(entry(f"assets/{clip}.lsound", f"Ember sound effect '{clip}' from {pack}, resampled to 48 kHz", [rec]))
    out.append(entry("assets/*.mp3", "Ember's streamed music: tracks of 5 Action Chiptunes, as MP3",
                     [recs["music_junkala_action_chiptunes"]]))
    if "music_glitch_stairs_stems" in recs:
        out.append(entry("assets/*.flac", "Ember's layered fight loop: four stems of Glitch Stairs, as FLAC",
                         [recs["music_glitch_stairs_stems"]]))
    out.append(dict(FONT))
    for e in out:
        e["generated"] = "none"
    return out


def render(entries: list[dict]) -> str:
    head = [
        "# Every asset file the Frontier page, the showcase, the games page and Ember ship, with its license (ludens-engine",
        "# #219; this repo's #151). Written by scripts/shipped_assets.py from assets/manifest.toml: do not edit by hand.",
        "# ludens-engine's scripts/third_party.py reads it (`--assets assets/shipped.toml`) for the notices' \"Game assets\"",
        "# part and fails a build that ships an asset file no entry matches. `built` is the path in a site; the first",
        "# matching entry wins.",
    ]
    lines = head[:]
    for e in entries:
        lines += ["", "[[asset]]"]
        for k in ("built", "what", "source", "license", "copyright", "license_file", "generated"):
            v = str(e[k]).replace("\\", "\\\\").replace('"', '\\"')
            lines.append(f'{k} = "{v}"')
    return "\n".join(lines) + "\n"


def selftest() -> int:
    bad = 0
    entries = build()
    text = render(entries)
    parsed = tomllib.loads(text)["asset"]
    if [p["built"] for p in parsed] != [e["built"] for e in entries]:
        print("shipped_assets selftest: FAIL the TOML does not round-trip"); bad += 1
    clips = ember_clips()
    rpg = [c for c, a in clips.items() if "rpg" in a]
    for c in rpg:
        e = next(p for p in parsed if p["built"] == f"assets/{c}.lsound")
        if "artisticdude" not in e["copyright"]:
            print(f"shipped_assets selftest: FAIL {c} comes from the RPG pack but is credited to {e['copyright']}"); bad += 1
    for p in parsed:
        if not ((ROOT / p["license_file"]).is_file() or (ROOT / "build/deps/ludens-engine" / p["license_file"]).is_file()):
            print(f"shipped_assets selftest: FAIL {p['built']}: no {p['license_file']}"); bad += 1
    if len(rpg) == 0 or len(rpg) == len(clips):
        print("shipped_assets selftest: FAIL Ember's clips should come from both packs"); bad += 1
    print(f"shipped_assets selftest: {len(parsed)} entries, {len(rpg)} of {len(clips)} Ember clips from the RPG pack: "
          + ("FAIL" if bad else "PASS"))
    return 1 if bad else 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--check", action="store_true", help="fail if assets/shipped.toml is out of date")
    ap.add_argument("--selftest", action="store_true")
    a = ap.parse_args()
    if a.selftest:
        return selftest()
    text = render(build())
    if a.check:
        both = ROOT / BOTH
        if not OUT.is_file() or OUT.read_text(encoding="utf-8") != text or not both.is_file() \
                or both.read_text(encoding="utf-8") != both_text():
            print("shipped_assets: assets/shipped.toml is out of date; run python3 scripts/shipped_assets.py")
            return 1
        print(f"shipped_assets: {OUT.relative_to(ROOT)} is current")
        return 0
    OUT.write_text(text, encoding="utf-8")
    (ROOT / BOTH).write_text(both_text(), encoding="utf-8")
    print(f"shipped_assets: wrote {OUT.relative_to(ROOT)} ({text.count('[[asset]]')} entries)")
    return 0


if __name__ == "__main__":
    sys.exit(main())

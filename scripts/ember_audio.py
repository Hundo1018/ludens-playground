#!/usr/bin/env python3
"""Convert Ember's sounds and music (ember/sound.mojo) into build/ember/assets/.

Sources, all CC0 (assets/manifest.toml):
  sound_essential_retro_512       Juhani Junkala, 512 retro effects: movement, blows, bursts, pickups, fanfares
  sound_rpg_sound_pack            artisticdude, RPG Sound Pack: swings, spells, creature voices, the door
  music_junkala_action_chiptunes  Juhani Junkala, 5 Action Chiptunes: title, three levels, ending

Effects become `<clip>.lsound` (48 kHz mono 16-bit) through ludens-engine's scripts/assets/convert_wav.py at the pinned
rev. Music becomes `<track>.mp3` (libmp3lame through PyAV, 44.1 kHz stereo, 112 kbit/s): the mixer streams MP3 and
decodes only the block it renders, so a 75 s track costs its file size in memory, not 28 MB of samples.

Usage:
  python3 scripts/ember_audio.py [--src build/assets/src] [--out build/ember/assets]
  python3 scripts/ember_audio.py --list          clip name, archive, member
Writes `audio.json` (clips with frames and peak, tracks with seconds) beside the files; the page loads what it lists."""
import argparse
import io
import json
import pathlib
import struct
import subprocess
import sys
import wave
import zipfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
CONVERT = ROOT / "build" / "deps" / "ludens-engine" / "scripts" / "assets" / "convert_wav.py"
RETRO = "essential_retro_512.zip"
RPG = "rpg_sound_pack.zip"
MUSIC = "junkala_action_chiptunes.zip"

# clip name -> (archive, file name inside it without .wav)
CLIPS = {
    "jump": (RETRO, "sfx_movement_jump8"), "air_jump": (RETRO, "sfx_movement_jump13"),
    "land": (RETRO, "sfx_movement_jump9_landing"), "land_hard": (RETRO, "sfx_movement_jump13_landing"),
    "step_a": (RETRO, "sfx_movement_footsteps1a"), "step_b": (RETRO, "sfx_movement_footsteps1b"),
    "dash": (RPG, "swing3"), "swing_a": (RPG, "swing"), "swing_b": (RPG, "swing2"),
    "hit_a": (RETRO, "sfx_wpn_punch1"), "hit_b": (RETRO, "sfx_wpn_punch2"), "hit_c": (RETRO, "sfx_wpn_punch3"),
    "hit_heavy": (RETRO, "sfx_wpn_punch4"), "crack": (RETRO, "sfx_exp_shortest_hard3"),
    "kill_a": (RETRO, "sfx_exp_short_soft3"), "kill_b": (RETRO, "sfx_exp_short_soft5"),
    "hurt": (RETRO, "sfx_sounds_damage1"), "die": (RETRO, "sfx_deathscream_human3"),
    "growl_a": (RPG, "mnstr3"), "growl_b": (RPG, "mnstr7"), "lunge": (RPG, "mnstr10"),
    "cast": (RPG, "magic1"), "shoot": (RPG, "spell"), "fizz": (RETRO, "sfx_exp_shortest_soft2"),
    "reflect": (RPG, "metal-ringing"), "blink": (RETRO, "sfx_movement_portal2"),
    "ember": (RETRO, "sfx_coin_single3"), "clear": (RETRO, "sfx_sounds_powerup5"), "door": (RPG, "door"),
    "boon": (RETRO, "sfx_sounds_powerup10"), "heal": (RETRO, "sfx_sounds_powerup2"),
    "wail": (RPG, "shade3"), "swoop": (RPG, "shade7"), "burst": (RETRO, "sfx_exp_medium4"),
    "roar": (RPG, "giant3"), "stagger": (RETRO, "sfx_exp_medium8"), "win": (RETRO, "sfx_sounds_fanfare3"),
    "talk": (RETRO, "sfx_sounds_Blip4"), "ui_move": (RETRO, "sfx_menu_move2"), "ui_pick": (RETRO, "sfx_menu_select1"),
    "low": (RETRO, "sfx_lowhealth_alarmloop3"),
}
# track name -> title in the archive (Juhani Junkala [Retro Game Music Pack] <title>.wav)
TRACKS = {"calm": "Title Screen", "fight": "Level 1", "deep": "Level 2", "boss": "Level 3", "end": "Ending"}


def member(z: zipfile.ZipFile, stem: str) -> str:
    hits = [n for n in z.namelist() if n.endswith("/" + stem + ".wav") and "__MACOSX" not in n]
    if len(hits) != 1:
        sys.exit(f"ember_audio: {stem}.wav is in {z.filename} {len(hits)} times")
    return hits[0]


def lsound_info(path: pathlib.Path) -> dict:
    data = path.read_bytes()
    n = struct.unpack_from("<I", data, 8)[0]
    return json.loads(data[12:12 + n])


def encode_mp3(wav_bytes: bytes, dest: pathlib.Path) -> float:
    import av  # PyAV, pinned in ludens-engine's pixi.toml

    with wave.open(io.BytesIO(wav_bytes)) as w:
        seconds = w.getnframes() / w.getframerate()
    src = av.open(io.BytesIO(wav_bytes))
    out = av.open(str(dest), "w", format="mp3")
    stream = out.add_stream("libmp3lame", rate=44100)
    stream.bit_rate = 112000
    stream.layout = "stereo"
    resampler = av.AudioResampler(format=stream.format, layout="stereo", rate=44100)
    for frame in src.decode(audio=0):
        for f in resampler.resample(frame):
            out.mux(stream.encode(f))
    for f in resampler.resample(None):
        out.mux(stream.encode(f))
    out.mux(stream.encode(None))
    out.close()
    src.close()
    return seconds


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--src", type=pathlib.Path, default=ROOT / "build" / "assets" / "src")
    ap.add_argument("--out", type=pathlib.Path, default=ROOT / "build" / "ember" / "assets")
    ap.add_argument("--list", action="store_true")
    a = ap.parse_args()
    zips: dict[str, zipfile.ZipFile] = {}
    for name in (RETRO, RPG, MUSIC):
        p = a.src / name
        if not p.exists():
            sys.exit(f"ember_audio: {p} is missing; run scripts/fetch_assets.py first")
        zips[name] = zipfile.ZipFile(p)
    if a.list:
        for clip, (arc, stem) in CLIPS.items():
            print(clip, arc, member(zips[arc], stem))
        return 0
    if not CONVERT.exists():
        sys.exit(f"ember_audio: {CONVERT} is missing; run scripts/deps.sh first")
    a.out.mkdir(parents=True, exist_ok=True)
    listing = {"clips": [], "tracks": []}
    total = 0
    for clip, (arc, stem) in CLIPS.items():
        dest = a.out / f"{clip}.lsound"
        subprocess.run([sys.executable, str(CONVERT), str(a.src / arc), member(zips[arc], stem), str(dest)], check=True,
                       stdout=subprocess.DEVNULL)
        info = lsound_info(dest)
        listing["clips"].append({"name": clip, "frames": info["frames"], "peak": info["peak"]})
        total += dest.stat().st_size
    for track, title in TRACKS.items():
        dest = a.out / f"{track}.mp3"
        seconds = encode_mp3(zips[MUSIC].read(f"Juhani Junkala [Retro Game Music Pack] {title}.wav"), dest)
        listing["tracks"].append({"name": track, "seconds": round(seconds, 2), "bytes": dest.stat().st_size})
        total += dest.stat().st_size
    (a.out / "audio.json").write_text(json.dumps(listing, indent=1) + "\n", encoding="utf-8")
    print(f"ember_audio: {len(CLIPS)} clips, {len(TRACKS)} tracks, {total} bytes in {a.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

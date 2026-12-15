// Runs one playground game, built into the engine's shell (scripts/hook_check.py), under node through the `window.game` hook, and
// prints one JSON line per step like the engine's scripts/game_run.mjs: {"tick": N, "hash": "...", "state": {...}}.
// It adds what game_run does not have: a script entry { "tick": T, "configure": [seed, scene] } calls game.configure (that is
// GameMode.reset) before step T, so a reset in the middle of play can be compared with a fresh start (engine #115).
// A configure that throws prints {"tick": T, "error": "..."} and the run goes on.
// engine #390: "audio": {"dir": D, "tick": T} hands every `D/*.lsound` to app_load_audio before step T (-1: right after
// app_set_mode, before configure), and "render": true renders 800 frames of sound (1/60 s at 48 kHz) after each step. The
// last line is then {"audio": {"files", "failed", "waiting_before", "waiting_after", "rms", "peak", "frames"}}, where
// waiting_* is app_audio_waiting's text (the game's events still missing clips) before and after the files.
//   node --experimental-strip-types hook_run.mjs app.wasm host.mjs engine-dir wgpu-dir ma-dir job.json
import { readdirSync, readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const [wasm, hostMjs, engineDir, wgpuDir, maDir, jobFile] = process.argv.slice(2);
const load = (p) => import(pathToFileURL(`${engineDir}/${p}`));
const { bootApp } = await load("scripts/node_app.mjs");
const { createGameHook } = await load("shell/web/game_hook.mjs");
const { keyCode } = await load("shell/web/keys.ts");
const { rt } = await bootApp({ wasm, hostMjs, wgpuDir, maDir });

const job = { ticks: 600, seed: 0, scene: "", script: [], ...JSON.parse(readFileSync(jobFile, "utf8")) };
const [ptr, len] = rt.str_in("#canvas");
const app = rt.call("app_init", ptr, len, 640, 480);
if (app === 0n) throw new Error("app_init returned 0");
if (rt.call("app_set_mode", app, 1) !== 0) throw new Error("app_set_mode failed");
const game = createGameHook({ rt, app, keyCode });

const put = (bytes) => { const p = rt.alloc(Math.max(1, bytes.length)); rt.put(p, bytes); return p; };
const waiting = () => { const n = rt.call("app_audio_waiting", app); return rt.str(rt.call("app_text_ptr", app), n); };
const audio = job.audio ? { files: 0, failed: [], waiting_before: waiting(), waiting_after: null, rms: 0, peak: 0, frames: 0 } : null;
const loadAudio = () => {
  for (const f of readdirSync(job.audio.dir).filter((f) => f.endsWith(".lsound")).sort()) {
    const n = new TextEncoder().encode(f), bytes = readFileSync(`${job.audio.dir}/${f}`);
    if (rt.call("app_load_audio", app, put(n), BigInt(n.length), put(bytes), BigInt(bytes.length)) !== 0) audio.failed.push(f);
    audio.files++;
  }
  audio.waiting_after = waiting();
};
const buf = rt.alloc(800 * 2 * 4);
let sum = 0;
if (audio && job.audio.tick < 0) loadAudio();
game.configure(job.seed, job.scene);

const out = [JSON.stringify({ tick: 0, hash: game.hash(), state: game.state() })];
for (let tick = 0; tick < job.ticks; tick++) {
  if (audio && job.audio.tick === tick) loadAudio();
  for (const e of job.script) {
    if (e.tick !== tick) continue;
    if (e.hold) game.hold(e.hold);
    if (e.release) game.release(e.release);
    if (e.press) game.press(e.press);
    if (e.configure) {
      try {
        game.configure(e.configure[0], e.configure[1]);
        out.push(JSON.stringify({ tick, configured: e.configure, hash: game.hash(), state: game.state() }));
      } catch (err) {
        out.push(JSON.stringify({ tick, error: String(err.message ?? err) }));
      }
    }
  }
  game.step(1, false);
  if (audio) audio.cues = (audio.cues ?? 0) + game.events().length;
  out.push(JSON.stringify({ tick: tick + 1, hash: game.hash(), state: game.state() }));
  if (job.render) {
    if (rt.call("app_audio_render", app, buf, 800) !== 0) throw new Error("app_audio_render failed");
    for (const v of rt.f32(buf, 1600)) { sum += v * v; if (Math.abs(v) > (audio?.peak ?? 0) && audio) audio.peak = Math.abs(v); }
    if (audio) audio.frames += 800;
  }
}
if (audio) {
  audio.rms = audio.frames ? Math.sqrt(sum / (audio.frames * 2)) : 0;
  out.push(JSON.stringify({ audio }));
}
process.stdout.write(out.join("\n") + "\n");

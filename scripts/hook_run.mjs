// Runs one playground game, built into the engine's shell (scripts/hook_check.py), under node through the `window.game` hook, and
// prints one JSON line per step like the engine's scripts/game_run.mjs: {"tick": N, "hash": "...", "state": {...}}.
// It adds what game_run does not have: a script entry { "tick": T, "configure": [seed, scene] } calls game.configure (that is
// GameMode.reset) before step T, so a reset in the middle of play can be compared with a fresh start (engine #115).
// A configure that throws prints {"tick": T, "error": "..."} and the run goes on.
//   node --experimental-strip-types hook_run.mjs app.wasm host.mjs engine-dir wgpu-dir ma-dir job.json
import { readFileSync } from "node:fs";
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
game.configure(job.seed, job.scene);

const out = [JSON.stringify({ tick: 0, hash: game.hash(), state: game.state() })];
for (let tick = 0; tick < job.ticks; tick++) {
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
  out.push(JSON.stringify({ tick: tick + 1, hash: game.hash(), state: game.state() }));
}
process.stdout.write(out.join("\n") + "\n");

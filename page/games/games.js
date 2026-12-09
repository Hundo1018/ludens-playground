// The page of the four acceptance games (docs/skill-games.md): loads games.wasm (app/games_host.mojo) with the engine's
// JavaScript runtime, hands it the chosen game's atlas (?game=delve|hop|bastion|lantern) and the engine's CJK SDF font,
// and runs one frame per animation frame. Plain JavaScript: the page has no build step.
import { instantiate } from "./host.mjs";
import { createImports as wgpuImports } from "./webgpu_host.mjs";
import { Runtime } from "./webgpu_runtime.mjs";
import { loadAsset, stageAsset } from "./assets.mjs";
import { withViewRefs } from "./view_refs.mjs";

const GAMES = [
  ["delve", "地城探險（roguelike）", "方向鍵或 WASD 走一格，空白鍵等一回合，R 換下一個種子重來。"],
  ["hop", "跳台（platformer）", "左右方向鍵或 A、D 跑，空白鍵跳（空中可再跳一次），R 重來。"],
  ["bastion", "塔防（tower defense）", "方向鍵移動游標，空白鍵放塔，R 重來。"],
  ["lantern", "燈塔（visual novel）", "上下方向鍵選擇，空白鍵或 Enter 確定，R 重來。"],
];
const params = new URLSearchParams(location.search);
const pick = Math.max(0, GAMES.findIndex((g) => g[0] === (params.get("game") || "delve")));
const canvas = document.getElementById("canvas");
if (params.has("w") && params.has("h")) { canvas.width = Number(params.get("w")); canvas.height = Number(params.get("h")); }
const stats = (window.host = { frames: 0, error: "", frameMs: 0, app: 0n, rt: null, x: null, atlas: false, font: false, game: GAMES[pick][0] });

const KEYS = { Space: 32, Enter: 257, ArrowRight: 262, ArrowLeft: 263, ArrowDown: 264, ArrowUp: 265, KeyA: 65, KeyD: 68, KeyR: 82, KeyS: 83, KeyW: 87 };
const EV_KEY = 1, ACTION_RELEASE = 0, ACTION_PRESS = 1, ACTION_REPEAT = 2;

const nav = document.getElementById("games");
GAMES.forEach(([id, name], i) => {
  const a = document.createElement("a");
  a.href = "?game=" + id; a.textContent = name;
  if (i === pick) a.className = "on";
  nav.appendChild(a);
});
document.getElementById("help").textContent = GAMES[pick][2];

async function boot() {
  const [layout, enums, bytes, index] = await Promise.all([
    fetch("./webgpu_layout.json").then((r) => r.json()),
    fetch("./webgpu_enum_strings.json").then((r) => r.json()),
    fetch("./games.wasm").then((r) => r.arrayBuffer()),
    fetch("./assets/index.json").then((r) => r.json()),
  ]);
  const wrt = new Runtime(layout, enums);
  const rt = await instantiate(bytes, { libs: [() => ({ env: withViewRefs(wgpuImports(wrt)) })] });
  wrt.attach(rt);
  const x = rt.exports;
  stats.rt = rt; stats.x = x;
  const [sel, len] = rt.str_in("#" + canvas.id);
  const app = x.games_init(sel, len, pick, canvas.width, canvas.height);
  if (app === 0n) throw new Error("games_init failed");
  stats.app = app;
  if (params.has("offscreen")) x.games_offscreen(app, 1); // headless checks: never draw to the canvas
  if (params.has("nohud")) x.games_hud(app, 0);

  const load = (name, call, flag, max) => loadAsset(new URL("./assets/" + name, location.href).href, index[name].sha256, { maxBytes: max }).then((b) => {
    const s = stageAsset(rt, b);
    try { if (call(app, BigInt(s.ptr), BigInt(s.len)) !== 0) throw new Error(name + " was refused"); } finally { s.free(); }
    stats[flag] = true;
  });
  const atlasName = GAMES[pick][0] + ".latlas";
  await load(atlasName, x.games_load_atlas, "atlas", 64 * 1024 * 1024);
  load("NotoSansTC-Regular-24.lfont", x.games_load_font, "font", 16 * 1024 * 1024).catch((e) => { stats.error = "font: " + String(e); });

  const key = (e, action) => {
    const code = KEYS[e.code];
    if (code === undefined) return;
    e.preventDefault();
    x.games_input(app, EV_KEY, code, action === ACTION_PRESS && e.repeat ? ACTION_REPEAT : action, 0, 0, 0);
  };
  addEventListener("keydown", (e) => key(e, ACTION_PRESS));
  addEventListener("keyup", (e) => key(e, ACTION_RELEASE));
  addEventListener("blur", () => x.games_release_input(app));

  let last = performance.now();
  const frame = (now) => {
    try {
      const dt = Math.min(Math.max((now - last) / 1000, 0), 0.1); last = now;
      const t0 = performance.now();
      const r = x.games_frame(app, dt);
      stats.frameMs = performance.now() - t0;
      x.games_set_frame_ms(app, stats.frameMs);
      if (r < 0) throw new Error("games_frame returned " + r);
      if (r === 1) stats.frames++;
      requestAnimationFrame(frame);
    } catch (e) { stats.error = String(e); document.getElementById("log").textContent = String(e); }
  };
  requestAnimationFrame(frame);
}

boot().catch((e) => { stats.error = String(e); document.getElementById("log").textContent = String(e); });

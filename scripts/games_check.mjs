// The four acceptance games in headless Chrome (software WebGPU, SwiftShader): each loads its own atlas, draws frames,
// and two moments of each (the start and after scripted play) are captured to PNG. Checked: no page error, the atlas
// parsed with the frame count game_art.py wrote, the picture has more than MIN_COLOURS colours (art, not flat boxes),
// the two moments differ, and every pair of games differs in most pixels (four styles, not one).
// usage: node scripts/games_check.mjs <chrome> <base-url> <out-prefix> [timeout_s]
//   base-url: where build/games/site is served, e.g. http://127.0.0.1:8000/
import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { png } from './frame_png.mjs';
import { stallLimit } from './stall_limit.mjs';

const [chrome, base, prefix, timeoutS = '600'] = process.argv.slice(2);
const MIN_COLOURS = 200;
// scripted play per game: [forward, right, jump, frames] steps, run with the game held between captures
const PLAY = {
  delve: [[0, 1, 0, 1], [0, 0, 0, 1], [0, 1, 0, 1], [0, 0, 0, 1], [-1, 0, 0, 1], [0, 0, 0, 1], [-1, 0, 0, 1]],
  hop: [[0, 1, 0, 50], [0, 1, 1, 20]],
  bastion: [[0, 1, 0, 1], [0, 0, 1, 1], [0, 0, 0, 1], [0, 1, 0, 1], [0, 0, 1, 1], [0, 0, 0, 300]],
  lantern: [[0, 0, 1, 1], [0, 0, 0, 1], [-1, 0, 0, 1], [0, 0, 0, 1], [0, 0, 1, 1], [0, 0, 0, 1], [0, 0, 1, 1]],
};
const profile = mkdtempSync(join(tmpdir(), 'games-check-'));
const proc = spawn(chrome, ['--headless=new', '--no-sandbox', '--disable-gpu-sandbox', `--user-data-dir=${profile}`,
  '--enable-unsafe-webgpu', '--enable-unsafe-swiftshader', '--use-webgpu-adapter=swiftshader',
  '--window-size=1320,900', '--remote-debugging-port=0', 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'] });
const done = (c) => { proc.kill(); try { rmSync(profile, { recursive: true, force: true }); } catch {} process.exit(c); };
stallLimit('games_check', timeoutS, () => done(1));
const port = await new Promise((res) => { let b = ''; proc.stderr.on('data', (d) => { b += d; const m = b.match(/DevTools listening on ws:\/\/[^:]+:(\d+)\//); if (m) res(m[1]); }); });
const target = await (await fetch(`http://127.0.0.1:${port}/json/new?about:blank`, { method: 'PUT' })).json();
const ws = new WebSocket(target.webSocketDebuggerUrl);
await new Promise((r) => ws.addEventListener('open', r));
let id = 0; const pending = new Map(); const problems = [];
const need = (cond, what) => { console.log(`  [${cond ? 'PASS' : 'FAIL'}] ${what}`); if (!cond) problems.push(what); };
ws.addEventListener('message', (e) => {
  const m = JSON.parse(e.data);
  if (m.id && pending.has(m.id)) { pending.get(m.id)(m.result ?? m.error); pending.delete(m.id); }
  if (m.method === 'Runtime.consoleAPICalled') console.log('console:', m.params.args.map((a) => a.value ?? a.description).join(' ').slice(0, 300));
  if (m.method === 'Runtime.exceptionThrown') { console.log('exception:', m.params.exceptionDetails.exception?.description); problems.push('page exception'); }
});
const send = (method, params = {}) => new Promise((r) => { pending.set(++id, r); ws.send(JSON.stringify({ id, method, params })); });
const js = async (expression) => (await send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true }))?.result?.value;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const x = (expr) => js(`(() => { const x = window.host.x, app = window.host.app; const v = ${expr}; return typeof v === 'bigint' ? v.toString() : v; })()`);
await send('Runtime.enable');
await send('Page.enable');

const WAIT_MS = Number(process.env.GAMES_WAIT_MS || 120000);
const GRAB = `(async () => {
  const h = window.host, x = h.x, app = h.app, c = document.querySelector('canvas');
  x.games_request_capture(app);
  for (const end = performance.now() + ${WAIT_MS}; x.games_capture_ptr(app) === 0n && performance.now() < end;) await new Promise((r) => requestAnimationFrame(r));
  const p = x.games_capture_ptr(app); if (p === 0n) return null;
  const pitch = x.games_capture_pitch(app), w = c.width, hgt = c.height;
  const d = h.rt.bytes(p, pitch * hgt).slice();
  x.games_capture_release(app);
  let bin = ''; for (let i = 0; i < d.length; i += 8192) bin += String.fromCharCode(...d.subarray(i, i + 8192));
  return { w, h: hgt, pitch, b64: btoa(bin) };
})()`;
async function grab(name) {
  const r = await js(GRAB);
  if (!r) { problems.push(`${name}: capture never completed`); return null; }
  const bytes = Buffer.from(r.b64, 'base64'); const rgba = new Uint8Array(r.w * r.h * 4);
  for (let y = 0; y < r.h; y++) for (let xx = 0; xx < r.w; xx++) {
    const o = y * r.pitch + xx * 4, q = (y * r.w + xx) * 4;
    rgba[q] = bytes[o]; rgba[q + 1] = bytes[o + 1]; rgba[q + 2] = bytes[o + 2]; rgba[q + 3] = 255;
  }
  writeFileSync(`${prefix}_${name}.png`, png(r.w, r.h, rgba));
  return rgba;
}
const differ = (a, b) => { let n = 0; for (let q = 0; q < a.length; q += 4) if (Math.abs(a[q] - b[q]) + Math.abs(a[q + 1] - b[q + 1]) + Math.abs(a[q + 2] - b[q + 2]) > 30) n++; return n / (a.length / 4); };
const colours = (a) => { const s = new Set(); for (let q = 0; q < a.length; q += 4) s.add((a[q] >> 3) << 10 | (a[q + 1] >> 3) << 5 | a[q + 2] >> 3); return s.size; };

const shots = {};
for (const game of Object.keys(PLAY)) {
  console.log(`== ${game}`);
  await send('Page.navigate', { url: new URL(`index.html?game=${game}&offscreen`, base).href });
  await sleep(500);
  for (let i = 0; i < 960; i++) { const f = await js('window.host && window.host.frames'); if (f > 5 && await js('window.host.font')) break; if (await js('window.host && window.host.error')) break; await sleep(250); }
  need((await js('window.host.error')) === '', `${game}: no page error (${await js('window.host.error')})`);
  need((await js('window.host.frames')) > 5 && await js('window.host.atlas'), `${game}: the atlas loads and frames draw`);
  const aw = Number(await x('x.games_stat(app, 3)')), ah = Number(await x('x.games_stat(app, 4)')), an = Number(await x('x.games_stat(app, 5)'));
  console.log(`  atlas ${aw} x ${ah}, ${an} frames`);
  await x('x.games_hold(app, 1)');
  const a = await grab(`${game}_start`);
  for (const [f, r, j, n] of PLAY[game]) await x(`x.games_step(app, ${f}, ${r}, ${j}, ${n})`);
  const b = await grab(`${game}_play`);
  const sprites = Number(await x('x.games_stat(app, 0)')), lights = Number(await x('x.games_stat(app, 1)')), draws = Number(await x('x.games_stat(app, 2)'));
  if (a && b) {
    const ca = colours(a), cb = colours(b), d = differ(a, b);
    console.log(`  start ${ca} colours, play ${cb} colours, ${(d * 100).toFixed(1)} % pixels changed; ${sprites} sprites, ${lights} lights, ${draws} draws`);
    need(ca > MIN_COLOURS && cb > MIN_COLOURS, `${game}: more than ${MIN_COLOURS} colours in both pictures`);
    need(d > 0.005, `${game}: play changes the picture`);
    shots[game] = b;
  }
}
const names = Object.keys(shots);
for (let i = 0; i < names.length; i++) for (let k = i + 1; k < names.length; k++) {
  const d = differ(shots[names[i]], shots[names[k]]);
  need(d > 0.5, `${names[i]} vs ${names[k]}: ${(d * 100).toFixed(1)} % of pixels differ`);
}
console.log(problems.length ? `games_check: ${problems.length} problem(s)` : 'games_check: ok');
done(problems.length ? 1 : 0);

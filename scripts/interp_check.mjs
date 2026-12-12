// ludens-engine#126 on the web host: the page runs the world on the engine's loop (60 Hz ticks) and draws between the
// last two ticks, so on a display faster than 60 Hz the camera and the player move in every drawn frame.
// Headless Chrome on a software WebGPU adapter. Each case is a fresh page with ?offscreen&bench (every frame drawn),
// ?fixeddt=144 (every frame advances 1/144 s: a 144 Hz display's ticks and alphas, whatever the real frame time) and
// ?drawnlog (the page keeps each frame's playground_host_drawn values). The player walks forward with W.
// usage: node scripts/interp_check.mjs <chrome> <base url, no query> [timeout_s] [crowd sizes, comma separated]
// Per case it prints the frames where the drawn camera or the drawn player did not move, the ticks per frame, and the
// cost: ns spent interpolating in the draw (scene, player, camera, figure, town, crowd) and ns in the loop's advance.
// Checks: with interpolation no walking frame leaves the camera or the player where it was; without it some do (the
// frames that ran no tick), so the check would see a regression to the old drawing.
import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const [chrome, base, timeoutS = '900', crowdArg = '0,100,2000'] = process.argv.slice(2);
const crowds = crowdArg.split(',').map(Number);
const HZ = 144;
const FRAMES = 300; // measured frames per case, after SETTLE frames of walking
const SETTLE = 30;
const EPS = 1e-6; // metres: a drawn position that moved less than this did not move
const profile = mkdtempSync(join(tmpdir(), 'interp-check-'));
const proc = spawn(chrome, ['--headless=new', '--no-sandbox', '--disable-gpu-sandbox', `--user-data-dir=${profile}`,
  '--enable-unsafe-webgpu', '--enable-unsafe-swiftshader', '--use-webgpu-adapter=swiftshader',
  '--window-size=960,600', '--remote-debugging-port=0', 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'] });
const problems = [];
const done = (c) => { proc.kill(); try { rmSync(profile, { recursive: true, force: true }); } catch {} process.exit(c); };
setTimeout(() => { console.log('interp-check: timed out'); done(1); }, Number(timeoutS) * 1000);
const need = (cond, what) => { console.log(`  [${cond ? 'PASS' : 'FAIL'}] ${what}`); if (!cond) problems.push(what); };
const port = await new Promise((res) => { let b = ''; proc.stderr.on('data', (d) => { b += d; const m = b.match(/DevTools listening on ws:\/\/[^:]+:(\d+)\//); if (m) res(m[1]); }); });
const target = await (await fetch(`http://127.0.0.1:${port}/json/new?about:blank`, { method: 'PUT' })).json();
const ws = new WebSocket(target.webSocketDebuggerUrl);
await new Promise((r) => ws.addEventListener('open', r));
let id = 0; const pending = new Map();
ws.addEventListener('message', (e) => { const m = JSON.parse(e.data); if (m.id && pending.has(m.id)) { pending.get(m.id)(m.result ?? m.error); pending.delete(m.id); } });
const send = (method, params = {}) => new Promise((r) => { pending.set(++id, r); ws.send(JSON.stringify({ id, method, params })); });
const js = async (expression) => (await send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true }))?.result?.value;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const key = (type, code) => js(`window.dispatchEvent(new KeyboardEvent('${type}', { code: '${code}', bubbles: true }))`);
const quantile = (xs, q) => { const s = [...xs].sort((a, b) => a - b); return s.length ? s[Math.min(s.length - 1, Math.floor(q * s.length))] : 0; };
const mean = (xs) => (xs.length ? xs.reduce((a, b) => a + b, 0) / xs.length : 0);

await send('Runtime.enable');
await send('Page.enable');

async function run(crowd, interp) {
  let q = `?offscreen&bench&fixeddt=${HZ}&drawnlog`;
  if (crowd > 0) q += `&crowd=${crowd}`;
  if (!interp) q += '&nointerp';
  await send('Page.navigate', { url: base + q });
  await sleep(500);
  for (let i = 0; i < 1800; i++) { if ((await js('window.host && window.host.assets')) >= 5 && (await js('window.host.frames')) >= 10) break; await sleep(100); }
  const err = await js('window.host && window.host.error');
  need(!err, `crowd ${crowd}, interpolation ${interp ? 'on' : 'off'}: the page starts without error (${err || 'none'})`);
  await key('keydown', 'KeyW');
  const start = await js('window.host.drawn.length');
  for (let i = 0; i < 3000; i++) { if ((await js('window.host.drawn.length')) >= start + SETTLE + FRAMES + 1) break; await sleep(50); }
  await key('keyup', 'KeyW');
  const rows = (await js(`window.host.drawn.slice(${start + SETTLE}, ${start + SETTLE + FRAMES + 1})`)) || [];
  const moved = (r0, r1, o) => Math.hypot(r1[o] - r0[o], r1[o + 1] - r0[o + 1], r1[o + 2] - r0[o + 2]) >= EPS;
  let camStill = 0; let playerStill = 0;
  for (let i = 1; i < rows.length; i++) {
    if (!moved(rows[i - 1], rows[i], 0)) camStill++;
    if (!moved(rows[i - 1], rows[i], 3)) playerStill++;
  }
  const n = rows.length - 1;
  const ticks = rows.slice(1).reduce((a, r) => a + r[8], 0);
  const interpNs = rows.slice(1).map((r) => r[6]);
  const advNs = rows.slice(1).map((r) => r[9]);
  const advTick = rows.slice(1).filter((r) => r[8] > 0).map((r) => r[9]);
  const walked = rows.length > 1 ? Math.hypot(rows[n][3] - rows[0][3], rows[n][5] - rows[0][5]) : 0;
  return { crowd, interp, n, camStill, playerStill, ticks, walked, interpNs, advNs, advTick };
}

const results = [];
for (const crowd of crowds) {
  for (const interp of [false, true]) {
    const r = await run(crowd, interp);
    results.push(r);
    console.log(`crowd ${crowd}, interpolation ${interp ? 'on ' : 'off'}: ${r.n} frames at ${HZ} Hz, ${r.ticks} ticks, walked ${r.walked.toFixed(2)} m; ` +
      `camera still in ${r.camStill}, player still in ${r.playerStill}; ` +
      `interpolation ns per frame median ${quantile(r.interpNs, 0.5).toFixed(0)}, p95 ${quantile(r.interpNs, 0.95).toFixed(0)}, mean ${mean(r.interpNs).toFixed(0)}; ` +
      `advance ns per frame mean ${mean(r.advNs).toFixed(0)}, on tick frames median ${quantile(r.advTick, 0.5).toFixed(0)}`);
  }
}
for (const r of results) {
  const tag = `crowd ${r.crowd}, interpolation ${r.interp ? 'on' : 'off'}`;
  need(r.n === FRAMES, `${tag}: ${FRAMES} frames measured (${r.n})`);
  need(r.walked > 1.0, `${tag}: the player walks (${r.walked.toFixed(2)} m)`);
  need(Math.abs(r.ticks - (FRAMES * 60) / HZ) <= 2, `${tag}: 60 ticks a second at ${HZ} Hz (${r.ticks} ticks in ${FRAMES} frames)`);
  if (r.interp) {
    need(r.camStill === 0 && r.playerStill === 0, `${tag}: the camera and the player move in every frame (still: camera ${r.camStill}, player ${r.playerStill})`);
  } else {
    need(r.playerStill > 0, `${tag}: the latest tick drawn as it is leaves the player still in frames without a tick (${r.playerStill})`);
  }
}
{ const pageErr = await js('window.host.error'); need(pageErr === '', `no page error (${pageErr || 'none'})`); }
console.log(problems.length ? `interp-check: FAIL\n  ${problems.join('\n  ')}` : 'interp-check: PASS');
done(problems.length ? 1 : 0);

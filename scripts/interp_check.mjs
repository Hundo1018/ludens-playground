// ludens-engine#126 on the web host: the page runs the world on the engine's loop (60 Hz ticks) and draws between the
// last two ticks, so on a display faster than 60 Hz the camera and the player move in every drawn frame.
// Headless Chrome on a software WebGPU adapter. Each case is a fresh page with ?offscreen&bench (every frame drawn),
// ?fixeddt=144 (every frame advances 1/144 s: a 144 Hz display's ticks and alphas, whatever the real frame time) and
// ?drawnlog (the page keeps each frame's playground_host_drawn values). The player walks forward with W.
// usage: node scripts/interp_check.mjs <chrome> <base url, no query> [timeout_s] [crowd sizes, comma separated; a size
// ending in w runs that crowd in the Worker (?crowdworker, #146)]
// Per case it prints the frames where the drawn camera or the drawn player did not move, the ticks per frame, and the
// cost: ns spent interpolating in the draw (scene, player, camera, figure, town, crowd) and ns in the loop's advance.
// Checks: with interpolation no walking frame leaves the camera or the player where it was; without it some do (the
// frames that ran no tick), so the check would see a regression to the old drawing. With a crowd, the same for the
// crowd's drawn positions (their sums, playground_host_drawn 10 and 11), in the page's crowd and in the Worker's.
import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { stallLimit } from './stall_limit.mjs';

const [chrome, base, timeoutS = '900', crowdArg = '0,100,2000'] = process.argv.slice(2);
const crowds = crowdArg.split(',').map((c) => ({ n: Number(c.replace('w', '')), worker: c.endsWith('w') }));
const HZ = 144;
const FRAMES = 300; // measured frames per case, after SETTLE frames of walking
const SETTLE = 30;
const EPS = 1e-6; // metres: a drawn position that moved less than this did not move
const problems = [];
let proc = null; let profile = null;
const stop = () => { if (proc) proc.kill(); if (profile) { try { rmSync(profile, { recursive: true, force: true }); } catch {} } proc = null; profile = null; };
const done = (c) => { stop(); process.exit(c); };
stallLimit('interp-check', timeoutS, () => done(1));
const need = (cond, what) => { console.log(`  [${cond ? 'PASS' : 'FAIL'}] ${what}`); if (!cond) problems.push(what); };
// one browser per case (#146): with five pages in one tab, CI stalled in the sixth (100 members in the Worker,
// interpolation on) until the 1,500 s limit; with a fresh tab per case in one browser it stalled in the second. Each
// case now starts its own Chrome with its own profile, and a DevTools call that gets no answer in CALL_S seconds is
// reported with its method instead of waiting for the global limit.
const CALL_S = 180;
let ws = null;
let id = 0; const pending = new Map();
let current = '';
async function openBrowser() {
  if (ws) ws.close();
  stop();
  pending.clear();
  profile = mkdtempSync(join(tmpdir(), 'interp-check-'));
  proc = spawn(chrome, ['--headless=new', '--no-sandbox', '--disable-gpu-sandbox', `--user-data-dir=${profile}`,
    '--enable-unsafe-webgpu', '--enable-unsafe-swiftshader', '--use-webgpu-adapter=swiftshader',
    '--window-size=960,600', '--remote-debugging-port=0', 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'] });
  const p = proc;
  const port = await new Promise((res) => { let b = ''; p.stderr.on('data', (d) => { b += d; const m = b.match(/DevTools listening on ws:\/\/[^:]+:(\d+)\//); if (m) res(m[1]); }); });
  const target = await (await fetch(`http://127.0.0.1:${port}/json/new?about:blank`, { method: 'PUT' })).json();
  ws = new WebSocket(target.webSocketDebuggerUrl);
  await new Promise((r) => ws.addEventListener('open', r));
  ws.addEventListener('message', (e) => { const m = JSON.parse(e.data); if (m.id && pending.has(m.id)) { pending.get(m.id)(m.result ?? m.error); pending.delete(m.id); } });
  await send('Runtime.enable');
  await send('Page.enable');
}
const send = (method, params = {}) => new Promise((r) => {
  const n = ++id;
  const t = setTimeout(() => { if (pending.has(n)) { pending.delete(n); need(false, `${current}: DevTools ${method} got no answer in ${CALL_S} s`); r(undefined); } }, CALL_S * 1000);
  pending.set(n, (v) => { clearTimeout(t); r(v); });
  ws.send(JSON.stringify({ id: n, method, params }));
});
const js = async (expression) => (await send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true }))?.result?.value;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const key = (type, code) => js(`window.dispatchEvent(new KeyboardEvent('${type}', { code: '${code}', bubbles: true }))`);
const quantile = (xs, q) => { const s = [...xs].sort((a, b) => a - b); return s.length ? s[Math.min(s.length - 1, Math.floor(q * s.length))] : 0; };
const mean = (xs) => (xs.length ? xs.reduce((a, b) => a + b, 0) / xs.length : 0);

async function run(c, interp) {
  const crowd = c.n + (c.worker ? ' (worker)' : '');
  let q = `?offscreen&bench&fixeddt=${HZ}&drawnlog`;
  if (c.n > 0) q += `&crowd=${c.n}`;
  q += c.worker ? '&crowdworker' : '&crowdmain'; // W11: the thread is fixed; the page would pick it by count
  if (!interp) q += '&nointerp';
  current = `crowd ${crowd}, interpolation ${interp ? 'on' : 'off'}`;
  await openBrowser();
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
  let camStill = 0; let playerStill = 0; let crowdStill = 0;
  // #146: the skinned poses (slot 15 the three characters' palette hash, 16-18 the crowd's, the town's and the IK men's
  // palette sums); the same value in two frames is a pose that did not move
  const poseStill = { chars: 0, crowd: 0, town: 0, ik: 0 };
  const poseSlots = { chars: 15, crowd: 16, town: 17, ik: 18 };
  // a group counts in a pair of frames only when both drew it (the crowd can be out of view: its sum is then 0)
  const posePairs = { chars: 0, crowd: 0, town: 0, ik: 0 };
  for (let i = 1; i < rows.length; i++) {
    if (!moved(rows[i - 1], rows[i], 0)) camStill++;
    if (!moved(rows[i - 1], rows[i], 3)) playerStill++;
    for (const [g, o] of Object.entries(poseSlots)) {
      if (rows[i][o] === 0 || rows[i - 1][o] === 0) continue;
      posePairs[g]++;
      if (rows[i][o] === rows[i - 1][o]) poseStill[g]++;
    }
    if (Math.hypot(rows[i][10] - rows[i - 1][10], rows[i][11] - rows[i - 1][11]) < EPS) {
      crowdStill++;
      if (c.worker && interp) console.log(`  still frame ${i}: wanted time ${rows[i][12].toFixed(3)}, drawn time ${rows[i][14].toFixed(3)}, latest reply at tick ${rows[i][13]}, alpha ${rows[i][7].toFixed(3)}`);
    }
  }
  const n = rows.length - 1;
  const ticks = rows.slice(1).reduce((a, r) => a + r[8], 0);
  const interpNs = rows.slice(1).map((r) => r[6]);
  const advNs = rows.slice(1).map((r) => r[9]);
  const advTick = rows.slice(1).filter((r) => r[8] > 0).map((r) => r[9]);
  const walked = rows.length > 1 ? Math.hypot(rows[n][3] - rows[0][3], rows[n][5] - rows[0][5]) : 0;
  const crowdRows = await js('window.host.crowdRows || 0');
  return { crowd, hasCrowd: c.n > 0, worker: c.worker, interp, n, camStill, playerStill, crowdStill, poseStill, posePairs, crowdRows, ticks, walked, interpNs, advNs, advTick };
}

const results = [];
for (const crowd of crowds) {
  for (const interp of [false, true]) {
    const r = await run(crowd, interp);
    results.push(r);
    console.log(`crowd ${r.crowd}, interpolation ${interp ? 'on ' : 'off'}: ${r.n} frames at ${HZ} Hz, ${r.ticks} ticks, walked ${r.walked.toFixed(2)} m; ` +
      `camera still in ${r.camStill}, player still in ${r.playerStill}, crowd still in ${r.hasCrowd ? r.crowdStill : '-'}${r.worker ? ` (worker replies ${r.crowdRows})` : ''}; ` +
      `poses still in: ${Object.keys(r.poseStill).map((g) => `${g} ${r.poseStill[g]} of ${r.posePairs[g]}`).join(', ')}; ` +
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
    if (r.hasCrowd) need(r.crowdStill === 0, `${tag}: the crowd moves in every frame (still in ${r.crowdStill})`);
    need(r.posePairs.chars === r.n && r.posePairs.town === r.n && r.posePairs.ik === r.n, `${tag}: the characters, the town and the IK men are drawn in every frame (${JSON.stringify(r.posePairs)})`);
    if (r.hasCrowd) need(r.posePairs.crowd >= 30, `${tag}: the crowd's poses are drawn in 30 frame pairs or more (${r.posePairs.crowd})`);
    for (const g of Object.keys(r.poseStill)) need(r.poseStill[g] === 0, `${tag}: the ${g} poses change in every frame they are drawn (still in ${r.poseStill[g]} of ${r.posePairs[g]})`);
  } else {
    need(r.poseStill.chars > 0, `${tag}: a held 30 fps clip frame leaves the characters' pose still in some frames (${r.poseStill.chars})`);
    need(r.playerStill > 0, `${tag}: the latest tick drawn as it is leaves the player still in frames without a tick (${r.playerStill})`);
    if (r.hasCrowd) need(r.crowdStill > 0, `${tag}: the crowd drawn as it is stands still in frames without a step (${r.crowdStill})`);
  }
}
{ const pageErr = await js('window.host.error'); need(pageErr === '', `no page error (${pageErr || 'none'})`); }
console.log(problems.length ? `interp-check: FAIL\n  ${problems.join('\n  ')}` : 'interp-check: PASS');
done(problems.length ? 1 : 0);

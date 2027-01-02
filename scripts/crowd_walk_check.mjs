// How the page's crowd walks (#183): every member faces the way it goes, and a foot on the ground stays where it is.
// Headless Chrome on a software WebGPU adapter, one 60 Hz tick a frame (?fixeddt=60), everything read from what is drawn:
// playground_host_crowd_probe gives each member's position, heading and one skinned vertex per joint (app/crowd_probe.mojo).
// usage: node scripts/crowd_walk_check.mjs <chrome> <base url, no query> [timeout_s per run] [runs: members and thread, 64main,2000worker]
//        [frames] [report only: 1]
// Checks, per run, over all members in view:
//   - facing: the way a walking member goes is within FACING_DEG of its heading, for FACING_SHARE of the member-frames;
//   - feet: of the heels and balls of the two soles, the one that stays lowest over WINDOW frames, when it stays at its
//     height (it is planted, not lifted or put down), moves over the floor at SLIDE_MEDIAN of the walking speed or less in
//     the median, and at SLIDE_P95 or less in 95 % of the member-frames. Over WINDOW frames and not one, because the poses
//     are about 1 cm of way apart (app/gait.mojo POSES): a planted foot is drawn up to half of that to either side, which
//     does not add up, but is 0.3 m/s from one frame to the next. Not zero: the clip's own planted foot is not quite still,
//     and a member that turns turns on its foot.
import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const [chrome, base, timeoutS = '600', runs = '64main,2000worker', framesArg = '300', reportOnly = ''] = process.argv.slice(2);
const HEAD = 6; // app/crowd_probe.mojo PROBE_HEAD
const SOLES = 4; // the first vertices: heel and ball of each foot
const WINDOW = 6; // frames: 0.1 s
const LIFT = 0.01; // metres a planted vertex may rise or sink within the window
const SPEED = 1.4; // app/crowd.mojo
const FACING_DEG = 15;
const FACING_SHARE = 0.99;
const SLIDE_MEDIAN = 0.1;
const SLIDE_P95 = 0.25;
const problems = [];
let proc = null; let profile = null; let ws = null;
const stop = () => { if (proc) proc.kill(); if (profile) { try { rmSync(profile, { recursive: true, force: true }); } catch {} } proc = null; profile = null; };
const done = (c) => { stop(); process.exit(c); };
let timer = null;
const arm = (what) => { clearTimeout(timer); timer = setTimeout(() => { console.log(`crowd-walk-check: ${what} timed out after ${timeoutS} s`); done(1); }, Number(timeoutS) * 1000); };
const need = (cond, what) => { console.log(`  [${cond ? 'PASS' : 'FAIL'}] ${what}`); if (!cond) problems.push(what); };
let id = 0; const pending = new Map();
const send = (method, params = {}) => new Promise((r) => { const n = ++id; pending.set(n, r); ws.send(JSON.stringify({ id: n, method, params })); });
const js = async (expression) => {
  const r = await send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
  if (r?.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text);
  return r?.result?.value;
};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function openBrowser() {
  if (ws) ws.close();
  stop();
  pending.clear();
  profile = mkdtempSync(join(tmpdir(), 'crowd-walk-check-'));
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

// Runs in the page: histograms of the angle between way and heading (degrees) and of the planted vertex's speed (mm/s), so
// that the numbers of 600,000 member-frames need not be sent back.
const collect = (members, frames) => `(async () => {
  const h = window.host, x = h.x, app = h.app, rt = h.rt;
  x.playground_host_crowd_probe(app, 1);
  const next = async (f) => { while (h.frames <= f && !h.error) await new Promise((r) => requestAnimationFrame(r)); if (h.error) throw new Error(h.error); };
  await next(h.frames + 30);  // past the start, from standing to walking
  const n = ${members}, stride = x.playground_host_crowd_probe_stride(app);
  const read = () => new Float32Array(rt.bytes(x.playground_host_crowd_probe_ptr(app), n * stride * 4).slice().buffer);
  let windows = 0;
  const facing = new Array(181).fill(0), slide = new Array(4001).fill(0);
  const past = [];
  let way = 0, seen = 0;
  for (let f = 0; f < ${frames}; f++) {
    await next(h.frames);
    const cur = read();
    past.push(cur);
    if (past.length <= ${WINDOW}) continue;
    const prev = past[${WINDOW} - 1], from = past[0];
    for (let k = 0; k < n; k++) {
      const o = k * stride;
      const dx = cur[o + 1] - prev[o + 1], dz = cur[o + 2] - prev[o + 2], d = Math.hypot(dx, dz);
      way += d; seen++;
      if (d > 0.2 / 60) {
        const c = (dx * cur[o + ${HEAD} - 2] + dz * cur[o + ${HEAD} - 1]) / d;
        facing[Math.round(Math.acos(Math.min(1, Math.max(-1, c))) * 180 / Math.PI)]++;
      }
      if (past.some((p) => p[o + 3] < 0)) continue;
      let low = -1, y = 1e9;  // the sole vertex that stays lowest
      for (let j = 0; j < ${SOLES}; j++) {
        const q = o + ${HEAD} + 3 * j, at = Math.max(...past.map((p) => p[q + 1]));
        if (at < y) { y = at; low = q; }
      }
      windows++;
      const ys = past.map((p) => p[low + 1]);
      if (Math.max(...ys) - Math.min(...ys) > ${LIFT}) continue;
      slide[Math.min(4000, Math.round(Math.hypot(cur[low] - from[low], cur[low + 2] - from[low + 2]) * 60000 / ${WINDOW}))]++;
    }
    past.shift();
  }
  x.playground_host_crowd_probe(app, 0);
  return { facing, slide, windows, speed: way / seen * 60, thread: h.crowdThread };
})()`;

const quantile = (hist, q) => { const all = hist.reduce((a, b) => a + b, 0); let sum = 0; for (let i = 0; i < hist.length; i++) { sum += hist[i]; if (sum >= q * all) return i; } return hist.length; };
for (const run of runs.split(',')) {
  const [, members, thread] = run.match(/^(\d+)(main|worker)$/);
  arm(run);
  await openBrowser();
  await send('Page.navigate', { url: `${base}?offscreen&bench&fixeddt=60&w=320&h=180&crowd=${members}&crowd${thread}` });
  for (let i = 0; i < 1800; i++) { if ((await js('window.host && window.host.assetsDone && window.host.frames')) >= 10 || (await js('window.host && window.host.error'))) break; await sleep(100); }
  let failed = '';
  const r = await js(collect(Number(members), Number(framesArg))).catch((e) => { failed = String(e); });
  need(!!r, `${run}: the run ends (${failed || 'no page error'})`);
  if (!r) continue;
  const count = r.facing.reduce((a, b) => a + b, 0);
  const ahead = r.facing.slice(0, FACING_DEG + 1).reduce((a, b) => a + b, 0) / count;
  const median = quantile(r.slide, 0.5) / 1000, p95 = quantile(r.slide, 0.95) / 1000;
  console.log(`${run}: ${members} members (${r.thread}), ${framesArg} frames, ${r.speed.toFixed(3)} m/s on average; heading off the way: median ${quantile(r.facing, 0.5)}, 99 % within ${quantile(r.facing, 0.99)} degrees; planted foot (${(100 * r.slide.reduce((a, b) => a + b, 0) / r.windows).toFixed(0)} % of the windows): median ${median.toFixed(3)}, 95 % within ${p95.toFixed(3)} m/s`);
  need(ahead >= FACING_SHARE, `${run}: ${(100 * ahead).toFixed(2)} % walk within ${FACING_DEG} degrees of their heading (${100 * FACING_SHARE} % or more)`);
  need(median <= SLIDE_MEDIAN * SPEED, `${run}: the planted foot slides at ${median.toFixed(3)} m/s in the median (${(SLIDE_MEDIAN * SPEED).toFixed(3)} or less)`);
  need(p95 <= SLIDE_P95 * SPEED, `${run}: at ${p95.toFixed(3)} m/s or less for 95 % (${(SLIDE_P95 * SPEED).toFixed(3)} or less)`);
}
console.log(problems.length ? `crowd-walk-check: FAIL\n  ${problems.join('\n  ')}` : 'crowd-walk-check: PASS');
done(problems.length && !reportOnly ? 1 : 0);

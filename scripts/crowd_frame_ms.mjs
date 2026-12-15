// W11 measurement: the page's own frame time (window.host.frameMs: crowdWorkerFrame + playground_host_frame, the HUD's
// number, GPU work excluded) with the crowd off, stepped on the page, and stepped in the Worker. A fresh page per case,
// headless Chrome with software WebGPU, ?offscreen&bench (draw every frame). The page's timer is coarsened to 0.1 ms (no cross-origin isolation),
// so the mean over many frames is reported next to the median.
// usage: node scripts/crowd_frame_ms.mjs <chrome> <base-url> <counts, comma-separated> [samples=300] [modes=off,main,worker]
import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const [chrome, base, countsArg, samplesArg = '300', modesArg = 'off,main,worker'] = process.argv.slice(2);
const counts = countsArg.split(',').map(Number);
const samples = Number(samplesArg);
const modes = modesArg.split(',');
const profile = mkdtempSync(join(tmpdir(), 'crowd-frame-ms-'));
const proc = spawn(chrome, ['--headless=new', '--no-sandbox', '--disable-gpu-sandbox', `--user-data-dir=${profile}`,
  '--enable-unsafe-webgpu', '--enable-unsafe-swiftshader', '--use-webgpu-adapter=swiftshader',
  '--window-size=960,600', '--remote-debugging-port=0', 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'] });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const finish = (c) => { proc.kill(); try { rmSync(profile, { recursive: true, force: true }); } catch {} process.exit(c); };
const port = await new Promise((res) => { let b = ''; proc.stderr.on('data', (d) => { b += d; const m = b.match(/DevTools listening on ws:\/\/[^:]+:(\d+)\//); if (m) res(m[1]); }); });
const target = await (await fetch(`http://127.0.0.1:${port}/json/new?about:blank`, { method: 'PUT' })).json();
const ws = new WebSocket(target.webSocketDebuggerUrl);
await new Promise((r) => ws.addEventListener('open', r));
let id = 0; const pending = new Map();
ws.addEventListener('message', (e) => { const m = JSON.parse(e.data); if (m.id && pending.has(m.id)) { pending.get(m.id)(m.result ?? m.error); pending.delete(m.id); } });
const send = (method, params = {}) => new Promise((r) => { pending.set(++id, r); ws.send(JSON.stringify({ id, method, params })); });
// every page call has a deadline, so a page that stops answering ends the run with a message instead of hanging it
const js = async (expression, ms = 180000) => {
  const r = await Promise.race([send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true }), sleep(ms).then(() => 'timeout')]);
  if (r === 'timeout') { console.log(`page call timed out after ${ms / 1000} s: ${expression.slice(0, 80)}`); finish(1); }
  return r?.result?.value;
};
await send('Runtime.enable');
await send('Page.enable');

// one sample per drawn frame, collected on the page
const COLLECT = (n) => `(async () => {
  const out = []; let last = window.host.frames; const end = performance.now() + 120000;
  while (out.length < ${n} && performance.now() < end) {
    await new Promise((r) => requestAnimationFrame(r));
    if (window.host.frames !== last) { last = window.host.frames; out.push(window.host.frameMs); }
  }
  return out;
})()`;
const stat = (v) => {
  const s = [...v].sort((a, b) => a - b);
  const q = (p) => s[Math.min(s.length - 1, Math.floor(p * s.length))];
  return { median: q(0.5), p90: q(0.9), mean: v.reduce((a, b) => a + b, 0) / v.length };
};

const rows = [];
for (const n of counts) {
  for (const mode of modes) {
    const q = mode === 'off' ? '' : `&crowd=${n}${mode === 'worker' ? '&crowdworker' : '&crowdmain'}`; // W11: thread fixed, not by count
    console.error(`case: ${n} members, ${mode}`);
    await send('Page.navigate', { url: `${base}?offscreen&bench${q}` });
    let ok = false;
    for (let i = 0; i < 600; i++) { if ((await js('window.host && window.host.frames')) > 60) { ok = true; break; } await sleep(100); }
    const err = await js('window.host && window.host.error');
    if (!ok || err) { console.log(`n=${n} ${mode}: page did not reach 60 frames (${err})`); rows.push([n, mode, null]); continue; }
    if (mode === 'worker' && !(await js('window.host.crowdWorker === true'))) { console.log(`n=${n} worker: the worker did not start`); rows.push([n, mode, null]); continue; }
    const v = await js(COLLECT(samples));
    if (!v || v.length < samples) console.log(`n=${n} ${mode}: ${v ? v.length : 0} of ${samples} frames in 120 s`);
    if (!v || v.length === 0) { rows.push([n, mode, null]); continue; }
    const drawn = await js('[0, 1, 2].map((t) => window.host.x.playground_host_crowd_tiers(window.host.app, t)).reduce((a, b) => a + b, 0)');
    rows.push([n, mode, { ...stat(v), drawn }]);
  }
}
// the crowd step alone on the page's main thread: what the Worker takes off it per frame (one tick per frame)
await send('Page.navigate', { url: `${base}?offscreen` });
for (let i = 0; i < 600; i++) { if ((await js('window.host && window.host.frames')) > 10) break; await sleep(100); }
// (a fresh crowd stepped 600 ticks minus one stepped 0 ticks, so the build of the crowd is not counted)
console.log('| members | crowd step on the main thread, ms per tick |');
console.log('|---:|---:|');
for (const n of counts) {
  console.error(`step probe: ${n} members`);
  const time = (t) => js(`(() => { const t0 = performance.now(); window.host.x.playground_host_crowd_hash_after(window.host.app, ${n}, ${t}); return performance.now() - t0; })()`);
  const t0 = await time(0), t600 = await time(600);
  console.log(`| ${n} | ${((t600 - t0) / 600).toFixed(3)} |`);
}
console.log('');
console.log(`| members | mode | drawn last frame | median ms | mean ms | p90 ms |`);
console.log(`|---:|---|---:|---:|---:|---:|`);
for (const [n, mode, s] of rows) {
  if (!s) { console.log(`| ${n} | ${mode} | - | - | - | - |`); continue; }
  console.log(`| ${n} | ${mode} | ${s.drawn} | ${s.median.toFixed(2)} | ${s.mean.toFixed(3)} | ${s.p90.toFixed(2)} |`);
}
finish(0);

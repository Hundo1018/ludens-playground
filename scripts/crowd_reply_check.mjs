// The Worker's crowd at long frames and late replies (#179): no frame moves it farther than the time that passed, or than
// two steps when the replies are late, and it never goes back.
// usage: node scripts/crowd_reply_check.mjs <chrome> <base url, no query> [timeout_s per page=300] [parts=200,2000,late] [report only: 1]
// Time is the world's own: the ticks each frame ran plus the change of the loop's alpha (playground_host_drawn 8 and 7),
// not the crowd's drawn time. The positions are the drawn ones of every member (playground_host_crowd_probe 2).
// Part 1, 200 and 2,000 members: frames of 17, 33, 50, 67 and 100 ms, and 17 ms with a 200 ms stall every 40 frames: no
// member moves more than EXCESS_MM farther than SPEED times the time that passed. Twice: with the page's thread held that
// long on the real clock (Chrome's refresh decides the rest, so the frame times are printed), and held as long again with the
// clock the page reads from requestAnimationFrame set to exactly these times: the Worker has the time to answer that it has
// on a real page. (Until #183 these frames came at Chrome's 60 Hz, so at 100 ms the Worker had to run at six times the real speed.)
// Part 2, one tick a frame, 2,000 members: every reply 1 to 8 frames late, and one reply 40 frames late: no member moves
// more than two steps in a frame, and the crowd is back at its wanted time (drawn 12 and 14) within 30 frames of the
// lateness starting, or of the one late reply.
// Both parts: the median walking member walks the way that the time that passed allows (WALKED of it), so a crowd that stands or
// lags fails; and in no frame do more than TURNED of the members turn back on their last move (some do at a corner).
// The page draws into a texture and the GPU work is dropped, so a software GPU does not set the frame time.
import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';


const [chrome, base, timeoutS = '300', partsArg = '200,2000,late', reportOnly = ''] = process.argv.slice(2);
const parts = partsArg.split(',');
const STEP_MM = 1400 / 60; // app/crowd.mojo SPEED, one tick
const EXCESS_MM = 1;
const WALKED = 0.9;
const TURNED = 0.05;
const WALKERS = 0.99; // the share of the members that must walk (#181)
const problems = [];
let proc = null; let profile = null; let ws = null;
const stop = () => { if (proc) proc.kill(); if (profile) { try { rmSync(profile, { recursive: true, force: true }); } catch {} } proc = null; profile = null; };
const done = (c) => { stop(); process.exit(c); };
let timer = null;
const arm = (what) => { clearTimeout(timer); timer = setTimeout(() => { console.log(`crowd-reply-check: ${what} timed out after ${timeoutS} s`); done(1); }, Number(timeoutS) * 1000); };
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
  profile = mkdtempSync(join(tmpdir(), 'crowd-reply-check-'));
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
  await send('Page.addScriptToEvaluateOnNewDocument', { source: SHIM });
}

// Drops the GPU work once window.__drop is set, and hands a Worker's replies over window.__late frames after the request
// (window.__one: the next one only, that many frames).
const SHIM = `(() => {
  const submit = GPUQueue.prototype.submit;
  GPUQueue.prototype.submit = function (l) { if (!window.__drop) return submit.call(this, l); };
  window.__late = 0; window.__one = 0;
  const queue = [];
  const calls = () => (window.host ? window.host.calls || 0 : 0);
  const Base = window.Worker;
  window.Worker = class extends Base {
    postMessage(m, t) {
      let late = window.__late;
      if (window.__one && m.op === 'step') { late = window.__one; window.__one = 0; }
      this.__due = calls() + late; this.__held = late > 0 && m.op === 'step';
      return super.postMessage(m, t);
    }
    set onmessage(f) {
      super.onmessage = (e) => { if (this.__held) queue.push([this.__due, f, e]); else f(e); };
    }
  };
  // window.__now set: the time every animation callback gets
  const raf = window.requestAnimationFrame.bind(window);
  window.requestAnimationFrame = (f) => raf((t) => f(window.__now === undefined ? t : window.__now));
  const flush = () => { for (let i = 0; i < queue.length;) { if (calls() >= queue[i][0]) { const [, f, e] = queue.splice(i, 1)[0]; f(e); } else i++; } requestAnimationFrame(flush); };
  requestAnimationFrame(flush);
})()`;

// Runs in the page, before the scenarios.
const setup = (members) => `(async () => {
  const h = window.host, x = h.x, app = h.app, n = ${members};
  const raf = () => new Promise(requestAnimationFrame);
  x.playground_host_crowd_probe(app, 2);
  window.__drop = true;
  const to = async (c) => { while (h.calls < c) { if (h.error) throw new Error(h.error); await raf(); } };
  await to(h.calls + 90);
  const stride = x.playground_host_crowd_probe_stride(app);
  const at = () => { const f = new Float32Array(h.rt.bytes(x.playground_host_crowd_probe_ptr(app), n * stride * 4).slice().buffer); const p = new Float32Array(2 * n); for (let k = 0; k < n; k++) { p[2 * k] = f[k * stride + 1]; p[2 * k + 1] = f[k * stride + 2]; } return p; };
  const d = (i) => x.playground_host_drawn(app, i);
  // the members that walked, and the median way of these in mm
  const walkers = (way) => { const w = way.filter((v) => v > 1e-3).sort(); return { walkers: w.length / n, way: (w[w.length >> 1] || 0) * 1000 }; };
  // one scenario: frames of ms milliseconds (0: as they come), a stall of stall ms every 40th, for count frames
  window.__run = async ({ ms = 0, stall = 0, count, late = 0, one = 0, exact = false }) => {
    const rows = [];
    let prev = at(), move = null, alpha = d(7), end = performance.now(), calls = h.calls;
    window.__late = late; window.__one = one;
    if (exact) { window.__now = performance.now(); await raf(); await raf(); prev = at(); alpha = d(7); calls = h.calls; }
    const way = new Float32Array(n);
    while (rows.length < count) {
      const hold = stall && rows.length % 40 === 39 ? stall : ms;
      if (exact) window.__now += hold;
      while (performance.now() < end + hold - 12) { /* a long frame on the page's thread; the next refresh is up to 16.7 ms away */ }
      await raf();
      if (h.error) throw new Error(h.error);
      if (h.calls === calls) continue;
      if (h.calls !== calls + 1) throw new Error('a frame was not seen');
      calls = h.calls;
      const now = performance.now(), wall = now - end; end = now;
      const cur = at(), next = new Float32Array(2 * n);
      let far = 0, moving = 0, turned = 0;
      for (let k = 0; k < n; k++) {
        const dx = cur[2 * k] - prev[2 * k], dz = cur[2 * k + 1] - prev[2 * k + 1], l = Math.hypot(dx, dz);
        far = Math.max(far, l); way[k] += l;
        if (l > 1e-4) { next[2 * k] = dx; next[2 * k + 1] = dz; if (move) { moving++; if (dx * move[2 * k] + dz * move[2 * k + 1] < 0) turned++; } }
        else if (move) { next[2 * k] = move[2 * k]; next[2 * k + 1] = move[2 * k + 1]; }
      }
      const a = d(7);
      rows.push([d(8) + a - alpha, far * 1000, moving ? turned / moving : 0, d(12) - d(14), wall]);
      alpha = a; prev = cur; move = next;
    }
    window.__late = 0; window.__one = 0; window.__now = undefined;
    return { rows, ...walkers(way) };
  };
  return { stride, thread: h.crowdThread };
})()`;
const open = async (members, extra) => {
  arm(`${members} members`);
  await openBrowser();
  await send('Page.navigate', { url: `${base}?offscreen&bench&notown&nonetview&w=320&h=180&crowd=${members}&crowdworker${extra}` });
  for (let i = 0; i < 1200; i++) { if ((await js('window.host && window.host.assetsDone && window.host.frames')) >= 10 || (await js('window.host && window.host.error'))) break; await sleep(100); }
  const s = await js(setup(members));
  if (s.thread !== 'worker') throw new Error(`the crowd runs on ${s.thread}`);
};
const run = (o) => js(`window.__run(${JSON.stringify(o)})`);
const max = (a) => a.reduce((m, v) => Math.max(m, v), 0);
const median = (a) => [...a].sort((u, v) => u - v)[a.length >> 1];

const sum = (a) => a.reduce((m, v) => m + v, 0);
// the median walker's way against the time that passed; a corner cut between two replies makes it a little shorter
const walked = (what, rows, way, walkers) => {
  const share = way / (sum(rows.map((r) => r[0])) * STEP_MM);
  need(walkers >= WALKERS && share >= WALKED && share <= 1.01, `${what}: the crowd walks as long as the time that passed (${(share * 100).toFixed(1)} %; ${(walkers * 100).toFixed(0)} % of the members walk)`);
  need(rows.every((r) => r[2] <= TURNED), `${what}: the crowd never goes back (at most ${(max(rows.map((r) => r[2])) * 100).toFixed(1)} % turn in a frame)`);
};
console.log("excess: the farthest member's move less 1.4 m/s times the world time that passed");
for (const members of [200, 2000].filter((m) => parts.includes(String(m)))) {
  await open(members, '');
  for (const exact of [false, true]) {
    for (const o of [{ ms: 17 }, { ms: 33 }, { ms: 50 }, { ms: 67 }, { ms: 100 }, { ms: 17, stall: 200 }]) {
      const { rows, way, walkers } = await run({ ...o, exact, count: exact ? 120 : Math.max(40, Math.round(2000 / o.ms)) });
      const what = `${members} members, ${exact ? 'exactly' : 'real clock,'} ${o.ms} ms${o.stall ? ` with ${o.stall} ms stalls` : ''}`;
      const over = rows.filter((r) => r[1] > r[0] * STEP_MM + EXCESS_MM);
      const long = rows.filter((r) => r[0] > 3.01).length;
      console.log(`  ${what}: ${rows.length} frames, ${exact ? `${(sum(rows.map((r) => r[0])) / rows.length).toFixed(2)} ticks mean` : `${median(rows.map((r) => r[4])).toFixed(1)} ms median, ${max(rows.map((r) => r[4])).toFixed(0)} max`}, ${long} of more than 3 ticks; farthest move ${max(rows.map((r) => r[1])).toFixed(1)} mm, excess ${max(rows.map((r) => r[1] - r[0] * STEP_MM)).toFixed(1)} mm`);
      if (exact) need(Math.abs(sum(rows.map((r) => r[0])) - (rows.length * o.ms + (o.stall ? 3 * (100 - o.ms) : 0)) * 0.06) < 1.01, `${what}: the frames have that length`); // a stall counts 0.1 s, the page's cap
      need(over.length === 0, `${what}: no frame moves a member more than ${EXCESS_MM} mm too far (${over.length} of ${rows.length})`);
      need(rows.every((r) => Math.abs(r[3]) < 0.01), `${what}: never behind its time`);
      walked(what, rows, way, walkers);
    }
  }
}
if (parts.includes('late')) {
  console.log('one tick a frame, 2,000 members: replies late on purpose');
  await open(2000, '&fixeddt=60');
  for (const o of [...Array(8).keys()].map((k) => ({ late: k + 1 })).concat([{ one: 40 }])) {
    await run({ count: 40 });
    const { rows, way, walkers } = await run({ ...o, count: 100 });
    const what = o.one ? `one reply ${o.one} frames late` : `every reply ${o.late} frame${o.late > 1 ? 's' : ''} late`;
    const behind = rows.map((r) => r[3] > 0.01);
    const back = behind.lastIndexOf(true) + 1; // the first frame from which the crowd stays at its wanted time
    const from = o.one || 0;
    console.log(`  ${what}: farthest move ${max(rows.map((r) => r[1])).toFixed(1)} mm, behind in ${behind.filter(Boolean).length} frames, by at most ${max(rows.map((r) => r[3])).toFixed(1)} ticks`);
    need(rows.every((r) => r[1] <= 2 * STEP_MM + 0.1), `${what}: no frame moves a member more than two steps (${(2 * STEP_MM).toFixed(1)} mm)`);
    need(back - from <= 30, `${what}: back at the wanted time within 30 frames (${Math.max(0, back - from)})`);
    walked(what, rows, way, walkers);
    if (o.one) need(behind.some(Boolean), `${what}: the replies do run out`);
  }
}
need(!(await js('window.host.error')), 'no page error');
console.log(problems.length ? `crowd-reply-check: FAIL\n  ${problems.join('\n  ')}` : 'crowd-reply-check: PASS');
done(problems.length && !reportOnly ? 1 : 0);

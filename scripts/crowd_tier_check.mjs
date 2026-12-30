// Crowd tiers (#155, docs/reference-baselines.md A2): a member that changes tier must not show it, and must not change back
// at once. Headless Chrome on a software WebGPU adapter, the page's own crowd with the camera moving: the player walks
// back and forth through the middle of the crowd's square while the view turns, so members cross the near/mid and the mid/far boundary both ways.
// Every frame advances one 60 Hz tick (?fixeddt=60) and is drawn (?bench), and playground_host_crowd_probe gives each
// member's tier, position and one skinned vertex per joint as drawn (app/crowd_probe.mojo).
// usage: node scripts/crowd_tier_check.mjs <chrome> <base url, no query> [timeout_s per thread] [members] [threads: main,worker]
//        [frames] [report only: 1]
// Checks, per thread:
//   - each of the four crossings happens at least MIN_EACH times;
//   - position: a member that crosses moves no farther than one step (1.4 m/s for one tick); in the Worker's crowd, which
//     may catch up after a late reply, no farther than the members that did not cross in that frame, and two steps at most;
//   - pose: relative to its own position, no vertex of a crossing member moves farther than those of the members at the
//     same frame of the walk that did not cross. When there is none (about 1 % of the crossings), no farther than any
//     member that did not cross in the whole run; at most ALONE_MAX of the crossings may be judged that way;
//   - hysteresis, over every crossing, drawn or not: at most FLICKER_MAX are undone (the member back in the tier it left)
//     within FLICKER_FRAMES frames and TURN_MAX within TURN_FRAMES. Not zero: the walk turns round every LEG frames at
//     9 m/s, so a member can really come back;
//   - the tiers stay within 40 and 120, and no member is dropped.
import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const [chrome, base, timeoutS = '900', membersArg = '2000', threads = 'main,worker', framesArg = '720', reportOnly = ''] = process.argv.slice(2);
const MEMBERS = Number(membersArg);
const FRAMES = Number(framesArg);
const LEG = 45; // frames in each leg of the walk: forward, back, back, forward
const STEP_M = 1.4 / 60; // app/crowd.mojo SPEED, one tick
const EPS_M = 1e-4;
const MIN_EACH = 20;
const ALONE_MAX = 0.05;
const FLICKER_FRAMES = 10;
const FLICKER_MAX = 0.01;
const TURN_FRAMES = 30;
const TURN_MAX = 0.1;
const NAMES = ['near', 'mid', 'far'];
const problems = [];
let proc = null; let profile = null; let ws = null;
const stop = () => { if (proc) proc.kill(); if (profile) { try { rmSync(profile, { recursive: true, force: true }); } catch {} } proc = null; profile = null; };
const done = (c) => { stop(); process.exit(c); };
let timer = null;
const arm = (what) => { clearTimeout(timer); timer = setTimeout(() => { console.log(`crowd-tier-check: ${what} timed out after ${timeoutS} s`); done(1); }, Number(timeoutS) * 1000); };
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
  profile = mkdtempSync(join(tmpdir(), 'crowd-tier-check-'));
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

// Runs in the page: one row per drawn frame, reduced there (2,000 members x 61 floats a frame is too much to send back).
// The input goes through the host's own events: W, S, S, W, LEG frames each, over and over; the view turns by up to
// 0.5 rad to each side.
const collect = (frames) => `(async () => {
  const h = window.host, x = h.x, app = h.app, rt = h.rt;
  x.playground_host_crowd_probe(app, 1);
  const seen = h.frames;
  const next = async (f) => { while (h.frames <= f && !h.error) await new Promise((r) => requestAnimationFrame(r)); if (h.error) throw new Error(h.error); };
  await next(seen + 2);
  const n = ${MEMBERS}, stride = x.playground_host_crowd_probe_stride(app), pts = (stride - 4) / 3;
  const key = (type, code) => window.dispatchEvent(new KeyboardEvent(type, { code, bubbles: true }));
  const read = () => { const p = x.playground_host_crowd_probe_ptr(app); const b = rt.bytes(p, n * stride * 4).slice(); return new Float32Array(b.buffer); };
  // the look drag of a held left button (page/app.js EV_CURSOR_POS 3, EV_MOUSE_BUTTON 2): 0.006 rad a pixel
  const cursor = (px) => x.playground_host_input(app, 3, 0, 0, 0, px, 90);
  cursor(160); x.playground_host_input(app, 2, 0, 1, 0, 160, 90);
  const dropped0 = x.playground_host_palette_dropped(app);
  let prev = null, held = '';
  const crossings = [], ordinary = [], caps = [0, 0], palette = [0, 0], cam = [];
  for (let f = 0; f < ${frames}; f++) {
    const leg = Math.floor(f / ${LEG}) % 4, want = leg === 1 || leg === 2 ? 'KeyS' : 'KeyW';
    if (want !== held) { if (held) key('keyup', held); key('keydown', want); held = want; }
    cursor(160 + 83 * Math.sin((4 * Math.PI * f) / ${frames}));
    const at = h.frames;
    await next(at);
    const cur = read();
    cam.push([0, 1, 2].map((i) => x.playground_host_drawn(app, i)));
    const count = [0, 0, 0];
    let stepMax = 0, poseMax = 0;
    const byPose = new Map(), crossed = []; // the largest vertex step of the members that share a palette base
    for (let k = 0; k < n; k++) {
      const o = k * stride, t = cur[o], base = cur[o + 3];
      if (base >= 0) count[t]++;
      if (!prev) continue;
      if (base < 0 || prev[o + 3] < 0) { if (t !== prev[o]) crossings.push([f, k, prev[o], t, 0, 0, 0, false]); continue; }
      const dx = cur[o + 1] - prev[o + 1], dz = cur[o + 2] - prev[o + 2];
      const root = Math.hypot(dx, dz);
      let pose = 0;
      for (let p = 0; p < pts; p++) {
        const q = o + 4 + 3 * p;
        pose = Math.max(pose, Math.hypot(cur[q] - prev[q] - dx, cur[q + 1] - prev[q + 1], cur[q + 2] - prev[q + 2] - dz));
      }
      if (t !== prev[o]) crossed.push([base, [f, k, prev[o], t, root, pose]]);
      else { stepMax = Math.max(stepMax, root); poseMax = Math.max(poseMax, pose); byPose.set(base, Math.max(byPose.get(base) || 0, pose)); }
    }
    for (const [base, c] of crossed) crossings.push([...c, byPose.has(base) ? byPose.get(base) : -1, true]);
    ordinary.push([stepMax, poseMax]);
    caps[0] = Math.max(caps[0], count[0]); caps[1] = Math.max(caps[1], count[1]);
    const used = x.playground_host_palette_used(app);
    palette[0] = Math.max(palette[0], used); palette[1] += used;
    prev = cur;
  }
  key('keyup', held);
  x.playground_host_input(app, 2, 0, 0, 0, 160, 90);
  x.playground_host_crowd_probe(app, 0);
  return { crossings, ordinary, caps, pts, cam, paletteMax: palette[0], paletteMean: palette[1] / ${frames}, dropped: x.playground_host_palette_dropped(app) - dropped0, thread: h.crowdThread };
})()`;

const median = (xs) => { const s = [...xs].sort((a, b) => a - b); return s.length ? s[s.length >> 1] : 0; };
const mm = (m) => (m * 1000).toFixed(1);
for (const thread of threads.split(',')) {
  arm(thread);
  await openBrowser();
  await send('Page.navigate', { url: `${base}?offscreen&bench&fixeddt=60&w=320&h=180&crowd=${MEMBERS}&crowd${thread}` });
  for (let i = 0; i < 1800; i++) { if ((await js('window.host && window.host.assetsDone && window.host.frames')) >= 10 || (await js('window.host && window.host.error'))) break; await sleep(100); }
  const t0 = Date.now();
  let failed = '';
  const r = await js(collect(FRAMES)).catch((e) => { failed = String(e); });
  need(!!r, `${thread}: the run ends (${failed || 'no page error'})`);
  if (!r) continue;
  console.log(`${thread}: ${MEMBERS} members, ${FRAMES} frames in ${((Date.now() - t0) / 1000).toFixed(0)} s, ${r.pts} vertices per member, palette mean ${r.paletteMean.toFixed(0)} max ${r.paletteMax} matrices`);
  let path = 0;
  for (let i = 1; i < r.cam.length; i++) path += Math.hypot(...r.cam[i].map((v, a) => v - r.cam[i - 1][a]));
  need(path > 5, `${thread}: the camera moves (${path.toFixed(1)} m)`);
  const ordinaryPose = Math.max(...r.ordinary.map((o) => o[1]));
  const ordinaryStep = Math.max(...r.ordinary.map((o) => o[0]));
  console.log(`  members that did not cross: farthest position step ${mm(ordinaryStep)} mm, farthest vertex step ${mm(ordinaryPose)} mm`);
  const drawn = r.crossings.filter((e) => e[7]);
  console.log(`  ${r.crossings.length} crossings, ${drawn.length} of them drawn in both frames:`);
  let overStep = 0; let overPose = 0; let alone = 0;
  for (const [a, b] of [[0, 1], [1, 0], [1, 2], [2, 1], [0, 2], [2, 0]]) {
    const c = drawn.filter((e) => e[2] === a && e[3] === b);
    const pose = c.map((e) => e[5]);
    console.log(`  ${NAMES[a]} -> ${NAMES[b]}: ${c.length} crossings; position step max ${mm(Math.max(0, ...c.map((e) => e[4])))} mm; vertex step median ${mm(median(pose))}, max ${mm(Math.max(0, ...pose))} mm`);
    if (Math.abs(a - b) === 1) need(c.length >= MIN_EACH, `${thread}: ${NAMES[a]} -> ${NAMES[b]} is crossed ${MIN_EACH} times or more (${c.length})`);
  }
  for (const [f, , , , root, pose, peers] of drawn) {
    if (root > (thread === 'worker' ? Math.min(2 * STEP_M, Math.max(STEP_M, r.ordinary[f][0])) : STEP_M) + EPS_M) overStep++;
    if (peers < 0) alone++;
    if (pose > (peers < 0 ? ordinaryPose : peers) + EPS_M) overPose++;
  }
  const last = new Map(); let flicker = 0; let undone = 0;
  for (const [f, k, a, b] of r.crossings) {
    const p = last.get(k);
    if (p && p[2] === b && p[1] === a) { if (f - p[0] <= FLICKER_FRAMES) flicker++; if (f - p[0] <= TURN_FRAMES) undone++; }
    last.set(k, [f, b, a]);
  }
  const share = r.crossings.length ? undone / r.crossings.length : 0;
  need(overStep === 0, `${thread}: no crossing moves a member farther than ${thread === 'worker' ? 'one step, or two when the whole crowd does' : 'one step'} (${overStep} of ${drawn.length})`);
  need(overPose === 0, `${thread}: no crossing moves a vertex farther than the same frame of the walk does without one (${overPose} of ${drawn.length})`);
  need(alone <= ALONE_MAX * drawn.length, `${thread}: at most ${ALONE_MAX * 100} % of the crossings had no other member at their frame of the walk (${alone} of ${drawn.length})`);
  need(flicker <= FLICKER_MAX * r.crossings.length, `${thread}: at most ${FLICKER_MAX * 100} % of the crossings are undone within ${FLICKER_FRAMES} frames (${flicker} of ${r.crossings.length})`);
  need(share <= TURN_MAX, `${thread}: at most ${TURN_MAX * 100} % of the crossings are undone within ${TURN_FRAMES} frames (${undone} of ${r.crossings.length}, ${(share * 100).toFixed(1)} %)`);
  need(r.caps[0] <= 40 && r.caps[1] <= 120, `${thread}: at most 40 near and 120 mid (${r.caps.join(', ')})`);
  need(r.dropped === 0, `${thread}: no member is dropped (${r.dropped})`);
  need(!(await js('window.host.error')), `${thread}: no page error`);
}
console.log(problems.length ? `crowd-tier-check: FAIL\n  ${problems.join('\n  ')}` : 'crowd-tier-check: PASS');
done(problems.length && !reportOnly ? 1 : 0);

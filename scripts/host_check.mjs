// The Frontier page in headless Chrome (software WebGPU): frames draw, the scene reacts to keys, no page error.
// usage: node scripts/host_check.mjs <chrome> <url> <out-prefix> [timeout_s]
import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { deflateSync } from 'node:zlib';

const [chrome, url, prefix, timeoutS = '150'] = process.argv.slice(2);
const profile = mkdtempSync(join(tmpdir(), 'host-check-'));
const proc = spawn(chrome, ['--headless=new', '--no-sandbox', '--disable-gpu-sandbox', `--user-data-dir=${profile}`,
  '--enable-unsafe-webgpu', '--enable-unsafe-swiftshader', '--use-webgpu-adapter=swiftshader',
  '--window-size=960,600', '--enable-logging=stderr', '--remote-debugging-port=0', 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'] });
const done = (c) => { proc.kill(); try { rmSync(profile, { recursive: true, force: true }); } catch {} process.exit(c); };
setTimeout(() => { console.log('host_check: timed out'); done(1); }, Number(timeoutS) * 1000);
// Chrome's own log lines about the GPU process or WebGPU, printed at the end (a lost device or a GPU watchdog shows here)
const chromeLog = [];
let chromeTail = '';
proc.stderr.on('data', (d) => {
  chromeTail += d; const lines = chromeTail.split('\n'); chromeTail = lines.pop();
  for (const l of lines) if (/gpu|webgpu|dawn|watchdog|lost|swiftshader|vulkan/i.test(l)) chromeLog.push(`${Math.round(performance.now())} ms ${l.slice(0, 300)}`);
});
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
  if (m.method === 'Log.entryAdded') console.log(`log: ${Math.round(performance.now())} ms ${m.params.entry.level} ${m.params.entry.source} ${m.params.entry.text.slice(0, 300)}`);
  if (m.method === 'Runtime.exceptionThrown') { console.log('exception:', m.params.exceptionDetails.exception?.description); problems.push('page exception'); }
});
const send = (method, params = {}) => new Promise((r) => { pending.set(++id, r); ws.send(JSON.stringify({ id, method, params })); });
const js = async (expression) => { const r = await send("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true }); if (r?.exceptionDetails) console.log("page exception:", r.exceptionDetails.exception?.description ?? r.exceptionDetails.text); return r?.result?.value; };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
await send('Runtime.enable');
await send('Log.enable');
await send('Page.enable');
await send('Page.navigate', { url });
const key = (type, code) => js(`window.dispatchEvent(new KeyboardEvent('${type}', { code: '${code}', bubbles: true }))`);

function png(w, h, rgba) {
  const crcT = Array.from({ length: 256 }, (_, n) => { let c = n; for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1; return c >>> 0; });
  const crc = (b) => { let c = 0xffffffff; for (const x of b) c = crcT[(c ^ x) & 255] ^ (c >>> 8); return (c ^ 0xffffffff) >>> 0; };
  const chunk = (t, d) => { const b = Buffer.alloc(12 + d.length); b.writeUInt32BE(d.length, 0); b.write(t, 4); d.copy(b, 8); b.writeUInt32BE(crc(b.subarray(4, 8 + d.length)), 8 + d.length); return b; };
  const raw = Buffer.alloc((w * 4 + 1) * h);
  for (let y = 0; y < h; y++) { raw[y * (w * 4 + 1)] = 0; Buffer.from(rgba.buffer, rgba.byteOffset + y * w * 4, w * 4).copy(raw, y * (w * 4 + 1) + 1); }
  const ihdr = Buffer.alloc(13); ihdr.writeUInt32BE(w, 0); ihdr.writeUInt32BE(h, 4); ihdr[8] = 8; ihdr[9] = 6;
  return Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk('IHDR', ihdr), chunk('IDAT', deflateSync(raw)), chunk('IEND', Buffer.alloc(0))]);
}
// Ask the host for one captured frame and return its pixels (RGBA) as base64 with the size.
const GRAB = `(async () => {
  const h = window.host, x = h.x, app = h.app, c = document.querySelector('canvas');
  const before = x.playground_host_capture_state(app), f0 = h.frames, t0 = performance.now();
  x.playground_host_request_capture(app);
  let i = 0;
  for (; performance.now() - t0 < 60000 && x.playground_host_capture_ptr(app) === 0n; i++) await new Promise((r) => requestAnimationFrame(r));
  h.lastGrab = 'state before ' + before + ', ' + i + ' animation frames, ' + (h.frames - f0) + ' host frames';
  const p = x.playground_host_capture_ptr(app); if (p === 0n) return null;
  const pitch = x.playground_host_capture_pitch(app), w = c.width, hgt = c.height;
  const d = h.rt.bytes(p, pitch * hgt).slice();
  x.playground_host_capture_release(app);
  let bin = ''; for (let i = 0; i < d.length; i += 8192) bin += String.fromCharCode(...d.subarray(i, i + 8192));
  return { w, h: hgt, pitch, b64: btoa(bin) };
})()`;
// Readback waits: how long each GPU readback took to come back, printed so a CI log shows a slow or stuck one
// (2026-12-08: in 4 of 40 runs the first capture, the first B3 job and the C2 readback never came back in time).
const waits = [];
const waited = (name, t0) => { const ms = Math.round(performance.now() - t0); waits.push(`${name} ${ms} ms`); console.log(`readback wait ${name}: ${ms} ms`); };
async function grab(name) {
  const t0 = performance.now();
  const r = await js(GRAB);
  waited(`capture ${name}`, t0);
  console.log(`capture ${name}: ${await js('window.host.lastGrab')}`);
  if (!r || !r.b64) { problems.push(`${name}: capture never completed`); return null; }
  const bytes = Buffer.from(r.b64, 'base64'); const rgba = new Uint8Array(r.w * r.h * 4);
  for (let y = 0; y < r.h; y++) for (let xx = 0; xx < r.w; xx++) {
    const o = y * r.pitch + xx * 4, q = (y * r.w + xx) * 4;
    rgba[q] = bytes[o]; rgba[q + 1] = bytes[o + 1]; rgba[q + 2] = bytes[o + 2]; rgba[q + 3] = 255;
  }
  writeFileSync(`${prefix}_${name}.png`, png(r.w, r.h, rgba));
  const colours = new Set();
  for (let q = 0; q < rgba.length; q += 4) colours.add((rgba[q] >> 3) << 10 | (rgba[q + 1] >> 3) << 5 | rgba[q + 2] >> 3);
  need(colours.size >= 30, `${name}: the frame shows a scene (${colours.size} colours)`);
  return rgba;
}
const differ = (a, b) => { let n = 0; for (let q = 0; q < a.length; q += 4) if (Math.abs(a[q] - b[q]) + Math.abs(a[q + 1] - b[q + 1]) + Math.abs(a[q + 2] - b[q + 2]) > 30) n++; return n; };

for (let i = 0; i < 240; i++) { if ((await js('window.host && window.host.frames')) > 10) break; await sleep(250); }
console.log('frames', await js('window.host && window.host.frames'), 'error', await js('window.host && window.host.error'));
need((await js('window.host && window.host.frames')) > 10, 'the Frontier page draws frames');
console.log('WebGPU adapter:', await js('navigator.gpu.requestAdapter().then((a) => (a ? JSON.stringify({ vendor: a.info.vendor, architecture: a.info.architecture, device: a.info.device, description: a.info.description }) : "none"))'));
// W2: the HUD's frame time is the page's measurement. One frame can measure 0 when it is faster than the clock's
// resolution, so the check passes when any of 30 consecutive frames measures above 0.
let frameMax = 0;
for (let i = 0; i < 30; i++) { frameMax = Math.max(frameMax, await js('window.host.x.playground_host_frame_ms(window.host.app)')); await sleep(40); }
need(frameMax > 0, `the HUD frame time is the page's measurement (W2: max over 30 frames ${frameMax.toFixed(3)} ms)`);
const hub = await grab('hub');
// A capture overtaken by a newer request is dropped, and the frame read is the one drawn for the newer request: request
// one, let it start drawing, request again, and wait. The old protocol handed the first frame to the second reader and
// left one capture in flight that nobody read (2026-12-09, 5 of 32 CI runs).
const overtake = await js(`(async () => {
  const h = window.host, x = h.x, app = h.app, d0 = x.playground_host_capture_dropped(app);
  x.playground_host_request_capture(app);
  for (let i = 0; i < 600 && x.playground_host_capture_state(app) !== 1; i++) await new Promise((r) => requestAnimationFrame(r));
  const inFlight = x.playground_host_capture_state(app);
  x.playground_host_request_capture(app);
  const t0 = performance.now();
  while (performance.now() - t0 < 60000 && x.playground_host_capture_ptr(app) === 0n) await new Promise((r) => requestAnimationFrame(r));
  const got = x.playground_host_capture_ptr(app) !== 0n;
  if (got) x.playground_host_capture_release(app);
  return { inFlight, got, dropped: x.playground_host_capture_dropped(app) - d0 };
})()`);
need(overtake && overtake.inFlight === 1 && overtake.got && overtake.dropped === 1,
  `capture: a request overtaken while in flight is dropped and the newer one is answered (${JSON.stringify(overtake)})`);
await key('keydown', 'KeyW'); await key('keydown', 'KeyD');
await sleep(2500);
await key('keyup', 'KeyD'); await key('keyup', 'KeyW');
const moved = await grab('moved');
if (hub && moved) { const n = differ(hub, moved); need(n > 5000, `holding W and D changed the picture (${n} pixels)`); }
// the converted assets: both characters and the wall are on the page before the character checks
for (let i = 0; i < 400; i++) { if (await js('window.host && window.host.assetsDone')) break; await sleep(100); }
const wantAssets = await js('fetch("./assets/index.json").then((r) => r.json()).then((ix) => Object.keys(ix).filter((n) => !n.endsWith(".lsound")).length)');
const gotAssets = await js('window.host && window.host.assets');
need(gotAssets === wantAssets && wantAssets >= 12, `the page loads every converted asset in index.json (characters, the wall, ground and Fox textures, seven Poly Haven textures; not CesiumMan's, #144): ${gotAssets} of ${wantAssets}`);
// B1 (design 1.10): the rest-pose palette, applied by the CPU reference, against root_transform * p (< 1e-4)
for (const [which, name] of [[1, 'CesiumMan'], [2, 'Fox']]) {
  const err = await js(`window.host.x.playground_host_b1_check(window.host.app, ${which})`);
  console.log(`${name} rest pose: max |palette * p - root_transform * p| = ${err}`);
  need(err >= 0 && err < 1e-4, `B1: the ${name} rest pose reproduces root_transform * p (max error ${err})`);
}
// M6 (design 1.9): the 20 query frames of CesiumMan's clip return their own frames; the hash of the matched indices is
// the value tests/motion_match_native.mojo prints (992661, seven CMU trials). Native and wasm must agree on it.
const M6_NATIVE_HASH = 992661;
const m6 = await js('window.host.x.playground_host_motion_hash(window.host.app)');
console.log(`M6 motion-match hash on the page: ${m6} (native ${M6_NATIVE_HASH})`);
need(m6 === M6_NATIVE_HASH, `M6: the page's motion matching returns the same 20 indices as native (hash ${m6})`);
// Step 8 (netcode): the session over SnapshotServer / SnapshotClient through a lossy link reaches tick 120 on every
// peer, and every peer's hash equals the reference. The value is the reference hash; native prints the same (765407476).
const NET_NATIVE = 765407476;
const net = await js('window.host.x.playground_host_net_check(4, 3, 100)');
console.log(`netcode session on the page: ${net} (native ${NET_NATIVE})`);
need(net === NET_NATIVE, `netcode: the page's session converges and equals native (code ${net})`);
// a non-default link (150 ms one way, jitter 5, 20 % loss): the session still converges to the same reference hash
const netFar = await js('window.host.x.playground_host_net_check(9, 5, 200)');
console.log(`netcode at 150 ms, jitter 5, 20 % loss: ${netFar}`);
need(netFar === NET_NATIVE, `netcode at a non-default link converges and equals the reference (code ${netFar})`);
// the HUD's netcode button shows the same result as text on the page
await js("document.getElementById('net').click()");
const netText = await js("document.getElementById('netout').textContent");
need(typeof netText === 'string' && netText.startsWith('converged'), `netcode HUD: the button shows the result on the page ("${netText}")`);
// Step 8, second module: the clients on this page and the server in a Worker (server.wasm), through the same link delay.
// The server must reach tick 120 and the clients and the server must equal the native reference.
const wsess = await js(`import('./net_session.mjs').then((m) => m.runWorkerSession(window.host))`);
console.log('worker session:', JSON.stringify(wsess));
need(wsess && wsess.ok && wsess.tick === 120 && wsess.clientsAtT, `worker session: the server reaches tick 120 and every client does (server ${wsess && wsess.tick})`);
need(wsess && wsess.serverHash === NET_NATIVE && wsess.clientHashes.every((h) => h === NET_NATIVE),
  `worker session: server and clients equal the native reference ${NET_NATIVE} (server ${wsess && wsess.serverHash}, clients ${wsess && wsess.clientHashes})`);
// Step 8 three colours (docs/frontier_plan.md line 206): the page's predicted sim and shown client against the server
// for player 0, on the native test's link (9 ticks, jitter 2, no loss), in the coupled sim with the server blocking player
// 0 by the others' positions SEEN_DELAY ticks ago (#147). Per snapshot tick the predicted sim stays within 750 mm of the
// server; after the idle window within 10 mm; player 0 equals the server at T; and the shown client trails the predicted
// sim by over 500 mm.
const nv = await js('window.host.x.playground_host_netview(window.host.app, 1, 9, 2, 0)');
need(nv === 0, `netview: the run starts on the page (code ${nv})`);
const nvPred = await js('window.host.x.playground_host_netview_stat(window.host.app, 0)');
const nvIdle = await js('window.host.x.playground_host_netview_stat(window.host.app, 1)');
const nvLag = await js('window.host.x.playground_host_netview_stat(window.host.app, 2)');
const nvEq = await js('window.host.x.playground_host_netview_stat(window.host.app, 4)');
console.log(`netview: predicted worst ${nvPred} mm, after idle ${nvIdle} mm, shown lag ${nvLag} mm, player 0 equal at T ${nvEq}`);
need(nvPred >= 0 && nvPred < 750, `netview: per-tick predicted error under 750 mm in the coupled sim (${nvPred} mm)`);
need(nvIdle >= 0 && nvIdle < 10, `netview: predicted within 10 mm after the idle window (${nvIdle} mm)`);
need(nvLag > 500, `netview: the shown client trails the predicted sim by over 500 mm (${nvLag} mm)`);
need(nvEq === 1, 'netview: player 0 equals the server at T');
const nvWorld = await js('window.host.x.playground_host_netview_stat(window.host.app, 5)');
need(nvWorld === 1, 'netview: the predicted world hash equals the server at T');
await js('window.host.x.playground_host_netview(window.host.app, 0, 0, 0, 0)');
// B3 (design 1.10): every vertex, GPU against CPU, below 1e-3 m. CesiumMan clip 0 at frames 0, 15, 30, 45, 60 and the
// Fox's Walk at 0, 11, 22. The Fox's units are centimetres; the host scales its differences to metres.
// CesiumMan's clip is the 33-frame walk (kind 101); the Fox's is its Walk clip (23 frames)
const b3Cases = [[1, 0], [1, 8], [1, 16], [1, 24], [1, 32], [2, 0], [2, 11], [2, 22]];
for (const [which, frame] of b3Cases) {
  const name = which === 1 ? 'CesiumMan' : 'Fox';
  if (frame === 0) console.log(`B3 ${name} starts with capture state ${await js('window.host.x.playground_host_capture_state(window.host.app)')}`);
  const started = await js(`window.host.x.playground_host_b3_start(window.host.app, ${which}, ${frame})`);
  let err = -1;
  const t0 = performance.now();
  if (started === 0) {
    for (let i = 0; i < 400; i++) {
      err = await js('window.host.x.playground_host_b3_result(window.host.app)');
      if (err !== -1) break;
      await sleep(25);
    }
  }
  waited(`B3 ${name} ${frame}`, t0);
  console.log(`B3 ${name} frame ${frame}: max |GPU - CPU| = ${err} m`);
  need(started === 0 && err >= 0 && err < 1e-3, `B3: ${name} frame ${frame}, every vertex GPU against CPU below 1e-3 m (max ${err} m)`);
}
// the characters animate with no input. The pose is checked on the joint matrices the skin pass reads
// (playground_host_pose_hash): three frames, 30 frames apart, hold three different poses. The pixel count is not the
// test: in CI the largest pair ranged 192 to 719 pixels (a pose near the run cycle's repeat, and how many frames the
// 100 ms poll overshoots), and the old 200 px threshold failed twice on that spread. The picture must still change
// (more than 0 pixels; a still frame gives 0), so the moving pose reaches the screen.
const idleShot = async (n) => {
  for (let i = 0; i < 600; i++) { if ((await js('window.host && window.host.frames')) >= n) break; await sleep(100); }
  const pose = await js('window.host.x.playground_host_pose_hash(window.host.app)');
  return { pose, img: await grab(`idle${n}`) };
};
const idle = [await idleShot(30), await idleShot(60), await idleShot(90)];
const poses = idle.map((f) => f.pose);
console.log(`idle: pose hashes ${poses.join(', ')}`);
need(poses.every((p) => p !== 0) && new Set(poses).size === 3, `idle: three different poses at frames 30, 60 and 90 (${poses.join(', ')}), so the characters animate`);
if (idle.every((f) => f.img)) {
  const n = Math.max(differ(idle[0].img, idle[1].img), differ(idle[1].img, idle[2].img), differ(idle[0].img, idle[2].img));
  need(n > 0, `idle: the picture changes between frames 30, 60 and 90 (largest pair ${n} pixels)`);
}
// W10: the hub floor's AO grid is traced on the GPU on the page (RtTracer.submit, no blocking poll) and equals the CPU
// bake (ludens-engine's ao_bake) cell for cell
let aoSource = 0;
for (let i = 0; i < 600; i++) { aoSource = await js('window.host.x.playground_host_ao_stat(window.host.app, 0)'); if (aoSource !== 0) break; await sleep(100); }
const aoDiffer = await js('window.host.x.playground_host_ao_stat(window.host.app, 1)');
const aoFrames = await js('window.host.x.playground_host_ao_stat(window.host.app, 2)');
console.log(`W10 AO: source ${aoSource} (2 = GPU), ${aoFrames} frames from submit to grid, ${aoDiffer} of 1600 cells differ from the CPU bake`);
need(aoSource === 2, `W10: the AO grid comes from the GPU trace on the page (source ${aoSource})`);
need(aoDiffer === 0, `W10: the GPU AO grid equals the CPU bake cell for cell (${aoDiffer} of 1600 differ)`);
// C2, on the page: the wall texture's mip 0 and mip 4 read back from the GPU equal the converted levels exactly
const texStarted = await js('window.host.x.playground_host_texture_start(window.host.app)');
need(texStarted === 0, 'C2: the texture readback starts once the wall is on the renderer');
let texErr = -1;
console.log(`C2 starts with capture state ${await js('window.host.x.playground_host_capture_state(window.host.app)')}`);
const texT0 = performance.now();
for (let i = 0; i < 400; i++) {
  texErr = await js('window.host.x.playground_host_texture_result(window.host.app)');
  if (texErr !== -1) break;
  await sleep(25);
}
waited('C2 texture', texT0);
console.log(`wall texture readback: max channel difference from the converted levels = ${texErr}`);
need(texErr === 0, `C2: the GPU's mip 0 and mip 4 of layer 1 equal the converted levels (max difference ${texErr})`);
// C3, on the page (#146; docs/design/step5-rendering.md 1.8): the engine's triplanar box face, seen down -X by the fixed
// camera of ludens-engine tests/texture_c3_native.mojo; the centre is the first checker cell (200, 30, 30) lit by 0.5947
const c3Started = await js('window.host.x.playground_host_c3_start(window.host.app)');
need(c3Started === 0, 'C3: the triplanar box face is drawn offscreen and its readback starts');
let c3 = -1;
const c3T0 = performance.now();
for (let i = 0; i < 2400 && c3Started === 0; i++) {
  c3 = await js('Number(window.host.x.playground_host_c3_result(window.host.app))');
  if (c3 !== -1) break;
  await sleep(25);
}
waited('C3 triplanar', c3T0);
const c3rgb = c3 >= 0 ? [(c3 >> 16) & 255, (c3 >> 8) & 255, c3 & 255] : [-1, -1, -1];
console.log(`C3 centre rgb ${c3rgb.join(' ')}, expected about 119 18 18 (native, lavapipe: the same bound)`);
need(c3 >= 0 && Math.abs(c3rgb[0] - 119) <= 2 && Math.abs(c3rgb[1] - 18) <= 2 && Math.abs(c3rgb[2] - 18) <= 2,
  `C3: the +X face's centre is the first checker cell, lit, within 2 counts (${c3rgb.join(', ')})`);
const pageError = await js('window.host.error');
console.log('page error:', JSON.stringify(pageError));
need(pageError === '', 'no page error');
// Step 7 (crowd): a 20-member crowd is built, its backend switch flips sparse-set -> naive -> sparse-set, and it is
// removed. The switch returns the live backend (1 naive, 0 sparse-set), so the three values are checked in order.
const crowdN = await js('window.host.x.playground_host_crowd(window.host.app, 20)');
need(crowdN === 20, `crowd: 20 members are built (code ${crowdN})`);
const sw1 = await js('window.host.x.playground_host_crowd_switch(window.host.app)');
const sw2 = await js('window.host.x.playground_host_crowd_switch(window.host.app)');
need(sw1 === 1 && sw2 === 0, `crowd: the backend switch goes naive (${sw1}) then sparse-set (${sw2})`);
need((await js('window.host.x.playground_host_crowd(window.host.app, 0)')) === 0, 'crowd: removed');
// Step 7 palette guard (docs/design/step7-crowd.md; app/host.mojo PALETTE_MATRICES = 4096). The page starts with the town's
// residents on (CesiumMan, 19 joints each). 200 members plus the residents need more matrices than the palette holds, so
// the export refuses them (-4); 180 fits. With the town off, 213 members fit the palette and the town switched on after
// them is dropped and counted. The palette is built only when the scene is drawn, so each step requests one captured frame.
const drawOnce = () => js(`(async () => {
  const h = window.host, x = h.x, app = h.app;
  x.playground_host_request_capture(app);
  const t0 = performance.now();
  for (; performance.now() - t0 < 60000 && x.playground_host_capture_ptr(app) === 0n;) await new Promise((r) => requestAnimationFrame(r));
  const ok = x.playground_host_capture_ptr(app) !== 0n;
  if (ok) x.playground_host_capture_release(app);
  return ok;
})()`);
// Crowd tiers (reference baseline A, after AC Unity: 40 full AIs, 120 high-res models, the rest low-res). With the LOD off
// every member counts as visible, so 2000 members with the residents on split exactly into 40 near, 120 mid and 1840 far.
// Far members share one pose table, so the palette stays within 4096 matrices and nothing is dropped.
const dropBase = await js('window.host.x.playground_host_palette_dropped(window.host.app)');
await js('window.host.x.playground_host_crowd_lod(window.host.app, 0)');
const big = await js('window.host.x.playground_host_crowd(window.host.app, 2000)');
need(big === 2000, `crowd tiers: 2000 members accepted with the residents on (code ${big})`);
need(await drawOnce(), 'crowd tiers: a frame with 2000 members is drawn');
const tiers = [0, 1, 2].map((w) => js(`window.host.x.playground_host_crowd_tiers(window.host.app, ${w})`));
const [tn, tm, tf] = await Promise.all(tiers);
need(tn === 40 && tm === 120 && tf === 1840, `crowd tiers: 40 near, 120 mid, 1840 far (${tn}, ${tm}, ${tf})`);
const usedTiers = await js('window.host.x.playground_host_palette_used(window.host.app)');
need(usedTiers <= 4096, `crowd tiers: the palette stays within 4096 matrices with 2000 members and the residents (${usedTiers})`);
const dropTiers = await js('window.host.x.playground_host_palette_dropped(window.host.app)');
need(dropTiers === dropBase, `crowd tiers: no member is dropped (${dropTiers - dropBase})`);
// With the LOD on, members outside the view are culled before the tiers
await js('window.host.x.playground_host_crowd_lod(window.host.app, 1)');
need(await drawOnce(), 'crowd tiers: a frame with the LOD on is drawn');
const culled = await js('window.host.x.playground_host_crowd_culled(window.host.app)');
need(culled > 0, `crowd tiers: members outside the view are culled (${culled} counted)`);
console.log(`crowd tiers: palette ${usedTiers} matrices for 2000 members; culled ${culled}`);
await js('window.host.x.playground_host_crowd(window.host.app, 0)');
for (const l of chromeLog.slice(0, 60)) console.log(`chrome: ${l}`);
console.log(`readback waits: ${waits.join(', ')}; captures dropped as overtaken ${await js('window.host.x.playground_host_capture_dropped(window.host.app)')}`);
console.log(problems.length ? `host-check: FAIL\n  ${problems.join('\n  ')}` : 'host-check: PASS');
done(problems.length ? 1 : 0);

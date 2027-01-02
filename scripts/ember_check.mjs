// Ember in headless Chrome (software WebGPU, SwiftShader): frames draw, every asset loads, the bot plays to chosen
// moments and each is captured as a PNG, every effect switch changes the picture, the game's hash equals the native
// one, the mix has signal on both channels, a save loads back to the same state, and the frame cost is measured.
// usage: node scripts/ember_check.mjs <chrome> <url> <out-prefix> [timeout_s] [native_hash]
//   EMBER_SHOTS=40,420 the ticks to capture; EMBER_QUICK=1 stops after those pictures
//   url: ".../ember/index.html?offscreen" (offscreen: draw into a target, never the canvas)
//   native_hash: the `native ember hash` number tests/ember_native.mojo prints (seed 42, 1800 ticks)
import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { png } from './frame_png.mjs';
import { stallLimit } from './stall_limit.mjs';

const [chrome, url, prefix, timeoutS = '600', nativeHash = ''] = process.argv.slice(2);
const profile = mkdtempSync(join(tmpdir(), 'ember-check-'));
const proc = spawn(chrome, ['--headless=new', '--no-sandbox', '--disable-gpu-sandbox', `--user-data-dir=${profile}`,
  '--enable-unsafe-webgpu', '--enable-unsafe-swiftshader', '--use-webgpu-adapter=swiftshader',
  '--window-size=1320,900', '--remote-debugging-port=0', 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'] });
const done = (c) => { proc.kill(); try { rmSync(profile, { recursive: true, force: true }); } catch {} process.exit(c); };
stallLimit('ember_check', timeoutS, () => done(1));
const port = await new Promise((res) => { let b = ''; proc.stderr.on('data', (d) => { b += d; const m = b.match(/DevTools listening on ws:\/\/[^:]+:(\d+)\//); if (m) res(m[1]); }); });
const target = await (await fetch(`http://127.0.0.1:${port}/json/new?about:blank`, { method: 'PUT' })).json();
const ws = new WebSocket(target.webSocketDebuggerUrl);
await new Promise((r) => ws.addEventListener('open', r));
let id = 0; const pending = new Map(); const problems = [];
const need = (cond, what) => { console.log(`  [${cond ? 'PASS' : 'FAIL'}] ${what}`); if (!cond) problems.push(what); };
ws.addEventListener('message', (e) => {
  const m = JSON.parse(e.data);
  if (m.id && pending.has(m.id)) { pending.get(m.id)(m.result ?? m.error); pending.delete(m.id); }
  if (m.method === 'Runtime.consoleAPICalled') console.log('console:', m.params.args.map((a) => a.value ?? a.description).join(' ').slice(0, 400));
  if (m.method === 'Runtime.exceptionThrown') { console.log('exception:', m.params.exceptionDetails.exception?.description); problems.push('page exception'); }
});
const send = (method, params = {}) => new Promise((r) => { pending.set(++id, r); ws.send(JSON.stringify({ id, method, params })); });
const js = async (expression) => (await send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true }))?.result?.value;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
await send('Runtime.enable');
await send('Page.enable');
await send('Page.navigate', { url });

const WAIT_MS = Number(process.env.EMBER_WAIT_MS || 180000);
const GRAB = `(async () => {
  const WAIT_MS = ${WAIT_MS};
  const h = window.host, x = h.x, app = h.app, c = document.querySelector('canvas');
  const t0 = performance.now();
  x.ember_request_capture(app);
  for (const end = performance.now() + WAIT_MS; x.ember_capture_ptr(app) === 0n && performance.now() < end;) await new Promise((r) => requestAnimationFrame(r));
  const p = x.ember_capture_ptr(app); if (p === 0n) return null;
  const ms = performance.now() - t0;
  const pitch = x.ember_capture_pitch(app), w = c.width, hgt = c.height;
  const d = h.rt.bytes(p, pitch * hgt).slice();
  x.ember_capture_release(app);
  let bin = ''; for (let i = 0; i < d.length; i += 8192) bin += String.fromCharCode(...d.subarray(i, i + 8192));
  return { w, h: hgt, pitch, b64: btoa(bin), ms, draw: x.ember_timing(app, 1), step: x.ember_timing(app, 0) };
})()`;
const costs = [];
async function grab(name, save = true) {
  const r = await js(GRAB);
  if (!r) { problems.push(`${name}: capture never completed`); return null; }
  const bytes = Buffer.from(r.b64, 'base64'); const rgba = new Uint8Array(r.w * r.h * 4);
  for (let y = 0; y < r.h; y++) for (let xx = 0; xx < r.w; xx++) {
    const o = y * r.pitch + xx * 4, q = (y * r.w + xx) * 4;
    rgba[q] = bytes[o]; rgba[q + 1] = bytes[o + 1]; rgba[q + 2] = bytes[o + 2]; rgba[q + 3] = 255;
  }
  if (save) writeFileSync(`${prefix}_${name}.png`, png(r.w, r.h, rgba));
  costs.push({ name, ms: r.ms, draw: r.draw, step: r.step });
  return rgba;
}
// pixels whose summed channel difference is above 30 of 765
const differ = (a, b) => { let n = 0; for (let q = 0; q < a.length; q += 4) if (Math.abs(a[q] - b[q]) + Math.abs(a[q + 1] - b[q + 1]) + Math.abs(a[q + 2] - b[q + 2]) > 30) n++; return n; };
const colours = (a) => { const s = new Set(); for (let q = 0; q < a.length; q += 4) s.add((a[q] >> 3) << 10 | (a[q + 1] >> 3) << 5 | a[q + 2] >> 3); return s.size; };
const x = (expr) => js(`(() => { const x = window.host.x, app = window.host.app; const v = ${expr}; return typeof v === 'bigint' ? v.toString() : v; })()`);
const stat = async (i) => Number(await x(`x.ember_stat(app, ${i})`));
const STATS = ['room', 'phase', 'hp', 'kills', 'embers', 'rules_ticks', 'real_ticks', 'ecs_rules', 'ecs_stage', 'particles', 'items3d', 'sprites',
  'point_lights', 'lights2d', 'draws', 'triangles', 'sounds', 'dropped', 'voices', 'audio_frames', 'track', 'events', 'clips'];
const allStats = async () => { const o = {}; for (let i = 0; i < STATS.length; i++) o[STATS[i]] = await stat(i); return o; };

// a slow runner draws a frame in 15 to 25 s (SwiftShader) and loads 21 MB between frames: wait by the clock, and for
// two frames, not six
for (const end = Date.now() + Number(process.env.EMBER_LOAD_MS || 720000); Date.now() < end;) {
  // one read: two reads raced the page's start (undefined, then '') and ended the wait before anything had loaded
  if (await js('window.host && window.host.error')) break;
  if ((await js('window.host && window.host.frames')) >= 2 && await js('window.host.art') && await js('window.host.font') && (await js('window.host.textures')) === 4 &&
      (await js('window.host.clips')) === 41 && await js('window.host.audioReady') && (await js('window.host.tracks')) === 3 && (await js('window.host.layers')) === 4) break;
  await sleep(250);
}
console.log('frames', await js('window.host && window.host.frames'), 'error', await js('window.host && window.host.error'));
need((await js('window.host && window.host.frames')) >= 2, 'the page draws frames');
need((await js('window.host.error')) === '', 'no page error');
need(await js('window.host.art'), 'the atlas (ember.latlas, sha256 checked) loads');
need(await js('window.host.font'), 'the CJK font loads');
need((await js('window.host.textures')) === 4, 'four texture layers load');
need((await js('window.host.clips')) === 41 && await js('window.host.audioReady'), `41 clips load and the events are made (${await js('window.host.clips')})`);
need((await js('window.host.tracks')) === 3, 'three streamed music tracks load (calm, boss, end)');
need((await js('window.host.layers')) === 4 && (await stat(26)) >= 0, `the four layers of the fight rooms' loop load and make one music track (track ${await stat(26)})`);

const h = await x('BigInt.asUintN(64, x.ember_hash(42n, 1800))');
console.log('ember_hash(42, 1800) on wasm64:', h);
if (nativeHash) need(h === nativeHash, `wasm64 hash equals native (${h} vs ${nativeHash})`);

// the bot plays a fixed run; the page's own frames are held so every picture is of a chosen tick
await x('x.ember_hold(app, 1)');
await x('x.ember_demo(app, 2)');
await x('x.ember_restart(app, 42n)');
const SHOTS = (process.env.EMBER_SHOTS || '40,420,700,1500').split(',').map(Number);
let at = 0; const rows = []; let richest = null;
for (const t of SHOTS) {
  await x(`x.ember_advance(app, ${t - at})`); at = t;
  const img = await grab(`t${String(t).padStart(4, '0')}`);
  const s = await allStats();
  rows.push({ t, ...s, colours: img ? colours(img) : 0 });
  if (img && (!richest || s.particles + s.sprites * 10 > richest.score)) richest = { score: s.particles + s.sprites * 10, t };
  console.log(`  t ${t}: room ${s.room} hp ${s.hp} kills ${s.kills}; ECS ${s.ecs_rules} + ${s.ecs_stage}, particles ${s.particles}, 3D items ${s.items3d}, sprites ${s.sprites}, ` +
    `lights ${s.point_lights} + ${s.lights2d} 2D, draw calls ${s.draws}, triangles ${s.triangles}, colours ${img ? colours(img) : 0}`);
}
const peak = (k) => Math.max(...rows.map((r) => r[k]));
need(peak('ecs_rules') >= 3 && peak('ecs_stage') >= 10, `both ECS worlds hold entities (rules up to ${peak('ecs_rules')}, stage up to ${peak('ecs_stage')})`);
need(peak('particles') > 300, `particles are alive (up to ${peak('particles')})`);
need(peak('sprites') >= 8 && peak('items3d') >= 60, `2D sprites and 3D items are drawn in one frame (up to ${peak('sprites')} sprites over ${peak('items3d')} items)`);
need(peak('point_lights') >= 8, `point lights are drawn (up to ${peak('point_lights')})`);
need(peak('colours') >= 400, `the picture has many colours (up to ${peak('colours')} of 32768 levels)`);
need(peak('kills') >= 1 && peak('room') >= 1, `the bot fights and moves on (kills ${peak('kills')}, room ${peak('room')})`);
need(peak('sounds') >= 20, `sounds were started on the mixer (${peak('sounds')}, ${peak('dropped')} dropped by a limit)`);

// the last room: the seraph, from a fresh run's start at its door
await x('x.ember_restart(app, 42n)');
need((await x('x.ember_room(app, 6)')) === 0 && (await stat(0)) === 6, 'the boss room starts');
for (const t of (process.env.EMBER_BOSS_SHOTS || '260,520').split(',').map(Number)) {
  await x(`x.ember_advance(app, ${t})`);
  const img = await grab(`boss${String(t).padStart(4, '0')}`);
  const s = await allStats();
  console.log(`  boss +${t}: hp ${s.hp}; ECS ${s.ecs_rules} + ${s.ecs_stage}, particles ${s.particles}, 3D items ${s.items3d}, sprites ${s.sprites}, lights ${s.point_lights} + ${s.lights2d} 2D, draw calls ${s.draws}, triangles ${s.triangles}, phase ${s.phase}, colours ${img ? colours(img) : 0}`);
}
if (process.env.EMBER_QUICK) { console.log('ember_check: quick run, pictures only'); done(problems.length ? 1 : 0); }
// one picture per switch turned off, each against the full picture of the same tick: a fresh run's second room
await x('x.ember_restart(app, 42n)');
await x('x.ember_advance(app, 420)');
const base = await grab('all_on');
const NAMES = ['fog', 'bloom', 'grade', 'shadow', 'lights', 'particles', 'lights2d', 'lens', 'sprites'];
const changed = {};
for (let i = 0; i < NAMES.length; i++) {
  await x(`x.ember_toggle(app, ${i}, 0)`);
  const img = await grab(`no_${NAMES[i]}`);
  await x(`x.ember_toggle(app, ${i}, 1)`);
  if (img && base) changed[NAMES[i]] = differ(base, img);
}
console.log('pixels changed against the full picture (of', base ? base.length / 4 : 0, '):', JSON.stringify(changed));
for (const [k, n] of Object.entries(changed)) need(n > 200, `turning ${k} off changes the picture (${n} pixels)`);
const again = await grab('all_on_again', false);
// the lens stage adds grain that changes with the frame number, so "the same" allows it: under 30 of 765 per pixel
need(again && base && differ(base, again) === 0, `two pictures of the held game are the same (${again && base ? differ(base, again) : -1} pixels differ)`);

// the mix: the host rendered 800 frames a tick while the bot played (no AudioContext in a headless check); the levels
// are of every frame so far, before the host's knee at 0.8
const mix = { peak: Number(await x('x.ember_mix(app, 0)')), l: Number(await x('x.ember_mix(app, 1)')), r: Number(await x('x.ember_mix(app, 2)')),
  frames: await stat(19), track: await stat(20), voices: await stat(18) };
console.log('mix while the bot played:', JSON.stringify(mix));
need(mix.frames >= 48000 && mix.l > 0.005 && mix.r > 0.005, `the mix has signal on both channels (${(mix.frames / 48000).toFixed(1)} s, rms L ${mix.l.toFixed(4)}, R ${mix.r.toFixed(4)})`);
need(mix.peak < 1.6, `the mix's peak before the knee is ${mix.peak.toFixed(3)} (the knee keeps the output under 1)`);
need(Math.abs(mix.l - mix.r) > 1e-4, `left and right differ: the sounds are positioned (L - R ${(mix.l - mix.r).toFixed(4)})`);
need(mix.track >= 0, `a music track is playing (track ${mix.track})`);

// layered music (#131): the bot plays a fresh run; every 30 ticks, the fight level the music follows, the layers that
// sound and the bar-quantized changes applied so far. A layer change waits for the next bar line (2.4 s, 144 ticks).
const LAYER_MASK = [0b0001, 0b0011, 0b0111, 0b1111];
await x('x.ember_restart(app, 42n)');
const music = [];
for (let t = 30; t <= Number(process.env.EMBER_MUSIC_TICKS || 1800); t += 30) {
  await x('x.ember_advance(app, 30)');
  music.push({ t, room: await stat(0), track: await stat(20), level: await stat(25), mask: await stat(23), switches: await stat(24) });
}
const fightRows = music.filter((r) => r.track === 1 || r.track === 2);
const masks = new Set(fightRows.map((r) => r.mask));
const layersOn = (m) => [0, 1, 2, 3].filter((i) => (m >> i) & 1).length;
console.log('layered music, every 30 ticks (t room track level mask switches):', music.map((r) => `${r.t}:${r.room}/${r.track}/${r.level}/${r.mask.toString(2)}/${r.switches}`).join(' '));
need(fightRows.length > 0, `the fight rooms play the layered loop (${fightRows.length} of ${music.length} samples on track 1 or 2)`);
need(fightRows.every((r) => r.mask > 0 && (r.mask & 1) === 1), 'in the fight rooms the chords layer always sounds, and some layer is on');
need(masks.size >= 3, `the layers change with the fight: ${masks.size} different sets of layers (${[...masks].map((m) => m.toString(2)).join(', ')})`);
need(fightRows.some((r) => layersOn(r.mask) <= 2) && fightRows.some((r) => layersOn(r.mask) >= 3), 'both a thin mix (one or two layers) and a full one (three or four) are heard');
// held for a bar and a bit (174 ticks of the same level), the layers equal layer_mask(level); the deep rooms never go under 1
let settled = 0, matched = 0;
for (let i = 6; i < music.length; i++) {
  const w = music.slice(i - 6, i + 1);
  if (w.every((r) => (r.track === 1 || r.track === 2) && r.track === w[0].track && r.level === w[0].level)) {
    settled++;
    const level = w[0].track === 2 ? Math.max(1, w[0].level) : w[0].level;
    if (music[i].mask === LAYER_MASK[level]) matched++;
  }
}
need(settled > 0 && matched === settled, `after a level holds for seven samples, the layers are layer_mask(level): ${matched} of ${settled}`);
need(music[music.length - 1].switches > music[0].switches, `the music applied bar-quantized changes (${music[0].switches} to ${music[music.length - 1].switches})`);

// save and load: the bytes the host made when a room started bring a fresh page state back to that room
const saved = await js(`(() => { const h = window.host; return h.lastSave ? Array.from(h.lastSave) : null; })()`);
console.log('saves made by the host while the player was in control:', await js('window.host.saves'));
await x('x.ember_demo(app, 0)');
await x('x.ember_restart(app, 7n)');
await x('x.ember_hold(app, 0)');
for (let i = 0; i < 200 && (await js('window.host.saves')) === 0; i++) await sleep(100);
await x('x.ember_hold(app, 1)');
const bytes = await js('window.host.lastSave ? window.host.lastSave.length : 0');
need(bytes > 0, `the host hands the page a save when a run starts (${bytes} bytes)`);
if (bytes > 0) {
  await x('x.ember_demo(app, 2)'); await x('x.ember_restart(app, 99n)'); await x('x.ember_advance(app, 300)');
  const before = await x('BigInt.asUintN(64, x.ember_state_hash(app))');
  const rc = await js('window.host.loadSave(window.host.lastSave)');
  const room = await stat(0), hp = await stat(2);
  need(rc === 0 && room === 0 && hp > 0, `the save loads back (rc ${rc}, room ${room}, hp ${hp})`);
  need((await x('BigInt.asUintN(64, x.ember_state_hash(app))')) !== before, 'loading the save replaces the running state');
}

const col = (k) => costs.map((c) => c[k]).sort((a, b) => a - b);
const med = (a) => a[Math.floor(a.length / 2)];
console.log(`\nframe cost over ${costs.length} captures at ${await js("document.querySelector('canvas').width")} x ${await js("document.querySelector('canvas').height")} on SwiftShader: ` +
  `request to pixels median ${med(col('ms')).toFixed(0)} ms (min ${col('ms')[0].toFixed(0)}), encode median ${med(col('draw')).toFixed(1)} ms`);
console.log('\n| tick | room | ECS rules | ECS stage | particles | 3D items | sprites | point lights | 2D lights | draw calls | triangles | colours |');
console.log('|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|');
for (const r of rows) console.log(`| ${r.t} | ${r.room} | ${r.ecs_rules} | ${r.ecs_stage} | ${r.particles} | ${r.items3d} | ${r.sprites} | ${r.point_lights} | ${r.lights2d} | ${r.draws} | ${r.triangles} | ${r.colours} |`);
console.log(problems.length ? `ember_check: ${problems.length} problem(s)` : 'ember_check: all checks passed');
done(problems.length ? 1 : 0);

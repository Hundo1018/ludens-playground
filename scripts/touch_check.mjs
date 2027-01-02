// Touch check for the Frontier page, on a phone-sized touch screen, through the DevTools protocol (Node built-ins only,
// the same way scripts/host_check.mjs drives Chrome).
//
//   node scripts/touch_check.mjs <chrome> <url> [timeout_s]
//
// The stick (bottom-left) is dragged up and right: the host must receive W and D pressed, and both released when the
// finger lifts. Jump (bottom-right) and R are tapped: each must reach the host as a press and then a release. A drag on
// the canvas away from the controls turns the camera (the look, #146), alone and while the stick is held. Events
// are taken at the host's own input entry (window.host.x.playground_host_input), so the check covers pad -> host.
// Three runs in a row must pass. Prints one line per check; exits non-zero on any failure.
import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { stallLimit } from './stall_limit.mjs';

const [chrome, url, timeoutS = '240'] = process.argv.slice(2);
if (!chrome || !url) { console.error('usage: node scripts/touch_check.mjs <chrome> <url> [timeout_s]'); process.exit(2); }
const KEY = { W: 87, D: 68, SPACE: 32, R: 82 };
const EV_KEY = 1;
const VIEW = { width: 393, height: 851 }; // a phone in portrait

const profile = mkdtempSync(join(tmpdir(), 'touch-check-'));
const proc = spawn(chrome, ['--headless=new', '--no-sandbox', '--disable-gpu-sandbox', `--user-data-dir=${profile}`,
  '--enable-unsafe-webgpu', '--enable-unsafe-swiftshader', '--use-webgpu-adapter=swiftshader',
  '--window-size=393,851', '--remote-debugging-port=0', 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'] });
const finish = (code) => { proc.kill(); try { rmSync(profile, { recursive: true, force: true }); } catch {} process.exit(code); };
stallLimit('touch-check', timeoutS, () => finish(1));

const port = await new Promise((res) => {
  let b = '';
  proc.stderr.on('data', (d) => { b += d; const m = b.match(/DevTools listening on ws:\/\/[^:]+:(\d+)\//); if (m) res(m[1]); });
});
const target = await (await fetch(`http://127.0.0.1:${port}/json/new?about:blank`, { method: 'PUT' })).json();
const ws = new WebSocket(target.webSocketDebuggerUrl);
await new Promise((r) => ws.addEventListener('open', r));
let id = 0; const pending = new Map(); const pageErrors = [];
ws.addEventListener('message', (e) => {
  const m = JSON.parse(e.data);
  if (m.id && pending.has(m.id)) { pending.get(m.id)(m.result ?? m.error); pending.delete(m.id); }
  if (m.method === 'Runtime.exceptionThrown') pageErrors.push(m.params.exceptionDetails.exception?.description ?? 'exception');
});
const send = (method, params = {}) => new Promise((r) => { pending.set(++id, r); ws.send(JSON.stringify({ id, method, params })); });
const js = async (expression) => (await send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true }))?.result?.value;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

await send('Runtime.enable');
await send('Page.enable');
await send('Emulation.setDeviceMetricsOverride', { width: VIEW.width, height: VIEW.height, deviceScaleFactor: 1, mobile: true });
await send('Emulation.setTouchEmulationEnabled', { enabled: true, maxTouchPoints: 5 });
await send('Page.navigate', { url });
// The page is ready when the host has booted and drawn a few frames.
for (let i = 0; i < Number(timeoutS) * 4; i++) {
  if (await js('!!(window.host && window.host.app && window.host.frames > 2)')) break;
  await sleep(250);
}

// Every key the pad sends is recorded by the page in window.host.padLog as [code, down].
await js('window.host.padLog = []');

const touch = (type, points = []) => send('Input.dispatchTouchEvent',
  { type, touchPoints: points.map(([x, y], i) => ({ x, y, id: i })) });
const take = async () => js("(() => { const k = (window.host.padLog || []).map(([key, down]) => ({ key, down: !!down })); window.host.padLog = []; return k; })()");
const pressed = (ev, k) => ev.some((e) => e.key === k && e.down);
const released = (ev, k) => ev.some((e) => e.key === k && !e.down);

// Diagnostics for a failed run: what the pad looks like and what the touch point lands on.
await js(`(() => { window.__pe = []; for (const t of ['pointerdown','pointerup'])
  addEventListener(t, (e) => window.__pe.push(t + ':' + e.pointerType + ':' + (e.target.className || e.target.id || e.target.tagName)), true); })()`);
const diagnose = async (at) => {
  const info = await js(`(() => {
    const zones = [...document.querySelectorAll('.vpad-zone')].map((z) => { const r = z.getBoundingClientRect(); return [Math.round(r.x), Math.round(r.y), Math.round(r.width), Math.round(r.height)]; });
    const top = document.elementFromPoint(${at[0]}, ${at[1]});
    return JSON.stringify({ vpad: document.querySelectorAll('.vpad').length, on: !!document.querySelector('.vpad.on'), zones,
      topAtPoint: top ? (top.className || top.id || top.tagName) : null, view: [innerWidth, innerHeight], pointerEvents: window.__pe, padCalls: window.host.padLog || null });
  })()`);
  console.log('diagnostics:', info);
};
let allOk = true;
for (let run = 1; run <= 3; run++) {
  const results = [];
  const check = (label, ok, detail = '') => {
    results.push(ok);
    console.log(`run ${run}: ${ok ? 'PASS' : 'FAIL'} ${label}${ok || !detail ? '' : ' :: ' + detail}`);
  };

  // 1. Stick, bottom-left. Start inside its zone, drag up and right, hold, then lift.
  const start = [70, VIEW.height - 90];
  await touch('touchStart', [start]);
  await sleep(50);
  await touch('touchMove', [[start[0] + 40, start[1] - 40]]);
  await sleep(50);
  await touch('touchMove', [[start[0] + 60, start[1] - 50]]);
  await sleep(100);
  const during = await take();
  if (!pressed(during, KEY.D)) await diagnose(start);
  check('stick drag presses D (right)', pressed(during, KEY.D), JSON.stringify(during));
  check('stick drag presses W (up)', pressed(during, KEY.W), JSON.stringify(during));
  await touch('touchEnd');
  await sleep(50);
  const afterLift = await take();
  check('lifting the stick releases D', released(afterLift, KEY.D), JSON.stringify(afterLift));
  check('lifting the stick releases W', released(afterLift, KEY.W), JSON.stringify(afterLift));

  // 2. Jump, bottom-right: 76 px, 24 px from the edges.
  await touch('touchStart', [[VIEW.width - 24 - 38, VIEW.height - 24 - 38]]);
  await sleep(50);
  await touch('touchEnd');
  await sleep(50);
  const jump = await take();
  const jd = jump.findIndex((e) => e.key === KEY.SPACE && e.down), ju = jump.findIndex((e) => e.key === KEY.SPACE && !e.down);
  check('Jump tap sends Space press, then release', jd >= 0 && ju > jd, JSON.stringify(jump));

  // 3. R, bottom-right, 56 px, 124 px from the right edge.
  await touch('touchStart', [[VIEW.width - 124 - 28, VIEW.height - 24 - 28]]);
  await sleep(50);
  await touch('touchEnd');
  await sleep(50);
  const reset = await take();
  check('R tap sends R press, then release', pressed(reset, KEY.R) && released(reset, KEY.R), JSON.stringify(reset));

  // 4. Look (#146): a drag that starts on the canvas, away from every control, turns the camera by 0.006 rad a pixel
  // (frontier/world.mojo begin_frame); lifting the finger ends the turn. Then the stick and a look drag at once, two
  // fingers: both reach the host.
  const yaw = () => js('window.host.x.playground_host_frontier_stat(window.host.app, 10)');
  const settle = async () => { let a = await yaw(); for (let i = 0; i < 20; i++) { await sleep(150); const b = await yaw(); if (b === a) return b; a = b; } return a; };
  // the canvas's centre (in portrait the canvas is the top 393 x 221; the controls and the HUD buttons are below it)
  const lookAt = JSON.parse(await js("(() => { const r = document.getElementById('canvas').getBoundingClientRect(); return JSON.stringify([Math.round(r.x + r.width / 2), Math.round(r.y + r.height / 2)]); })()"));
  const yawA = await settle();
  await touch('touchStart', [lookAt]);
  for (let k = 1; k <= 5; k++) { await touch('touchMove', [[lookAt[0] + 30 * k, lookAt[1]]]); await sleep(30); }
  await sleep(150);
  await touch('touchEnd');
  const yawB = await settle();
  const turned = yawB - yawA; // 150 px right: yaw -= 150 * 0.006 rad = -900 mrad
  console.log(`run ${run}: look drag 150 px right at ${lookAt}: yaw ${yawA} -> ${yawB} mrad (${turned}, expected -900)`);
  if (Math.abs(turned + 900) > 90) await diagnose(lookAt);
  check('a 150 px look drag turns the camera by 150 x 0.006 rad within 10 %', Math.abs(turned + 900) <= 90, `yaw ${yawA} -> ${yawB} mrad`);
  check('the look drag sends no key', (await take()).length === 0);
  await sleep(300);
  check('after the finger lifts the camera stays', Math.abs((await settle()) - yawB) <= 1, `yaw ${yawB} -> ${await yaw()}`);
  // two fingers: the stick held right while another finger turns the camera left
  const yawC = await settle();
  await touch('touchStart', [start]);
  await touch('touchMove', [[start[0] + 60, start[1]]]);
  await touch('touchStart', [[start[0] + 60, start[1]], lookAt]);
  for (let k = 1; k <= 5; k++) { await touch('touchMove', [[start[0] + 60, start[1]], [lookAt[0] - 20 * k, lookAt[1]]]); await sleep(30); }
  await sleep(150);
  const both = await take();
  await touch('touchEnd');
  const yawD = await settle();
  console.log(`run ${run}: two fingers, look 100 px left: yaw ${yawC} -> ${yawD} mrad (${yawD - yawC}, expected +600)`);
  check('two fingers: the stick presses D while the other finger looks', pressed(both, KEY.D), JSON.stringify(both));
  check('two fingers: a 100 px look left turns the camera by +600 mrad within 10 %', Math.abs((yawD - yawC) - 600) <= 60, `yaw ${yawC} -> ${yawD} mrad`);
  check('two fingers: lifting both releases D', released(await take(), KEY.D));

  check('no page exceptions', pageErrors.length === 0, pageErrors.join(' | '));
  if (!results.every(Boolean)) allOk = false;
}
console.log(allOk ? 'touch-check: PASS (3 runs)' : 'touch-check: FAIL');
finish(allOk ? 0 : 1);

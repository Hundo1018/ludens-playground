// Record the playground page frame by frame in headless Chrome: a video frame is exactly 1 / fps seconds, however long the
// software GPU takes to draw it. The page runs two frames for each: one is drawn and copied, the next one hands the copy over. The PNGs are raw material for ffmpeg, as the last line printed says.
// usage: node scripts/page_record.mjs <chrome> <url> <out-dir> [frames=300] [fps=30] [warmup_frames=60] [timeout_s=1800]
// The url gets ?fixeddt=<2 fps>. Optional environment: PRE_JS, an expression awaited in the page before the first frame.
import { spawn } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { png } from './frame_png.mjs';
import { stallLimit } from './stall_limit.mjs';

const [chrome, pageUrl, outDir, framesS = '300', fpsS = '30', warmS = '60', timeoutS = '1800'] = process.argv.slice(2);
mkdirSync(outDir, { recursive: true });
const url = new URL(pageUrl);
url.searchParams.set('fixeddt', String(2 * Number(fpsS)));
url.searchParams.set('offscreen', '');
const profile = mkdtempSync(join(tmpdir(), 'page-record-'));
const proc = spawn(chrome, ['--headless=new', '--no-sandbox', '--disable-gpu-sandbox', `--user-data-dir=${profile}`,
  '--enable-unsafe-webgpu', '--enable-unsafe-swiftshader', '--use-webgpu-adapter=swiftshader',
  '--window-size=1320,900', '--remote-debugging-port=0', 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'] });
const done = (c) => { proc.kill(); try { rmSync(profile, { recursive: true, force: true }); } catch {} process.exit(c); };
stallLimit('page-record', timeoutS, () => done(1));
const port = await new Promise((res) => { let b = ''; proc.stderr.on('data', (d) => { b += d; const m = b.match(/DevTools listening on ws:\/\/[^:]+:(\d+)\//); if (m) res(m[1]); }); });
const target = await (await fetch(`http://127.0.0.1:${port}/json/new?about:blank`, { method: 'PUT' })).json();
const ws = new WebSocket(target.webSocketDebuggerUrl);
await new Promise((r) => ws.addEventListener('open', r));
let id = 0; const pending = new Map();
ws.addEventListener('message', (e) => { const m = JSON.parse(e.data); if (m.id && pending.has(m.id)) { pending.get(m.id)(m.result ?? m.error); pending.delete(m.id); } });
const send = (method, params = {}) => new Promise((r) => { pending.set(++id, r); ws.send(JSON.stringify({ id, method, params })); });
const js = async (expression) => {
  const r = await send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
  if (r?.exceptionDetails) { console.log('page-record: page error: ' + (r.exceptionDetails.exception?.description || r.exceptionDetails.text)); done(1); }
  return r?.result?.value;
};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
await send('Runtime.enable');
await send('Page.enable');
// once window.__hold is set, the page's animation callbacks wait for window.__frame(); window.__mapped is the last read-back
await send('Page.addScriptToEvaluateOnNewDocument', { source: `(() => {
  const raf = window.requestAnimationFrame.bind(window);
  let waiting = [];
  window.requestAnimationFrame = (f) => (window.__hold ? waiting.push(f) : raf((t) => (window.__hold ? waiting.push(f) : f(t))));
  const map = GPUBuffer.prototype.mapAsync;
  GPUBuffer.prototype.mapAsync = function (...a) { return window.__mapped = map.apply(this, a); };
  window.__frame = () => { const now = waiting; waiting = []; for (const f of now) f(performance.now()); };
})()` });
await send('Page.navigate', { url: url.href });
for (let i = 0; i < 1200; i++) { if ((await js('window.host && window.host.assetsDone && window.host.frames')) >= 10 || (await js('window.host && window.host.error'))) break; await sleep(100); }
if (process.env.PRE_JS) await js(process.env.PRE_JS);
await js('window.__hold = true');
await sleep(200);
for (let i = 0; i < Number(warmS); i++) { await js('window.__frame()'); await sleep(5); }
const GRAB = `(async () => {
  const s = window.host, x = s.x, app = s.app, c = document.querySelector('canvas');
  x.playground_host_request_capture(app);
  window.__frame();
  if (s.error) throw new Error(s.error);
  await window.__mapped;
  await new Promise((r) => setTimeout(r, 0));
  window.__frame();
  if (s.error) throw new Error(s.error);
  const p = x.playground_host_capture_ptr(app); if (p === 0n) throw new Error('the capture did not complete');
  const pitch = x.playground_host_capture_pitch(app), w = c.width, h = c.height;
  const d = s.rt.bytes(p, pitch * h).slice(); x.playground_host_capture_release(app);
  let bin = ''; for (let i = 0; i < d.length; i += 8192) bin += String.fromCharCode(...d.subarray(i, i + 8192));
  return { w, h, pitch, b64: btoa(bin) };
})()`;
for (let k = 0; k < Number(framesS); k++) {
  const r = await js(GRAB);
  const bytes = Buffer.from(r.b64, 'base64'); const rgba = new Uint8Array(r.w * r.h * 4);
  for (let y = 0; y < r.h; y++) for (let xx = 0; xx < r.w; xx++) {
    const o = y * r.pitch + xx * 4, q = (y * r.w + xx) * 4;
    rgba[q] = bytes[o]; rgba[q + 1] = bytes[o + 1]; rgba[q + 2] = bytes[o + 2]; rgba[q + 3] = 255;
  }
  writeFileSync(join(outDir, `${String(k).padStart(5, '0')}.png`), png(r.w, r.h, rgba));
}
console.log(`page-record: ${framesS} frames in ${outDir}; ffmpeg -framerate ${fpsS} -i ${outDir}/%05d.png -pix_fmt yuv420p out.mp4`);
done(0);

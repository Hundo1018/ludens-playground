// Load a page in headless Chrome and print what it says: console messages, uncaught exceptions, and every few seconds
// window.host's frames, assets and error. For a page that starts but draws nothing (no frames), to see why.
//
//   node scripts/page_probe.mjs <chrome> <url> [seconds=60]
import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const [chrome, url, secondsArg] = process.argv.slice(2);
if (!chrome || !url) { console.log('usage: node scripts/page_probe.mjs <chrome> <url> [seconds]'); process.exit(2); }
const seconds = Number(secondsArg || 60);
const profile = mkdtempSync(join(tmpdir(), 'page-probe-'));
const proc = spawn(chrome, ['--headless=new', '--no-sandbox', '--disable-gpu-sandbox', `--user-data-dir=${profile}`,
  '--enable-unsafe-webgpu', '--enable-unsafe-swiftshader', '--use-webgpu-adapter=swiftshader',  // as the other checks
  '--window-size=960,600', '--remote-debugging-port=0', 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'] });
const done = (rc) => { try { proc.kill('SIGKILL'); } catch {} try { rmSync(profile, { recursive: true, force: true }); } catch {} process.exit(rc); };
const port = await new Promise((res) => { let b = ''; proc.stderr.on('data', (d) => { b += d; const m = b.match(/DevTools listening on ws:\/\/[^:]+:(\d+)\//); if (m) res(m[1]); }); });
const target = await (await fetch(`http://127.0.0.1:${port}/json/new?about:blank`, { method: 'PUT' })).json();
const ws = new WebSocket(target.webSocketDebuggerUrl);
await new Promise((r) => ws.addEventListener('open', r));
let id = 0; const pending = new Map();
ws.addEventListener('message', (e) => {
  const m = JSON.parse(e.data);
  if (m.id && pending.has(m.id)) { pending.get(m.id)(m.result ?? m.error); pending.delete(m.id); return; }
  if (m.method === 'Runtime.consoleAPICalled') console.log(`console.${m.params.type}:`, m.params.args.map((a) => a.value ?? a.description ?? a.type).join(' '));
  if (m.method === 'Runtime.exceptionThrown') console.log('exception:', m.params.exceptionDetails.exception?.description ?? m.params.exceptionDetails.text);
  if (m.method === 'Log.entryAdded') console.log(`log.${m.params.entry.level}:`, m.params.entry.text, m.params.entry.url || '');
});
const send = (method, params = {}) => new Promise((r) => { pending.set(++id, r); ws.send(JSON.stringify({ id, method, params })); });
const js = async (expression) => (await send('Runtime.evaluate', { expression, returnByValue: true }))?.result?.value;
await send('Runtime.enable');
await send('Log.enable');
await send('Page.enable');
await send('Page.navigate', { url });
for (let t = 0; t < seconds; t += 5) {
  await new Promise((r) => setTimeout(r, 5000));
  const s = await js('window.host ? JSON.stringify({frames: window.host.frames, calls: window.host.calls, assets: window.host.assets, error: window.host.error}) : "no window.host"');
  console.log(`page-probe ${t + 5} s:`, s);
}
done(0);

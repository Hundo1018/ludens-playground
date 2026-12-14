// The Ember page: loads ember.wasm (app/ember_host.mojo) with the engine's JavaScript runtime, hands it the atlas, the
// font, four textures, 41 clips, 3 streamed music tracks and the 4 layers of the fight rooms' loop, forwards keyboard,
// gamepad and touch as the events the engine's action map reads, plays the host's mix through an AudioWorklet, and keeps the save in localStorage.
// Plain JavaScript: the page has no build step.
import { instantiate } from "./host.mjs";
import { createImports as wgpuImports } from "./webgpu_host.mjs";
import { Runtime } from "./webgpu_runtime.mjs";
import { loadAsset, stageAsset } from "./assets.mjs";
import { withViewRefs } from "./view_refs.mjs"; // the engine's TextureView reference counts: the post stages share views

const params = new URLSearchParams(location.search);
const canvas = document.getElementById("canvas");
if (params.has("w") && params.has("h")) { canvas.width = Number(params.get("w")); canvas.height = Number(params.get("h")); }
const stats = (window.host = { frames: 0, error: "", frameMs: 0, app: 0n, rt: null, x: null, art: false, font: false, textures: 0,
  clips: 0, tracks: 0, layers: 0, audioReady: false, audioPlayed: 0, audioUnderruns: 0, times: [], intervals: [], haptics: 0, saves: 0 });
const fail = (e) => { stats.error = String(e); document.getElementById("log").textContent = String(e); };

// GLFW codes (the numbers ludens-engine's keys table gives); pad buttons and axes as game/action_map.mojo reads them
const KEYS = { KeyA: 65, KeyD: 68, KeyW: 87, KeyS: 83, KeyJ: 74, KeyK: 75, KeyL: 76, KeyR: 82, Space: 32, ShiftLeft: 340,
  ArrowRight: 262, ArrowLeft: 263, ArrowDown: 264, ArrowUp: 265 };
const EV_KEY = 1, EV_AXIS = 5, ACTION_RELEASE = 0, ACTION_PRESS = 1, ACTION_REPEAT = 2;
const PAD_BUTTON_BASE = 400, PAD_BUTTON_STRIDE = 20, GAMEPADS = 3, VPAD_DEVICE = 3;
const TEXTURES = [[2, "castle_brick_07.ltexture"], [3, "medieval_blocks_02.ltexture"], [4, "brown_planks_03.ltexture"], [5, "plastered_wall_02.ltexture"]];
const SAVE_KEY = "ludens-ember-save-1";

async function boot() {
  const [layout, enums, bytes, index] = await Promise.all([
    fetch("./webgpu_layout.json").then((r) => r.json()),
    fetch("./webgpu_enum_strings.json").then((r) => r.json()),
    fetch("./ember.wasm").then((r) => r.arrayBuffer()),
    fetch("./assets/index.json").then((r) => r.json()),
  ]);
  const wrt = new Runtime(layout, enums);
  const rt = await instantiate(bytes, { libs: [() => ({ env: withViewRefs(wgpuImports(wrt)) })] });
  wrt.attach(rt);
  const x = rt.exports;
  stats.rt = rt; stats.x = x;
  const [sel, len] = rt.str_in("#" + canvas.id);
  const app = x.ember_init(sel, len, canvas.width, canvas.height);
  if (app === 0n) throw new Error("ember_init failed");
  stats.app = app;
  if (params.has("offscreen")) x.ember_offscreen(app, 1); // headless checks: never draw to the canvas
  if (params.has("nohud")) x.ember_hud(app, 0);

  // every asset is checked against its sha256 by the engine's loader, copied into wasm memory, handed over, then freed
  const asset = (name, max = 16 * 1024 * 1024) => loadAsset(new URL("./assets/" + name, location.href).href, index[name].sha256, { maxBytes: max });
  const give = (b, call) => { const s = stageAsset(rt, b); try { if (call(BigInt(s.ptr), BigInt(s.len)) !== 0) throw new Error("the host refused an asset"); } finally { s.free(); } };
  await asset("ember.latlas").then((b) => { give(b, (p, n) => x.ember_load(app, 0, p, n)); stats.art = true; });
  asset("NotoSansTC-Regular-24.lfont").then((b) => { give(b, (p, n) => x.ember_load(app, 1, p, n)); stats.font = true; }).catch(fail);
  for (const [layer, name] of TEXTURES) asset(name).then((b) => { give(b, (p, n) => x.ember_load(app, layer, p, n)); stats.textures++; }).catch(fail);

  // sound: clips first (the events need every clip), then the music streams, largest last
  const audio = JSON.parse(new TextDecoder().decode(await asset("audio.json")));
  const audioLoaded = (async () => {
    await Promise.all(audio.clips.map((c) => asset(c.name + ".lsound").then((b) => {
      const [np, nl] = rt.str_in(c.name);
      give(b, (p, n) => x.ember_load_clip(app, np, nl, p, n));
      stats.clips++;
    })));
    if (x.ember_audio_ready(app) !== 0) throw new Error("ember_audio_ready failed");
    stats.audioReady = true;
    for (const t of audio.tracks) {
      await asset(t.name + ".mp3").then((b) => { give(b, (p, n) => x.ember_load_track(app, t.index, p, n)); stats.tracks++; });
    }
    // the layered loop of the fight rooms: four FLAC layers, each decoded once into the mixer's music (#131)
    for (let i = 0; i < audio.layers.length; i++) {
      await asset(audio.layers[i].name + ".flac").then((b) => { give(b, (p, n) => x.ember_load_layer(app, i, p, n)); stats.layers++; });
    }
  })().catch(fail);
  stats.audioLoaded = audioLoaded;

  // The audio context starts on the first key, button or touch (browsers allow sound only after a gesture). The worklet
  // asks for blocks; the page renders them from the host's mix and posts them back (no SharedArrayBuffer on Pages).
  let audioCtx = null, gain = null, muted = false;
  const ensureAudio = async () => {
    if (audioCtx || params.has("offscreen")) return;
    audioCtx = new AudioContext({ sampleRate: 48000 });
    await audioCtx.audioWorklet.addModule("./worklet.js");
    const node = new AudioWorkletNode(audioCtx, "ring-player", { outputChannelCount: [2], processorOptions: { capacity: 8192 } });
    const BLOCK = 128, TARGET = 4096;
    const scratch = rt.alloc(BLOCK * 2 * 4);
    let sent = 0;
    const topUp = (played) => {
      const blocks = Math.floor((TARGET - (sent - played)) / BLOCK);
      if (blocks <= 0) return;
      const out = new Float32Array(blocks * BLOCK * 2);
      for (let b = 0; b < blocks; b++) {
        if (x.ember_audio_render(app, BigInt(scratch), BLOCK) === 0) out.set(rt.f32(scratch, BLOCK * 2), b * BLOCK * 2); // silence until the mixer exists
      }
      sent += blocks * BLOCK;
      node.port.postMessage(out, [out.buffer]);
    };
    node.port.onmessage = (e) => { try { stats.audioPlayed = e.data.played; stats.audioUnderruns = e.data.underruns; topUp(e.data.played); } catch (err) { fail(err); } };
    gain = audioCtx.createGain();
    gain.gain.value = muted ? 0 : 1;
    node.connect(gain).connect(audioCtx.destination);
    topUp(0);
    await audioCtx.resume();
  };
  const muteButton = document.getElementById("mute");
  const setMute = (m) => { muted = m; if (gain) gain.gain.value = m ? 0 : 1; muteButton.textContent = "靜音：" + (m ? "開" : "關"); };
  muteButton.onclick = () => { setMute(!muted); ensureAudio().catch(fail); };

  const send = (kind, key, action, x0 = 0, y0 = 0) => x.ember_input(app, kind, key, action, 0, x0, y0);
  const key = (e, action) => {
    if (e.code === "KeyH" && action === ACTION_PRESS && !e.repeat) { stats.hud = !(stats.hud ?? true); x.ember_hud(app, stats.hud ? 1 : 0); return; }
    if (e.code === "KeyM" && action === ACTION_PRESS && !e.repeat) { setMute(!muted); return; }
    const code = KEYS[e.code];
    if (code === undefined) return;
    if (e.code === "Space" || e.code.startsWith("Arrow")) e.preventDefault();
    ensureAudio().catch(fail);
    send(EV_KEY, code, action === ACTION_PRESS && e.repeat ? ACTION_REPEAT : action);
  };
  addEventListener("keydown", (e) => key(e, ACTION_PRESS));
  addEventListener("keyup", (e) => key(e, ACTION_RELEASE));
  addEventListener("blur", () => x.ember_release_input(app));

  // gamepads: every button as a key code, every axis as an AXIS event when it changes; rumble through the same pad
  const padState = new Map();
  let lastPad = null;
  const pollPads = () => {
    const list = navigator.getGamepads ? navigator.getGamepads() : [];
    for (const g of list) {
      if (!g || g.mapping !== "standard" || g.index >= GAMEPADS) continue;
      let st = padState.get(g.index);
      if (!st) padState.set(g.index, (st = { buttons: [], axes: [] }));
      g.buttons.forEach((b, i) => {
        if (i >= PAD_BUTTON_STRIDE || b.pressed === !!st.buttons[i]) return;
        st.buttons[i] = b.pressed;
        if (b.pressed) { ensureAudio().catch(fail); lastPad = g; }
        send(EV_KEY, PAD_BUTTON_BASE + PAD_BUTTON_STRIDE * g.index + i, b.pressed ? ACTION_PRESS : ACTION_RELEASE);
      });
      g.axes.forEach((v, i) => { if (i < 8 && v !== st.axes[i]) { st.axes[i] = v; send(EV_AXIS, i, g.index, v, 0); } });
    }
  };

  // touch: a stick on the left and three buttons on the right, as device 3 of the action map (vpad:a0, vpad:b0 ..)
  const pad = document.getElementById("pad");
  if (matchMedia("(pointer: coarse)").matches || params.has("touch")) pad.classList.add("on");
  const stick = document.getElementById("stick"), knob = document.getElementById("knob");
  const axis = (ax, ay) => { send(EV_AXIS, 0, VPAD_DEVICE, ax, 0); send(EV_AXIS, 1, VPAD_DEVICE, ay, 0); knob.style.left = 35 + ax * 30 + "%"; knob.style.top = 35 + ay * 30 + "%"; };
  const stickAt = (e) => {
    const r = stick.getBoundingClientRect();
    let ax = ((e.clientX - r.left) / r.width - 0.5) * 2.4, ay = ((e.clientY - r.top) / r.height - 0.5) * 2.4;
    const m = Math.hypot(ax, ay); if (m > 1) { ax /= m; ay /= m; }
    axis(ax, ay);
  };
  stick.addEventListener("pointerdown", (e) => { stick.setPointerCapture(e.pointerId); ensureAudio().catch(fail); stickAt(e); });
  stick.addEventListener("pointermove", (e) => { if (stick.hasPointerCapture(e.pointerId)) stickAt(e); });
  for (const ev of ["pointerup", "pointercancel"]) stick.addEventListener(ev, () => axis(0, 0));
  for (let b = 0; b < 3; b++) {
    const el = document.getElementById("b" + b), code = PAD_BUTTON_BASE + PAD_BUTTON_STRIDE * VPAD_DEVICE + b;
    el.addEventListener("pointerdown", (e) => { el.setPointerCapture(e.pointerId); el.classList.add("down"); ensureAudio().catch(fail); send(EV_KEY, code, ACTION_PRESS); });
    for (const ev of ["pointerup", "pointercancel"]) el.addEventListener(ev, () => { el.classList.remove("down"); send(EV_KEY, code, ACTION_RELEASE); });
  }

  // the save: the host makes one when a room starts; the page keeps the newest
  const b64 = (u8) => { let s = ""; for (let i = 0; i < u8.length; i += 8192) s += String.fromCharCode(...u8.subarray(i, i + 8192)); return btoa(s); };
  const takeSave = () => {
    const n = Number(x.ember_save_len(app));
    if (n === 0) return;
    const bytes = rt.bytes(x.ember_save_ptr(app), n).slice();
    x.ember_save_taken(app);
    stats.saves++; stats.lastSave = bytes;
    try { localStorage.setItem(SAVE_KEY, b64(bytes)); } catch { /* storage may be off: the run still plays */ }
  };
  const loadSave = (bytes) => { let rc = -1; give(bytes, (p, n) => (rc = x.ember_load_save(app, p, n), 0)); return rc; };
  stats.loadSave = loadSave;
  const cont = document.getElementById("continue");
  let stored = null;
  try { stored = localStorage.getItem(SAVE_KEY); } catch { /* no storage */ }
  if (stored) {
    cont.hidden = false;
    cont.onclick = () => { ensureAudio().catch(fail); if (loadSave(Uint8Array.from(atob(stored), (c) => c.charCodeAt(0))) !== 0) fail("這份存檔讀不進來"); cont.hidden = true; };
  }

  const haptic = () => {
    const v = x.ember_haptic(app);
    if (v === 0) return;
    stats.haptics++;
    const ms = Math.floor(v / 1000), strength = (v % 1000) / 255;
    const act = lastPad && navigator.getGamepads()[lastPad.index]?.vibrationActuator;
    if (act?.playEffect) act.playEffect("dual-rumble", { duration: ms, strongMagnitude: strength, weakMagnitude: strength * 0.6 }).catch(() => {});
    else if (pad.classList.contains("on") && navigator.vibrate) navigator.vibrate(ms);
  };

  const line = document.getElementById("stats");
  const stat = (i) => Number(x.ember_stat(app, i));
  let last = performance.now();
  const frame = (now) => {
    try {
      stats.intervals.push(now - last); if (stats.intervals.length > 600) stats.intervals.shift();
      const dt = Math.min(Math.max((now - last) / 1000, 0), 0.1); last = now;
      pollPads();
      const t0 = performance.now();
      const r = x.ember_frame(app, dt);
      stats.frameMs = performance.now() - t0;
      x.ember_set_frame_ms(app, stats.frameMs);
      if (r < 0) throw new Error("ember_frame returned " + r);
      if (r === 1) { stats.frames++; stats.times.push(stats.frameMs); if (stats.times.length > 600) stats.times.shift(); }
      takeSave();
      haptic();
      if (stats.frames % 30 === 0) line.textContent = `幀 ${stats.frameMs.toFixed(1)} ms　ECS 實體 ${stat(7) + stat(8)}　粒子 ${stat(9)}　精靈 ${stat(11)}　點光源 ${stat(12)}　聲音 ${stat(18)}`;
      requestAnimationFrame(frame);
    } catch (e) { fail(e); }
  };
  requestAnimationFrame(frame);
}

boot().catch(fail);

"""The page host of Ember (ember/, docs/skill-games.md): 2D pixel characters over a lit 3D hall, in one frame.

    passes   Then[ShadowPass, Then[DefaultPasses, Then[SpritePass, ParticlePass]]]
             sun shadow map and point-light shadow tiles, the hall's boxes, the sprites, the particles
    stages   ThenPost[VolumetricFog, ThenPost[Bloom, ThenPost[Grade, Stage[EmberLens]]]]
             light shafts through the windows, bloom, a grading LUT, the game's own lens (fringe, hurt edge, grey, flash)
    caps     RenderCaps.samples = 4 (MSAA; no FXAA, which would blur the pixel art)

The perspective camera of the hall and the orthographic camera of the sprite pass agree on the plane z = 0
(ember/stage.mojo `Stage.camera`), where the characters stand; nothing of the hall is nearer than that plane, because the
sprite pass has no depth test.

    ember_init(selector, width, height)        ember_frame(app, dt)
    ember_load(app, kind, ptr, len)            0 atlas, 1 font, 2 .. 5 the .ltexture of that texture layer
    ember_load_clip(app, name, ptr, len)       one .lsound by name; ember_load_track(app, index, ptr, len) one MP3
    ember_audio_ready(app)                     every clip is in: the events are made
    ember_audio_render(app, dst, frames)       the mix, for the page's AudioWorklet
    ember_input(app, kind, key, action, mods, x, y)      GLFW-coded events, gamepad buttons and axes included
    ember_save_len / ember_save_ptr / ember_save_taken / ember_load_save      the save bytes, for localStorage
    ember_haptic(app)                          the next rumble pulse, ms * 1000 + strength (0 .. 255)

The engine's shell (`AppOf`) cannot run this game: its exports are bound to its own demo game, and a `GameMode` has no
way to hand it point lights, an atmosphere, post parameters, a particle system or asset bytes. docs/skill-games.md lists
those as engine gaps. Build: scripts/build_ember.sh; check: scripts/ember_check.mjs."""
from ember.mode import EmberMode
from ember.level import RUN_ROOMS
from ember.stage import StageLight, TEX_LAYERS, Track
from ember.sound import (
    CUES, audio_events, track_name, TRACK_COUNT, layer_name, layer_mask, layer_level, LAYER_COUNT,
    LAYER_BEATS_PER_BAR, LAYER_BARS,
)
from game.camera_view import View
from game.controls import Controls
from game.draw_item import DrawItem, MAT_SKY
from game.scene2d import Scene2D
from game.sprite_atlas import parse_latlas
from geometry.vec import Real, Vec3
from hud import Hud
from render3d import SceneRendererOf, DefaultPasses
from app.assets import parse_ltexture
from app.audio_assets import lsound_to_mono
from app.audio_event import parse_events
from app.audio_space import ReverbParams
from app.controls import InputTimes, pointer_state, read_frame
from app.lights import PointLight, sky_environment, sun_shadow_vp
from app.audio_stream import AudioStream
from app.mixer import Mixer, BUS_MUSIC, BUS_SFX
from app.music import MusicTrack
from app.particle_pass import ParticlePass
from app.post import ThenPost, Stage, Style
from app.post_fx import Bloom, Grade, graded_lut
from app.render_pass import Then
from app.render_res import RenderCaps
from app.shadow_pass import ShadowPass
from app.sprite_pass import SpritePass
from app.volumetric import VolumetricFog
from ui.draw import Color, DrawList
from ui.geom import Rect
from ui.sdf_font import SdfFont
from wgpu import raw_alloc
from wgpu import WGPUTextureFormat, WGPUTextureHandle, WGPUTextureUsage
from wgpu.buffer import MapRequest
from wgpu.capture import FrameCapture, padded_row_pitch
from wgpu.rendercanvas.glfw import MojoInputEvent
from wgpu.rendercanvas.input import InputState
from wgpu.surface import Surface, create_surface_canvas
from wgpu.texture import Texture
from wgpu.web.boot import GPUBoot
from std.time import perf_counter_ns


struct EmberLens(Style):
    """The game's last stage. `frame.user` (Stage.lens): x colour fringe (a heavy hit), y red edge (hurt, low health),
    z grey (death), w white flash; w below 0 darkens instead (a room fades in, the picture behind the end screen: the
    HUD's rectangles are not blended, so the dimming cannot be a HUD fill)."""

    comptime NAME: StaticString = "ember_lens"
    comptime AFTER: StaticString = ""
    comptime WGSL: StaticString = """
fn style(uv : vec2<f32>, px : vec2<f32>) -> vec3<f32> {
  let u = frame.user;
  if u.x < 0.0 { return src_at(uv); }
  let d = uv - 0.5;
  let r2 = dot(d, d);
  let k = (0.004 + u.x * 0.05) * r2;
  var c = vec3<f32>(src_at(uv + d * k).r, src_at(uv).g, src_at(uv - d * k).b);
  let g = luma(c);
  c = mix(c, vec3<f32>(g * 1.04, g * 0.98, g * 0.9), u.z);
  c += vec3<f32>(1.0, 0.92, 0.8) * max(u.w, 0.0);
  c *= 1.0 + min(u.w, 0.0);
  c *= mix(0.3, 1.0, vignette(uv, 1.25));
  let edge = smoothstep(0.1, 0.5, r2) * u.y;
  c = mix(c, vec3<f32>(0.7, 0.03, 0.02), edge * 0.65);
  c += (hash21(px + vec2<f32>(frame.t.y * 7.0, frame.t.y * 3.0)) - 0.5) * 0.022;
  return clamp(c, vec3<f32>(0.0), vec3<f32>(1.0));
}
"""


comptime Passes = Then[ShadowPass, Then[DefaultPasses, Then[SpritePass, ParticlePass]]]
comptime Look = ThenPost[VolumetricFog, ThenPost[Bloom, ThenPost[Grade, Stage[EmberLens]]]]
comptime Renderer = SceneRendererOf[Passes, Look]

comptime FX_COUNT = 9  # the cases of `Fx`

comptime AUDIO_RATE = 48000
comptime MAX_LIGHTS = 16  # the renderer's point-light array
comptime MAX_SHADOWED = 2  # point lights with shadow tiles (six tiles each)
comptime MUSIC_DB: Float32 = -13.0
comptime SFX_DB: Float32 = -5.0
comptime CLIP_KNEE: Float32 = 0.8  # the mix above this is bent toward 1 (the engine's mixer has no limiter)
comptime FADE_PER_FRAME: Float32 = 0.03  # a track change: about half a second at 60 frames a second

comptime MOON = (-0.2, 0.55, -0.81)  # toward the moon: behind the back wall, so its light comes in through the windows


def v3(x: Float64, y: Float64, z: Float64) -> Vec3:
    return Vec3(Real(x), Real(y), Real(z), 0)


enum Fx(Equatable, ImplicitlyCopyable, Writable):
    """A switch of ember_toggle; the check turns each off and compares pictures."""

    case fog
    case bloom
    case grade
    case shadow
    case lights
    case particles
    case lights2d
    case lens
    case sprites

    def code(self) -> Int:
        match self:
            case .fog:
                return 0
            case .bloom:
                return 1
            case .grade:
                return 2
            case .shadow:
                return 3
            case .lights:
                return 4
            case .particles:
                return 5
            case .lights2d:
                return 6
            case .lens:
                return 7
            case .sprites:
                return 8

    @staticmethod
    def from_code(code: Int) -> Optional[Self]:
        """None for a number no case has."""
        match code:
            case 0:
                return Self.fog
            case 1:
                return Self.bloom
            case 2:
                return Self.grade
            case 3:
                return Self.shadow
            case 4:
                return Self.lights
            case 5:
                return Self.particles
            case 6:
                return Self.lights2d
            case 7:
                return Self.lens
            case 8:
                return Self.sprites
            case _:
                return None


union Load(Copyable, Movable):
    """What `ember_load` is given, from its `kind`."""

    case atlas()
    case font()
    case texture(Int)  # the layer

    @staticmethod
    def from_code(code: Int) -> Optional[Self]:
        """None for a number that names nothing."""
        if code == 0:
            return Self.atlas()
        if code == 1:
            return Self.font()
        if code < TEX_LAYERS and code >= 2:
            return Self.texture(code)
        return None


struct Host(Movable):
    var boot: GPUBoot
    var surface: Surface
    var width: UInt32
    var height: UInt32
    var configured: Bool
    var mode: EmberMode
    var controls: Controls
    var input: InputState
    var input_times: InputTimes
    var scene2d: Scene2D
    var renderer: Optional[Renderer]
    var hud: Optional[Hud]
    var font: List[UInt8]
    var format: UInt32
    var art: Bool  # the atlas is bound
    var tex: List[List[List[UInt8]]]  # the mip levels of texture layer i, empty until loaded
    var tex_done: List[Bool]
    var fx: List[Bool]
    var hud_on: Bool
    var demo: Bool  # the bot plays until the first press
    var hold: Bool
    var mixer: Optional[Mixer]
    var cue_events: List[Int]
    var tracks: List[Optional[Int]]  # stream ids by `Track.code()`, None until loaded
    var track: Optional[Track]  # the track playing
    var track_gain: Float32
    var layers: List[List[Float32]]  # the layered loop's PCM (stereo, the mixer's rate) by layer, empty until loaded
    var music_id: Optional[Int]  # the layered loop's track in the mixer's Music, None until every layer is loaded
    var leaving: Bool  # the layered loop is being let out: every layer off at the next bar, then the next track
    var played: Int
    var dropped: Int
    var rendered: Int
    var mix_peak: Float32  # of the frames rendered so far, before the knee
    var mix_l: Float64  # sum of squares, left and right
    var mix_r: Float64
    var mix: List[Float32]
    var save: List[UInt8]
    var haptic: Int
    var capture: Optional[FrameCapture]
    var capture_target: Optional[Texture]
    var capture_req: Optional[MapRequest]
    var capture_ptr: UInt64
    var want_capture: Bool
    var offscreen: Bool
    var frame_ms: Float32
    var step_ms: Float32
    var draw_ms: Float32
    var n_items: Int
    var n_sprites: Int
    var n_lights: Int
    var n_lights2d: Int
    var time: Float64

    def __init__(out self, selector: String, width: UInt32, height: UInt32) raises:
        self.boot = GPUBoot("ember")
        self.surface = create_surface_canvas(self.boot.instance.lib(), self.boot.instance.handle(), selector)
        self.width = width
        self.height = height
        self.configured = False
        self.mode = EmberMode()
        self.mode.attract = True
        self.controls = Controls.for_game(self.mode.actions_text())
        self.input = InputState()
        self.input_times = InputTimes()
        self.scene2d = Scene2D()
        self.renderer = None
        self.hud = None
        self.font = List[UInt8]()
        self.format = 0
        self.art = False
        self.tex = List[List[List[UInt8]]]()
        self.tex_done = List[Bool]()
        for _ in range(TEX_LAYERS):
            self.tex.append(List[List[UInt8]]())
            self.tex_done.append(False)
        self.fx = List[Bool]()
        for _ in range(FX_COUNT):
            self.fx.append(True)
        self.hud_on = True
        self.demo = True
        self.hold = False
        self.mixer = None
        self.cue_events = List[Int]()
        self.tracks = List[Optional[Int]]()
        for _ in range(TRACK_COUNT):
            self.tracks.append(None)
        self.track = None
        self.track_gain = 0
        self.layers = List[List[Float32]]()
        for _ in range(LAYER_COUNT):
            self.layers.append(List[Float32]())
        self.music_id = None
        self.leaving = False
        self.played = 0
        self.dropped = 0
        self.rendered = 0
        self.mix_peak = 0
        self.mix_l = 0
        self.mix_r = 0
        self.mix = List[Float32]()
        self.save = List[UInt8]()
        self.haptic = 0
        self.capture = None
        self.capture_target = None
        self.capture_req = None
        self.capture_ptr = 0
        self.want_capture = False
        self.offscreen = False
        self.frame_ms = 0
        self.step_ms = 0
        self.draw_ms = 0
        self.n_items = 0
        self.n_sprites = 0
        self.n_lights = 0
        self.n_lights2d = 0
        self.time = 0

    def aspect(self) -> Float64:
        return Float64(self.width) / Float64(self.height)

    # ---- the game ------------------------------------------------------------------------------------------------------

    def frame(mut self, dt: Float64) raises -> Int32:
        """0 while the GPU or the atlas is not ready, 1 once a frame was drawn."""
        var t0 = perf_counter_ns()
        var frame = read_frame(self.input)
        self.input_times.apply(frame)
        var gi = self.controls.poll_input(frame, pointer_state(self.input, Float64(self.width), Float64(self.height), self.input_times))
        self.input_times.clear()
        self.input.begin_frame()
        if self.demo and (gi.pressed("jump") or gi.pressed("attack") or gi.pressed("dash")):
            # the first press ends the demonstration and starts the player's own run
            self.demo = False
            self.mode.attract = False
            self.mode.restart(self.mode.seed)
        elif not self.hold:
            if self.demo:
                self.mode.attract = True
            self.mode.step_input(gi, min(dt, 0.1))
            self.time += min(dt, 0.1)
        self._after_step()
        self.step_ms = Float32(Float64(perf_counter_ns() - t0) / 1e6)
        return self._frame_draw()

    def advance(mut self, ticks: Int) raises:
        """`ticks` real ticks without drawing (the bot plays): a check plays to a moment, then captures it."""
        self.mode.attract = True
        for _ in range(ticks):
            self.mode.real_tick()
            self._after_step()
            if self.mixer:
                # the mix of this tick (800 frames at 48 kHz), so the sounds play in step and the levels are measured
                self._music()
                self.render(800)
        self.time += Float64(ticks) / 60.0

    def render(mut self, frames: Int) raises:
        """`frames` frames of the mix into `self.mix`: measured, then bent under 1 above CLIP_KNEE."""
        self.mixer.value().render(self.mix, frames)
        var room = Float32(1.0) - CLIP_KNEE
        for i in range(len(self.mix)):
            var v = self.mix[i]
            var a = abs(v)
            if a > self.mix_peak:
                self.mix_peak = a
            if i % 2 == 0:
                self.mix_l += Float64(v) * Float64(v)
            else:
                self.mix_r += Float64(v) * Float64(v)
            if a > CLIP_KNEE:
                var over = (a - CLIP_KNEE) / room
                a = CLIP_KNEE + room * over / (1.0 + over)
                self.mix[i] = a if v > 0 else -a
        self.rendered += frames

    def _after_step(mut self) raises:
        """Sounds to the mixer, the rumble and the save to the page."""
        var sounds = self.mode.take_sounds()
        if self.mixer and len(self.cue_events) > 0:
            for s in sounds:
                if s.cue >= 0 and s.cue < len(self.cue_events):
                    var id = self.mixer.value().play_event(self.cue_events[s.cue], Float32(s.x), Float32(s.y), 0.0, Float32(s.gain_db))
                    if id is None:
                        self.dropped += 1
                    else:
                        self.played += 1
        for p in self.mode.haptics():
            if len(p) >= 2:
                self.haptic = p[0] * 1000 + min(max(p[1], 0), 255)
        if self.mode.save_due and not self.mode.attract:
            self.save = self.mode.save_state()
        self.mode.save_due = False

    def on(self, fx: Fx) -> Bool:
        return self.fx[fx.code()]

    def _ready(self, track: Track) -> Bool:
        return self.tracks[track.code()] is not None if track.streamed() else self.music_id is not None

    def _music(mut self) raises:
        """The stage's track. A stream fades out, then the next one starts and fades in. The fight rooms share the layered
        loop (ludens-playground#131): its layers follow `Ember.intensity` (ember/sound.mojo `layer_mask`), each change on
        the next bar line; letting it out turns every layer off at the next bar line before the next track starts."""
        if not self.mixer:
            return
        ref m = self.mixer.value()
        var want = self.track
        if self._ready(self.mode.stage.track):
            want = self.mode.stage.track
        var layered_now = self.track is not None and not self.track.value().streamed()
        if want == self.track and self.leaving:
            self.leaving = False  # back before the loop fell silent: its layers come back on at the next bar
        if want != self.track:
            var next = want.value()  # the stage's track: `want` differs from `track` only then
            if layered_now and not next.streamed():
                self.track = next  # fight to deep: the same loop goes on
            elif layered_now:
                if not self.leaving:
                    self.leaving = True
                    for i in range(LAYER_COUNT):
                        m.music.request_layer(i, False)
                var silent = True
                for on in m.music.layer_on:
                    if on:
                        silent = False
                if silent:
                    m.music.stop()
                    self.leaving = False
                    self._begin(next)
            else:
                self.track_gain -= FADE_PER_FRAME
                if not self.track or self.track_gain <= 0:
                    if case .some(old) = self.track:
                        m.stop_stream(self.tracks[old.code()].value())
                    self._begin(next)
        elif self.track and self.track_gain < 1:
            self.track_gain = min(self.track_gain + FADE_PER_FRAME, Float32(1.0))
        ref now = self.mixer.value()  # `_begin` may have changed the mixer, so `m` is not used past it
        guard case .some(playing) = self.track else:
            return
        if playing.streamed():
            now.streams[self.tracks[playing.code()].value()].gain = max(self.track_gain, Float32(0.0))
        elif not self.leaving:
            var mask = self.layer_mask_wanted()
            for i in range(LAYER_COUNT):
                var on = (mask >> i) & 1 == 1
                if now.music.layer_on[i] != on and now.music.pending_layer[i] != (1 if on else 0):
                    now.music.request_layer(i, on)

    def layer_mask_wanted(self) -> Int:
        return layer_mask(layer_level(self.mode.game.intensity(), self.track))

    def _begin(mut self, want: Track) raises:
        self.track = want
        self.track_gain = 0
        var mask = self.layer_mask_wanted()
        ref m = self.mixer.value()
        if want.streamed():
            m.play_stream(self.tracks[want.code()].value(), BUS_MUSIC, 0.0, True)
        else:
            # the loop starts on its first bar with the layers of this moment (a start is on a bar line)
            m.music.start(self.music_id.value())
            for i in range(LAYER_COUNT):
                m.music.layer_on[i] = (mask >> i) & 1 == 1
            self.track_gain = 1

    def load_layer(mut self, index: Int, var data: List[UInt8]) raises:
        """Layer `index` of the layered loop (FLAC: an exact sample count, where an MP3 adds encoder padding). When the
        last one arrives the loop becomes a `Music` track; its tempo is set so the eight bars fill the loop exactly."""
        self.audio()
        ref m = self.mixer.value()
        var st = AudioStream(m.lib, layer_name(index), data^, m.rate)
        self.layers[index] = st.decode_all()
        for l in self.layers:
            if len(l) == 0:
                return
        var frames = len(self.layers[0]) // 2
        for l in self.layers:
            if len(l) // 2 != frames:
                raise Error("ember: the layers of the loop differ in length (" + String(len(l) // 2) + " and " + String(frames) + " frames)")
        var ids = List[Int]()
        for i in range(LAYER_COUNT):
            ids.append(m.add_clip(layer_name(i), self.layers[i].copy()))
        var bpm = Float64(60 * LAYER_BEATS_PER_BAR * LAYER_BARS) * Float64(m.rate) / Float64(frames)
        self.music_id = m.music.add_track(MusicTrack(Float32(bpm), LAYER_BEATS_PER_BAR, ids^))
        for i in range(LAYER_COUNT):
            self.layers[i] = List[Float32]()

        var c = self.mode.stage.view_xy()
        m.set_listener(Float32(c[0]), Float32(c[1]), 9.0, 0.0, 0.0, -1.0, 0.0, 1.0, 0.0)

    # ---- drawing -------------------------------------------------------------------------------------------------------

    def _ensure(mut self, format: UInt32, view: View) raises:
        if self.format != format:
            self.renderer = None
            self.hud = None
            self.format = format
        if not self.hud:
            self.hud = Hud(self.boot.device(), format)
            if len(self.font) > 0:
                self.hud.value().set_font(self.boot.device(), self.font.copy())
        if not self.renderer and self.art:
            ref device = self.boot.device()
            var caps = RenderCaps.default()
            caps.samples = 4
            var r = Renderer(device, format, view, texture_layers=UInt32(TEX_LAYERS), caps=caps)
            r.passes.second.second.first.add_atlases(device, self.mode.sprite_atlases())
            # night: a dim blue sky and ambient, the moon as the "sun" (it has the shadow map and the shafts in the fog)
            r.set_atmosphere(device, v3(0.012, 0.018, 0.05), v3(0.07, 0.1, 0.19), 0.004, 1.25, True, True, 0.4)
            r.set_environment(device, sky_environment(v3(0.14, 0.19, 0.36), v3(0.16, 0.15, 0.2), v3(0.1, 0.075, 0.06)))
            r.set_sun(device, v3(MOON[0], MOON[1], MOON[2]), v3(0.56, 0.7, 1.0), 7.0)
            r.set_shadow_atlas(device, 2048)
            r.set_lut(device, 16, graded_lut(16, 0.05, 1.1, 1.08))
            r.bloom_threshold = 0.55
            r.bloom_intensity = 1.1
            r.lut_amount = 1.0
            r.fxaa_strength = 0.0
            r.vol_anisotropy = 0.7
            r.vol_falloff = 0.03
            r.vol_base = 0.0
            r.vol_albedo = 0.92
            r.vol_far = 60.0
            r.vol_ambient = 0.1
            for i in range(TEX_LAYERS):
                self.tex_done[i] = False
            self.renderer = r^
        if self.renderer:
            for i in range(2, TEX_LAYERS):
                if not self.tex_done[i] and len(self.tex[i]) > 0:
                    self.renderer.value().textures.load_layer(self.boot.device(), UInt32(i), self.tex[i].copy())
                    self.tex_done[i] = True

    def _lights(self, cam_x: Float64) -> List[PointLight]:
        """The stage's lights, the 16 that matter most here: by power, less with the distance past the screen's edge."""
        var all = self.mode.lights3d()
        var half_w = self.mode.stage.half_height() * self.aspect()
        var score = List[Float64]()
        for l in all:
            var off = max(abs(Float64(l.pos[0]) - cam_x) - half_w, 0.0)
            score.append(Float64(l.power) * Float64(l.radius) / (1.0 + off * off * 0.25))
        var out = List[PointLight]()
        var shadowed = 0
        var used = List[Bool](length=len(all), fill=False)
        for _ in range(min(len(all), MAX_LIGHTS)):
            var best = -1
            for i in range(len(all)):
                if not used[i] and (best < 0 or score[i] > score[best]):
                    best = i
            used[best] = True
            ref l = all[best]
            var sh = l.shadow and shadowed < MAX_SHADOWED and self.on(.shadow)
            if sh:
                shadowed += 1
            out.append(PointLight(l.pos, Float32(l.radius), l.color, Float32(l.power), sh))
        return out^

    def _draw(mut self, target: WGPUTextureHandle, format: UInt32) raises:
        var t0 = perf_counter_ns()
        var aspect = Real(self.aspect())
        var cam = self.mode.camera()
        cam.aspect = aspect
        var view = View(cam, aspect)
        self._ensure(format, view)
        if not self.renderer:
            return
        ref r = self.renderer.value()
        ref device = self.boot.device()
        var c = self.mode.stage.view_xy()
        # the moon's shadow map follows the camera in whole metres, so its texels do not crawl while the camera glides
        var sx = Float64(Int(c[0] + 0.5))
        r.set_shadow(device, sun_shadow_vp(v3(MOON[0], MOON[1], MOON[2]), v3(sx, 6.0, -3.0), 26.0, 44.0), self.on(.shadow))
        var lights = self._lights(c[0]) if self.on(.lights) else List[PointLight]()
        self.n_lights = len(lights)
        r.set_lights(device, lights)
        r.vol_density = 0.008 if self.on(.fog) else 0.0
        r.bloom_intensity = 1.1 if self.on(.bloom) else 0.0
        r.lut_amount = 1.0 if self.on(.grade) else 0.0
        r.post_user = self.mode.stage.lens_out(self.mode.game) if self.on(.lens) else SIMD[DType.float32, 4](-1.0)  # below 0: the stage copies
        r.post_time = Float32(self.time)
        r.begin(view)
        var sky = DrawItem(1, cam.position, 0.0, 0.0, 0.0, 1.0, v3(150, 150, 150), v3(1, 1, 1), -1, -1, MAT_SKY, 0)
        r.push(sky)
        var items = self.mode.scene()
        self.n_items = len(items)
        for it in items:
            r.push(it.copy())
        self.scene2d.begin_frame()
        self.mode.scene2d(self.scene2d)
        self.scene2d.lights.enabled = self.scene2d.lights.enabled and self.on(.lights2d)
        if not self.on(.sprites):
            self.scene2d.sprites.clear()
        self.n_sprites = len(self.scene2d.sprites)
        self.n_lights2d = len(self.scene2d.lights.lights)
        r.passes.second.second.first.take_scene2d(self.scene2d)
        var list = self.mode.hud(Float32(self.width), Float32(self.height), self.frame_ms) if self.hud_on else DrawList()
        if self.hud_on and self.demo:
            var w = Float32(self.width)
            var h = Float32(self.height)
            list.fill(Rect(w * 0.5 - 250, h - 92, 500, 30), Color(0.02, 0.02, 0.04, 0.72))
            list.text(Rect(w * 0.5 - 236, h - 87, 480, 22), "示範中（自動遊玩）。按 J、空白鍵或手把 A 開始你自己的一局", Color(1.0, 0.86, 0.6, 1.0), 15.0)
        self.hud.value().set(list, Float32(self.width), Float32(self.height))
        var parts = self.on(.particles)
        if parts:
            swap(r.passes.second.second.second.system, self.mode.stage.parts)
        try:
            r.draw(device, target, self.width, self.height, self.hud.value())
        finally:
            if parts:
                swap(r.passes.second.second.second.system, self.mode.stage.parts)
        self.hud.value().uploaded()
        self.draw_ms = Float32(Float64(perf_counter_ns() - t0) / 1e6)

    def _capture(mut self, format: UInt32) raises:
        if self.want_capture and not self.capture_req and self.art:
            if not self.capture:
                self.capture = FrameCapture(self.boot.device(), self.width, self.height)
                self.capture_target = self.boot.device().create_texture(
                    self.width, self.height, 1, format, WGPUTextureUsage.RENDER_ATTACHMENT | WGPUTextureUsage.COPY_SRC,
                    label="ember_capture",
                )
            var target = self.capture_target.value().handle().raw
            self._draw(target, format)
            self.capture_req = self.capture.value().capture(self.boot.device(), target)
            self.want_capture = False

    def _finish_capture(mut self) raises:
        if self.capture_req and self.capture_req.value().ready():
            var req = self.capture_req.take()
            self.capture_ptr = UInt64(Int(req.take()))

    def _frame_draw(mut self) raises -> Int32:
        if not self.boot.step():
            return 0
        self._music()
        if self.offscreen:
            # headless checks never touch the canvas (headless Chrome loses the device after a canvas draw)
            self._capture(WGPUTextureFormat.RGBA8Unorm)
            self._finish_capture()
            return 1 if self.art else 0
        if not self.configured:
            self.surface.configure(self.boot.adapter().handle(), self.boot.device().handle().raw, self.width, self.height)
            self.configured = True
        var tex = self.surface.get_current_texture()
        if tex.is_renderable():
            self._draw(tex.texture, self.surface.format())
            self._capture(self.surface.format())
            self.surface.present()
        self._finish_capture()
        return 1 if self.renderer else 0

    # ---- audio ---------------------------------------------------------------------------------------------------------

    def audio(mut self) raises:
        if self.mixer:
            return
        var m = Mixer(AUDIO_RATE, 20261209)
        m.set_bus_db(BUS_MUSIC, MUSIC_DB)
        m.set_bus_db(BUS_SFX, SFX_DB)
        # the effects push the music down 5 dB while they sound; a stone hall: a long, bright tail on the effects
        m.set_ducking(BUS_SFX, BUS_MUSIC, -5.0, 0.22, 15.0, 380.0)
        m.set_reverb(ReverbParams(0.86, 0.35, 0.3))
        m.set_reverb_send(BUS_SFX, 0.42)
        m.set_reverb_send(BUS_MUSIC, 0.06)
        self.mixer = m^

    def audio_ready(mut self) raises:
        """Every clip is registered: make the events and look each cue's up."""
        self.audio()
        ref m = self.mixer.value()
        for ev in parse_events(audio_events()):
            if m.event_id(ev.name) is None:
                _ = m.add_event(ev.copy())
        self.cue_events.clear()
        for cue in materialize[CUES]():
            var name = String(cue)
            guard case .some(id) = m.event_id(name) else:
                raise Error("ember: no audio event `" + name + "`")
            self.cue_events.append(id)


def _host(handle: UInt64) -> Pointer[Host, MutUnsafeUntrackedOrigin]:
    return Pointer[Host, MutUnsafeUntrackedOrigin](unsafe_from_address=Int(handle))


def _bytes(ptr: UInt64, length: UInt64) -> List[UInt8]:
    var out = List[UInt8](length=Int(length), fill=0)
    var src = Pointer[UInt8, MutUnsafeUntrackedOrigin](unsafe_from_address=Int(ptr))
    for i in range(Int(length)):
        out[i] = src.unsafe_offset(i)[]
    return out^


def _str(ptr: UInt64, length: UInt64) -> String:
    var bytes = Span(unsafe_ptr=Pointer[UInt8, MutUnsafeUntrackedOrigin](unsafe_from_address=Int(ptr)), length=Int(length))
    return String(StringSpan(unsafe_from_utf8=bytes))


@export
def ember_init(selector: UInt64, selector_len: UInt64, width: UInt32, height: UInt32) abi("C") -> UInt64:
    """Create the host on the canvas matching `selector` (UTF-8). 0 on failure."""
    try:
        var p = raw_alloc[Host](1)
        p.unsafe_write(Host(_str(selector, selector_len), width, height))
        return UInt64(Int(p))
    except e:
        print("ember_init:", e)
        return 0


@export
def ember_load(app: UInt64, kind: Int32, ptr: UInt64, length: UInt64) abi("C") -> Int32:
    """0 ember.latlas, 1 an .lfont for the HUD, 2 .. 5 the .ltexture of that texture layer (ember/stage.mojo TEX_*).
    0 = ok, -1 = it does not parse."""
    try:
        guard case .some(what) = Load.from_code(Int(kind)) else:
            return -1
        var h = _host(app)
        var bytes = _bytes(ptr, length)
        match what:
            case .atlas():
                h[].mode.bind_art(parse_latlas(bytes), h[].aspect())
                h[].art = True
                h[].renderer = None
            case .font():
                _ = SdfFont(bytes.copy())
                h[].font = bytes^
                h[].hud = None
            case .texture(layer):
                h[].tex[layer] = parse_ltexture(bytes)
                h[].tex_done[layer] = False
        return 0
    except e:
        print("ember_load:", e)
        return -1


@export
def ember_load_clip(app: UInt64, name: UInt64, name_len: UInt64, ptr: UInt64, length: UInt64) abi("C") -> Int32:
    """One `.lsound` under its clip name (scripts/ember_audio.py). 0 = ok."""
    try:
        var h = _host(app)
        h[].audio()
        _ = h[].mixer.value().add_clip_mono(_str(name, name_len), lsound_to_mono(_bytes(ptr, length)))
        return 0
    except e:
        print("ember_load_clip:", e)
        return -1


@export
def ember_load_layer(app: UInt64, index: Int32, ptr: UInt64, length: UInt64) abi("C") -> Int32:
    """The FLAC of layer `index` of the layered loop (ember/sound.mojo layer_name). 0 = ok."""
    try:
        if index < 0 or Int(index) >= LAYER_COUNT:
            return -1
        _host(app)[].load_layer(Int(index), _bytes(ptr, length))
        return 0
    except e:
        print("ember_load_layer:", e)
        return -1


@export
def ember_load_track(app: UInt64, index: Int32, ptr: UInt64, length: UInt64) abi("C") -> Int32:
    """The MP3 of music track `index` (ember/sound.mojo track_name). 0 = ok."""
    try:
        var h = _host(app)
        guard case .some(track) = Track.from_code(Int(index)) else:
            return -1
        if not track.streamed():
            return -1
        h[].audio()
        h[].tracks[track.code()] = h[].mixer.value().add_stream(track_name(track), _bytes(ptr, length))
        return 0
    except e:
        print("ember_load_track:", e)
        return -1


@export
def ember_audio_ready(app: UInt64) abi("C") -> Int32:
    try:
        _host(app)[].audio_ready()
        return 0
    except e:
        print("ember_audio_ready:", e)
        return -1


@export
def ember_audio_render(app: UInt64, dst: UInt64, frames: Int32) abi("C") -> Int32:
    """Render `frames` frames of the mix into wasm address dst (interleaved stereo f32). 0, or -1 / -2."""
    var h = _host(app)
    if not h[].mixer:
        return -1
    try:
        h[].render(Int(frames))
    except e:
        print("ember_audio_render:", e)
        return -2
    var dstp = Pointer[Float32, MutUnsafeUntrackedOrigin](unsafe_from_address=Int(dst))
    for i in range(min(len(h[].mix), Int(frames) * 2)):
        dstp.unsafe_offset(i)[] = h[].mix[i]
    return 0


@export
def ember_mix(app: UInt64, which: Int32) abi("C") -> Float64:
    """Of every frame rendered so far: 0 the peak before the knee, 1 the RMS of the left channel, 2 of the right; -1 for
    another."""
    var h = _host(app)
    var n = Float64(max(h[].rendered, 1))
    match which:
        case 0:
            return Float64(h[].mix_peak)
        case 1:
            return (h[].mix_l / n) ** 0.5
        case 2:
            return (h[].mix_r / n) ** 0.5
        case _:
            return -1.0


@export
def ember_frame(app: UInt64, dt: Float64) abi("C") -> Int32:
    """Advance one frame. 0 = setting up, 1 = drew a frame, -1 = error."""
    try:
        return _host(app)[].frame(dt)
    except e:
        print("ember_frame:", e)
        return -1


@export
def ember_set_frame_ms(app: UInt64, ms: Float64) abi("C"):
    _host(app)[].frame_ms = Float32(ms)


@export
def ember_timing(app: UInt64, which: Int32) abi("C") -> Float64:
    """0: input, rules and stage of the last frame, ms; 1: the draw (encode and submit), ms; -1 for another."""
    var h = _host(app)
    match which:
        case 0:
            return Float64(h[].step_ms)
        case 1:
            return Float64(h[].draw_ms)
        case _:
            return -1.0


@export
def ember_input(app: UInt64, kind: Int32, key: Int32, action: Int32, mods: Int32, x: Float64, y: Float64) abi("C"):
    var h = _host(app)
    h[].input.process_event(MojoInputEvent(kind, key, action, mods, x, y))
    _ = h[].input_times.record(kind, key, action, 0.0)


@export
def ember_release_input(app: UInt64) abi("C"):
    _host(app)[].input.release_all()


@export
def ember_toggle(app: UInt64, which: Int32, on: Int32) abi("C") -> Int32:
    """Switch effect `which` (`Fx`). Returns the new state, -1 if out of range."""
    guard case .some(fx) = Fx.from_code(Int(which)) else:
        return -1
    _host(app)[].fx[fx.code()] = on != 0
    return 1 if on != 0 else 0


@export
def ember_demo(app: UInt64, on: Int32) abi("C"):
    """1: the bot plays under the page's "demonstration" line (the page's start); 2: the bot plays without the line (the
    checks' pictures); 0: the player does."""
    var h = _host(app)
    h[].demo = on == 1
    h[].mode.attract = on != 0


@export
def ember_restart(app: UInt64, seed: UInt64) abi("C") -> Int32:
    try:
        _host(app)[].mode.restart(seed)
        return 0
    except e:
        print("ember_restart:", e)
        return -1


@export
def ember_room(app: UInt64, index: Int32) abi("C") -> Int32:
    """Start room `index` (0 .. 6) of the running game, as if its door had just been passed: the checks' way to the
    later rooms without playing through the earlier ones. 0 = ok, -1 = no such room."""
    try:
        var h = _host(app)
        if index < 0 or Int(index) >= RUN_ROOMS:
            return -1
        h[].mode.game._enter(Int(index))
        h[].mode._events()
        return 0
    except e:
        print("ember_room:", e)
        return -1


@export
def ember_advance(app: UInt64, ticks: Int32) abi("C") -> Int32:
    """Play `ticks` ticks with the bot, without drawing. 0 = ok, -1 = error."""
    try:
        _host(app)[].advance(Int(ticks))
        return 0
    except e:
        print("ember_advance:", e)
        return -1


@export
def ember_hold(app: UInt64, on: Int32) abi("C"):
    """1: the game does not advance (frames still draw), so two captures show the same moment."""
    _host(app)[].hold = on != 0


@export
def ember_hud(app: UInt64, on: Int32) abi("C"):
    _host(app)[].hud_on = on != 0


@export
def ember_offscreen(app: UInt64, on: Int32) abi("C"):
    _host(app)[].offscreen = on != 0


@export
def ember_stat(app: UInt64, which: Int32) abi("C") -> Int64:
    """0 room, 1 phase, 2 health, 3 kills, 4 embers, 5 rules ticks, 6 real ticks, 7 entities in the rules' ECS world,
    8 entities in the stage's ECS world, 9 live particles, 10 3D items, 11 sprites, 12 point lights drawn, 13 2D lights,
    14 draw calls, 15 triangles, 16 sounds started, 17 sounds dropped by a limit, 18 voices sounding, 19 audio frames
    rendered, 20 the music track, 21 events seen by the stage, 22 clips registered, 23 the layers of the layered loop that
    sound (a bit each, -1 when it is not playing), 24 bar-quantized music changes applied, 25 the fight level the music
    follows (`Ember.intensity`), 26 the layered loop's track (-1 until its four layers are loaded)."""
    var h = _host(app)
    ref m = h[].mode
    if which == 0:
        return Int64(m.game.room.index)
    if which == 1:
        return Int64(m.game.phase.code())
    if which == 2:
        return Int64(m.game.hp)
    if which == 3:
        return Int64(m.game.kills)
    if which == 4:
        return Int64(m.game.embers)
    if which == 5:
        return Int64(m.rules_ticks)
    if which == 6:
        return Int64(m.real_ticks)
    if which == 7:
        return Int64(m.game.ents.entity_count())
    if which == 8:
        return Int64(m.stage.vis.entity_count())
    if which == 9:
        return Int64(m.stage.parts.live_total)
    if which == 10:
        return Int64(h[].n_items)
    if which == 11:
        return Int64(h[].n_sprites)
    if which == 12:
        return Int64(h[].n_lights)
    if which == 13:
        return Int64(h[].n_lights2d)
    if which == 14:
        return Int64(h[].renderer.value().counts.draws) if h[].renderer else -1
    if which == 15:
        return Int64(h[].renderer.value().counts.triangles) if h[].renderer else -1
    if which == 16:
        return Int64(h[].played)
    if which == 17:
        return Int64(h[].dropped)
    if which == 18:
        return Int64(h[].mixer.value().active_voices()) if h[].mixer else -1
    if which == 19:
        return Int64(h[].rendered)
    if which == 20:
        return Int64(h[].track.value().code()) if h[].track else -1
    if which == 21:
        var n = 0
        for c in m.stage.counts:
            n += c
        return Int64(n)
    if which == 22:
        return Int64(len(h[].mixer.value().clips)) if h[].mixer else -1
    if which == 23:
        if not h[].mixer or h[].mixer.value().music.current < 0:
            return -1
        var bits = 0
        ref on = h[].mixer.value().music.layer_on
        for i in range(len(on)):
            if on[i]:
                bits |= 1 << i
        return Int64(bits)
    if which == 24:
        return Int64(h[].mixer.value().music.switches) if h[].mixer else -1
    if which == 25:
        return Int64(m.game.intensity())
    if which == 26:
        return Int64(h[].music_id.or_else(-1))
    return -1


@export
def ember_state_hash(app: UInt64) abi("C") -> UInt64:
    """The running game's hash (rules and stage)."""
    return _host(app)[].mode.hash()


@export
def ember_hash(seed: UInt64, ticks: Int32) abi("C") -> UInt64:
    """The game alone (no GPU, no atlas): the bot plays `ticks` ticks from `seed`; tests/ember_native.mojo prints the same
    number natively."""
    try:
        var m = EmberMode(seed)
        m.attract = True
        for _ in range(Int(ticks)):
            m.real_tick()
        return m.hash()
    except e:
        print("ember_hash:", e)
        return 0


@export
def ember_haptic(app: UInt64) abi("C") -> Int32:
    """The newest rumble pulse since the last call, as ms * 1000 + strength (0 .. 255); 0 when there is none."""
    var h = _host(app)
    var v = h[].haptic
    h[].haptic = 0
    return Int32(v)


@export
def ember_save_len(app: UInt64) abi("C") -> UInt64:
    """Bytes of a save waiting for the page (made when a room starts); 0 when there is none."""
    return UInt64(len(_host(app)[].save))


@export
def ember_save_ptr(app: UInt64) abi("C") -> UInt64:
    return UInt64(Int(_host(app)[].save.unsafe_ptr()))


@export
def ember_save_taken(app: UInt64) abi("C"):
    _host(app)[].save.clear()


@export
def ember_load_save(app: UInt64, ptr: UInt64, length: UInt64) abi("C") -> Int32:
    """A save from the page's storage. 0 = the run continues from it, -1 = it does not load (the new run stays)."""
    try:
        var h = _host(app)
        if not h[].mode.load_state(_bytes(ptr, length)):
            return -1
        h[].demo = False
        h[].mode.attract = False
        return 0
    except e:
        print("ember_load_save:", e)
        return -1


@export
def ember_request_capture(app: UInt64) abi("C"):
    _host(app)[].want_capture = True


@export
def ember_capture_ptr(app: UInt64) abi("C") -> UInt64:
    return _host(app)[].capture_ptr


@export
def ember_capture_pitch(app: UInt64) abi("C") -> UInt32:
    return padded_row_pitch(_host(app)[].width)


@export
def ember_capture_release(app: UInt64) abi("C"):
    var h = _host(app)
    h[].capture_ptr = 0
    if h[].capture:
        h[].capture.value().unmap()

"""The page host of the four acceptance games (docs/skill-games.md): one game per page load, drawn as 2D sprites
through ludens-engine's `SpritePass` alone (no 3D passes), with the game's own HUD on top.

    games_init(selector, game, width, height)   game 0 delve, 1 hop, 2 bastion, 3 lantern
    games_load_atlas(app, bytes)                the game's .latlas (scripts/game_art.py); the game binds its frames
    games_load_font(app, bytes)                 optional: the engine's CJK SDF font for the HUD
    games_frame(app, dt)                        input -> Intent -> GameMode.step, then GameMode.scene2d -> SpritePass, HUD

Each game fills ludens-engine's `Scene2D` in `GameMode.scene2d`; this host hands it to the pass with `take_scene2d`.
That is the job the engine's 2D GameMode hook (ludens-engine #191) will take over. Keys (GLFW codes from the page):
arrows or WASD move, Space jumps, waits a turn or picks a line, R starts over, B switches the tower type in bastion.
Build: scripts/build_games.sh; check: scripts/games_check.mjs."""
from delve.mode import DelveMode
from hop.mode import HopMode
from bastion.mode import BastionMode
from lantern.mode import LanternMode
from game.scene2d import Scene2D
from games2d.draw2d import frame_hash
from game.camera_view import View
from game.intent import Intent
from game.mode import GameMode
from game.sprite_atlas import SpriteAtlas, parse_latlas
from geometry.quat import Quat
from geometry.vec import Real, Vec3
from hud import Hud
from procedural.camera_math import CameraPose
from render3d import SceneRendererOf
from app.sprite_pass import SpritePass
from ui.draw import DrawList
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

comptime Renderer = SceneRendererOf[SpritePass]

comptime GAME_DELVE = 0
comptime GAME_HOP = 1
comptime GAME_BASTION = 2
comptime GAME_LANTERN = 3

comptime KEY_SPACE: Int32 = 32
comptime KEY_ENTER: Int32 = 257
comptime KEY_RIGHT: Int32 = 262
comptime KEY_LEFT: Int32 = 263
comptime KEY_DOWN: Int32 = 264
comptime KEY_UP: Int32 = 265
comptime KEY_A: Int32 = 65
comptime KEY_D: Int32 = 68
comptime KEY_R: Int32 = 82
comptime KEY_S: Int32 = 83
comptime KEY_W: Int32 = 87


def _intent(input: InputState) -> Intent:
    var f = Real(0)
    var r = Real(0)
    if input.is_key_pressed(KEY_UP) or input.is_key_pressed(KEY_W):
        f += 1
    if input.is_key_pressed(KEY_DOWN) or input.is_key_pressed(KEY_S):
        f -= 1
    if input.is_key_pressed(KEY_RIGHT) or input.is_key_pressed(KEY_D):
        r += 1
    if input.is_key_pressed(KEY_LEFT) or input.is_key_pressed(KEY_A):
        r -= 1
    var jump = input.is_key_just_pressed(KEY_SPACE) or input.is_key_just_pressed(KEY_ENTER)
    return Intent(f, r, 0, 0, jump, False, input.is_key_just_pressed(KEY_R))


struct Host(Movable):
    var boot: GPUBoot
    var surface: Surface
    var width: UInt32
    var height: UInt32
    var configured: Bool
    var game: Int
    var delve: Optional[DelveMode]
    var hop: Optional[HopMode]
    var bastion: Optional[BastionMode]
    var lantern: Optional[LanternMode]
    var view2d: Scene2D  # what GameMode.scene2d fills; handed to the sprite pass with take_scene2d
    var last_hash: UInt64  # frame_hash, sprite and light counts of the last scene handed over (before the swap)
    var last_sprites: Int
    var last_lights: Int
    var atlas: Optional[SpriteAtlas]  # parsed, waiting for the renderer
    var atlas_nearest: Bool
    var input: InputState
    var renderer: Optional[Renderer]
    var hud: Optional[Hud]
    var font: List[UInt8]
    var format: UInt32
    var hud_on: Bool
    var capture: Optional[FrameCapture]
    var capture_target: Optional[Texture]
    var capture_req: Optional[MapRequest]
    var capture_ptr: UInt64
    var want_capture: Bool
    var offscreen: Bool
    var hold: Bool
    var frame_ms: Float32
    var draw_ms: Float32
    var pending: Intent  # inputs scripted by a check (games_press), used by the next frame

    def __init__(out self, selector: String, game: Int, width: UInt32, height: UInt32) raises:
        self.boot = GPUBoot("games")
        self.surface = create_surface_canvas(self.boot.instance.lib(), self.boot.instance.handle(), selector)
        self.width = width
        self.height = height
        self.configured = False
        self.game = game
        self.delve = None
        self.hop = None
        self.bastion = None
        self.lantern = None
        self.view2d = Scene2D()
        self.last_hash = 0
        self.last_sprites = 0
        self.last_lights = 0
        if game == GAME_DELVE:
            self.delve = DelveMode()
        elif game == GAME_HOP:
            self.hop = HopMode()
        elif game == GAME_BASTION:
            self.bastion = BastionMode()
        elif game == GAME_LANTERN:
            self.lantern = LanternMode()
        else:
            raise Error("games: no game " + String(game))
        self.atlas = None
        self.atlas_nearest = game == GAME_DELVE  # pixel art: whole texels; the others are drawn smooth
        self.input = InputState()
        self.renderer = None
        self.hud = None
        self.font = List[UInt8]()
        self.format = 0
        self.hud_on = True
        self.capture = None
        self.capture_target = None
        self.capture_req = None
        self.capture_ptr = 0
        self.want_capture = False
        self.offscreen = False
        self.hold = False
        self.frame_ms = 0
        self.draw_ms = 0
        self.pending = Intent.idle()

    def __init__(out self, *, deinit move: Self):
        self.boot = move.boot^
        self.surface = move.surface^
        self.width = move.width
        self.height = move.height
        self.configured = move.configured
        self.game = move.game
        self.delve = move.delve^
        self.hop = move.hop^
        self.bastion = move.bastion^
        self.lantern = move.lantern^
        self.view2d = move.view2d^
        self.last_hash = move.last_hash
        self.last_sprites = move.last_sprites
        self.last_lights = move.last_lights
        self.atlas = move.atlas^
        self.atlas_nearest = move.atlas_nearest
        self.input = move.input^
        self.renderer = move.renderer^
        self.hud = move.hud^
        self.font = move.font^
        self.format = move.format
        self.hud_on = move.hud_on
        self.capture = move.capture^
        self.capture_target = move.capture_target^
        self.capture_req = move.capture_req^
        self.capture_ptr = move.capture_ptr
        self.want_capture = move.want_capture
        self.offscreen = move.offscreen
        self.hold = move.hold
        self.frame_ms = move.frame_ms
        self.draw_ms = move.draw_ms
        self.pending = move.pending

    def bind(mut self, var atlas: SpriteAtlas) raises:
        if self.delve:
            self.delve.value().bind_art(atlas)
        elif self.hop:
            self.hop.value().bind_art(atlas)
        elif self.bastion:
            self.bastion.value().bind_art(atlas)
        else:
            self.lantern.value().bind_art(atlas)
        self.atlas = atlas^
        self.renderer = None  # made again with the atlas uploaded

    def step(mut self, intent: Intent, dt: Float64) raises:
        if self.delve:
            self.delve.value().step(intent, dt)
        elif self.hop:
            self.hop.value().step(intent, dt)
        elif self.bastion:
            self.bastion.value().step(intent, dt)
        else:
            self.lantern.value().step(intent, dt)

    def draw2d(mut self) raises:
        """GameMode.scene2d of the running game into `view2d` (ludens-engine game/scene2d.mojo)."""
        self.view2d.begin_frame()
        if self.delve:
            self.delve.value().scene2d(self.view2d)
        elif self.hop:
            self.hop.value().scene2d(self.view2d)
        elif self.bastion:
            self.bastion.value().scene2d(self.view2d)
        else:
            self.lantern.value().scene2d(self.view2d)
        self.last_hash = frame_hash(self.view2d)
        self.last_sprites = len(self.view2d.sprites)
        self.last_lights = len(self.view2d.lights.lights)

    def hud_list(self) raises -> DrawList:
        if not self.hud_on:
            return DrawList()
        var w = Float32(self.width)
        var h = Float32(self.height)
        if self.delve:
            return self.delve.value().hud(w, h, self.frame_ms)
        if self.hop:
            return self.hop.value().hud(w, h, self.frame_ms)
        if self.bastion:
            return self.bastion.value().hud(w, h, self.frame_ms)
        return self.lantern.value().hud(w, h, self.frame_ms)

    def game_hash(self) -> UInt64:
        if self.delve:
            return self.delve.value().hash()
        if self.hop:
            return self.hop.value().hash()
        if self.bastion:
            return self.bastion.value().hash()
        return self.lantern.value().hash()

    def frame(mut self, dt: Float64) raises -> Int32:
        """0 while the GPU or the atlas is not ready, 1 once a frame was drawn."""
        var intent = _intent(self.input)
        var p = self.pending
        intent.forward += p.forward
        intent.right += p.right
        intent.jump = intent.jump or p.jump
        intent.restart = intent.restart or p.restart
        self.pending = Intent.idle()
        if not self.hold:
            self.step(intent, min(dt, 0.1))
        self.input.begin_frame()
        return self._frame_draw()

    def _ensure(mut self, format: UInt32, view: View) raises:
        if self.format != format:
            self.renderer = None
            self.hud = None
            self.format = format
        if not self.hud:
            self.hud = Hud(self.boot.device(), format)
            if len(self.font) > 0:
                self.hud.value().set_font(self.boot.device(), self.font.copy())
        if not self.renderer and self.atlas:
            var r = Renderer(self.boot.device(), format, view)
            _ = r.passes.add_atlas(self.boot.device(), self.atlas.value().copy(), self.atlas_nearest)
            self.renderer = r^

    def _draw(mut self, target: WGPUTextureHandle, format: UInt32) raises:
        var t0 = perf_counter_ns()
        var aspect = Real(Float32(self.width) / Float32(self.height))
        var view = View(CameraPose(Vec3(0, 0, 10, 0), Quat.identity(), 1.0, aspect, 0.1, 100.0), aspect)
        self._ensure(format, view)
        if not self.renderer:
            return
        self.draw2d()
        ref r = self.renderer.value()
        r.passes.take_scene2d(self.view2d)
        r.begin(view)
        self.hud.value().set(self.hud_list(), Float32(self.width), Float32(self.height))
        r.draw(self.boot.device(), target, self.width, self.height, self.hud.value())
        self.hud.value().uploaded()
        self.draw_ms = Float32(Float64(perf_counter_ns() - t0) / 1e6)

    def _capture(mut self, format: UInt32) raises:
        if self.want_capture and not self.capture_req and self.renderer:
            if not self.capture:
                self.capture = FrameCapture(self.boot.device(), self.width, self.height)
                self.capture_target = self.boot.device().create_texture(
                    self.width, self.height, 1, format, WGPUTextureUsage.RENDER_ATTACHMENT | WGPUTextureUsage.COPY_SRC,
                    label="games_capture",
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
        if self.offscreen:
            # headless checks never touch the canvas (headless Chrome loses the device after a canvas draw)
            if not self.renderer:
                var aspect = Real(Float32(self.width) / Float32(self.height))
                self._ensure(WGPUTextureFormat.RGBA8Unorm, View(CameraPose(Vec3(0, 0, 10, 0), Quat.identity(), 1.0, aspect, 0.1, 100.0), aspect))
            self._capture(WGPUTextureFormat.RGBA8Unorm)
            self._finish_capture()
            return 1 if self.renderer else 0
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


def _host(handle: UInt64) -> Pointer[Host, MutUnsafeUntrackedOrigin]:
    return Pointer[Host, MutUnsafeUntrackedOrigin](unsafe_from_address=Int(handle))


def _bytes(ptr: UInt64, length: UInt64) -> List[UInt8]:
    var out = List[UInt8](length=Int(length), fill=0)
    var src = Pointer[UInt8, MutUnsafeUntrackedOrigin](unsafe_from_address=Int(ptr))
    for i in range(Int(length)):
        out[i] = src[i]
    return out^


@export
def games_init(selector: UInt64, selector_len: UInt64, game: Int32, width: UInt32, height: UInt32) abi("C") -> UInt64:
    """Create the host for game `game` (0 delve, 1 hop, 2 bastion, 3 lantern) on the canvas matching `selector`. 0 on
    failure."""
    try:
        var bytes = Span(unsafe_ptr=Pointer[UInt8, MutUnsafeUntrackedOrigin](unsafe_from_address=Int(selector)), length=Int(selector_len))
        var p = raw_alloc[Host](1)
        p.unsafe_write(Host(String(StringSpan(unsafe_from_utf8=bytes)), Int(game), width, height))
        return UInt64(Int(p))
    except e:
        print("games_init:", e)
        return 0


@export
def games_load_atlas(app: UInt64, ptr: UInt64, length: UInt64) abi("C") -> Int32:
    """The game's `.latlas`. 0 = ok, -1 = it does not parse or lacks a frame the game draws."""
    try:
        _host(app)[].bind(parse_latlas(_bytes(ptr, length)))
        return 0
    except e:
        print("games_load_atlas:", e)
        return -1


@export
def games_load_font(app: UInt64, ptr: UInt64, length: UInt64) abi("C") -> Int32:
    """An `.lfont` for the HUD text. 0 = ok, -1 = it does not parse."""
    try:
        var h = _host(app)
        var bytes = _bytes(ptr, length)
        _ = SdfFont(bytes.copy())
        h[].font = bytes^
        h[].hud = None
        return 0
    except e:
        print("games_load_font:", e)
        return -1


@export
def games_frame(app: UInt64, dt: Float64) abi("C") -> Int32:
    """Advance one frame. 0 = setting up, 1 = drew a frame, -1 = error."""
    try:
        return _host(app)[].frame(dt)
    except e:
        print("games_frame:", e)
        return -1


@export
def games_set_frame_ms(app: UInt64, ms: Float64) abi("C"):
    _host(app)[].frame_ms = Float32(ms)


@export
def games_input(app: UInt64, kind: Int32, key: Int32, action: Int32, mods: Int32, x: Float64, y: Float64) abi("C"):
    _host(app)[].input.process_event(MojoInputEvent(kind, key, action, mods, x, y))


@export
def games_release_input(app: UInt64) abi("C"):
    _host(app)[].input.release_all()


@export
def games_press(app: UInt64, forward: Float64, right: Float64, jump: Int32, restart: Int32) abi("C"):
    """A scripted input for the next frame (checks drive the games without key events): a stick direction and presses."""
    var h = _host(app)
    h[].pending = Intent(Real(forward), Real(right), 0, 0, jump != 0, False, restart != 0)


@export
def games_step(app: UInt64, forward: Float64, right: Float64, jump: Int32, frames: Int32) abi("C") -> Int32:
    """Step the game `frames` frames of 1/60 s with one held input (jump only on the first), without drawing: a check
    plays to a moment, then captures it. 0 = ok, -1 = error."""
    try:
        var h = _host(app)
        for i in range(Int(frames)):
            h[].step(Intent(Real(forward), Real(right), 0, 0, jump != 0 and i == 0, False, False), 1.0 / 60.0)
        return 0
    except e:
        print("games_step:", e)
        return -1


@export
def games_hash(app: UInt64) abi("C") -> UInt64:
    """The running game's state hash."""
    return _host(app)[].game_hash()


@export
def games_frame_hash(app: UInt64) abi("C") -> UInt64:
    """games2d/draw2d.mojo `frame_hash` of what was handed to the sprite pass in the last drawn frame."""
    return _host(app)[].last_hash


@export
def games_stat(app: UInt64, which: Int32) abi("C") -> Int64:
    """0 sprites in the last frame, 1 2D lights, 2 draw calls, 3 atlas width, 4 atlas height, 5 atlas frames."""
    var h = _host(app)
    if which == 0:
        return Int64(h[].last_sprites)
    if which == 1:
        return Int64(h[].last_lights)
    if which == 2:
        return Int64(h[].renderer.value().counts.draws) if h[].renderer else -1
    if which >= 3 and which <= 5 and h[].atlas:
        ref a = h[].atlas.value()
        return Int64(a.width) if which == 3 else (Int64(a.height) if which == 4 else Int64(len(a.frames)))
    return -1


@export
def games_hold(app: UInt64, on: Int32) abi("C"):
    """1: the game does not advance (frames still draw), so captures show one moment."""
    _host(app)[].hold = on != 0


@export
def games_hud(app: UInt64, on: Int32) abi("C"):
    _host(app)[].hud_on = on != 0


@export
def games_offscreen(app: UInt64, on: Int32) abi("C"):
    _host(app)[].offscreen = on != 0


@export
def games_request_capture(app: UInt64) abi("C"):
    _host(app)[].want_capture = True


@export
def games_capture_ptr(app: UInt64) abi("C") -> UInt64:
    return _host(app)[].capture_ptr


@export
def games_capture_pitch(app: UInt64) abi("C") -> UInt32:
    return padded_row_pitch(_host(app)[].width)


@export
def games_capture_release(app: UInt64) abi("C"):
    var h = _host(app)
    h[].capture_ptr = 0
    if h[].capture:
        h[].capture.value().unmap()

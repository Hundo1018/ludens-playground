"""Ember as a `GameMode`: the rules (ember/ember.mojo), the stage (ember/stage.mojo) and the keeper (ember/keeper.mojo)
on the engine's game seam.

Input is the action map below (`actions_text`): keys, a gamepad and the on-screen pad all arrive as `move`, `jump`,
`attack`, `dash`. A press is latched until a rules tick has taken it, so a press in a frame with no tick (hitstop, a
long frame) is not lost; the rules then keep it for `BUFFER_TICKS` more (ember.mojo). Wall time is cut into real ticks
of 1 / 60 s; `Stage.time` (`game.feel.TimeControl`) says how many rules ticks each real tick runs: none in a hitstop,
one in three in slow motion.

The host draws three things from here: `scene` (3D boxes), `scene2d` (sprites, their layers and 2D lights) and `hud`.
`lights3d`, `particles` and `lens` are what `GameMode` has no method for (ludens-engine issues in docs/skill-games.md);
app/ember_host.mojo reads them directly.
"""

from geometry.vec import Real, Vec2, Vec3
from procedural.camera_math import CameraPose
from game.mode import GameMode
from game.intent import Intent
from game.game_input import GameInput
from game.draw_item import DrawItem
from game.sprite_atlas import SpriteAtlas
from game.scene2d import Scene2D
from game.cue import SoundCue
from ui.draw import Color, DrawList
from ui.geom import Rect
from ember.level import RUN_ROOMS, RoomKind, room_kind, FoeKind
from ember.ember import (
    Ember, Pad, ProfileRec, Health, Foe, foe_def, TICK, Phase, Boon, What,
)
from ember.stage import Stage, Art, StageLight, Snd, PPU, SND_UI_MOVE, SND_UI_PICK, SND_TALK, SND_COUNT
from ember.keeper import Keeper
from ember.bot import Bot
from ember.sound import audio_events, CUES

comptime TICK_S: Float64 = 1.0 / 60.0
comptime EMBER_ACTIONS = """ludens-actions 1
action move stick deadzone=0.25
action jump button buffer_ms=100
action attack button buffer_ms=100
action dash button buffer_ms=100
action restart button
bind move.left key:KeyA
bind move.left key:ArrowLeft
bind move.left pad:b14
bind move.right key:KeyD
bind move.right key:ArrowRight
bind move.right pad:b15
bind move.up key:KeyW
bind move.up key:ArrowUp
bind move.up pad:b12
bind move.down key:KeyS
bind move.down key:ArrowDown
bind move.down pad:b13
bind move.x pad:a0
bind move.x vpad:a0
bind move.y -pad:a1
bind move.y -vpad:a1
bind jump key:Space
bind jump key:KeyK
bind jump pad:b0
bind jump vpad:b0
bind attack key:KeyJ
bind attack pad:b2
bind attack vpad:b1
bind dash key:KeyL
bind dash key:ShiftLeft
bind dash pad:b1
bind dash pad:b5
bind dash vpad:b2
bind restart key:KeyR
bind restart pad:b9
"""


def boon_name(b: Boon) -> String:
    match b:
        case .vigor:
            return "活力"
        case .fury:
            return "怒意"
        case .swift:
            return "迅捷"
        case .feather:
            return "輕羽"
        case .siphon:
            return "汲取"
        case .bolt:
            return "掌雷"
        case .thorns:
            return "荊棘"
        case .magnet:
            return "引燼"


def boon_text(b: Boon) -> String:
    match b:
        case .vigor:
            return "多一顆心，並且補滿。"
        case .fury:
            return "上踢與下墜踢的傷害加一。"
        case .swift:
            return "衝刺更快可以再用。"
        case .feather:
            return "空中可以多跳一次。"
        case .siphon:
            return "每擊殺五個敵人回復一顆心。"
        case .bolt:
            return "掌擊會射出一道光彈。"
        case .thorns:
            return "衝刺穿過敵人時會傷到它。"
        case .magnet:
            return "更遠的餘燼會飛過來，掉落也更多。"


def _lead(b: UInt8) -> Bool:
    """Whether `b` starts a UTF-8 character."""
    return (b & 0xC0) != 0x80


def clip_utf8(text: String, n: Int) -> String:
    """The first `n` bytes of `text`, shortened to a whole character."""
    var b = text.as_bytes()
    var k = min(max(n, 0), len(b))
    while k > 0 and k < len(b) and not _lead(b[k]):
        k -= 1
    return String(text[byte = 0 : k])


def wrap(text: String, width: Int) -> List[String]:
    """`text` in lines of at most `width` columns: an ASCII character is one column and breaks only at spaces, any
    other character (the HUD's Chinese) is two and may end a line; closing punctuation stays on its line."""
    var out = List[String]()
    var b = text.as_bytes()
    var n = len(b)
    var start = 0  # the line
    var cols = 0
    var i = 0
    while i < n:
        # one token: a run of ASCII without spaces, one space, or one wider character
        var j = i + 1
        var w = 1
        if b[i] >= 0x80:
            while j < n and not _lead(b[j]):
                j += 1
            w = 2
        elif b[i] != 0x20:
            while j < n and b[j] < 0x80 and b[j] != 0x20:
                j += 1
            w = j - i
        var token = String(text[byte = i : j])
        var closing = token == "，" or token == "。" or token == "？" or token == "！" or token == "、" or token == "）"
        if cols + w > width and cols > 0 and not closing:
            out.append(String(text[byte = start : i]))
            start = i + 1 if b[i] == 0x20 else i
            cols = 0 if b[i] == 0x20 else w
        else:
            cols += w
        i = j
    if start < n:
        out.append(String(text[byte = start : n]))
    return out^


struct EmberMode(GameMode):
    var game: Ember
    var stage: Stage
    var keeper: Keeper
    var bot: Bot
    var attract: Bool  # the bot plays (the page's check, and until a key is pressed)
    var atlas: Optional[SpriteAtlas]
    var seed: UInt64
    var acc: Float64
    # presses waiting for a rules tick
    var want_jump: Bool
    var want_attack: Bool
    var want_dash: Bool
    var move_x: Real
    var move_y: Real
    var jump_held: Bool
    var save_due: Bool
    var rules_ticks: Int
    var real_ticks: Int
    var frames: Int
    var pending: List[Snd]  # sounds since the host last took them

    def __init__(out self, seed: UInt64 = 20261209) raises:
        self.seed = seed
        self.game = Ember(seed)
        self.stage = Stage(Art.blank(), 1.78)
        self.keeper = Keeper(self.game.flags)
        self.bot = Bot()
        self.attract = False
        self.atlas = None
        self.acc = 0
        self.want_jump = False
        self.want_attack = False
        self.want_dash = False
        self.move_x = 0
        self.move_y = 0
        self.jump_held = False
        self.save_due = False
        self.rules_ticks = 0
        self.real_ticks = 0
        self.frames = 0
        self.pending = List[Snd]()
        self._events()

    @staticmethod
    def create() raises -> Self:
        return Self()

    def bind_art(mut self, atlas: SpriteAtlas, aspect: Float64) raises:
        """The atlas (ember.latlas) once the host has it: frame numbers by name, and the stage dressed again."""
        self.stage = Stage(Art(atlas), aspect)
        self.atlas = Optional[SpriteAtlas](atlas.copy())
        self.stage.dress(self.game.room)
        var f = self.game.pc.feet()
        self.stage.cam.reset(Float64(f[0]), Float64(f[1]) + 2.5)

    def restart(mut self, seed: UInt64) raises:
        """A new run; the profile (banked embers, runs, wins) carries over."""
        var profile = self.game.profile
        self.seed = seed
        self.game = Ember(seed, profile)
        self.keeper = Keeper(self.game.flags)
        self.bot = Bot()
        self.stage.lens = SIMD[DType.float32, 4](0.0)
        self._events()

    def _events(mut self) raises:
        for ev in self.game.take_events():
            if ev.what == What.room():
                self.save_due = True
            self.stage.on_event(ev, self.game)

    def actions_text(self) -> String:
        return String(EMBER_ACTIONS)

    def real_tick(mut self) raises:
        """One real tick: the rules as often as the time control says, then the stage."""
        self.real_ticks += 1
        var n = self.stage.time.advance(1)
        if self.game.phase == Phase.talk or self.game.phase == Phase.boon:
            n = 1  # menus do not wait for a hitstop
        for _ in range(n):
            var pad = Pad(self.move_x, self.move_y < -0.5, self.move_y > 0.5, self.want_jump, self.jump_held, self.want_attack, self.want_dash)
            if self.attract:
                pad = self.bot.step(self.game)
            self.want_jump = False
            self.want_attack = False
            self.want_dash = False
            self.rules_ticks += 1
            if self.game.phase == Phase.talk:
                var axis = 0
                if pad.down:
                    axis = 1
                elif pad.up and self.game.phase_t > 10:
                    axis = -1
                var r = self.keeper.step(self.game.flags, axis, (pad.attack or pad.jump or self.attract) and self.game.phase_t > 10)
                self.game.tick(pad)
                if self.keeper.shown > 0 and self.keeper.shown % 9 == 3 and not self.keeper.revealed():
                    self.stage.sounds.append(Snd(SND_TALK, self.game.room.keeper_x, self.game.pc.pos[1], -8))
                if r == 3:
                    self.stage.sounds.append(Snd(SND_UI_MOVE, self.game.pc.pos[0], self.game.pc.pos[1], 0))
                if r == 2:
                    self.stage.sounds.append(Snd(SND_UI_PICK, self.game.pc.pos[0], self.game.pc.pos[1], 0))
                    self.game.talk_done()
            else:
                var was_talk = self.game.phase
                var pick = self.game.pick
                self.game.tick(pad)
                if self.game.phase == Phase.talk and was_talk != Phase.talk:
                    self.keeper.begin(self.game.flags)
                if self.game.phase == Phase.boon and self.game.pick != pick:
                    self.stage.sounds.append(Snd(SND_UI_MOVE, self.game.pc.pos[0], self.game.pc.pos[1], 0))
            self._events()
        self.stage.tick(self.game)
        for s in self.stage.take_sounds():
            self.pending.append(s)

    def step_input(mut self, input: GameInput, frame_dt: Float64) raises:
        self.frames += 1
        if input.pressed("jump"):
            self.want_jump = True
        if input.pressed("attack"):
            self.want_attack = True
        if input.pressed("dash"):
            self.want_dash = True
        if self.want_jump or self.want_attack or self.want_dash or abs(input.x("move")) > 0.5:
            self.attract = False
        self.move_x = Real(input.x("move"))
        self.move_y = Real(input.y("move"))
        self.jump_held = input.down("jump")
        var over = self.game.phase == Phase.dead or self.game.phase == Phase.won
        if input.pressed("restart") or (over and self.game.phase_t > 150 and (self.want_attack or self.want_jump or self.attract)):
            self.restart(self.seed + 1)
            self.save_due = True
            self.want_attack = False
            self.want_jump = False
        self.acc = min(self.acc + frame_dt, 5.0 * TICK_S)
        while self.acc >= TICK_S - 1e-9:
            self.acc -= TICK_S
            self.real_tick()

    def step(mut self, intent: Intent, frame_dt: Float64) raises:
        """The batch runner and hosts without an action map: `Intent` has no attack or dash, so the bot plays."""
        self.attract = True
        self.step_input(GameInput.from_intent(intent), frame_dt)

    # ---- what the host draws and plays ---------------------------------------------------------------------------------

    def scene(mut self) raises -> List[DrawItem]:
        return self.stage.items(self.game)

    def camera(self) -> CameraPose:
        return self.stage.camera()

    def sprite_atlases(self) raises -> List[SpriteAtlas]:
        var out = List[SpriteAtlas]()
        if self.atlas:
            out.append(self.atlas.value().copy())
        return out^

    def scene2d(mut self, mut s: Scene2D) raises:
        s.layers = self.stage.layers()
        s.ppu = PPU
        s.snap = False
        s.half_height = self.stage.half_height()
        var c = self.stage.view_xy()
        s.cam_x = c[0]
        s.cam_y = c[1]
        s.lights = self.stage.lights2d(self.game)
        for sp in self.stage.sprites(self.game):
            s.sprites.append(sp)

    def lights3d(self) -> List[StageLight]:
        var out = self.stage.lights()
        for l in self.stage.shot_lights(self.game):
            out.append(l)
        return out^

    def cues(mut self) -> List[Int]:
        return List[Int]()

    def sounds(self, rate: Int) -> List[List[Float32]]:
        """Empty: the clips are files the host loads by name (scripts/ember_audio.py), not samples made here."""
        return List[List[Float32]]()

    def audio_events(self) -> String:
        return audio_events()

    def cue_names(self) -> List[String]:
        """Cue N plays the event `CUES[N - 1]` (`positioned_cues` raises `Snd.cue + 1`), so the engine's shell
        plays the same events as app/ember_host.mojo once the clips arrive (ludens-engine #390)."""
        var out = List[String]()
        for name in materialize[CUES]():
            out.append(String(name))
        return out^

    def positioned_cues(mut self) -> List[SoundCue]:
        var out = List[SoundCue]()
        for s in self.pending:
            out.append(SoundCue(s.cue + 1, Float32(s.x), Float32(s.y), 0.0, Float32(s.gain_db), False))
        self.pending.clear()
        return out^

    def take_sounds(mut self) -> List[Snd]:
        var out = List[Snd]()
        swap(out, self.pending)
        return out^

    def haptics(mut self) -> List[List[Int]]:
        return self.stage.rumble.take()

    def save_version(self) -> Int:
        return 1

    def save_state(self) raises -> List[UInt8]:
        return self.game.save()

    def load_state(mut self, data: List[UInt8]) raises -> Bool:
        self.game = Ember.load(data, self.seed)
        self.keeper = Keeper(self.game.flags)
        self._events()
        return True

    def hash(self) -> UInt64:
        return self.game.hash() ^ (self.stage.hash() * 31)

    def state(self) -> String:
        """JSON: run seed, rules and real ticks, room, phase, hp, embers, kills, the feet of the player, the hash."""
        var f = self.game.pc.feet()
        return (
            '{"seed":' + String(self.seed) + ',"rules_ticks":' + String(self.rules_ticks)
            + ',"real_ticks":' + String(self.real_ticks) + ',"room":' + String(self.game.room.index)
            + ',"phase":' + String(self.game.phase.code()) + ',"hp":' + String(self.game.hp)
            + ',"embers":' + String(self.game.embers) + ',"kills":' + String(self.game.kills)
            + ',"feet":[' + String(Float64(f[0])) + "," + String(Float64(f[1])) + "]"
            + ',"attract":' + ("true" if self.attract else "false") + ',"hash":"' + String(self.hash()) + '"}'
        )

    def reset(mut self, seed: UInt64, scene: String) raises -> Bool:
        """A new run from `seed` (0 keeps the default seed) with an empty profile, so two resets with the same seed
        replay the same; Ember has one scene, so any other name raises."""
        if scene != "":
            raise Error("ember: no scene named '" + scene + "'")
        var s = seed if seed != 0 else UInt64(20261209)
        self.seed = s
        self.game = Ember(s)
        self.keeper = Keeper(self.game.flags)
        self.bot = Bot()
        # a new stage (particles, time control, camera, counters) with the same art and aspect, as a fresh start has
        self.stage = Stage(self.stage.art.copy(), self.stage.aspect)
        self.acc = 0
        self.want_jump = False
        self.want_attack = False
        self.want_dash = False
        self.move_x = 0
        self.move_y = 0
        self.jump_held = False
        self.save_due = False
        self.rules_ticks = 0
        self.real_ticks = 0
        self.frames = 0
        self.pending = List[Snd]()
        self._events()
        if self.atlas:  # dressed as bind_art does once the atlas is there
            self.stage.dress(self.game.room)
            var f = self.game.pc.feet()
            self.stage.cam.reset(Float64(f[0]), Float64(f[1]) + 2.5)
        return True

    # ---- the HUD -------------------------------------------------------------------------------------------------------

    def hud_key(self, width: Float32, height: Float32) -> Int64:
        return -1

    def hud(self, width: Float32, height: Float32, frame_ms: Float32) raises -> DrawList:
        var dl = DrawList()
        var s = height / 720
        var g_ = self.game.phase
        var white = Color(1.0, 0.96, 0.9, 1.0)
        var dim = Color(0.75, 0.72, 0.8, 0.9)
        # hearts
        for i in range(self.game.max_hp):
            var x = (24 + Float32(i) * 30) * s
            dl.fill(Rect(x, 22 * s, 24 * s, 20 * s), Color(0.05, 0.04, 0.07, 0.85))
            if i < self.game.hp:
                dl.fill(Rect(x + 3 * s, 25 * s, 18 * s, 14 * s), Color(0.95, 0.22, 0.2, 1.0))
                dl.fill(Rect(x + 5 * s, 27 * s, 6 * s, 4 * s), Color(1.0, 0.7, 0.6, 1.0))
        # the dash
        var cd = Float32(self.game.dash_cd) / Float32(self.game.dash_cooldown())
        dl.fill(Rect(24 * s, 48 * s, 120 * s, 6 * s), Color(0.05, 0.04, 0.07, 0.85))
        dl.fill(Rect(24 * s, 48 * s, 120 * s * (1 - cd), 6 * s), Color(0.35, 0.85, 1.0, 1.0) if cd == 0 else Color(0.2, 0.45, 0.6, 1.0))
        # embers: the count swells when one is taken
        var bump = Float32(max(0, 12 - (self.stage.ticks - self.stage.ember_last))) / 12
        dl.fill(Rect(24 * s, 64 * s, 12 * s, 12 * s), Color(1.0, 0.55, 0.15, 1.0))
        dl.text(Rect(44 * s, 60 * s, 200 * s, 24 * s), String(self.game.embers) + "　已存 " + String(self.game.profile.embers), white, (18 + 6 * bump) * s)
        # the rooms of the run
        for i in range(RUN_ROOMS):
            var x = width * 0.5 + (Float32(i) - Float32(RUN_ROOMS) * 0.5) * 26 * s
            var kind = room_kind(i)
            var col = Color(0.8, 0.75, 0.9, 0.9)
            if kind == RoomKind.shrine:
                col = Color(0.4, 0.8, 1.0, 0.9)
            elif kind == RoomKind.boss:
                col = Color(1.0, 0.3, 0.25, 0.9)
            if i > self.game.room.index:
                col = Color(col.r * 0.35, col.g * 0.35, col.b * 0.35, 0.8)
            var big = Float32(6) if i == self.game.room.index else Float32(0)
            dl.fill(Rect(x - big * 0.5 * s, (22 - big * 0.5) * s, (14 + big) * s, (14 + big) * s), col)
        # boons taken
        var by = Float32(22)
        for b in Boon.all():
            var taken = self.game.boons[b.code()]
            if taken > 0:
                var label = boon_name(b)
                if taken > 1:
                    label = label + " x" + String(taken)
                dl.text(Rect(width - 170 * s, by * s, 160 * s, 20 * s), label, Color(1.0, 0.82, 0.4, 0.95), 15 * s)
                by += 20
        # the seraph
        if self.game.room.kind == RoomKind.boss and g_ != Phase.won:
            for e in self.game.foes():
                if self.game.ents.get[Foe](e).kind == FoeKind.seraph:
                    var ratio = Float32(self.game.ents.get[Health](e).hp) / Float32(foe_def(FoeKind.seraph).hp)
                    var bw = 560 * s
                    dl.fill(Rect(width * 0.5 - bw * 0.5 - 3 * s, height - 54 * s, bw + 6 * s, 18 * s), Color(0.05, 0.04, 0.07, 0.9))
                    dl.fill(Rect(width * 0.5 - bw * 0.5, height - 51 * s, bw * ratio, 12 * s), Color(1.0, 0.8, 0.5, 1.0) if ratio > 0.5 else Color(1.0, 0.25, 0.2, 1.0))
                    dl.text(Rect(width * 0.5 - bw * 0.5, height - 78 * s, bw, 20 * s), "熾天使", white, 16 * s)
        if self.game.room.index == 0 and g_ == Phase.play:
            dl.text(Rect(24 * s, height - 40 * s, 900 * s, 22 * s), "A D 移動　K 跳（可二段）　J 攻擊　L 衝刺　W 進門、交談　S 下平台", dim, 16 * s)
        if g_ == Phase.play and self.game.at_door() and self.game.room.index + 1 < RUN_ROOMS:
            dl.text(Rect(width * 0.5 - 60 * s, height * 0.5 + 40 * s, 200 * s, 22 * s), "W　往下一間", white, 18 * s)
        if g_ == Phase.play and self.game.near_keeper():
            dl.text(Rect(width * 0.5 - 60 * s, height * 0.5 + 40 * s, 200 * s, 22 * s), "W　交談", white, 18 * s)
        if g_ == Phase.boon:
            dl.fill(Rect(0, 0, width, height), Color(0.02, 0.01, 0.04, 0.55))
            dl.text(Rect(width * 0.5 - 150 * s, 150 * s, 400 * s, 30 * s), "死者留下的禮物", white, 24 * s)
            var n = len(self.game.offer)
            for i in range(n):
                var cw = 250 * s
                var x = width * 0.5 + (Float32(i) - Float32(n) * 0.5) * (cw + 24 * s) + 12 * s
                var on = i == self.game.pick
                var lift = Float32(14) * s if on else Float32(0)
                dl.fill(Rect(x - 3 * s, 220 * s - lift - 3 * s, cw + 6 * s, 266 * s), Color(1.0, 0.8, 0.35, 1.0) if on else Color(0.3, 0.26, 0.4, 0.9))
                dl.fill(Rect(x, 220 * s - lift, cw, 260 * s), Color(0.1, 0.08, 0.16, 0.97))
                dl.text(Rect(x + 18 * s, 244 * s - lift, cw - 36 * s, 30 * s), boon_name(self.game.offer[i]), Color(1.0, 0.82, 0.4, 1.0), 24 * s)
                var ly = Float32(296)
                for line in wrap(boon_text(self.game.offer[i]), 22):
                    dl.text(Rect(x + 18 * s, ly * s - lift, cw - 36 * s, 22 * s), line, white, 16 * s)
                    ly += 24
            dl.text(Rect(width * 0.5 - 130 * s, 520 * s, 400 * s, 22 * s), "A D 選擇　J 拿取", dim, 16 * s)
        if g_ == Phase.talk:
            var bw = 880 * s
            var x = width * 0.5 - bw * 0.5
            var y = height - 230 * s
            dl.fill(Rect(x - 3 * s, y - 3 * s, bw + 6 * s, 196 * s), Color(0.4, 0.8, 1.0, 0.8))
            dl.fill(Rect(x, y, bw, 190 * s), Color(0.04, 0.05, 0.1, 0.95))
            dl.text(Rect(x + 22 * s, y + 14 * s, 300 * s, 22 * s), "守燈人", Color(0.5, 0.9, 1.0, 1.0), 16 * s)
            var full = self.keeper.line()
            var shown = clip_utf8(full, self.keeper.shown)
            var ly = y + 42 * s
            for line in wrap(shown, 90):
                dl.text(Rect(x + 22 * s, ly, bw - 44 * s, 24 * s), line, white, 18 * s)
                ly += 26 * s
            if self.keeper.revealed():
                var opts = self.keeper.options(self.game.flags)
                var oy = y + 100 * s
                for i in range(len(opts)):
                    var on = i == self.keeper.pick
                    dl.text(Rect(x + 40 * s, oy, bw - 80 * s, 22 * s), ("> " if on else "  ") + opts[i], Color(1.0, 0.82, 0.4, 1.0) if on else dim, 17 * s)
                    oy += 22 * s
                if len(opts) == 0:
                    dl.text(Rect(x + bw - 120 * s, y + 160 * s, 110 * s, 20 * s), "J　繼續", dim, 15 * s)
        if g_ == Phase.dead or g_ == Phase.won:
            var a = min(Float32(1), Float32(self.game.phase_t) / 90)
            var title = "餘燼熄了" if g_ == Phase.dead else "正殿終於暗了"
            dl.text(Rect(width * 0.5 - 230 * s, 250 * s, 700 * s, 40 * s), title, Color(1.0, 0.85, 0.6, a), 34 * s)
            var stats = "第 " + String(self.game.room.index + 1) + " / " + String(RUN_ROOMS) + " 間　擊殺 " + String(self.game.kills) + "　已存餘燼 " + String(self.game.profile.embers)
            dl.text(Rect(width * 0.5 - 230 * s, 310 * s, 700 * s, 24 * s), stats, Color(0.85, 0.8, 0.9, a), 18 * s)
            if self.game.phase_t > 150:
                dl.text(Rect(width * 0.5 - 230 * s, 360 * s, 700 * s, 24 * s), "J　再點一次", Color(0.75, 0.72, 0.8, a), 18 * s)
        return dl^

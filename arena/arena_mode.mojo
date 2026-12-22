"""The arena game as a `GameMode`: a wrapper that adds no behaviour of its own, so the arena's numbers do not change.

It runs on the engine's loop (ludens-engine #126, `game/loop.mojo`): a 60 Hz `tick_dt`, the world keeps the clock
(`EmbedWorld.ticks_due`, so the accumulator stays in the world's hash), and `step` is `run_frame` over the same calls,
so a host that still calls `step` once a frame gets exactly the ticks the loop runs."""
from arena.arena import Arena, DrawItem, Cue
from arena.hud_layout import build_hud
from arena.sfx import cue_clip
from game.intent import Intent
from game.loop import run_frame
from game.mode import GameMode
from procedural.camera_math import CameraPose
from geometry.vec import Vec3
from scheduler.rng import Pcg32
from ui.draw import DrawList


def _num(v: Float64) -> String:
    """A number for `state()`: `String(Float64)`, so equal states give equal text (ludens-engine docs/automation.md)."""
    return String(v)


def _vec(v: Vec3) -> String:
    return "[" + _num(Float64(v[0])) + "," + _num(Float64(v[1])) + "," + _num(Float64(v[2])) + "]"


struct ArenaMode(GameMode):
    var arena: Arena
    var first: Bool  # the next tick is the first of its frame: the only one that sees this frame's jump key

    def __init__(out self) raises:
        self.arena = Arena()
        self.first = True

    @staticmethod
    def create() raises -> Self:
        return Self()

    def __init__(out self, *, deinit move: Self):
        self.arena = move.arena^
        self.first = move.first

    def step(mut self, intent: Intent, frame_dt: Float64) raises:
        _ = run_frame(self, intent, frame_dt)

    def tick_dt(self) -> Float64:
        return 1.0 / 60.0

    def begin_frame(mut self, intent: Intent, frame_dt: Float64) raises -> Bool:
        self.first = True
        return self.arena.begin_frame(intent)

    def ticks_due(mut self, frame_dt: Float64) raises -> Int:
        """The world keeps the clock: its accumulator is in the world's saved state and hash."""
        return self.arena.world.ticks_due(frame_dt)

    def tick_alpha(self) -> Float64:
        return Float64(self.arena.world.acc / self.arena.world.dt)

    def fixed_tick(mut self, intent: Intent) raises:
        self.arena.fixed_tick(intent, self.first and intent.jump)
        self.first = False

    def end_frame(mut self, frame_dt: Float64) raises:
        self.arena.end_frame()

    def scene(mut self) raises -> List[DrawItem]:
        return self.arena.draw_items()

    def camera(self) -> CameraPose:
        return self.arena.cam.copy()

    def cues(mut self) -> List[Int]:
        return [cue.code() for cue in self.arena.take_cues()]

    def sounds(self, rate: Int) -> List[List[Float32]]:
        var out = List[List[Float32]]()
        for cue in Cue.all():
            out.append(cue_clip(cue, rate))
        return out^

    def hud(self, width: Float32, height: Float32, frame_ms: Float32) raises -> DrawList:
        return build_hud(self.arena, width, height)

    def hash(self) -> UInt64:
        return self.arena.hash()

    def state(self) -> String:
        """The round as JSON (ludens-engine #115): tick, status, items collected, health, score, hits taken, paused,
        the player's position and each chaser's, the hash."""
        var player = String("null")
        var chasers = String("[")
        try:
            player = _vec(self.arena.player_pos())
            for i in range(len(self.arena.chaser_h)):
                chasers += ("," if i > 0 else "") + _vec(self.arena.world.state(self.arena.chaser_h[i]).pos)
        except:
            pass  # a stale handle: the positions read as far as they went
        chasers += "]"
        return (
            '{"tick":' + String(self.arena.tick) + ',"status":' + String(self.arena.flow.flags.get(self.arena.f_status)) + ',"collected":'
            + String(self.arena.collected()) + ',"health":' + String(self.arena.health()) + ',"score":' + String(self.arena.score)
            + ',"hits":' + String(self.arena.hits) + ',"paused":' + ("true" if self.arena.paused() else "false")
            + ',"player":' + player + ',"chasers":' + chasers + ',"hash":"' + String(self.hash()) + '"}'
        )

    def reset(mut self, seed: UInt64, scene: String) raises -> Bool:
        """Start a round (ludens-engine #115). Seed 0 is the arena as it always was (its flow generator seeded 20241109);
        another seed seeds that generator, which picks where each chaser wanders next. One arena: the only scene is \"\"."""
        if scene.byte_length() > 0:
            raise Error("arena: no scene `" + scene + "` (one arena: use \"\")")
        self.arena = Arena()
        if seed != 0:
            self.arena.flow.rng = Pcg32.seeded(seed)
        self.first = True
        return True

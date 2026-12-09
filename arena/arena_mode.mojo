"""The arena game as a `GameMode`: a wrapper that adds no behaviour of its own, so the arena's numbers do not change.

It runs on the engine's loop (ludens-engine #126, `game/loop.mojo`): a 60 Hz `tick_dt`, the world keeps the clock
(`EmbedWorld.ticks_due`, so the accumulator stays in the world's hash), and `step` is `run_frame` over the same calls,
so a host that still calls `step` once a frame gets exactly the ticks the loop runs."""
from arena.arena import Arena, DrawItem
from arena.hud_layout import build_hud
from arena.sfx import cue_clip, CUE_COUNT
from game.intent import Intent
from game.loop import run_frame
from game.mode import GameMode
from procedural.camera_math import CameraPose
from ui.draw import DrawList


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
        return self.arena.take_cues()

    def sounds(self, rate: Int) -> List[List[Float32]]:
        var out = List[List[Float32]]()
        for cue in range(1, CUE_COUNT + 1):
            out.append(cue_clip(cue, rate))
        return out^

    def hud(self, width: Float32, height: Float32, frame_ms: Float32) raises -> DrawList:
        return build_hud(self.arena, width, height)

    def hash(self) -> UInt64:
        return self.arena.hash()

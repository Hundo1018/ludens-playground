"""The Frontier world as a `GameMode`: a wrapper over `game/frontier.mojo`, with no behaviour of its own.

It runs on the engine's loop (ludens-engine #126, `game/loop.mojo`) like `arena/arena_mode.mojo`: a 60 Hz `tick_dt`,
the world keeps the clock, `step` is `run_frame` over the same calls, and a restart (a teleport) is `snapped` so the
loop does not interpolate across it."""
from game.draw_item import DrawItem
from frontier.world import Frontier
from frontier.hud import build_frontier_hud
from game.intent import Intent
from game.loop import run_frame
from game.mode import GameMode
from procedural.camera_math import CameraPose
from ui.draw import DrawList


struct FrontierMode(GameMode):
    var world: Frontier
    var hud_extra: List[String]  # lines the host adds to the status box (ludens-engine#72), e.g. a renderer setting
    var first: Bool  # the next tick is the first of its frame: the only one that sees this frame's jump key
    var snap: Bool  # the player teleported this frame: do not interpolate across it

    def __init__(out self) raises:
        self.world = Frontier()
        self.hud_extra = List[String]()
        self.first = True
        self.snap = False

    @staticmethod
    def create() raises -> Self:
        return Self()

    def __init__(out self, *, deinit move: Self):
        self.world = move.world^
        self.hud_extra = move.hud_extra^
        self.first = move.first
        self.snap = move.snap

    def step(mut self, intent: Intent, frame_dt: Float64) raises:
        _ = run_frame(self, intent, frame_dt)

    def tick_dt(self) -> Float64:
        return 1.0 / 60.0

    def begin_frame(mut self, intent: Intent, frame_dt: Float64) raises -> Bool:
        self.first = True
        if intent.restart:
            self.snap = True
        self.world.begin_frame(intent)
        return True

    def ticks_due(mut self, frame_dt: Float64) raises -> Int:
        """The world keeps the clock: its accumulator is in the world's saved state and hash."""
        return self.world.world.ticks_due(frame_dt)

    def tick_alpha(self) -> Float64:
        return Float64(self.world.world.acc / self.world.world.dt)

    def fixed_tick(mut self, intent: Intent) raises:
        self.world.fixed_tick(intent, self.first and intent.jump)
        self.first = False

    def end_frame(mut self, frame_dt: Float64) raises:
        self.world.end_frame()

    def snapped(mut self) -> Bool:
        var s = self.snap
        self.snap = False
        return s

    def scene(mut self) raises -> List[DrawItem]:
        return self.world.draw_items()

    def camera(self) -> CameraPose:
        return self.world.cam.copy()

    def cues(mut self) -> List[Int]:
        return List[Int]()

    def sounds(self, rate: Int) -> List[List[Float32]]:
        return List[List[Float32]]()  # the Frontier's sound goes through the host's own audio scene

    def hud(self, width: Float32, height: Float32, frame_ms: Float32) raises -> DrawList:
        return build_frontier_hud(self.world, width, height, frame_ms, self.hud_extra)

    def hash(self) -> UInt64:
        return self.world.hash()

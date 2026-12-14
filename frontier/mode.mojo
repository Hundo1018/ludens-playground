"""The Frontier world as a `GameMode`: a wrapper over `game/frontier.mojo`, with no behaviour of its own.

It runs on the engine's loop (ludens-engine #126, `game/loop.mojo`) like `arena/arena_mode.mojo`: a 60 Hz `tick_dt`,
the world keeps the clock, `step` is `run_frame` over the same calls, and a restart (a teleport) is `snapped` so the
loop does not interpolate across it. Before each tick it keeps the player's position and the knocked-down figure's body
poses (`pre_player`, `pre_rag_pos`, `pre_rag_rot`): after a frame they hold the state before the frame's last tick, the
same instant as `FrameLoop.prev`, so the web host draws the skinned player and figure between those two ticks with the
loop's `alpha`. They are read for drawing only and are not part of the world's state or hash."""
from game.draw_item import DrawItem
from frontier.world import Frontier
from frontier.hud import build_frontier_hud
from game.intent import Intent
from game.loop import run_frame
from game.mode import GameMode
from geometry.quat import Quat
from geometry.vec import Vec3
from procedural.camera_math import CameraPose
from ui.draw import DrawList


def _num(v: Float64) -> String:
    """A number for `state()`: `String(Float64)`, so equal states give equal text (ludens-engine docs/automation.md)."""
    return String(v)


def _vec(v: Vec3) -> String:
    return "[" + _num(Float64(v[0])) + "," + _num(Float64(v[1])) + "," + _num(Float64(v[2])) + "]"


struct FrontierMode(GameMode):
    var world: Frontier
    var hud_extra: List[String]  # lines the host adds to the status box (ludens-engine#72), e.g. a renderer setting
    var first: Bool  # the next tick is the first of its frame: the only one that sees this frame's jump key
    var snap: Bool  # the player teleported this frame: do not interpolate across it
    var pre_player: Vec3  # the player's position before the latest tick (drawing only)
    var pre_rag_pos: List[Vec3]  # the knocked-down figure's bodies before the latest tick (drawing only)
    var pre_rag_rot: List[Quat]

    def __init__(out self) raises:
        self.world = Frontier()
        self.hud_extra = List[String]()
        self.first = True
        self.snap = False
        self.pre_player = Vec3(0.0, 0.0, 0.0, 0.0)
        self.pre_rag_pos = List[Vec3]()
        self.pre_rag_rot = List[Quat]()

    @staticmethod
    def create() raises -> Self:
        return Self()

    def __init__(out self, *, deinit move: Self):
        self.world = move.world^
        self.hud_extra = move.hud_extra^
        self.first = move.first
        self.snap = move.snap
        self.pre_player = move.pre_player
        self.pre_rag_pos = move.pre_rag_pos^
        self.pre_rag_rot = move.pre_rag_rot^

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
        self.pre_player = self.world.player_pos()
        self.pre_rag_pos.clear()
        self.pre_rag_rot.clear()
        for h in self.world.rag.bodies:
            var st = self.world.world.state(h)
            self.pre_rag_pos.append(st.pos)
            self.pre_rag_rot.append(st.rot)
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

    def state(self) -> String:
        """The world as JSON (ludens-engine #115): the world seed, tick, the player's position, cells loaded, loads and
        unloads so far, fracture events, the hash."""
        var player = String("null")
        try:
            player = _vec(self.world.player_pos())
        except:
            pass
        return (
            '{"seed":"' + String(self.world.seed) + '","tick":' + String(self.world.tick) + ',"player":' + player
            + ',"cells":' + String(len(self.world.part.loaded)) + ',"loads":' + String(self.world.loads) + ',"unloads":'
            + String(self.world.unloads) + ',"fractures":' + String(self.world.fracture_events) + ',"hash":"'
            + String(self.hash()) + '"}'
        )

    def reset(mut self, seed: UInt64, scene: String) raises -> Bool:
        """Start over (ludens-engine #115). Seed 0 is the fixed world; another seed changes the scenery of every cell
        (frontier/world.mojo `cell_rng`). One world: the only scene is \"\"."""
        if scene.byte_length() > 0:
            raise Error("frontier: no scene `" + scene + "` (one world: use \"\")")
        self.world = Frontier(seed)
        self.first = True
        self.snap = True
        self.pre_player = Vec3(0.0, 0.0, 0.0, 0.0)
        self.pre_rag_pos.clear()
        self.pre_rag_rot.clear()
        return True

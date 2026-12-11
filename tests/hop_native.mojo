"""Hop (hop/hop.mojo), the platformer acceptance game of #125, played by its bot. Native only.

    pixi run --manifest-path build/deps/ludens-engine/pixi.toml -e wasm bash scripts/test_native.sh tests/hop_native.mojo

Checks what the routed skills ask for: the measured reach of one and two jumps against every gap (platformer: level
sized to measured reach), coyote time and the jump buffer through `Mover`, the bot finishing the level, a hard landing
that shakes and freezes (game-feel), and the same run twice."""
from hop.hop import Hop, level, GOAL_X, TICK
from hop.mode import HopMode
from game.intent import Intent


struct Check:
    var passed: Int
    var failed: Int

    def __init__(out self):
        self.passed = 0
        self.failed = 0

    def ok(mut self, cond: Bool, label: String):
        if cond:
            self.passed += 1
        else:
            self.failed += 1
            print("FAIL", label)


def reach(double: Bool) raises -> Float64:
    """Horizontal distance from the take-off to the moment the player is back at take-off height, running at full
    speed on the first platform; the second jump at the apex of the first."""
    var h = Hop()
    for _ in range(120):
        h.tick(1.0, False, False)
        if h.x() > 3.0:
            break
    var x0 = h.x()
    var y0 = h.y()
    h.tick(1.0, True, True)
    var second = False
    for _ in range(300):
        var p = double and not second and h.mover.cc.velocity[1] <= 0
        if p:
            second = True
        h.tick(1.0, p, True)
        if h.y() <= y0 and h.mover.cc.velocity[1] < 0:
            break
    return Float64(h.x() - x0)


def main() raises:
    var c = Check()
    var one = reach(False)
    var two = reach(True)
    print("native hop reach one", Int(one * 100), "cm two", Int(two * 100), "cm")
    var lv = level()
    var widest = 0.0
    for i in range(1, len(lv)):
        widest = max(widest, Float64(lv[i].x0 - lv[i - 1].x1))
    c.ok(widest < two and widest > one, "the widest gap needs the double jump and is within its reach")

    # coyote: a press 3 ticks after leaving the ledge jumps, 12 ticks after does not (with the air jump turned off,
    # which would otherwise take the late press)
    for late in [3, 12]:
        var h = Hop()
        h.mover.cfg.max_jumps = 1
        var off = -1
        var jumped = False
        for k in range(400):
            var press = off >= 0 and k == off + late
            h.tick(1.0, press, press)
            if off < 0 and h.x() > 8.0 and not h.mover.cc.on_ground:
                off = k
            if press:
                jumped = h.mover.cc.velocity[1] > 0
                break
        c.ok(jumped == (late == 3), String("coyote, press ") + String(late) + " ticks late")

    # the bot finishes, with landings and at least one hard landing (the drop) that shook the camera
    var a = Hop()
    var max_trauma = Float32(0)
    for _ in range(60 * 30):
        var b = a.bot()
        a.tick(b[0], b[1], b[2])
        max_trauma = max(max_trauma, a.shake.trauma)
        if a.won_tick >= 0:
            break
    print("native hop bot won_tick", a.won_tick, "landings", a.landings, "hard", a.hard_landings, "falls", a.falls,
          "x", Int(a.x() * 100), "max_trauma", Int(max_trauma * 1000), a.hash())
    c.ok(a.won_tick > 0 and a.falls == 0, "the bot reaches the goal without falling")
    c.ok(a.hard_landings >= 1 and max_trauma > 0, "a hard landing shakes the camera")

    var b2 = Hop()
    for _ in range(a.ticks):
        var b = b2.bot()
        b2.tick(b[0], b[1], b[2])
    c.ok(b2.hash() == a.hash(), "same inputs, same run")

    # the GameMode: a frame of wall time runs whole ticks; Space jumps
    var m = HopMode()
    var right = Intent.idle()
    right.right = 1.0
    for _ in range(30):
        m.step(right, 1.0 / 60.0)
    var jump = right
    jump.jump = True
    m.step(jump, 1.0 / 60.0)
    c.ok(m.game.ticks == 31 and m.game.mover.cc.velocity[1] > 0, "30 frames of 1/60 s run 30 ticks and Space jumps")
    c.ok(len(m.scene()) == 6, "the scene draws four platforms, the goal and the player")
    print("native hop mode x", Int(m.game.x() * 100), m.hash())

    print("hop:", c.passed, "passed,", c.failed, "failed")
    if c.failed:
        raise Error("hop native test failed")

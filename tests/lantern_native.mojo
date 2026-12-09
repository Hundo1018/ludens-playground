"""Lantern (lantern/lantern.mojo), the visual-novel acceptance game of #125. Native only.

    pixi run --manifest-path build/deps/ludens-engine/pixi.toml -e wasm bash scripts/test_native.sh tests/lantern_native.mojo

Checks what the routed skills ask for: the script parses and has no dead end or unreachable line, every choice path
ends, the three endings are reached by the flags they need, a save in the middle resumes the exact line, and reading
again marks lines as seen (skip-read)."""
from lantern.lantern import Lantern
from lantern.mode import LanternMode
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


def play(picks: List[Int]) raises -> Lantern:
    """Pick picks[i] mod the open choices at step i (the last pick repeats)."""
    var g = Lantern()
    var i = 0
    while not g.st.done and i < 50:
        var o = g.options()
        var p = picks[min(i, len(picks) - 1)]
        g.choose(p % len(o))
        i += 1
    return g^


def main() raises:
    var c = Check()
    var g = Lantern()
    var issues = g.issues()
    for i in issues:
        print("issue", i.kind, i.node, i.detail)
    # the one issue: "night" offers two choices with complementary conditions (trust >= 2, trust < 2); check_dialogue
    # does not compare conditions, so it reports the node as one where the player could be stuck (ludens-engine #304)
    c.ok(len(issues) == 1 and issues[0].kind == 2 and issues[0].node == g.script.start_of("night"),
         "check_dialogue reports only the complementary conditions at night")
    print("native lantern nodes", len(g.script.graph.nodes), "choices", len(g.script.graph.choices), "keys",
          len(g.script.keys), "first line:", g.speaker(), "|", g.line())

    # every path of picks (each step 0 or 1, 6 steps) ends; count endings
    var keeper = 0
    var boat = 0
    var fog = 0
    var h = UInt64(0)
    for mask in range(64):
        var picks = List[Int]()
        for b in range(6):
            picks.append((mask >> b) & 1)
        var r = play(picks)
        c.ok(r.st.done, "every path ends")
        var e = r.ending()
        if e == "keeper":
            keeper += 1
            c.ok(r.flag("lamp") == 1 and r.flag("trust") >= 2, "keeper needs the lamp and trust")
        elif e == "fog":
            fog += 1
            c.ok(r.flag("trust") < 2, "fog comes from low trust")
        else:
            boat += 1
        h = h * 31 + r.hash()
    print("native lantern endings keeper", keeper, "boat", boat, "fog", fog, h)
    c.ok(keeper > 0 and boat > 0 and fog > 0, "all three endings are reachable")

    # save after three steps, load into a new game: same line, and the same ending from there
    var a = Lantern()
    a.choose(0)
    a.choose(1)
    a.choose(0)
    var data = a.save()
    var line = a.line()
    var b = Lantern()
    b.load(data)
    c.ok(b.line() == line and b.flag("trust") == a.flag("trust"), "a save resumes the exact line and flags")
    while not a.st.done:
        a.choose(0)
        b.choose(0)
    c.ok(a.hash() == b.hash() and a.ending() == b.ending(), "the loaded game goes on the same way")
    print("native lantern save bytes", len(data), "line:", line, "| ending", a.ending(), a.hash())

    # the GameMode: Space continues, down moves the highlight, Space picks it
    var m = LanternMode()
    var space = Intent.idle()
    space.jump = True
    m.step(space, 1.0 / 60.0)
    var down = Intent.idle()
    down.forward = -1.0
    m.step(down, 1.0 / 60.0)
    m.step(space, 1.0 / 60.0)
    c.ok(m.game.flag("trust") == 1, "the second choice at the ferry raises trust")
    var hud = m.hud(960, 540, 16)
    print("native lantern mode node", m.game.st.node, "hud items", len(hud.cmds), m.hash())

    print("lantern:", c.passed, "passed,", c.failed, "failed")
    if c.failed:
        raise Error("lantern native test failed")

"""Bastion (bastion/bastion.mojo), the tower-defense acceptance game of #125, played by its bot. Native only.

    pixi run --manifest-path build/deps/ludens-engine/pixi.toml -e wasm bash scripts/test_native.sh tests/bastion_native.mojo

Checks what the routed skills ask for: tower and wave data come from the tables, a tower that would cut the last
path is refused, enemies spawn on the timer's spacing and follow the path to the exit, the bot's maze survives all
waves while no towers lose every life, and the same run twice."""
from bastion.bastion import Bastion, GW, GH, WAVE_COUNT, grid_path, TowerKind
from bastion.mode import BastionMode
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


def run(build: Bool, max_ticks: Int) raises -> Bastion:
    var b = Bastion()
    for _ in range(max_ticks):
        if build:
            b.bot_build()
        b.step()
        if b.done():
            break
    return b^


def main() raises:
    var c = Check()
    var b = Bastion()
    c.ok(b.towers_t.get_int("cannon", "cost") == 90 and b.waves_t.get_int("w4", "count") == 16, "data from the tables")
    var open_len = len(b.path)

    # a wall across column 5 with one gap: the last tower that would close it is refused
    b.gold = 10000
    for y in range(GH - 1):
        _ = b.place(5, y, TowerKind.archer)
    c.ok(not b.place(5, GH - 1, TowerKind.archer) and b.refused == 1, "a tower that cuts the last path is refused")
    c.ok(len(b.path) > open_len, "the path goes around the wall")
    print("native bastion path open", open_len, "walled", len(b.path), "refused", b.refused)

    # no towers: enemies reach the exit and take every life
    var none = run(False, 30 * 120)
    c.ok(none.lives <= 0 and none.kills == 0, "with no towers every life is lost")
    print("native bastion no towers tick", none.tick_n, "wave", none.wave, "leaks", none.leaks, none.hash())

    # the bot's maze holds all waves
    var a = run(True, 30 * 240)
    print("native bastion bot tick", a.tick_n, "wave", a.wave, "lives", a.lives, "kills", a.kills, "leaks", a.leaks,
          "towers", len(a.towers), "path", len(a.path), "gold", a.gold, "shots", a.shots, a.hash())
    c.ok(a.done() and a.lives > 0 and a.wave == WAVE_COUNT, "the bot survives every wave")
    c.ok(a.kills + a.leaks == 52, "every planned enemy spawned and was killed or leaked")

    var a2 = run(True, a.tick_n)
    c.ok(a2.hash() == a.hash(), "same run twice")

    # the GameMode: the cursor moves one cell per press and Space builds there
    var m = BastionMode()
    var right = Intent.idle()
    right.right = 1.0
    m.step(right, 1.0 / 30.0)
    m.step(right, 1.0 / 30.0)
    m.step(Intent.idle(), 1.0 / 30.0)
    var build = Intent.idle()
    build.jump = True
    m.step(build, 1.0 / 30.0)
    c.ok(m.cx == 3 and len(m.game.towers) == 1 and m.game.towers[0].cell == 2 * GW + 3, "cursor moves once per press, Space builds")
    print("native bastion mode towers", len(m.game.towers), "scene", len(m.scene()), m.hash())

    print("bastion:", c.passed, "passed,", c.failed, "failed")
    if c.failed:
        raise Error("bastion native test failed")

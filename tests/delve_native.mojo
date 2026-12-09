"""Delve (delve/delve.mojo), the roguelike acceptance game of #125, played by its bot. Native only.

    pixi run --manifest-path build/deps/ludens-engine/pixi.toml -e wasm bash scripts/test_native.sh tests/delve_native.mojo

Checks what the routed skills ask for: every generated floor passes the reachability check (procedural-gen), the
same seed gives the same run (roguelike), floor 3's layout does not depend on combat rolls (sub-seeds), permadeath
keeps the profile (roguelike), and a saved run loads to the same hash (save-systems)."""
from delve.delve import Delve, sub_seed, P_FLOOR, W, H, MIN_LEAF
from procedural.levelgen import bsp_rooms
from delve.mode import DelveMode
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


def play(mut d: Delve, turns: Int) raises:
    for _ in range(turns):
        var s = d.bot_step()
        d.act(s[0], s[1])


def main() raises:
    var c = Check()

    # procedural-gen: floors accepted over a seed sweep
    var accepted = 0
    var rooms = 0
    for seed in range(200):
        var d = Delve(UInt64(seed))
        if d.floor_accepted():
            accepted += 1
        rooms += len(d.rooms)
    print("native delve floors_accepted", accepted, "of 200 rooms", rooms)
    c.ok(accepted == 200, "every floor reachable from the spawn")

    # roguelike: same seed, same run
    var a = Delve(42)
    var b = Delve(42)
    play(a, 600)
    play(b, 600)
    c.ok(a.hash() == b.hash(), "same seed, same run")
    print("native delve seed 42 turns 600 floor", a.floor, "deaths", a.deaths, "kills",
          a.profile.get(a.f_kills), "deepest", a.profile.get(a.f_deepest), a.hash())

    # sub-seeds: the layout of floor 3 depends only on (run seed, floor)
    var g1 = bsp_rooms(W, H, MIN_LEAF, Int(sub_seed(42, 3, P_FLOOR) >> 1))
    var e = Delve(42)
    play(e, 50)  # combat rolls consumed
    e.enter_floor(3)
    var same = True
    for k in range(len(g1[0].c)):
        if g1[0].c[k] != e.grid.c[k]:
            same = False
    c.ok(same, "floor 3 layout independent of combat")

    # permadeath keeps the profile
    var p = Delve(7)
    var runs_before = p.profile.get(p.f_runs)
    var deepest_before = 0
    for _ in range(4000):
        var s = p.bot_step()
        p.act(s[0], s[1])
        if p.deaths > 0:
            break
        deepest_before = p.profile.get(p.f_deepest)
    if p.deaths > 0:
        c.ok(p.floor == 1 and p.profile.get(p.f_runs) == runs_before + 1, "death starts a new run, runs + 1")
        c.ok(p.profile.get(p.f_deepest) >= deepest_before, "deepest floor survives death")
    print("native delve seed 7 deaths", p.deaths, "floor", p.floor, "deepest", p.profile.get(p.f_deepest), p.hash())

    # save-systems: save, load into a fresh game, same hash
    var s1 = Delve(99)
    play(s1, 300)
    var data = s1.save_run()
    var s2 = Delve(1)
    s2.load_run(data)
    c.ok(s1.hash() == s2.hash(), "saved run loads to the same hash")
    print("native delve save bytes", len(data), "hash", s1.hash(), s2.hash())

    # a sweep of seeds: floors reached and deaths, one hash over all
    var h = UInt64(0)
    var floors = 0
    var deaths = 0
    for seed in range(20):
        var d = Delve(UInt64(1000 + seed))
        play(d, 400)
        floors += d.profile.get(d.f_deepest)
        deaths += d.deaths
        h = h * 31 + d.hash()
    print("native delve sweep 20 seeds x 400 turns deepest_sum", floors, "deaths", deaths, h)

    # the GameMode: one tile per press, held keys do not repeat, Space waits, R starts the next seed
    var m = DelveMode()
    var right = Intent.idle()
    right.right = 1.0
    var x0 = m.game.actors[0].x
    var t0 = m.game.turns
    m.step(right, 1.0 / 60.0)
    m.step(right, 1.0 / 60.0)
    c.ok(m.game.turns == t0 + 1, "a held key takes one turn")
    m.step(Intent.idle(), 1.0 / 60.0)
    m.step(right, 1.0 / 60.0)
    c.ok(m.game.turns == t0 + 2, "a second press takes a second turn")
    var scene = m.scene()
    c.ok(len(scene) > 100, "the scene draws the walls")
    var r = Intent.idle()
    r.restart = True
    m.step(r, 1.0 / 60.0)
    c.ok(m.seed == 2 and m.game.turns == 0, "R starts a run on the next seed")
    print("native delve mode x0", x0, "scene items", len(scene), m.hash())

    print("delve:", c.passed, "passed,", c.failed, "failed")
    if c.failed:
        raise Error("delve native test failed")

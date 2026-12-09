"""The playground's wasm entry point: the package's own exports over the engine's game seam (game/mode.mojo).

Each `@export` below is part of this package's surface. The engine supplies the game seam (`game.mode`); the arena sample game lives in `arena/`; this file decides
what the page can call. Build: `scripts/build_wasm.sh`; check: `node scripts/check_wasm.mjs`."""
from frontier.mode import FrontierMode
from frontier.world import STAT_BODIES_LIVE
from arena.arena_mode import ArenaMode
from game.intent import Intent
from delve.delve import Delve
from hop.hop import Hop
from bastion.bastion import Bastion
from lantern.lantern import Lantern


@export
def playground_arena_hash(frames: Int32) abi("C") -> UInt64:
    """Run the arena for `frames` frames with no input and return its hash, a value the page can check. 0 on failure."""
    try:
        var a = ArenaMode()
        var h = UInt64(0)
        for _ in range(Int(frames)):
            a.step(Intent.idle(), 1.0 / 60.0)
            h = a.hash()
        return h
    except e:
        print("playground_arena_hash:", e)
        return 0


@export
def playground_frontier_hash(frames: Int32) abi("C") -> UInt64:
    """Run the Frontier world for `frames` frames with no input and return its hash. 0 on failure."""
    try:
        var w = FrontierMode()
        var h = UInt64(0)
        for _ in range(Int(frames)):
            w.step(Intent.idle(), 1.0 / 60.0)
            h = w.hash()
        return h
    except e:
        print("playground_frontier_hash:", e)
        return 0


@export
def playground_frontier_bodies(frames: Int32) abi("C") -> Int32:
    """Props in the physics scene after `frames` frames: the streaming, observable without a hash."""
    try:
        var w = FrontierMode()
        for _ in range(Int(frames)):
            w.step(Intent.idle(), 1.0 / 60.0)
        return Int32(w.world.stat(STAT_BODIES_LIVE))
    except e:
        print("playground_frontier_bodies:", e)
        return -1


@export
def playground_delve_hash(turns: Int32) abi("C") -> UInt64:
    """Delve (the roguelike of #125) on seed 42, played by its bot for `turns` turns; its hash. 0 on failure."""
    try:
        var d = Delve(42)
        for _ in range(Int(turns)):
            var s = d.bot_step()
            d.act(s[0], s[1])
        return d.hash()
    except e:
        print("playground_delve_hash:", e)
        return 0


@export
def playground_hop_hash(ticks: Int32) abi("C") -> UInt64:
    """Hop (the platformer of #125) played by its bot for `ticks` ticks of 1/60 s; its hash. 0 on failure."""
    try:
        var h = Hop()
        for _ in range(Int(ticks)):
            var b = h.bot()
            h.tick(b[0], b[1], b[2])
        return h.hash()
    except e:
        print("playground_hop_hash:", e)
        return 0


@export
def playground_bastion_hash(ticks: Int32) abi("C") -> UInt64:
    """Bastion (the tower defense of #125) played by its bot for `ticks` ticks of 1/30 s; its hash. 0 on failure."""
    try:
        var b = Bastion()
        for _ in range(Int(ticks)):
            b.bot_build()
            b.step()
        return b.hash()
    except e:
        print("playground_bastion_hash:", e)
        return 0


@export
def playground_lantern_hash(steps: Int32) abi("C") -> UInt64:
    """Lantern (the visual novel of #125): `steps` choices, alternating the first and the last open one; its hash."""
    try:
        var g = Lantern()
        for i in range(Int(steps)):
            if g.st.done:
                break
            var n = len(g.options())
            g.choose(0 if i % 2 == 0 else n - 1)
        return g.hash()
    except e:
        print("playground_lantern_hash:", e)
        return 0


def main() raises:
    for f in range(1, 4):
        print("native frames", f, playground_arena_hash(Int32(f)))
        print("native frontier frames", f, playground_frontier_hash(Int32(f)), "bodies", playground_frontier_bodies(Int32(f)))
    for t in [1, 50, 400]:
        print("native game delve turns", t, playground_delve_hash(Int32(t)))
    for t in [1, 120, 700]:
        print("native game hop turns", t, playground_hop_hash(Int32(t)))
    for t in [1, 600, 2700]:
        print("native game bastion turns", t, playground_bastion_hash(Int32(t)))
    for t in [1, 3, 8]:
        print("native game lantern turns", t, playground_lantern_hash(Int32(t)))

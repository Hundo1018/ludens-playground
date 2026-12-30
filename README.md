# ludens-playground

The showcase sample for the Ludens engine: **Ludens Frontier**, a streamed world that plays in the browser (GitHub Pages).

Agents and new contributors: start at [AGENTS.md](AGENTS.md) (run `bash scripts/deps.sh`, then the engine's feature index).

This repository is a *consumer* of the engine. The engine's game seam (`game/mode.mojo`, `GameMode`) is what this package
runs games through; the engine supplies the game, this package decides the exports the page can call.

## Visual showcase

`showcase/` and `app/showcase_host.mojo`: one small scene with the engine's picture features on at once, at
`<site>/showcase/` (page: `page/showcase/`). Bodies fall onto a ramp and a pile (ludens-core rigid bodies) and every hard
impact throws sparks; two rows of PBR spheres go from smooth to rough (gold metal, red plastic); three coloured point
lights circle the pile and four glowing posts feed the bloom; smoke, embers and dust are particle emitters; the HUD is in
Traditional Chinese, drawn from the engine's SDF font (NotoSansTC, SIL OFL 1.1).

| key | switch |
|---|---|
| 1 | MSAA 4x (the renderer is rebuilt with 1 or 4 samples) |
| 2 | FXAA (off at the start: after MSAA it is not an improvement, see ludens-engine `docs/rendering-tier1.md`) |
| 3 / 4 | bloom / colour-grading LUT |
| 5 / 6 / 7 | sun shadow / seven point lights / particles |
| Space, R, H | drop ten bodies, start over, hide the HUD; a left-button drag turns the camera |

    bash scripts/build_showcase.sh                                        # build/showcase/
    bash scripts/test_native.sh tests/showcase_native.mojo                # the scene without a GPU; prints its hash
    node scripts/showcase_check.mjs <chrome> <url>/index.html?offscreen <out-prefix> 900 <native hash>
    node scripts/showcase_record.mjs <chrome> "<url>/index.html?offscreen&nohud&w=640&h=360" build/rec 90 15
    python3 scripts/frames_to_gif.py build/rec build/showcase.gif --fps 15

## Build and check

Run from the engine's wasm environment (it provides `ludens_wasm_rt`):

    bash scripts/build_wasm.sh              # build/playground.wasm
    node scripts/check_wasm.mjs <host.mjs> build/playground.wasm

`<host.mjs>` is `ludens_wasm_rt.HOST_MJS`. The check compares against the native target's output for the same sources, which
is the point: the same numbers on both targets.

## Tests

    bash scripts/test_native.sh tests/frontier_world.mojo   # the streamed world: 26 checks
    bash scripts/test_native.sh tests/loop_native.mojo      # arena and Frontier on the engine's loop: 7 checks
    python3 scripts/loop_budget.py                          # the hub's CPU per display frame, native and wasm64

## The engine's loop

The arena and the Frontier run on the engine's loop (ludens-engine #126, its `docs/game-loop.md`): `ArenaMode` and
`FrontierMode` return a 60 Hz `tick_dt` and split their frame into `begin_frame`, `fixed_tick` and `end_frame`; the
world keeps the clock (`EmbedWorld.ticks_due`), so `step` (now `run_frame` over the same calls) and
`FrameLoop.advance` give the same world hash as the games' own `update` on every frame (`tests/loop_native.mojo`: arena
5627853123485776704 and Frontier 2790934331735926103 after 600 scripted frames on all three paths). On a 144 Hz display
the interpolated camera moves in 288 of 288 walking frames (168 still without interpolation).

The hub's CPU per display frame on the loop, the Frontier walking (`FrameLoop.advance` + interpolated `items` + `camera`;
median of 3 s; world simulation only, not drawing, the town or the crowd; `scripts/loop_budget.py`, one 4-core machine):

| display Hz | native, frame with a tick | native, median frame | wasm64, frame with a tick | wasm64, median frame | frame budget |
|---:|---:|---:|---:|---:|---:|
| 60 | 0.129 ms | 0.129 ms | 0.408 ms | 0.408 ms | 16.67 ms |
| 144 | 0.130 ms | 0.007 ms | 0.192 ms | 0.017 ms | 6.94 ms |

The page host (`app/host.mojo`) runs the world through `FrameLoop.advance` and draws everything between the last two
ticks with the loop's `alpha`: the Frontier's items (blended only when the item at the same index has the same kind,
mesh and size and moved less than 2 m, because the Frontier culls by the camera), the player (from
`FrontierMode.pre_player`, kept before each tick), the knocked-down figure's bodies, the town and the step-7 crowd. The
camera keeps its offset to the drawn player, so the two never part. The town steps once per world tick and the crowd
one step per tick since its last draw (before, both stepped once a frame: 2.4 times too fast at 144 Hz). A teleport
(fast travel, the guard's reset, R) is drawn where it lands. The worker's crowd (`?crowdworker`, #146) steps once per
world tick and is drawn three ticks behind, blended between the two replies around that time. It reads nothing from the
page, so the worker runs up to 20 ticks ahead (`app/crowd_replies.mojo`, #179) and frames of 100 ms with replies 8
ticks late still finds both; if the replies do run out, the crowd waits and then plays at up to twice the speed until it is back
(`scripts/crowd_reply_check.mjs`). The
skinned poses (#146) are sampled between the two 30 fps clip frames around the clock (ludens-engine `pose_palette_at`
/ `pose_palette_blend`): the two Foxes, CesiumMan, the crowd (the palette table still keys on the whole frame; the
fraction is the same for every member), the foot-IK pair, and the town, whose shown pose is blended between the tick
before and the latest tick. `?nointerp` draws the latest tick as it is and holds the clip frame; `?fixeddt=<hz>`
advances every frame by 1/hz s.

`scripts/interp_check.mjs` (headless Chrome, SwiftShader, `?offscreen&bench&fixeddt=144`, W held, 300 frames per
case, 2026-12-14, 4-core container; `w` is the worker's crowd). A pose counts as still when its palette (the three
characters' hash; the crowd's, the town's and the IK pair's sums) equals the previous frame's; the crowd's is counted
only in frames that draw a member:

| crowd | camera or player still, off / on | crowd still, off / on | characters' pose still, off / on | town / IK pose still, off / on | crowd pose still, off / on |
|---:|---:|---:|---:|---:|---:|
| 0 | 175 / 0 of 300 | - | 237 / 0 of 300 | 175, 238 / 0, 0 of 300 | - |
| 100 | 175 / 0 | 175 / 0 | 237 / 0 | 175, 238 / 0, 0 | 230 of 262 / 0 of 262 |
| 2,000 | 175 / 0 | 175 / 0 | 237 / 0 | 175, 238 / 0, 0 | 230 of 262 / 0 of 263 |
| 100w | 175 / 0 | 178 / 0 | 238 / 0 | 175, 238 / 0, 0 | 225 of 260 / 0 of 263 |
| 2,000w | 175 / 0 | 183 / 0 | 237 / 0 | 175, 238 / 0, 0 | 226 of 262 / 0 of 263 |

Before the worker ran ahead (#179), a reply three ticks late left 2,000w still in 2 of 300 frames, later carried on.

The page's clock has 100 µs steps (it is not cross-origin isolated), so the median is 0 and the means are counts of
frames that crossed a step: read them as below 0.1 ms a frame, against a 6.94 ms frame at 144 Hz.

## Status

- Working: an outside package builds a wasm module with its own `@export`s over the engine's seam (`app/main.mojo`).
- The streamed world (`frontier/`, moved from ludens-engine): its logic, HUD and wrapper, with a native test (26 checks) and wasm exports (`playground_frontier_hash`, `playground_frontier_bodies`), numbers equal on both targets.
- Not yet: the page for the Frontier, the browser check, the asset pipeline.

See `docs/PLAN.md` (the governing plan; `docs/frontier_plan.md` is its history), `docs/asset-policy.md`, `docs/engine-audit.md` and `docs/reference-baselines.md`.

## Licence

Code: see `LICENSE` (to come; awaiting a decision). Assets: per-asset, see `assets/CREDITS.md` (to come).

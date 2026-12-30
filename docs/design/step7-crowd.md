# Step 7: crowd (2026-11-14)

Source: `docs/PLAN.md` step 7 ("Entities through `ecs.World`, flow field for movement, instanced skinned draws, HUD switch
between backends. Count from a measured budget, not a promise.").

## Built

- Entities: `app/crowd.mojo`. Members are ecs entities (`CrowdPos`, `CrowdPhase`) in a `SparseSetBackend` world and a
  `NaiveBackend` world. The live one is stepped and drawn; the HUD switch rebuilds the other from it.
- Movement: the engine's `FlowField` (ludens-core `nav/path.mojo`) over a navmesh baked from the arena's floor (the arena's
  bake settings), goal at the centre; members stop within 0.6 m. One `FlowField.build` per crowd. (Since W4 a loop of four corners; since
  #183 lanes and separation, below.)
- Instanced skinned draws: one CesiumMan instance per member, each at its own clip phase; one palette per member in the
  palette buffer (`skin_draw.mojo`).
- HUD (page): a crowd button adds 64 members or removes them (off by default); a backend button flips the live backend.
- `tests/crowd_native.mojo`: 5/5. Members walk toward the goal (mean distance drops by over 1 m in 300 ticks); the two
  backends agree exactly after 300 ticks; a switch at tick 150 leaves the result unchanged.
- `host_check`: a 20-member crowd is built, the switch goes naive then sparse-set, and the crowd is removed.

## Frame-time measurement (GPU-inclusive, 2026-11-14)

Device: headless Chrome, SwiftShader (software Vulkan-class WebGPU), canvas 1280 x 720, frame rate uncapped
(`--disable-gpu-vsync --disable-frame-rate-limit`), the page in bench-draw mode (`?offscreen&bench=1`: the whole scene is
drawn into an offscreen target every frame, no readback).

Method (`GPU_SYNC=1` in `scripts/crowd_bench.mjs`): the WebGPU queue is reached through the page's runtime handle table
(`window.host.wrt`, handles of kind `queue`). A sample is the time between successive `GPUQueue.onSubmittedWorkDone()`
resolutions, divided by the number of frames rendered in between. A completion waits for all work queued before it, so once
the queue is saturated the sample is the GPU's time per frame.

| extra members | GPU time per frame, median (samples) |
|---:|---|
| 0 | 17.58 ms (5 samples; the earlier 5 samples gave 17.46 ms median) |
| 160 | not obtained: the frame loop stalled under GPU backpressure; no sample completed in several minutes |
| 213 | not run (depends on 160) |

Reading:

- The scene without any members takes 17.5 to 17.6 ms of GPU time per frame on this device. That is over the 16.7 ms
  budget before any member is added. The rule "largest count whose GPU-inclusive median stays under 16.7 ms" therefore
  has no passing count on this device: **no crowd budget exists on this device** (measured).
- The earlier draw-mode interval (17.2 ms at 0 members) matches this GPU time, which suggests the free-running frame interval
  was limited by the GPU, not by the display.
- The crowd's own cost is not measured. The 160-member frame does not complete a sample under this method, so no statement
  about the crowd's marginal cost is made.

## Earlier numbers that are not valid

An earlier table (median 16.4 to 17.0 ms, budget 160) was taken with the frame rate held at the display's 60 Hz clock, and
without the scene drawing: those frames were not GPU-bound. The vsync-capped medians cannot separate counts, and the
budget derived from them was a post-hoc choice. Both are withdrawn. The uncapped table above replaces them.

Frame-rate flags: `--disable-gpu-vsync --disable-frame-rate-limit` took the baseline from 16.7 ms to 6 ms in the
non-drawing mode, so they do lift the cap. In the drawing mode the base scene is what dominates.

## Not measured

- The crowd's marginal GPU cost (the 160-member frame did not complete a sample; the cause, a stall under backpressure, is
  not diagnosed).
- A real GPU. This is a software rasteriser; a GPU would be a different budget.

## Open decisions

- Whether the crowd should use a GPU-side flow field or stay on the CPU: the CPU part is ECS plus the palette builds, and
  its cost is not separated from the scene in the measurement above.

## Frames issued by the bench (2026-12-15, #142)

Chrome schedules frames on its own 60 Hz clock whatever `--disable-gpu-vsync --disable-frame-rate-limit` say. On
2026-12-15 every configuration tried gave about 17 ms per frame at every count: headless and headed Chrome 158, SwiftShader,
and an RTX 3060 laptop (on the 60 Hz display and on the 144 Hz panel). So the rule above could not pass on any device.
`BEGIN_FRAME=1` in `scripts/crowd_bench.mjs` runs chrome-headless-shell with `--enable-begin-frame-control
--run-all-compositor-stages-before-draw`. It creates the page's target under begin-frame control and issues
`HeadlessExperimental.beginFrame` back to back. The `GPU_SYNC` and `SYNC` timing stay as they are; only the frame clock
changes. In this container (SwiftShader, `NO_BENCH=1`, count 0, 30 samples) the median gap between frames went from
16.60 ms (Chrome's clock) to 6.10 ms (begin frames). `GPU_FLAGS` replaces the software adapter flags on a GPU device. The
script prints an `ADAPTER` line, so a run on a software adapter is visible.

## Members keep apart (2026-12-30, #183)

Before: one `FlowField` per route corner, and a member took the next corner within 0.6 m of a point. After a round everybody
was on one line and walked through the others. ludens-core's ORCA (`nav.crowd`) on the same four points keeps them apart but
jams: with 2,000 members 1,355 barely moved, at 10.6 ms a tick (native).

Now (`app/crowd.mojo`):

- The corners are areas. The loop is a band of lanes round the 12 m square, 5 m wide for a small crowd and wider for a large
  one (2,000 members use all but the middle 8 m, where the player starts). A member keeps to a lane and is at a corner when it crosses the diagonal there.
- `LoopFlow` is one sampled direction field for all lanes. Near a pillar the lanes bend round it (the obstacle rule of curl
  noise, Bridson, Hourihan and Nordenstam 2007).
- Members nearer than 0.7 m push each other away, found with a uniform grid (`spatial/cell_sort.mojo`). All pushes use the
  positions before the tick, so the order of the entities, and with it the backend, changes nothing.
- Walking speed stays the limit: the sum of way and push is cut to 1.4 m/s.

| members, 40 s | neighbour within 0.3 m, before (at 40 s) | after (worst second) | barely move, after (worst of the last 20 s) | ms a tick in wasm64, before | after |
|---:|---:|---:|---:|---:|---:|
| 64 | 13 | 0 | 0 | 0.004 | 0.011 |
| 200 | 135 | 0 | 0 | 0.011 | 0.035 |
| 500 | 485 | 0 | 0 | 0.028 | 0.090 |
| 2,000 | 1,997 | 0 | 1 | 0.111 | 0.453 |
| 4,096 | not measured | 53 | 4 | 0.229 | 1.301 |

"Barely move" is less than 0.7 m in a second (a walker makes 1.4 m). The step was timed in Node 24, 2,400 ticks, median of 3
runs. `tests/crowd_native.mojo` checks the limits of #183 (1 % and 5 %) at 2 to 2,000 members (2 % at 4,096), and that nobody
barely moves for 5 s in a row and the crowd makes 1.25 m/s on average.

Limits: 0.3 m between centres is not 0.5 m, the width of two bodies. At 2,000 members the least distance is 0.34 m, so arms and
shoulders can still touch, most often between the two pillars near (5, 13). Two pillars on the route with 2.5 m or less between them trap
members (measured in review); the hub has no such pair.

Not done: a member slowed by others still plays the walk at full speed, so its feet slide (new: before, nobody was slowed);
and members do not turn to where they walk (so since step 7).

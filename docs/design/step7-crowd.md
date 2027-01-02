# Step 7: crowd (2026-11-14)

Source: `docs/PLAN.md` step 7 ("Entities through `ecs.World`, flow field for movement, instanced skinned draws, HUD switch
between backends. Count from a measured budget, not a promise.").

## Built

- Entities: `app/crowd.mojo`. Members are ecs entities (`CrowdPos`, `CrowdWalk`, `CrowdMember`, `CrowdRoute`) in a `SparseSetBackend` world and a
  `NaiveBackend` world. The live one is stepped and drawn; the HUD switch rebuilds the other from it.
- Movement: the engine's `FlowField` (ludens-core `nav/path.mojo`) over a navmesh baked from the arena's floor (the arena's
  bake settings), goal at the centre; members stop within 0.6 m. One `FlowField.build` per crowd. (Since W4 a loop of four corners; since
  #183 lanes, avoidance and headings, below.)
- Instanced skinned draws: one CesiumMan instance per member, in one of the walk's shared poses (`app/gait.mojo`, below).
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
- What a member does about the others is the next section's.
- Walking speed stays the limit.

The first version pushed members nearer than 0.7 m apart (4 m/s x (1 - d / 0.7 m) from each, added to the way, cut to 1.4 m/s):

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

## Who walks where they look, and how they avoid each other (2027-01-01, #183)

The owner saw two faults in the page: most members walked sideways, and their feet slid. Neither came from the avoidance.
Every member was drawn with the same rotation (so since step 7), and the walk was played by the clock whatever a member did.

**Heading.** A member carries its velocity and its heading (`CrowdWalk`). The avoidance says which velocity it wants; it turns
towards that by at most 180 degrees a second and walks forwards only, as fast as the wanted velocity goes that way. 180 degrees
a second is the peak of healthy adults who turn round while walking (181.6 +- 30.0, Sensors 22 (2022) 9322,
doi 10.3390/s22239322). Walking forwards only follows Arechavaleta, Laumond, Hicheur and Berthoz (doi 10.1007/s10514-007-9075-2):
people's ways over a floor are those of a body that moves along its heading. The town's residents already had headings (motion
matching); both now draw through one function (`standing` in `app/host.mojo`).

**Stride** (`app/gait.mojo`). The walk clip's own planted foot says how far the body goes from frame to frame; a member shows the
frame that belongs to the way it has walked (distance matching). The way is taken from the drawn positions, so it also holds
between ticks, and in the Worker's crowd. Of the three looping walks the page takes the one made for the speed nearest 1.4 m/s.
160 poses of it are shared, about 1 cm of way apart.

Measured on the drawn vertices with `scripts/crowd_walk_check.mjs` (300 frames; SwiftShader; CesiumMan's own walk clip stood in
for the page's, which this container cannot download). CI has the page's own walk, a recording of a person whose planted foot is
not quite still: 0.13 m/s in the median, 0.24 for 95 %:

| | 64 members, before | now | 2,000 in the Worker, before | now |
|---|---:|---:|---:|---:|
| planted foot slides, median | 1.80 m/s | 0.06 | 1.64 m/s | 0.06 |
| 95 % within | 2.18 m/s | 0.11 | 2.44 m/s | 0.12 |
| faces within 15 degrees of its way | 2 % | 100 % | 22 % | 100 % |

**Avoidance.** Six methods on the same lanes, from the same starts, with the same heading rule (`benchmarks/crowd_methods.mojo`):
the first version's push; `Orca`, `SampledRvo` and `SocialForce` of ludens-core; the power law of the time to collision
(Karamouzas, Skinner and Guy, PRL 113, 238701, 2014); and the heuristic of Moussaid, Helbing and Theraulaz (PNAS 108, 2011).

- Settings: 40 random ones per method and 34 more near its six best, on four scenes (200, 2,000 and 4,096 members among the hub's
  pillars, 2,000 among six others). A setting must keep the limits of `tests/crowd_native.mojo`; among those that do, the
  smaller share of members with a visible fault in the worst scene wins: nearer than 0.5 m, barely moving, against the lane, turning
  at once. The numbers of `SocialForce` are round ones near the best (tau 0.2 s, a 4 m/s2, b 0.1 m, neighbours within 0.9 m, 8 at most).
- In all four scenes the limits held for 33 of 74 settings of `SocialForce`, 26 of 74 of the push, and none of the other four methods'.
- Then the chosen settings on 30 scenes: 64, 200, 500, 2,000 and 4,096 members, each on the hub, on the hub from moved starts, without
  pillars, and on three random layouts, two of them not used for the settings. 120 s each, the last 60 s count. "Worst" is the worst second of the six scenes.

| method | members | < 0.3 m, worst | < 0.5 m | < 0.5 m, worst | barely move, worst | longest | m/s | sudden turns | ms a tick, wasm64 |
|---|---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| SocialForce | 200 | 0.0 % | 0.0 % | 1.0 % | 0.0 % | 0 s | 1.381 | 0.00 % | 0.05 |
| SocialForce | 2,000 | 0.0 % | 1.5 % | 5.2 % | 0.1 % | 1 s | 1.371 | 0.01 % | 0.94 |
| SocialForce | 4,096 | 0.0 % | 25.1 % | 40.8 % | 0.7 % | 16 s | 1.342 | 0.04 % | 3.03 |
| SocialForce, best of the search | 200 | 0.0 % | 0.0 % | 1.5 % | 0.0 % | 0 s | 1.381 | 0.00 % | 0.14 |
| SocialForce, best of the search | 2,000 | 0.0 % | 1.7 % | 5.7 % | 0.1 % | 1 s | 1.370 | 0.01 % | 2.74 |
| SocialForce, best of the search | 4,096 | 0.0 % | 27.5 % | 42.7 % | 0.5 % | 13 s | 1.346 | 0.02 % | 8.24 |
| push, as in the first version | 200 | 0.0 % | 0.0 % | 0.0 % | 0.5 % | 1 s | 1.383 | 0.00 % | 0.03 |
| push, as in the first version | 2,000 | 0.0 % | 1.2 % | 4.4 % | 0.3 % | 6 s | 1.365 | 0.02 % | 0.51 |
| push, as in the first version | 4,096 | 1.2 % | 25.7 % | 38.0 % | 0.9 % | 17 s | 1.331 | 0.06 % | 1.78 |
| push, best of the search | 200 | 0.0 % | 0.0 % | 0.0 % | 0.0 % | 0 s | 1.388 | 0.02 % | 0.03 |
| push, best of the search | 2,000 | 0.0 % | 0.7 % | 3.4 % | 0.4 % | 5 s | 1.373 | 0.07 % | 0.45 |
| push, best of the search | 4,096 | 1.6 % | 16.5 % | 30.1 % | 1.3 % | 35 s | 1.323 | 0.27 % | 1.47 |
| ORCA | 200 | 0.0 % | 38.6 % | 54.0 % | 0.0 % | 0 s | 1.398 | 0.00 % | 0.13 |
| ORCA | 2,000 | 0.0 % | 64.2 % | 70.7 % | 0.2 % | 3 s | 1.393 | 0.02 % | 2.75 |
| ORCA | 4,096 | 0.1 % | 94.2 % | 96.0 % | 23.7 % | 57 s | 1.288 | 0.84 % | 9.86 |
| power law | 200 | 0.0 % | 39.0 % | 55.5 % | 0.0 % | 0 s | 1.385 | 0.36 % | 0.18 |
| power law | 2,000 | 0.0 % | 51.7 % | 67.8 % | 0.8 % | 4 s | 1.366 | 2.04 % | 2.66 |
| power law | 4,096 | 1.7 % | 71.3 % | 77.2 % | 11.7 % | 83 s | 1.254 | 14.80 % | 8.61 |
| heuristic | 200 | 0.0 % | 0.0 % | 0.0 % | 1.0 % | 4 s | 1.396 | 0.26 % | 0.31 |
| heuristic | 2,000 | 0.0 % | 0.1 % | 0.6 % | 23.4 % | 90 s | 1.290 | 1.07 % | 4.53 |
| heuristic | 4,096 | 0.0 % | 0.3 % | 0.8 % | 93.5 % | 120 s | 0.230 | 2.24 % | 8.97 |
| sampled RVO | 200 | 1.0 % | 6.2 % | 13.5 % | 2.0 % | 11 s | 1.393 | 1.06 % | 0.27 |
| sampled RVO | 2,000 | 7.8 % | 17.4 % | 26.5 % | 15.6 % | 105 s | 1.315 | 5.17 % | 3.82 |
| sampled RVO | 4,096 | 51.1 % | 72.3 % | 78.6 % | 69.4 % | 120 s | 0.709 | 13.29 % | 8.62 |

Settled: for `SocialForce` and the push, seconds 60 to 90 and 90 to 120 differ by at most 0.6 points in "nearer than 0.5 m", 0.03
points in "barely move" and 0.003 m/s. All five sizes, every column: `python3 scripts/crowd_methods.py table`.

What decided:

- ORCA, the power law, the heuristic and sampled RVO fail the limits in a large crowd (ORCA already did on the old four points).
- The push and `SocialForce` are close at 2,000 members and fewer. The push takes half the time and, with new numbers (7.9 m/s, 0.6 m),
  leaves fewer members nearer than 0.5 m at 4,096 (16.5 against 25.1 %). `SocialForce` leaves at most 2 of them nearer than 0.3 m, which is
  what #183 limits (1.6 % with that push, 1.2 % with the first one), half as many that barely move, and a seventh of the sharp turns. It
  starts from a member's last velocity, and it is ludens-core's, tested there and not a second copy here.

Tried and not kept: weighting neighbours behind less than those ahead, as Helbing's later models do (weight 0.5: 62 % of 4,096
members barely moved; 0.1: 85 %, because everybody brakes for those ahead); lanes that bend round a pillar from 7 m instead of
5 m, and a stronger way off it. A steeper force (a 8 to 12) leaves fewer nearer than 0.5 m (20.6 to 23.5 %), but at 4,096 somebody
then stands at a pillar for 31 to 51 s; with a 4 nobody on the hub stands for more than 3 s.

**Two faults of the lanes, found by the comparison.** With every method somebody could stay before a pillar for the whole run, turning
on the spot, even among 64 members. Two pillars within 10 m of each other blended the lanes so that they ended at a pillar's side;
now each pillar alone decides on its own edge (a weighted mean). And a member whose lane ended at a pillar was led to the place
where the ways part; no lane is nearer than 0.3 m to such a one now. A start spot inside a wide pillar, where the navmesh has
floor too, held its member for good; such spots are left out.

Limits: at 4,096 members a pillar 1.1 to 2 m wide still holds somebody at its front for up to 16 s; the hub's are 1 m wide. 0.3 m
between centres is not 0.5 m, the width of two bodies: shoulders can still touch in the densest place, between the two pillars
near (5, 13).

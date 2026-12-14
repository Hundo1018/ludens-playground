# Five games built through the external-skill router (#125, #131)

Acceptance of ludens-engine #257: each game started from one Chinese prompt. The prompt hook
(`scripts/skill_hook.py`, the same for Claude Code, Codex and Gemini CLI) routed it to external skills pinned in
ludens-engine `docs/external-skills.toml`, and the game was written through the `ludens` rows the hook printed. The
four games share no genre, no core loop and almost no engine module. A fifth, Ember (#131, the last section), was
built to use as many of the routed skills as one game can.

## What the hook gave each prompt

Measured with engine 1865d4d, a warm skill cache (`LUDENS_SKILL_CACHE`), one new session per prompt.

| Game | Prompt | Skills (all @38c4a02) | Context | ludens / game / gap rows | Time |
|---|---|---|---|---|---|
| Delve | 做一款回合制肉鴿：永久死亡、用種子隨機生成地牢、存檔保留解鎖 | roguelike, procedural-gen, save-systems | 3,003 B | 16 / 5 / 3 | 0.094 s |
| Hop | 做一款平台跳躍：土狼時間、二段跳、跳躍緩衝、落地時畫面震動和停頓 | platformer, game-feel | 2,484 B | 13 / 4 / 4 | 0.091 s |
| Bastion | 做一款塔防：敵人按波次沿路徑前進，玩家放置防禦塔 | tower-defense, game-ai | 2,305 B | 9 / 3 / 5 | 0.091 s |
| Lantern | 做一款視覺小說：分支對話、旗標、存檔與讀檔 | save-systems, visual-novel, dialogue-systems | 3,191 B | 18 / 3 / 5 | 0.093 s |

## The games

| Game | Code | Engine and core modules used | Written in the game | Gaps hit |
|---|---|---|---|---|
| Delve, turn-based roguelike | `delve/`, `tests/delve_native.mojo` | core `procedural.levelgen` (`bsp_rooms`, `Grid.reachable`), `scheduler.rng` (`SplitMix64`, `Pcg32`), `gameplay.inventory` (`LootTable`, `Inventory`), `gameplay.flow.Flags`, `gameplay.save` | sub-seed per floor and purpose, energy turn order, permadeath with a kept profile | core #174: no grid A* or field of view (BFS stand-in, monsters see by distance) |
| Hop, side-scrolling platformer | `hop/`, `tests/hop_native.mojo` | core `gameplay.movement` (`Mover`: coyote, buffer, jump cut, double jump), `gameplay.combat.HitStop`; engine `game.camera_shake.CameraShake` | level, bot, landing feel thresholds | core #173 (no plane constraint: z reset each tick), #175 (wall jump), **#185** (new, below) |
| Bastion, grid tower defense | `bastion/`, `tests/bastion_native.mojo` | engine `game.table` (tower and wave tables with schemas); core `scheduler.timers.TimerHeap`, `ai.steering.follow_path` | targeting "first", economy, placement rules | core #174: no grid path or occupancy (BFS stand-in; a tower that cuts the last path is refused) |
| Lantern, visual novel | `lantern/`, `tests/lantern_native.mojo` | engine `game.dialogue_text.parse`, `game.dialogue_check.check_dialogue`; core `gameplay.dialogue`, `gameplay.flow.Flags`, `gameplay.save` | the script, read-line marks | engine #216 (typewriter, backlog, skip-read); #304 fixed by #308 |

Each game also has a `GameMode` (`<game>/mode.mojo`) and a wasm export `playground_<game>_hash`.

## Art: one style per game

Each game is drawn as 2D sprites through ludens-engine's `SpritePass` on its own page (`page/games/`, host
`app/games_host.mojo`, built by `scripts/build_games.sh`, part of the site as `games/`). The art is CC0, from
`assets/manifest.toml`, packed by `scripts/game_art.py` into one `.latlas` per game; `<game>/art.mojo` turns the game state
into sprites and 2D lights in the engine's `Scene2D` through the `GameMode` hooks `sprite_atlases` and `scene2d`
(ludens-engine #307); `games2d/draw2d.mojo` holds the helpers the four share.

| Game | Style | Source (CC0) | Atlas | What the code adds |
|---|---|---|---|---|
| Delve | 32 px pixel art, dark dungeon | Dungeon Crawl Stone Soup tiles | 256 x 256, 23 frames, nearest sampling, snapped | a light on the player that reaches the sight radius, torches on some walls (5-frame flicker, each a light), walls only at floor edges |
| Hop | flat cartoon side view | Kenney, Platformer Art Complete Pack | 1024 x 512, 33 frames | sky and clouds on parallax layers, plants on platforms, 11-frame walk, jump frame, facing, flag animation, landing shake |
| Bastion | flat top-down | Kenney, Tower Defense (top-down) | 512 x 256, 20 frames | road along the current path, turrets turned toward their target (64 directions from core's sine and cosine), muzzle flash, soldiers facing where they walk |
| Lantern | painted visual novel | MadameBerry, Visual novel style characters; andersen, Lighthouse background | 2048 x 1024, 14 frames | Mira as four layers at one pivot (skin, outline, face, hair), a face per section, moonlight, lamp light, dark night, dawn and fog as 2D light and an overlay |

Checks: `tests/games_art_native.mojo` (22 checks: frames exist by name, sprite counts per cell and tower, faces per
section, lights per torch) and its hashes in `check_parity.sh` (`native game <game>_art`); `scripts/games_check.mjs`
in headless Chrome captures two moments of each game and requires more than 200 colours per picture and more than half
of the pixels to differ between any two games (measured: 95.7 % to 100 %).

## Measured

Native tests (`bash scripts/test_native.sh tests/<game>_native.mojo`):

| Game | Checks | Numbers |
|---|---|---|
| Delve | 10 passed | 200 of 200 seeds give a floor where every cell is reachable; 20 seeds x 400 turns: deepest floors sum 65, 53 deaths; a 570-byte save loads to the same hash |
| Hop | 8 passed | reach 5.33 m with one jump, 7.06 m with two; widest gap 6.2 m; coyote press 3 ticks late jumps, 12 does not; the bot finishes at tick 669 with one hard landing (trauma 0.658) |
| Bastion | 8 passed | no towers: 10 leaks by wave 2; the bot's 12 towers hold 5 waves, 52 kills, 0 leaks, 406 shots |
| Lantern | 121 passed | 64 pick sequences all end: 12 keeper, 12 boat, 40 fog endings; a save after three steps resumes the same line |

`bash scripts/check_parity.sh`: 12 new lines (`native game <name> turns N <hash>`, three per game) equal on native and
wasm64, besides the arena and Frontier lines.

## What the acceptance found

| Finding | Where | Done |
|---|---|---|
| A capsule rising while it pushes into a wall stops rising: 1.55 m against 2.22 m for the same jump | ludens-core #185 | Hop works around it (`WALL_STALL`); gap row added to the index |
| `check_dialogue` reports two choices with complementary conditions (`>= 2`, `< 2`) as a stuck node | ludens-engine #304 | fixed in #308; Lantern's test now expects no issue, the gap row became a `maps` row |
| The index sent tile-grid A*, flow fields and connectivity to `nav.path` `GridAStar` / `FlowField`, which need a NavMesh | ludens-engine #303 | rows now point at `procedural.levelgen Grid` and gap core #174 |
| The index said Ludens reads no Ink or Yarn; `scripts/dialogue_import.py` converts both (and Twee) | ludens-engine #303 | rows now name `game.dialogue_text`, `game.dialogue_check` and the importer |
| `Intent` has the jump press but not its release, so `HopMode` holds a jump for 12 ticks; a short hop needs `step_input` | this repo | noted in `hop/mode.mojo` |

## Ember: one game through eleven routed prompts (#131)

Ember is a side-scrolling action roguelite: a run of 7 rooms (2 shrines, 4 fights, the seraph), pixel-art characters
as 2D sprites in a lit 3D hall. The genre was chosen because it is the one where the most routed skills apply at
once: a seeded run and permadeath (roguelike, procedural-gen), a jump and a dash (platformer), hits that must be felt
(game-feel, vfx), enemies with states and a boss with phases (game-ai), a profile that outlives the run
(save-systems), a keeper who talks (dialogue-systems), many positioned sounds over music (audio-design), a lit scene
with a post chain (shader-programming), pixel art from packs (create-game-assets), a room camera (camera-systems)
and three kinds of controller (input-systems). A turn-based or top-down game would have dropped the platformer,
camera and most of the game-feel rows.

`python3 build/deps/ludens-engine/scripts/external_skills.py route "<prompt>"` at engine a7ebde2:

| Prompt | Skills | Context | ludens / game / gap rows | Used in |
|---|---|---|---|---|
| side-scrolling action roguelite with procedural rooms and permadeath | gamedev/roguelike, gamedev/procedural-gen | 1,492 B | 11 / 4 / 3 | `ember/level.mojo` (sub-seed per room, `Pcg32`, reachability checked by the test), `gameplay.inventory.LootTable` for the boons |
| platformer movement coyote time double jump dash | gamedev/platformer | 1,007 B | 7 / 2 / 4 | `gameplay.character2d` over `physics2d` tiles, `gameplay.jump_feel` (coyote, buffer, jump cut, double jump) |
| game feel hit stop screen shake juice particles vfx | gamedev/game-feel, omer/vfx-realtime | 1,898 B | 16 / 4 / 1 | `ember/stage.mojo`: `game.feel.TimeControl` (hitstop, slow motion), `game.camera_shake`, rumble patterns, `game.particles` |
| enemy ai state machine boss patterns | gamedev/game-ai | 644 B | 6 / 1 / 1 | `procedural.fsm` per enemy, three kinds and the seraph's two phases |
| save system profile meta progression | gamedev/save-systems | 559 B | 5 / 1 / 0 | `gameplay.save` sections; the page keeps the bytes in `localStorage` |
| dialogue system npc branching choices | gamedev/dialogue-systems, gamedev/game-ai | 1,484 B | 13 / 2 / 2 | `ember/keeper.mojo`: `game.dialogue_text.parse`, `gameplay.dialogue`, `gameplay.flow.Flags`, checked by `check_dialogue` |
| audio design sound effects music mixing spatial | gamedev/audio-design | 1,464 B | 10 / 3 / 1 | `ember/sound.mojo` (`game.cue` events with pitch and gain ranges), the host's `Mixer`: two buses, ducking, reverb, positioned voices, three streamed tracks and a four-layer loop for the fight rooms whose layers follow the fight (`Ember.intensity`, the engine's `Music`, each change on the next bar line) |
| shader post processing bloom lighting | gamedev/shader-programming, cloudai/threejs-lighting, cloudai/threejs-postprocessing | 14,736 B | 22 / 5 / 3 | `app/ember_host.mojo`: shadow pass, 16 point lights, volumetric fog, bloom, a grading LUT, the game's own `Style` stage |
| pixel art sprites atlas game assets | gamedev/create-game-assets | 1,901 B | 9 / 6 / 3 | `scripts/ember_art.py` (one `.latlas`, 86 frames), `game.sprites`, `game.lights2d` |
| camera follow look-ahead room bounds | gamedev/camera-systems | 1,277 B | 9 / 4 / 0 | `game.camera2d.Camera2D` (dead zone, look-ahead, room bounds) drives the 3D camera |
| input buffering gamepad rebinding touch | gamedev/input-systems | 454 B | 5 / 0 / 0 | `game.controls` action map; keyboard, gamepad and an on-screen pad in `page/ember/ember.js` |

How it is put together:

- **Two ECS worlds** (core `ecs`: `World`, sparse backend, `CommandBuffer`, relations). The rules' world
  (`ember/ember.mojo`) holds enemies, fireballs and embers as entities with `Place`, `Foe`, `Health`, `Shot`
  components; its systems are queries, and what dies is despawned through a command buffer. The stage's world
  (`ember/stage.mojo`) holds what is only seen: torches, hanging lamps, banners, rubble, flashes, each with a `Spot`
  and optionally a `Glow`, `Swing` or a lifetime. The rules never read the stage, so the game's hash is the same
  with or without a picture.
- **2D in 3D**: the hall (walls, floors, windows, columns, lamps on chains, rubble) is 3D items with triplanar
  textures, the moon as the shadowed directional light and up to 16 point lights; the characters, shots and
  foreground columns are sprites drawn by `SpritePass` after the 3D passes with 2D lights taken from the same
  torches; particles are drawn after the sprites.
- **Events to feel**: the rules emit 30 kinds of event; `Stage.on_event` turns each into hitstop or slow motion,
  shake, a rumble pattern, particles, a light flash, a lens value and a positioned sound.
- The HUD and the keeper's lines are Traditional Chinese (Noto Sans CJK subset, as the Frontier page).

Assets, all CC0 (`assets/manifest.toml`): Gothicvania Church by Luis Zuno (characters, enemies, the column), 5
Action Chiptunes by Juhani Junkala (the altar, boss and ending music), Glitch Stairs by inthepixel (the loops behind the
fight rooms' layered music), 512 Sound Effects by Juhani Junkala (28 clips), RPG Sound Pack by artisticdude (13 clips).

Layered music (#131, 2026-12-14). Until then the "layered music" of the issue was five tracks switched by room. Now the
fight rooms play one loop of four layers (chords, drums and bass, melody, flute; eight bars at 100 BPM, 846,336 frames
each, FLAC so the layers stay sample-aligned) through the engine's `Music`. `Ember.intensity` gives the fight level:
0 no enemy alive, 1 enemies alive and none fighting, 2 one or two fighting, 3 three or more, or any fighting at one
heart. Level 0 sounds the chords alone, each level adds one layer, and the deeper rooms never go under level 1. A change
waits for the next bar line (2.4 s). Measured: `tests/ember_native.mojo`, the bot's 3,600-tick run spends 1,393 / 162 /
1,358 / 687 ticks at levels 0 to 3 with 22 changes; `scripts/ember_check.mjs` on SwiftShader, 60 samples every 30 ticks:
55 on the loop, four different sets of layers (1, 2, 3 and 4 layers), after a level holds for seven samples the
layers match it in 18 of 18, and the music applied 15 bar-quantized changes. The full four-layer mix measures rms 0.335
(the streamed tracks 0.23 to 0.34), the chords alone 0.129.

### Measured

`tests/ember_native.mojo`: 24 checks pass. The bot's run of 1,800 ticks reaches room 4 with 15 kills; the rules'
world peaks at 6 enemies, 8 fireballs and 9 embers; the mode advances the rules 1,643 ticks in 1,800 real ticks
(the rest is hitstop and slow motion), starts 244 sounds and 63 rumbles. `native ember hash 12393345921749322645`
equals `ember_hash(42, 1800)` of the wasm64 module (2,924,327 bytes, 51 exports); `check_parity.sh` adds three
`native game ember turns N` lines (1, 600, 1800 ticks), equal on native and wasm64.

`scripts/ember_check.mjs` in headless Chrome (SwiftShader, 1280 x 720), all checks pass:

| tick | room | ECS rules | ECS stage | particles | 3D items | sprites | point lights | 2D lights | draw calls | triangles | colours |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 40 | 0 | 0 | 8 | 116 | 47 | 9 | 6 | 6 | 8 | 4438 | 3163 |
| 420 | 1 | 7 | 30 | 714 | 149 | 39 | 14 | 13 | 9 | 17944 | 5861 |
| 700 | 1 | 3 | 31 | 997 | 150 | 30 | 14 | 12 | 9 | 18306 | 5101 |
| 1100 | 1 | 5 | 24 | 1017 | 146 | 32 | 13 | 7 | 9 | 16402 | 5575 |
| 1500 | 2 | 9 | 37 | 774 | 144 | 36 | 14 | 10 | 11 | 18252 | 4984 |
| 2000 | 4 | 13 | 28 | 504 | 142 | 42 | 16 | 15 | 19 | 16384 | 4466 |
| 2600 | 4 | 8 | 24 | 973 | 132 | 35 | 16 | 13 | 15 | 12522 | 3846 |

("colours" counts distinct 15-bit colours in the picture.) Each of the nine effect switches (fog, bloom, grade,
shadow, point lights, particles, 2D lights, lens, sprites) changes more than 200 pixels of the same tick's picture
when turned off; two pictures of the held game are identical. Pixels changed of 921,600: fog 306,664, bloom 58,029, grade 130,311, shadow 904,489, point lights 501,839,
particles 3,015, 2D lights 4,424, lens 151,989, sprites 191,751. The mix over 63.3 s of the bot's play: peak
0.757 before the host's soft knee at 0.8, RMS 0.0843 left and 0.0839 right, left and right differ. A 1,064-byte save
loads back to the same state. One capture costs a median of 7,205 ms on the software rasteriser, so the frame rate
on a GPU is not measured here.

### What Ember found

| Finding | Issue |
|---|---|
| The HUD's rectangles are drawn without blending (`app/hud.mojo`), so a translucent full-screen fill is opaque: the end screen was black. Ember darkens in its lens stage instead | ludens-engine #320 |
| A game that wants its own passes, lights, atmosphere, post settings, particle systems, music streams, buses and reverb must write a whole host (`app/ember_host.mojo`, 943 lines): `GameMode` has no hooks for them | ludens-engine #321 |
| Sprites are drawn after the 3D passes with no depth test, and the fog is composited as if they were at the wall behind them, so a sprite cannot stand behind a 3D column | ludens-engine #322 |
| `VolumetricFog` has one density for extinction and in-scatter: with the camera 27 m from the stage the shafts add 3 to 5 levels of 255 while the fog darkens the scene. The window beams are additive sprites | ludens-engine #323 |
| `Mixer` has no limiter on the master: 40 voices at once peaked at 1.49. The host applies a soft knee | ludens-engine #324 |
| `GameMode.hud` has no text metrics, so `game.rich_text`'s typewriter and wrapping cannot be used from a mode; Ember wraps by counting CJK characters as two columns | ludens-engine #216 |
| The router's game-feel rows send hit stop to core `gameplay.combat.HitStop`; the engine's `game.feel.TimeControl` (hitstop and slow motion in one clock) is not listed | ludens-engine #325 |
| ludens-engine pins a ludens-core without `physics2d` and `gameplay.character2d`; this repo pins core 8d51000 for them | ludens-engine #326 |

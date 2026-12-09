# Four games built through the external-skill router (#125)

Acceptance of ludens-engine #257: each game started from one Chinese prompt. The prompt hook
(`scripts/skill_hook.py`, the same for Claude Code, Codex and Gemini CLI) routed it to external skills pinned in
ludens-engine `docs/external-skills.toml`, and the game was written through the `ludens` rows the hook printed. The
four games share no genre, no core loop and almost no engine module.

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

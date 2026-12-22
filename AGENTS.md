# AGENTS.md

Instructions for an agent (or a person) working on ludens-playground, the sample games built on ludens-engine.
`CLAUDE.md` only imports this file.

## First

1. `bash scripts/deps.sh`: exports the revs pinned in `deps.lock` into `build/deps/` (ludens-core, wgpu-mojo,
   miniaudio-mojo, ludens-engine), and copies the engine's skills into `.claude/skills/` (`ludens-find-feature`,
   `ludens-new-game`, `ludens-check-game`, `ludens-skill-router`; not committed here, they follow the pinned engine rev).
2. Read `build/deps/ludens-engine/AGENTS.md`: how a game uses the engine, features by need, what does not exist yet.
3. Before writing a system, find it in `build/deps/ludens-engine/docs/FEATURES.md` (every engine and ludens-core
   module with one line) or `build/deps/ludens-engine/docs/features.json`. `docs/engine-audit.md` lists 10 pieces of this repo's code that
   re-implemented an engine API; do not add more.
4. External game-development skills (genres, game feel, saves, AI, dialogue) are routed, not copied:
   `scripts/skill_hook.py` runs the engine's `external_skills.py hook` as the prompt hook of Claude Code
   (`.claude/settings.json`), Codex (`.codex/hooks.json`) and Gemini CLI (`.gemini/settings.json`), and as Cursor's
   `sessionStart` hook (`.cursor/hooks.json`). An agent whose hook added no skill context (Cursor, Copilot, any
   other) runs `python3 build/deps/ludens-engine/scripts/external_skills.py route "<the request in English words>"`
   before designing a game system, then follows `.claude/skills/ludens-skill-router/SKILL.md`.

The engine pinned before ludens-engine #207 has no AGENTS.md, feature index or skills; `deps.sh` then says so. Search
`build/deps/ludens-core/docs/STRUCTURE.md` and the module docstrings instead.

## Layout

| Path | What |
|---|---|
| `frontier/` | Ludens Frontier, the streamed world (`frontier/mode.mojo` is its `GameMode`) |
| `arena/` | the arena sample game (`arena/arena_mode.mojo`, a `GameMode` wrapper that adds no behaviour) |
| `delve/`, `hop/`, `bastion/`, `lantern/` | four small games built through the external-skill router (roguelike, platformer, tower defense, visual novel); `docs/skill-games.md`. `<game>/art.mojo` draws each in its own art style |
| `ember/`, `app/ember_host.mojo`, `page/ember/` | Ember, the action roguelite that mixes 2D sprites with a lit 3D hall, two ECS worlds and eleven routed skills; its own host and page (`scripts/build_ember.sh`, `scripts/ember_check.mjs`) |
| `games2d/`, `app/games_host.mojo`, `page/games/` | the games page: 2D sprites through the engine's `SpritePass`; atlases from `scripts/game_art.py` |
| `showcase/`, `app/showcase_host.mojo`, `page/showcase/` | the visual showcase page |
| `app/` | wasm entry points and page hosts: `app/main.mojo` decides the `playground_*` exports |
| `page/` | the Frontier page (JavaScript) |
| `tests/*_native.mojo` | native tests; each prints `native ... <hash>` lines the wasm check compares |
| `scripts/` | build, test and browser checks (below) |

## Build and check

Run from the engine's wasm environment: `pixi run --manifest-path build/deps/ludens-engine/pixi.toml -e wasm <cmd>`.

| Step | Command |
|---|---|
| native test | `bash scripts/test_native.sh tests/frontier_world.mojo` |
| wasm module | `bash scripts/build_wasm.sh` (build/playground.wasm) |
| native == wasm64 | `bash scripts/check_parity.sh` |
| showcase page | `bash scripts/build_showcase.sh`, then `node scripts/showcase_check.mjs ...` (README "Visual showcase") |
| Ember page | `bash scripts/build_ember.sh`, serve `build/ember/site/`, then `node scripts/ember_check.mjs <chrome> <url>?offscreen <prefix> 1500 <native hash>` |
| games page | `bash scripts/build_games.sh`, serve `build/games/site/`, then `node scripts/games_check.mjs <chrome> <url> <prefix>` |
| the site | `bash scripts/build_page.sh` (what `.github/workflows/pages.yml` builds and plays) |
| every game through the engine's `window.game` hook | `python3 scripts/hook_check.py [game ...]`: each `GameMode` in the engine's shell, `state()` JSON, `reset()` seeds and scenes, 600 ticks twice, a reset mid-play against a fresh start; all seven games, Ember included, and Ember's sound once its files arrive (engine #390) |
| docs and hooks | `python3 scripts/check_docs.py`, `python3 scripts/hooks.py --selftest` |

Builds and browser checks longer than 10 minutes go to CI: push the branch and read its checks.

## Docs

- `docs/PLAN.md`: the governing plan (it supersedes `docs/frontier_plan.md`, kept as history).
- `docs/asset-policy.md`: art, animation, sound and fonts are openly licensed only; how assets are fetched and credited.
- `docs/engine-audit.md`: what this repo wrote that the engine has or should have.
- `docs/skill-games.md`: the four skill-routed games and Ember, what the router gave each prompt, what they found.
- `docs/reference-baselines.md`: the reference games and what is measured against them.
- `docs/design/`: step notes (rendering, motion, crowd, netcode).

## Rules

- Same seed, same inputs, same numbers on native and wasm64; `check_parity.sh` compares them.
- Assets follow `docs/asset-policy.md`; `scripts/fetch_assets.py --check` runs in CI.
- A new doc in `docs/` must be named in this file or `README.md` (`scripts/check_docs.py`).
- Commits: Conventional Commits (`feat(frontier): ...`, `docs: ...`), checked by `.githooks/commit-msg` after
  `git config core.hooksPath .githooks`. Branches: `feature/<issue>-<topic>`.
- 2D and 3D are one program over a dimension parameter (project goal, 2026-12-12): every entity has its own dimension
  and can be lowered or raised by one at run time. ludens-engine issue #343 and ludens-core issue #194 have the rules.
  A game here does not write its own 2D or 3D variant of something; a missing piece is an engine or core issue.
- Engine changes go to ludens-engine (or ludens-core), then the pin in `deps.lock` moves, with the `ref:` lines of
  `.github/workflows/` (`scripts/pins.py` checks them); do not patch `build/deps/`.

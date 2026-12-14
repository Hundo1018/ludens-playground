#!/usr/bin/env bash
# The page of the four acceptance games (docs/skill-games.md): build/games/ holds games.wasm (app/games_host.mojo),
# page/games/, the engine's JavaScript runtime and asset loader at the pinned revs, one .latlas per game
# (scripts/game_art.py from the archives in assets/manifest.toml) and the engine's CJK SDF font with its licence.
#   bash scripts/build_games.sh          (run from the engine's wasm environment)
# Serve build/games/ with any static server; open index.html?game=delve (hop, bastion, lantern).
set -euo pipefail
cd "$(dirname "$0")/.."
bash scripts/deps.sh
python3 scripts/fetch_assets.py
OUT=build/games
rm -rf "$OUT/site" build/games-build && mkdir -p "$OUT/site/assets" build/games-build
python3 scripts/game_art.py --out "$OUT/site/assets"
python3 -m ludens_wasm_rt.build_wasm \
  --lib build/deps/ludens-core --lib build/deps/wgpu-mojo --lib build/deps/miniaudio-mojo --lib build/deps/ludens-engine --lib . \
  -I build/deps/ludens-core -I build/deps/wgpu-mojo -I build/deps/miniaudio-mojo -I build/deps/miniaudio-mojo/examples/web \
  -I build/deps/ludens-engine -I build/deps/ludens-engine/app -I . -I app \
  app/games_host.mojo -o build/games-build/games.wasm --export 'games_*'
SITE="$OUT/site"
cp build/games-build/games.wasm "$SITE/"
cp page/games/index.html page/games/games.js "$SITE/"
cp build/deps/ludens-engine/shell/web/assets.mjs build/deps/ludens-engine/shell/web/view_refs.mjs "$SITE/"
FONTS=build/deps/ludens-engine/assets/fonts
cp "$FONTS/NotoSansTC-Regular-24.lfont" "$SITE/assets/"
python3 -c "import sys; sys.path.insert(0, 'build/deps/ludens-engine/scripts'); import check_font_asset as f; from pathlib import Path; f.write_built_license(Path(sys.argv[1]))" "$SITE"
python3 scripts/write_index.py "$SITE/assets" "$SITE/assets/index.json"
# the licenses of the code and assets the games page ships (musl, the Ludens components, the font): #151
python3 build/deps/ludens-engine/scripts/third_party.py web "$SITE" --deps build/deps --assets assets/shipped.toml
python3 build/deps/ludens-engine/scripts/third_party.py --built "$SITE" --assets assets/shipped.toml
WGPU=build/deps/wgpu-mojo
cp "$WGPU/web/webgpu_host.mjs" "$WGPU/web/webgpu_impl.mjs" "$WGPU/web/webgpu_runtime.mjs" "$WGPU/web/webgpu_layout.json" "$SITE/"
cp "$WGPU/scripts/webgpu_enum_strings.json" "$SITE/"
cp "$(python3 -c 'import ludens_wasm_rt; print(ludens_wasm_rt.HOST_MJS)')" "$SITE/host.mjs"
echo "build_games: $SITE ($(ls "$SITE" | wc -l) files, $(du -sh "$SITE" | cut -f1))"

#!/usr/bin/env bash
# The page of Ember (docs/skill-games.md): build/ember/site/ holds ember.wasm (app/ember_host.mojo), page/ember/, the
# engine's JavaScript runtime, asset loader and AudioWorklet at the pinned revs, ember.latlas (scripts/ember_art.py), the
# clips and music (scripts/ember_audio.py), four wall and floor textures and the engine's CJK SDF font with its licence.
#   bash scripts/build_ember.sh          (run from the engine's wasm environment)
# Serve build/ember/site/ with any static server; it needs no COOP/COEP headers. build_page.sh copies it to build/page/ember/.
set -euo pipefail
cd "$(dirname "$0")/.."
bash scripts/deps.sh
python3 scripts/fetch_assets.py
OUT=build/ember
SITE="$OUT/site"
rm -rf "$SITE" build/ember-build && mkdir -p "$SITE/assets" build/ember-build
python3 scripts/ember_art.py --out "$SITE/assets"
python3 scripts/ember_audio.py --out "$SITE/assets"
EA=build/deps/ludens-engine/scripts/assets
# texture layers 2 .. 5 of ember/stage.mojo (TEX_BRICK, TEX_BLOCKS, TEX_PLANKS, TEX_PLASTER), Poly Haven CC0
for t in castle_brick_07 medieval_blocks_02 brown_planks_03 plastered_wall_02; do
  python3 $EA/convert_texture.py "build/assets/src/${t}_diff_1k.jpg" "$SITE/assets/$t.ltexture"
done
python3 -m ludens_wasm_rt.build_wasm \
  --lib build/deps/ludens-core --lib build/deps/wgpu-mojo --lib build/deps/miniaudio-mojo --lib build/deps/ludens-engine --lib . \
  -I build/deps/ludens-core -I build/deps/wgpu-mojo -I build/deps/miniaudio-mojo -I build/deps/miniaudio-mojo/examples/web \
  -I build/deps/ludens-engine -I build/deps/ludens-engine/app -I . -I app \
  app/ember_host.mojo -o build/ember-build/ember.wasm --export 'ember_*'
cp build/ember-build/ember.wasm "$SITE/"
cp page/ember/index.html page/ember/ember.js "$SITE/"
cp build/deps/ludens-engine/shell/web/assets.mjs build/deps/ludens-engine/shell/web/view_refs.mjs "$SITE/"
cp build/deps/ludens-engine/shell/web/worklet.js "$SITE/"  # the engine's AudioWorklet ring player
FONTS=build/deps/ludens-engine/assets/fonts
cp "$FONTS/NotoSansTC-Regular-24.lfont" "$SITE/assets/"
# the OFL asks for the font's copyright notice with the license text: the engine writes both into font-LICENSE.txt
python3 -c "import sys; sys.path.insert(0, 'build/deps/ludens-engine/scripts'); import check_font_asset as f; from pathlib import Path; f.write_built_license(Path(sys.argv[1]))" "$SITE"
grep -q "SIL OPEN FONT LICENSE" "$SITE/font-LICENSE.txt" && grep -q "Copyright" "$SITE/font-LICENSE.txt"
python3 scripts/write_index.py "$SITE/assets" "$SITE/assets/index.json"
python3 scripts/write_credits_html.py assets/CREDITS.md "$SITE/credits.html"
# the licenses of the code and font Ember ships (musl, the Ludens components, miniaudio, Noto Sans TC), next to its own
# page as well as at the site's root (#131: the issue asks for third-party notices with the game)
python3 build/deps/ludens-engine/scripts/third_party.py web "$SITE" --deps build/deps --assets assets/shipped.toml
python3 build/deps/ludens-engine/scripts/third_party.py --built "$SITE" --assets assets/shipped.toml
WGPU=build/deps/wgpu-mojo
cp "$WGPU/web/webgpu_host.mjs" "$WGPU/web/webgpu_impl.mjs" "$WGPU/web/webgpu_runtime.mjs" "$WGPU/web/webgpu_layout.json" "$SITE/"
cp "$WGPU/scripts/webgpu_enum_strings.json" "$SITE/"
cp "$(python3 -c 'import ludens_wasm_rt; print(ludens_wasm_rt.HOST_MJS)')" "$SITE/host.mjs"
echo "build_ember: $SITE ($(ls "$SITE" | wc -l) files, $(du -sh "$SITE" | cut -f1))"

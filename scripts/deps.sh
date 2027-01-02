#!/usr/bin/env bash
# Export the pinned revs in deps.lock into build/deps/<name> (a clean tree, whatever branch the sibling
# checkout is on). A sibling checkout is used if present; otherwise the rev is fetched from GitHub.
set -euo pipefail
cd "$(dirname "$0")/.."
while read -r name path rev; do
  case "$name" in ''|'#'*) continue ;; esac
  dst="build/deps/$name"
  if [ -f "$dst/.rev" ] && [ "$(cat "$dst/.rev")" = "$rev" ]; then continue; fi
  # keep the export's pixi environment (.pixi, the engine's wasm env) across a rev change: pixi re-solves it if the
  # manifest moved, instead of the environment vanishing with the old tree
  keep=""
  if [ -d "$dst/.pixi" ]; then keep="$(mktemp -d)"; mv "$dst/.pixi" "$keep/.pixi"; fi
  rm -rf "$dst"; mkdir -p "$dst"
  if git -C "$path" cat-file -e "$rev^{commit}" 2>/dev/null; then
    git -C "$path" archive "$rev" | tar -x -C "$dst"
  else
    git clone -q "https://github.com/Hundo1018/$name" "$dst.git" && git -C "$dst.git" archive "$rev" | tar -x -C "$dst" && rm -rf "$dst.git"
  fi
  if [ -n "$keep" ]; then mv "$keep/.pixi" "$dst/.pixi"; rmdir "$keep"; fi
  echo "$rev" > "$dst/.rev"
  echo "deps: $name @ $rev"
done < deps.lock
# The pinned setup-native.sh compiles two C files that it downloads from wgpu-mojo's main branch, where they no longer
# exist (wgpu-mojo #48). Let it read them from the exported copy, so the files belong to the pinned rev. Remove once
# deps.lock pins a wgpu-mojo without REPO_RAW.
if grep -q '^REPO_RAW=' build/deps/wgpu-mojo/scripts/setup-native.sh; then
  sed -i "s#^REPO_RAW=.*#REPO_RAW=\"file://$PWD/build/deps/wgpu-mojo\"#" build/deps/wgpu-mojo/scripts/setup-native.sh
fi
# The engine's agent skills (.claude/skills/ludens-*) at the pinned rev. Not committed here (.gitignore): they follow
# deps.lock, so a pin bump brings the matching skills.
SKILLS=build/deps/ludens-engine/.claude/skills
if [ -d "$SKILLS" ]; then
  mkdir -p .claude/skills
  for d in "$SKILLS"/ludens-*/; do
    n="$(basename "$d")"
    rm -rf ".claude/skills/$n" && cp -r "$d" ".claude/skills/$n"
  done
else
  echo "deps: the pinned ludens-engine has no .claude/skills (before ludens-engine #207); no skills copied"
fi

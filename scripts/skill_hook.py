"""Run ludens-engine's external-skill router as this repo's prompt hook, for every agent that has one.

    echo '{"prompt": "做一個塔防"}' | python3 scripts/skill_hook.py
    echo '{}' | python3 scripts/skill_hook.py --session-start      # Cursor's sessionStart

The router is `build/deps/ludens-engine/scripts/external_skills.py hook` (ludens-engine #257), exported by
`bash scripts/deps.sh` at the engine rev in `deps.lock`. Before `deps.sh` has run, or with an engine pinned before
the router, this prints nothing and exits 0: a missing file must not block the prompt (exit 2 blocks in Claude Code,
Codex and Gemini CLI). The hook files are `.claude/settings.json`, `.codex/hooks.json`, `.gemini/settings.json` and
`.cursor/hooks.json`.
"""

import subprocess
import sys
from pathlib import Path

ROUTER = Path(__file__).resolve().parent.parent / "build" / "deps" / "ludens-engine" / "scripts" / "external_skills.py"


def main() -> int:
    if not ROUTER.exists():
        print(f"skill_hook: {ROUTER} missing; run bash scripts/deps.sh", file=sys.stderr)
        return 0
    r = subprocess.run([sys.executable, str(ROUTER), "hook", *sys.argv[1:]], stdin=sys.stdin, check=False)
    return 0 if r.returncode == 2 else r.returncode


if __name__ == "__main__":
    sys.exit(main())

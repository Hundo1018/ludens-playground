#!/usr/bin/env python3
"""Docs an agent can reach: every docs/*.md (and docs/design/*.md) is named in README.md or AGENTS.md, and every
repo path that AGENTS.md names in backticks exists.

    python3 scripts/check_docs.py              # exit 1 on a finding
    python3 scripts/check_docs.py --selftest

A doc under docs/design/ counts as named when `docs/design/` is. Paths under build/ are made by scripts/deps.sh and are
not checked. Run by .github/workflows/docs.yml and the pre-commit hook (scripts/hooks.py).
"""
import re
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ENTRIES = ["README.md", "AGENTS.md"]
PATH_TOKEN = re.compile(r"`((?:docs|scripts|tests|app|arena|frontier|showcase|page)/[A-Za-z0-9_./*-]*)`")


def findings(root: Path) -> list[str]:
    text = "\n".join((root / e).read_text(encoding="utf-8") for e in ENTRIES if (root / e).exists())
    out = []
    for p in sorted((root / "docs").glob("*.md")):
        if f"docs/{p.name}" not in text:
            out.append(f"docs/{p.name} is named in neither README.md nor AGENTS.md")
    if any((root / "docs/design").glob("*.md")) and "docs/design/" not in text:
        out.append("docs/design/ is named in neither README.md nor AGENTS.md")
    agent = root / "AGENTS.md"
    if agent.exists():
        for tok in sorted(set(PATH_TOKEN.findall(agent.read_text(encoding="utf-8")))):
            path = tok.split(" ")[0].rstrip("/")
            if "*" in path:
                if not list(root.glob(path)):
                    out.append(f"AGENTS.md names `{tok}`, which matches nothing")
            elif not (root / path).exists():
                out.append(f"AGENTS.md names `{tok}`, which does not exist")
    return out


def selftest() -> int:
    with tempfile.TemporaryDirectory() as d:
        r = Path(d)
        (r / "docs/design").mkdir(parents=True)
        (r / "docs/a.md").write_text("# a\n")
        (r / "docs/design/s.md").write_text("# s\n")
        (r / "README.md").write_text("see docs/a.md\n")
        (r / "AGENTS.md").write_text("`docs/design/` and `scripts/gone.sh`\n")
        got = findings(r)
        ok = got == ["AGENTS.md names `scripts/gone.sh`, which does not exist"]
        (r / "README.md").write_text("nothing\n")
        ok = ok and "docs/a.md is named in neither README.md nor AGENTS.md" in findings(r)
    print("check_docs selftest:", "ok" if ok else f"FAILED {got}")
    return 0 if ok else 1


def main() -> int:
    if "--selftest" in sys.argv:
        return selftest()
    out = findings(ROOT)
    for f in out:
        print("check_docs: " + f)
    return 1 if out else 0


if __name__ == "__main__":
    sys.exit(main())

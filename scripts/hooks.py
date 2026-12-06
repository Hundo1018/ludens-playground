#!/usr/bin/env python3
"""Repository hooks, one file (as ludens-engine's scripts/hooks.py). `.githooks/*` and `.claude/settings.json` only
call this.

    python3 scripts/hooks.py commit-msg <file>   # subject must be a Conventional Commit: type(scope): subject
    python3 scripts/hooks.py pre-commit          # check_docs (and ruff on staged Python) when the staged files call for them
    python3 scripts/hooks.py claude-pre          # Claude Code PreToolUse: refuse edits to copied skills and build/deps/,
                                                 # --no-verify, git add -f build/
    python3 scripts/hooks.py --selftest

Install the git hooks with `git config core.hooksPath .githooks`. Skip one commit by hand with
`git commit --no-verify`; the Claude Code hook refuses that flag. These are guardrails; CI
(.github/workflows/docs.yml) is the gate.
"""
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PY = sys.executable

CONVENTIONAL = re.compile(r"^(feat|fix|docs|test|refactor|perf|chore|ci|build|style|revert)(\([a-z0-9_.,/ -]+\))?!?: \S")
EXEMPT_SUBJECT = re.compile(r"^(Merge |Revert \"|fixup! |squash! |amend! )")
# Copies of other repositories' files: change them at the source, then move the pin in deps.lock.
COPIED_PREFIX = {
    ".claude/skills/ludens-": "ludens-engine's .claude/skills/ (scripts/deps.sh copies them at the pinned rev)",
    "build/deps/": "the dependency's own repository, then deps.lock",
}


def subject_problem(msg: str) -> str | None:
    lines = [ln for ln in msg.splitlines() if not ln.startswith("#")]
    subject = next((ln for ln in lines if ln.strip()), "")
    if not subject or EXEMPT_SUBJECT.match(subject):
        return None
    if not CONVENTIONAL.match(subject):
        return (f"commit subject is not a Conventional Commit: {subject!r}\n"
                "  expected `type(scope): subject`, e.g. `feat(game): ...`, `docs: ...` (types: feat fix docs test refactor "
                "perf chore ci build style revert)")
    return None


def cmd_commit_msg(path: str) -> int:
    problem = subject_problem(Path(path).read_text(encoding="utf-8"))
    if problem:
        print("[hooks] " + problem, file=sys.stderr)
        return 1
    return 0


def precommit_plan(staged: list[str]) -> list[str]:
    plan = []
    if any(s.endswith(".md") for s in staged):
        plan.append("check-docs")
    if any(s.endswith(".py") for s in staged):
        plan.append("ruff")
    return plan


def cmd_pre_commit() -> int:
    staged = subprocess.run(["git", "diff", "--cached", "--name-only", "--diff-filter=ACMR"], cwd=ROOT,
                            capture_output=True, text=True, check=True).stdout.split()
    argv = {"check-docs": [PY, "scripts/check_docs.py"], "ruff": ["ruff", "check", "--quiet", "scripts"]}
    failed = []
    for name in precommit_plan(staged):
        try:
            p = subprocess.run(argv[name], cwd=ROOT, capture_output=True, text=True, check=False)
        except FileNotFoundError:
            print(f"[hooks] {argv[name][0]} not found: {name} skipped", file=sys.stderr)
            continue
        if p.returncode != 0:
            failed.append(name)
            print((p.stdout + p.stderr).rstrip(), file=sys.stderr)
    if failed:
        print("[hooks] pre-commit failed: " + ", ".join(failed), file=sys.stderr)
        return 1
    return 0


def rel_path(p: str) -> str | None:
    try:
        return Path(p).resolve().relative_to(ROOT).as_posix()
    except ValueError:
        return None


def pre_edit_problem(rel: str) -> str | None:
    for prefix, where in COPIED_PREFIX.items():
        if rel.startswith(prefix):
            return f"{rel} is a copy; change it in {where}."
    return None


def command_text(cmd: str) -> str:
    """The command with heredoc bodies and quoted strings removed, so a rule sees only what runs."""
    out, until = [], None
    for ln in cmd.splitlines():
        if until is not None:
            if ln.strip() == until:
                until = None
            continue
        m = re.search(r"<<-?\s*['\"]?(\w+)['\"]?", ln)
        if m:
            until = m.group(1)
        out.append(ln)
    return re.sub(r"'[^']*'|\"[^\"]*\"", "''", "\n".join(out))


def pre_bash_problem(cmd: str) -> str | None:
    text = command_text(cmd)
    b = r"(?:^|[;&|(]|\bsudo\s)\s*"
    if re.search(b + r"git\b[^;&|\n]*\b(commit|push)\b[^;&|\n]*--no-verify", text, re.MULTILINE):
        return "--no-verify skips the repository hooks; fix what the hook reports instead."
    if re.search(b + r"git\b[^;&|\n]*\badd\b[^;&|\n]*(?:\s-f\b|--force)", text, re.MULTILINE) and re.search(
            r"(^|[\s/])(build|\.pixi)(/|\s|$)", text):
        return "build/ and .pixi/ are never committed."
    return None


def cmd_claude_pre() -> int:
    try:
        data = json.load(sys.stdin)
    except (json.JSONDecodeError, ValueError):
        data = {}
    tool, inp = data.get("tool_name", ""), data.get("tool_input", {}) or {}
    problem = None
    if tool in ("Edit", "Write", "MultiEdit", "NotebookEdit"):
        rel = rel_path(inp.get("file_path") or inp.get("notebook_path") or "")
        problem = pre_edit_problem(rel) if rel else None
    elif tool == "Bash":
        problem = pre_bash_problem(inp.get("command", ""))
    if problem:
        print(problem, file=sys.stderr)
        return 2
    return 0


def selftest() -> int:
    cases = [
        (subject_problem("feat(game): add a thing") is None, "conventional subject passes"),
        (subject_problem("add a thing") is not None, "plain subject fails"),
        (subject_problem("Merge branch 'main'") is None, "merge subject is exempt"),
        (subject_problem("# comment\n\ndocs: x") is None, "comment lines are skipped"),
        (precommit_plan(["docs/PLAN.md", "scripts/x.py"]) == ["check-docs", "ruff"], "doc and script"),
        (precommit_plan(["frontier/world.mojo"]) == [], "mojo runs nothing here"),
        (pre_edit_problem(".claude/skills/ludens-new-game/SKILL.md") is not None, "copied skill refused"),
        (pre_edit_problem("build/deps/ludens-core/x.mojo") is not None, "dependency export refused"),
        (pre_edit_problem("docs/PLAN.md") is None, "doc allowed"),
        (pre_bash_problem("git commit --no-verify -m x") is not None, "--no-verify refused"),
        (pre_bash_problem("git commit -m 'use --no-verify'") is None, "quoted text ignored"),
        (pre_bash_problem("git add -f build/app.wasm") is not None, "git add -f build refused"),
        (pre_bash_problem("cat <<EOF\ngit push --no-verify\nEOF") is None, "heredoc body ignored"),
    ]
    bad = [label for ok, label in cases if not ok]
    for label in bad:
        print("hooks selftest FAILED: " + label)
    print(f"hooks selftest: {len(cases) - len(bad)}/{len(cases)} ok")
    return 1 if bad else 0


def main(argv: list[str]) -> int:
    if not argv or argv[0] in ("-h", "--help"):
        print(__doc__)
        return 0
    if argv[0] == "--selftest":
        return selftest()
    if argv[0] == "commit-msg":
        return cmd_commit_msg(argv[1])
    if argv[0] == "pre-commit":
        return cmd_pre_commit()
    if argv[0] == "claude-pre":
        return cmd_claude_pre()
    print(f"hooks: unknown command {argv[0]!r}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

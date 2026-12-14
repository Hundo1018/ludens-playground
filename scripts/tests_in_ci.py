#!/usr/bin/env python3
"""Every native test (tests/*.mojo) is run by CI: named in a workflow, or in a script a workflow runs.

    python3 scripts/tests_in_ci.py              # exit 1 if a test is run by nothing
    python3 scripts/tests_in_ci.py --list       # each test and where it is run
    python3 scripts/tests_in_ci.py --selftest

Why (ludens-playground#145): tests/frontier_world.mojo failed one check on main for weeks, and the four arena tests were
never run, because no workflow named them. A name counts when it appears outside a comment as `tests/<name>.mojo`, or
through a shell loop `for t in a b c; do ... tests/${t}<suffix>.mojo` (the loop's words with the suffix). Scripts count
when a workflow names them (`scripts/<name>.sh`). Run by .github/workflows/docs.yml.
"""
import re
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DIRECT = re.compile(r"tests/([A-Za-z0-9_]+)\.mojo")
LOOP = re.compile(r"for\s+(\w+)\s+in\s+([^;\n]+?)\s*;\s*do(.*?)\bdone\b", re.S)
SCRIPT = re.compile(r"scripts/([A-Za-z0-9_]+\.sh)")


def _code(text: str) -> str:
    """The text without comment lines (a usage line such as `#   bash scripts/test_native.sh tests/x.mojo` runs nothing)."""
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))


def _names(text: str) -> set[str]:
    out = set(DIRECT.findall(text))
    for var, words, body in LOOP.findall(text):
        for m in re.finditer(r"tests/\$\{?" + var + r"\}?([A-Za-z0-9_]*)\.mojo", body):
            out.update(w + m.group(1) for w in words.split())
    return out


def coverage(root: Path) -> dict[str, list[str]]:
    """Test name -> the files that run it."""
    runners: dict[str, str] = {}
    for wf in sorted((root / ".github/workflows").glob("*.yml")):
        text = _code(wf.read_text(encoding="utf-8"))
        runners[str(wf.relative_to(root))] = text
        for s in SCRIPT.findall(text):
            p = root / "scripts" / s
            if p.exists():
                runners[f"scripts/{s}"] = _code(p.read_text(encoding="utf-8"))
    where: dict[str, list[str]] = {p.stem: [] for p in sorted((root / "tests").glob("*.mojo"))}
    for path, text in runners.items():
        for n in _names(text):
            if n in where:
                where[n].append(path)
    return where


def selftest() -> None:
    with tempfile.TemporaryDirectory() as d:
        r = Path(d)
        (r / "tests").mkdir()
        (r / "scripts").mkdir()
        (r / ".github/workflows").mkdir(parents=True)
        for n in ["a_native", "b_native", "c", "d", "e"]:
            (r / f"tests/{n}.mojo").write_text("")
        (r / ".github/workflows/x.yml").write_text(
            "run: |\n  for t in a b; do\n    bash scripts/test_native.sh tests/${t}_native.mojo\n  done\n"
            "  bash scripts/run.sh\n  # bash scripts/test_native.sh tests/e.mojo\n"
        )
        (r / "scripts/run.sh").write_text("build tests/c.mojo\n")
        (r / "scripts/unused.sh").write_text("build tests/d.mojo\n")
        w = coverage(r)
        assert w["a_native"] == [".github/workflows/x.yml"], w
        assert w["b_native"] == [".github/workflows/x.yml"], w
        assert w["c"] == ["scripts/run.sh"], w
        assert w["d"] == [], "a script no workflow runs does not count"
        assert w["e"] == [], "a comment does not count"
    print("tests_in_ci selftest: 5 cases pass")


def main(argv: list[str]) -> int:
    if "--selftest" in argv:
        selftest()
        return 0
    w = coverage(ROOT)
    if "--list" in argv:
        for n, by in w.items():
            print(f"{n}: {', '.join(by) or '-'}")
    missing = [n for n, by in w.items() if not by]
    for n in missing:
        print(f"tests/{n}.mojo is run by no workflow (add it to .github/workflows/pages.yml)")
    print(f"tests_in_ci: {len(w) - len(missing)} of {len(w)} tests run in CI")
    return 1 if missing else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

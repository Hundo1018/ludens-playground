#!/usr/bin/env python3
"""Every checkout of a pinned repository in .github/workflows names the rev that deps.lock pins.

    python3 scripts/pins.py              # exit 1 and one line per ref that differs
    python3 scripts/pins.py --selftest

Why: the workflows check ludens-engine out themselves (its pixi environment has the toolchain). A ref left on the old rev
builds the new sources with the old compiler. Run by .github/workflows/docs.yml.
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CHECKOUT = re.compile(r"^\s*repository:\s*\S+/(\S+)\s*\n\s*ref:\s*(\S+)", re.M)


def pins(lock: str) -> dict[str, str]:
    rows = [line.split() for line in lock.splitlines() if line.strip() and not line.startswith("#")]
    return {r[0]: r[2] for r in rows}


def stale(lock: str, workflow: str) -> list[tuple[int, str, str, str]]:
    """(line, repository, the ref written, the rev pinned) of each checkout that differs."""
    want = pins(lock)
    out = []
    for m in CHECKOUT.finditer(workflow):
        name, ref = m.groups()
        if name in want and ref != want[name]:
            out.append((workflow.count("\n", 0, m.start(2)) + 1, name, ref, want[name]))
    return out


def selftest() -> None:
    lock = "# name path rev\nengine ../engine aaa\ncore ../core bbb\n"
    wf = "with:\n  repository: U/engine\n  ref: aaa\nwith:\n  repository: U/engine\n  ref: old\nwith:\n  repository: U/other\n  ref: ccc\n"
    assert stale(lock, wf) == [(6, "engine", "old", "aaa")], stale(lock, wf)
    assert stale(lock, wf.replace("old", "aaa")) == []
    print("pins selftest: 2 cases pass")


def main(argv: list[str]) -> int:
    if "--selftest" in argv:
        selftest()
        return 0
    lock = (ROOT / "deps.lock").read_text(encoding="utf-8")
    bad = 0
    for wf in sorted((ROOT / ".github/workflows").glob("*.yml")):
        for line, name, ref, want in stale(lock, wf.read_text(encoding="utf-8")):
            print(f"{wf.relative_to(ROOT)}:{line}: {name} is checked out at {ref}, deps.lock pins {want}")
            bad += 1
    print(f"pins: {bad} workflow ref(s) differ from deps.lock")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

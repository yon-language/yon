# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com>
"""The map of the fast gate reaches every test of the suite.

`gate.sh fast` runs the tests of the files touched since HEAD, read off one map
(`pick_tests`), plus a fixed round it runs whatever was touched. A test the map
names nowhere is a test only the full gate reaches: a change to the compiler
that breaks it is seen at the end of a block and not at the commit that makes
it. So every test of `regression/` is either named by a file that is not its
own, or in the fixed round; and every test the map names exists.

The map itself answers, with `gate.sh map`: the gate is the one source, and
this test reads it instead of keeping a second copy.

Layer/kind: the gate itself / over its own map.
"""
import pathlib
import subprocess

ROOT = pathlib.Path(__file__).resolve().parent.parent
GATE = ROOT / "regression" / "gate.sh"
ALWAYS = "(always)"


def the_map():
    """file -> the tests the fast gate picks for it, and the fixed round under (always)."""
    r = subprocess.run(["bash", str(GATE), "map"], capture_output=True, text=True, cwd=ROOT)
    assert r.returncode == 0, r.stdout + r.stderr
    rows = {}
    for line in r.stdout.splitlines():
        name, sep, tests = line.partition(":")
        assert sep, line
        rows[name] = tests.split()
    assert len(rows) > 100, rows
    return rows


def the_suite():
    return sorted("regression/" + p.name for p in (ROOT / "regression").glob("test_*.py"))


def its_own(test, f):
    """a test runs itself, and a program of its own runs it: neither is the map's work"""
    name = test[len("regression/"):-len(".py")]
    return f == test or f.startswith("regression/programs/%s/" % name)


def test_every_test_is_reached_by_a_file_or_by_the_fixed_round():
    rows = the_map()
    fixed = set(rows[ALWAYS])
    reached = {}
    for f, tests in rows.items():
        if f == ALWAYS:
            continue
        for t in tests:
            reached.setdefault(t, set()).add(f)
    lost = [t for t in the_suite()
            if t not in fixed
            and not {f for f in reached.get(t, set()) if not its_own(t, f)}]
    assert not lost, (
        "only the full gate reaches these tests: no file of the map picks them, and the fixed "
        "round of `fast` does not hold them. Decide the file each one depends on and name it in "
        "pick_tests of regression/gate.sh, or put it in FIXED if it depends on everything:\n  "
        + "\n  ".join(lost))


def test_every_test_the_map_names_is_there():
    rows = the_map()
    there = set(the_suite())
    named = {t for tests in rows.values() for t in tests}
    gone = sorted(t for t in named if t not in there)
    assert not gone, (
        "the map of regression/gate.sh names tests that are not in regression/: a test that moved "
        "or was renamed leaves its file without one:\n  " + "\n  ".join(gone))

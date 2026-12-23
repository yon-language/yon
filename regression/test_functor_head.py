# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com>
"""A functor has the head of a fun, then its two ends, and its action on points is a fun: it is
called, and its body is checked against its return type."""
import pathlib
import subprocess

import pytest

ROOT = pathlib.Path(__file__).resolve().parent.parent
YONC = ROOT / "toolchain" / "yonc"


def build(tmp_path, members):
    src = tmp_path / "p.yon"
    src.write_text("place Entry {\n" + members + "\n}\n")
    exe = tmp_path / "p"
    r = subprocess.run([str(YONC), str(src), "-o", str(exe)], capture_output=True, text=True)
    return r.returncode, r.stdout + r.stderr, exe


def test_the_action_of_a_functor_is_a_fun(tmp_path):
    rc, out, exe = build(tmp_path, """
  functor Up(x: Number): Number from W to V { y := x + 1  return y }
  fun main: Number { return Up(6) }""")
    assert rc == 0, out
    assert subprocess.run([str(exe)]).returncode == 7


REFUSED = {
    "a body of another type": (
        'functor Up(x: Number): Number from W to V { return "a" }',
        "E2001", "expected Number, got Text"),
    "a head with no return type": (
        "functor Up(x: Number) from W to V { return x }",
        "E1003", "a functor has the head of a fun, and its ends after it"),
    "a law with no statement": (
        "functor Up(x: Number): Number from W to V law composition { return x }",
        "E1003", "`law composition` on a functor states nothing"),
}


@pytest.mark.parametrize("name", REFUSED)
def test_refused(tmp_path, name):
    decl, code, words = REFUSED[name]
    rc, out, _ = build(tmp_path, "  " + decl + "\n  fun main: Number { return 0 }")
    assert rc != 0
    assert code in out and words in out, out

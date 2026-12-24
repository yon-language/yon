"""The double negation is a Lawvere-Tierney topology on Omega, and the prelude proves it.

A topology on the subobject classifier is an arrow j : Omega -> Omega that keeps the top, is
idempotent, and keeps the meet. The double negation is one: in the Heyting algebra of Omega,
with three values, ~~ sends the unknown to the present and fixes the other two, so it closes
every proposition into the classical ones.

It is written as three laws of the Heyting algebra, not as a structure of its own and not as
a generator of the site: ~~ is no new arrow, the negation gives it, and a generator is an
arrow nothing else gives. Because the three statements use only the symbols of the algebra
(~ and ^), the decider certifies them on the three truth values - where an operation of its
own, with no symbol, would have been refused as uncertified (E2102) and the only way out
would have been to declare it an axiom.

What is tested: the three laws are in the prelude; the program computes the closure of each
of the three values and the binary answers; and a prelude whose law is false is refused with
its counterexample, so that the certification is read and not assumed.
"""
import os
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
YONC = ROOT / "toolchain" / "yonc"
HEYTING = ROOT / "prelude" / "alg" / "Heyting.yon"

pytestmark = pytest.mark.skipif(not YONC.exists(), reason="toolchain/yonc missing")

_TOML = '[package]\nname = "topology"\n\n[runtime]\nbackend = "memory"\n'

_LAWS = [
    "law double_negation_keeps_the_top (\u00ac\u00actop) = top",
    "law double_negation_is_idempotent \u2200a : Heyting, (\u00ac\u00ac(\u00ac\u00aca)) = (\u00ac\u00aca)",
    "law double_negation_keeps_the_meet \u2200a : Heyting \u2200b : Heyting, "
    "(\u00ac\u00ac(a \u2227 b)) = ((\u00ac\u00aca) \u2227 (\u00ac\u00acb))",
]


def _project(tmp_path, entry):
    (tmp_path / "yon.toml").write_text(_TOML)
    (tmp_path / "Entry.yon").write_text(entry)
    return tmp_path


def _run(tmp_path, entry, prelude=None):
    exe = tmp_path / "exe"
    env = dict(os.environ)
    if prelude is not None:
        env["YON_PRELUDE"] = str(prelude)
    r = subprocess.run([str(YONC), str(_project(tmp_path, entry)), "-o", str(exe)],
                       capture_output=True, text=True, timeout=300, env=env)
    if r.returncode != 0:
        return r.returncode, r.stdout + r.stderr
    return subprocess.run([str(exe)], capture_output=True, text=True, timeout=60).returncode, ""


def _closure_of(value):
    return ("place Entry {\n"
            "  fun main: Number {\n"
            f"    closed := \u00ac\u00ac{value}\n"
            "    return match decide(closed) { Present => 1, Absent => 0, Unknown => 2 }\n"
            "  }\n}\n")


def test_the_prelude_proves_the_three_laws_of_the_topology():
    """The three statements are in the Heyting algebra, in its own symbols. A law of the
    prelude is certified by the gate of every compilation, so their presence here is the
    whole claim: nothing declares them an axiom."""
    src = HEYTING.read_text()
    for law in _LAWS:
        assert law in src, f"the prelude does not state: {law}"
    assert "is given" not in src, src


@pytest.mark.parametrize("value,answer", [("present", 1), ("absent", 0), ("unknown", 1)])
def test_the_closure_of_each_value_is_what_the_topology_says(tmp_path, value, answer):
    """The closure fixes the present and the absent and sends the unknown to the present:
    the undecided becomes decided, which is what a topology does to its sheaves."""
    code, out = _run(tmp_path, _closure_of(value))
    assert code == answer, f"the closure of {value} answered {code}: {out}"


def test_a_prelude_whose_topology_is_false_is_refused(tmp_path):
    """The certification is read, not assumed: with the meet of the law written as a join,
    the three values hold a counterexample and the compiler refuses by code and by words."""
    home = tmp_path / "copy"
    shutil.copytree(ROOT / "prelude", home / "prelude")
    broken = (home / "prelude" / "alg" / "Heyting.yon")
    broken.write_text(broken.read_text().replace(
        "(\u00ac\u00ac(a \u2227 b)) = ((\u00ac\u00aca) \u2227 (\u00ac\u00acb))",
        "(\u00ac\u00ac(a \u2227 b)) = ((\u00ac\u00aca) \u2228 (\u00ac\u00acb))"))
    code, out = _run(tmp_path, _closure_of("present"), prelude=home / "prelude")
    assert code != 0, out
    assert "E2101" in out, out
    assert "law double_negation_keeps_the_meet of algebra Heyting" in out, out
    assert "is refuted; counterexample" in out, out

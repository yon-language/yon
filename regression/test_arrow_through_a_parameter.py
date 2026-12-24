"""An arrow passed to a fun is opaque as an arrow, not as an effect.

The post-composition - what the Yoneda embedding does to an arrow - is a fun whose parameters
are arrows: `after(f, g, x) { return f(g(x)) }`. The head `f` stays opaque, but `g` has a body,
so the beta of what is known goes through, and `after(f, same, x)` is `f(x)` by definition. What
the arrow passed in does is the caller's hypothesis: inside a proof fun only a certified fun may
be passed, and that is checked.

Layer/kind: frontend / end-to-end.
"""
import subprocess
from pathlib import Path

import pytest
from yon_programs import program

ROOT = Path(__file__).resolve().parent.parent
YONC = ROOT / "toolchain" / "yonc"

pytestmark = pytest.mark.skipif(not YONC.exists(), reason="toolchain/yonc missing")


def _build(tmp_path, entry):
    proj = tmp_path / "p"
    (proj / "w").mkdir(parents=True)
    (proj / "yon.toml").write_text('[package]\nname = "p"\n\n[world.W]\nobjects = ["P"]\n'
                                   'spaces = ["w"]\n\n[runtime]\nbackend = "memory"\n')
    (proj / "w" / "Topos.yon").write_text(program("test_arrow_through_a_parameter/_build_1.yon"))
    (proj / "w" / "P.yon").write_text(program("test_arrow_through_a_parameter/_build_2.yon"))
    (proj / "Entry.yon").write_text("place Entry {\n" + entry + "\n}\n")
    exe = tmp_path / "exe"
    return exe, subprocess.run([str(YONC), str(proj), "-o", str(exe)],
                               capture_output=True, text=True, timeout=300)


def test_the_beta_of_the_known_passes_under_an_opaque_head(tmp_path):
    """`after(twice, idn, x) = twice(x)` closes with `clear`: the identity is reduced away under
    a head the proof never looks into. Before, the body of `after` counted as effectful because
    its head is a parameter, so the fun had no delta rule and the two sides stayed apart."""
    exe, r = _build(tmp_path, program(
        "test_arrow_through_a_parameter/test_the_beta_of_the_known_passes_under_an_opaque_head_1.yon"))
    assert r.returncode == 0, r.stdout + r.stderr
    assert subprocess.run([str(exe)], capture_output=True, timeout=60).returncode == 42


def test_an_uncertified_arrow_in_a_proof_is_refused(tmp_path):
    """The beta through a parameter is sound only if what a proof passes terminates: a fun the
    termination check does not certify is refused where a proof passes it as an arrow."""
    _, r = _build(tmp_path, program(
        "test_arrow_through_a_parameter/test_an_uncertified_arrow_in_a_proof_is_refused_1.yon"))
    out = r.stdout + r.stderr
    assert r.returncode != 0 and "[E2010]" in out, out
    assert "proof fun at_spin" in out, out
    assert "it calls spin, which the termination check (SCT) does not certify" in out, out
    assert "a proof calls only proof funs and certified funs" in out, out


def test_the_same_square_is_proved_on_a_generic_arrow(tmp_path):
    """The square above with the arrow quantified: `after(f, same, x) = f(x)` for every f, which
    is the statement Yoneda asks for - the component of the identity at an arrow is that arrow,
    whatever the arrow is. Two things make it close. A call whose head is a variable of an arrow
    type is a call through a value, so the right side is a term the kernel can read; and the
    component of a generic fun, in a term the kernel reads, is the lambda it is, so the call
    through it meets the fun it stands for."""
    _, r = _build(tmp_path, program(
        "test_arrow_through_a_parameter/test_the_same_square_is_proved_on_a_generic_arrow_1.yon"))
    assert r.returncode == 0, r.stdout + r.stderr

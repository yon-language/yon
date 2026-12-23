"""A name bound where it is read is that binder, whatever fun of the program has the same name.

What a fun calls, whether it acts, whether it uses a proof: each is read on the names it does not
bind. A fun of the program never changes what the prelude does with a variable of the same name.
"""
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
YONC = ROOT / "toolchain" / "yonc"

pytestmark = pytest.mark.skipif(
    not (ROOT / "frontend/_build/default/yoner_emit_mlir.exe").exists(),
    reason="frontend emitter not built")


def _compile(tmp_path, body):
    src = tmp_path / "Entry.yon"
    src.write_text(body)
    return subprocess.run([str(YONC), str(src), "-o", str(tmp_path / "exe")], capture_output=True,
                          text=True, timeout=180)


def _runs(tmp_path, body):
    r = _compile(tmp_path, body)
    assert r.returncode == 0, r.stdout + r.stderr
    return subprocess.run([str(tmp_path / "exe")], timeout=30, capture_output=True).returncode


def _refused(tmp_path, body, code, words):
    r = _compile(tmp_path, body)
    out = r.stdout + r.stderr
    assert r.returncode != 0 and f"[{code}]" in out and words in out, out[-800:]


@pytest.mark.parametrize("body,code", [
    ("""place Entry {
  fun n(): Number { IO.print_num(1)
    return 1 }
  fun main: Number { l := (40, (2, Nil) ↪ Cons) ↪ Cons
    return List.length(l) + 40 } }
""", 42),
    ("""place Entry {
  fun k(): Number { IO.print_num(1)
    return 1 }
  fun g(a: Number): Number { k := a + 1
    return k }
  fun main: Number { return g(41) } }
""", 42),
    ("""place Entry {
  fun r(k: Number): Number { return if k > 0 then r(k - 1) else 0 }
  fun main: Number { l := (40, (2, Nil) ↪ Cons) ↪ Cons
    return List.length(List.reverse(l)) + 40 } }
""", 42),
    ("""place Entry {
  proof fun k(a: Number): a = a { return stay a }
  fun g(a: Number): Number { k := a + 1
    return k }
  fun main: Number { return g(41) } }
""", 42),
], ids=["a fun that acts, a variable of the prelude", "a fun that acts, a local",
        "a recursive fun, a variable of the prelude", "a proof, a local"])
def test_a_bound_name_is_no_fun(tmp_path, body, code):
    assert _runs(tmp_path, body) == code


def test_the_same_name_before_it_is_bound_is_the_proof(tmp_path):
    _refused(tmp_path, """place Entry {
  proof fun k(a: Number): a = a { return stay a }
  fun g(a: Number): Number { q := k(a)
    k := a + 1
    return k }
  fun main: Number { return g(41) } }
""", "E2010", "fun g calls proof fun k")


def test_a_fun_that_acts_is_still_seen(tmp_path):
    _refused(tmp_path, """place Entry {
  fun n(): Number { IO.print_num(1)
    return 1 }
  fun main: Number { return n() }
}
""", "E2019", "`main` acts")

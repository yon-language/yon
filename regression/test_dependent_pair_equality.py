"""Two dependent pairs are one type when their components are, the ends of a path included.

The binder is no part of the type. A proof of x = 1 is no proof of x = 2, wherever the pair is: alone,
in the result of a fun, in a list.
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
  fun mk(k: Number): (Σx : Number, x = 1) { return (1, stay 1) }
  fun use(f: Number -> (Σy : Number, y = 1)): Number { p := f(0)
    return p.fst }
  fun main: Number { return use(mk) } }
""", 1),
    ("""place Entry {
  fun mk: List<(Σx : Number, x = 1)> { return ((1, stay 1), Nil) ↪ Cons }
  fun use(l: List<(Σy : Number, y = 1)>): Number { return List.length(l) }
  fun main: Number { return use(mk) } }
""", 1),
], ids=["an arrow", "a list"])
def test_the_binder_is_no_part_of_the_type(tmp_path, body, code):
    assert _runs(tmp_path, body) == code


@pytest.mark.parametrize("body,words", [
    ("""place Entry {
  fun mk: (Σx : Number, x = 1) { return (1, stay 1) }
  fun use(p: (Σx : Number, x = 2)): Number { return p.fst }
  fun main: Number { return use(mk) } }
""", "use: parameter p expects"),
    ("""place Entry {
  fun mk(k: Number): (Σx : Number, x = 1) { return (1, stay 1) }
  fun use(f: Number -> (Σx : Number, x = 2)): Number { p := f(0)
    return p.fst }
  fun main: Number { return use(mk) } }
""", "use: parameter f expects"),
    ("""place Entry {
  fun mk: List<(Σx : Number, x = 1)> { return ((1, stay 1), Nil) ↪ Cons }
  fun use(l: List<(Σx : Number, x = 2)>): Number { return List.length(l) }
  fun main: Number { return use(mk) } }
""", "use: parameter l expects"),
    ("""place Entry {
  fun mk(y: Number): List<(Σx : Number, x = y)> { return ((y, stay y), Nil) ↪ Cons }
  fun use(y: Number, l: List<(Σy : Number, y = y)>): Number { return List.length(l) }
  fun main: Number { return use(3, mk(1)) } }
""", "use: parameter l expects"),
    ("""place Entry {
  fun mk(k: Number): (Σx : Number, x = 1) { return (1, stay 1) }
  fun use(f: Number -> (Text, Number)): Number { return 1 }
  fun main: Number { return use(mk) } }
""", "use: parameter f expects"),
], ids=["alone", "an arrow", "a list", "a binder with the name of a variable", "another base"])
def test_another_path_is_another_type(tmp_path, body, words):
    _refused(tmp_path, body, "E2001", words)

"""A fun between pairs is a value: a pair crosses a closure as every product in a slot does."""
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


@pytest.mark.parametrize("body,code", [
    ("""place Entry {
  fun ap<A, B>(x: A, f: A -> B): B { return f(x) }
  fun main: Number { p := ap(41, fun(x) => (x, 1))
    return p.fst + p.snd } }
""", 42),
    ("""place Entry {
  fun main: Number { s := Stream.iterate(fun(p) => (p.fst + 1, p.snd), (41, 7))
    return match List.head(List.reverse(Stream.take(s, 2))) { Found as p => p.fst, Absent => 0 } } }
""", 42),
    ("""place Entry {
  fun main: Number { s := Stream.iterate(fun(p) => (p.fst + 1, p.snd), (42, 7))
    l := Stream.take(s, 2)
    mut m := 0
    for every p in l { m <- if p.fst > m then p.fst else m }
    return m } }
""", 43),
    ("""place Entry {
  fun mk(f: Number -> Lookup<(Number, Number)>): Number { return match f(41) { Found as p => p.fst + p.snd, Absent => 0 } }
  fun main: Number { return mk(fun(x) => (x, 1) ↪ Found) } }
""", 42),
], ids=["inferred", "the step of a stream", "the elements of a stream", "in a Lookup"])
def test_a_fun_of_pairs_is_a_value(tmp_path, body, code):
    assert _runs(tmp_path, body) == code

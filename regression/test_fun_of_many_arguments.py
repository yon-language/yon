"""A fun is a value whatever the number of its arguments.

The closure that carries it is one word, and the dispatcher passes on as many arguments as the widest
fun of the program takes. What a lambda captures travels in the closure and takes none of them.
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


@pytest.mark.parametrize("body,code", [
    ("""place Entry {
  fun weigh(a: Number, b: Number, c: Number, d: Number, e: Number): Number { return a + 2 * b + 3 * c + 4 * d + 5 * e }
  fun main: Number { c := (weigh, 1)
    g := c.fst
    return g(1, 2, 3, 4, 5) } }
""", 55),
    ("""place Entry {
  fun weigh(a: Number, b: Number, c: Number, d: Number, e: Number): Number { return a + 2 * b + 3 * c + 4 * d + 5 * e }
  fun ap(f: (Number, Number, Number, Number, Number) -> Number): Number { return f(1, 2, 3, 4, 5) }
  fun main: Number { return ap(weigh) } }
""", 55),
    ("""place Entry {
  fun ap(f: (Number, Number, Number, Number, Number) -> Number): Number { return f(1, 2, 3, 4, 5) }
  fun main: Number { return ap(fun(a, b, c, d, e) => a + 2 * b + 3 * c + 4 * d + 5 * e) } }
""", 55),
    ("""place Entry {
  fun t(a: Text, b: Text, c: Text, d: Number, e: Text): Text { return a + b + c + e }
  fun main: Number { c := (t, 1)
    g := c.fst
    return Text.length(g("ab", "cd", "ef", 1, "ghi")) } }
""", 9),
], ids=["read off a pair", "passed", "a lambda", "on Text"])
def test_a_fun_of_five_arguments_is_a_value(tmp_path, body, code):
    assert _runs(tmp_path, body) == code


@pytest.mark.parametrize("body,code", [
    ("""place Entry {
  fun ap(f: (Number, Number) -> Number): Number { return f(1, 2) }
  fun main: Number { x := 3
    y := 5
    z := 7
    w := 24
    return ap(fun(a, b) => a + b + x + y + z + w) } }
""", 42),
    ("""place Entry {
  fun mk(x: Number, y: Number, z: Number, w: Number): (Number, Number) -> Number { return fun(a, b) => a + b + x + y + z + w }
  fun main: Number { f := mk(3, 5, 7, 24)
    return f(1, 2) } }
""", 42),
], ids=["passed", "given back"])
def test_the_captures_take_no_argument(tmp_path, body, code):
    assert _runs(tmp_path, body) == code


def test_a_missing_argument_is_refused(tmp_path):
    r = _compile(tmp_path, """place Entry {
  fun weigh(a: Number, b: Number, c: Number, d: Number, e: Number): Number { return a + 2 * b + 3 * c + 4 * d + 5 * e }
  fun main: Number { c := (weigh, 1)
    g := c.fst
    return g(1, 2, 3, 4) } }
""")
    out = r.stdout + r.stderr
    assert r.returncode != 0 and "[E2001]" in out and "expected Number, got Number -> Number" in out, out

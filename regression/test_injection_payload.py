"""An injection takes exactly the payload of its arm.

An arm with several payloads takes the tuple spread over them; an arm with one payload takes the
tuple itself, which is one value of a product.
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
  fun main: Number { n := 22
    h := (n, n - 1) ↪ Found
    return match h { Found as p => p.fst + p.snd - 1, Absent => 0 } } }
""", 42),
    ("""place Entry {
  fun mk(n: Number): Lookup<(Number, Number)> { return (n, n - 1) ↪ Found }
  fun main: Number { return match mk(22) { Found as p => p.fst + p.snd - 1, Absent => 0 } } }
""", 42),
    ("""place Entry {
  fun main: Number { h := (1, 20, 21) ↪ Found
    return match h { Found as p => p.fst + p.snd.fst + p.snd.snd, Absent => 0 } } }
""", 42),
    ("""place Entry {
  fun main: Number { h := ("ab", 3) ↪ Found
    return match h { Found as p => Text.length(p.fst) + p.snd, Absent => 0 } } }
""", 5),
    ("""place Entry {
  fun main: Number { h := (40, 2) ↪ Lookup.Found
    return match h { Found as p => p.fst + p.snd, Absent => 0 } } }
""", 42),
    ("""place Entry {
  fun main: Number { p := (40, 2)
    h := p ↪ Found
    return match h { Found as p => p.fst + p.snd, Absent => 0 } } }
""", 42),
], ids=["inferred", "expected", "a triple", "Text and Number", "named with its house", "a name"])
def test_an_arm_with_one_payload_takes_the_pair(tmp_path, body, code):
    assert _runs(tmp_path, body) == code


@pytest.mark.parametrize("body,code", [
    ("""place Shot { this > Hit Number Number :U Miss }
place Entry {
  fun main: Number { h := (22, 20) ↪ Hit
    return match h { Hit as (a, b) => a + b, Miss => 0 } } }
""", 42),
    ("""place Entry {
  fun main: Number { l := ((40, 2), Nil) ↪ Cons
    return match l { Nil => 0, Cons as (h, t) => h.fst + h.snd } } }
""", 42),
], ids=["two Number", "a pair in a list"])
def test_an_arm_with_two_payloads_takes_them_spread(tmp_path, body, code):
    assert _runs(tmp_path, body) == code


@pytest.mark.parametrize("body,words", [
    ("""place Shot { this > Hit Number Number :U Miss }
place Entry {
  fun main: Number { h := (22, 20, 1) ↪ Hit
    return 0 } }
""", "arm Hit: expected 2 payload(s), got 3"),
    ("""place Entry {
  fun mk: Lookup<Number> { return (1, 2) ↪ Found }
  fun main: Number { return 0 } }
""", "expected Number, got Sigma"),
    ("""place Entry {
  fun main: Number { h := (1, "a") ↪ Found
    return match h { Found as p => p.snd, Absent => 0 } } }
""", "expected Number, got Text"),
], ids=["three for two", "a pair for a Number", "read at another type"])
def test_another_payload_is_refused(tmp_path, body, words):
    r = _compile(tmp_path, body)
    out = r.stdout + r.stderr
    assert r.returncode != 0 and "[E2001]" in out and words in out, out[-800:]

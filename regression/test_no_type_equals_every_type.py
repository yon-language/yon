"""No type is equal to every type.

What the checker does not know is an unknown of one place, solved by the uses and refused if open.
The operations of a stream have the type of their arrows, and the fun they take is checked: a fold is
the one map out of the stream that a start and a step give, and its value is the state. A fun that
does not write its result has the type its body gives it, at every use.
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
    src.write_text("place Entry {\n" + body + "}\n")
    return subprocess.run([str(YONC), str(src), "-o", str(tmp_path / "exe")], capture_output=True,
                          text=True, timeout=180)


def _on_a_stream(use):
    return ("  fun main(): Number {\n    s := produce {\n      emit 40\n      emit 2\n    }\n"
            f"    {use}\n  }}\n")


def _runs(tmp_path, body):
    r = _compile(tmp_path, body)
    assert r.returncode == 0, r.stdout + r.stderr
    return subprocess.run([str(tmp_path / "exe")], timeout=30, capture_output=True).returncode


def _refused(tmp_path, body, *words):
    r = _compile(tmp_path, body)
    out = r.stdout + r.stderr
    assert r.returncode != 0 and "[E2001]" in out and "exception" not in out, out[-800:]
    for w in words:
        assert w in out, out[-800:]


@pytest.mark.parametrize("use,code", [
    ("return s.fold(0, fun(a, v) => a + v)", 42),
    ('return Text.length(s.fold("", fun(a, v) => a + "x"))', 2),
    ("n := s.fold(0, fun(a: Int64, v: Number) => a + 21)\n    return if n == 42 then 42 else 1", 42),
], ids=["a Number", "a Text", "an Int64"])
def test_a_fold_is_a_value_of_its_state(tmp_path, use, code):
    assert _runs(tmp_path, _on_a_stream(use)) == code


@pytest.mark.parametrize("use,words", [
    ("t := s.fold(0, fun(a, v) => a + v)\n    return Text.length(t)", "expects Text, got Number"),
    ('return s.fold(0, fun(a, v) => "a")', "expected Number, got Text"),
    ("return s.fold(0, fun(a: Number, v: Text) => a)", "lambda parameter v: expected Number, got Text"),
    ('return s.fold("a", fun(a: Number, v: Number) => a + v)', "expected Number, got Text"),
    ("return s.fold(0, nobody)", "unknown identifier: nobody"),
], ids=["read as a Text", "the step leaves the state", "the element", "the start", "no such fun"])
def test_a_fold_of_another_type_is_refused(tmp_path, use, words):
    _refused(tmp_path, _on_a_stream(use), words)


@pytest.mark.parametrize("use,words", [
    ("d := s.map(fun(x) => x * 2)\n    return 0", "map of a stream is a Wire<Number>, and it has no lowering yet"),
    ("d := s.filter(fun(x) => x > 2)\n    return 0",
     "filter of a stream is a Wire<Number>, and it has no lowering yet"),
    ("d := s.filter(fun(x) => x + 1)\n    return 0", "expected Boolean, got Number"),
], ids=["map", "filter", "a predicate that is a Number"])
def test_what_has_no_lowering_is_refused_by_the_checker(tmp_path, use, words):
    _refused(tmp_path, _on_a_stream(use), words)


@pytest.mark.parametrize("call,name", [
    ("take(1, 1)", "take"), ("sum_take(1, 3)", "sum_take"), ("iterate(1, 0)", "iterate")],
    ids=["take", "sum_take", "iterate"])
def test_an_operation_of_the_streams_is_named_with_its_house(tmp_path, call, name):
    """The bare name is no arrow: the refusal says which houses hold it, and to write one."""
    _refused(tmp_path, f"  fun main: Number {{ return {call} }}\n",
             f"{name} is in")
    _refused(tmp_path, f"  fun main: Number {{ return {call} }}\n",
             f"Stream.{name}")


def test_a_result_nobody_writes_is_that_of_the_body(tmp_path):
    body = ("  fun mk { return (41, Nil) ↪ Cons }\n  fun main: Number {\n    mut s := 1\n"
            "    for every x in mk { s <- s + x }\n    return s\n  }\n")
    assert _runs(tmp_path, body) == 42


@pytest.mark.parametrize("result,use,words", [
    ('"a"', "return mk + 1", "got Text and Number"),
    ('("a", Nil) ↪ Cons', "mut s := 1\n    for every x in mk { s <- s + x }\n    return s",
     "got Number and Text"),
], ids=["a Text", "a list of Text"])
def test_a_result_nobody_writes_is_no_other(tmp_path, result, use, words):
    _refused(tmp_path, f"  fun mk {{ return {result} }}\n  fun main: Number {{\n    {use}\n  }}\n", words)


@pytest.mark.parametrize("lam,arg", [
    ("fun(x) => { y := x + 1 return y }", "41"),
    ("fun(b) => { y := if b then 42 else 1 return y }", "true"),
    ("fun(l) => { y := List.length(l) + 41 return y }", "(1, Nil) ↪ Cons"),
    ("fun(t) => { y := Text.length(t) + 40 return y }", '"ab"'),
], ids=["a Number", "a Boolean", "a List", "a Text"])
def test_a_parameter_nobody_writes_rides_the_slot_of_the_closure(tmp_path, lam, arg):
    assert _runs(tmp_path, f"  fun main: Number {{\n    k := {lam}\n    return k({arg})\n  }}\n") == 42

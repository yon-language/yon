"""A generic value is used at one instance.

A fun `∀T. T -> T` named as a value, and the point `Nil` of `List<V>`, are the component of a family
at one type. The type is an unknown of the place where the value stands: the use fixes it, two uses
fix it to one type, and a program that leaves it open is refused.
"""
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
FRONTEND = ROOT / "frontend" / "_build" / "default" / "yoner_emit_mlir.exe"
YONC = ROOT / "toolchain" / "yonc"

pytestmark = pytest.mark.skipif(not FRONTEND.exists(), reason="frontend emitter not built")

_ID = "  fun id<T>(x: T): T { return x }\n"
_AP = "  fun ap<A, B>(f: A -> B, x: A): B { return f(x) }\n"
_MAIN = "  fun main: Number { return 0 }\n"


def _check(tmp_path, body):
    src = tmp_path / "Entry.yon"
    src.write_text("place Entry {\n" + body + "}\n")
    r = subprocess.run([str(FRONTEND), str(src)], capture_output=True, text=True, timeout=120)
    return r.returncode, r.stderr


def _refused(tmp_path, body, words):
    rc, err = _check(tmp_path, body)
    assert rc != 0 and "[E2001]" in err and words in err, (rc, err[-600:])


@pytest.mark.parametrize("body", [
    pytest.param(_ID + "  fun g: Number -> Number { return id }\n" + _MAIN, id="returned"),
    pytest.param(_ID + _AP + "  fun main: Number { return ap(id, 3) }\n", id="passed"),
    pytest.param(_ID + "  fun main: Number {\n    f := id\n    return f(3)\n  }\n", id="bound"),
])
def test_a_generic_fun_is_a_value_at_the_instance_of_its_use(tmp_path, body):
    rc, err = _check(tmp_path, body)
    assert rc == 0, err


@pytest.mark.parametrize("body,words", [
    pytest.param(_ID + "  fun g: Number -> Text { return id }\n" + _MAIN,
                 "expected Number -> Text, got Number -> Number", id="returned"),
    pytest.param(_ID + _AP + "  fun main: Text { return ap(id, 3) }\n",
                 "expected Text, got Number", id="passed"),
    pytest.param(_ID + "  fun con(f: Number -> Text): Text { return f(1) }\n"
                 "  fun main: Number {\n    t := con(id)\n    return 0\n  }\n",
                 "parameter f expects Number -> Text, got Number -> Number", id="argument"),
    pytest.param(_ID + "  fun main: Text {\n    f := id\n    return f(3)\n  }\n",
                 "expected Text, got Number", id="bound"),
    pytest.param("  fun first<A, B>(x: A, y: B): A { return x }\n"
                 "  fun g: Number -> Number -> Text { return first }\n" + _MAIN,
                 "expected Number -> Number -> Text, got Number -> Number -> Number", id="two parameters"),
])
def test_a_generic_fun_is_no_value_of_another_arrow(tmp_path, body, words):
    _refused(tmp_path, body, words)


def _runs(tmp_path, body):
    src = tmp_path / "Entry.yon"
    src.write_text("place Entry {\n" + body + "}\n")
    r = subprocess.run([str(YONC), str(src), "-o", str(tmp_path / "exe")], capture_output=True,
                       text=True, timeout=180)
    assert r.returncode == 0, r.stdout + r.stderr
    return subprocess.run([str(tmp_path / "exe")], timeout=30).returncode


@pytest.mark.parametrize("body", [
    pytest.param("  fun main: Number {\n    f := id\n    return f(42)\n  }\n", id="bound"),
    pytest.param("  fun main: Number { return ap(id, 42) }\n", id="passed"),
    pytest.param("  fun g: Number -> Number { return id }\n"
                 "  fun main: Number {\n    h := g\n    return h(42)\n  }\n", id="returned"),
    pytest.param("  fun main: Number {\n    r := (id, 42)\n    return r.fst(r.snd)\n  }\n", id="in a pair"),
    pytest.param("  fun main: Number {\n    l := (id, Nil) ↪ Cons\n    mut s := 0\n"
                 "    for every f in l { s <- s + f(42) }\n    return s\n  }\n", id="in a list"),
])
def test_a_generic_fun_named_as_a_value_runs(tmp_path, body):
    assert _runs(tmp_path, _ID + _AP + body) == 42


@pytest.mark.parametrize("fun,use", [
    ("twice(x: Int64): Int64 { return x + x }", "s <- if f(21) == 42 then 42 else 1"),
    ("large(x: Number): Boolean { return x > 2 }", "s <- if f(21) then 42 else 1"),
    ("one(x: Number): List<Number> { return (x, Nil) ↪ Cons }", "for every y in f(42) { s <- s + y }"),
], ids=["Int64", "Boolean", "a place"])
def test_a_list_holds_funs_of_every_carrier(tmp_path, fun, use):
    name = fun.split("(")[0]
    assert _runs(tmp_path, f"  fun {fun}\n  fun main: Number {{\n    l := ({name}, Nil) ↪ Cons\n"
                 f"    mut s := 0\n    for every f in l {{ {use} }}\n    return s\n  }}\n") == 42


def test_the_uses_of_an_empty_list_fix_its_element(tmp_path):
    entry = ("  fun main: Number {\n    mut r := Nil\n    r <- (1, r) ↪ Cons\n    r <- (41, r) ↪ Cons\n"
             "    mut s := 0\n    for every x in r { s <- s + x }\n    return s\n  }\n")
    assert _runs(tmp_path, entry) == 42


@pytest.mark.parametrize("value", [
    "(1, Nil) ↪ Cons", '("a", Nil) ↪ Cons', "(1, List.Nil) ↪ Cons", "((1, Nil) ↪ Cons, Nil) ↪ Cons"])
def test_the_value_around_an_empty_list_fixes_its_element(tmp_path, value):
    rc, err = _check(tmp_path, f"  fun main: Number {{\n    l := {value}\n    return 0\n  }}\n")
    assert rc == 0, err


@pytest.mark.parametrize("body,words", [
    pytest.param("  fun main: Number {\n    mut r := Nil\n    r <- (1, r) ↪ Cons\n"
                 "    r <- (\"a\", r) ↪ Cons\n    return 0\n  }\n",
                 "expected Number, got Text", id="a variable"),
    pytest.param("  fun f: List<Text> { return (1, List.Nil) ↪ Cons }\n" + _MAIN,
                 "expected Text, got Number", id="a qualified point"),
    pytest.param("  fun main: Number {\n    r := Nil\n    a := (1, r) ↪ Cons\n"
                 "    b := (\"x\", r) ↪ Cons\n    return 0\n  }\n",
                 "expected List<Text>, got List<Number>", id="a value"),
])
def test_an_empty_list_holds_one_type(tmp_path, body, words):
    _refused(tmp_path, body, words)


def test_an_empty_list_of_no_type_is_refused(tmp_path):
    _refused(tmp_path, "  fun main: Number {\n    r := Nil\n    return 0\n  }\n",
             "ambiguous call of Nil: neither its arguments nor the use of its result fix its type parameter V")

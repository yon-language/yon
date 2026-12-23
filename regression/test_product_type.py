"""(K, V) in a type is the non-dependent product, the Sigma that already exists.

The parentheses are syntax for Sigma with a fibre that ignores its point: no new type and no place
behind them. A value is built with pair and read with fst and snd, a value written with one form
flows into the other, and a wrong component is refused by the check that a Sigma already has. Before
an arrow the same parentheses stay the arguments of a fun. Three components have no reading in a type
and the refusal shows the nested form.

Layer/kind: frontend + native / end-to-end.
"""
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest
from yon_programs import program

ROOT = Path(__file__).resolve().parent.parent
YONC = ROOT / "toolchain" / "yonc"
YONFMT = ROOT / "frontend" / "_build" / "default" / "yonfmt.exe"

pytestmark = pytest.mark.skipif(not YONC.exists(), reason="toolchain/yonc missing")


def _compile(tmp_path, src):
    f = tmp_path / "p.yon"
    f.write_text(src)
    exe = tmp_path / "exe"
    r = subprocess.run([str(YONC), str(f), "-o", str(exe)],
                       capture_output=True, text=True, timeout=300)
    return r, exe


def _entry(body, main):
    return "place Entry {\n" + body + "  fun main: Number { " + main + " }\n}\n"


def _runs(tmp_path, body, main):
    r, exe = _compile(tmp_path, _entry(body, main))
    assert r.returncode == 0, r.stdout + r.stderr
    return subprocess.run([str(exe)], capture_output=True, text=True, timeout=30).returncode


def _refused(tmp_path, body, main, *words):
    r, _ = _compile(tmp_path, _entry(body, main))
    out = r.stdout + r.stderr
    assert r.returncode != 0, out
    assert "Fatal error" not in out, out
    assert "exception" not in out.lower(), out
    for w in words:
        assert w in out, out
    return out


def _mlir(tmp_path, name, src):
    """The MLIR of a source. Every program is called p.yon, in a directory of its own: the name of a
    file does not enter the comparison."""
    d = tmp_path / name
    d.mkdir()
    (d / "p.yon").write_text(src)
    r = subprocess.run([str(YONC), "--emit=mlir", "p.yon"], cwd=d,
                       capture_output=True, text=True, timeout=300)
    assert r.returncode == 0, r.stdout + r.stderr
    return (d / "p.topos.mlir").read_text()


# the three examples shown to Antonio, written with the parentheses

def test_a_product_swaps_its_components(tmp_path):
    body = program("test_product_type/test_a_product_swaps_its_components_1.yon")
    assert _runs(tmp_path, body, "return swap((7, true)).snd") == 7


def test_a_generic_reads_its_parameters_from_a_product(tmp_path):
    body = program("test_product_type/test_a_generic_reads_its_parameters_from_a_product_1.yon")
    assert _runs(tmp_path, body, "return first((42, 7))") == 42


def test_a_list_holds_products(tmp_path):
    body = program("test_product_type/test_a_list_holds_products_1.yon")
    assert _runs(tmp_path, body, "return keys(List.cons((1, 2), List.empty))") == 1


# nesting, the other component and the other positions of a type

def test_a_product_nests(tmp_path):
    body = program("test_product_type/test_a_product_nests_1.yon")
    assert _runs(tmp_path, body, "return mid((1, (42, 3)))") == 42


def test_the_second_component(tmp_path):
    body = program("test_product_type/test_the_second_component_1.yon")
    assert _runs(tmp_path, body, "return second((42, 7))") == 7


def test_a_product_as_a_result(tmp_path):
    body = program("test_product_type/test_a_product_as_a_result_1.yon")
    assert _runs(tmp_path, body, "return twin(41).snd") == 42


def test_a_product_nests_on_the_left(tmp_path):
    body = program("test_product_type/test_a_product_nests_on_the_left_1.yon")
    assert _runs(tmp_path, body, "return head(((1, 42), 3))") == 42


def test_a_product_with_components_of_different_types(tmp_path):
    body = program("test_product_type/test_a_product_with_components_of_different_types_1.yon")
    assert _runs(tmp_path, body, 'return size(("a", 42))') == 42


# no new type: the parentheses, Sigma and the meet of two paths are one product

def test_a_product_flows_into_its_sigma(tmp_path):
    body = (program("test_product_type/test_a_product_flows_into_its_sigma_1.yon"))
    assert _runs(tmp_path, body, "return down(up((42, 7))).fst") == 42


def test_the_parentheses_compile_to_the_sigma_they_stand_for(tmp_path):
    main = "  fun main: Number { return f((42, 7)) }\n}\n"
    parens = "place Entry {\n  fun f(p: (Number, Number)): Number { return p.fst }\n" + main
    sigma = "place Entry {\n  fun f(p: Σ_ : Number, Number): Number { return p.fst }\n" + main
    assert _mlir(tmp_path, "a", parens) == _mlir(tmp_path, "b", sigma)


def test_a_meet_of_paths_is_the_product_of_the_paths(tmp_path):
    body = (program("test_product_type/test_a_meet_of_paths_is_the_product_of_the_paths_1.yon"))
    assert _runs(tmp_path, body, "_p := first_of(42, both(42))\n  return 42") == 42


def test_no_place_stands_behind_the_parentheses(tmp_path):
    body = program("test_product_type/test_no_place_stands_behind_the_parentheses_1.yon")
    _refused(tmp_path, body, "return 0", "E2001", "unknown user type: Pair")


def test_a_wrong_component_is_refused(tmp_path):
    body = program("test_product_type/test_a_wrong_component_is_refused_1.yon")
    _refused(tmp_path, body, "return f((1, 2))", "E2001", "parameter p expects")


def test_a_component_read_at_the_wrong_type_is_refused(tmp_path):
    body = program("test_product_type/test_a_component_read_at_the_wrong_type_is_refused_1.yon")
    _refused(tmp_path, body, 'return f((1, "a"))', "E2001", "type mismatch")


# before an arrow the parentheses are the arguments of a fun

ADD = program("test_product_type/module_1.yon")


def test_before_an_arrow_they_are_two_arguments(tmp_path):
    body = program("test_product_type/test_before_an_arrow_they_are_two_arguments_1.yon")
    assert _runs(tmp_path, body, "return apply(add)") == 42


def test_before_an_arrow_the_two_arguments_are_not_a_pair(tmp_path):
    body = program("test_product_type/test_before_an_arrow_the_two_arguments_are_not_a_pair_1.yon")
    _refused(tmp_path, body, "return apply(add)", "E2001", "HOF f: parameter expects Number")


def test_three_arguments_before_an_arrow_stay_arguments(tmp_path):
    body = (program("test_product_type/test_three_arguments_before_an_arrow_stay_arguments_1.yon"))
    assert _runs(tmp_path, body, "return apply(add3)") == 42


def test_a_product_as_one_argument_is_written_in_its_own_parentheses(tmp_path):
    body = (program("test_product_type/test_a_product_as_one_argument_is_written_in_its_own_parentheses_1.yon"))
    assert _runs(tmp_path, body, "return apply(left)") == 42


def test_a_product_as_one_of_two_arguments(tmp_path):
    body = (program("test_product_type/test_a_product_as_one_of_two_arguments_1.yon"))
    assert _runs(tmp_path, body, "return apply(plus)") == 42


def test_a_product_after_an_arrow(tmp_path):
    body = (program("test_product_type/test_a_product_after_an_arrow_1.yon"))
    assert _runs(tmp_path, body, "return apply(twin)") == 42


# three components have no reading

@pytest.mark.parametrize("ty", [
    "(Number, Number, Number)",
    "(Number, Number, Number, Number)",
    "List<(Number, Number, Number)>",
    "(Number, (Number, Number, Number))",
])
def test_three_components_are_refused_with_the_nested_form(tmp_path, ty):
    body = f"  fun f(p: {ty}): Number {{ return 0 }}\n"
    _refused(tmp_path, body, "return 0",
             "E1003", "a product has two components", "(A, (B, C))")


def test_three_components_as_a_result_are_refused(tmp_path):
    body = "  fun f: (Number, Number, Number) { return 0 }\n"
    _refused(tmp_path, body, "return 0",
             "E1003", "a product has two components", "(A, (B, C))")


def test_the_nested_form_of_the_refusal_compiles(tmp_path):
    body = program("test_product_type/test_the_nested_form_of_the_refusal_compiles_1.yon")
    assert _runs(tmp_path, body, "return last((1, (2, 42)))") == 42


# a path is a component of a product through the meet: without a ∧ its `=` stays out of the parentheses

def test_a_path_in_the_parentheses_is_a_parse_error(tmp_path):
    body = "  fun f(a: Number, q: (a = a, a = a)): Number { return 0 }\n"
    _refused(tmp_path, body, "return 0", "PARSE ERROR", "E1001")


# the grammar decides the parentheses before an arrow without a conflict

@pytest.mark.skipif(not shutil.which("menhir"), reason="menhir missing")
def test_the_grammar_has_no_conflict(tmp_path):
    shutil.copy(ROOT / "frontend" / "parser.mly", tmp_path / "parser.mly")
    r = subprocess.run(["menhir", "--interpret", "parser.mly"], cwd=tmp_path, stdin=subprocess.DEVNULL,
                       capture_output=True, text=True, timeout=300)
    out = r.stdout + r.stderr
    assert r.returncode == 0, out
    assert "conflict" not in out, out
    assert "Warning" not in out, out


# what the formatter writes is the same program

def _formatted_is_the_same_program(tmp_path, fun):
    src = _entry(fun, "return 0")
    f = tmp_path / "p.yon"
    f.write_text(src)
    r = subprocess.run([str(YONFMT), str(f)], capture_output=True, text=True, timeout=60)
    assert r.returncode == 0, r.stdout + r.stderr
    assert _mlir(tmp_path, "before", src) == _mlir(tmp_path, "after", r.stdout), r.stdout


@pytest.mark.skipif(not YONFMT.exists(), reason="yonfmt missing")
@pytest.mark.parametrize("fun", [
    program("test_product_type/test_the_formatter_keeps_the_program_1.yon"),
    program("test_product_type/test_the_formatter_keeps_the_program_2.yon"),
])
def test_the_formatter_keeps_the_program(tmp_path, fun):
    _formatted_is_the_same_program(tmp_path, fun)


# the formatter writes a Sigma domain without its parentheses, and the arrow enters the fibre
@pytest.mark.xfail(strict=True, raises=AssertionError,
                   reason="a Sigma as the only domain of an arrow is formatted as a Sigma of an arrow")
@pytest.mark.skipif(not YONFMT.exists(), reason="yonfmt missing")
@pytest.mark.parametrize("fun", [
    program("test_product_type/test_the_formatter_keeps_a_sigma_domain_1.yon"),
    program("test_product_type/test_the_formatter_keeps_a_sigma_domain_2.yon"),
])
def test_the_formatter_keeps_a_sigma_domain(tmp_path, fun):
    _formatted_is_the_same_program(tmp_path, fun)


# a field of a place

def _project(tmp_path, places, main):  # one place Holder beside the Entry, in a world of its own
    proj = tmp_path / "proj"
    proj.mkdir()
    (proj / "yon.toml").write_text(
        '[package]\nname = "holder"\n\n[world.W]\nobjects = ["Holder"]\n\n[runtime]\nbackend = "memory"\n')
    (proj / "Holder.yon").write_text(places)
    (proj / "Entry.yon").write_text(main)
    exe = tmp_path / "exe"
    r = subprocess.run([str(YONC), str(proj), "-o", str(exe)],
                       capture_output=True, text=True, timeout=300)
    assert r.returncode == 0, r.stdout + r.stderr
    return subprocess.run([str(exe)], capture_output=True, text=True, timeout=30).returncode


FORMS = ["(Number, Number)", "Σx : Number, Number"]
FIELD = ("place Entry {\n  fun main: Number {\n"
         "    h := Holder ⟨ both (40, 2) ⟩\n"
         "    return h.both.%s\n  }\n}\n")


@pytest.mark.parametrize("ty", FORMS)
def test_the_first_component_of_a_field(tmp_path, ty):
    assert _project(tmp_path, f"place Holder {{\n  both {ty}\n}}\n", FIELD % "fst") == 40


@pytest.mark.parametrize("ty", FORMS)
def test_the_second_component_of_a_field(tmp_path, ty):
    assert _project(tmp_path, f"place Holder {{\n  both {ty}\n}}\n", FIELD % "snd") == 2


# a field of product type holds the handle of a record in the heap: it is built, read, moved and
# merged by the handle, never by a struct in the room of one word. Each use runs as it is and with
# AddressSanitizer on the generated code, which sees a write or a read outside the room of a field.

_PAIR = "(Number, Number)"
_USES_TOML = '[package]\nname = "holder"\n\n[world.W]\nobjects = [%s]\n\n[runtime]\nbackend = "memory"\n'
_USES_FUNS = ("  fun ident(x: Number): Number { return x }\n"
              "  fun pick(a: Number, b: Number): Number { return a }\n"
              f"  fun swap(p: {_PAIR}): {_PAIR} {{ return (p.snd, p.fst) }}\n"
              f"  fun later(p: {_PAIR}, q: {_PAIR}): {_PAIR} {{ return q }}\n")
_NEW_A = "    a := A ⟨ v 1\n      both (40, 2) ⟩\n"
_NEW_B = "    b := B ⟨ v 9\n      both (5, 6) ⟩\n"
_SHIFT = "  move Shift from A to B {\n    v to v by ident\n%s  }\n"
USES = {
    "built and read, first": (["A"], "", _NEW_A + "    return a.both.fst\n", 40),
    "built and read, second": (["A"], "", _NEW_A + "    return a.both.snd\n", 2),
    "moved": (["A", "B"], _SHIFT % "",
              _NEW_A + "    n := Shift(a)\n    return n.both.fst\n", 40),
    "moved by a function": (["A", "B"], _SHIFT % "    both to both by swap\n",
                            _NEW_A + "    n := Shift(a)\n    return n.both.fst\n", 2),
}


def _uses_project(tmp_path, ty, places, decls, body):
    proj = tmp_path / "proj"
    proj.mkdir()
    (proj / "yon.toml").write_text(_USES_TOML % ", ".join(f'"{p}"' for p in places))
    (proj / "Places.yon").write_text("".join(f"place {p} {{\n  v Number\n  both {ty}\n}}\n" for p in places))
    (proj / "Entry.yon").write_text("place Entry {\n" + _USES_FUNS + decls + "  fun main: Number {\n"
                                    + body + "  }\n}\n")
    return proj


def _asan_build(proj, exe):
    """The program with AddressSanitizer on the generated code: yonc stops at the LLVM IR, every
    function of it is marked sanitize_address (a C front end marks its own; yonc's IR has no
    marks), clang compiles it with -fsanitize=address, and the link takes the runtime of the repo."""
    clang = shutil.which("clang")
    if clang is None:
        pytest.fail("no clang on the PATH: the build with AddressSanitizer needs it")
    work = exe.parent / (exe.name + ".work")
    work.mkdir()
    ll = work / "prog.ll"
    r = subprocess.run([str(YONC), "--emit=ll", str(proj), "-o", str(ll)],
                       capture_output=True, text=True, timeout=300)
    assert r.returncode == 0, r.stdout + r.stderr
    marked = re.sub(r"^(define .*\)) (#\d+ )?\{$", r"\1 sanitize_address \2{", ll.read_text(), flags=re.M)
    assert "sanitize_address" in marked, "no function of the IR was marked"
    (work / "prog.asan.ll").write_text(marked)
    def cc(*args):
        c = subprocess.run([clang, *args], capture_output=True, text=True, timeout=300)
        if c.returncode != 0 and "-fsanitize=address" in args and "sanitizer" in c.stderr.lower():
            pytest.fail("clang has no AddressSanitizer here:\n" + c.stderr[-2000:])
        assert c.returncode == 0, c.stderr[-2000:]
    cc("-fsanitize=address", "-fno-omit-frame-pointer", "-g", "-O0", "-Wno-override-module",
       "-c", str(work / "prog.asan.ll"), "-o", str(work / "prog.o"))
    objs = re.search(r'^RUNTIME_OBJS_LIST="([^"]*)"', YONC.read_text(), flags=re.M).group(1).split()
    backend = work / "backend.c"
    backend.write_text('#include <stdlib.h>\n__attribute__((constructor)) static void b(void) '
                       '{ setenv("YON_BACKEND", "memory", 0); }\n')
    cc("-c", str(backend), "-o", str(work / "backend.o"))
    nopie = [] if sys.platform == "darwin" else ["-no-pie"]
    cc("-fsanitize=address", *nopie, str(work / "prog.o"), *[str(ROOT / "runtime" / o) for o in objs],
       str(work / "backend.o"), "-lpthread", "-lm", "-o", str(exe))


@pytest.mark.parametrize("use", list(USES), ids=[u.replace(" ", "_").replace(",", "") for u in USES])
@pytest.mark.parametrize("ty", FORMS)
def test_a_product_field_is_built_read_moved_and_merged_by_its_handle(tmp_path, ty, use):
    places, decls, body, want = USES[use]
    proj = _uses_project(tmp_path, ty, places, decls, body)
    exe = tmp_path / "exe"
    r = subprocess.run([str(YONC), str(proj), "-o", str(exe)], capture_output=True, text=True, timeout=300)
    assert r.returncode == 0, r.stdout + r.stderr
    assert subprocess.run([str(exe)], capture_output=True, timeout=30).returncode == want
    asan = tmp_path / "exe-asan"
    _asan_build(proj, asan)
    run = subprocess.run([str(asan)], capture_output=True, text=True, timeout=60,
                         env=dict(os.environ, ASAN_OPTIONS="detect_leaks=0"))
    assert "ERROR: AddressSanitizer" not in run.stderr, run.stderr[-3000:]
    assert run.returncode == want, (run.returncode, run.stderr[-2000:])


def test_a_pair_has_no_other_field(tmp_path):
    _refused(tmp_path, "  fun k(p: (Number, Number)): Number { return p.third }\n", "return k((1, 2))",
             "E2001", "a pair has two fields, its parts `fst` and `snd`, and no field third")


def test_a_place_may_have_a_field_with_the_name_of_a_part(tmp_path):
    main = ("place Entry {\n  fun main: Number {\n    h := Holder ⟨ fst 40\n      snd 2 ⟩\n"
            "    return h.fst + h.snd\n  }\n}\n")
    assert _project(tmp_path, "place Holder {\n  fst Number\n  snd Number\n}\n", main) == 42


def test_a_house_may_have_a_fun_named_pair(tmp_path):
    body = "  fun pair(a: Number, b: Number): Number { return a + b }\n"
    assert _runs(tmp_path, body, "return pair(40, 2)") == 42


@pytest.mark.parametrize("use", ["return r.fst(r.snd)", "f := r.fst\n    return f(r.snd)"],
                         ids=["applied", "named"])
def test_a_fun_read_off_a_pair_is_applied(tmp_path, use):
    src = ("place Entry {\n  fun inc(x: Number): Number { return x + 1 }\n"
           "  fun mk: Σf : Number -> Number, Number { return (inc, 41) }\n"
           "  fun main: Number {\n    r := mk\n    " + use + "\n  }\n}\n")
    r, exe = _compile(tmp_path, src)
    out = r.stdout + r.stderr
    assert r.returncode == 0, out
    assert subprocess.run([str(exe)], timeout=30).returncode == 42


@pytest.mark.parametrize("pair,use,words", [
    ("(inc, 1)", 'r.fst("a")', "expected Number, got Text"),
    ("(1, inc)", 'r.snd("a")', "expected Number, got Text"),
    ("(inc, 1)", "r.fst(nobody)", "unknown identifier: nobody"),
    ("(inc, 1)", "r.fst(1, 2)", "application: head is not a function, got Number"),
], ids=["first", "second", "unknown name", "one argument too many"])
def test_a_fun_read_off_a_pair_checks_its_argument(tmp_path, pair, use, words):
    src = ("place Entry {\n  fun inc(x: Number): Number { return x + 1 }\n"
           "  fun main: Number {\n    r := " + pair + "\n    return " + use + "\n  }\n}\n")
    r, _ = _compile(tmp_path, src)
    out = r.stdout + r.stderr
    assert r.returncode != 0 and "[E2001]" in out and words in out, out[-600:]


_FUNS = ("  fun inc(x: Number): Number { return x + 1 }\n"
         "  fun add(x: Number, y: Number): Number { return x + y }\n"
         "  fun twice(x: Int64): Int64 { return x + x }\n"
         "  fun large(x: Number): Boolean { return x > 2 }\n"
         "  fun one(x: Number): List<Number> { return (x, Nil) ↪ Cons }\n"
         "  fun word(x: Number): Text { return \"ab\" }\n")


@pytest.mark.parametrize("pair,use", [
    ("(add, 40)", "return r.fst(r.snd, 2)"),
    ("(41, inc)", "return r.snd(r.fst)"),
    ("(inc, 40)", "return r.fst(r.fst(r.snd))"),
    ("(twice, 1)", "return if r.fst(21) == 42 then 42 else 1"),
    ("(large, 1)", "return if r.fst(3) then 42 else 1"),
    ("(word, 1)", 'return if r.fst(3) == "ab" then 42 else 1'),
    ("(one, 1)", "mut s := 0\n    for every x in r.fst(42) { s <- s + x }\n    return s"),
    ("(fun(x: Number) => x > 2, 1)", "return if r.fst(3) then 42 else 1"),
], ids=["two arguments", "second part", "nested", "Int64", "Boolean", "Text", "a place", "a lambda"])
def test_a_fun_in_a_pair_gives_its_result_on_every_carrier(tmp_path, pair, use):
    assert _runs(tmp_path, _FUNS, "r := " + pair + "\n    " + use) == 42

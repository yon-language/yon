"""Inside the house of an `internal place P carried by <carrier>` the place is its
carrier; outside it the place is abstract.

Inside the house a value of the place and a value of its carrier convert in
both directions, and the arithmetic is the carrier's, the machine's, which
wraps (for i64, the ring Z/2^64). Outside the house the place takes no
arithmetic. The operators on bits (& | ^ ~) apply to 64-bit integers too,
on their two's complement.

Layer/kind: native / end-to-end.
"""
import subprocess
from pathlib import Path

import pytest
from yon_programs import program

ROOT = Path(__file__).resolve().parent.parent
YONC = ROOT / "toolchain" / "yonc"

pytestmark = pytest.mark.skipif(not YONC.exists(), reason="toolchain/yonc missing")

_TOML = ('[package]\nname = "house"\n\n[world.W]\nobjects = ["Word"]\n\n'
         '[runtime]\nbackend = "memory"\n')


def _build(tmp_path: Path, house: str, main_expr: str):
    proj = tmp_path / "proj"
    proj.mkdir()
    (proj / "yon.toml").write_text(_TOML)
    (proj / "Word.yon").write_text("internal place Word carried by i64 {\n" + house + "}\n")
    (proj / "Entry.yon").write_text(
        "place Entry {\nfun main: Number {\n  return " + main_expr + "\n}\n}\n")
    exe = tmp_path / "exe"
    r = subprocess.run([str(YONC), str(proj), "-o", str(exe)],
                       capture_output=True, text=True, timeout=180)
    return r.returncode, r.stdout + r.stderr, exe


def _value(tmp_path, house, main_expr):
    rc, out, exe = _build(tmp_path, house, main_expr)
    assert rc == 0, out
    return subprocess.run([str(exe)], timeout=30).returncode


_MAKE = program("test_internal_house/module_1.yon")


def test_inside_the_house_the_place_and_its_carrier_convert_both_ways(tmp_path):
    house = (program("test_internal_house/test_inside_the_house_the_place_and_its_carrier_convert_both_ways_1.yon"))
    assert _value(tmp_path, house,
                  "if Word.to_int(Word.make(41)) + 1 == 42 then 42 else 1") == 42


def test_inside_the_house_the_sum_wraps(tmp_path):
    house = (program("test_internal_house/test_inside_the_house_the_sum_wraps_1.yon"))
    assert _value(tmp_path, house, "if Word.is_min(Word.wrap) then 42 else 1") == 42


def test_inside_the_house_the_product_wraps(tmp_path):
    house = (program("test_internal_house/test_inside_the_house_the_product_wraps_1.yon"))
    assert _value(tmp_path, house,
                  "if Word.is_zero(Word.sq(Word.make(4294967296))) then 42 else 1") == 42


def test_outside_the_house_the_place_takes_no_arithmetic(tmp_path):
    rc, out, _ = _build(tmp_path, _MAKE, "if Word.make(3) + Word.make(3) == Word.make(6) then 42 else 1")
    assert rc != 0 and "[E2001]" in out and "Fatal error" not in out, out
    assert "operator requires matching numeric/duration/money operands; got Word and Word" in out, out


def test_outside_the_house_a_carrier_value_is_not_the_place(tmp_path):
    rc, out, _ = _build(tmp_path, program("test_internal_house/test_outside_the_house_a_carrier_value_is_not_the_place_1.yon"),
                        "if Word.same(Int64.max_value) == Word.same(Int64.max_value) then 1 else 2")
    assert rc != 0 and "[E2001]" in out and "Fatal error" not in out, out


def test_the_bit_operators_apply_to_64_bit_integers(tmp_path):
    expr = ("if Int64.max_value & 255 == 255 && ~(Int64.min_value) == Int64.max_value"
            " && (Int64.ipow_ok(2, 60) | 1) - 1 == Int64.ipow_ok(2, 60)"
            " && (Int64.ipow_ok(2, 40) ^ Int64.ipow_ok(2, 40)) == 0 then 42 else 1")
    assert _value(tmp_path, _MAKE, expr) == 42


def test_the_bit_operators_on_numbers_are_unchanged(tmp_path):
    assert _value(tmp_path, _MAKE, "(12 & 10) + (12 | 3) + (6 ^ 3)") == 8 + 15 + 5


def _header(tmp_path, header):
    proj = tmp_path / "proj"
    proj.mkdir()
    (proj / "yon.toml").write_text(_TOML)
    (proj / "Word.yon").write_text(header + " { }\n")
    (proj / "Entry.yon").write_text(program("test_internal_house/_header_1.yon"))
    r = subprocess.run([str(YONC), str(proj), "-o", str(tmp_path / "exe")],
                       capture_output=True, text=True, timeout=180)
    return r.returncode, r.stdout + r.stderr


def test_the_carrier_is_written_carried_by(tmp_path):
    rc, out = _header(tmp_path, "internal place Word carried by i64")
    assert rc == 0, out


@pytest.mark.parametrize("header, new", [
    ("place Word is internal i64", "write `internal place P carried by i64`"),
    ("place Word is i64", "write `place P carried by i64`"),
])
def test_the_old_carrier_form_is_refused_with_the_new_one(tmp_path, header, new):
    rc, out = _header(tmp_path, header)
    assert rc != 0 and "[E1003]" in out and "is no longer the carrier" in out and new in out, out


def test_an_internal_place_without_a_carrier_is_refused(tmp_path):
    rc, out = _header(tmp_path, "internal place Word")
    assert rc != 0 and "E1001" in out and "internal place Word has no carrier" in out, out


def _of_a_module(tmp_path, fun):
    """A program that calls `lib::<fun>`; `shown` reaches the internal `helper` from inside."""
    (tmp_path / "lib.yon").write_text(
        "internal fun helper(x: Number): Number { return x + 1 }\n"
        "fun shown(x: Number): Number { return helper(x) }\n")
    main = tmp_path / "main.yon"
    main.write_text(f'import "./lib.yon"\nfun main: Number {{ return lib::{fun}(1) }}\n')
    r = subprocess.run([str(YONC), str(main), "-o", str(tmp_path / "exe")],
                       capture_output=True, text=True, timeout=180)
    return r.returncode, r.stdout + r.stderr


def test_inside_its_module_an_internal_fun_is_reached(tmp_path):
    rc, out = _of_a_module(tmp_path, "shown")
    assert rc == 0, out
    assert subprocess.run([str(tmp_path / "exe")], timeout=30).returncode == 2


def test_outside_its_module_an_internal_fun_is_not_reached(tmp_path):
    rc, out = _of_a_module(tmp_path, "helper")
    assert rc != 0 and "[E2026]" in out, out
    assert "lib::helper is internal to lib: it is part of how lib is built" in out, out

"""A fun is a value whichever place it lives in.

`House.f` names the arrow f of the place House: passed, bound, returned or put in a pair, it is the
same value as the bare name inside the house. An internal fun is no arrow of the interface, called or
named.
"""
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
YONC = ROOT / "toolchain" / "yonc"

pytestmark = pytest.mark.skipif(
    not (ROOT / "frontend/_build/default/yoner_emit_mlir.exe").exists(),
    reason="frontend emitter not built")

_HOUSE = """place House { this > near :U far
  fun inc(x: Number): Number { return x + 1 }
  internal fun own(x: Number): Number { return x + 1 }
  fun give: Number -> Number { return inc }
  fun use(f: Number -> Number): Number { return f(41) }
  fun inside: Number { return use(inc) }
  fun with_own: Number { return use(own) }
}
"""
_BRIDGE = """place Bool { this > tt :U ff
  fun a(b: Bool): Bit { return match b { tt => one, ff => zero } }
  proof fun eta(a: Bool): Bit.b(Bool.a(a)) = a { return match a { tt => stay tt, ff => stay ff } }
}
place Bit { this > one :U zero
  fun b(x: Bit): Bool { return match x { one => tt, zero => ff } }
  proof fun eps(x: Bit): Bool.a(Bit.b(x)) = x { return match x { one => stay one, zero => stay zero } }
}
"""


def _compile(tmp_path, places, body):
    src = tmp_path / "Entry.yon"
    src.write_text(places + "place Entry {\n  fun ap(f: Number -> Number, x: Number): Number { return f(x) }\n"
                   "  fun main: Number {\n    " + body + "\n  }\n}\n")
    return subprocess.run([str(YONC), str(src), "-o", str(tmp_path / "exe")], capture_output=True,
                          text=True, timeout=180)


@pytest.mark.parametrize("places,body,code", [
    (_HOUSE, "return House.use(House.inc)", 42),
    (_HOUSE, "f := House.inc\n    return f(41)", 42),
    (_HOUSE, "r := (House.inc, 41)\n    return r.fst(r.snd)", 42),
    (_HOUSE, "f := House.give\n    return f(41)", 42),
    (_HOUSE, "return House.inside", 42),
    (_HOUSE, "return House.with_own", 42),
    (_HOUSE, "inc := 41\n    return ap(House.inc, inc)", 42),
    ("", "return ap(Math.sin, 0) + 42", 42),
    (_BRIDGE, "p := Bool.a <=> Bit.b by Bool.eta, Bit.eps\n    y := tt ↦ p\n"
              "    return match y { one => 42, zero => 0 }", 42),
], ids=["passed", "bound", "in a pair", "returned", "inside its house", "internal, inside its house",
        "a local of the same name", "a given fun", "an equivalence and its proofs"])
def test_a_fun_of_another_place_is_a_value(tmp_path, places, body, code):
    r = _compile(tmp_path, places, body)
    assert r.returncode == 0, r.stdout + r.stderr
    assert subprocess.run([str(tmp_path / "exe")], timeout=30).returncode == code


@pytest.mark.parametrize("places,body,error,words", [
    (_HOUSE, "return House.use(House.own)", "[E2026]", "House.own is internal to House"),
    (_HOUSE, 'r := (House.inc, 1)\n    return r.fst("a")', "[E2001]", "expected Number, got Text"),
    (_HOUSE, "return House.use(House.nobody)", "[E2001]", "House"),
    (_BRIDGE, "p := Bool.a <=> Bit.b by Bit.eps, Bool.eta\n    return 0", "[E2001]",
     "got Pi(x : Bit)"),
], ids=["internal", "another domain", "no such fun", "the proofs exchanged"])
def test_a_fun_of_another_place_is_refused(tmp_path, places, body, error, words):
    r = _compile(tmp_path, places, body)
    out = r.stdout + r.stderr
    assert r.returncode != 0 and error in out and words in out, out[-600:]

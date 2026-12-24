# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com>
"""A functor from a topos to another has one clause for each object and an image for each generator,
its namesake or the one a law of the functor says, and the square F(g(a, b)) = F(g)(F(a), F(b)) is
certified. What misses, and what is false, is refused by its code and its words."""
import pathlib
import subprocess

import pytest

ROOT = pathlib.Path(__file__).resolve().parent.parent
YONC = ROOT / "toolchain" / "yonc"

TOML = """[package]
name = "books"

[world.Euro]
objects = ["Money"]
spaces  = ["eur"]

[world.Usd]
objects = ["Dollar"]
spaces  = ["usd"]

[runtime]
backend = "memory"
"""

MONEY = """place Money {
  cents Int64
  fun add(a: Money, b: Money): Money { return Money ⟨ cents a.cents + b.cents ⟩ }
}
"""
DOLLAR = """place Dollar {
  cents Int64
  fun add(a: Dollar, b: Dollar): Dollar { return Dollar ⟨ cents a.cents + b.cents ⟩ }
  fun join(a: Dollar, b: Dollar): Dollar { return Dollar ⟨ cents b.cents + a.cents ⟩ }
  fun less(a: Dollar, b: Dollar): Dollar { return Dollar ⟨ cents a.cents - b.cents ⟩ }
}
"""
SUM = "topos where {\n  morphism add(a: Money, b: Money): Money\n}\n"
USD_ADD = "topos where {\n  morphism add(a: Dollar, b: Dollar): Dollar\n}\n"
USD_JOIN = ("topos where {\n  morphism join(a: Dollar, b: Dollar): Dollar\n"
            "  morphism less(a: Dollar, b: Dollar): Dollar\n}\n")
DOUBLED = "functor Spot(m: Money): Dollar from eur to usd%s { return Dollar ⟨ cents m.cents * 2 ⟩ }\n"
SHIFTED = "functor Spot(m: Money): Dollar from eur to usd { return Dollar ⟨ cents m.cents + 1 ⟩ }\n"
ENTRY = """place Entry {
  fun main: Number {
    d := Spot(Money ⟨ cents 21 ⟩)
    return if d.cents == 42 then 0 else 1
  }
}
"""


def build(tmp_path, eur, usd, functor, entry=ENTRY, more=None):
    files = {"yon.toml": TOML, "Entry.yon": entry, "eur/Money.yon": MONEY, "usd/Dollar.yon": DOLLAR,
             "eur/Topos.yon": eur + functor, "usd/Topos.yon": usd, **(more or {})}
    for name, text in files.items():
        p = tmp_path / "books" / name
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)
    exe = tmp_path / "books.exe"
    r = subprocess.run([str(YONC), str(tmp_path / "books"), "-o", str(exe)], capture_output=True, text=True)
    return r.returncode, r.stdout + r.stderr, exe


def law(statement):
    return "\n  law sum " + statement + "\n "


ACCEPTED = {
    "each generator goes to its namesake": (USD_ADD, DOUBLED % ""),
    "a law names the image": (
        USD_JOIN, DOUBLED % law("∀a : Money ∀b : Money, Spot(add(a, b)) = join(Spot(a), Spot(b))")),
    "a law may swap": (
        USD_ADD, DOUBLED % law("∀a : Money ∀b : Money, Spot(add(a, b)) = add(Spot(b), Spot(a))")),
}


@pytest.mark.parametrize("name", ACCEPTED)
def test_a_functor(tmp_path, name):
    usd, functor = ACCEPTED[name]
    rc, out, exe = build(tmp_path, SUM, usd, functor)
    assert rc == 0, out
    assert subprocess.run([str(exe)]).returncode == 0


NO = {
    "a generator with no image": (
        SUM, USD_JOIN, DOUBLED % "",
        "E2001", "functor Spot gives no image to the generator add of eur: usd has no morphism add"),
    "an action that does not keep the sum": (
        SUM, USD_ADD, SHIFTED,
        "E2101", "functor Spot on the generator add, Spot(add(…)) = add(Spot(…)) is refuted; counterexample: in the field cents"),
    "a false law": (
        SUM, USD_JOIN, DOUBLED % law("∀a : Money ∀b : Money, Spot(add(a, b)) = less(Spot(a), Spot(b))"),
        "E2101", "law sum of functor Spot is refuted; counterexample: in the field cents"),
    "an axiom that is decided": (
        SUM, USD_JOIN, DOUBLED % law("∀a : Money ∀b : Money, Spot(add(a, b)) = join(Spot(a), Spot(b)) is given"),
        "E2001", "the certification decides it: remove `is given`"),
    "a variable of the source outside F": (
        SUM, USD_JOIN, DOUBLED % law("∀a : Money ∀b : Money, Spot(add(a, b)) = join(a, Spot(b))"),
        "E2001", "a is a point of eur, and outside Spot( ) the law speaks of usd: write Spot(a)"),
    "a law of something else": (
        SUM, USD_JOIN, DOUBLED % law("∀a : Money, Spot(a) = Spot(a)"),
        "E2001", "a law of a functor says where a generator g goes"),
    "a clause on an object of another topos": (
        SUM, USD_ADD, "functor Spot(m: Number): Dollar from eur to usd { return Dollar ⟨ cents 1 ⟩ }\n",
        "E2001", "Number is no object of eur: its objects are Money"),
    "a value in another topos": (
        SUM, USD_ADD, "functor Spot(m: Money): Money from eur to usd { return m }\n",
        "E2001", "Money is no object of usd: its objects are Dollar"),
    "an end that is a place": (
        SUM, USD_ADD, "functor Spot(m: Money): Dollar from eur to Dollar { return Dollar ⟨ cents 1 ⟩ }\n",
        "E2001", "Dollar is a place: an arrow between places is a fun"),
    "an end that is nothing": (
        SUM, USD_ADD, "functor Spot(m: Money): Dollar from eur to yen { return Dollar ⟨ cents 1 ⟩ }\n",
        "E2001", "yen is no topos: a topos is a package"),
    "a body of another type": (
        "topos where {\n}\n", USD_ADD, 'functor Spot(m: Money): Dollar from eur to usd { return "a" }\n',
        "E2001", "expected Dollar, got Text"),
    "a generator without its fun": (
        "topos where {\n  morphism void(a: Money): Money\n}\n",
        "topos where {\n  morphism void(a: Dollar): Dollar\n}\n", DOUBLED % "",
        "E2001", "the generator void of the topos eur has no fun: write fun void in the place it returns, Money"),
}


@pytest.mark.parametrize("name", NO)
def test_no_functor(tmp_path, name):
    eur, usd, functor, code, words = NO[name]
    rc, out, _ = build(tmp_path, eur, usd, functor)
    assert rc != 0
    assert code in out and words in out, out


COIN = {"eur/Coin.yon": "place Coin { value Int64 }\n"}
ON_COIN = "functor Spot(c: Coin): Dollar from eur to usd { return Dollar ⟨ cents c.value * 3 ⟩ }\n"
TWO = """place Entry {
  fun main: Number {
    d := Spot(Money ⟨ cents 21 ⟩)
    e := Spot(Coin ⟨ value 5 ⟩)
    return if d.cents == 42 && e.cents == 15 then 0 else 1
  }
}
"""


def test_one_clause_for_each_object(tmp_path):
    rc, out, exe = build(tmp_path, SUM, USD_ADD, DOUBLED % "" + ON_COIN, TWO, COIN)
    assert rc == 0, out
    assert subprocess.run([str(exe)]).returncode == 0


def test_an_object_with_no_clause(tmp_path):
    rc, out, _ = build(tmp_path, SUM, USD_ADD, DOUBLED % "", ENTRY, COIN)
    assert rc != 0
    assert "E2001" in out and "functor Spot says nothing of the object Coin of eur" in out, out


def test_two_clauses_on_one_object(tmp_path):
    rc, out, _ = build(tmp_path, SUM, USD_ADD, DOUBLED % "" + SHIFTED)
    assert rc != 0
    assert "E2001" in out and "functor Spot has two clauses on the object Money" in out, out


def test_a_functor_is_written_beside_its_topos(tmp_path):
    entry = ENTRY.replace("place Entry {\n", "place Entry {\n  " + DOUBLED % "")
    rc, out, _ = build(tmp_path, SUM, USD_ADD, "", entry)
    assert rc != 0
    assert "E4001" in out and "functor Spot is written in the place Entry: a functor belongs in the package file" in out, out

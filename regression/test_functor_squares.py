# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com>
"""A functor from a topos to another has one clause for each object and an image for each generator,
its namesake or the one a law of the functor says, and the square F(g(a, b)) = F(g)(F(a), F(b)) is
certified. What misses, and what is false, is refused by its code and its words."""
import pathlib
import subprocess

import pytest
from yon_programs import program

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
    "a law declared an axiom": (
        SUM, USD_JOIN, DOUBLED % law("∀a : Money ∀b : Money, Spot(add(a, b)) = join(Spot(a), Spot(b)) is given"),
        "E1004", "law sum has no `is given`"),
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


# --- the square of a natural transformation between two functors -----------------
#
# eta : F => G is given by one component at each object, and what is certified is that the
# components commute with the generators: eta(F(g(a, b))) = G(g)(eta(F(a)), eta(F(b))). Until
# this was read, a transformation between two functors was accepted with no square decided.

TRIPLED = "functor Triple(m: Money): Dollar from eur to usd { return Dollar \u27e8 cents m.cents * 3 \u27e9 }\n"
DOLLAR_MORE = DOLLAR.rstrip("\n")[: -len("}")] + (
    "  fun shift(d: Dollar): Dollar { return Dollar \u27e8 cents d.cents + 1 \u27e9 }\n"
    "  fun same(d: Dollar): Dollar { return d }\n"
    "  fun tag(d: Dollar): Money { return Money \u27e8 cents d.cents \u27e9 }\n}\n")


def nat(component, name="Eta", src="Spot", tgt="Triple", obj="Money"):
    return (f"nat transform {name} from {src} to {tgt} {{\n"
            f"  for each {obj} by {component}\n}}\n")


def build_nat(tmp_path, body, functor=None):
    functor = functor if functor is not None else (DOUBLED % "") + TRIPLED
    return build(tmp_path, SUM, USD_ADD, functor + body, ENTRY,
                 {"usd/Dollar.yon": DOLLAR_MORE})


def test_a_naturality_between_functors_holds(tmp_path):
    """The identity on Dollar commutes with add: both sides are the sum of the images."""
    rc, out, exe = build_nat(tmp_path, nat("same"))
    assert rc == 0, out
    assert subprocess.run([str(exe)]).returncode == 0


def test_a_naturality_between_functors_is_refuted(tmp_path):
    """A component that adds one: on a sum it adds one, on two summands it adds two. Before the
    square was read, this program compiled."""
    rc, out, _ = build_nat(tmp_path, nat("shift"))
    assert rc != 0, out
    assert "E2101" in out, out
    assert "naturality of Eta at the generator add, Eta(add(\u2026)) = add(Eta(\u2026)) is refuted" in out, out
    assert "counterexample: in the field cents" in out, out


def test_a_clause_of_a_transformation_names_an_object_of_the_source(tmp_path):
    """A clause for something that is no object of the source says nothing: refused, with the
    objects the topos has."""
    rc, out, _ = build_nat(tmp_path, nat("same", obj="Coin"))
    assert rc != 0, out
    assert "E2001" in out, out
    assert ("nat transform Eta has a clause for Coin, and Coin is no object of the topos eur"
            in out), out


def test_a_transformation_gives_a_component_at_each_object(tmp_path):
    """The generator add speaks of Money, so the square at add needs the component there: with no
    clause at all the transformation decides nothing, and that is refused."""
    rc, out, _ = build_nat(tmp_path, "nat transform Eta from Spot to Triple {\n}\n")
    assert rc != 0, out
    assert "E2001" in out, out
    assert "nat transform Eta gives no component at the object Money of eur" in out, out


def test_a_component_goes_from_the_image_of_one_functor_to_the_other(tmp_path):
    """A fun of the right place is no component unless it goes from F(A) to G(A)."""
    rc, out, _ = build_nat(tmp_path, nat("tag"))
    assert rc != 0, out
    assert "E2001" in out and "a component goes from Spot(Money) to Triple(Money)" in out, out

# ─── An arrow is its name and its domain ──────────────────────────────────
# num64 gives `negate` on two objects, Int64 and Number: two generators of one name, told apart
# by their domains. A functor leaving num64 has to find the image of each, and the image is the
# arrow of the target with that name AND that domain.

NUM64 = "program/w"
W_TOML = """[package]
name = "shadow"

[world.W]
objects = ["IntA"]
spaces  = ["w"]

[runtime]
backend = "memory"
"""
W_ENTRY = "place Entry {\n  fun main: Number { return 0 }\n}\n"


def out_of_num64(tmp_path, topos=None):
    """A project whose topos w receives a functor out of the prelude's num64."""
    root = tmp_path / "shadow"
    (root / "w").mkdir(parents=True)
    (root / "yon.toml").write_text(W_TOML)
    (root / "Entry.yon").write_text(W_ENTRY)
    for name in ("IntA", "NumA", "MathA"):
        (root / "w" / f"{name}.yon").write_text(
            program(f"test_functor_squares/out_of_num64_{name}.yon"))
    (root / "w" / "Topos.yon").write_text(
        topos if topos is not None else program("test_functor_squares/out_of_num64_Topos.yon"))
    r = subprocess.run([str(YONC), str(root), "-o", str(tmp_path / "bin")],
                       capture_output=True, text=True)
    return r.returncode, r.stdout + r.stderr


def test_the_image_of_a_generator_is_found_by_its_name_and_its_domain(tmp_path):
    """negate of Int64 and negate of Number each reach their own arrow of the target.

    Before, the image was the first morphism of that name, so the generator of Number was taken
    to the arrow of IntA and refused for an arrow it never asked for: the refusal said so, and
    that message is what must not come back. What is left is the partial generators, whose
    squares go through the coproduct with their error place, and the first of them is refused by
    the arrow it is - name and domain - not by the name alone."""
    rc, out = out_of_num64(tmp_path)
    assert rc != 0, out
    # the image was found: no generator is read against an arrow of another domain
    assert "takes the generator" not in out, out
    # the square that is left is the partial one, and it says which arrow it is
    assert "on the generator negate (Int64): Int64" in out, out
    assert "is not certified" in out, out


def test_two_morphisms_of_one_name_and_one_domain_are_refused(tmp_path):
    """One name and one domain is one arrow: a second of them is refused, never the first taken."""
    topos = program("test_functor_squares/out_of_num64_Topos.yon").replace(
        "  morphism negate(a: IntA): IntA\n",
        "  morphism negate(a: IntA): IntA\n  morphism negate(a: IntA): IntA\n", 1)
    rc, out = out_of_num64(tmp_path, topos=topos)
    assert rc != 0, out
    assert "E2001" in out, out
    assert ("the topos w has two morphisms negate of the domain IntA: an arrow is its name "
            "and its domain") in out, out

# ─── Two generators of one name, and one square of the two is false ───────────
#
# The square of a transformation looked its generator's image up by name alone: of two
# homonymous generators the second was read against the image of the first, so a false square
# at the second was never decided. An image stands for an arrow, and an arrow is its name and
# its domain - here the two `add` differ by arity, and their images land in two places, so
# reading one for the other cannot be mistaken for the right square.

A_COIN = """place Coin {
  cents Int64
  fun add(c: Coin): Coin { return Coin \u27e8 cents c.cents + 1 \u27e9 }
}
"""
A_CENT = """place Cent {
  cents Int64
  fun add(d: Cent): Cent { return Cent \u27e8 cents d.cents + 2 \u27e9 }
  fun same(d: Cent): Cent { return d }
  fun shift(d: Cent): Cent { return Cent \u27e8 cents d.cents + 1 \u27e9 }
  fun twice(d: Cent): Cent { return Cent \u27e8 cents d.cents * 2 \u27e9 }
}
"""
TWO_ADDS = ("topos where {\n  morphism add(a: Money, b: Money): Money\n"
            "  morphism add(c: Coin): Coin\n}\n")
USD_TWO = ("topos where {\n  morphism add(a: Dollar, b: Dollar): Dollar\n"
           "  morphism add(d: Cent): Cent\n}\n")
SPOT_TWO = (DOUBLED % "") + "functor Spot(c: Coin): Cent from eur to usd { return Cent \u27e8 cents c.cents * 2 \u27e9 }\n"
TRIPLE_TWO = TRIPLED + "functor Triple(c: Coin): Cent from eur to usd { return Cent \u27e8 cents c.cents * 2 \u27e9 }\n"


def build_two_adds(tmp_path, at_money, at_coin):
    """Two generators named add, one of Money and one of Coin, landing in two places of usd."""
    nt = (f"nat transform Eta from Spot to Triple {{\n"
          f"  for each Money by {at_money}\n  for each Coin by {at_coin}\n}}\n")
    eur = TWO_ADDS + SPOT_TWO + TRIPLE_TWO + nt
    return build(tmp_path, eur, USD_TWO, "", ENTRY,
                 {"usd/Dollar.yon": DOLLAR_MORE, "eur/Coin.yon": A_COIN, "usd/Cent.yon": A_CENT,
                  "yon.toml": TOML.replace('objects = ["Money"]', 'objects = ["Money", "Coin"]')
                                  .replace('objects = ["Dollar"]', 'objects = ["Dollar", "Cent"]')})


def test_two_generators_of_one_name_each_have_their_own_square(tmp_path):
    """Both squares hold: the identity of either place commutes with the add that lands there.

    Triple doubles on Coin as Spot does, so the component at Coin is the identity of Cent."""
    rc, out, exe = build_two_adds(tmp_path, "same", "same")
    assert rc == 0, out
    assert subprocess.run([str(exe)]).returncode == 0


def test_the_false_square_of_the_second_of_two_homonyms_is_refuted(tmp_path):
    """The component at Money commutes with its add, the one at Coin does not: doubling a coin
    before adding one is not adding one before doubling, so only the second square is false.

    Found by the name alone, the generator add of Coin was read against the image of the generator
    add of Money. The refusal names the arrow with its domain, because the name alone is no
    arrow."""
    rc, out, _ = build_two_adds(tmp_path, "same", "twice")
    assert rc != 0, out
    assert "E2101" in out, out
    assert ("naturality of Eta at the generator add (Coin): Coin, "
            "Eta(add(\u2026)) = add(Eta(\u2026)) is refuted") in out, out
    assert "counterexample: in the field cents" in out, out

def test_the_square_of_one_of_two_homonyms_names_its_arrow(tmp_path):
    """A functor whose square at the Coin add is false: the refusal says which add it is.

    Spot triples a coin and the add of Cent adds two, so tripling after adding one is not
    adding two after tripling. With two generators named add, the name alone would not say
    where the square broke."""
    off = ("functor Wrong(m: Money): Dollar from eur to usd { return Dollar \u27e8 cents m.cents * 3 \u27e9 }\n"
           "functor Wrong(c: Coin): Cent from eur to usd { return Cent \u27e8 cents c.cents * 3 \u27e9 }\n")
    eur = TWO_ADDS + off
    rc, out, _ = build(tmp_path, eur, USD_TWO, "", ENTRY,
                       {"usd/Dollar.yon": DOLLAR_MORE, "eur/Coin.yon": A_COIN, "usd/Cent.yon": A_CENT,
                        "yon.toml": TOML.replace('objects = ["Money"]', 'objects = ["Money", "Coin"]')
                                        .replace('objects = ["Dollar"]', 'objects = ["Dollar", "Cent"]'),
                        "Entry.yon": ENTRY.replace("Spot", "Wrong").replace("42", "63")})
    assert rc != 0, out
    assert "E2101" in out, out
    assert ("functor Wrong on the generator add (Coin): Coin, Wrong(add(\u2026)) = add(Wrong(\u2026)) "
            "is refuted") in out, out



# ─── the quotient: modelled where the arrow has a value, nowhere else ──────────

BY_ONE = ("functor Spot(m: Money): Dollar from eur to usd "
          "{ return Dollar \u27e8 cents m.cents / 1 \u27e9 }\n")
SIX_HALVED = ("functor Spot(m: Money): Dollar from eur to usd "
              "{ return Dollar \u27e8 cents m.cents * 6 / 2 \u27e9 }\n")
BY_ITSELF = ("functor Spot(m: Money): Dollar from eur to usd "
             "{ return Dollar \u27e8 cents m.cents / m.cents \u27e9 }\n")


def test_a_square_over_a_quotient_by_a_literal_is_certified(tmp_path):
    """The divisor is a literal that is not zero, so the quotient has a value at every point
    and the decider does its arithmetic: (a + b) / 1 is a / 1 + b / 1, and the square is
    certified. The two sides are not one term."""
    rc, out, exe = build(tmp_path, SUM, USD_ADD, BY_ONE, ENTRY.replace("42", "21"))
    assert rc == 0, out
    assert subprocess.run([str(exe)]).returncode == 0


def test_a_square_over_a_quotient_of_a_product_that_wraps_is_refuted(tmp_path):
    """Six sixths of a sum is not the sum of the sixths once the product has left the range:
    the decider reads the quotient and finds the point where the two sides differ."""
    rc, out, _ = build(tmp_path, SUM, USD_ADD, SIX_HALVED, ENTRY.replace("42", "63"))
    assert rc != 0, out
    assert "E2101" in out, out
    assert "is refuted" in out and "in the field cents" in out, out


def test_a_square_over_a_quotient_by_a_variable_is_not_certified(tmp_path):
    """Dividing by the field itself has no value where the field is zero, so no square over
    it is certified: the arrow is partial, and a law of a partial arrow is not proven by a
    decider that would read it as total."""
    rc, out, _ = build(tmp_path, SUM, USD_ADD, BY_ITSELF, ENTRY.replace("42", "1"))
    assert rc != 0, out
    assert "E2102" in out, out
    assert "is not certified" in out and "outside the machine fragment" in out, out


# ─── the ends of a transformation are functors ────────────────────────────────

def test_a_transformation_between_things_that_are_no_functors_is_refused(tmp_path):
    """A transformation stands on two functors: a name that declares none is refused, and the
    refusal says what a transformation goes between."""
    rc, out, _ = build_nat(tmp_path, "nat transform Eta from Spot to NoSuchThing {\n"
                                     "  for each Money by same\n}\n")
    assert rc != 0, out
    assert "E2001" in out, out
    assert ("nat transform Eta goes to NoSuchThing, and NoSuchThing is no functor" in out), out
    assert "a transformation goes between two functors" in out, out


# ─── a generator is realized, or it is no arrow ───────────────────────────────
# `morphism` declares an arrow of the site and the fun of its name, in the place it returns, is
# what makes it one. A functor leaving the topos reads that fun to find the image of the
# generator; with no functor around, nobody used to read it, and a site could name arrows that
# were not there. The reading is now done for every topos, functor or no functor.

SITE_TOML = """[package]
name = "site"

[world.W]
objects = ["Count"]
spaces  = ["w"]

[runtime]
backend = "memory"
"""
COUNT = """place Count {
  n Int64
  fun plus(a: Count, b: Count): Count { return Count \u27e8 n a.n + b.n \u27e9 }
}
"""
SITE_ENTRY = "place Entry {\n  fun main: Number { return 0 }\n}\n"


def a_site(tmp_path, topos, count=COUNT):
    """A project with one topos and no functor at all: only the generators are read."""
    root = tmp_path / "site"
    (root / "w").mkdir(parents=True)
    (root / "yon.toml").write_text(SITE_TOML)
    (root / "Entry.yon").write_text(SITE_ENTRY)
    (root / "w" / "Count.yon").write_text(count)
    (root / "w" / "Topos.yon").write_text(topos)
    r = subprocess.run([str(YONC), str(root), "-o", str(tmp_path / "bin")],
                       capture_output=True, text=True)
    return r.returncode, r.stdout + r.stderr


def test_a_generator_with_a_fun_is_an_arrow_of_the_site(tmp_path):
    """The fun of the generator's name, in the place it returns, realizes it."""
    rc, out = a_site(tmp_path, "topos where {\n  morphism plus(a: Count, b: Count): Count\n}\n")
    assert rc == 0, out


def test_a_generator_no_fun_realizes_is_refused_with_no_functor_in_sight(tmp_path):
    """A name the place does not give is refused where it is written, and the refusal says
    which fun to write and where."""
    rc, out = a_site(tmp_path, "topos where {\n  morphism twice(a: Count): Count\n}\n")
    assert rc != 0, out
    assert "E2001" in out, out
    assert "the generator twice of the topos w has no fun" in out, out
    assert "write fun twice in the place it returns, Count" in out, out


def test_a_generator_over_a_type_that_is_no_place_is_refused(tmp_path):
    """A parameter over a name that is no place of the topos leaves the generator with no fun
    to realize it: the arrow it declares has no domain either."""
    rc, out = a_site(tmp_path, "topos where {\n  morphism keep(x: Tally): Count\n}\n")
    assert rc != 0, out
    assert "E2001" in out, out
    assert "the generator keep of the topos w has no fun" in out, out


def test_the_generators_of_num32_are_realized_in_int32(tmp_path):
    """The prelude is read by the same rule: num32 declares plus and mul, and the funs of
    those names in Int32 realize them, as Int64 does for num64. The program computes with
    them, so the arrows are not only declared."""
    entry = ("place Entry {\n"
             "  fun sum(a: Int32, b: Int32): Int64 "
             "{ return Int32.widen_i32_i64(Int32.plus(a, b)) }\n"
             "  fun product(a: Int32, b: Int32): Int64 "
             "{ return Int32.widen_i32_i64(Int32.mul(a, b)) }\n"
             "  fun main: Number { return if sum(2, 3) == 5 && product(2, 3) == 6 "
             "then 42 else 0 }\n"
             "}\n")
    root = tmp_path / "num32"
    root.mkdir(parents=True)
    (root / "yon.toml").write_text('[package]\nname = "n32"\n\n[runtime]\nbackend = "memory"\n')
    (root / "Entry.yon").write_text(entry)
    exe = tmp_path / "bin"
    r = subprocess.run([str(YONC), str(root), "-o", str(exe)], capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    assert subprocess.run([str(exe)], capture_output=True, text=True).returncode == 42


# ─── the equations of a site, and the functor that must keep them ─────────────
# A site without equations is the free category on its graph, which is almost never the
# category the mathematics gives. A `law` inside the topos block says which composites of its
# generators are one arrow, and it is certified on the funs that realize them. A functor must
# carry each of those equations to an equation of its target: keeping every generator is not
# enough, because the target may hold fewer equations, and then two arrows the source calls
# one would go to two.

# k doubles, d adds a point to itself: the same arrow of Money, two names
EQ_MONEY = """place Money {
  cents Int64
  fun k(a: Money): Money { return Money ⟨ cents a.cents * 2 ⟩ }
  fun d(a: Money): Money { return Money ⟨ cents a.cents + a.cents ⟩ }
}
"""
# the same two names in Dollar, and `d` here is not `k`: it agrees with it on the even
# points - the ones Spot reaches - and differs on the odd ones
EQ_DOLLAR_APART = """place Dollar {
  cents Int64
  fun k(a: Dollar): Dollar { return Dollar ⟨ cents a.cents + a.cents ⟩ }
  fun d(a: Dollar): Dollar { return Dollar ⟨ cents (a.cents / 2) * 4 ⟩ }
}
"""
EQ_DOLLAR_SAME = """place Dollar {
  cents Int64
  fun k(a: Dollar): Dollar { return Dollar ⟨ cents a.cents + a.cents ⟩ }
  fun d(a: Dollar): Dollar { return Dollar ⟨ cents a.cents + a.cents ⟩ }
}
"""
EQ_EUR = ("topos where {\n  morphism k(a: Money): Money\n  morphism d(a: Money): Money\n\n"
          "  law twice_is_sum_with_itself \u2200a : Money, k(a) = d(a)\n}\n")
EQ_EUR_FALSE = ("topos where {\n  morphism k(a: Money): Money\n  morphism d(a: Money): Money\n\n"
                "  law twice_is_sum_with_itself \u2200a : Money, k(a) = d(d(a))\n}\n")
EQ_USD = "topos where {\n  morphism k(a: Dollar): Dollar\n  morphism d(a: Dollar): Dollar\n}\n"
EQ_ENTRY = "place Entry {\n  fun main: Number { return 0 }\n}\n"


def _equated(tmp_path, eur, dollar):
    return build(tmp_path, eur, EQ_USD, DOUBLED % "", entry=EQ_ENTRY,
                 more={"eur/Money.yon": EQ_MONEY, "usd/Dollar.yon": dollar})[:2]


def test_an_equation_of_a_site_is_certified_on_the_funs_of_its_generators(tmp_path):
    """`k(a) = d(a)` is decided on the funs that realize k and d, and the verdict reaches
    whoever compiles."""
    rc, out = _equated(tmp_path, EQ_EUR, EQ_DOLLAR_SAME)
    assert rc == 0, out
    assert "law twice_is_sum_with_itself of the topos eur: proven" in out, out
    # the squares of the two generators are proven too, and so is the equation carried along
    assert "functor Spot on the generator k, Spot(k(\u2026)) = k(Spot(\u2026)): proven" in out, out
    assert "functor Spot on the generator d, Spot(d(\u2026)) = d(Spot(\u2026)): proven" in out, out
    assert ("the law twice_is_sum_with_itself of the topos eur, carried by the functor Spot: "
            "proven") in out, out


def test_a_false_equation_of_a_site_is_refuted(tmp_path):
    """An equation the funs of the generators refute rejects the program, with the point where
    the two sides differ."""
    rc, out = _equated(tmp_path, EQ_EUR_FALSE, EQ_DOLLAR_SAME)
    assert rc != 0, out
    assert "E2101" in out, out
    assert "law twice_is_sum_with_itself of the topos eur is refuted" in out, out
    assert "counterexample" in out, out


def test_a_functor_that_keeps_the_generators_but_not_the_relation_is_refused(tmp_path):
    """Both squares of Spot are proven, and the equation of the source is not kept: the two
    arrows eur calls one go to two arrows of usd, which agree only where Spot lands. This is
    what the squares alone do not say."""
    rc, out = _equated(tmp_path, EQ_EUR, EQ_DOLLAR_APART)
    assert rc != 0, out
    assert "E2101" in out, out
    assert ("the law twice_is_sum_with_itself of the topos eur, carried by the functor Spot: "
            "proven") not in out, out
    assert "carried by the functor Spot" in out, out
    assert "A functor keeps the equations of its source" in out, out
    # the refusal is about the relation, not about a square: no square is named in it, and the
    # twin program above, which differs only in the fun of d, has both squares proven
    assert "on the generator" not in out, out

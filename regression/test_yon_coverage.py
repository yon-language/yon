"""Keyword / surface-syntax coverage suite for Yon.

Goal: every keyword the lexer recognizes must be EXERCISED by something that
the test machinery checks -- either a .yon example that compiles (the corpus
in examples/ or the micro-examples in keyword_coverage/), or, for the
kernel-internal forms that have no surface syntax, an OCaml core oracle.

Two kinds of node:
  - test_keyword_covered[kw]   : the keyword appears in a compiling example,
                                 or is a known kernel-internal form whose
                                 oracle passes. "Compiling" is literal: only the
                                 files whose compilation a gate asserts count
                                 (compiling_corpus.compiling_files); a rejected
                                 negative fixture or an EMITFAIL example does not.
  - test_coverage_example_emits: each keyword_coverage/*.yon emits MLIR.

This is the systematic per-keyword coverage; test_yon_pipeline.py is the
behavioural regression (exit codes) on the example corpus. It differs from
test_syntax_triangle's leg 2 in its keyword set: every string literal of the lexer
(capitalised kernel forms, `Type_`, `on`, ... included), with the kernel-internal
ones discharged by running their OCaml oracle rather than by an allowlist.
"""

import re
import subprocess
from pathlib import Path

import pytest

import compiling_corpus as cc

ROOT = Path(__file__).resolve().parent.parent
LEXER = ROOT / "frontend" / "lexer.mll"
EXAMPLES = ROOT / "examples"
COVERAGE = ROOT / "regression" / "keyword_coverage"
BUILD = ROOT / "frontend" / "_build" / "default"
EMIT = BUILD / "yoner_emit_mlir.exe"

# Kernel-internal forms: no surface syntax, exercised by core oracles.
KERNEL_INTERNAL = {
    "El": "test_el",
    "PathP": "test_path_core",
    "el_match": "test_el",
    "quote": "test_quote",
    "I0": "test_path_core",   # cubical interval endpoint 0
    "I1": "test_path_core",   # cubical interval endpoint 1
}

# Keywords kept only to refuse the old form: a fixture must be refused, with the new form.
REFUSED = {
    "refl": ("hott/dev_refl", "`refl` is not a word of Yon"),
    "view": ("view/dev_view", "`view` is not a declaration of Yon"),
    "unifies": ("merge/dev_merge", "`unifies` is not a form of a move"),
    "quote": ("hott/dev_quote_carrier", "`quote` is a form of the kernel"),
    "el_match": ("hott/dev_el_match", "`el_match` is a form of the kernel"),
    "Id": ("hott/dev_old_id", "written x = y"),
    "Same": ("hott/dev_old_same", "written x = y"),
    "hit": ("variant/dev_old_hit", "hit is a form of the kernel"),
    "hit_elim": ("variant/dev_old_hit_elim", "hit_elim is a form of the kernel"),
    "plam": ("variant/dev_old_plam", "written walk i => e"),
    "carry": ("hott/dev_old_carry", "carry x along e is not written"),
    "and": ("expression/dev_word_and", "written a && b"),
    "or": ("expression/dev_word_or", "written a || b"),
    "at": ("repeat/dev_repeat", "`repeat at most` is not a loop"),
    "most": ("repeat/dev_repeat", "`repeat at most` is not a loop"),
    "repeat": ("repeat/dev_repeat", "`repeat at most` is not a loop"),
    "here": ("for_every/dev_when_here", "`when here` is not a clause"),
    "over": ("in_sequence/dev_in_sequence", "`in sequence over` is not a loop"),
    "sequence": ("in_sequence/dev_in_sequence", "`in sequence over` is not a loop"),
    "promote": ("spawn/dev_promote", "`promote` is not a word of Yon"),
    "morph": ("move/dev_morph", "`morph` is not a word of Yon"),
    "geomorph": ("functor/dev_geomorph", "`geomorph` is not a word of Yon"),
    "maps": ("move/dev_maps_to", "`maps to` is not a clause"),
    "converts": ("move/dev_converts_to", "`converts to` is not a clause"),
    "aggregates": ("move/dev_aggregates_to", "`aggregates to` is not a clause"),
    "requires": ("move/dev_requires", "`requires` is not a clause of a move"),
    "ind_path": ("hott/dev_ind_path", "`ind_path` is not a fun of Yon"),
    "along": ("hott/dev_old_carry", "carry x along e is not written"),
}

# Lexing prefixes that are not standalone tokens: the real surface form is the
# numbered universe (Type_0, Type_1, ...). Covered iff a numbered form is used.
LEXING_PREFIXES = {"Type_"}

# Keywords whose only legal place is the prelude: `is given` declares a
# primitive of the runtime, and those are declared in the prelude only (E2007
# anywhere else); `axiom` states what nothing proves, and it stands only in the
# house of the raw word, the heaps of the prelude (E2027 anywhere else). The
# prelude is compiled into every program, so a token of its sources is exercised
# by every compiling example.
PRELUDE = ROOT / "prelude"
PRELUDE_KEYWORDS = {"given", "axiom"}


def _keywords():
    """Keyword set = string literals the lexer maps to tokens."""
    txt = LEXER.read_text()
    return sorted(set(re.findall(r'"([A-Za-z_][A-Za-z0-9_]*)"', txt)))


def _strip_comments(s):
    """Remove // line and /* */ block comments. A keyword that appears ONLY in a
    comment is NOT exercised — counting it would be phantom coverage (this audit
    found forever/and/or/true/false hiding in comments, now real micro-tests)."""
    s = re.sub(r"/\*.*?\*/", "", s, flags=re.S)
    s = re.sub(r"//[^\n]*", "", s)
    return s


def _exercised_tokens():
    """Identifier tokens of the files KNOWN TO COMPILE, comments stripped."""
    text = " ".join(_strip_comments(p.read_text()) for p in cc.compiling_files())
    return set(re.findall(r"[A-Za-z_][A-Za-z0-9_]*", text))


KEYWORDS = _keywords()
EXERCISED = _exercised_tokens()
COVERAGE_FILES = sorted(str(p) for p in COVERAGE.glob("*.yon"))


@pytest.fixture(scope="session", autouse=True)
def _built():
    if not EMIT.exists():
        pytest.skip("frontend not built (run: cd frontend && dune build)")


@pytest.mark.parametrize("kw", KEYWORDS)
def test_keyword_covered(kw):
    if kw in EXERCISED:
        return
    if kw in PRELUDE_KEYWORDS:
        prelude = " ".join(_strip_comments(p.read_text()) for p in PRELUDE.glob("**/*.yon"))
        assert kw in re.findall(r"[A-Za-z_][A-Za-z0-9_]*", prelude), (
            f"the prelude-only keyword '{kw}' is used nowhere in the prelude")
        return
    if kw in LEXING_PREFIXES:
        # not a standalone token; the numbered surface form must be exercised
        assert any(t.startswith(kw) and t != kw for t in EXERCISED), (
            f"no numbered form of '{kw}' (e.g. {kw}0) exercised"
        )
        return
    if kw in REFUSED:
        fixture, words = REFUSED[kw]
        r = subprocess.run([str(EMIT), str(ROOT / "regression" / "canonical_forms" / fixture)],
                           capture_output=True, text=True, timeout=60)
        assert r.returncode != 0 and words in r.stdout + r.stderr, r.stdout + r.stderr
        return
    assert kw in KERNEL_INTERNAL, (
        f"keyword '{kw}' is exercised by no example and is not a known "
        f"kernel-internal form -- add a micro-example to keyword_coverage/"
    )
    oracle = BUILD / f"{KERNEL_INTERNAL[kw]}.exe"
    assert oracle.exists(), f"oracle {oracle.name} not built for kernel form '{kw}'"
    r = subprocess.run([str(oracle)], capture_output=True, timeout=60)
    assert r.returncode == 0, r.stdout.decode(errors="replace")[-1000:]


@pytest.mark.parametrize("f", COVERAGE_FILES, ids=[Path(f).stem for f in COVERAGE_FILES])
def test_coverage_example_emits(f):
    r = subprocess.run([str(EMIT), f], capture_output=True, timeout=60)
    assert r.returncode == 0, r.stderr.decode(errors="replace")[-800:]

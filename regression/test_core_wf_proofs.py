"""A proof fun reaches the kernel check before it leaves the lowering.

A proof fun has no run time, so it is not emitted; but it is lowered to Core and the
dependent checker (core_wf.ml) certifies the theorem it states: the Π over its
parameters with the statement at the end, its paths with their endpoints. Under
YON_CORE_WF=1 the frontend names every proof it saw:

    [core-wf] proof types certified: a, b
    [core-wf] proof types skipped (out of fragment): c (reason)

The test does not pin the totals of the certified types. It reads the names:

  1. every proof fun of the .yon corpus that compiles is named by the kernel,
     certified or skipped with its reason; the test breaks only if a proof fun
     disappears from the kernel again;
  2. the proofs whose statement is inside the checker's fragment are certified by
     name: eta and eps of examples/cx_univalence_distinct, and a proof about a
     path between paths (quadrato).

  3. every statement is certified: none of the corpus is outside the kernel;
  4. the bodies: a proof by cases or by induction is checked by the kernel, with
     the elimination of the place it recurses on. Those it does not check are named
     here with their reason, and nothing else is.

Frontend-only (YONC_FRONTEND): the certification is decided in the frontend.
"""

import os
import re
import subprocess
from pathlib import Path

import pytest
from yon_programs import program

ROOT = Path(__file__).resolve().parent.parent
FRONTEND = Path(
    os.environ.get(
        "YONC_FRONTEND", ROOT / "frontend" / "_build" / "default" / "yoner_emit_mlir.exe"
    )
)
CORPUS = ("examples", "regression", "meta")
PROOF = re.compile(r"^\s*proof\s+fun\s+([a-z_][A-Za-z0-9_]*)", re.M)


@pytest.fixture(scope="session", autouse=True)
def _built():
    if not FRONTEND.exists():
        pytest.skip(f"frontend emitter not built: {FRONTEND} (run `dune build` in frontend/)")


# The proofs of the corpus whose body the kernel does not check, with its reason: a call of
# a generic fun names no instance in its term, and a transport along a path that is a
# parameter has no term.
BODIES_NOT_CHECKED = {
    "Proofs__absurd": "its body has no term of the kernel",
    "Proofs__peak_of_yes": "unbound Proofs__exfalso",
    "Proofs__peak_of_no": "unbound Proofs__exfalso",
    "Proofs__peak_of_in_c": "unbound Proofs__exfalso",
}


def _kernel_names(stderr: str):
    """The proofs the kernel certified, and those it skipped with their reason."""
    certified, skipped = set(), {}
    for line in stderr.splitlines():
        if line.startswith("[core-wf] proof types certified: "):
            certified |= {n.strip() for n in line.split(": ", 1)[1].split(",")}
        elif line.startswith("[core-wf] proof types skipped (out of fragment): "):
            body = line.split(": ", 1)[1]
            # "name (reason), name (reason)"; a reason holds no parenthesis but its own
            for name, why in re.findall(
                    r"([A-Za-z_][A-Za-z0-9_]*) \(((?:[^()]|\([^()]*\))*)\)", body):
                skipped[name] = why
    return certified, skipped


def _bodies(stderr: str):
    """The proofs whose body the kernel checked, and those it did not with the reason."""
    checked, skipped = set(), {}
    for line in stderr.splitlines():
        if "[core-wf] proof bodies checked: " in line:
            checked |= {n.strip() for n in line.split(": ", 1)[1].split(",")}
        elif "[core-wf] proof bodies skipped: " in line:
            for name, why in re.findall(
                    r"([A-Za-z_][A-Za-z0-9_]*) \(((?:[^()]|\([^()]*\))*)\)",
                    line.split(": ", 1)[1]):
                skipped[name] = why
    return checked, skipped


def _compile(target: Path):
    env = dict(os.environ, YON_CORE_WF="1")
    r = subprocess.run([str(FRONTEND), str(target)], capture_output=True, timeout=600,
                       env=env, cwd=ROOT)
    return r.returncode, r.stderr.decode(errors="replace")


def _expected_refusals():
    """The corpus files that are refused on purpose, as the other suites declare them."""
    out = set()
    rej = ROOT / "regression" / "yon_tests" / "rejections.txt"
    for line in rej.read_text().splitlines():
        if line.strip() and not line.startswith("#"):
            out.add(line.split("|")[0].strip())
    for exp in (ROOT / "regression" / "canonical_forms").rglob("*.expect"):
        if re.search(r"^status:\s*reject", exp.read_text(), re.M):
            out.add(str(exp.with_suffix(".yon").relative_to(ROOT)))
            out.add(str(exp.with_suffix("").relative_to(ROOT)))
    base = ROOT / "regression" / "baseline_exitcodes.txt"
    for line in base.read_text().splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[0] == "EMITFAIL":
            out.add(f"examples/{parts[1]}.yon")
            out.add(f"examples/{parts[1]}")
    return out


def _units():
    """Each compilation unit of the corpus that writes a proof fun: the project
    directory that holds the file (the nearest yon.toml), or the file alone."""
    units = {}
    for top in CORPUS:
        for f in (ROOT / top).rglob("*.yon"):
            if (ROOT / "regression" / "refusals") in f.parents or (ROOT / "regression" / "programs") in f.parents:
                continue    # the drafts of the catalogue of refusals (not compiled yet), and the programs
                            # of the Python tests (each test compiles its own, in its own project)
            names = PROOF.findall(f.read_text(errors="replace"))
            if not names:
                continue
            unit = f
            for d in f.parents:
                if d == ROOT:
                    break
                if (d / "yon.toml").exists():
                    unit = d
                    break
            units.setdefault(unit, set()).update(names)
    return units


UNITS = _units()


def test_the_corpus_has_proof_funs():
    assert UNITS, "no proof fun found in the corpus: the scan is broken"


@pytest.mark.parametrize("unit", sorted(UNITS), ids=lambda u: str(u.relative_to(ROOT)))
def test_every_proof_fun_reaches_the_kernel(unit):
    rel = str(unit.relative_to(ROOT))
    rc, err = _compile(unit)
    if rc != 0:
        assert rel in _expected_refusals(), (
            f"{rel} is refused and no suite declares it a refusal:\n{err[-800:]}")
        assert "kernel re-check rejected" not in err, err[-800:]
        return
    certified, skipped = _kernel_names(err)
    seen = certified | set(skipped)
    # a fun of a place is named by the kernel with the place in front: Proofs__comm
    missing = sorted(n for n in UNITS[unit]
                     if n not in seen and not any(s.endswith("__" + n) for s in seen))
    assert not missing, (
        f"proof funs of {rel} that the kernel did not see: {missing}\n{err[-1200:]}")
    assert not skipped, f"statements of {rel} the kernel does not certify: {skipped}"
    checked, unchecked = _bodies(err)
    if rel == "meta":
        assert unchecked == BODIES_NOT_CHECKED
        assert {"Proofs__comm", "Proofs__src_not_yes", "Proofs__decreases",
                "Proofs__valley_meets"} <= checked


def test_eta_and_eps_are_certified():
    rc, err = _compile(ROOT / "examples" / "cx_univalence_distinct")
    assert rc == 0, err[-800:]
    certified, _ = _kernel_names(err)
    assert {"eta", "eps"} <= certified, err[-800:]


def test_a_path_between_paths_is_certified(tmp_path):
    proj = tmp_path / "quadrato"
    proj.mkdir()
    (proj / "yon.toml").write_text(
        '[package]\nname = "quadrato"\n\n[world.W]\nobjects = ["Bool"]\n\n'
        '[runtime]\nbackend = "memory"\n')
    (proj / "Entry.yon").write_text(
        program("test_core_wf_proofs/test_a_path_between_paths_is_certified_1.yon"))
    rc, err = _compile(proj)
    assert rc == 0, err[-800:]
    certified, _ = _kernel_names(err)
    assert "quadrato" in certified, err[-800:]


def test_the_base_of_a_program_names_every_axiom():
    """A certification is never read without its base: the kernel names the axioms the
    program rests on, and today they are the retract of the word, one per heap."""
    rc, err = _compile(ROOT / "examples" / "cx_univalence_distinct")
    assert rc == 0, err[-800:]
    base = [line.split(": ", 1)[1].strip()
            for line in err.splitlines() if line.startswith("[core-wf] axioms of the base: ")]
    assert base, err[-800:]
    assert base[-1] == "FnvHeap.retract, LeechHeap.retract", base

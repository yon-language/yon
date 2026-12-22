"""The mediatrice ⟨ ⟩: `P ⟨ field value ⟩` indicates the value of P its fields give.

The arrow form `.-> P { field value }` that it replaced is gone: the parser refuses it with the
form to write. The core prints its scope as ⦃t⦄_S, a sign of the prints and not of
the source: the lexer refuses it.

Layer/kind: frontend / end-to-end over yonc.
"""
import shutil
import subprocess
from pathlib import Path

from yon_programs import program

ROOT = Path(__file__).resolve().parent.parent
YONC = ROOT / "toolchain" / "yonc"
FORMS = ROOT / "regression" / "canonical_forms" / "new"


def test_the_arrow_form_is_refused(tmp_path):
    # the canonical form is written with the brackets; its copy with the arrow is refused
    arrow = tmp_path / "arrow"
    shutil.copytree(FORMS / "canonical", arrow)
    entry = arrow / "Entry.yon"
    text = entry.read_text()
    assert "Pt ⟨ x 42 ⟩" in text
    entry.write_text(text.replace("Pt ⟨ x 42 ⟩", ".-> Pt { x 42 }"))
    r = subprocess.run([str(YONC), "--emit=mlir", str(arrow), "-o", str(tmp_path / "o.mlir")],
                       capture_output=True, text=True, timeout=300)
    assert r.returncode == 1
    assert "[E1003]" in r.stderr
    assert "`.->` is not a form of Yon: the value of a place given by its fields is written Pt ⟨ … ⟩" in r.stderr


def test_the_scope_sign_of_the_core_is_not_a_token(tmp_path):
    src = tmp_path / "Entry.yon"
    src.write_text(program("test_mediatrice/test_the_scope_sign_of_the_core_is_not_a_token_1.yon"))
    r = subprocess.run([str(YONC), "--emit=mlir", str(src), "-o", str(tmp_path / "o.mlir")],
                       capture_output=True, text=True, timeout=300)
    assert r.returncode == 1
    assert "[E1002]" in r.stderr
    assert "unexpected character `⦃` (U+2983)" in r.stderr

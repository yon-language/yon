"""The mutants: one control predicate each, with the answer that accepts everything.

A mutant names the file, the predicate and the "always yes" of that predicate, well typed:
  ocaml  the guard `if Sys.opaque_identity true then (YES) else` is put in front of the body of the
         definition whose head matches `head` (the line after the head's `=`);
  cpp    every `signalPassFailure()` of the n-th `runOnOperation` of the file becomes a no-op, so
         the pass never fails (its diagnostics may still print).
The set is the grep of the certifiers (certify_*, *_check, factor_through, is_*_alias, cell_match),
the verifiers of the MLIR passes, and the predicates of regression/control_pairs.py.
"""
import difflib
import re
from dataclasses import dataclass


class NotApplied(Exception):
    pass


@dataclass
class Mutant:
    id: str
    file: str
    predicate: str
    kind: str          # "ocaml" or "cpp"
    head: str = ""     # ocaml: a regex matching the first line of the definition
    yes: str = ""      # ocaml: the accepting answer
    nth: int = 0       # cpp: which runOnOperation (0-based)
    why: str = ""


def _ocaml(m, src):
    lines = src.split("\n")
    hits = [i for i, l in enumerate(lines) if re.search(m.head, l)]
    if len(hits) != 1:
        raise NotApplied(f"head matches {len(hits)} lines")
    i = hits[0]
    j = i
    while j < len(lines) and not re.search(r"=\s*(\(\*.*\*\))?\s*$", lines[j]):
        j += 1
        if j - i > 12:
            raise NotApplied("no `=` closing the head within 12 lines")
    indent = re.match(r"\s*", lines[i]).group(0) + "  "
    lines.insert(j + 1, f"{indent}if Sys.opaque_identity true then ({m.yes}) else")
    return "\n".join(lines)


def _cpp(m, src):
    starts = [x.start() for x in re.finditer(r"void runOnOperation\(\)", src)]
    if m.nth >= len(starts):
        raise NotApplied(f"only {len(starts)} runOnOperation")
    a = starts[m.nth]
    b = starts[m.nth + 1] if m.nth + 1 < len(starts) else len(src)
    body = src[a:b]
    n = body.count("signalPassFailure()")
    if n == 0:
        raise NotApplied("no signalPassFailure in this pass")
    return src[:a] + body.replace("signalPassFailure()", "(void)0 /* mutant */") + src[b:]


def apply(m, src):
    if m.kind == "control":
        return src + "\n(* the control of the round: a comment, the gate must stay green *)\n"
    return _ocaml(m, src) if m.kind == "ocaml" else _cpp(m, src)


def show(old, new):
    return "\n".join(difflib.unified_diff(old.split("\n"), new.split("\n"), lineterm="", n=1))


def O(id, file, predicate, head, yes, why=""):
    return Mutant(id, file, predicate, "ocaml", head=head, yes=yes, why=why)


def C(id, file, predicate, nth, why=""):
    return Mutant(id, file, predicate, "cpp", nth=nth, why=why)


MUTANTS = [
    # the control: the export with a comment added to the checker; gate 1 must stay green on it
    Mutant("control", "frontend/tycheck.ml", "(none: a comment)", "control",
           why="the export and its gate work: this one must be SURVIVED"),
    # the grep of the certifiers
    O("certify_ty", "frontend/core_check.ml", "Core_check.certify_ty",
      r"^let certify_ty ", "`Ok"),
    O("certify_term", "frontend/core_check.ml", "Core_check.certify_term",
      r"^let certify_term ", "`Ok"),
    O("check_strict", "frontend/core_check.ml", "Core_check.check_strict",
      r"^and check_strict ", "true"),
    O("eliminates", "frontend/core_check.ml", "Core_check.eliminates",
      r"^and eliminates ", "true", "accepting = any branches make an arrow out of the place"),
    O("point_of_arm", "frontend/core_check.ml", "Core_check.point_of_arm",
      r"^and point_of_arm ", "true", "accepting = an arm takes any payload"),
    O("ending_proofs", "frontend/core_wf.ml", "Core_wf.ending_proofs",
      r"^let ending_proofs ", "List.map (fun (n, _, _) -> n) dr.Desugar.proofs",
      "accepting = every recursion is an induction"),
    O("certify_program", "frontend/core_wf.ml", "Core_wf.certify_program",
      r"^let certify_program ",
      # a report that certifies nothing names no axiom: the base of a certification
      # that was never made is empty
      "Ok { certified = 0; skipped = 0; bodies_checked = 0; bodies_skipped = 0; "
      "axioms = []; proofs_certified = []; proofs_skipped = []; proofs_refuted = [] }"),
    O("occur_check", "frontend/ty_subst.ml", "Ty_subst.occur_check",
      r"^let occur_check ", "false", "accepting = no cycle found"),
    O("factor_through", "frontend/catt_r_yon.ml", "Catt_r_yon.factor_through (factor_with)",
      r"^let factor_with ", "Some univ", "the body of factor_through and factor_from"),
    O("certify_dependent_cone", "frontend/tycheck.ml", "Tycheck.certify_dependent_cone",
      r"^let certify_dependent_cone ", "true"),
    O("cell_match", "frontend/tycheck.ml", "Tycheck.cell_match",
      r"^and cell_match env ctx branches x loc",
      "Ok (match expected with Some t -> t | None -> TyPrim \"unknown\")"),
    # the predicates of the registry (regression/control_pairs.py)
    O("type_equal", "frontend/dispatcher.ml", "Dispatcher.type_equal",
      r"^let rec type_equal$", "true"),
    O("subtype", "frontend/dispatcher.ml", "Dispatcher.subtype",
      r"^let (rec )?subtype \(env", "true"),
    O("is_ring_carrier", "frontend/dispatcher.ml", "Dispatcher.is_ring_carrier",
      r"^let is_ring_carrier ", "true"),
    O("is_pure_expr", "frontend/tyenv.ml", "Tyenv.is_pure_expr",
      r"^let rec is_pure_expr ", "true"),
    O("sct_certify", "frontend/sct.ml", "Sct.certify",
      r"^let certify \(fns", "List.map (fun (fd : fundef) -> fd.name) fns"),
    O("check_drops", "frontend/space_liveness.ml", "Space_liveness.check_drops",
      r"^let check_drops ", "[]"),
    O("check_models", "frontend/algebra_check.ml", "Algebra_check.check_models",
      r"^let check_models ", "[]"),
    O("check_named_algebras", "frontend/algebra_check.ml", "Algebra_check.check_named_algebras",
      r"^let check_named_algebras ", "[]"),
    O("check_visibility", "frontend/module_prefix.ml", "Module_prefix.check_visibility",
      r"^let check_visibility ", "()"),
    O("naturality_check", "frontend/naturality_symcheck.ml", "Naturality_symcheck.check",
      r"^let check \(fun_idx", "Proven"),
    O("ring_equal", "frontend/naturality_symcheck.ml", "Naturality_symcheck.ring_equal",
      r"^let ring_equal ", "Some true"),
    O("int64_constant", "frontend/naturality_symcheck.ml", "Naturality_symcheck.int64_constant",
      r"^let int64_constant ",
      "if String.length name > 6 && String.sub name 0 6 = \"__i64_\" "
      "then Option.map Int64.of_float (float_of_string_opt (String.sub name 6 (String.length name - 6))) "
      "else None", "a constant of the ring read through a double"),
    O("same_digits", "frontend/naturality_symcheck.ml", "Naturality_symcheck.same_digits",
      r"^and same_digits ", "true", "two literals are one when their doubles are"),
    O("read_right_end", "frontend/tycheck.ml", "Tycheck.read_right_end",
      r"^and read_right_end ", "()", "the literals of the right end stay doubles"),
    O("int64_of_literal", "frontend/surface_ast.ml", "Surface_ast.int64_of_literal",
      r"^let int64_of_literal ", "if Float.is_integer v then Some (Int64.of_float v) else None",
      "the constants given to the solver read through a double"),
    O("folds_alike", "frontend/naturality_symcheck.ml", "Naturality_symcheck.folds_alike",
      r"^let folds_alike ", "true", "every constant folded as a double"),
    O("call_unknown", "frontend/ty_subst.ml", "Ty_subst.call_unknown",
      r"^let call_unknown ", "TyPrim \"unknown\"", "a type parameter that agrees with every type"),
    O("internal_to_another", "frontend/tycheck.ml", "Tycheck.internal_to_another",
      r"^let internal_to_another ", "None", "an internal fun that every place reaches"),
    O("bound_here", "frontend/surface_ast.ml", "Surface_ast.bound_here",
      r"^let bound_here ", "false", "a bound name read as the fun with the same name"),
    O("under_one_binder", "frontend/dispatcher.ml", "Dispatcher.under_one_binder",
      r"^let under_one_binder ", "(c1, c1)", "the fibres of two dependent pairs never compared"),
    # the predicates of the group S0
    O("index_of", "frontend/tycheck.ml", "Tycheck.index_of",
      r"^let index_of ", "ok (TyTermExpr e)", "accepting = every index is a value"),
    O("descent_errors", "frontend/tycheck.ml", "Tycheck.descent_errors",
      r"^and descent_errors ", "[]", "accepting = every fun descends to the classes"),
    O("positivity_errors", "frontend/tycheck.ml", "Tycheck.positivity_errors",
      r"^let positivity_errors ", "[]"),
    O("reserved_names", "frontend/tycheck.ml", "Tycheck.reserved_names",
      r"^let reserved_names ", "[]"),
    O("decide_g3", "frontend/algebra_check.ml", "Algebra_check.decide_g3",
      r"^let decide_g3 ", "Law_check.Proven \"mutant\""),
    # the verifiers of the MLIR passes
    C("AlgebraVerifier", "mlir/passes/AlgebraVerifier.cpp", "AlgebraVerifier", 0),
    C("CCCEquationsCheck", "mlir/passes/CCCEquationsCheck.cpp", "CCCEquationsCheck", 0),
    C("CoherenceElimination", "mlir/passes/CoherenceElimination.cpp", "CoherenceElimination", 0),
    C("HeytingShortCircuit", "mlir/passes/HeytingShortCircuit.cpp", "HeytingShortCircuit", 0),
] + [C(f"StructuralPasses_{k}", "mlir/passes/StructuralPasses.cpp", f"StructuralPasses pass {k}", k)
     for k in range(10)]

# The mutants no program can tell from the original: the answer they force is the only one the
# predicate can give. Each has the reason; where the refusal is given by an earlier step, the test
# that sees it there is named. A mutant of this table that a test kills has a wrong reason, and
# leaves the table.
EQUIVALENT = {
    "CoherenceElimination": "a rewriting: it fails only if the rewriting does not end, and judges no program",
    "HeytingShortCircuit": "a rewriting: it fails only if the rewriting does not end, and judges no program",
    "StructuralPasses_2": "E0103: the types of MLIR are unique, so two sections of one place have one type",
    "StructuralPasses_5": "E0502: the verifier of `topos.from_site` refuses first (E0279), "
                          "test_mlir_passes.py::test_checker_rejects[topos-simpson6]",
    "StructuralPasses_9": "E0539: the symbol table of MLIR refuses first (redefinition of symbol), "
                          "test_mlir_passes.py::test_checker_rejects[topos-alpha-rename]",
}

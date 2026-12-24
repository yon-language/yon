#!/usr/bin/env bash
# gate.sh — the suite, hierarchical and sequential (fail-fast).
#
#   gate.sh 0    build + smoke           (~10 s)
#   gate.sh 1    0 + targeted on the dirty files (~1-3 min)
#   gate.sh 1 main    the same, on the files changed since main (so a commit
#                already made is not left without its targeted tests)
#   gate.sh 1 3       the same, on the files changed by the last 3 commits
#   gate.sh 2    1 + acceptance          (~3-5 min)   <- default
#   gate.sh 3    2 + full pytest         (parallel + serial phase; the benchmarks
#                only checked for their values, on a small run)
#   gate.sh bench   the measurements alone: the benchmarks at full size, serial,
#                on a quiet machine (before publishing numbers)
#   gate.sh mlir <base>   the MLIR of the corpus at <base> against the working
#                tree: the programs whose MLIR differs
#   gate.sh map [<file>...]   the map alone, no build: for each file the tests
#                the fast gate picks for it, and the fixed round under (always);
#                with no file, every file git tracks (regression/test_gate_map.py)
#
#   gate.sh fast    the incremental check of every commit (2-5 min, as wide as
#                the area touched): tier 0;
#                the tests of the files touched since HEAD (the untracked ones
#                included) and the fixed round, on 32 workers;
#                the MLIR of the whole corpus byte-identical to the MLIR of
#                HEAD, but for the programs declared in
#                notes/tmp/mlir-declared/<HEAD>.txt; the EBNF of parser.mly
#                the one of HEAD, but for a change authorized by the keys of
#                notes/YON.md listed in notes/tmp/grammar-declared/<HEAD>.txt;
#                no file written into the repo, no world left open
#   gate.sh full    the global check at the end of a block: gate 3, with the 20
#                slowest tests of the parallel phase, then the mutants of the
#                control predicates (tools/mutants/run_mutants.py --wide)
#
# The tools come from nix-shell: enter it once and run the gates inside it;
# the gate does not enter it itself.
#
# While working, the content cache of yonc makes a re-run of tier 1 fast (a
# compilation already made with this toolchain is answered from the cache):
#   YONC_CACHE_DIR="$PWD/.yonc-cache" regression/gate.sh 1
# Gate 3, the proof before a commit, runs without it.
#
# Each level runs only if the previous one is green. No silent skip:
# tier 1 says which targeted tests it picked, and why.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TIER="${1:-2}"
# `full` is gate 3 and then the mutants: from here on it runs as tier 3.
FULL=0
if [ "$TIER" = "full" ]; then FULL=1; TIER=3; fi
# The starting point of tier 1 (only): a ref (`main`) or a number of commits
# (`3` = HEAD~3). Without it tier 1 looks at the working tree alone.
START="${2:-}"
# `map` takes files after the tier, not a starting point
[ "$TIER" = "map" ] && START=""
BASE=""
# The content cache of yonc is opt-in: YONC_CACHE_DIR=<dir> answers a
# compilation already made with this toolchain from the cache
# (toolchain/yonc_cache_key.py). Off by default: on this machine the time is in
# the system's check of every new binary, which a cached copy pays again.
export YONC_CACHE_DIR="${YONC_CACHE_DIR-}"
# The temporary directories of pytest are in notes/tmp/yon-pytest, which git
# ignores and only pytest uses: pytest empties it at the start of each run.
PYTEST_TMP="$ROOT/notes/tmp/yon-pytest"
# notes/ is outside git: on a new clone its tmp/ is not there yet.
mkdir -p "$ROOT/notes/tmp"
if [ "$TIER" = "bench" ]; then
  ROOT="$(cd "$(dirname "$0")/.." && pwd)"
  t0=$(date +%s)
  echo "── bench: the measurements (serial, -m bench)"
  "$ROOT/.venv/bin/pytest" "$ROOT/regression/" -q --basetemp "$PYTEST_TMP" -m bench --skip-ledger "$ROOT/regression/SKIPS.txt" || {
    echo "GATE RED (bench) after $(( $(date +%s) - t0 ))s"; exit 1; }
  echo "bench green ($(( $(date +%s) - t0 ))s)"
  exit 0
fi
# The workers of the parallel steps: the cores of the machine, or YON_JOBS.
NCPU=$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)
dump() {  # dump <tree> <out>: one .mlir per program of the corpus, a .refused when yonc refuses it
  rm -rf "$2"; mkdir -p "$2"
  local list d n f dir inproj
  list=$(mktemp)
  for d in "$1"/examples/*/ "$1"/regression/book/jp/*/ "$1"/regression/canonical_forms/*/*/ \
           "$1"/regression/cross_space/ "$1"/regression/wire_pair/ "$1"/regression/spawn_check/ "$1"/meta/; do
    [ -f "$d/yon.toml" ] || continue
    n=$(echo "${d#"$1"/}" | tr '/' '_')
    printf '%s\0%s\0' "$d" "$n" >> "$list"
  done
  # the single files, that no project holds: the tests of regression/yon_tests, the self-host,
  # and the programs that left the strings of the Python tests (regression/programs)
  for f in $(cd "$1" && find regression/yon_tests selfhost regression/programs -name "*.yon" 2>/dev/null | sort); do
    dir=$(dirname "$1/$f"); inproj=0
    while [ "$dir" != "$1" ] && [ "$dir" != "/" ]; do [ -f "$dir/yon.toml" ] && inproj=1 && break; dir=$(dirname "$dir"); done
    [ $inproj -eq 1 ] && continue
    n=$(echo "$f" | tr '/' '_')
    printf '%s\0%s\0' "$1/$f" "$n" >> "$list"
  done
  # each program is compiled on its own: the order of the workers does not enter the output
  xargs -0 -n 2 -P "${YON_JOBS:-$NCPU}" sh -c \
    '"$0" --emit=mlir "$2" -o "$1/$3.mlir" >/dev/null 2>&1 || { rm -f "$1/$3.mlir"; : > "$1/$3.refused"; }' \
    "$1/toolchain/yonc" "$2" < "$list"
  rm -f "$list"
}
mlir_compare() {  # mlir_compare <base dump> <work dump>: prints new/gone/changed, sets the counts
  local b
  MLIR_SAME=0; MLIR_REFUSED=0; MLIR_LISTED=0; MLIR_NAMES=""
  for b in $( (ls "$1"; ls "$2") | sort -u); do
    if [ ! -e "$1/$b" ]; then echo "new      $b"
    elif [ ! -e "$2/$b" ]; then echo "gone     $b"
    elif [ "${b%.refused}" != "$b" ]; then MLIR_REFUSED=$((MLIR_REFUSED+1)); continue
    elif cmp -s "$1/$b" "$2/$b"; then MLIR_SAME=$((MLIR_SAME+1)); continue
    else echo "changed  $b ($(diff "$1/$b" "$2/$b" | grep -c '^[<>]') lines)"; fi
    MLIR_LISTED=$((MLIR_LISTED+1)); MLIR_NAMES="$MLIR_NAMES $b"
  done
}

# gate.sh mlir <base>: the MLIR of the whole corpus (meta/ included) at <base>
# and in the working tree, and the programs whose MLIR differs. The base is a
# `git archive` of <base> in notes/tmp, with its own frontend built there; one
# base is kept: building a new one removes the others and their dumps.
if [ "$TIER" = "mlir" ]; then
  REF="${2:?usage: gate.sh mlir <commit-base>}"
  SHA=$(cd "$ROOT" && git rev-parse --short "$REF^{commit}") || exit 1
  TMP="$ROOT/notes/tmp"; BT="$TMP/base-$SHA"
  if [ ! -x "$BT/frontend/_build/default/yoner_emit_mlir.exe" ]; then
    # only what this comparison made: a base and the dump of that base
    for old in "$TMP"/base-*; do
      [ -d "$old/frontend" ] && rm -rf "$old" "$TMP/mlir-${old##*/base-}"
    done
    mkdir -p "$BT"
    (cd "$ROOT" && git archive "$SHA") | tar -x -C "$BT" || exit 1
    (cd "$BT/frontend" && dune build) || { echo "the frontend of $SHA does not build"; exit 1; }
  fi
  (cd "$ROOT/frontend" && dune build) || { echo "the frontend of the working tree does not build"; exit 1; }
  A="$TMP/mlir-$SHA"; W="$TMP/mlir-work"
  dump "$BT" "$A"; dump "$ROOT" "$W"
  mlir_compare "$A" "$W"
  echo "mlir: $SHA -> working tree: $MLIR_SAME identical, $MLIR_REFUSED refused on both sides, $MLIR_LISTED listed above"
  exit 0
fi
PYTEST="$ROOT/.venv/bin/pytest"
# macOS idle sleep (pmset `sleep 1` on the dev machine) freezes the run midway:
# the suite stalls for as long as the machine sleeps and pytest's own clock does
# not even see it. Hold the machine awake for the gate's duration.
if command -v caffeinate >/dev/null 2>&1; then caffeinate -i -w $$ & fi
t0=$(date +%s)
say() { echo "── $*"; }
# A red gate keeps what it saw: the whole output of the step that failed and
# the environment it failed in, in a file of its own that nothing deletes
# (YON_GATE_FAILURES, by default notes/gate-failures of the repo, which git
# ignores). A failure that does not come back can be read there afterwards.
FAILDIR="${YON_GATE_FAILURES:-$ROOT/notes/gate-failures}"
keep() {  # keep <step> <output>
  mkdir -p "$FAILDIR" 2>/dev/null || return 0
  local sha f
  sha=$(cd "$ROOT" && git rev-parse --short HEAD 2>/dev/null)
  f="$FAILDIR/$(date -u +%Y%m%dT%H%M%SZ)_${sha:-nocommit}_$(echo "$1" | tr -c 'A-Za-z0-9' '-' | cut -c1-40).log"
  {
    echo "gate $TIER red at: $1"
    echo "date (UTC): $(date -u '+%Y-%m-%d %H:%M:%S')   elapsed: $(( $(date +%s) - t0 ))s"
    echo "root: $ROOT"
    echo "commit: $(cd "$ROOT" && git log -1 --format='%H %s' 2>/dev/null)"
    echo "dirty files:"; (cd "$ROOT" && git status --porcelain 2>/dev/null | sed 's/^/  /')
    echo "machine: $(uname -a)"
    echo "cpus: $(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null)   memory: $(sysctl -n hw.memsize 2>/dev/null || grep MemTotal /proc/meminfo 2>/dev/null)"
    echo "load: $(uptime)"
    echo "fuzz seed of the day (YON_FUZZ_SEED unset): $(date +%Y%m%d)"
    echo "environment:"; env | grep -E '^(YON|YONC|PYTEST|TMPDIR|PATH=)' | sort | sed 's/^/  /'
    echo "jobs: ${JOBS:-${YON_JOBS:-auto}}"
    echo "processes by cpu:"; ps -A -o pcpu,pmem,comm 2>/dev/null | sort -rn | head -12 | sed 's/^/  /'
    echo "──────── output of the step ────────"
    printf '%s\n' "$2"
  } > "$f" 2>/dev/null && echo "   kept: $f"
}
die() {  # die <step> [output]
  [ $# -ge 2 ] && keep "$1" "$2"
  echo "GATE RED ($1) after $(( $(date +%s) - t0 ))s"; exit 1; }

# Resolve the starting point before the build: a wrong argument is an answer
# about the argument, not a partial run of the suite.
if [ -n "$START" ]; then
  case "$START" in
    *[!0-9]*)
      BASE=$(git -C "$ROOT" rev-parse --verify --quiet "${START}^{commit}") || {
        echo "gate: starting point '$START' is not a commit" >&2; exit 2; }
      ;;
    *)
      if [ "$START" -lt 1 ]; then
        echo "gate: the number of commits must be at least 1" >&2; exit 2
      fi
      BASE=$(git -C "$ROOT" rev-parse --verify --quiet "HEAD~${START}^{commit}") || {
        echo "gate: no HEAD~${START}: the history is shorter" >&2; exit 2; }
      ;;
  esac
fi

# The round `fast` runs whatever was touched: the fixpoint of the self-host, and
# the check that the map below reaches every test of the suite.
FIXED=" regression/test_selfhost_fixpoint.py regression/test_gate_map.py"

# The tests of an area, named once: every file of the area picks them all. The
# areas overlap, and a test named twice is picked once.
#   T_SURFACE  what the parser and the lexer take, and the forms they refuse
#   T_CHECKER  what the checker reads of a program: its types, names and effects
#   T_LOWER    what the lowering and the kernel's own reducer compute
#   T_KERNEL   the certifiers of the kernel, their oracles and their fuzzers
#   T_RUNTIME  the runtime: the wire between Spaces, the regions, the registry
#   T_PRELUDE  what the prelude says, place by place
T_SURFACE="regression/test_mediatrice.py regression/test_binding_syntax.py
  regression/test_surface_probes.py regression/test_surface_fuzz.py
  regression/test_surface_fuzz_projects.py regression/test_reserved_names.py
  regression/test_yon_coverage.py"
T_CHECKER="regression/test_and_of_parens.py regression/test_arrow_variance.py
  regression/test_cell_lifetime.py regression/test_constitutive_laws.py
  regression/test_dependent_fields.py regression/test_effects_through_values.py
  regression/test_empty_is_initial.py regression/test_equiv_surface.py
  regression/test_error_bind.py regression/test_face_equality.py
  regression/test_fun_of_another_place.py regression/test_fun_of_many_arguments.py
  regression/test_fun_of_pairs.py regression/test_generic_call_context.py
  regression/test_generic_instances.py regression/test_index_is_a_value.py
  regression/test_injection_payload.py regression/test_lambda_parameter.py
  regression/test_named_fun_parameter.py regression/test_names_in_their_scope.py
  regression/test_no_type_equals_every_type.py regression/test_nullary_purity.py
  regression/test_on_error_cell.py regression/test_path_algebra.py
  regression/test_place_as_object.py regression/test_place_refactor.py
  regression/test_positivity.py regression/test_product_type.py
  regression/test_prop_quantifiers.py regression/test_sigma_call_return.py
  regression/test_sigma_values.py regression/test_variable_is_not_generalized.py
  regression/test_variables_in_the_frame.py regression/test_method_overload.py
  regression/test_error_codes.py regression/test_control_pairs.py
  $T_SURFACE"
T_LOWER="regression/test_boxed_el_carrier.py regression/test_dependent_carrier.py
  regression/test_integer_division.py regression/test_interp_scope_cells.py
  regression/test_list_ops.py regression/test_lowering_defects.py
  regression/test_nullary_arms.py regression/test_number_functions_oracle.py
  regression/test_short_circuit.py regression/test_text_concat.py
  regression/test_unit_carrier.py regression/test_word64.py
  regression/test_int64_is_no_ring.py regression/test_succ_pred_on_int64.py
  regression/test_variables_in_the_frame.py regression/test_face_equality.py
  regression/test_place_as_object.py"
T_KERNEL="regression/test_core_wf.py regression/test_core_wf_gate.py
  regression/test_core_wf_proofs.py regression/test_kernel_independent.py
  regression/test_metatheory_fuzz.py regression/test_meta_yon.py
  regression/test_one_fixed_point.py regression/test_hits_in_the_prelude.py
  regression/test_path_algebra.py regression/test_site.py
  regression/test_space_graph.py regression/test_surface_fuzz.py"
T_RUNTIME="regression/test_capability_registry.py regression/test_c_coverage.py
  regression/test_cross_space_runtime.py regression/test_refusals.py
  regression/test_space_reclaim.py regression/test_spawn_scaling.py
  regression/test_system_os.py regression/test_wire_collections.py
  regression/test_wire_concurrent.py regression/test_wire_pingpong.py
  regression/test_wire_selector_identity.py regression/test_wire_throughput.py
  regression/test_wire_type_root.py regression/test_world_instance.py
  regression/test_xrel_collections.py regression/test_space_boundary_matrix.py
  regression/test_internal_crossing.py"
T_PRELUDE="regression/test_fnv_heap.py regression/test_leech_heap.py
  regression/test_xrel_collections.py regression/test_xrel_frame.py
  regression/test_shell_order.py regression/test_hits_in_the_prelude.py
  regression/test_refusals.py regression/test_system_os.py
  regression/test_list_ops.py regression/test_text_concat.py
  regression/test_word64.py regression/test_boolean_and_omega.py
  regression/test_magma_laws.py regression/test_int64_is_no_ring.py
  regression/test_succ_pred_on_int64.py regression/test_number_functions_oracle.py
  regression/test_double_negation_is_a_topology.py"

# The map from a touched file to its tests, read by tier 1, by `fast` and by `map`.
# A file of frontend/ the map does not name takes the reserve set: the forms,
# the soundness probes, the catalogue of refusals and the corpus.
PICK=""
add() { case " $PICK " in *" $1 "*) ;; *) PICK="$PICK $1";; esac; }
group() { for t in $1; do add "$t"; done; }
pick_tests() {  # pick_tests <file>...: adds to PICK the tests of each file
for f in "$@"; do
  case "$f" in
    frontend/rewriter.ml|frontend/yonrw.ml|frontend/ast_compare.ml|frontend/yonfmt.ml|tools/rewrite_test_strings.py)
      add regression/test_rewriter.py; add regression/test_formatter.py
      add regression/test_formatter_semantics.py
      # the Yon programs that still live in the strings of the tests go through it
      add regression/test_rewrite_test_strings.py ;;
    frontend/parser.mly|frontend/lexer.mll|frontend/parser_state.ml|frontend/surface_ast.ml|frontend/formatter.ml)
      add regression/test_rewriter.py; add regression/test_formatter_semantics.py
      add regression/test_syntax_triangle.py; add regression/test_canonical_forms.py
      add regression/test_grammar_guard.py; add regression/test_gen_highlighters.py
      add regression/test_website_surface.py; add regression/test_keyword_docs.py
      # the names a fun binds are read here (bound_here, walk_scoped_block): a fun of
      # the program never changes what a variable of the same name does
      add regression/test_names_in_their_scope.py
      # the formatter is the most demanding gate (round-trip + idempotence
      # + 100% corpus coverage)
      add regression/test_formatter.py
      group "$T_SURFACE" ;;
    regression/refusals/*|regression/canonical_forms/*|frontend/error_codes.ml|regression/test_error_codes.py|regression/control_pairs.py)
      add regression/test_refusal_catalogue.py
      # a code of the registry is a predicate that says no: it owes a pair yes/no
      add regression/test_error_codes.py; add regression/test_control_pairs.py ;;
    tools/gen_highlighters.py|tools/keyword_categories.txt|tools/regen.py|regression/lexer_census.py|lsp/editors/vscode/syntaxes/*|website/src/theme/*|website/docs/syntax-reference.md|website/docs/book/22-keywords.md)
      add regression/test_grammar_guard.py; add regression/test_gen_highlighters.py
      add regression/test_website_surface.py; add regression/test_keyword_docs.py
      # every word of the lexer is exercised by an example or declared where it stands
      add regression/test_yon_coverage.py ;;
    frontend/tycheck.ml|frontend/desugar.ml|frontend/dispatcher.ml)
      add regression/test_project_diff.py; add regression/test_canonical_forms.py
      add regression/test_projects.py
      # the selfhost is pure bare-file: the mode/world rules bite it first
      add regression/test_yon_selfhost.py; add regression/test_selfhost_emit.py
      add regression/test_selfhost_fixpoint.py
      # the equality of two dependent pairs: the ends of a path in them are read
      add regression/test_dependent_pair_equality.py
      # the delta rule of a fun whose head is a parameter: the beta of what is known
      add regression/test_arrow_through_a_parameter.py
      # the probes of the audit read the paths and the HITs of the kernel through this
      # checker: a reading the checker does for itself is seen there first
      add regression/test_audit_probes.py
      group "$T_CHECKER" ;;
    frontend/emit_mlir.ml|frontend/builtins.ml|frontend/reduce.ml|frontend/carrier.ml)
      add regression/test_projects.py; add regression/test_llvm_ir.py
      # the kernel runs the corpus too: where it stops agreeing with the binary, the
      # ledger of the interpreter says so
      add regression/test_interp.py
      group "$T_LOWER" ;;
    frontend/functor_check.ml|frontend/functor_funs.ml|examples/*)
      # a functor carries the fields of its source, so an example of the corpus starts
      # computing where it did not: the kernel and the binary answer on the same program,
      # and an example is the corpus of the pipeline too
      add regression/test_interp.py; add regression/test_projects.py
      add regression/test_functor_squares.py; add regression/test_yon_pipeline.py ;;
    frontend/method_sugar.ml|frontend/project.ml|frontend/yoner_emit_mlir.ml)
      add regression/test_project_diff.py; add regression/test_projects.py
      # the emitter of the frontend alone is what the gate of the kernel drives
      add regression/test_core_wf_gate.py; add regression/test_core_wf_proofs.py
      add regression/test_site.py; add regression/test_method_overload.py ;;
    selfhost/*)
      add regression/test_yon_selfhost.py; add regression/test_selfhost_differential.py
      add regression/test_selfhost_fixpoint.py; add regression/test_selfhost.py ;;
    frontend/module_prefix.ml)
      # the visibility of a module and the calls between Spaces: the projects of many files
      add regression/test_oracle_checks.py; add regression/test_main_selftest.py
      add regression/test_projects.py; add regression/test_project_diff.py
      add regression/test_space_boundary.py; add regression/test_audit_probes.py
      add regression/test_internal_house.py; add regression/test_place_collision.py
      add regression/test_space_boundary_matrix.py; add regression/test_internal_crossing.py
      add regression/test_world_instance.py ;;
    frontend/naturality_symcheck.ml)
      # the squares of naturality: the laws of the proofs say no to a false one
      add regression/test_oracle_checks.py; add regression/test_main_selftest.py
      add regression/test_projects.py; add regression/test_proof_laws.py
      add regression/test_audit_probes.py ;;
    frontend/core_check.ml|frontend/core_wf.ml|frontend/ty_subst.ml|frontend/catt_r_yon.ml|frontend/sct.ml|frontend/cubical_bindings.ml|frontend/call_graph.ml|frontend/tyenv.ml|frontend/main.ml|frontend/test_*.ml)
      # the certifiers and the checks of the kernel: their oracles (frontend/test_*.ml),
      # the self-tests of main.exe, and the corpus they certify
      add regression/test_oracle_checks.py; add regression/test_main_selftest.py
      add regression/test_projects.py
      # purity decides whether a fun has a delta rule, and a proof passes only certified arrows
      add regression/test_arrow_through_a_parameter.py
      group "$T_KERNEL" ;;
    frontend/space_liveness.ml)
      add regression/test_drop_check.py; add regression/test_projects.py
      add regression/test_space_reclaim.py; add regression/test_space_graph.py
      add regression/test_cross_space_runtime.py ;;
    frontend/algebra_check.ml|frontend/law_check.ml)
      add regression/test_algebras.py; add regression/test_alg_hierarchy.py
      add regression/test_heyting_algebra.py; add regression/test_projects.py
      add regression/test_double_negation_is_a_topology.py
      # the same machine decides the laws of a presentation and the squares of a functor
      add regression/test_magma_laws.py; add regression/test_boolean_and_omega.py
      add regression/test_constitutive_laws.py; add regression/test_functor_squares.py
      add regression/test_int64_is_no_ring.py; add regression/test_succ_pred_on_int64.py ;;
    mlir/*)
      # the passes: their verifiers, the meaning of their rewrites, the code they lower to
      add regression/test_mlir_passes.py; add regression/test_mlir_rewrite_semantics.py
      add regression/test_llvm_ir.py; add regression/test_projects.py ;;
    runtime/*)
      add regression/test_runtime_units.py
      group "$T_RUNTIME" ;;
    prelude/*)
      add regression/test_projects.py
      group "$T_PRELUDE" ;;
    frontend/site.ml)
      # the world as a site: the oracle in OCaml, and the names a world publishes
      add regression/test_site.py; add regression/test_world_instance.py
      add regression/test_projects.py ;;
    frontend/linter.ml)
      # one rule, two mouths: the CLI and the language server
      add regression/test_lint.py; add regression/test_lsp.py ;;
    frontend/yon_lsp.ml|lsp/*)
      add regression/test_lsp.py; add regression/test_lsp_abbreviations.py
      add regression/test_lint.py ;;
    meta/*)
      # the kernel of Yon stated in Yon: every theorem is a fun the compiler certifies
      add regression/test_meta_yon.py; add regression/test_empty_is_initial.py
      add regression/test_core_wf_proofs.py ;;
    toolchain/*)
      add regression/test_yon_driver.py; add regression/test_yonc_cache.py
      add regression/test_yon_pipeline.py; add regression/test_projects.py ;;
    regression/bench/*|regression/bench_perf/*)
      # the measurements run in their own tier; the gate keeps that they compute what they claim
      add regression/test_bench_correct.py; add regression/test_benchmarks.py ;;
    website/docs/book/*)
      add regression/test_syntax_triangle.py; add regression/test_website_surface.py ;;
    website/*)
      # the React pages and components have no compiler behind them: only this
      # gate reads them
      add regression/test_website_surface.py ;;
    frontend/*)
      add regression/test_canonical_forms.py; add regression/test_soundness_probes.py
      add regression/test_refusal_catalogue.py; add regression/test_projects.py ;;
    regression/gate.sh|regression/conftest.py)
      # the gate itself: what it keeps of a step that fails, and whether its map
      # still reaches every test of the suite
      add regression/test_gate_keeps_failures.py; add regression/test_gate_map.py ;;
    # a test touched runs itself, and a program of regression/programs/ runs the
    # test that reads it; a test that is gone runs nothing
    regression/test_*.py)
      [ -f "$ROOT/$f" ] && add "$f" ;;
    regression/programs/*)
      t=$(printf '%s\n' "$f" | cut -d/ -f3)
      [ -f "$ROOT/regression/$t.py" ] && add "regression/$t.py" ;;
  esac
done
}

# gate.sh map [<file>...]: the map alone, no build. One line for each file, with
# the tests the fast gate picks for it, and the fixed round under (always). With
# no file, every file git tracks. regression/test_gate_map.py reads it: a test
# that no file picks and the fixed round does not hold is a test only the full
# gate reaches.
if [ "$TIER" = "map" ]; then
  shift
  [ $# -gt 0 ] || set -- $(git -C "$ROOT" ls-files)
  echo "(always):$FIXED"
  for f in "$@"; do
    PICK=""; pick_tests "$f"; echo "$f:$PICK"
  done
  exit 0
fi

# --- tier 0: build + smoke ---------------------------------------------
# The suite writes only in its own temp dirs: a file the repo does not track
# that appears during the run is a test writing by a relative path (it would
# end up in a commit one day).
UNTRACKED_BEFORE=$(cd "$ROOT" && git status --porcelain --untracked-files=all | grep '^??' | sort)
say "tier 0: build"
# The verdict is dune's exit code, never its output: what dune prints depends
# on what the cache let it skip, and one tree must give one verdict.
BOUT=$(dune build --root "$ROOT/frontend" 2>&1) || { echo "$BOUT"; die "build" "$BOUT"; }
# The runtime and the MLIR lowering are part of the compiler the suite runs:
# built from this tree on every run (each tool rebuilds only what changed,
# headers included), so no verdict rests on a binary built before.
ROUT=$(make -C "$ROOT/runtime" 2>&1) || { echo "$ROUT"; die "build (runtime)" "$ROUT"; }
MOUT=$(ninja -C "$ROOT/mlir/build" 2>&1) || { echo "$MOUT"; die "build (MLIR lowering)" "$MOUT"; }
say "tier 0: grammar (Menhir on parser.mly, every run, outside the cache)"
# Declared state of the grammar: no conflict, no useless precedence, no unused
# token, no unreachable symbol, no production never reduced. Every
# shift/reduce choice is written in parser.mly; none is left to Menhir.
GDIR=$(mktemp -d)
cp "$ROOT/frontend/parser.mly" "$GDIR/"
GOUT=$(cd "$GDIR" && menhir --interpret parser.mly </dev/null 2>&1); grc=$?
rm -rf "$GDIR"
g_conf=$(echo "$GOUT" | grep -c "conflict")
g_unused=$(echo "$GOUT" | grep -cE "never useful|unused|unreachable|never reduced")
g_warn=$(echo "$GOUT" | grep -c "Warning")
echo "   conflicts $g_conf, useless/unused $g_unused, warnings $g_warn (declared: 0, 0, 0)"
if [ $grc -ne 0 ] || [ "$g_warn" -ne 0 ] || [ "$g_conf" -ne 0 ] || [ "$g_unused" -ne 0 ]; then
  echo "$GOUT"; die "grammar" "$GOUT"
fi
say "tier 0: the derived files are current (regression/FLOW.md: the grammar, the tokens, the highlighters, the catalogue of refusals)"
# Nothing enters or leaves the syntax without its diff: the EBNF of parser.mly
# (Obelisk), the census of the lexer and the lists the highlighters read from it
# are derived files; one that is stale stops the gate here, with its command.
YOUT=$(python3 "$ROOT/tools/regen.py" --check 2>&1) || { echo "$YOUT"; die "derived files" "$YOUT"; }
say "tier 0: smoke (one example compiles and runs)"
SOUT=$("$ROOT/toolchain/yonc" "$ROOT/examples/vec_basic" -o /tmp/gate_smoke 2>&1) || die "smoke compile" "$SOUT"
/tmp/gate_smoke >/dev/null 2>&1
[ $? -eq 62 ] || die "smoke exit (expected 62, vec_basic from the baseline)"
[ "$TIER" = "0" ] && { echo "gate 0 green ($(( $(date +%s) - t0 ))s)"; exit 0; }

# --- fast: the check of every commit -----------------------------------
if [ "$TIER" = "fast" ]; then
  # the worlds are counted before the tests start them
  WORLDS_DIR="${TMPDIR:-/tmp}"
  WORLDS_BEFORE=$(ls "$WORLDS_DIR" 2>/dev/null | grep '^yon-world-' | sort)
  TOUCHED=$(
    { git -C "$ROOT" diff --name-only HEAD --
      git -C "$ROOT" ls-files --others --exclude-standard
    } | sed '/^$/d' | sort -u
  )
  HEAD_SHA=$(git -C "$ROOT" rev-parse --short HEAD)

  # The lock of the grammar. The source of the syntax is notes/YON.md; the EBNF Obelisk prints
  # from parser.mly is the photograph of the grammar that is. An EBNF other than the one of HEAD
  # is red unless notes/tmp/grammar-declared/<HEAD>.txt names, one per line, the keys of
  # notes/YON.md that authorize the change (# starts a comment); a key that YON.md does not hold,
  # or a declaration with no change, is red as well.
  say "fast: the grammar against HEAD (the EBNF of Obelisk)"
  GH=$(mktemp -d)
  git -C "$ROOT" show HEAD:frontend/parser.mly > "$GH/parser.mly" || die "fast: parser.mly of HEAD"
  EBNF_HEAD=$(obelisk ebnf "$GH/parser.mly" 2>&1) || die "fast: obelisk on the parser of HEAD" "$EBNF_HEAD"
  rm -rf "$GH"
  EBNF_WORK=$(obelisk ebnf "$ROOT/frontend/parser.mly" 2>&1) || die "fast: obelisk on parser.mly" "$EBNF_WORK"
  GDECL="$ROOT/notes/tmp/grammar-declared/$HEAD_SHA.txt"
  GKEYS=$( [ -f "$GDECL" ] && sed 's/#.*//' "$GDECL" | awk 'NF {print $1}' )
  if [ "$EBNF_HEAD" != "$EBNF_WORK" ]; then
    GDIFF=$(diff -u <(echo "$EBNF_HEAD") <(echo "$EBNF_WORK") | sed '1,2d')
    echo "$GDIFF"
    [ -n "$GKEYS" ] || die "fast: the EBNF differs from HEAD and no key of notes/YON.md authorizes it (${GDECL#"$ROOT"/})" "$GDIFF"
    for k in $GKEYS; do
      python3 "$ROOT/notes/yonmd/yon_add.py" show "$k" >/dev/null 2>&1 \
        || die "fast: the key $k of ${GDECL#"$ROOT"/} is not in notes/YON.md" "$GDIFF"
    done
    echo "   the EBNF changes, authorized by: $(echo $GKEYS)"
  else
    [ -z "$GKEYS" ] || die "fast: keys declared in ${GDECL#"$ROOT"/} but the EBNF is the one of HEAD: $(echo $GKEYS)"
    echo "   the EBNF is the one of HEAD"
  fi

  say "fast: touched since HEAD: $(echo $TOUCHED | wc -w | tr -d ' ') file(s)"
  pick_tests $TOUCHED
  # the fixpoint of the self-host and the check of the map, at every commit
  for t in $FIXED; do add "$t"; done
  say "fast: tests:$PICK"
  TF=$("$PYTEST" $PICK -q --basetemp "$PYTEST_TMP" -rfE -n "${YON_JOBS:-32}" --dist loadgroup -m "not bench and not serial" --skip-ledger "$ROOT/regression/SKIPS.txt" 2>&1); rc=$?
  echo "$TF" | grep -E "FAILED|passed|failed|UNDECLARED|STALE" | tail -12
  [ $rc -eq 0 ] || die "fast: tests" "$TF"

  # The MLIR of the corpus against the MLIR of HEAD. A dump is named by the git tree of its
  # inputs (the untracked files included), so the dump of a working copy that becomes a commit
  # is the base of the next run; a missing base is made from an export of HEAD.
  say "fast: the MLIR of the corpus against HEAD ($(( ${YON_JOBS:-$NCPU} )) workers)"
  CACHE="$ROOT/notes/tmp/mlir-cache"; mkdir -p "$CACHE"
  HEAD_TREE=$(git -C "$ROOT" rev-parse "HEAD^{tree}")
  IDX=$(mktemp)
  cp "$(git -C "$ROOT" rev-parse --absolute-git-dir)/index" "$IDX"
  WORK_TREE=$(cd "$ROOT" && GIT_INDEX_FILE="$IDX" git add -A >/dev/null 2>&1 && GIT_INDEX_FILE="$IDX" git write-tree)
  rm -f "$IDX"
  [ -n "$WORK_TREE" ] || die "fast: the tree of the working copy"
  # A dump is named by what it reads, not by the whole tree: the frontend and the toolchain, the
  # prelude, the runtime and the dialect, the programs of the corpus. A change elsewhere (the
  # site, the notes of git, the tools) leaves the name, and the dump, as they are.
  MLIR_INPUTS="examples frontend meta mlir pkg prelude regression runtime selfhost toolchain"
  input_key() { git -C "$ROOT" ls-tree "$1" -- $MLIR_INPUTS | git hash-object --stdin; }
  HEAD_KEY=$(input_key "$HEAD_TREE"); WORK_KEY=$(input_key "$WORK_TREE")
  if [ ! -d "$CACHE/$HEAD_KEY" ]; then
    if [ "$WORK_KEY" = "$HEAD_KEY" ]; then
      dump "$ROOT" "$CACHE/$HEAD_KEY.part" && mv "$CACHE/$HEAD_KEY.part" "$CACHE/$HEAD_KEY"
    else
      EXP="$ROOT/notes/tmp/mlir-head-export"
      rm -rf "$EXP"; mkdir -p "$EXP"
      (cd "$ROOT" && git archive HEAD) | tar -x -C "$EXP" || die "fast: export of HEAD"
      # dune keys its rules on the content: from the build of the working copy it redoes only
      # what HEAD has otherwise
      cp -a "$ROOT/frontend/_build" "$EXP/frontend/" 2>/dev/null
      EOUT=$(cd "$EXP/frontend" && dune build 2>&1) || die "fast: the frontend of HEAD does not build" "$EOUT"
      dump "$EXP" "$CACHE/$HEAD_KEY.part" && mv "$CACHE/$HEAD_KEY.part" "$CACHE/$HEAD_KEY"
      rm -rf "$EXP"
    fi
  fi
  if [ ! -d "$CACHE/$WORK_KEY" ]; then
    dump "$ROOT" "$CACHE/$WORK_KEY.part" && mv "$CACHE/$WORK_KEY.part" "$CACHE/$WORK_KEY"
  fi
  # the cache keeps the base and the working copy alone
  for c in "$CACHE"/*; do
    case "$(basename "$c")" in "$HEAD_KEY"|"$WORK_KEY") ;; *) rm -rf "$c" ;; esac
  done
  MOUT=$(mlir_compare "$CACHE/$HEAD_KEY" "$CACHE/$WORK_KEY"; echo "counts $MLIR_SAME $MLIR_REFUSED $MLIR_LISTED")
  read -r _ same refused listed <<< "$(echo "$MOUT" | tail -1)"
  DIFFS=$(echo "$MOUT" | sed '$d' | awk '{print $2}' | sort)
  # The differences a commit changes on purpose are declared, one name per line, in
  # notes/tmp/mlir-declared/<HEAD>.txt (the names as printed above; # starts a comment). A
  # difference not declared, or a declaration that did not happen, is red.
  DECL="$ROOT/notes/tmp/mlir-declared/$HEAD_SHA.txt"
  DECLARED=$( [ -f "$DECL" ] && sed 's/#.*//' "$DECL" | awk 'NF {print $1}' | sort -u )
  UNDECLARED=$(comm -23 <(echo "$DIFFS" | sed '/^$/d') <(echo "$DECLARED" | sed '/^$/d'))
  UNHAPPENED=$(comm -13 <(echo "$DIFFS" | sed '/^$/d') <(echo "$DECLARED" | sed '/^$/d'))
  [ -n "$DIFFS" ] && echo "$MOUT" | sed '$d'
  echo "   mlir: $same identical, $refused refused on both sides, $listed different ($(echo "$DECLARED" | sed '/^$/d' | wc -l | tr -d ' ') declared in ${DECL#"$ROOT"/})"
  [ -z "$UNDECLARED" ] || die "fast: MLIR differs from HEAD and is not declared: $(echo $UNDECLARED)" "$MOUT"
  [ -z "$UNHAPPENED" ] || die "fast: declared in ${DECL#"$ROOT"/} but unchanged: $(echo $UNHAPPENED)" "$MOUT"

  say "fast: nothing written into the repo, no world left open"
  leaked=""
  for _ in $(seq 50); do       # reapers wake on their launcher's exit: allow 10 s
    leaked=$(comm -13 <(echo "$WORLDS_BEFORE") \
             <(ls "$WORLDS_DIR" 2>/dev/null | grep '^yon-world-' | sort))
    [ -z "$leaked" ] && break
    sleep 0.2
  done
  [ -z "$leaked" ] || die "fast: worlds not released: $leaked"
  UNTRACKED_NEW=$(comm -13 <(echo "$UNTRACKED_BEFORE") \
    <(cd "$ROOT" && git status --porcelain --untracked-files=all | grep '^??' | sort))
  [ -z "$UNTRACKED_NEW" ] || die "fast: the run wrote into the repo: $UNTRACKED_NEW"
  echo "gate fast green ($(( $(date +%s) - t0 ))s)"
  exit 0
fi

# --- tier 1: targeted, from the dirty files or a starting point --------
# A starting point widens the set to the commits already made: the files
# that differ from it (the working tree included) and the untracked ones.
# The tests are the same map either way, so a committed change is not left
# without its targeted tests.
if [ -n "$BASE" ]; then
  say "tier 1: starting point $START ($(git -C "$ROOT" rev-parse --short "$BASE"))"
  DIRTY=$(
    { git -C "$ROOT" diff --name-only "$BASE" --
      git -C "$ROOT" ls-files --others --exclude-standard
    } | sed '/^$/d' | sort -u
  )
else
  DIRTY=$(git -C "$ROOT" status --porcelain | awk '{print $2}')
fi
pick_tests $DIRTY
if [ -n "$PICK" ]; then
  say "tier 1: targeted:$PICK"
  T1=$("$PYTEST" $PICK -q --basetemp "$PYTEST_TMP" -rfE -n "${YON_JOBS:-auto}" --dist loadgroup --skip-ledger "$ROOT/regression/SKIPS.txt" 2>&1); rc=$?
  echo "$T1" | tail -2
  [ $rc -eq 0 ] || die "targeted" "$T1"
else
  say "tier 1: no dirty file mapped - skip declared"
fi
[ "$TIER" = "1" ] && { echo "gate 1 green ($(( $(date +%s) - t0 ))s)"; exit 0; }

# --- tier 2: acceptance (exit codes + conway + quantizer + cross-space) -
say "tier 2: acceptance"
ACCEPT=$(bash "$ROOT/regression/run_regression.sh" 2>&1)
OUT=$(echo "$ACCEPT" | tail -6)
echo "$OUT"
# every acceptance block must report OK: a failed one prints FAIL and the
# script goes on, so checking only the first line let a red block through
for ok in "REGRESSION OK" "CONWAY-CHAINS OK" "QUANTIZER OK" "CROSS-SPACE OK"; do
  echo "$OUT" | grep -q "$ok" || die "acceptance ($ok missing)" "$ACCEPT"
done
[ "$TIER" = "2" ] && { echo "gate 2 green ($(( $(date +%s) - t0 ))s)"; exit 0; }

# --- tier 3: full pytest ------------------------------------------------
# Two phases. The parallel one runs everything but the serial tests on every
# core (xdist groups keep IPC-name and fixed-/tmp users on one worker, see
# conftest); the serial tests then run alone. The timing tests (`bench`) are not
# here: their values are checked on a small run (test_bench_correct), and the
# measurements are `gate.sh bench`. YON_JOBS overrides the worker count (1 =
# fully serial).
# Both phases check the skip ledger: a skip not declared in SKIPS.txt fails.
JOBS="${YON_JOBS:-auto}"
LEDGER="$ROOT/regression/SKIPS.txt"
# Every world a test starts is released when it ends (runtime: the world's
# reaper removes each name in $TMPDIR/yon-world-<tag>, then the registry): a
# registry born during the suite and still there afterwards is a leaked world.
WORLDS_DIR="${TMPDIR:-/tmp}"
WORLDS_BEFORE=$(ls "$WORLDS_DIR" 2>/dev/null | grep '^yon-world-' | sort)
say "tier 3: full pytest, parallel phase (-n $JOBS)"
# `full` asks pytest for the 20 slowest tests of this phase: the time of the gate, test by test
DURATIONS=""; [ $FULL -eq 1 ] && DURATIONS="--durations=20"
T3=$("$PYTEST" "$ROOT/regression/" -q --basetemp "$PYTEST_TMP" -rfE -n "$JOBS" --dist loadgroup -m "not bench and not serial" --skip-ledger "$LEDGER" $DURATIONS 2>&1); rc=$?
[ $FULL -eq 1 ] && echo "$T3" | sed -n '/slowest 20 durations/,/^$/p'
echo "$T3" | grep -E "FAILED|passed|failed|UNDECLARED|STALE" | tail -12
[ $rc -eq 0 ] || die "full pytest (parallel phase)" "$T3"
say "tier 3: full pytest, serial phase (no-xdist tests)"
T3B=$("$PYTEST" "$ROOT/regression/" -q --basetemp "$PYTEST_TMP" -rfE -m "serial and not bench" --skip-ledger "$LEDGER" 2>&1); rc=$?
echo "$T3B" | grep -E "FAILED|passed|failed|UNDECLARED|STALE" | tail -12
[ $rc -eq 0 ] || die "full pytest (serial phase)" "$T3B"
leaked=""
for _ in $(seq 50); do       # reapers wake on their launcher's exit: allow 10 s
  leaked=$(comm -13 <(echo "$WORLDS_BEFORE") \
           <(ls "$WORLDS_DIR" 2>/dev/null | grep '^yon-world-' | sort))
  [ -z "$leaked" ] && break
  sleep 0.2
done
[ -z "$leaked" ] || die "worlds not released after the suite: $leaked"
UNTRACKED_NEW=$(comm -13 <(echo "$UNTRACKED_BEFORE") \
  <(cd "$ROOT" && git status --porcelain --untracked-files=all | grep '^??' | sort))
[ -z "$UNTRACKED_NEW" ] || die "the suite wrote into the repo: $UNTRACKED_NEW"
# the cache keeps one toolchain: the entries of any other can never hit again
if [ -n "$YONC_CACHE_DIR" ] && [ -f "$YONC_CACHE_DIR/.toolchain" ]; then
  python3 "$ROOT/toolchain/yonc_cache_key.py" prune "$YONC_CACHE_DIR" "$(cat "$YONC_CACHE_DIR/.toolchain")"
fi
echo "gate 3 green ($(( $(date +%s) - t0 ))s)"
[ $FULL -eq 1 ] || exit 0

# --- full: the mutants of the control predicates ------------------------
# Each predicate that says no is made to say yes always, on an export of HEAD; a mutant that
# gate 1 and the wide set both leave green is a "no" that no test sees. The round is kept in
# notes/logs/mutants/<round>/ (summary.tsv); a survivor but the control is red.
say "full: the mutants (tools/mutants/run_mutants.py --wide)"
ROUND="full-$(date +%Y%m%dT%H%M%S)"
# the round is of the commit it starts from: HEAD may move while it runs
BASE=$(git -C "$ROOT" rev-parse --short HEAD)
MUT=$(python3 "$ROOT/tools/mutants/run_mutants.py" --wide --ref "$BASE" --round "$ROUND" 2>&1); rc=$?
echo "$MUT" | tail -15
[ $rc -eq 0 ] || die "full: the round of the mutants did not run" "$MUT"
SUMMARY="$ROOT/notes/logs/mutants/$ROUND-$BASE/summary.tsv"
[ -f "$SUMMARY" ] || die "full: no ${SUMMARY#"$ROOT"/}" "$MUT"
# columns: id, file, predicate, verdict of gate 1, its tests, verdict of the wide set, seconds
GATE1_ONLY=$(awk -F'\t' 'NR > 1 && $1 != "control" && $4 == "SURVIVED" && $6 == "killed" {print $1}' "$SUMMARY")
[ -z "$GATE1_ONLY" ] || echo "   seen by the wide set only, not by the map of gate 1: $(echo $GATE1_ONLY)"
NOTAPPLIED=$(awk -F'\t' 'NR > 1 && $4 ~ /^not-applied/ {print $1}' "$SUMMARY")
[ -z "$NOTAPPLIED" ] || echo "   not applied (see ${SUMMARY#"$ROOT"/}): $(echo $NOTAPPLIED)"
NOTBUILT=$(awk -F'\t' 'NR > 1 && $4 == "not-built" {print $1}' "$SUMMARY")
[ -z "$NOTBUILT" ] || die "full: mutants not built, the round is not valid: $(echo $NOTBUILT)" "$(cat "$SUMMARY")"
# a mutant declared equivalent (EQUIVALENT of mutants.py, each with its reason) must survive: one
# that a test kills was declared wrongly
EQUIV=$(python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import mutants; print("\n".join(sorted(mutants.EQUIVALENT)))' "$ROOT/tools/mutants") \
  || die "full: the table of the equivalent mutants does not read" ""
echo "   declared equivalent: $(echo $EQUIV)"
WRONG=$(awk -F'\t' 'NR > 1 && ($4 ~ /^killed/ || $6 == "killed") {print $1}' "$SUMMARY" | grep -Fxf <(echo "$EQUIV"))
[ -z "$WRONG" ] || die "full: declared equivalent, and killed by a test: $(echo $WRONG)" "$(cat "$SUMMARY")"
SURV=$(awk -F'\t' 'NR > 1 && $1 != "control" && $6 == "SURVIVED" {print $1}' "$SUMMARY" | grep -vFxf <(echo "$EQUIV"))
[ -z "$SURV" ] || die "full: mutants no test sees: $(echo $SURV) (${SUMMARY#"$ROOT"/})" "$(cat "$SUMMARY")"
echo "gate full green ($(( $(date +%s) - t0 ))s)"

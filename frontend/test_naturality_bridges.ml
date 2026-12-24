(* SPDX-License-Identifier: AGPL-3.0-only *)
(* Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com> *)
(* test_naturality_bridges.ml - oracle for the bridge to Z3.
 *
 * naturality_smtcheck.ml holds what every SMT question shares: a value as the
 * bits SMT-LIB names it by, and the run of z3. The translation of a value is
 * pure and decidable, and gets known-answer coverage here, on both carriers and
 * in both directions - the double that is an integer and the one that is not,
 * the digits a double cannot tell apart, the fraction that is no Int64. The
 * external invocation (run_z3, via Sys.command) needs z3 on PATH, and the
 * question each checker writes is read where that checker is read. *)

open Surface_ast

let pass = ref 0
let fails = ref 0
let check name cond =
  if cond then (incr pass; Printf.printf "  [PASS] %s\n" name)
  else (incr fails; Printf.printf "  [FAIL] %s\n" name)

let l = dummy_loc

let () =
  let module Z = Naturality_smtcheck in
  Printf.printf "=== naturality bridge (smt translation) oracle ===\n\n";

  (* ── literals by their exact bits ──────────────────────────────────── *)
  check "smt f64: 1.0 -> (fp #b0 #b01111111111 #b0...0)"
    (Z.literal Z.F64 1.0 l = Some ("(fp #b0 #b01111111111 #b" ^ String.make 52 '0' ^ ")"));
  check "smt f64: -0.0 keeps its sign bit"
    (Z.literal Z.F64 (-0.0) l = Some ("(fp #b1 #b00000000000 #b" ^ String.make 52 '0' ^ ")"));
  check "smt f64: 3.14159265 and 3.1415926 are two constants"
    (Z.literal Z.F64 3.14159265 l <> Z.literal Z.F64 3.1415926 l);
  check "smt i64: 5 -> 64-bit two's complement"
    (Z.literal Z.I64 5.0 l = Some ("#b" ^ String.make 61 '0' ^ "101"));
  check "smt i64: -1 -> all ones"
    (Z.literal Z.I64 (-1.0) l = Some ("#b" ^ String.make 64 '1'));
  (* 2^53 and 2^53 + 1 are one double: the digits written say which, and without digits there is
     no answer *)
  let at line digits =
    let loc = { l with file = "digits"; start_line = line; start_col = 0 } in
    Hashtbl.replace exact_int_literals ("digits", line, 0) digits; loc in
  let big = at 1 "9007199254740992" and next = at 2 "9007199254740993" in
  check "smt i64: 2^53 + 1 is the integer its digits name"
    (Z.literal Z.I64 9007199254740992.0 next = Some ("#b" ^ String.make 10 '0' ^ "1" ^ String.make 52 '0' ^ "1"));
  check "smt i64: 2^53 and 2^53 + 1 are two constants"
    (Z.literal Z.I64 9007199254740992.0 big <> Z.literal Z.I64 9007199254740992.0 next);
  check "smt i64: a double past 2^53 with no digits is no integer -> None"
    (Z.literal Z.I64 9007199254740992.0 l = None);
  check "smt i64: a fraction is not an Int64 -> None"
    (Z.literal Z.I64 2.5 l = None);

  Printf.printf "\n%d passed, %d failed\n" !pass !fails;
  if !fails > 0 then exit 1

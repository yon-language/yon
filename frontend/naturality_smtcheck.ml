(* SPDX-License-Identifier: AGPL-3.0-only *)
(* Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com> *)
(* naturality_smtcheck.ml
 *
 * The bridge to Z3: a value as the bits SMT-LIB names it by, and the run of z3
 * on a program written by whoever asks the question. The question itself - the
 * two sides, the negated equality, the reading of the answer - belongs to the
 * checker that asks it, because the square of a functor and the law of an
 * algebra are not one question with one shape; this file is what they share.
 *
 * The values are the ones the program computes with, never an idealization:
 *   - Number is an IEEE double, (_ FloatingPoint 11 53);
 *   - Int64 is a 64-bit two's-complement integer, (_ BitVec 64);
 * and two values are the same iff they have the same bits: SMT-LIB `=`, the
 * identity the runtime uses (NaN is one value, +0 and -0 are two). A constant
 * is given by its exact bits, never by a decimal rendering. *)

module S = Surface_ast

type carrier = F64 | I64

let bits (n : Int64.t) (width : int) (from : int) : string =
  String.init width (fun i ->
    if Int64.logand (Int64.shift_right_logical n (from - 1 - i)) 1L = 1L then '1' else '0')

(* A literal at its carrier, by its exact bits. *)
let literal (carrier : carrier) (f : float) (loc : S.location) : string option =
  match carrier with
  | F64 ->
      let b = Int64.bits_of_float f in
      Some (Printf.sprintf "(fp #b%s #b%s #b%s)"
              (bits b 1 64) (bits (Int64.shift_left b 1) 11 64)
              (bits (Int64.shift_left b 12) 52 64))
  | I64 ->
      Option.map (fun n -> Printf.sprintf "#b%s" (bits n 64 64)) (S.int64_of_literal f loc)

(* Run z3 with the formula on stdin, return stdout. 5s timeout. *)
let run_z3 (smt_program : string) : (string, string) result =
  let tmp_in = Filename.temp_file "yon_smt_" ".smt2" in
  let oc = open_out tmp_in in
  output_string oc smt_program;
  close_out oc;
  let tmp_out = Filename.temp_file "yon_smt_" ".out" in
  let cmd = Printf.sprintf "z3 -smt2 -T:5 %s > %s 2>&1"
              (Filename.quote tmp_in) (Filename.quote tmp_out) in
  let rc = Sys.command cmd in
  let ic = open_in tmp_out in
  let buf = Buffer.create 256 in
  (try
    while true do Buffer.add_channel buf ic 4096 done
  with End_of_file -> ());
  close_in ic;
  Sys.remove tmp_in;
  Sys.remove tmp_out;
  let output = Buffer.contents buf in
  if rc <> 0 && rc <> 1 then  (* z3 returns 1 with sat in some modes *)
    Error (Printf.sprintf "z3 exit %d: %s" rc output)
  else
    Ok output

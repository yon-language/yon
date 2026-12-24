(* SPDX-License-Identifier: AGPL-3.0-only *)
(* Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com> *)
(* law_check.ml — the verdict a declared law receives, and the solver that gives it.
 *
 * A law is proved, refuted, or not decided, and that verdict is a value of
 * Omega: proven when the certification closes it, refuted with the input where
 * it fails, unknown when it leaves the fragment the normalizer and the solver
 * model, or the solver is absent. A refuted law rejects the program; one that
 * is not certified rejects it too.
 *
 * The solver models the values the program computes with, never an
 * idealization: Number is an IEEE double, Int64 a 64-bit two's-complement
 * integer, and two values are the same iff they have the same bits (the
 * identity the runtime uses).
 *
 * The laws of an algebra are decided in Algebra_check, which reads this
 * verdict. The square of a natural transformation is decided in Functor_check,
 * where the arrow lives: a transformation stands on two functors, and the
 * square is read from the clause of each object and the fun that realizes each
 * generator. *)

type verdict =
  | Proven of string        (* by what *)
  | Refuted of string       (* a counterexample *)
  | Unknown of string       (* why it is not decided *)

let z3_available () =
  Sys.command "command -v z3 >/dev/null 2>&1" = 0

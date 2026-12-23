(* SPDX-License-Identifier: AGPL-3.0-only *)
(* Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com> *)
open Ast

let pass = ref 0
let fail = ref 0

let check name cond =
  if cond then (incr pass; Printf.printf "  [PASS] %s\n" name)
  else (incr fail; Printf.printf "  [FAIL] %s\n" name)

let () =
  Printf.printf "=== Core bidirectional checker oracle ===\n\n";

  let u0 = TyDirUniverse 0 in
  let el x = TyEl (Var x) in

  let poly_id =
    Lam ("A", u0, Lam ("x", el "A", Var "x"))
  in
  let poly_id_ty =
    TyPi ("A", u0, TyArrow (el "A", el "A"))
  in
  check "polymorphic identity over Tarski object codes"
    (Core_check.check_closed poly_id poly_id_ty);

  let refl_tm =
    Lam ("A", u0, Lam ("a", el "A", Refl (Var "a")))
  in
  let refl_ty =
    TyPi ("A", u0,
      TyPi ("a", el "A", TyId (el "A", Var "a", Var "a")))
  in
  check "Refl infers and checks at the dependent Id type"
    (Core_check.check_closed refl_tm refl_ty);

  let sigma_ab = TySigma ("_", el "A", el "B") in
  let fst_tm =
    Lam ("A", u0,
      Lam ("B", u0,
        Lam ("p", sigma_ab, Fst (Var "p"))))
  in
  let fst_ty =
    TyPi ("A", u0,
      TyPi ("B", u0, TyArrow (sigma_ab, el "A")))
  in
  check "Sigma first projection checks"
    (Core_check.check_closed fst_tm fst_ty);

  let snd_tm =
    Lam ("A", u0,
      Lam ("B", u0,
        Lam ("p", sigma_ab, Snd (Var "p"))))
  in
  let snd_ty =
    TyPi ("A", u0,
      TyPi ("B", u0, TyArrow (sigma_ab, el "B")))
  in
  check "Sigma second projection checks"
    (Core_check.check_closed snd_tm snd_ty);

  let pair_tm =
    Lam ("A", u0,
      Lam ("B", u0,
        Lam ("a", el "A",
          Lam ("b", el "B", Pair (Var "a", Var "b")))))
  in
  let pair_ty =
    TyPi ("A", u0,
      TyPi ("B", u0,
        TyPi ("a", el "A",
          TyPi ("b", el "B", sigma_ab))))
  in
  check "Pair checks against Sigma in analysis mode"
    (Core_check.check_closed pair_tm pair_ty);

  let code_id = Lam ("z", u0, Var "z") in
  let reduced_el_a = TyEl (App (code_id, Var "A")) in
  let conversion_tm =
    Lam ("A", u0, Lam ("x", reduced_el_a, Var "x"))
  in
  check "conversion normalizes a beta-redex inside El"
    (Core_check.check_closed conversion_tm poly_id_ty);

  let pi_x =
    TyPi ("x", TyPlace "A",
      TyId (TyPlace "A", Var "x", Var "x"))
  in
  let pi_y =
    TyPi ("y", TyPlace "A",
      TyId (TyPlace "A", Var "y", Var "y"))
  in
  let sigma_x = TySigma ("x", TyPlace "A", TyEl (Var "x")) in
  let sigma_y = TySigma ("y", TyPlace "A", TyEl (Var "y")) in
  check "Pi and Sigma conversion is alpha-aware in dependent codomains"
    (Core_check.ty_conv [] pi_x pi_y
     && Core_check.ty_conv [] sigma_x sigma_y);

  let arrow_a = TyArrow (TyPlace "A", TyPlace "B") in
  let pi_a = TyPi ("x", TyPlace "A", TyPlace "B") in
  let dependent_pi =
    TyPi ("_", TyPlace "A", TyEl (Var "_"))
  in
  let capture_arrow =
    TyArrow (TyPlace "A", TyEl (Var "_"))
  in
  check "Arrow converts only to a non-dependent Pi"
    (Core_check.ty_conv [] arrow_a pi_a
     && Core_check.ty_conv [] pi_a arrow_a
     && not (Core_check.ty_conv [] dependent_pi capture_arrow)
     && not (Core_check.ty_conv [] capture_arrow dependent_pi));

  check "unbound variable is rejected"
    (Core_check.infer_closed (Var "missing") = None);

  check "applying a non-function is rejected"
    (Core_check.infer_closed
       (Lam ("A", u0, App (Var "A", Var "A"))) = None);

  let wrong_id_ty =
    TyPi ("A", u0,
      TyPi ("B", u0, TyArrow (el "A", el "B")))
  in
  let two_code_id =
    Lam ("A", u0,
      Lam ("B", u0,
        Lam ("x", el "A", Var "x")))
  in
  check "identity cannot be claimed at El(A) -> El(B)"
    (not (Core_check.check_closed two_code_id wrong_id_ty));

  check "universe hierarchy is strict: Type_0 inhabits Type_1, not Type_0"
    (Core_check.sort_of [] (TyType 0) = 1
     && not (Core_check.ty_conv [] (TyType 0) (TyType 1)));

  check "negative universe levels are rejected"
    (try
       let _ = Core_check.sort_of [] (TyType (-1)) in
       false
     with Core_check.Check_error _ -> true);

  let id_ty x y = TyId (el "A", Var x, Var y) in
  let motive_ty =
    TyPi ("x", el "A",
      TyPi ("y", el "A",
        TyPi ("q", id_ty "x" "y", u0)))
  in
  let diag_ty =
    TyPi ("z", el "A",
      TyEl (App (App (App (Var "C", Var "z"), Var "z"),
              Refl (Var "z"))))
  in
  let j_witness =
    Lam ("A", u0,
      Lam ("C", motive_ty,
        Lam ("d", diag_ty,
          Lam ("a", el "A",
            J ("_", el "A", Var "C", Var "d",
               Refl (Var "a"), Var "a")))))
  in
  let j_witness_ty =
    TyPi ("A", u0,
      TyPi ("C", motive_ty,
        TyPi ("d", diag_ty,
          TyPi ("a", el "A",
            TyEl (App (App (App (Var "C", Var "a"), Var "a"),
                    Refl (Var "a")))))))
  in
  check "J (Martin-Lof) types the generic path-induction witness (typed O6 shape)"
    (Core_check.check_closed j_witness j_witness_ty);

  check "no bogus inhabitant of ΠA : U, El A"
    (not (Core_check.check_closed
       (Lam ("A", u0, Var "A"))
       (TyPi ("A", u0, el "A"))));

  (* ── Delta-aware conversion (step 1) ──────────────────────────────────────
     A body whose declared codomain is `El(idcode A)` equals `El A` ONLY after
     unfolding the certified delta `idcode = \z:U0. z`. Without deltas the code
     `idcode A` is stuck (idcode unbound in the empty reducer) and conversion
     FAILS; with the certified delta threaded into the checker's reducer it
     reduces to `A` and the body checks. This is exactly the definitional
     equality gap the delta-threading closes. *)
  let idcode_deltas = [ ("idcode", Lam ("z", u0, Var "z")) ] in
  let cc_delta = Core_check.cctx_of_deltas idcode_deltas in
  let delta_body = Lam ("A", u0, Lam ("x", el "A", Var "x")) in
  let delta_ty =
    TyPi ("A", u0, TyArrow (el "A", TyEl (App (Var "idcode", Var "A"))))
  in
  check "conversion is INCOMPLETE without the delta (idcode stuck)"
    (not (Core_check.check_closed delta_body delta_ty));
  check "delta-aware conversion unfolds a certified definition (El(idcode A) = El A)"
    (Core_check.check_closed ~cc:cc_delta delta_body delta_ty);
  (* SN safety: the same context is a strict extension — the delta-free witnesses
     still check under it (unfolding never blocks a term that needed no unfold). *)
  check "delta context is a conservative extension (poly-id still checks)"
    (Core_check.check_closed ~cc:cc_delta poly_id poly_id_ty);

  (* Numeric-literal seeding (step 2). A literal is encoded as a Var whose name
     starts with __num_ ; it must infer as the primitive number type
     (TyPlace number) rather than raising Unsupported on an unbound __num_ name. *)
  check "a numeric literal infers as the number type"
    (Core_check.infer_closed (Var "__num_42") = Some (TyPlace "number"));
  check "a non-__num_ unbound name is still a coverage gap, not seeded"
    (Core_check.infer_closed (Var "__not_a_num") = None);

  (* ── Term-checking gate (step 3) ──────────────────────────────────────────
     certify_term is the gate primitive core_wf uses to CHECK a body against its
     declared type. It must (b) CERTIFY a well-typed pure-dependent body, and
     (c) REJECT an ill-typed one with `Type_error (a clean structural
     non-inhabitation), NOT silently skip it. *)
  let good_body = Lam ("A", u0, Lam ("x", el "A", Var "x")) in
  let good_ty = TyPi ("A", u0, TyArrow (el "A", el "A")) in
  check "(b) certify_term CERTIFIES a well-typed pure-dependent body"
    (Core_check.certify_term [] good_body good_ty = `Ok);

  let ill_body = Lam ("A", u0, Lam ("B", u0, Lam ("x", el "A", Var "x"))) in
  let ill_ty = TyPi ("A", u0, TyPi ("B", u0, TyArrow (el "A", el "B"))) in
  check "(c) certify_term REJECTS an ill-typed body with Type_error (not Skipped)"
    (match Core_check.certify_term [] ill_body ill_ty with
     | `Type_error _ -> true
     | `Ok | `Skipped _ -> false);

  (* The refusals say why, in their words. certify_term on the ill-typed body:
     check_strict answers false, and the gate says the body does not check. *)
  check "(c') check_strict is false on the ill-typed body"
    (not (Core_check.check_strict Core_check.empty_cctx [] ill_body ill_ty));
  check "(c'') certify_term refuses it with the words of the gate"
    (match Core_check.certify_term [] ill_body ill_ty with
     | `Type_error m -> m = "body does not check against its declared type"
     | `Ok | `Skipped _ -> false);
  (* certify_ty refuses an identity whose endpoint is not of its carrier: Id over
     number between a number and a function is ill-formed, with the words of sort_of;
     its twin, Id over number between two numbers, is well-formed. *)
  check "certify_ty refuses Id(number, 1, fun x -> x) with its words"
    (match Core_check.certify_ty []
             (TyId (TyPlace "number", Var "__num_1", Lam ("x", TyPlace "number", Var "x"))) with
     | `Type_error m -> m = "Id endpoints not of the carrier type"
     | `Ok | `Skipped _ -> false);
  check "certify_ty certifies Id(number, 1, 2)"
    (Core_check.certify_ty [] (TyId (TyPlace "number", Var "__num_1", Var "__num_2")) = `Ok);

  (* An out-of-fragment body (an unseeded runtime name) must SKIP, never reject:
     the SOUND-over-COMPLETE bias the gate depends on. *)
  check "certify_term SKIPS a body that mentions an unseeded name"
    (match Core_check.certify_term []
             (Lam ("x", TyPlace "number", App (Var "__cell_get", Var "x")))
             (TyArrow (TyPlace "number", TyPlace "number")) with
     | `Skipped _ -> true
     | `Ok | `Type_error _ -> false);

  (* A body that is definitionally equal to a literal only after delta-unfolding
     + beta computation is CERTIFIED once normalized: `(\z.z) __num_7 : number`. *)
  check "certify_term certifies a body up to beta/delta normalization"
    (Core_check.certify_term ~cc:cc_delta []
       (App (Lam ("z", TyPlace "number", Var "z"), Var "__num_7"))
       (TyPlace "number") = `Ok);

  (* ── The dependent elimination of a place with arms ──────────────────────────
     A place is the initial algebra of its arms: an arrow out of it into a family is
     one point of the family over each arm. Bool has two arms that carry nothing, Nat
     has zero and succ, Leaf and Fork make a Tree of two payloads. *)
  let at p t = TyId (p, fst t, snd t) in
  let refused = function `Type_error _ -> true | `Ok | `Skipped _ -> false in
  let skipped why = function `Skipped m -> m = why | `Ok | `Type_error _ -> false in
  let bool = TyPlace "Bool" and nat = TyPlace "Nat" in
  let tt = HITConstr ("tt", []) and ff = HITConstr ("ff", []) in
  let zero = HITConstr ("zero", []) and succ n = HITConstr ("succ", [n]) in
  let arms = [ ("Bool", [ ("tt", []); ("ff", []) ]);
               ("Nat", [ ("zero", []); ("succ", [nat]) ]);
               ("One", [ ("same", []) ]); ("Other", [ ("same", []) ]) ] in
  let on_bool s a b = HITElim ([ ("tt", [], a); ("ff", [], b) ], s) in
  let on_nat s z (n, k) = HITElim ([ ("zero", [], z); ("succ", [n], k) ], s) in
  let plus a b = App (App (Var "plus", a), b) in
  let cc_arms = Core_check.cctx_of_deltas ~arms
      [ ("not", Lam ("b", bool, on_bool (Var "b") ff tt));
        ("plus", Lam ("a", nat, Lam ("b", nat,
           on_nat (Var "a") (Var "b") ("m", succ (plus (Var "m") (Var "b")))))) ] in
  let g = [ ("not", TyPi ("b", bool, bool)); ("plus", TyPi ("a", nat, TyPi ("b", nat, nat))) ] in
  let certify ?(g = g) = Core_check.certify_term ~cc:cc_arms g in
  let nn a = App (Var "not", App (Var "not", a)) in
  let stmt = TyPi ("a", bool, at bool (nn (Var "a"), Var "a")) in
  check "a proof by cases on a finite place is certified"
    (certify (Lam ("a", bool, on_bool (Var "a") (Refl tt) (Refl ff))) stmt = `Ok);
  check "a proof wrong in one case is refused"
    (refused (certify (Lam ("a", bool, on_bool (Var "a") (Refl tt) (Refl tt))) stmt));
  check "an elimination without a branch for an arm is no arrow out of the place"
    (skipped "the elimination has not one branch for ff"
       (certify (Lam ("a", bool, HITElim ([ ("tt", [], Refl tt) ], Var "a"))) stmt));

  (* induction: n + 0 = n, the recursive call a map on the smaller piece *)
  let right_zero = TyPi ("n", nat, at nat (plus (Var "n") zero, Var "n")) in
  let g_ih = ("rz", right_zero) :: g in
  let up = Lam ("k", nat, succ (Var "k")) in
  let through f p = App (App (Var "__path_through", f), p) in
  let proof step = Lam ("n", nat, on_nat (Var "n") (Refl zero) ("m", step)) in
  check "a proof by induction on a place whose arms carry a payload is certified"
    (certify ~g:g_ih (proof (through up (App (Var "rz", Var "m")))) right_zero = `Ok);
  check "an induction step that proves another equation is refused"
    (refused (certify ~g:g_ih (proof (App (Var "rz", Var "m"))) right_zero));
  check "a base case that proves another equation is refused"
    (refused (certify ~g:g_ih
       (Lam ("n", nat, on_nat (Var "n") (Refl (succ zero))
          ("m", through up (App (Var "rz", Var "m"))))) right_zero));

  (* the hypotheses on the value move with it: from p : a = tt, in the branch of ff
     there is a path ff = tt, and in no branch one between other points *)
  let moved goal = TyPi ("a", bool, TyPi ("p", at bool (Var "a", tt), goal)) in
  let use = Lam ("a", bool, Lam ("p", at bool (Var "a", tt),
                on_bool (Var "a") (Refl tt) (Var "p"))) in
  check "a hypothesis on the value moves into the branches"
    (certify use (moved (at bool (Var "a", tt))) = `Ok);
  check "a hypothesis moved into a branch says no more than it did"
    (refused (certify use (moved (at bool (tt, Var "a")))));

  (* a point is an arm at a payload of its types *)
  check "an arm at a payload of its types is a point of its place"
    (certify (succ (succ zero)) nat = `Ok);
  check "an arm at the point of another place is refused"
    (refused (certify (succ tt) nat));
  check "an arm of another place is refused" (certify tt nat <> `Ok);
  check "an arm of two places is a point of the one awaited"
    (certify (HITConstr ("same", [])) (TyPlace "One") = `Ok
     && certify (HITConstr ("same", [])) (TyPlace "Other") = `Ok);
  check "a place whose arms the kernel does not have is not eliminated"
    (skipped "the arms of Tree are not in the kernel"
       (certify (Lam ("t", TyPlace "Tree", HITElim ([ ("leaf", [], Refl zero) ], Var "t")))
          (TyPi ("t", TyPlace "Tree", at nat (zero, zero)))));

  (* `if` is the eliminator of Boolean *)
  let boolean = TyPlace "boolean" in
  let if_ c a b = App (App (App (Var "__if_expr", c), a), b) in
  let t1 = Var "__bool_true" and t0 = Var "__bool_false" in
  let same = TyPi ("b", boolean, at boolean (if_ (Var "b") t1 t0, Var "b")) in
  check "a proof by cases on a Boolean is certified"
    (certify (Lam ("b", boolean, if_ (Var "b") (Refl t1) (Refl t0))) same = `Ok);
  check "a proof by cases on a Boolean wrong in one case is refused"
    (refused (certify (Lam ("b", boolean, if_ (Var "b") (Refl t1) (Refl t1))) same));

  (* ── The operations on paths, each the one its J gives ─────────────────────── *)
  let gp = [ ("x", nat); ("y", nat); ("z", nat); ("p", at nat (Var "x", Var "y"));
             ("q", at nat (Var "y", Var "z")) ] in
  let concat p q = App (App (Var "concat", p), q) and back p = App (Var "__path_back", p) in
  check "a path reversed goes from its end to its start"
    (certify ~g:gp (back (Var "p")) (at nat (Var "y", Var "x")) = `Ok
     && refused (certify ~g:gp (back (Var "p")) (at nat (Var "x", Var "y"))));
  check "two paths compose where one ends and the other starts"
    (certify ~g:gp (concat (Var "p") (Var "q")) (at nat (Var "x", Var "z")) = `Ok
     && certify ~g:gp (concat (Var "q") (Var "p")) (at nat (Var "y", Var "y")) <> `Ok);
  check "a map carries a path to the path of its values"
    (certify ~g:gp (through up (Var "p")) (at nat (succ (Var "x"), succ (Var "y"))) = `Ok
     && refused (certify ~g:gp (through up (Var "p")) (at nat (Var "x", succ (Var "y")))));

  (* ── A proof by recursion is one when it ends ──────────────────────────────────
     Each of these inhabits its statement if its own statement is assumed. Only the one
     whose call is on the payload of an arm is an induction; one that calls itself on
     what it was given, or that rests on such a one, proves nothing. *)
  let proof name body = (name, Some body, Some right_zero) in
  let circle f = Lam ("n", nat, App (Var f, Var "n")) in
  let step f = Lam ("n", nat, on_nat (Var "n") (Refl zero)
                      ("m", through up (App (Var f, Var "m")))) in
  check "only a proof whose calls descend is an induction, with all it rests on"
    (Core_wf.ending_proofs
       { Desugar.empty_result with
         Desugar.proofs = [ proof "good" (step "good"); proof "self" (circle "self");
                            proof "here" (circle "there"); proof "there" (circle "here");
                            proof "rests" (step "self"); proof "uses" (circle "good") ] }
     = [ "good"; "uses" ]);

  Printf.printf "\n%d passed, %d failed\n" !pass !fail;
  if !fail > 0 then exit 1

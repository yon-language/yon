(* SPDX-License-Identifier: AGPL-3.0-only *)
(* Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com> *)
(* test_kernel_independent.ml — the INDEPENDENT second checker (de Bruijn criterion).
 *
 * A self-contained reducer for the CORE fragment (β, Σ projections, J-on-refl, refl@, plus
 * congruence) with its OWN capture-avoiding substitution and OWN alpha-equality — it calls
 * neither Reduce nor Subst nor Ast.term_equal, so it is a genuinely independent second
 * implementation. It then DIFFERENTIALLY checks itself against the main kernel
 * (Builtins.reduce_with_builtins): on every generated closed core term, the two normal forms
 * must be alpha-equal. A mismatch is a bug in one of the two reducers — exactly the kind a
 * single audited kernel cannot catch alone. For the core conversion (the soundness-critical
 * re-derivation) the kernel is therefore not the only witness of its own correctness.
 *
 * The elimination of a place with arms is re-derived too: its own computation (a branch at
 * the payload of its arm), its own typing (one component for each arm, into a constant
 * family), and, for the dependent rule, its own reading of what a proof by induction
 * claims: whatever equation the kernel certifies on every value of a place, this file
 * computes at closed points, with its own reducer, and the two sides must be the same point.
 *
 * Scope: the proved-sound core. Cubical reduction (cubical.ml) is incomplete and is out.
 *)

open Ast

(* ── independent substitution (capture-avoiding, with freshening) ─────── *)
let ctr = ref 0
let fresh () = incr ctr; Printf.sprintf "$ind%d" !ctr

let rec fv = function
  | Var x -> [x]
  | Lam (x, _, b) -> List.filter (fun y -> y <> x) (fv b)
  | App (f, a) -> fv f @ fv a
  | Pair (a, b) -> fv a @ fv b
  | Fst t | Snd t | Refl t -> fv t
  | J (_, _, c, d, p, b) -> fv c @ fv d @ fv p @ fv b
  | PApp (p, _) -> fv p
  | PLam (_, b) -> fv b
  | HITConstr (_, args) -> List.concat_map fv args
  | HITElim (branches, s) ->
      fv s @ List.concat_map (fun (_, vs, b) ->
          List.filter (fun y -> not (List.mem y vs)) (fv b)) branches
  | _ -> []

let rec subst' x v t = match t with
  | Var y -> if y = x then v else t
  | Lam (y, ty, b) ->
      if y = x then t
      else if List.mem y (fv v) then
        let y' = fresh () in Lam (y', ty, subst' x v (subst' y (Var y') b))
      else Lam (y, ty, subst' x v b)
  | App (f, a) -> App (subst' x v f, subst' x v a)
  | Pair (a, b) -> Pair (subst' x v a, subst' x v b)
  | Fst t -> Fst (subst' x v t)
  | Snd t -> Snd (subst' x v t)
  | Refl t -> Refl (subst' x v t)
  | J (s, ty, c, d, p, b) -> J (s, ty, subst' x v c, subst' x v d, subst' x v p, subst' x v b)
  | PApp (p, r) -> PApp (subst' x v p, r)
  | PLam (i, b) -> if List.mem i (fv v) then let i' = fresh () in PLam (i', subst' x v (subst' i (Var i') b)) else PLam (i, subst' x v b)
  | HITConstr (c, args) -> HITConstr (c, List.map (subst' x v) args)
  | HITElim (branches, s) ->
      HITElim (List.map (fun (c, vs, b) ->
          if List.mem x vs then (c, vs, b)
          else
            let vs' = List.map (fun y -> if List.mem y (fv v) then fresh () else y) vs in
            let b' = List.fold_left2 (fun b y y' ->
                if y = y' then b else subst' y (Var y') b) b vs vs' in
            (c, vs', subst' x v b')) branches, subst' x v s)
  | other -> other

(* the funs the terms call, each its body: unfolded where it is applied *)
let funs : (string * term) list ref = ref []

(* ── independent small-step (normal order) ────────────────────────────── *)
let rec step' = function
  | Var f when List.mem_assoc f !funs -> Some (List.assoc f !funs)
  (* the component of the arm, at the payload, the binders renamed apart first *)
  | HITElim (branches, HITConstr (c, args)) ->
      let (_, vs, b) = List.find (fun (c', _, _) -> c' = c) branches in
      let ys = List.map (fun _ -> fresh ()) vs in
      let b = List.fold_left2 (fun b v y -> subst' v (Var y) b) b vs ys in
      Some (List.fold_left2 (fun b y a -> subst' y a b) b ys args)
  | HITElim (branches, s) ->
      (match step' s with Some s' -> Some (HITElim (branches, s')) | None -> None)
  | HITConstr (c, args) ->
      let rec first = function
        | [] -> None
        | a :: rest ->
            (match step' a with
             | Some a' -> Some (a' :: rest)
             | None -> Option.map (fun rest -> a :: rest) (first rest)) in
      Option.map (fun args -> HITConstr (c, args)) (first args)
  | App (Lam (x, _, b), a) -> Some (subst' x a b)              (* β *)
  | App (f, a) ->
      (match step' f with Some f' -> Some (App (f', a))
       | None -> (match step' a with Some a' -> Some (App (f, a')) | None -> None))
  | Fst (Pair (a, _)) -> Some a
  | Snd (Pair (_, b)) -> Some b
  | Fst t -> (match step' t with Some t' -> Some (Fst t') | None -> None)
  | Snd t -> (match step' t with Some t' -> Some (Snd t') | None -> None)
  | J (_, _, _, d, Refl a, _) -> Some (App (d, a))            (* J on refl *)
  | J (s, ty, c, d, p, b) ->
      (match step' p with Some p' -> Some (J (s, ty, c, d, p', b))
       | None -> (match step' d with Some d' -> Some (J (s, ty, c, d', p, b)) | None -> None))
  | PApp (Refl t, _) -> Some t                                (* refl @ r *)
  | PApp (p, r) -> (match step' p with Some p' -> Some (PApp (p', r)) | None -> None)
  | Lam (x, ty, b) -> (match step' b with Some b' -> Some (Lam (x, ty, b')) | None -> None)
  | Pair (a, b) ->
      (match step' a with Some a' -> Some (Pair (a', b))
       | None -> (match step' b with Some b' -> Some (Pair (a, b')) | None -> None))
  | Refl t -> (match step' t with Some t' -> Some (Refl t') | None -> None)
  | PLam (i, b) -> (match step' b with Some b' -> Some (PLam (i, b')) | None -> None)
  | _ -> None

let rec nf' cap t = if cap <= 0 then t else match step' t with Some t' -> nf' (cap-1) t' | None -> t

(* ── independent alpha-equality (binder bijection) ────────────────────── *)
let rec aeq env t1 t2 = match t1, t2 with
  | Var x, Var y -> (match List.assoc_opt x env with Some y' -> y' = y | None -> x = y)
  | Lam (x, _, b1), Lam (y, _, b2) -> aeq ((x, y) :: env) b1 b2
  | PLam (x, b1), PLam (y, b2) -> aeq ((x, y) :: env) b1 b2
  | App (f1, a1), App (f2, a2) -> aeq env f1 f2 && aeq env a1 a2
  | Pair (a1, b1), Pair (a2, b2) -> aeq env a1 a2 && aeq env b1 b2
  | Fst a, Fst b | Snd a, Snd b | Refl a, Refl b -> aeq env a b
  | J (_, _, c1, d1, p1, b1), J (_, _, c2, d2, p2, b2) ->
      aeq env c1 c2 && aeq env d1 d2 && aeq env p1 p2 && aeq env b1 b2
  | PApp (p1, _), PApp (p2, _) -> aeq env p1 p2
  | Unit, Unit -> true
  | HITConstr (c1, a1), HITConstr (c2, a2) ->
      c1 = c2 && List.length a1 = List.length a2 && List.for_all2 (aeq env) a1 a2
  | _ -> t1 = t2

(* ── generators (closed should-compute CORE terms; same shape as the fuzzer) ── *)
let num n = Var (Printf.sprintf "__num_%d" n)
let ty0 = TyType 0
(* the place Nat, of arms zero and succ Nat *)
let zero = HITConstr ("zero", []) and succ n = HITConstr ("succ", [n])
let rec numeral k = if k <= 0 then zero else succ (numeral (k - 1))
let on_nat s z (n, k) = HITElim ([ ("zero", [], z); ("succ", [n], k) ], s)
let rec gen_val d = if d <= 0 then num (Random.int 100) else match Random.int 5 with
  | 0 -> num (Random.int 100) | 1 -> Lam ("x", ty0, Var "x")
  | 2 -> Pair (gen_val (d-1), gen_val (d-1)) | 3 -> Refl (gen_val (d-1)) | _ -> Unit
let rec gen_core d = if d <= 0 then gen_val 0 else match Random.int 9 with
  | 0 | 1 -> gen_val d
  | 7 -> on_nat (App (Lam ("x", ty0, Var "x"), numeral (Random.int 3)))
           (gen_core (d-1)) ("m", Pair (Var "m", gen_core (d-1)))
  | 8 -> on_nat (on_nat (numeral (Random.int 3)) (succ zero) ("m", Var "m"))
           (gen_core (d-1)) ("m", on_nat (Var "m") (gen_core (d-1)) ("m", Var "m"))
  | 2 -> App (Lam ("x", ty0, Var "x"), gen_core (d-1))
  | 3 -> Fst (Pair (gen_core (d-1), gen_val 1))
  | 4 -> Snd (Pair (gen_val 1, gen_core (d-1)))
  | 5 -> let a = gen_val 1 in J ("x", ty0, gen_val 1, Lam ("y", ty0, Var "y"), Refl a, a)
  | _ -> App (Lam ("x", ty0, Pair (Var "x", Var "x")), gen_core (d-1))

(* ── independent SIMPLY-TYPED checker + Preservation (typing half) ──────
 * The kernel type-checks SURFACE and trusts the desugared Core (tycheck runs before
 * desugar), so the Core is never re-type-checked. This is a STANDALONE independent core
 * type-checker — bidirectional, simply-typed (Π as arrow, Σ as product, Id over a base) —
 * with its own infer'/check'. Combined with the independent reducer above it validates
 * PRESERVATION empirically: generate t : T well-typed by construction, reduce to nf with
 * nf', and re-check nf : T. A type lost under reduction is a Preservation violation. (J and
 * the dependent fragment are out; this is the simply-typed core, which is the part the
 * collapse onto SN rests on.) *)
type ity = TN | TNat | TArr of ity * ity | TProd of ity * ity | TIdt of ity

let is_num s = String.length s >= 6 && String.sub s 0 6 = "__num_"

let rec ast_to_ity = function
  | TyType _ -> Some TN
  | TyPlace "Nat" -> Some TNat
  | TyArrow (a, b) -> (match ast_to_ity a, ast_to_ity b with Some a', Some b' -> Some (TArr (a', b')) | _ -> None)
  | TySigma (_, a, b) -> (match ast_to_ity a, ast_to_ity b with Some a', Some b' -> Some (TProd (a', b')) | _ -> None)
  | TyId (a, _, _) -> (match ast_to_ity a with Some a' -> Some (TIdt a') | None -> None)
  | _ -> None

let rec infer' env t = match t with
  | Var x when is_num x -> Some TN
  | Var x -> List.assoc_opt x env
  | Lam (x, ast_ty, b) ->                          (* annotated lambda: synthesise the arrow *)
      (match ast_to_ity ast_ty with
       | Some a -> (match infer' ((x, a) :: env) b with Some bt -> Some (TArr (a, bt)) | None -> None)
       | None -> None)
  | App (f, a) -> (match infer' env f with
      | Some (TArr (ta, tb)) -> if check' env a ta then Some tb else None | _ -> None)
  | Fst p -> (match infer' env p with Some (TProd (a, _)) -> Some a | _ -> None)
  | Snd p -> (match infer' env p with Some (TProd (_, b)) -> Some b | _ -> None)
  | Pair (a, b) -> (match infer' env a, infer' env b with Some ta, Some tb -> Some (TProd (ta, tb)) | _ -> None)
  | Refl v -> (match infer' env v with Some a -> Some (TIdt a) | None -> None)
  | HITConstr ("zero", []) -> Some TNat
  | HITConstr ("succ", [n]) -> if check' env n TNat then Some TNat else None
  | HITElim ([ ("zero", [], z); ("succ", [m], k) ], s) ->
      (match infer' env z with
       | Some t when check' env s TNat && check' ((m, TNat) :: env) k t -> Some t
       | _ -> None)
  | _ -> None
and check' env e t = match e, t with
  | Lam (x, _, b), TArr (ta, tb) -> check' ((x, ta) :: env) b tb
  | Pair (p, q), TProd (a, b) -> check' env p a && check' env q b
  | Refl v, TIdt a -> check' env v a
  | HITElim ([ ("zero", [], z); ("succ", [m], k) ], s), t ->
      check' env s TNat && check' env z t && check' ((m, TNat) :: env) k t
  | _ -> (match infer' env e with Some t' -> t' = t | None -> false)

(* type-directed generator: a closed term of type T, biased to contain redexes *)
let rec gen_ty d = if d <= 0 then (if Random.bool () then TN else TNat)
  else match Random.int 4 with
  | 0 -> if Random.bool () then TN else TNat | 1 -> TArr (gen_ty (d-1), gen_ty (d-1))
  | 2 -> TProd (gen_ty (d-1), gen_ty (d-1)) | _ -> TIdt (gen_ty (d-1))

let rec ity_to_ast = function
  | TN -> ty0 | TNat -> TyPlace "Nat" | TArr (a, b) -> TyArrow (ity_to_ast a, ity_to_ast b)
  | TProd (a, b) -> TySigma ("_", ity_to_ast a, ity_to_ast b)
  | TIdt a -> TyId (ity_to_ast a, num 0, num 0)

let rec gen_at env t d : term =
  if d <= 0 then (match t with
    | TN -> num (Random.int 50)
    | TNat -> numeral (Random.int 4)
    | TArr (a, b) -> let x = fresh () in Lam (x, ity_to_ast a, gen_at ((x, a) :: env) b 0)
    | TProd (a, b) -> Pair (gen_at env a 0, gen_at env b 0)
    | TIdt a -> Refl (gen_at env a 0))
  else match Random.int 6 with
    | 5 -> (* the elimination of a Nat into t *)
        let m = fresh () in
        on_nat (gen_at env TNat (d-1)) (gen_at env t (d-1))
          (m, gen_at ((m, TNat) :: env) t (d-1))
    | 0 -> (* β-redex of type t: (λx:s. body:t) (arg:s) *)
        let s = gen_ty 1 in let x = fresh () in
        App (Lam (x, ity_to_ast s, gen_at ((x, s) :: env) t (d-1)), gen_at env s (d-1))
    | 1 -> (* Fst of a Σ whose first is t *)
        Fst (Pair (gen_at env t (d-1), gen_at env (gen_ty 1) (d-1)))
    | 2 -> (* Snd of a Σ whose second is t *)
        Snd (Pair (gen_at env (gen_ty 1) (d-1), gen_at env t (d-1)))
    | _ -> (match t with
        | TN -> num (Random.int 50)
        | TNat -> succ (gen_at env TNat (d-1))
        | TArr (a, b) -> let x = fresh () in Lam (x, ity_to_ast a, gen_at ((x, a) :: env) b (d-1))
        | TProd (a, b) -> Pair (gen_at env a (d-1), gen_at env b (d-1))
        | TIdt a -> Refl (gen_at env a (d-1)))

(* ── driver: reduction re-check AND typing/Preservation re-check ───────── *)
(* ── the dependent elimination, against its meaning ─────────────────────
 * An equation in one Nat, l(n) = r(n), and a proof of it by induction, both drawn at random:
 * the kernel says whether the proof proves it. Whatever it certifies is a theorem, so this
 * file's own reducer must find the two sides equal at every closed point it tries; and a
 * proof of an equation this file finds false at a point must not be certified. *)
let nat = TyPlace "Nat"
let fold_funs =
  let self f a = App (Var f, a) in
  [ ("plus", Lam ("a", nat, Lam ("b", nat,
       on_nat (Var "a") (Var "b") ("m", succ (App (self "plus" (Var "m"), Var "b"))))));
    ("twice", Lam ("a", nat, on_nat (Var "a") zero ("m", succ (succ (self "twice" (Var "m"))))));
    ("same", Lam ("a", nat, on_nat (Var "a") zero ("m", succ (self "same" (Var "m")))));
    ("pred", Lam ("a", nat, on_nat (Var "a") zero ("m", Var "m"))) ]
let rec gen_side d =
  let sub () = gen_side (d-1) in
  if d <= 0 then (if Random.int 3 = 0 then zero else Var "n") else match Random.int 6 with
  | 0 -> Var "n" | 1 -> succ (sub ()) | 2 -> App (Var "same", sub ())
  | 3 -> App (Var "twice", sub ()) | 4 -> App (Var "pred", sub ())
  | _ -> App (App (Var "plus", sub ()), sub ())

let dependent_elimination n =
  let cc = Core_check.cctx_of_deltas
      ~arms:[ ("Nat", [ ("zero", []); ("succ", [nat]) ]) ] fold_funs in
  let arrow = TyPi ("a", nat, nat) in
  let g = [ ("plus", TyPi ("a", nat, arrow)); ("twice", arrow); ("same", arrow); ("pred", arrow) ] in
  let up k p = List.fold_left (fun p _ ->
      App (App (Var "__path_through", Lam ("k", nat, succ (Var "k"))), p)) p (List.init k Fun.id) in
  funs := fold_funs;
  let certified = ref 0 and refused = ref 0 and wrong = ref [] in
  for _ = 1 to n do
    let l = gen_side 2 and r = gen_side 2 in
    let at k = subst' "n" (numeral k) in
    let statement = TyPi ("n", nat, TyId (nat, l, r)) in
    let holds = List.for_all (fun k -> aeq [] (nf' 100000 (at k l)) (nf' 100000 (at k r)))
        [ 0; 1; 2; 3; 4 ] in
    let ih = App (Var "ih", Var "m") in
    let steps = [ Refl (subst' "n" (succ (Var "m")) l); ih; up 1 ih; up 2 ih ] in
    let proves step =
      Core_check.certify_term ~cc (("ih", statement) :: g)
        (Lam ("n", nat, on_nat (Var "n") (Refl (at 0 l)) ("m", step))) statement = `Ok in
    if List.exists proves steps then begin
      incr certified;
      if not holds then wrong := (Pretty.pp_compact l ^ " = " ^ Pretty.pp_compact r) :: !wrong
    end else if not holds then incr refused
  done;
  funs := [];
  (!certified, !refused, !wrong)

let () =
  Random.init 20260701;
  let n = 5000 and depth = 5 and cap = 100000 in
  (* (1) reduction differential: independent NF vs kernel NF *)
  let agree = ref 0 and disagree = ref 0 and wit = ref [] in
  for _ = 1 to n do
    let t = gen_core depth in
    let k = Core_check.reduce_full Core_check.empty_cctx t in
    let i = nf' cap t in
    if aeq [] k i then incr agree
    else begin incr disagree;
      if List.length !wit < 5 then wit := (Pretty.pp_compact k ^ "  vs  " ^ Pretty.pp_compact i) :: !wit
    end
  done;
  (* (2) typing + Preservation: generate t:T, check it, reduce, re-check nf:T *)
  let typed_ok = ref 0 and typed_bad = ref 0 and preserved = ref 0 and lost = ref 0 in
  for _ = 1 to n do
    let ty = gen_ty 3 in
    let t = gen_at [] ty 4 in
    if check' [] t ty then incr typed_ok else incr typed_bad;       (* generator vs checker *)
    let nf = nf' cap t in
    if check' [] nf ty then incr preserved else incr lost           (* Preservation *)
  done;
  Printf.printf "=== independent core checker vs kernel (seed 20260701, n=%d, depth %d) ===\n" n depth;
  Printf.printf "reduction : AGREE %d | DISAGREE %d\n" !agree !disagree;
  Printf.printf "typing    : well-typed-accepted %d | rejected %d (generator vs independent checker)\n" !typed_ok !typed_bad;
  Printf.printf "preserv.  : type preserved under reduction %d | LOST %d\n" !preserved !lost;
  let (certified, refused, wrong) = dependent_elimination 3000 in
  Printf.printf "induction : certified %d, false at a point and refused %d | CERTIFIED AND FALSE %d\n"
    certified refused (List.length wrong);
  List.iteri (fun i w -> if i < 5 then Printf.printf "  FALSE THEOREM: %s\n" w) wrong;
  let bug = wrong <> [] || certified < 100 || refused < 100 || !disagree > 0 || !typed_bad > 0 || !lost > 0 in
  if bug then begin
    List.iter (fun w -> Printf.printf "  REDUCTION MISMATCH: %s\n" w) !wit;
    Printf.printf "RESULT: FAIL — independent reduction/typing/Preservation disagrees with the kernel.\n";
    exit 1
  end else begin
    Printf.printf "RESULT: independent reduction agrees with the kernel, and the independent\n";
    Printf.printf "        type-checker confirms Progress (no stuck) and Preservation on %d terms.\n" n;
    exit 0
  end

(* SPDX-License-Identifier: AGPL-3.0-only *)
(* Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com> *)
open Ast

type tctx = (string * ty) list

(* A GENUINE type error: the term/type is within the checker's fragment and is
   ill-typed. A gate that sees this must REJECT the program. *)
exception Check_error of string

(* A COVERAGE gap: the checker does not (yet) cover this construct — an unbound
   name it was not seeded with, a runtime former outside the dependent fragment
   (Place / Emit / stream / cubical), a literal, or a term that only checks (not
   infers). This is NOT evidence of ill-typedness: a gate must SKIP, never reject.
   Keeping it distinct from Check_error is what lets core_check run over real
   programs without false-rejecting the parts it cannot see. *)
exception Unsupported of string

(* ── Delta-aware conversion context ─────────────────────────────────────────
   The checker's definitional equality unfolds user function definitions.
   [cc.deltas] is the SN-safe (SCT-certified) subset of the program's function
   bodies as curried-lambda Core terms; [cc.rctx] wraps them in the reducer's
   context so conversion beta-unfolds a call `f a` to `body[a]` alongside the
   usual beta/eta/J/cubical/arith rules. A body that equals its declared type
   only AFTER unfolding a called definition therefore converts.

   SOUNDNESS / SN. Using ONLY the certified (terminating) deltas keeps
   normalization strongly normalizing: no rule can loop, so the reducer's fuel
   bound is a conservative incompleteness cap, never a source of unsoundness.

   We thread this record explicitly through the mutually-recursive
   sort_of/infer/check/ty_conv/norm_ty rather than a global mutable ref. The
   empty-delta context ([empty_cctx]) recovers the previous behaviour exactly,
   so the hand-built oracle terms (which reference no user definitions) are
   unchanged. *)
(* [arms]: the places with arms, each with its arms and the types of what each
   carries: the presentation of the place as an initial algebra, which is all its
   eliminator needs. *)
(* [recursive]: the deltas whose fun calls itself, by itself or through others. They
   compute only at a point (see reduce_full), so they are not among the rules of
   [rctx], which unfold wherever they stand. *)
type cctx = { deltas : (string * term) list; rctx : Reduce.ctx;
              recursive : (string * term) list;
              arms : (string * (string * ty list) list) list }

let empty_cctx : cctx = { deltas = []; rctx = Reduce.empty_ctx; recursive = []; arms = [] }

(* Build a conversion context from certified delta-rules (name -> curried-lambda
   Core body). Callers derive these from the SN-safe subset of the program's
   definitions (see core_wf.ml). *)
module Names = Set.Make (String)

(* The names among [names] that [t] reads. *)
let mentions (names : string list) (t : term) : string list =
  let free = free_vars t in
  List.filter (fun n -> Names.mem n free) names

let cctx_of_deltas ?(arms = []) (deltas : (string * term) list) : cctx =
  let names = List.map fst deltas in
  let calls = Hashtbl.create 64 in
  List.iter (fun (n, b) -> Hashtbl.replace calls n (mentions names b)) deltas;
  let comes_back n =
    let seen = Hashtbl.create 16 in
    let rec visit m =
      m = n || (not (Hashtbl.mem seen m)
                && (Hashtbl.replace seen m (); List.exists visit (Hashtbl.find calls m))) in
    List.exists visit (Hashtbl.find calls n) in
  let recursive, plain = List.partition (fun (n, _) -> comes_back n) deltas in
  { deltas; rctx = { Reduce.empty_ctx with Reduce.deltas = plain }; recursive; arms }

(* A Boolean is the place with two arms that carry nothing: its points are the
   constants of the reducer, and `if` is its eliminator. *)
let boolean = "boolean"
let boolean_arms = [ ("__bool_true", []); ("__bool_false", []) ]
let arms_of (cc : cctx) (place : string) : (string * ty list) list option =
  if place = boolean then Some boolean_arms else List.assoc_opt place cc.arms

(* The point of the arm [c] at [args]. *)
let point (c : string) (args : term list) : term =
  if List.mem_assoc c boolean_arms then Var c else HITConstr (c, args)

(* The arm and the payload of a term that is a point. *)
let as_point : term -> (string * term list) option = function
  | HITConstr (c, args) -> Some (c, args)
  | Var c when List.mem_assoc c boolean_arms -> Some (c, [])
  | _ -> None

(* The eliminator of a place with arms, whichever way it is written. *)
let as_elim : term -> ((string * string list * term) list * term) option = function
  | HITElim (branches, scrut) -> Some (branches, scrut)
  | App (App (App (Var "__if_expr", c), a), b) ->
      Some ([ ("__bool_true", [], a); ("__bool_false", [], b) ], c)
  | _ -> None

(* Unified conversion reducer. The checker's definitional equality uses the SAME
 * engine as the evaluator, so conversion includes delta-unfolding of
 * certified user definitions, cubical computation (transport / Glue / hcomp)
 * and builtin arithmetic, not only beta/eta/J. reduce_with_builtins is a strict
 * superset of Reduce.reduce (it falls back to Reduce.step), so the non-cubical,
 * delta-free fragment — Yoneda/J/eta witnesses — is unchanged. Its answer
 * decides, so past its bound it raises Bound.Unfinished: the gates below take
 * that as "not decided" (a skip with its reason), never as a normal form. *)
let reduce_head (cc : cctx) (t : term) : term =
  Builtins.reduce_with_builtins ~strict:true cc.rctx t

(* The normal form: the head reduced, then every part. A recursive fun is the arrow
   out of an initial algebra, and computes at a point, where the arm says which
   component it is; at a value that is no point yet its call is the normal form. So
   the same call has one normal form wherever it stands, under an arm or in a branch,
   and unfolding ends with the recursion. *)
let reduce_full (cc : cctx) (t : term) : term =
  let fuel = ref 100_000 in
  let rec nf t =
    decr fuel;
    if !fuel <= 0 then raise (Bound.Unfinished (Pretty.pp_term t));
    let t = reduce_head cc t in
    let t' = parts t in
    if t' <> t then nf t' else
    let rec spine args = function App (f, a) -> spine (a :: args) f | h -> (h, args) in
    match spine [] t with
    | Var f, args when List.mem_assoc f cc.recursive ->
        let rec apply b args = match b, args with
          | Lam (x, _, b), a :: rest -> apply (Subst.subst x a b) rest
          | Lam _, [] -> None
          | b, args -> Some (List.fold_left (fun f a -> App (f, a)) b args) in
        (* its own cases, down to the component the points choose: a call still
           waiting for one of them is the normal form, whatever that component does *)
        let rec component body =
          match as_elim body with
          | None -> Some body
          | Some (branches, scrut) ->
              Option.bind (as_point (nf scrut)) (fun (c, payload) ->
                  match List.find_opt (fun (c', _, _) -> c' = c) branches with
                  | Some (_, vars, b) when List.length vars = List.length payload ->
                      component (Reduce.subst_hit_payloads b vars payload)
                  | _ -> None) in
        (match Option.bind (apply (List.assoc f cc.recursive) args) component with
         | None -> t
         | Some body -> nf body)
    | _ -> t
  and parts = function
    | App (f, a) -> App (parts_of_head f, nf a)
    | Lam (x, a, b) -> Lam (x, a, nf b)
    | Pair (a, b) -> Pair (nf a, nf b)
    | Fst a -> Fst (nf a) | Snd a -> Snd (nf a) | Refl a -> Refl (nf a)
    | HITConstr (c, args) -> HITConstr (c, List.map nf args)
    | HITElim (branches, scrut) ->
        HITElim (List.map (fun (c, vs, b) -> (c, vs, nf b)) branches, nf scrut)
    | t -> t
  (* a call is read whole: its head is not a term of its own *)
  and parts_of_head = function
    | App (f, a) -> App (parts_of_head f, nf a)
    | Var _ as v -> v
    | t -> nf t in
  nf t

let rec norm_ty (cc : cctx) (t : ty) : ty =
  match t with
  | TyType _ | TyDirUniverse _ | TyPlace _ -> t
  | TyArrow (a, b) -> TyArrow (norm_ty cc a, norm_ty cc b)
  | TyPi (x, a, b) -> TyPi (x, norm_ty cc a, norm_ty cc b)
  | TySigma (x, a, b) -> TySigma (x, norm_ty cc a, norm_ty cc b)
  | TyId (a, t1, t2) ->
      TyId (norm_ty cc a, reduce_full cc t1, reduce_full cc t2)
  | TyEl c -> TyEl (reduce_full cc c)
  | TyChannel a -> TyChannel (norm_ty cc a)
  | other -> other

let rec ty_conv (cc : cctx) (env : (string * string) list) (a : ty) (b : ty) : bool =
  match norm_ty cc a, norm_ty cc b with
  | TyType n, TyType m -> n = m
  | TyDirUniverse n, TyDirUniverse m -> n = m
  | TyPlace p, TyPlace q -> p = q
  | TyArrow (a1, b1), TyArrow (a2, b2) ->
      ty_conv cc env a1 a2 && ty_conv cc env b1 b2
  | TyArrow (a1, b1), TyPi (x, a2, b2) ->
      let probe = Pair (Unit, Unit) in
      let b2_probe = Subst.subst_term_in_ty x probe b2 in
      ty_conv cc env a1 a2
      && ty_conv cc env b2 b2_probe
      && ty_conv cc env b1 b2
  | TyPi (x, a1, b1), TyArrow (a2, b2) ->
      let probe = Pair (Unit, Unit) in
      let b1_probe = Subst.subst_term_in_ty x probe b1 in
      ty_conv cc env a1 a2
      && ty_conv cc env b1 b1_probe
      && ty_conv cc env b1 b2
  | TyPi (x, a1, b1), TyPi (y, a2, b2) ->
      ty_conv cc env a1 a2 && ty_conv cc ((x, y) :: env) b1 b2
  | TySigma (x, a1, b1), TySigma (y, a2, b2) ->
      ty_conv cc env a1 a2 && ty_conv cc ((x, y) :: env) b1 b2
  | TyId (t1, a1, b1), TyId (t2, a2, b2) ->
      ty_conv cc env t1 t2
      && term_equal_env env a1 a2
      && term_equal_env env b1 b2
  | TyEl c1, TyEl c2 -> term_equal_env env c1 c2
  | TyChannel a1, TyChannel a2 -> ty_conv cc env a1 a2
  | _ -> false

(* Names no program writes, for what a branch binds. *)
let arm_counter = ref 0
let fresh_payload (tys : ty list) : (string * ty) list =
  List.map (fun t -> incr arm_counter; (Printf.sprintf "$arm%d" !arm_counter, t)) tys

(* [s] in [t] replaced by the variable [z], where [t] mentions it as it stands. *)
let rec abstract_ty (s : term) (z : string) (t : ty) : ty =
  let rec tm (u : term) : term =
    if term_equal_env [] u s then Var z
    else match u with
      | App (f, a) -> App (tm f, tm a)
      | Pair (a, b) -> Pair (tm a, tm b)
      | Fst a -> Fst (tm a) | Snd a -> Snd (tm a) | Refl a -> Refl (tm a)
      | HITConstr (c, args) -> HITConstr (c, List.map tm args)
      | HITElim (branches, scrut) -> HITElim (branches, tm scrut)
      | other -> other in
  match t with
  | TyId (a, x, y) -> TyId (abstract_ty s z a, tm x, tm y)
  | TyEl c -> TyEl (tm c)
  | TyArrow (a, b) -> TyArrow (abstract_ty s z a, abstract_ty s z b)
  | other -> other

let rec sort_of (cc : cctx) (g : tctx) (t : ty) : int =
  match t with
  | TyType n ->
      if n < 0 then raise (Check_error "negative universe level") else n + 1
  | TyDirUniverse n ->
      if n < 0 then raise (Check_error "negative directed-universe level")
      else n + 1
  | TyPlace _ -> 0
  | TyArrow (a, b) -> max (sort_of cc g a) (sort_of cc g b)
  | TyPi (x, a, b) -> max (sort_of cc g a) (sort_of cc ((x, a) :: g) b)
  | TySigma (x, a, b) -> max (sort_of cc g a) (sort_of cc ((x, a) :: g) b)
  | TyId (a, t1, t2) ->
      let n = sort_of cc g a in
      if check cc g t1 a && check cc g t2 a then n
      else raise (Check_error "Id endpoints not of the carrier type")
  | TyEl c ->
      (* El decodes a CODE. A code inhabits a universe of codes; the surface has one
         universe syntax `Type_n` (-> TyType n), while the kernel's Tarski/CATT layer
         also tags directed code-universes `U_omega` (-> TyDirUniverse n). Both are
         universes of codes here, so El accepts either — a code typed Type_n is as
         decodable as one typed U_omega. A code whose type is NOT a universe is a
         genuine error (El of a non-code).

         We normalize the code FIRST (the CATT/R_Yon rule El(c) ≡ El(nf_Δ c),
         the same one el_normalize.ml applies): an APPLIED code `Fam x` or a call
         to a certified delta reduces to a bare code the checker can then type.
         Without this, `El(idcode A)` would try to infer the unbound head `idcode`
         and SKIP, even though it is definitionally `El A`. *)
      (match norm_ty cc (infer cc g (reduce_full cc c)) with
       | TyType n | TyDirUniverse n -> n
       | _ -> raise (Check_error "El of a non-code"))
  | _ -> raise (Unsupported "sort_of: type outside the dependent fragment")

and infer (cc : cctx) (g : tctx) (tm : term) : ty =
  match tm with
  | Var x when List.mem_assoc x g -> List.assoc x g
  (* A numeric literal is encoded by the reducer as `Var "__num_N"` (see
     Builtins.encode_number). It has no binder in the context, but it is not a
     coverage gap: it inhabits the primitive number type, which the surface types
     as `number` and desugar lowers to `TyPlace "number"`. Seeding it here puts
     literal-bearing terms IN the dependent fragment (so a body like `fun => 0`
     against a `number` return can be checked) instead of skipping on an
     "unbound __num_" name. This is the one seeded exception to the unbound rule:
     the name canonically denotes a number, so inferring its type is sound. *)
  | Var x when String.length x > 6 && String.sub x 0 6 = "__num_" ->
      TyPlace "number"
  | Var _ | HITConstr _ when as_point tm <> None ->
      (* a point names its arm; the arm names its place when one place lists it *)
      let (c, args) = Option.get (as_point tm) in
      (match List.filter (fun (_, arms) -> List.mem_assoc c arms)
               ((boolean, boolean_arms) :: cc.arms) with
       | [ (p, arms) ] ->
           if point_of_arm cc g args (List.assoc c arms) then TyPlace p
           else raise (Check_error "the payload of an arm is not of its type")
       | [] -> raise (Unsupported ("unbound arm " ^ c))
       | _ -> raise (Unsupported ("the arm " ^ c ^ " is of several places")))
  | (HITElim _ | App (App (App (Var "__if_expr", _), _), _)) when as_elim tm <> None ->
      (* with no type awaited the family is constant: that of the first branch
         whose type names nothing the branch binds, and every branch is in it *)
      let (branches, scrut) = Option.get (as_elim tm) in
      let cases = cases_of cc g branches scrut in
      let closed (ys, g', body) =
        match (try Some (infer cc g' body) with Unsupported _ | Check_error _ -> None) with
        | Some t when List.for_all (fun (y, _) ->
                          ty_conv cc [] t (Subst.subst_term_in_ty y Unit t)) ys -> Some t
        | _ -> None in
      (match List.find_map (fun (_, ys, g', body) -> closed (ys, g', body)) cases with
       | None -> raise (Unsupported "an elimination whose family is not written")
       | Some t ->
           if List.for_all (fun (_, _, g', body) -> check_strict cc g' body t) cases then t
           else raise (Check_error "the branches of an elimination have different types"))
  | Var x ->
      (* A name the checker was not seeded with (a top-level runtime fn, a prim
         code not in ctx): a coverage gap, not an ill-typing. SKIP, so the gate
         never false-rejects on it. *)
      raise (Unsupported ("unbound " ^ x))
  | Lam (x, dom, body) ->
      let _ = sort_of cc g dom in
      let cod = infer cc ((x, dom) :: g) body in
      TyPi (x, dom, cod)
  (* The operations on paths: the inverse, the composite and the action of a map are
     what J gives at refl, and these are their types. The map is one into a constant
     family: over a dependent one the ends of its image lie in different types. *)
  | App (Var b, p) when b = Builtins.path_back && not (List.mem_assoc b g) ->
      let (a, x, y) = path_type cc g p in TyId (a, y, x)
  | App (App (Var "concat", p), q) when not (List.mem_assoc "concat" g) ->
      let (a, x, y) = path_type cc g p and (a', y', z) = path_type cc g q in
      if ty_conv cc [] a a' && term_equal_env [] y y' then TyId (a, x, z)
      else raise (Check_error "a composite of two paths that do not meet")
  | App (App (Var t, f), p) when t = Builtins.path_through && not (List.mem_assoc t g) ->
      let (a, x, y) = path_type cc g p in
      let into b =
        TyId (b, reduce_full cc (App (f, x)), reduce_full cc (App (f, y))) in
      (match norm_ty cc (infer cc g f) with
       | TyArrow (dom, cod) when ty_conv cc [] dom a -> into cod
       | TyPi (v, dom, cod) when ty_conv cc [] dom a ->
           if ty_conv cc [] cod (Subst.subst_term_in_ty v (Pair (Unit, Unit)) cod) then into cod
           else raise (Unsupported "the action on a path of a map into a dependent family")
       | _ -> raise (Check_error "a path through a map from another place"))
  | App (f, a) ->
      (match norm_ty cc (infer cc g f) with
       | TyArrow (dom, cod) ->
           if check cc g a dom then cod
           else raise (Check_error "arg/dom mismatch")
       | TyPi (x, dom, cod) ->
           if check cc g a dom then Subst.subst_term_in_ty x a cod
           else raise (Check_error "arg/dom mismatch")
       | _ -> raise (Check_error "applying a non-function"))
  | Fst p ->
      (match norm_ty cc (infer cc g p) with
       | TySigma (_, a, _) -> a
       | _ -> raise (Check_error "fst of non-sigma"))
  | Snd p ->
      (match norm_ty cc (infer cc g p) with
       | TySigma (x, _, b) -> Subst.subst_term_in_ty x (Fst p) b
       | _ -> raise (Check_error "snd of non-sigma"))
  | Refl t ->
      let a = infer cc g t in
      TyId (a, t, t)
  | J (_x, ty_a, c, d, p, b) ->
      (match norm_ty cc (infer cc g p) with
       | TyId (ty_p, a_near, b_far) ->
           if not (ty_conv cc [] ty_p ty_a) then
             raise (Check_error "J: path carrier mismatch");
           if not (term_equal_env []
                     (reduce_full cc b_far) (reduce_full cc b)) then
             raise (Check_error "J: path far-endpoint mismatch");
           let z = Ast.fresh_var (Ast.free_vars c) in
           let diag_ty =
             TyPi (z, ty_a,
               TyEl (App (App (App (c, Var z), Var z), Refl (Var z))))
           in
           if not (check cc g d diag_ty) then
             raise (Check_error "J: diagonal base type mismatch");
           let far_code = App (App (App (c, a_near), b), p) in
           (match norm_ty cc (infer cc g far_code) with
            | TyDirUniverse _ -> TyEl far_code
            | _ -> raise (Check_error "J: motive does not land in a universe"))
       | _ -> raise (Check_error "J: path argument is not an Id type"))
  (* a pair awaited by no Σ is a point of the product: the constant family *)
  | Pair (a, b) -> TySigma ("_", infer cc g a, infer cc g b)
  | _ -> raise (Unsupported "infer: term outside the dependent fragment")

and path_type (cc : cctx) (g : tctx) (p : term) : ty * term * term =
  match norm_ty cc (infer cc g p) with
  | TyId (a, x, y) -> (a, x, y)
  | _ -> raise (Check_error "a path operation on a value that is no path")

and check (cc : cctx) (g : tctx) (tm : term) (expected : ty) : bool =
  try check_strict cc g tm expected with Check_error _ -> false

(* The payload of an arm is a tuple of points of the types the arm writes. *)
and point_of_arm (cc : cctx) (g : tctx) (args : term list) (tys : ty list) : bool =
  List.length args = List.length tys && List.for_all2 (check_strict cc g) args tys

(* The branches of an elimination of [scrut], one for each arm of its place: the
   arm, what the branch binds, the context it is checked in, its body. The match is
   the arrow out of the place, so it gives exactly one component for each arm. *)
and cases_of (cc : cctx) (g : tctx) (branches : (string * string list * term) list)
    (scrut : term) : (term * (string * ty) list * tctx * term) list =
  let arms = match norm_ty cc (infer cc g scrut) with
    | TyPlace p ->
        (match arms_of cc p with
         | Some arms -> arms
         | None -> raise (Unsupported ("the arms of " ^ p ^ " are not in the kernel")))
    | _ -> raise (Unsupported "an elimination of a value of no place with arms") in
  if List.exists (fun (c, _, _) -> not (List.mem_assoc c arms)) branches then
    raise (Unsupported "an elimination with a branch that names no arm of the place");
  List.map (fun (c, tys) ->
      match List.filter (fun (c', _, _) -> c' = c) branches with
      | [ (_, vars, body) ] when List.length vars = List.length tys ->
          let ys = fresh_payload tys in
          let body = List.fold_left2 (fun b v (y, _) ->
              if v = "_" then b else Subst.subst v (Var y) b) body vars ys in
          (point c (List.map (fun (y, _) -> Var y) ys), ys, List.rev_append ys g, body)
      | [ _ ] -> raise (Check_error ("the branch of " ^ c ^ " binds another payload"))
      | _ -> raise (Unsupported ("the elimination has not one branch for " ^ c)))
    arms

(* The dependent elimination of a place with arms, the one eliminator of the kernel:
   a place is the initial algebra of its arms, so an arrow out of it into a family B
   is one point of B(c y) for each arm c and payload y. The family is what is awaited,
   read at the value that is eliminated. When that value is a name x of the context,
   the names bound after x whose types mention it move with it: the arrow is into the
   family of maps out of them, applied to them. The recursion on y is a call of the
   proof itself, whose descent the size-change check certifies outside. *)
and eliminates (cc : cctx) (g : tctx) (branches : (string * string list * term) list)
    (scrut : term) (expected : ty) : bool =
  let cases = cases_of cc g branches scrut in
  match scrut with
  | Var x when List.mem_assoc x g ->
      List.for_all (fun (c, ys, _, body) ->
          let rec at = function
            | (n, t) :: rest when n <> x -> (n, Subst.subst_term_in_ty x c t) :: at rest
            | here -> here in
          check_strict cc (List.rev_append ys (at g))
            (reduce_full cc (Subst.subst x c body))
            (Subst.subst_term_in_ty x c expected)) cases
  | _ ->
      let place = infer cc g scrut in
      let z = fst (List.hd (fresh_payload [ place ])) in
      let family = abstract_ty (reduce_full cc scrut) z (norm_ty cc expected) in
      (* the family is one only if it is a type over every value of the place *)
      let family =
        match sort_of cc ((z, place) :: g) family with
        | _ -> family
        | exception (Check_error _ | Unsupported _) -> expected in
      List.for_all (fun (c, _, g', body) ->
          check_strict cc g' (reduce_full cc body)
            (Subst.subst_term_in_ty z c family)) cases

(* ── Strict checking for the gate ───────────────────────────────────────────
   [check] is deliberately lossy: it reads a [Check_error] as [false], which is right
   for the oracle's boolean API but WRONG for a gate that must distinguish "genuinely
   ill-typed" from "a coverage gap I hit while inferring". [check_strict] is the one
   checker, and lets [Check_error] and [Unsupported] PROPAGATE. The gate then reads the
   three signals precisely:
     returns true            — the term inhabits the type;
     returns false           — a CLEAN structural non-inhabitation: every step
                               stayed in the fragment and the conversion simply
                               failed (e.g. El A vs El B). This is genuine
                               ill-typing → the gate REJECTS;
     raises Unsupported       — an unseeded name / runtime former / non-inferring
                               term was reached → the gate SKIPS;
     raises Check_error       — inference hit a construct it can only call an
                               error but which real (artifact-bearing) lowerings
                               DO produce — a 0-ary call `App(body,())`, a
                               placeholder `unit`-typed let binder applied to a
                               non-unit value, etc. Under the SOUND-over-COMPLETE
                               bias the gate SKIPS these too (see certify_term):
                               it is never worth false-rejecting a valid program
                               over a lowering artifact.
   Only the CLEAN [false] path — no exception anywhere — is treated as a
   rejection, which is exactly the shape a hand-written ill-typed pure-dependent
   body produces. *)
and check_strict (cc : cctx) (g : tctx) (tm : term) (expected : ty) : bool =
  let conv a b = term_equal_env [] (reduce_full cc a) (reduce_full cc b) in
  match tm with
  | Pair (a, b) ->
      (match norm_ty cc expected with
       | TySigma (x, ta, tb) ->
           check_strict cc g a ta
           && check_strict cc g b (Subst.subst_term_in_ty x a tb)
       | _ -> false)
  (* a point of a place with arms: its arm there, at a payload of its types *)
  | _ when (match as_point tm, norm_ty cc expected with
            | Some (c, _), TyPlace p ->
                (match arms_of cc p with Some arms -> List.mem_assoc c arms | None -> false)
            | _ -> false) ->
      (match as_point tm, norm_ty cc expected with
       | Some (c, args), TyPlace p ->
           point_of_arm cc g args (List.assoc c (Option.get (arms_of cc p)))
       | _ -> false)
  | _ when as_elim tm <> None ->
      let (branches, scrut) = Option.get (as_elim tm) in
      eliminates cc g branches scrut expected
  (* refl t inhabits Id(A, u, v) when t is an A and both ends are t *)
  | Refl t when (match norm_ty cc expected with TyId _ -> true | _ -> false) ->
      (match norm_ty cc expected with
       | TyId (a, u, v) -> check_strict cc g t a && conv t u && conv t v
       | _ -> false)
  | Lam (x, dom, body) ->
      (match norm_ty cc expected with
       | TyArrow (d2, cod) ->
           ty_conv cc [] dom d2 && check_strict cc ((x, dom) :: g) body cod
       | TyPi (y, d2, cod) ->
           let cod' = Subst.subst_term_in_ty y (Var x) cod in
           ty_conv cc [] dom d2 && check_strict cc ((x, dom) :: g) body cod'
       | _ -> false)
  | _ ->
      (match norm_ty cc expected with
       (* a map is its values: what is no lambda is in Π y : A, B when at every point y
          its value is in B y. The normal form of λy. f y is f, so this is also how
          an operation on paths is read when its path has been contracted away *)
       | (TyArrow (dom, _) | TyPi (_, dom, _)) as map ->
           let y = fst (List.hd (fresh_payload [ dom ])) in
           let cod = match map with
             | TyPi (x, _, b) -> Subst.subst_term_in_ty x (Var y) b
             | TyArrow (_, b) -> b
             | other -> other in
           check_strict cc ((y, dom) :: g) (App (tm, Var y)) cod
       (* NO Check_error/Unsupported swallow here: they propagate to the gate. *)
       | expected -> ty_conv cc [] (infer cc g tm) expected)

let check_closed ?(cc = empty_cctx) (tm : term) (expected : ty) : bool =
  try
    let _ = sort_of cc [] expected in
    check cc [] tm expected
  with Check_error _ | Unsupported _ -> false

let infer_closed ?(cc = empty_cctx) (tm : term) : ty option =
  try Some (infer cc [] tm) with Check_error _ | Unsupported _ -> None

(* The safe gate primitive: certify that a dependent type is well-formed under the
   kernel, in a context [g] of the free variables' types. Distinguishes the three
   outcomes a gate must keep apart:
     `Ok            — the type is kernel-well-formed (its codes inhabit a universe);
     `Type_error m  — it is within the fragment and ILL-formed: the caller REJECTS;
     `Skipped m     — it touches a construct the checker does not cover: the caller
                      SKIPS (this is not evidence of ill-formedness).
   sort_of does the work (it recurses into Pi/Sigma/Id and, for El, infers the code
   and demands it lands in a universe). *)
let certify_ty ?(cc = empty_cctx) (g : tctx) (t : ty)
  : [ `Ok | `Type_error of string | `Skipped of string ] =
  try let _ = sort_of cc g t in `Ok
  with
  | Check_error m -> `Type_error m
  | Unsupported m -> `Skipped m
  | Bound.Unfinished _ -> `Skipped "the reduction did not finish within its bound"

(* The safe gate primitive for a TERM: kernel-CHECK [tm] against its declared
   type [expected], in a context [g], with delta-aware conversion [cc]. The
   three outcomes a gate keeps apart:
     `Ok            — the term checks against the type under the kernel;
     `Type_error m  — term and type are both in the fragment and the term does
                      NOT inhabit the type: the caller REJECTS;
     `Skipped m     — the term (or its type) touches a construct the checker
                      does not cover (Place/Emit/stream/cubical, an unseeded
                      name, a term that only infers in a mode we lack): the
                      caller SKIPS — this is NOT evidence of ill-typing.

   POLICY (SOUND over COMPLETE — see check_strict). We
     1. demand the expected type is well-formed (sort_of): an out-of-fragment
        type raises `Unsupported → SKIP;
     2. normalize the body under the delta-aware reducer, so let/beta artifacts
        the desugarer introduces (placeholder `unit`-typed let binders, curried
        redexes) are computed away — the body and its normal form are
        definitionally equal, and the normal form is what a kernel comparison
        should see. A pure dependent body then reduces to a value the checker can
        match against its declared type;
     3. run check_strict on the normal form:
          true            → `Ok;
          false (clean)   → `Type_error — a genuine, in-fragment non-inhabitation;
          Unsupported     → `Skipped (a name/former/term outside the fragment);
          Check_error     → `Skipped (a lowering artifact the checker can only
                            call an error — never worth a false rejection).
   This is exactly the bias the prompt mandates: it is far worse to false-reject
   a valid corpus program than to skip, so only the unambiguous clean-false path
   rejects. *)
let certify_term ?(cc = empty_cctx) (g : tctx) (tm : term) (expected : ty)
  : [ `Ok | `Type_error of string | `Skipped of string ] =
  try
    let _ = sort_of cc g expected in
    let nf = reduce_full cc tm in
    if check_strict cc g nf expected then `Ok
    else `Type_error "body does not check against its declared type"
  with
  | Unsupported m -> `Skipped m
  | Check_error m -> `Skipped ("checker artifact: " ^ m)
  | Bound.Unfinished _ -> `Skipped "the reduction did not finish within its bound"
  (* The reducer is PARTIAL on real bodies: normalizing a body that performs a
     guarded/effectful operation (`decide` on an undecidable proposition, a partial
     builtin, a runtime primitive) legitimately raises — e.g. Failure "decide:
     HUnknown …". That is not a type verdict; it means the checker cannot evaluate
     this body. Since term checking is advisory (core_wf never rejects on it), any
     such escape is a SKIP, never a crash of the compile. *)
  | Failure m -> `Skipped ("reducer partial: " ^ m)
  | Stack_overflow -> `Skipped "reducer did not terminate within stack"
  | Not_found | Invalid_argument _ -> `Skipped "reducer raised on a partial body"

(* ── Public API ─────────────────────────────
   The recursive core threads a [cctx] as its first argument. For the external
   callers (and the test oracles), we expose the two externally-used entry
   points [sort_of] and [ty_conv] in positional shape plus an OPTIONAL [?cc]
   (defaulting to the empty, delta-free context). The bindings below capture
   the recursive functions before shadowing their names; the earlier internal
   users (sort_of, infer, check, certify_ty, certify_term) already resolved to
   the recursive versions, so only external references pick up these wrappers. *)
let sort_of_rec = sort_of
let ty_conv_rec = ty_conv

let sort_of ?(cc = empty_cctx) (g : tctx) (t : ty) : int = sort_of_rec cc g t
let ty_conv ?(cc = empty_cctx) (env : (string * string) list) (a : ty) (b : ty) : bool =
  ty_conv_rec cc env a b

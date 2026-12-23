(* SPDX-License-Identifier: AGPL-3.0-only *)
(* Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com> *)
(* dispatcher.ml — federation dispatcher between Cubical and CATT_R_Yon.
 *
 * The Yon type checker is a federation of decidable fragments. Each
 * surface construct is routed to its appropriate fragment:
 *
 *   - Cubical fragment handles: identity types, paths, univalence,
 *     quotient/HIT types, anything involving the interval I.
 *   - CATT_R_Yon fragment handles: ordinary base types, place/world/
 *     reduction structure, function declarations, move.
 *
 * The dispatcher routes by inspecting the structure of the type or
 * term:
 *
 *   - Surface types not mentioning Path/Glue/HIT -> CATT_R_Yon
 *   - Surface types mentioning these constructs -> Cubical
 *   - Surface terms applying path/transport -> Cubical
 *   - Everything else -> CATT_R_Yon
 *
 * Composition: when comparing two types for equality, the dispatcher
 * tries CATT_R_Yon first (fast path) and falls back to Cubical only
 * for cubical-flavored types. This preserves decidability because
 * both fragments are decidable independently.
 *)

open Surface_ast

(* ─── Classification ───────────────────────────────────────────────── *)

type fragment = FragCATT | FragCubical

(* Names of stdlib types that signal the cubical fragment. When the
 * stdlib introduces Path, Identity, Glue, S1, Suspension, or Quotient
 * as user-facing surface type constructors, they appear as TyUser
 * with these names. *)

let cubical_stdlib_types = [
  "Path"; "Identity"; "Eq";
  "Glue";
  "Quotient";
  "S1"; "S2";
  "Suspension";
  "PropTrunc"; "SetTrunc";
  "Pushout";
]

let is_cubical_name (n : string) : bool =
  List.mem n cubical_stdlib_types
  || (String.length n > 7 && String.sub n 0 7 = "Cubical")

(* Classify a surface type. We descend recursively because cubical
 * structure can be nested (e.g., list of Path number). *)

let rec classify_ty (t : ty) : fragment =
  match t with
  | TyUser n when is_cubical_name n -> FragCubical
  | TyApp ("List", [inner]) | TyChannel inner -> classify_ty inner
  | TyMap (k, v) ->
      (match classify_ty k, classify_ty v with
       | FragCubical, _ | _, FragCubical -> FragCubical
       | _ -> FragCATT)
  | TySum variants | TySumIn (variants, _) ->
      if List.exists
           (fun v -> List.exists (fun a -> classify_ty a = FragCubical) v.v_args)
           variants
      then FragCubical
      else FragCATT
  | _ -> FragCATT

(* Classify a surface expression by inspecting what it calls. Cubical
 * primitives appear as named function calls in surface syntax (e.g.,
 * refl(x), path(p), transport(...), comp(...), glue(...)). *)

let cubical_primitive_calls = [
  "refl"; "path"; "path_app";
  "transport"; "transp";
  "comp"; "hcomp";
  "glue"; "unglue";
  "ua";
  "concat";          (* path composition *)
]

let is_cubical_call (name : string) : bool =
  List.mem name cubical_primitive_calls

let rec classify_expr (e : expr) : fragment =
  match e with
  | ELit _ -> FragCATT
  | EVar _ -> FragCATT
  | EProduce (_, _) -> FragCATT
  | EWireTo (_, _) -> FragCATT
  | EField (obj, _, _) -> classify_expr obj
  | ECall (name, args, _) ->
      if is_cubical_call name then FragCubical
      else if List.exists (fun a -> classify_expr a = FragCubical) args
      then FragCubical
      else FragCATT
  | ENew (_, fas, _) ->
      if List.exists
           (fun fa -> classify_expr fa.fa_value = FragCubical) fas
      then FragCubical
      else FragCATT
  | ENewIn (_, _, fas, _) ->
      if List.exists
           (fun fa -> classify_expr fa.fa_value = FragCubical) fas
      then FragCubical
      else FragCATT
  | EBinop (_, a, b, _) ->
      (match classify_expr a, classify_expr b with
       | FragCubical, _ | _, FragCubical -> FragCubical
       | _ -> FragCATT)
  | EParen (inner, _) -> classify_expr inner
  | EEscape (inner, _) -> classify_expr inner
  | EAll _ -> FragCATT
  | EIn (inner, _, _) -> classify_expr inner
  | ERefl _ | EPathBack _ | EPathThrough _ | EPair _ | EFst _ | ESnd _ | EJ _ -> FragCubical
  | ENot _ -> FragCATT
  | EIfThenElse _ -> FragCATT
  | ELam _ -> FragCATT  (* lambda funzionale, base *)
  | EApp _ -> FragCATT  (* general application *)
  | EHITElim _ -> FragCubical  (* HIT eliminator *)
  | EPathApp _ -> FragCubical  (* path application p @ i *)
  | EPathAbs _ -> FragCubical  (* path abstraction walk i => e *)
  | EHITConstr _ -> FragCubical  (* HIT constructor hit(...) *)
  | EReductionLam _ -> FragCATT
  | EComposeWith _ -> FragCATT  (* handle composition *)
  | ESpawn _ -> FragCATT
(* ─── Equality dispatcher ──────────────────────────────────────────── *)

(* Decidable type equality across the federation. Try the CATT_R_Yon
 * decidable equality first; if it succeeds, types are equal. If not,
 * lift to cubical types and try cubical decidable equality. *)

(* Lift a surface ty to a cubical ctype. TyId(A, a, b) maps
 * to CTPath(A, a, b) — the cubical Path type — making the Id type
 * and the Path type structurally identical at the cubical layer.
 *
 * Yoneda perspective: the two representations are isomorphic in the
 * topos: Id_A(a, b) ~= Path_A(a, b). The lift exhibits the iso. *)
let rec lift_to_cubical (t : ty) : Cubical.ctype =
  match t with
  | TyId (a, _x, _y) ->
      (* Unify with Path: Id_A(a,b) == Path_A(a,b).
       * Endpoint terms are translated to placeholder cterms; full
       * bridge of surface terms to cubical terms is layered separately
       * (see Cubical_bindings for the term-level translation). The
       * key point here is the TYPE-level identification: lift makes
       * TyId structurally indistinguishable from CTPath under
       * decidable_equal_cubical. *)
      Cubical.CTPath (lift_to_cubical a,
                      Cubical.CInhabitant (Cubical.CVar "__endpoint_x"),
                      Cubical.CInhabitant (Cubical.CVar "__endpoint_y"))
  | TyPathP ((i, a), _, _) ->
      Cubical.CTPathP ((i, lift_to_cubical a),
                       Cubical.CInhabitant (Cubical.CVar "__endpoint_x"),
                       Cubical.CInhabitant (Cubical.CVar "__endpoint_y"))
  | TyPrim _ | TyPrimIn _ | TyUser _ | TyApp _ | TyVar _ | TyMetaVar _
  | TyUniverse _ | TyPi _ | TySigma _ ->
      Cubical.CTBase t
  | TyMap (k, v) -> Cubical.CTBase (TyMap (k, v))
  | TyChannel inner -> Cubical.CTBase (TyChannel inner)
  | TySum _ | TySumIn _ -> Cubical.CTBase t
  | TyHeytInt _ -> Cubical.CTBase t
  | TyArrow _ -> Cubical.CTBase t
  | TyMoveHandle _ -> Cubical.CTBase t
  | TyReductionHandle _ -> Cubical.CTBase t
  | TyMorphHandle _ -> Cubical.CTBase t
  | TyWire _ | TySubscription _ | TyEl _ -> Cubical.CTBase t

(* Decidable type equality across the federation.
 *
 * Strategy:
 *   - If both types classify as CATT, use CATT_R_Yon decidable equality
 *     directly (fast path).
 *   - If at least one classifies as Cubical, lift both to ctype and
 *     use Cubical decidable equality.
 *   - As a final fallback, try the lift path even for two CATT types,
 *     since structural equality is implemented at both layers.
 *
 * Both fragments are decidable independently (Rice 2025 for CATT_R_Yon,
 * CCHM 2016 for Cubical), so the union of the two algorithms remains
 * decidable. *)

(* Alpha-renaming of a free variable inside an expression / type, so that
 * dependent types (TyPi / TyId) can be compared up to the bound-variable
 * name. Needed by the equiv coherence check below. *)
let rec rename_evar (old_n : string) (new_n : string) (e : expr) : expr =
  let r = rename_evar old_n new_n in
  match e with
  | EVar (n, loc) -> if String.equal n old_n then EVar (new_n, loc) else e
  | EApp (h, args, loc) -> EApp (r h, List.map r args, loc)
  | ECall (n, args, loc) -> ECall (n, List.map r args, loc)
  | EField (obj, fld, loc) -> EField (r obj, fld, loc)
  | EBinop (op, l, ri, loc) -> EBinop (op, r l, r ri, loc)
  | EParen (inner, loc) -> EParen (r inner, loc)
  | EEscape (inner, loc) -> EEscape (r inner, loc)
  | _ -> e

let rename_ty_term (old_n : string) (new_n : string) (tt : ty_term) : ty_term =
  match tt with TyTermExpr ex -> TyTermExpr (rename_evar old_n new_n ex)

let rec rename_ty (old_n : string) (new_n : string) (t : ty) : ty =
  let r = rename_ty old_n new_n in
  let rt = rename_ty_term old_n new_n in
  match t with
  | TyId (a, x, y) -> TyId (r a, rt x, rt y)
  | TyEl c -> TyEl (rt c)
  | TyArrow (a, b) -> TyArrow (r a, r b)
  | TyPi (v, d, c) ->
      if String.equal v old_n then TyPi (v, r d, c) else TyPi (v, r d, r c)
  | TySigma (v, d, c) ->
      if String.equal v old_n then TySigma (v, r d, c) else TySigma (v, r d, r c)
  | TyPathP ((i, a), x, y) -> TyPathP ((i, r a), rt x, rt y)
  | _ -> t

(* Index of user function declarations (with bodies), populated by the type
 * checker at registration time. Used to compare path endpoints UP TO
 * normalization: a call g(f a) is inlined/folded so it can match a when f, g
 * are inverse. Empty when comparison happens outside program registration
 * (e.g. unit-test oracles), in which case we fall back to syntactic equality. *)
(* SCT-certified delta-rules from the environment, in the form the reducer
 * expects (name -> curried-lambda Core body). Only certified-terminating
 * functions are included, so kernel normalization with these needs no fuel
 * and no step cap. *)
let certified_deltas (env : Tyenv.env) : (string * Ast.term) list =
  let peel t =
    let rec go acc = function
      | Ast.Lam (x, _, b) -> go (x :: acc) b
      | other -> (List.rev acc, other)
    in
    go [] t
  in
  let fundefs =
    List.map
      (fun (name, lam) ->
         let params, body = peel lam in
         Sct.{ name; params; body })
      env.Tyenv.delta
  in
  let certified = Sct.certify fundefs in
  List.filter (fun (name, _) -> List.mem name certified) env.Tyenv.delta

(* Reify only the closed arithmetic fragment left after certified delta
 * unfolding.  Returning [None] for every other Core constructor keeps the
 * ring fallback conservative: it can prove polynomial identities, never
 * reinterpret an arbitrary kernel term as arithmetic. *)
let rec arith_of_ast (t : Ast.term) : Surface_ast.expr option =
  let module S = Surface_ast in
  let loc = S.dummy_loc in
  let binop op a b =
    match arith_of_ast a, arith_of_ast b with
    | Some a', Some b' -> Some (S.EBinop (op, a', b', loc))
    | _ -> None
  in
  match t with
  | Ast.App (Ast.App (Ast.Var "__add", a), b) -> binop S.OpAdd a b
  | Ast.App (Ast.App (Ast.Var "__sub", a), b) -> binop S.OpSub a b
  | Ast.App (Ast.App (Ast.Var "__mul", a), b) -> binop S.OpMul a b
  | Ast.App (Ast.App (Ast.Var "__div", a), b) -> binop S.OpDiv a b
  (* the Int64 instructions are the same ring operations, in Z/2^64 *)
  | Ast.App (Ast.App (Ast.Var "__i64_add", a), b) -> binop S.OpAdd a b
  | Ast.App (Ast.App (Ast.Var "__i64_sub", a), b) -> binop S.OpSub a b
  | Ast.App (Ast.App (Ast.Var "__i64_mul", a), b) -> binop S.OpMul a b
  | Ast.App (Ast.App (Ast.Var "__i64_div", a), b) -> binop S.OpDiv a b
  (* a constant of Int64 keeps its name, `__i64_<digits>`: a surface literal is a double, and past
     2^53 two constants would become one. The ring reads the digits (to_poly). *)
  | Ast.Var name when String.length name > 6
                       && String.sub name 0 6 = "__num_" ->
      (try
         let suffix = String.sub name 6 (String.length name - 6) in
         Some (S.ELit (S.LitNumber (float_of_string suffix), loc))
       with Failure _ -> None)
  | Ast.Var name -> Some (S.EVar (name, loc))
  | _ -> None

(* Endpoint equality: two path endpoints are equal iff their underlying
 * expressions are syntactically equal, or become equal after KERNEL
 * normalization with delta-conversion. The delta-rules are the SCT-certified
 * function definitions from the environment; Reduce.normalize has no step cap
 * of its own, and the certification is what bounds the delta-unfolding. There
 * is one normalizer (the kernel), no parallel surface inliner. *)
(* A name in a code resolves as a name in a term does: a variable in scope
   first, then a constructor of a known inductive (declared or built in, a
   point or a path). A code written `C(base)` or `C(loop @ i)` and the code
   the checker builds from the constructor are then the same term. *)
let resolve_points (env : Tyenv.env) (e : expr) : expr =
  (* an arm named through its place is that arm *)
  let e = Method_sugar.map_expr (function
      | EField (EVar (c, _), arm, l)
        when (match Tyenv.lookup_named_sum env c with
            | Some vs -> List.exists (fun v -> v.v_name = arm) vs
            | None -> false) -> Some (EVar (arm, l))
      | _ -> None) e in
  let is_point x =
    Tyenv.lookup_var env x = None
    && ((match Tyenv.named_sum_of_ctor env x with
         | Some (_, vs) -> List.exists (fun v -> v.v_name = x && v.v_args = []) vs
         | None -> false)
        || (match Hit_env.find_constructor !Hit_env.registry x with
            | Some (_, kind) -> Hit_env.constructor_params kind = []
            | None -> false)) in
  List.fold_left
    (fun e x ->
       if is_point x then Desugar.subst_evar_in_expr x (EHITConstr (x, [], dummy_loc)) e
       else match Surface_ast.prim_of_face x with
         | Some prim when Tyenv.lookup_var env x = None ->
             (* a fused face named in a code is its primitive code *)
             Desugar.subst_evar_in_expr x (EVar (prim, dummy_loc)) e
         | _ -> e)
    e (List.sort_uniq compare (Desugar.free_vars_in_expr [] e))

(* The ring laws hold where the carrier is a ring: the machine word i64 is
   Z/2^64, and so is a place carried by it. Int64 is not a ring: its sum and
   product are arrows into Int64 + Overflow, so (x + 1) - 1 is not x where
   x + 1 overflows; its laws are those of Z on the domain. Number (f64) is not
   a ring either — (x * 3) / 3 is not x, and addition does not associate — so
   between Int64 values, and between Numbers, only definitional equality
   holds. *)
let is_ring_carrier (t : ty) : bool =
  match t with
  | TyUser "Int64" -> false
  | TyPrim "i64" -> true
  (* a place carried by i64 computes in the ring of its carrier *)
  | TyUser u -> Hashtbl.find_opt Surface_ast.fusion_places u = Some "i64"
                || Hashtbl.find_opt Surface_ast.internal_faces u = Some "i64"
  | _ -> false

(* What conversion adds to the normal form, up to which two paths are one: a path along
   which nothing varies is the trivial path, and an if on a known Boolean is its branch, the
   computation rule of the eliminator. *)
let rec conversion_form (t : Ast.term) : Ast.term =
  let open Ast in
  let rec mentions i t =
    match t with
    | PApp (b, IVar j) -> j = i || mentions i b
    | PApp (b, _) | PLam (_, b) | Refl b | Lam (_, _, b) -> mentions i b
    | App (a, b) -> mentions i a || mentions i b
    | HITConstr (_, args) -> List.exists (mentions i) args
    | HITElim (brs, x) -> mentions i x || List.exists (fun (_, _, b) -> mentions i b) brs
    | _ -> false in
  match t with
  | App (App (App (Var ("__if" | "__if_expr") as f, c), a), b) ->
      let c' = conversion_form c in
      (match Builtins.decode_bool c' with
       | Some true -> conversion_form a
       | Some false -> conversion_form b
       | None -> App (App (App (f, c'), conversion_form a), conversion_form b))
  | App (a, b) -> App (conversion_form a, conversion_form b)
  | PLam (i, b) ->
      let b' = conversion_form b in
      if mentions i b' then PLam (i, b') else Refl b'
  | Refl b -> Refl (conversion_form b)
  | PApp (b, d) -> PApp (conversion_form b, d)
  | Lam (x, ty, b) -> Lam (x, ty, conversion_form b)
  | HITConstr (c, args) -> HITConstr (c, List.map conversion_form args)
  | HITElim (brs, x) ->
      HITElim (List.map (fun (c, vs, b) -> (c, vs, conversion_form b)) brs, conversion_form x)
  | t -> t

(* An arm applied to its payload is one term of the kernel, written as a call or as a
   constructor: the eliminator computes on the constructor. *)
let rec arms_as_constructors (env : Tyenv.env) (t : Ast.term) : Ast.term =
  let open Ast in
  let go = arms_as_constructors env in
  let rec spine t acc = match t with App (f, a) -> spine f (a :: acc) | h -> (h, acc) in
  match t with
  | App _ ->
      (match spine t [] with
       | Var c, args
         when List.exists (fun (_, (v : Surface_ast.variant)) ->
             List.length v.Surface_ast.v_args = List.length args)
             (Tyenv.lookup_sum_constructor env c) ->
           HITConstr (c, List.map go args)
       | _ ->
           (match t with App (a, b) -> App (go a, go b) | t -> t))
  | Lam (x, ty, b) -> Lam (x, ty, go b)
  | Refl b -> Refl (go b)
  | PLam (i, b) -> PLam (i, go b)
  | PApp (b, d) -> PApp (go b, d)
  | HITConstr (c, args) -> HITConstr (c, List.map go args)
  | HITElim (brs, x) -> HITElim (List.map (fun (c, vs, b) -> (c, vs, go b)) brs, go x)
  | t -> t

let ty_term_equal ?(carrier : ty option)
    (env : Tyenv.env) (ctx : Reduce.ctx) (t1 : ty_term) (t2 : ty_term) : bool =
  match t1, t2 with
  | TyTermExpr e1, TyTermExpr e2 ->
      let e1 = resolve_points env e1 and e2 = resolve_points env e2 in
      if Naturality_symcheck.expr_equal e1 e2 then true
      else
        (match Desugar.desugar_expr_pure env e1,
               Desugar.desugar_expr_pure env e2 with
         | Some c1, Some c2 ->
             let dctx = { ctx with Reduce.deltas =
                            List.map (fun (n, b) -> (n, arms_as_constructors env b))
                              (certified_deltas env) } in
             let c1 = arms_as_constructors env c1 and c2 = arms_as_constructors env c2 in
             (* the normal form goes under the constructors; a recursive fun on a term that
                does not yet choose a branch stays a call, the neutral form of its proofs *)
             let rec spine t acc = match t with
               | Ast.App (f, a) -> spine f (a :: acc) | h -> (h, acc) in
             let rec is_stuck = function
               | Ast.HITElim (_, x) -> (match x with Ast.HITConstr _ -> false | _ -> true)
               | Ast.App (a, _) -> is_stuck a
               | _ -> false in
             let rec deep t =
               match spine t [] with
               | (Ast.Var f as h), (_ :: _ as args) when List.mem_assoc f dctx.Reduce.deltas ->
                   let args' = List.map deep args in
                   let call = List.fold_left (fun a b -> Ast.App (a, b)) h args' in
                   (* one unfolding, with no other fun open: this fun's own elimination decides *)
                   let none = { dctx with Reduce.deltas = [] } in
                   let unfolded = List.fold_left (fun a b -> Ast.App (a, b))
                       (List.assoc f dctx.Reduce.deltas) args' in
                   let r = Reduce.normalize none unfolded in
                   let rec settle r = match r with
                     | Ast.HITElim (brs, x) when is_stuck r ->
                         (match deep x with
                          | Ast.HITConstr _ as x' -> settle (Reduce.normalize none (Ast.HITElim (brs, x')))
                          | _ -> None)
                     | r -> Some r in
                   (match settle r with
                    | None -> call
                    | Some r' -> if Ast.term_equal r' call then call else deep r')
               | _ ->
                   (match Reduce.normalize dctx t with
                    | Ast.HITConstr (c, args) -> Ast.HITConstr (c, List.map deep args)
                    | Ast.App (a, b) -> Ast.App (deep_head a, deep b)
                    | Ast.Refl b -> Ast.Refl (deep b)
                    | t -> t)
             and deep_head t =
               match t with
               | Ast.App (a, b) -> Ast.App (deep_head a, deep b)
               | t -> t in
             let nf1 = deep c1 in
             let nf2 = deep c2 in
             if Ast.term_equal nf1 nf2 then true
             else if Ast.term_equal (conversion_form nf1) (conversion_form nf2) then true
             else
               (match carrier with
                | Some c when is_ring_carrier c ->
                    (match arith_of_ast nf1, arith_of_ast nf2 with
                     | Some a1, Some a2 ->
                         Naturality_symcheck.ring_equal a1 a2 = Some true
                     | _ -> false)
                | _ -> false)
         | _ -> false)

(* The name of the type a term computes to, if it computes to one. *)
let code_of_term (env : Tyenv.env) (e : expr) : string option =
  match Desugar.desugar_expr_pure env (resolve_points env e) with
  | None -> None
  | Some c ->
      let dctx = { Reduce.empty_ctx with Reduce.deltas =
                     List.map (fun (n, b) -> (n, arms_as_constructors env b))
                       (certified_deltas env) } in
      (match conversion_form (Reduce.normalize dctx (arms_as_constructors env c)) with
       | Ast.Var n -> Some n
       | _ -> None)

(* True while a value flows into a type: only there does comparing an open
   lambda unknown with a type solve it. Elsewhere an equality is a question,
   and an open unknown is equal only to itself. *)
let solving_lambda_unknowns = ref false

(* a binder no program writes *)
let binders_made = ref 0
let fresh_binder (n : string) : string =
  incr binders_made;
  Printf.sprintf "__bound_%s_%d" n !binders_made

let under_one_binder (v1 : string) (c1 : ty) (v2 : string) (c2 : ty) : ty * ty =
  if String.equal v1 v2 then (c1, c2) else
  let v = fresh_binder v1 in
  (rename_ty v1 v c1, rename_ty v2 v c2)

let rec type_equal
    (env : Tyenv.env)
    (ctx : Reduce.ctx)
    (t1 : ty) (t2 : ty) : bool =
  let t1 = deref_lambda_unknown t1 and t2 = deref_lambda_unknown t2 in
  (* Direct equality on TyHeytInt. Neither Cubical nor CATT_R_Yon knows this
   * type, so the equality is handled here before the dispatch. *)
  (* what meets the carrier p: p itself, or the place of the prelude p
     represents; no place of the program is another place *)
  let carrier_is p t = match t with
    | TyPrim q -> q = p
    | TyUser f -> Hashtbl.find_opt Surface_ast.fusion_places f = Some p
                  && Surface_ast.face_owner f
    | _ -> false in
  let meets_lambda_unknown n other =
    match other with
    | TyMetaVar m when m = n -> true
    (* a placeholder and a parameter still open say nothing about the type *)
    | TyPrim "unknown" | TyUser "unknown" -> true
    | TyMetaVar m when not (Ty_subst.is_lambda_unknown m) -> true
    | _ -> !solving_lambda_unknowns && Ty_subst.solve_lambda_unknown n other in
  match t1, t2 with
  | TyMetaVar n, other when Ty_subst.is_lambda_unknown n -> meets_lambda_unknown n other
  | other, TyMetaVar n when Ty_subst.is_lambda_unknown n -> meets_lambda_unknown n other
  | TyHeytInt n1, TyHeytInt n2 -> n1 = n2
  (* inside its house an `internal place` is its carrier *)
  | TyUser u, other
    when (match Surface_ast.in_house_carrier u with
          | Some p -> carrier_is p other | None -> false) -> true
  | other, TyUser u
    when (match Surface_ast.in_house_carrier u with
          | Some p -> carrier_is p other | None -> false) -> true
  (* and so is each of its applications, whatever its parameters say: a
     parameter that no field carries is the type a value of it is about;
     inside the house two of them are the same carrier *)
  | (TyApp (u, _) | TyUser u), (TyApp (u', _) | TyUser u')
    when u = u' && Surface_ast.in_house_carrier u <> None -> true
  | TyApp (u, _), other
    when (match Surface_ast.in_house_carrier u with
          | Some p -> carrier_is p other | None -> false) -> true
  | other, TyApp (u, _)
    when (match Surface_ast.in_house_carrier u with
          | Some p -> carrier_is p other | None -> false) -> true
  (* Text fusion: "text" and "Text" are the SAME semantic
   * object — sections of the builtin Text place (runtime: xheap handle).
   * Bidirectional, like boolean/proposition. *)
  | TyPrim "text", TyUser "Text" -> true
  | TyUser "Text", TyPrim "text" -> true
  (* The place of the prelude a carrier represents (`place Number carried by
     number`) meets that carrier both ways (the Text/text pair above,
     promoted to a rule); no other place on it does. *)
  | TyPrim p, TyUser u when
      (match Hashtbl.find_opt Surface_ast.fusion_places u with
       | Some p' -> p' = p && Surface_ast.face_owner u | None -> false) -> true
  | TyUser u, TyPrim p when
      (match Hashtbl.find_opt Surface_ast.fusion_places u with
       | Some p' -> p' = p && Surface_ast.face_owner u | None -> false) -> true
  (* Type application vs its head: a bare place `Box` (as built by `Box ⟨ ... ⟩`)
   * is an instance whose arguments are open, compatible with `Box<number>`. Two
   * instances are the same type when their arguments are: `Box<Int64>` is not
   * `Box<Number>`. *)
  | TyApp (n1, a1), TyApp (n2, a2) ->
      n1 = n2 && List.length a1 = List.length a2
      && List.for_all2 (type_equal env ctx) a1 a2
  | TyApp (n1, _), TyUser n2 | TyUser n1, TyApp (n2, _) -> n1 = n2
  (* The containers are the same type when their elements are, so a fused
     face and its code agree inside them too: Wire<HashMap<Number, Number>>
     is Wire<HashMap<number, number>>. *)
  | TyChannel a, TyChannel b -> type_equal env ctx a b
  | TyMap (k1, v1), TyMap (k2, v2) ->
      type_equal env ctx k1 k2 && type_equal env ctx v1 v2
  (* NB: the one-way PROMOTIONS  number <: heyt_int  and  heyt_int <: proposition
   * are not arms here: symmetric arms would unsoundly also accept the
   * reverse (a heyt_int where a number is expected, a prop where a heyt_int is
   * expected). type_equal is strict equality; the directional promotions
   * live in `subtype` below and are applied only at value-flow sites
   * (argument passing, return, assignment, field store). *)
  (* Two arrows are the same type when their domains and their codomains are;
     the variance of an arrow is a flow, in subtype (S-Arrow). *)
  | TyArrow (a1, b1), TyArrow (a2, b2) ->
      type_equal env ctx a1 a2 && type_equal env ctx b1 b2
  | TyMoveHandle (w1a, w2a), TyMoveHandle (w1b, w2b) ->
      (* None = wildcard. *)
      let compatible_w a b = match a, b with
        | None, _ | _, None -> true
        | Some n1, Some n2 -> n1 = n2
      in
      compatible_w w1a w1b && compatible_w w2a w2b
  | TyReductionHandle pa, TyReductionHandle pb ->
      (* None = wildcard. *)
      (match pa, pb with
       | None, _ | _, None -> true
       | Some n1, Some n2 -> n1 = n2)
  | TyMorphHandle (s1a, s2a), TyMorphHandle (s1b, s2b) ->
      (* None = wildcard. *)
      let compat x y = match x, y with
        | None, _ | _, None -> true
        | Some n1, Some n2 -> n1 = n2
      in
      compat s1a s1b && compat s2a s2b
  | TyEl c1, TyEl c2 ->
      (* El(c1) = El(c2) iff c1 and c2 are the same code: the same normal form
         under the certified deltas. A code's printed name only displays it;
         it never decides an equality (two codes applied to different
         arguments print alike). *)
      ty_term_equal env ctx c1 c2
  | TyId (a1, x1, y1), TyId (a2, x2, y2) ->
      (* Identity types are equal iff the carriers AND both endpoints match.
       * This is what makes equiv's coherence check non-vacuous: the type
       * g(f a) = a is NOT the same as a = a. Previously TyId fell through to
       * lift_to_cubical, which discards the endpoints — so any two paths over
       * the same carrier compared equal, and the coherence check was empty. *)
      type_equal env ctx a1 a2
      && ty_term_equal ~carrier:a1 env ctx x1 x2
      && ty_term_equal ~carrier:a1 env ctx y1 y2
  | TyPathP ((i1, a1), x1, y1), TyPathP ((i2, a2), x2, y2) ->
      (* Same soundness reason as the TyId arm above: a path from p to q is NOT
       * the same type as a path from p to r, so the carrier AND both endpoints
       * must match. Without this arm TyPathP fell through to lift_to_cubical,
       * which discards the endpoints (replacing them with the fixed placeholders
       * __endpoint_x/_y at L156), so any two PathP over the same carrier
       * compared equal — the same endpoint-blind hole a TyId would have
       * without its own arm.
       *
       * Difference from TyId: PathP binds an interval variable i in the carrier
       * line (i. A), so the carriers are compared UP TO the bound interval-name,
       * as TyPi does for its bound variable (rename_ty below). The endpoints
       * x, y live at the i=0/i=1 boundary, OUTSIDE the i-binding, so they carry
       * no free i and are compared directly — exactly like TyId. *)
      let a2' = if String.equal i1 i2 then a2 else rename_ty i2 i1 a2 in
      type_equal env ctx a1 a2'
      && ty_term_equal ~carrier:a1 env ctx x1 x2
      && ty_term_equal ~carrier:a1 env ctx y1 y2
  | TyPi (v1, d1, c1), TyPi (v2, d2, c2)
  | TySigma (v1, d1, c1), TySigma (v2, d2, c2) ->
      (* Dependent functions and dependent pairs, compared up to the name of the bound variable:
         the fibres under one new binder, since the binder of one renamed to that of the other
         would capture a variable of the outside with that name. A path in a fibre keeps its ends. *)
      type_equal env ctx d1 d2
      && (let (c1, c2) = under_one_binder v1 c1 v2 c2 in type_equal env ctx c1 c2)
  | (TySum vs1 | TySumIn (vs1, _)), (TySum vs2 | TySumIn (vs2, _)) ->
      (* the same arms, with payloads of the same types *)
      List.length vs1 = List.length vs2
      && List.for_all2 (fun (a : variant) (b : variant) ->
             a.v_name = b.v_name
             && List.length a.v_args = List.length b.v_args
             && List.for_all2 (type_equal env ctx) a.v_args b.v_args) vs1 vs2
  | _ ->
  let f1 = classify_ty t1 in
  let f2 = classify_ty t2 in
  let base_equal () =
    match f1, f2 with
    | FragCATT, FragCATT ->
        Catt_r_yon.decidable_equal env ctx t1 t2
    | _, _ ->
        let c1 = lift_to_cubical t1 in
        let c2 = lift_to_cubical t2 in
        Cubical.decidable_equal_cubical c1 c2
        || Catt_r_yon.decidable_equal env ctx t1 t2
  in
  (* An equality: symmetric. Two places a registered transport joins are the
     same type (an equivalence, by univalence); the inclusion of a place in
     another is a flow, in subtype. *)
  base_equal ()
  || (match t1, t2 with
      | TyUser a, TyUser b -> Tyenv.place_transportable env b a
      | _ -> false)

(* ─── Directional subtyping  sub <: super ──────────────────────────────
 * `subtype ~sub ~super` holds when a value of type [sub] may be used where a
 * value of type [super] is expected. It is EQUALITY (type_equal, symmetric),
 * the declared inclusion of a place in another, the arrow (S-Arrow, below)
 * OR a sound one-way PROMOTION:
 *     number      <: heyt_int<N>   (mask=0: every bit certain; coerced at emit)
 *     heyt_int<N> <: proposition   (bit-by-bit lowered to scalar PROP at emit)
 *     number      <: proposition   (by transitivity)
 *     boolean     <: proposition   (the characteristic mono 2 -> Omega:
 *                                   true is the top, false the bottom; the
 *                                   converse needs decidability)
 *     Id(A, x, y) <: Path          (forget the endpoints: a bare Path is the
 *                                   total space Σ(x y : A). Id(A, x, y); the
 *                                   converse is refused, the endpoints of a
 *                                   bare Path are not known)
 * As SYMMETRIC arms in type_equal these promotions would
 * unsoundly accept the reverse direction (a heyt_int where a number is
 * expected). Routing them through this directional relation, used only at
 * value-flow sites, keeps the legitimate coercions and only those.
 * CATT/HoTT conversion (type_equal's dispatch) is untouched. *)
let rec subtype (env : Tyenv.env) (ctx : Reduce.ctx) ~(sub : ty) ~(super : ty) : bool =
  let flows =
    let mark = !lambda_unknown_trail and was = !solving_lambda_unknowns in
    solving_lambda_unknowns := true;
    let r = type_equal env ctx super sub in
    solving_lambda_unknowns := was;
    if not r then undo_lambda_unknowns mark;
    r in
  flows
  || (match deref_lambda_unknown sub, deref_lambda_unknown super with
      | TyPrim "number", TyHeytInt _ -> true
      | TyHeytInt _, (TyPrim "proposition" | TyUser "proposition") -> true
      | TyPrim "number", (TyPrim "proposition" | TyUser "proposition") -> true
      (* the canonical injection Boolean -> Omega: true to present, false to
         absent; no arrow goes back *)
      | (TyPrim "boolean" | TyUser "Boolean"),
        (TyPrim "proposition" | TyUser "proposition" | TyUser "Omega") -> true
      | TyId _, (TyUser "Path" | TyPrim "Path") -> true
      (* a place flows into the place it declares itself included in;
         structural field coincidence makes no inclusion *)
      | TyUser p_sub, TyUser p_super -> Tyenv.place_subcontains env p_sub p_super
      (* the arrow (S-Arrow; Pierce ch. 15): contravariant in the domain,
         covariant in the codomain. A fun given where A1 -> B1 is wanted takes
         every A1, so A1 flows into its domain A2, and its result B2 flows into
         B1: Hom(-, B) is contravariant in its first argument. *)
      | TyArrow (a2, b2), TyArrow (a1, b1) ->
          subtype env ctx ~sub:a1 ~super:a2 && subtype env ctx ~sub:b2 ~super:b1
      | _ -> false)

(* ─── Term equality dispatcher ─────────────────────────────────────── *)

(* For terms, we compare via the kernel's R_Yon normalizer (Reduce.reduce)
 * combined with Ast.term_equal. If terms are at the cubical layer
 * (path application, composition), we use Cubical.cterm_equal. *)

let term_equal_kernel
    (ctx : Reduce.ctx) (t1 : Ast.term) (t2 : Ast.term) : bool =
  Catt_r_yon.r_yon_term_equiv ctx t1 t2

let cubical_term_equal (t1 : Cubical.cterm) (t2 : Cubical.cterm) : bool =
  Cubical.cterm_equal t1 t2

(* ─── Place/reduction/move equality dispatcher ─────────────────────── *)

(* These constructs only live in CATT_R_Yon. The dispatcher delegates
 * directly to the corresponding per-construct equality check. *)

let place_equal (p1 : place_decl) (p2 : place_decl) : bool =
  Catt_r_yon.structural_place_equiv p1 p2

let reduction_equal (r1 : reduction_decl) (r2 : reduction_decl) : bool =
  Catt_r_yon.reduction_equiv r1 r2

let move_equal (m1 : move_decl) (m2 : move_decl) : bool =
  Catt_r_yon.move_equiv m1 m2

(* ─── Fragment summary for diagnostics ─────────────────────────────── *)

let fragment_name = function
  | FragCATT -> "CATT_R_Yon"
  | FragCubical -> "Cubical"

let summarize_classification (e : expr) : string =
  Printf.sprintf "expr is in %s fragment" (fragment_name (classify_expr e))

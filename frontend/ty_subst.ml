(* SPDX-License-Identifier: AGPL-3.0-only *)
(* Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com> *)
(* ty_subst.ml — Algorithm W foundations for Yon HM type inference
 *
 * Sources:
 *   - Damas-Milner 1982, "Principal type-schemes for functional programs"
 *   - Robinson 1965, "A machine-oriented logic based on the resolution principle"
 *   - Pierce 2002, TAPL ch.22 (Type Reconstruction)
 *
 * What it does:
 *   - Fresh tyvars a0, a1, a2, ... via a global counter
 *   - Substitution map [a |-> T]
 *   - apply_subst: applies a substitution to a type
 *   - unify: attempts bidirectional unification of two types, returns a
 *     substitution (Most General Unifier, Robinson 1965) or an error
 *   - occur_check: prevents a = list of a (infinite type)
 *   - generalize: env, ty -> type_scheme (forall a. T)
 *   - instantiate: type_scheme -> fresh ty (for each call site)
 *
 * Declared limits:
 *   - Does not handle polymorphic recursion (requires a Mycroft-Tofte fixpoint)
 *   - Does not handle row polymorphism (for record extension)
 *   - Works on surface ty; CATT_R_Yon rewrites stay in the dispatcher
 *)

open Surface_ast

(* ─── Fresh tyvar generation ─────────────────────────────────────────── *)

let metavar_counter = ref 0

let reset_metavars () =
  metavar_counter := 0;
  Hashtbl.reset lambda_unknowns;
  Hashtbl.reset lambda_unknown_sites;
  lambda_unknown_trail := []

let fresh_metavar () : ty =
  let n = !metavar_counter in
  incr metavar_counter;
  TyMetaVar n

(* A reading done only to judge leaves the program no debt. Reading a term is also how the
   unknowns of the program get fixed, so a reading started to decide something - whether the two
   ends of a path meet, say - can open an unknown of its own, at a call whose type parameter
   nothing here fixes; left behind, that unknown refuses the call as ambiguous, and the program
   is refused for a question the checker asked itself. The unknowns opened inside go with the
   reading. A solution the reading finds for an unknown that was already there stays: that is
   true of the program, not of the reading. *)
let without_new_unknowns (f : unit -> 'a) : 'a =
  let from = !metavar_counter in
  Fun.protect f ~finally:(fun () ->
      let opened = Hashtbl.fold (fun n _ acc -> if n >= from then n :: acc else acc)
          lambda_unknowns [] in
      if opened <> [] then begin
        List.iter (Hashtbl.remove lambda_unknowns) opened;
        let sites = Hashtbl.fold (fun key n acc -> if List.mem n opened then key :: acc else acc)
            lambda_unknown_sites [] in
        List.iter (Hashtbl.remove lambda_unknown_sites) sites
      end)

(* The one unknown of the parameter [param] of the lambda at [loc]. *)
let lambda_unknown (param : string) (loc : location) : ty =
  match Hashtbl.find_opt lambda_unknown_sites (loc, param) with
  | Some n -> TyMetaVar n
  | None ->
      let n = !metavar_counter in
      incr metavar_counter;
      Hashtbl.replace lambda_unknowns n
        { lu_param = param; lu_loc = loc; lu_call = None; lu_solution = None };
      Hashtbl.replace lambda_unknown_sites (loc, param) n;
      TyMetaVar n

(* A type parameter T of a generic fun that the arguments of a call do not fix: one
   unknown for that T at that call, fixed by the context of use: the expected type
   and the unifications with the uses. Same store, same solving, same undoing as
   the parameter of a lambda; left open it refuses the call as ambiguous. *)
let site_unknown (key : location * string) (fname : string) (v : string) (loc : location) : ty =
  match Hashtbl.find_opt lambda_unknown_sites key with
  | Some n -> TyMetaVar n
  | None ->
      let n = !metavar_counter in
      incr metavar_counter;
      Hashtbl.replace lambda_unknowns n
        { lu_param = v; lu_loc = loc; lu_call = Some fname; lu_solution = None };
      Hashtbl.replace lambda_unknown_sites key n;
      TyMetaVar n

let call_unknown (fname : string) (v : string) (loc : location) : ty =
  site_unknown (loc, "call " ^ fname ^ " " ^ v) fname v loc

(* The [i]-th unknown of the result of a fun that does not write its type. *)
let result_unknown (fname : string) (i : int) (loc : location) : ty =
  site_unknown (loc, Printf.sprintf "result %s %d" fname i) fname "" loc

let is_lambda_unknown (n : int) : bool = Hashtbl.mem lambda_unknowns n

(* ─── Substitution ───────────────────────────────────────────────────── *)

(* A substitution is a finite map from meta-variable id to type.
 * Representation: association list (simple, efficient for small n). *)
type subst = (int * ty) list

let empty_subst : subst = []

(* apply_subst sigma t: apply sigma to t, replacing each TyMetaVar n
 * present in sigma with the associated type.
 *
 * Idempotence: we assume sigma is already idempotent
 * (apply_subst sigma (sigma applied to t) = sigma applied to t).
 * This is guaranteed if sigma is built only via compose_subst. *)
let rec apply_subst (sigma : subst) (t : ty) : ty =
  match t with
  | TyMetaVar n ->
      (match List.assoc_opt n sigma with
       | Some t' -> apply_subst sigma t'  (* segui catene transitive *)
       | None -> t)
  | TyApp ("List", [inner]) -> TyApp ("List", [apply_subst sigma inner])
  | TyMap (k, v) -> TyMap (apply_subst sigma k, apply_subst sigma v)
  | TyChannel inner -> TyChannel (apply_subst sigma inner)
  | TyPi (x, a, b) -> TyPi (x, apply_subst sigma a, apply_subst sigma b)
  | TySigma (x, a, b) -> TySigma (x, apply_subst sigma a, apply_subst sigma b)
  | TyId (a, x, y) -> TyId (apply_subst sigma a, x, y)
  | TyPathP ((i, a), x, y) -> TyPathP ((i, apply_subst sigma a), x, y)
  | TyArrow (a, b) -> TyArrow (apply_subst sigma a, apply_subst sigma b)
  | TyMoveHandle (_, _) -> t   (* move handles contain no meta-variables *)
  | TyReductionHandle _ -> t   (* reduction handles contain no meta-variables *)
  | TyMorphHandle (_, _) -> t  (* morph handles do not contain metavars *)
  | TyWire _ -> t              (* wire handle carries only a Space name *)
  | TySubscription (sp, inner) -> TySubscription (sp, apply_subst sigma inner)
  | TySum variants ->
      TySum (List.map (fun v ->
        { v with v_args = List.map (apply_subst sigma) v.v_args }) variants)
  | TySumIn (variants, ws) ->
      TySumIn (List.map (fun v ->
        { v with v_args = List.map (apply_subst sigma) v.v_args }) variants, ws)
  | TyApp (n, args) -> TyApp (n, List.map (apply_subst sigma) args)
  | TyPrim _ | TyPrimIn _ | TyUser _ | TyVar _
  | TyUniverse _ | TyHeytInt _ | TyEl _ -> t

(* map_leaves f t: rebuild t, replacing every leaf type for which f answers
   Some. One traversal of the type structure for every renaming of names
   (a type parameter made rigid, a parameter freshened at a call). *)
let rec map_leaves (f : ty -> ty option) (t : ty) : ty =
  match f t with
  | Some t' -> t'
  | None ->
      let go = map_leaves f in
      match t with
      | TyApp ("List", [inner]) -> TyApp ("List", [go inner])
      | TyMap (k, v) -> TyMap (go k, go v)
      | TyChannel inner -> TyChannel (go inner)
      | TyPi (x, a, b) -> TyPi (x, go a, go b)
      | TySigma (x, a, b) -> TySigma (x, go a, go b)
      | TyId (a, x, y) -> TyId (go a, x, y)
      | TyPathP ((i, a), x, y) -> TyPathP ((i, go a), x, y)
      | TyArrow (a, b) -> TyArrow (go a, go b)
      | TySubscription (sp, inner) -> TySubscription (sp, go inner)
      | TySum vs ->
          TySum (List.map (fun v -> { v with v_args = List.map go v.v_args }) vs)
      | TySumIn (vs, ws) ->
          TySumIn (List.map (fun v -> { v with v_args = List.map go v.v_args }) vs, ws)
      | TyApp (n, args) -> TyApp (n, List.map go args)
      | TyMoveHandle _ | TyReductionHandle _ | TyMorphHandle _ | TyWire _ | TyPrim _ | TyPrimIn _ | TyUser _ | TyVar _ | TyMetaVar _
      | TyUniverse _ | TyHeytInt _ | TyEl _ -> t

(* A declared type parameter, written as a name, is a rigid variable: it
   is equal only to itself. *)
let rigid_type_params (tps : string list) (t : ty) : ty =
  if tps = [] then t
  else map_leaves (function
    | TyUser n when List.mem n tps -> Some (TyVar n)
    | _ -> None) t

(* The type variables a type mentions. *)
let type_vars (t : ty) : string list =
  let acc = ref [] in
  ignore (map_leaves (function
    | TyVar n -> if not (List.mem n !acc) then acc := n :: !acc; Some (TyVar n)
    | _ -> None) t);
  List.rev !acc

(* Replace type variables by the types given. *)
let subst_type_vars (m : (string * ty) list) (t : ty) : ty =
  if m = [] then t
  else map_leaves (function
    | TyVar n -> List.assoc_opt n m
    | _ -> None) t

(* compose_subst sigma1 sigma2: equivalent to "apply sigma1 after sigma2".
 * Result: { x |-> sigma1(t) | (x,t) in sigma2 } union { (x,t) in sigma1 | x not in dom(sigma2) }
 *
 * Important: sigma1 is applied to the RHS of sigma2 as well, not only to
 * outside types. This guarantees idempotence of the result. *)
let compose_subst (sigma1 : subst) (sigma2 : subst) : subst =
  let sigma2_applied =
    List.map (fun (x, t) -> (x, apply_subst sigma1 t)) sigma2
  in
  let dom2 = List.map fst sigma2 in
  let sigma1_filtered =
    List.filter (fun (x, _) -> not (List.mem x dom2)) sigma1
  in
  sigma2_applied @ sigma1_filtered

(* ─── Free meta-variables ────────────────────────────────────────────── *)

let rec free_metavars (t : ty) : int list =
  match deref_lambda_unknown t with
  | TyMetaVar n -> [n]
  | TyApp ("List", [inner]) -> free_metavars inner
  | TyMap (k, v) -> free_metavars k @ free_metavars v
  | TyChannel inner -> free_metavars inner
  | TyPi (_, a, b) | TySigma (_, a, b) -> free_metavars a @ free_metavars b
  | TyId (a, _, _) -> free_metavars a
  | TyPathP ((_, a), _, _) -> free_metavars a
  | TyArrow (a, b) -> free_metavars a @ free_metavars b
  | TyMoveHandle (_, _) -> []
  | TyReductionHandle _ -> []
  | TyMorphHandle (_, _) -> []
  | TyWire _ -> []
  | TySubscription (_, inner) -> free_metavars inner
  | TySum variants | TySumIn (variants, _) ->
      List.concat_map (fun v -> List.concat_map free_metavars v.v_args) variants
  | TyApp (_, args) -> List.concat_map free_metavars args
  | TyPrim _ | TyPrimIn _ | TyUser _ | TyVar _
  | TyUniverse _ | TyHeytInt _ | TyEl _ -> []

let uniq (xs : 'a list) : 'a list =
  List.fold_left (fun acc x -> if List.mem x acc then acc else x :: acc) [] xs

(* ─── Occur check ────────────────────────────────────────────────────── *)

(* occur_check n t: returns true if TyMetaVar n occurs (free) in t.
 * Needed to avoid cyclic unifications like alpha = list of alpha that would
 * create infinite types. *)
let occur_check (n : int) (t : ty) : bool =
  List.mem n (free_metavars t)

(* Solve an open lambda unknown; a type that contains it is no solution. *)
let solve_lambda_unknown (n : int) (t : ty) : bool =
  if occur_check n t then false
  else begin
    (Hashtbl.find lambda_unknowns n).lu_solution <- Some t;
    lambda_unknown_trail := n :: !lambda_unknown_trail;
    true
  end

(* ─── Unification (Robinson 1965) ────────────────────────────────────── *)

type unify_error =
  | UMismatch of ty * ty
  | UOccurCheck of int * ty

exception Unify_failure of unify_error

let unify_error_to_string = function
  | UMismatch (a, b) ->
      Printf.sprintf "type mismatch: cannot unify %s with %s"
        (Tyenv.ty_to_string a) (Tyenv.ty_to_string b)
  | UOccurCheck (n, t) ->
      Printf.sprintf "occur check failed: alpha%d would occur in %s (infinite type)"
        n (Tyenv.ty_to_string t)

(* unify a b: returns the most general unifier sigma such that
 * apply_subst sigma a = apply_subst sigma b. *)
let rec unify (a : ty) (b : ty) : subst =
  match deref_lambda_unknown a, deref_lambda_unknown b with
  | TyMetaVar n, TyMetaVar m when n = m -> empty_subst
  (* "unknown" carries no information: it leaves an unknown free, for a
     later argument to fix *)
  | TyMetaVar _, TyPrim "unknown" | TyPrim "unknown", TyMetaVar _ -> empty_subst
  | TyMetaVar n, t | t, TyMetaVar n ->
      if occur_check n t then
        raise (Unify_failure (UOccurCheck (n, t)))
      else [(n, t)]
  (* A TyVar is a RIGID generic binder (a ∀-parameter): it unifies only with
   * itself, never with a concrete type — the System-F skolem discipline that
   * makes `fun<A> f(x:A){ return x+1 }` ill-typed (A is abstract in the body).
   * The OLD `TyVar _, _ -> empty_subst` was a wildcard that erased the
   * constraint, an unsound footgun. NB: in the live pipeline no TyVar reaches
   * unify (the parser/stdlib never emit TyVar, and tycheck — which does the
   * TyUser→TyVar rebind — never calls unify), so this is a safety floor, not a
   * hot path. Generic call-sites stay sound via instantiation, which freshens
   * ∀-bound vars to meta-variables before they ever reach here. *)
  | TyVar a, TyVar b -> if a = b then empty_subst
                        else raise (Unify_failure (UMismatch (TyVar a, TyVar b)))
  | TyVar _, _ | _, TyVar _ -> raise (Unify_failure (UMismatch (a, b)))
  (* Primitive types: strict equality of name *)
  | TyPrim n1, TyPrim n2 when n1 = n2 -> empty_subst
  | TyPrimIn (n1, ws1), TyPrimIn (n2, ws2)
      when n1 = n2 && ws1 = ws2 -> empty_subst
  | TyUser n1, TyUser n2 when n1 = n2 -> empty_subst
  | TyApp ("List", [a1]), TyApp ("List", [a2]) -> unify a1 a2
  | TyMap (k1, v1), TyMap (k2, v2) ->
      let s1 = unify k1 k2 in
      let s2 = unify (apply_subst s1 v1) (apply_subst s1 v2) in
      compose_subst s2 s1
  | TyChannel i1, TyChannel i2 -> unify i1 i2
  (* an applied type: the same constructor, arguments pairwise *)
  | TyApp (n1, a1), TyApp (n2, a2)
    when n1 = n2 && List.length a1 = List.length a2 ->
      List.fold_left2 (fun s x y ->
        compose_subst (unify (apply_subst s x) (apply_subst s y)) s)
        empty_subst a1 a2
  | TyPi (_, a1, b1), TyPi (_, a2, b2)
  | TySigma (_, a1, b1), TySigma (_, a2, b2) ->
      let s1 = unify a1 a2 in
      let s2 = unify (apply_subst s1 b1) (apply_subst s1 b2) in
      compose_subst s2 s1
  | TyUniverse n1, TyUniverse n2 when n1 = n2 -> empty_subst
  | TyHeytInt n1, TyHeytInt n2 when n1 = n2 -> empty_subst
  | TyArrow (a1, b1), TyArrow (a2, b2) ->
      let s1 = unify a1 a2 in
      let s2 = unify (apply_subst s1 b1) (apply_subst s1 b2) in
      compose_subst s2 s1
  | TyMoveHandle (w1a, w2a), TyMoveHandle (w1b, w2b) ->
      (* None unifies with any world (wildcard). *)
      let compatible_w a b = match a, b with
        | None, _ | _, None -> true
        | Some n1, Some n2 -> n1 = n2
      in
      if compatible_w w1a w1b && compatible_w w2a w2b then empty_subst
      else raise (Unify_failure (UMismatch (a, b)))
  | TyReductionHandle pa, TyReductionHandle pb ->
      let compatible_p x y = match x, y with
        | None, _ | _, None -> true
        | Some n1, Some n2 -> n1 = n2
      in
      if compatible_p pa pb then empty_subst
      else raise (Unify_failure (UMismatch (a, b)))
  | TyMorphHandle (s1a, s2a), TyMorphHandle (s1b, s2b) ->
      let compat x y = match x, y with
        | None, _ | _, None -> true
        | Some n1, Some n2 -> n1 = n2
      in
      if compat s1a s1b && compat s2a s2b then empty_subst
      else raise (Unify_failure (UMismatch (a, b)))
  | _ -> raise (Unify_failure (UMismatch (a, b)))

(* Safe variant: returns a Result *)
let try_unify (a : ty) (b : ty) : (subst, unify_error) result =
  try Ok (unify a b)
  with Unify_failure e -> Error e

(* ─── Type schemes (generalization/instantiation) ────────────────────── *)

(* A type scheme is forall a1, ..., an. T.
 * The meta-variables in `bound` are universally quantified. *)
type scheme = {
  bound : int list;   (* quantified meta-var ids *)
  body : ty;
}

(* generalize env_metavars t: produce a scheme where every meta-variable of t
 * that is not free in the environment is quantified. *)
let generalize (env_metavars : int list) (t : ty) : scheme =
  let t_fms = uniq (free_metavars t) in
  (* the unknown of a lambda parameter is one type: it never generalizes *)
  let bound = List.filter (fun n ->
      not (List.mem n env_metavars) && not (is_lambda_unknown n)) t_fms in
  { bound; body = t }

(* instantiate s: takes a scheme forall a1,...,an. T and produces T[a_i |-> b_i]
 * with b_i fresh. Each call site of a polymorphic fun produces different fresh
 * meta-variables, allowing local monomorphization. *)
let instantiate (s : scheme) : ty =
  let fresh_subst : subst =
    List.map (fun n -> (n, fresh_metavar ())) s.bound
  in
  apply_subst fresh_subst s.body

(* ─── Pretty-printing ────────────────────────────────────────────────── *)


(* SPDX-License-Identifier: AGPL-3.0-only *)
(* Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com> *)
(* tycheck.ml — bidirectional type checker for surface Yon.
 *
 * The checker has two mutually recursive judgments:
 *
 *   infer : env x expr -> ty result          ("synthesis")
 *   check : env x expr x ty -> unit result   ("checking")
 *
 * Standard bidirectional design (Pierce-Turner 2000). Constructs that
 * naturally synthesize their type (variables, applications, literals)
 * use infer. Constructs that need a goal type (lambdas, conditionals)
 * use check. Both modes can be combined: check delegates to infer plus
 * type equality whenever no direct check rule applies.
 *
 * Type equality is delegated to the dispatcher, which routes to the
 * appropriate fragment of the federation.
 *
 * Errors carry a location and a message, accumulated in a Result.
 *)

open Surface_ast
module E = Tyenv
module C = Ast

(* ─── Let-poly HM: scheme storage ──────────────────────────────────── *)

(* Separate scheme storage for HM let-polymorphism (the pure tyenv must not
 * depend on Ty_subst). Filled by an SLet with an ELam value, consulted by the
 * EVar lookup for fresh instantiation. Reset at the start of
 * check_program. *)
let scheme_env : (string * Ty_subst.scheme) list ref = ref []

(* ─── Wire subscriptions: compile-time knowledge ────────────────────
   Filled at check_program start from the (already loaded and prefixed)
   program: which Spaces are importable targets, which names are
   imported from which Space, and every function's declared return type,
   so awaits can verify the producer. *)
let wire_spaces : (string, unit) Hashtbl.t = Hashtbl.create 8
let wire_imports : (string, string * string) Hashtbl.t = Hashtbl.create 16
(* the functions of THIS program: name -> declared return type *)
let wire_fun_returns : (string, ty option) Hashtbl.t = Hashtbl.create 64

(* Remote signatures, loaded by the driver from the Space's source
   (sibling <module>.yon or yon_modules/<module>): `module::name` -> return
   ty. The cross-Space import is nominal (the code lives in the other
   process); the producer check needs the declared signature only. Keyed by
   (module, name): two modules may declare one name, and only the import
   says which one a bare call means (remote_key). *)
let remote_fun_returns : (string, ty option) Hashtbl.t = Hashtbl.create 64
let register_remote_signature (qname : string) (ret : ty option) : unit =
  Hashtbl.replace remote_fun_returns qname ret

(* The declared parameter types of a remote function, by the same keys. *)
let remote_params : (string, ty list) Hashtbl.t = Hashtbl.create 64
let register_remote_params (qname : string) (ps : ty list) : unit =
  Hashtbl.replace remote_params qname ps

(* called by the drivers before they load the remote signatures of a
   compilation: nothing of a previous one survives (the LSP compiles many
   programs in one process) *)
let reset_remote_signatures () : unit =
  Hashtbl.reset remote_fun_returns;
  Hashtbl.reset remote_params

(* the key of an imported operation: `module::name` as written, or the bare
   name through the import that brought it *)
let remote_key (op : string) : string =
  if String.contains op ':' then op
  else match Hashtbl.find_opt wire_imports op with
    | Some (_, m) -> m ^ "::" ^ op
    | None -> op

(* The Space of every function of the program (qualified name -> Space), for
   the functions declared in user files; and the Space of the function being
   checked. Filled by check_program. *)
let fun_space : (string, string) Hashtbl.t = Hashtbl.create 64
let current_space : string option ref = ref None
let current_fun : string ref = ref ""

(* a bare name imported from more than one module -> those modules: the
   bare name names none of them, only `module::name` does *)
let ambiguous_imports : (string, string list) Hashtbl.t = Hashtbl.create 8

let collect_wire_knowledge (p : program) : unit =
  Hashtbl.reset wire_spaces;
  Hashtbl.reset wire_imports;
  Hashtbl.reset ambiguous_imports;
  let modules_of n =
    List.sort_uniq compare (List.filter_map (function
      | TopImportFrom (m, n', _, _) when n' = n -> Some m
      | _ -> None) p) in
  List.iter (function
    | TopImportFrom (m, n, sp, _) ->
        Hashtbl.replace wire_spaces sp ();
        (match modules_of n with
         | _ :: _ :: _ as ms -> Hashtbl.replace ambiguous_imports n ms
         | _ -> Hashtbl.replace wire_imports n (sp, m));
        Hashtbl.replace wire_imports (m ^ "::" ^ n) (sp, m)
    | _ -> ()) p

(* the return types of the program's functions, by their QUALIFIED names:
   run after qualify_homes, so `Square.area` and `Circle.area` are two keys *)
let collect_local_returns (p : program) : unit =
  Hashtbl.reset wire_fun_returns;
  List.iter (function
    | TopFun fd -> Hashtbl.replace wire_fun_returns fd.fn_name fd.fn_return
    | _ -> ()) p

let reset_scheme_env () =
  scheme_env := [];
  Hashtbl.clear Surface_ast.bare_point_sites;
  Hashtbl.clear Surface_ast.phantom_return_sites;
  Hashtbl.clear Surface_ast.arm_coproduct_sites;
  Hashtbl.clear Surface_ast.qualified_arm_sites;
  Hashtbl.clear Surface_ast.fused_elim_sites

let add_scheme (name : string) (s : Ty_subst.scheme) =
  scheme_env := (name, s) :: !scheme_env

let lookup_scheme (name : string) : Ty_subst.scheme option =
  List.assoc_opt name !scheme_env

(* ─── Errors ───────────────────────────────────────────────────────── *)

type type_error = {
  err_loc : location;
  err_msg : string;
  err_code : Error_codes.code;   (* the stable code; Type_check unless a rule
                                    names a finer one *)
}

type 'a tc_result = ('a, type_error) Stdlib.result

let ok (x : 'a) : 'a tc_result = Ok x

let err (loc : location) (msg : string) : 'a tc_result =
  Error { err_loc = loc; err_msg = msg; err_code = Error_codes.Type_check }

let err_coded (code : Error_codes.code) (loc : location) (msg : string)
    : 'a tc_result =
  Error { err_loc = loc; err_msg = msg; err_code = code }

let (let*) (r : 'a tc_result) (f : 'a -> 'b tc_result) : 'b tc_result =
  match r with
  | Ok x -> f x
  | Error e -> Error e

let error_to_string (e : type_error) : string =
  Printf.sprintf "[%s] %s" (Tyenv.loc_to_string e.err_loc) e.err_msg

(* ─── Helpers: built-in type for literals ──────────────────────────── *)

let ty_of_literal (l : literal) : ty =
  match l with
  | LitNumber _ -> TyPrim "number"
  | LitString _ -> TyPrim "text"
  (* true and false are the two points of Boolean (2). Where a proposition is
   * expected they are the top and the bottom of Omega, through the
   * characteristic mono 2 -> Omega (Dispatcher.subtype). *)
  | LitBool _ -> TyPrim "boolean"
  | LitDuration _ -> TyPrim "number"  (* a duration IS milliseconds *)
  | LitCurrency (_, _) -> TyPrim "money"
  | LitHeytPresent | LitHeytAbsent | LitHeytUnknown -> TyPrim "proposition"

(* Purity analysis for the terminal absorber (Kleisli discipline).

   A terminal-typed expression may be collapsed to the unique inhabitant `()`
   ONLY if it is pure (lives in the base category, where 1 is genuinely
   terminal). An effectful terminal-typed expression lives in the Kleisli
   category of the effect monad T, where the map is `T(!_A) : T(A) -> T(1)`:
   the effect must be kept, only the value is trivialized. So we must NOT
   collapse effectful expressions.

   This predicate is deliberately CONSERVATIVE: anything whose effect status is
   not obviously pure is treated as effectful. Cost of a false "effectful":
   a missed zero-bit optimization. Cost of a false "pure": a deleted effect.
   We never risk the latter.

   Moved to Tyenv (it needs only the env and surface types) so Desugar can use
   it without a module cycle; re-exported here for in-module callers. *)
let is_pure_expr = Tyenv.is_pure_expr
(* the statements that are the value of their body (Tail_position.value_sites) *)
let value_sites : (string * int * int, unit) Hashtbl.t ref = ref (Hashtbl.create 1)

(* Recognize the terminal object 1: the type `TyUser p` where the place p has
   no data fields. This is the derived terminal (no TyUnit primitive); the rest
   of the checker can ask "is this type 1?" without committing to a constructor.
   Subsequent steps use this to type the unique map `!_A : A -> 1` and to give
   the eta law (every t : 1 equals ()). Definition moved to Tyenv (same layering
   reason); re-exported here. *)
let is_terminal_ty = Tyenv.is_terminal_ty

(* Mere proposition predicate: isProp P := Pi(x:P). Pi(y:P). Id_P(x,y).
   A type is a mere proposition when all its inhabitants are equal. This is the
   (-1)-truncation level of the classifier tower; the subobject classifier
   Omega is the type of mere propositions. We build the type from the existing
   core formers (TyPi, TyId, TyUniverse) — no new primitive. The endpoints use
   ty_term placeholders, matching how the checker already encodes Id (see the
   ERefl handling). *)
let isprop_ty (carrier : ty) : ty =
  TyPi ("x", carrier,
    TyPi ("y", carrier,
      TyId (carrier, TyTermExpr (EVar ("x", dummy_loc)), TyTermExpr (EVar ("y", dummy_loc)))))

(* The subobject classifier Omega := Sigma(P:Type_0). isProp(P): the type of
   mere propositions, derived as the (-1)-truncated bottom of the object
   classifier (the universe Type_0). Built from existing formers. The 3-valued
   `proposition` type is a separate internal Heyting algebra, NOT this Omega. *)
let omega_ty : ty =
  TySigma ("P", TyUniverse 0, isprop_ty (TyVar "P"))

(* The one step of a walk over the parameters of a place: it goes through an
   arrow, an application, a channel, a map and a dependent former the same way.
   A former not named here is left as it is. *)
let map_ty_children (f : ty -> ty) (t : ty) : ty =
  match t with
  | TyArrow (a, b) -> TyArrow (f a, f b)
  | TyApp (n, args) -> TyApp (n, List.map f args)
  | TyChannel a -> TyChannel (f a)
  | TyMap (k, v) -> TyMap (f k, f v)
  | TySigma (x, a, b) -> TySigma (x, f a, f b)
  | TyPi (x, a, b) -> TyPi (x, f a, f b)
  | _ -> t

(* Map a generic place's parameter names, seen as user types in field/op
   signatures (`place Box<T> { value T }`), to type variables — the same move
   the checker already makes for a function's fn_type_params. TyVar is then
   accepted wherever a concrete type is (monomorphic erasure). *)
let rec resolve_tparams (tps : string list) (t : ty) : ty =
  if tps = [] then t
  else
    let go = resolve_tparams tps in
    match t with
    | TyUser n when List.mem n tps -> TyVar n
    | _ -> map_ty_children go t

(* PRECISE instantiation: given a generic place's parameters and the concrete
   type arguments of an application `Box<number>`, substitute each parameter by
   its argument inside a field/op type. This is what makes `b : Box<number>`
   give `b.value : number` rather than the erased TyVar. Falls back to the
   monomorphic resolve when the arity doesn't line up. *)
let subst_place_tparams (params : string list) (args : ty list) (t : ty) : ty =
  if params = [] || List.length params <> List.length args then
    resolve_tparams params t
  else
    let pairs = List.combine params args in
    let rec go t =
      match t with
      | TyUser n when List.mem_assoc n pairs -> List.assoc n pairs
      | TyVar n when List.mem_assoc n pairs -> List.assoc n pairs
      | _ -> map_ty_children go t
    in
    go t

(* Recognize a type that is (syntactically) the mere-proposition predicate
   applied to some carrier, i.e. of the shape Pi(_:C).Pi(_:C).Id_C(_,_). Used by
   comprehension checks below to check that a predicate's fibres are props. *)
let is_isprop_shape (t : ty) : bool =
  match t with
  | TyPi (_, c1, TyPi (_, c2, TyId (c3, _, _))) ->
      c1 = c2 && c2 = c3
  | _ -> false

(* Comprehension (the genuine categorical subobject, distinct from width
   subtyping): { x : A | p } := Sigma(x : A). fibre, where p : A -> Omega and
   `fibre` is the proposition p(x). Because the fibre is a mere proposition,
   the first projection Sigma(x:A).P(x) --pr1--> A is a monomorphism, so this is
   exactly the subobject of A classified by p. We BUILD it as a TySigma (no new
   former), recording the carrier A as the binder domain and the proposition
   type as the dependent fibre. The caller is responsible for having checked
   p : A -> Omega; this constructor records the subobject structurally. *)
let comprehension_ty (binder : string) (carrier : ty) (fibre : ty) : ty =
  TySigma (binder, carrier, fibre)

(* Recognize a comprehension subobject: a Sigma whose fibre is a mere
   proposition (its first projection is then a mono into the carrier). This is
   how we tell a genuine subobject apart from an arbitrary dependent pair. *)
let is_comprehension (t : ty) : bool =
  match t with
  | TySigma (_, _carrier, fibre) -> is_isprop_shape fibre
  | _ -> false

(* The canonical truth value `true : 1 -> Omega`.

   In Omega = Sigma(P:Type_0). isProp(P), the canonical true proposition is the
   terminal object 1 itself: 1 has a unique inhabitant (), so by eta all its
   inhabitants are equal, hence isProp(1) holds trivially. The classifying
   arrow `true` sends the unique inhabitant of 1 to that proposition. We record
   its type and its value structurally (the value is the Sigma-pair whose first
   component is the terminal carrier and whose second is the trivial proof).

   `term1` is the surface type used for the terminal 1 (a fieldless place name);
   the caller supplies it so we do not hard-code a name. *)
let true_arrow_ty (term1 : ty) : ty =
  (* true : 1 -> Omega *)
  TyPi ("_", term1, omega_ty)

(* The classifier pullback. Omega is a subobject classifier iff for every mono
   m : S >-> A there is a unique characteristic map chi : A -> Omega making the
   square  S --> 1 ,  S >-> A --chi--> Omega <--true-- 1  a pullback, and the
   canonical representative of that subobject is the comprehension
   { x : A | chi x }. So a comprehension Sigma(x:A).fibre IS the pullback of
   `true` along the predicate whose fibre is `fibre`. We recognize that a given
   subobject type, a carrier A, and a predicate fibre form the classifier
   pullback: the subobject must be exactly the comprehension on that fibre, and
   the fibre must be a mere proposition (so `true`'s pullback is well-defined).
   This makes the Omega<->subobject correspondence checkable structurally,
   without yet computing it at runtime. *)
let is_classifier_pullback ~(subobject : ty) ~(carrier : ty) ~(fibre : ty)
    : bool =
  is_isprop_shape fibre
  && (match subobject with
      | TySigma (_, a, f) -> a = carrier && f = fibre
      | _ -> false)

(* Forgetful mono of a comprehension subobject: { x : A where P } <: A.

   Categorically this is the image of the subobject under the forgetful functor
   Sigma_A : C/A -> C, i.e. the first projection (the mono). A subobject of A is
   always an A: we may forget the proof. So a value of type { x : A where P } is
   usable wherever A is expected. This is ONE direction only — the reverse,
   A <: { x : A where P }, is NOT admitted here, because promoting an A to the
   subobject requires a proof that it satisfies P (that is the constructor's
   job, not a free coercion).

   At runtime this coercion is a no-op: under choice (alpha) the comprehension is
   already represented by its carrier A in the backend, so the two geometries
   coincide in MLIR and no cast/extraction is emitted. *)
let comprehension_coerces_to (env : Tyenv.env) (ctx : Reduce.ctx)
    ~(sub : ty) ~(super : ty) : bool =
  match sub with
  | TySigma (_, carrier, fibre) when is_isprop_shape fibre ->
      (* sub is a genuine comprehension subobject; it coerces to its carrier,
         or to anything the carrier is already compatible with. *)
      Dispatcher.type_equal env ctx carrier super
  | _ -> false

(* ─── Integer faces ─────────────────────────────────────────────────────
   Int64 is the ring Z/2^64 at runtime as in the checker: every operation on
   it (+ - * / % and the comparisons) is recorded by site and lowers to the
   i64 instruction (addi, muli, divsi, cmpi ...). The narrower integer faces
   ride the f64 transport, exact within their range; on them only `/` and `%`
   diverge from the f64 operators (truncating division) and are routed to
   __idiv/__imod by site. i1 is boolean, not arithmetic. *)
let int_prims = ["i8"; "i16"; "i32"; "i64"]

(* "unknown" is equal to every type, so it is not an integer face: a value
   of unknown type is not routed to an integer instruction. *)
let is_placeholder_ty (t : ty) : bool =
  match t with TyPrim "unknown" | TyUser "unknown" -> true | _ -> false

(* The carrier of a place that is not the place of the prelude for it: outside
   its house its values do not convert through the carrier, yet the place has
   the literals of the carrier and its arithmetic among its own values
   (Meter + Meter, never Meter + Int64). *)
let face_carrier (t : ty) : string option =
  match t with
  | TyUser u when not (Surface_ast.face_owner u) -> Hashtbl.find_opt Surface_ast.fusion_places u
  | _ -> None

let is_int_prim_ty (env : Tyenv.env) (ctx : Reduce.ctx) (t : ty) : bool =
  not (is_placeholder_ty t)
  && (List.exists (fun p -> Dispatcher.type_equal env ctx t (TyPrim p)) int_prims
      || (match face_carrier t with Some p -> List.mem p int_prims | None -> false))

(* `/` and `%` on integer operands are the TRUNCATING ops: record the site
   for desugar (one helper, used by the infer rule and the checking rule). *)
let record_int_arith_site ?(i64 = false) (op : binop) (loc : location) : unit =
  let key = (loc.file, loc.start_line, loc.start_col,
             loc.end_line, loc.end_col) in
  let i64_name = function
    | OpAdd -> Some "__i64_add" | OpSub -> Some "__i64_sub"
    | OpMul -> Some "__i64_mul" | OpDiv -> Some "__i64_div"
    | OpMod -> Some "__i64_mod" | OpLt -> Some "__i64_lt"
    | OpGt -> Some "__i64_gt" | OpLeq -> Some "__i64_leq"
    | OpGeq -> Some "__i64_geq" | OpEq -> Some "__i64_eq"
    | OpNeq -> Some "__i64_neq" | _ -> None in
  (* inside the house of an `internal place` the arithmetic is the
     carrier's, the machine's, which wraps: the ring Z/2^64 for i64 *)
  let machine = match !Surface_ast.open_house with
    | Some h -> Hashtbl.mem Surface_ast.internal_faces h | None -> false in
  if i64 then
    (match i64_name op with
     | Some n when machine && List.mem n ["__i64_add"; "__i64_sub"; "__i64_mul"] ->
         Hashtbl.replace Surface_ast.int_arith_sites key ("__w64_" ^ String.sub n 6 (String.length n - 6))
     | Some n -> Hashtbl.replace Surface_ast.int_arith_sites key n
     | None -> ())
  else
  match op with
  | OpDiv -> Hashtbl.replace Surface_ast.int_arith_sites key "__idiv"
  | OpMod -> Hashtbl.replace Surface_ast.int_arith_sites key "__imod"
  | _ -> ()

let is_int64_ty (env : Tyenv.env) (ctx : Reduce.ctx) (t : ty) : bool =
  not (is_placeholder_ty t)
  && (Dispatcher.type_equal env ctx t (TyPrim "i64") || face_carrier t = Some "i64")

(* Literal admission: an INTEGRAL numeric literal is a point of every integer
   face (the transport carries it exactly). A non-literal Number is NOT —
   widen/narrow are declared morphisms, never free coercions. *)
let admit_int_literal (env : Tyenv.env) (ctx : Reduce.ctx)
    (e : expr) (inferred : ty) (expected : ty) : ty =
  match e with
  | ELit (LitNumber v, loc)
    when Float.is_integer v
      && Dispatcher.type_equal env ctx inferred (TyPrim "number")
      && is_int_prim_ty env ctx expected
      (* at Int64, the digits as written must name a 64-bit integer *)
      && (not (is_int64_ty env ctx expected)
          || (match Hashtbl.find_opt Surface_ast.exact_int_literals
                      (loc.file, loc.start_line, loc.start_col) with
              | Some digits -> Int64.of_string_opt digits <> None
              | None -> true)) ->
      if is_int64_ty env ctx expected then
        Hashtbl.replace Surface_ast.int64_literal_sites
          (loc.file, loc.start_line, loc.start_col, loc.end_line, loc.end_col) ();
      expected
  (* a literal of the carrier is a point of a place of the program on it *)
  | ELit (LitNumber _, _) when face_carrier expected = Some "number" -> expected
  | ELit (LitString _, _) when face_carrier expected = Some "text" -> expected
  | ELit (LitBool _, _) when face_carrier expected = Some "boolean" -> expected
  | _ -> inferred

(* The symbol of a connective of Omega, as an algebra declares it. *)
let heyting_symbol = function
  | "__heyt_and" -> "\xe2\x88\xa7" | "__heyt_or" -> "\xe2\x88\xa8" | "__heyt_imp" -> "\xe2\x86\x92"
  | "__heyt_not" -> "\xc2\xac"
  | _ -> ""

(* The operation an algebra gives an operator on a place: the place is the
   algebra itself (in the statements of its laws), or uses it (`uses algebra
   A`), and the algebra declares an operation `as "<symbol>"`. The answer is
   the fun the operator calls (the place's own fun of the operation's name)
   and the type it returns. *)
let rec algebra_operator (env : Tyenv.env) (op : binop) (t : ty) : (string * ty) option =
  let symbol = match op with
    | OpAdd -> "+" | OpSub -> "-" | OpMul -> "*" | OpDiv -> "/" | OpMod -> "%"
    | _ -> "" in
  algebra_symbol env symbol 2 t

(* The same, for an operator written `symbol` with `arity` operands. *)
and algebra_symbol (env : Tyenv.env) (symbol : string) (arity : int) (t : ty) : (string * ty) option =
  match t with
  (* inside its own house a place is its carrier: the operator is the
     carrier's, never the algebra's (which would call itself) *)
  | TyUser p when !Surface_ast.open_house = Some p
                  && not (Hashtbl.mem Surface_ast.algebra_places p) -> None
  | TyUser p when symbol <> "" ->
      let algebras =
        (if Hashtbl.mem Surface_ast.algebra_places p then [p] else [])
        @ (match Hashtbl.find_opt Surface_ast.place_algebras p with
           | Some l -> l | None -> []) in
      (* a place that shows its carrier and takes a structure whole from it
         keeps the carrier's operators: Int64 stays exact *)
      let shown_carrier a =
        Hashtbl.mem Surface_ast.carrier_taken (p, a)
        && (match Tyenv.lookup_place env p with
            | Some pd ->
                not (Hashtbl.mem Surface_ast.internal_carrier_sites
                       (Surface_ast.site_of pd.pd_loc))
            | None -> false) in
      List.find_map (fun a ->
        match Tyenv.lookup_place env a with
        | None -> None
        | Some _ when shown_carrier a -> None
        | Some pd ->
            List.find_map (function
              | FoOp o when o.op_symbol = Some symbol && List.length o.op_params = arity ->
                  (* the carrier of the algebra, in its operation, is the place *)
                  let ret = match o.op_return with
                    | Some (TyUser r) when r = a -> TyUser p
                    | Some r -> r
                    | None -> TyUser p in
                  Some (p ^ "__" ^ Surface_ast.model_fun p a o.op_name, ret)
              | _ -> None) pd.pd_members) algebras
  | _ -> None

(* Inside the body of a fun an expression computes; in the statement of a law the
   same `=` states. *)
let in_fun_body = ref false

(* A value crossing the wall of an internal place, an internal instance too:
   outside its house the place is not its carrier, and the diagnostic says so. *)
let house_hint (expected : ty) (actual : ty) : string =
  let hidden = function
    | TyUser u when Hashtbl.mem Surface_ast.internal_faces u
                    && Surface_ast.in_house_carrier u = None -> Some u
    | _ -> None in
  match hidden expected, hidden actual with
  | Some u, _ | None, Some u ->
      Printf.sprintf " (%s is internal: outside its house its values do not convert through its carrier, and come from its funs, and from its operations for an algebra)" u
  | None, None -> ""

(* A `+` between two values of text is their concatenation. *)
let record_text_concat (loc : location) : unit =
  Hashtbl.replace Surface_ast.text_concat_sites
    (loc.file, loc.start_line, loc.start_col, loc.end_line, loc.end_col) ()

(* A `+` whose operands wait for the type of a lambda parameter: the site is
   read once the check of the program has solved it. *)
let pending_text_concat : (location * ty) list ref = ref []

(* Type of a binop result, given operand types. *)
(* A truth value of Omega: the classifier, three-valued (G3). *)
let is_prop_ty (t : ty) : bool =
  match t with
  | TyPrim "proposition" | TyUser "Omega" | TyUser "proposition" -> true
  | _ -> false

let ty_of_binop (op : binop) (lhs : ty) (rhs : ty)
    (env : Tyenv.env) (ctx : Reduce.ctx) (loc : location) : ty tc_result =
  match algebra_operator env op lhs with
  | Some (target, ret) when Dispatcher.type_equal env ctx lhs rhs ->
      Hashtbl.replace Surface_ast.algebra_op_sites
        (loc.file, loc.start_line, loc.start_col, loc.end_line, loc.end_col) target;
      ok ret
  | _ ->
  let num = TyPrim "number" in
  let bool_t = TyPrim "boolean" in
  let txt = TyPrim "text" in
  let dur = TyPrim "duration" in
  let mon = TyPrim "money" in
  let is = Dispatcher.type_equal env ctx in
  match op with
  (* Arithmetic operators *)
  | OpAdd | OpSub | OpMul | OpDiv | OpMod ->
      if is lhs num && is rhs num then ok num
      (* a place of the program on number: its arithmetic, among its own values *)
      else if face_carrier lhs = Some "number" && is lhs rhs then ok lhs
      else if face_carrier lhs = Some "text" && is lhs rhs && op = OpAdd then
        (record_text_concat loc; ok lhs)
      else if is_int_prim_ty env ctx lhs && is lhs rhs then begin
        record_int_arith_site ~i64:(is_int64_ty env ctx lhs) op loc;
        ok lhs
      end
      else if is lhs dur && is rhs dur && (op = OpAdd || op = OpSub) then ok dur
      else if is lhs mon && is rhs mon && (op = OpAdd || op = OpSub) then ok mon
      else if is lhs txt && is rhs txt && op = OpAdd then
        (record_text_concat loc; ok txt)
      else err loc
        (Printf.sprintf
           "operator requires matching numeric/duration/money operands; got %s and %s%s"
           (Tyenv.ty_to_string lhs) (Tyenv.ty_to_string rhs) (house_hint lhs rhs))
  (* Comparison operators *)
  | OpLt | OpGt | OpLeq | OpGeq ->
      if is lhs rhs && (is lhs num || is lhs dur || is lhs mon
                        || is_int_prim_ty env ctx lhs
                        || face_carrier lhs = Some "number") then begin
        if is_int64_ty env ctx lhs then record_int_arith_site ~i64:true op loc;
        ok bool_t
      end
      else err loc
        (Printf.sprintf
           "comparison requires matching ordered operands; got %s and %s"
           (Tyenv.ty_to_string lhs) (Tyenv.ty_to_string rhs))
  | OpEq | OpNeq when !in_fun_body
                      && (match deref_lambda_unknown lhs, deref_lambda_unknown rhs with
                          | TyVar _, _ | _, TyVar _ -> true
                          | _ -> false) ->
      (* the type is known only at each call: comparing two values of it says
         nothing a generic function could mean for every type *)
      let v = match deref_lambda_unknown lhs, deref_lambda_unknown rhs with
        | TyVar v, _ | _, TyVar v -> v
        | _ -> assert false in
      err loc (Printf.sprintf
        "a value of the abstract type %s admits no operation: inside a generic function \
         it can only be passed on (its type is known only at each call)" v)
  | OpEq | OpNeq ->
      if is lhs rhs then begin
        if is_int64_ty env ctx lhs then record_int_arith_site ~i64:true op loc;
        ok bool_t
      end
      else err loc
        (Printf.sprintf
           "equality requires matching operand types; got %s and %s"
           (Tyenv.ty_to_string lhs) (Tyenv.ty_to_string rhs))
  (* Boolean operators *)
  | OpAnd | OpOr ->
      (* && and || are the operations of the algebra of Boolean: their
       * operands are Booleans and so is their result. On Omega the meet and
       * the join of Heyting are ∧ and ∨; a Number is no truth value. *)
      let word = if op = OpAnd then "&&" else "||" in
      let heyting = if op = OpAnd then "\xe2\x88\xa7" else "\xe2\x88\xa8" in
      let wrong t =
        if is_prop_ty t then
          Some (Printf.sprintf "`%s` is an operation of Boolean, and this operand is an Omega: \
                                on Omega it is written `%s`" word heyting)
        else if not (is t bool_t) then
          Some (Printf.sprintf "`%s` takes Booleans, and this operand is %s: compare it to make \
                                a Boolean (`x != 0`)" word (Tyenv.ty_to_string t))
        else None in
      (match wrong lhs, wrong rhs with
       | None, None -> ok bool_t
       | Some m, _ | None, Some m -> err loc m)

(* ─── Expression: infer ────────────────────────────────────────────── *)

(* The parameters of a lambda, with its unknown for each unannotated one. *)
let lambda_params_with_unknowns (params : (string * ty) list) (loc : location)
    : (string * ty) list =
  List.map (fun (n, t) ->
      if is_placeholder_ty t then (n, Ty_subst.lambda_unknown n loc) else (n, t))
    params

(* An error in the body of a lambda, read with the types its unannotated
   parameters have so far, asks for what would settle them. *)
let asks_annotation (params : (string * ty) list) (r : 'a tc_result) : 'a tc_result =
  match r with
  | Ok _ -> r
  | Error e ->
      let unannotated = List.filter_map (fun (n, t) ->
          match t with
          | TyMetaVar m when Ty_subst.is_lambda_unknown m ->
              Some (n, Tyenv.ty_to_string t)
          | _ -> None) params in
      if unannotated = [] then r
      else Error { e with err_msg = Printf.sprintf
        "%s; annotate the lambda parameter%s: %s"
        e.err_msg
        (if List.length unannotated > 1 then "s" else "")
        (String.concat ", " (List.map (fun (n, t) ->
           if String.starts_with ~prefix:"the unknown" t
           then Printf.sprintf "%s has no type yet" n
           else Printf.sprintf "%s was read as %s" n t)
           unannotated)) }

(* Reject a handle nested inside a handle: an inline reduction in the body of a
 * reduction or of a functor. They are static structures, not dynamic values built
 * from other morphisms.
 *
 * We do NOT traverse into functional ELam (those are fine: the body of a
 * functor may call any function). We only traverse the direct syntactic structure of
 * the handle body. *)
let rec contains_handle_lambda (e : expr) : string option =
  match e with
  | EReductionLam _ -> Some "reduction"
  | ELit _ | EVar _ -> None
  | EField (sub, _, _) -> contains_handle_lambda sub
  | EParen (sub, _) -> contains_handle_lambda sub
  | ENot (sub, _) -> contains_handle_lambda sub
  | EEscape (sub, _) -> contains_handle_lambda sub
  | EBinop (_, a, b, _) ->
      (match contains_handle_lambda a with
       | Some _ as r -> r
       | None -> contains_handle_lambda b)
  | EIfThenElse (c, t, el, _) ->
      (match contains_handle_lambda c with
       | Some _ as r -> r
       | None ->
           (match contains_handle_lambda t with
            | Some _ as r -> r
            | None -> contains_handle_lambda el))
  | ECall (_, args, _) ->
      List.fold_left (fun acc a ->
        match acc with Some _ -> acc | None -> contains_handle_lambda a
      ) None args
  | ENew (_, fas, _) | ENewIn (_, _, fas, _) ->
      List.fold_left (fun acc fa ->
        match acc with Some _ -> acc | None -> contains_handle_lambda fa.fa_value
      ) None fas
  | ELam (_, _body, _) ->
      (* A functional ELam: its body may contain arbitrary computation but no
       * other handle. For uniformity we still traverse it, since a `fun` that
       * returns a `move` or builds one dynamically is equally suspect. *)
      contains_handle_lambda _body
  | EComposeWith (h1, h2, _) ->
      (* A compose result is itself a composed handle; if it appears in the
       * body of an outer handle, it is suspect. Treat it as the presence of a
       * handle. *)
      (match contains_handle_lambda h1 with
       | Some _ as r -> r
       | None -> contains_handle_lambda h2)
  | _ -> None

let forbid_handle_in_body
    (outer_kind : string) (body : expr) (loc : location) : unit tc_result =
  match contains_handle_lambda body with
  | None -> ok ()
  | Some inner_kind ->
      err loc (Printf.sprintf
        "handle nesting not allowed: a lambda of type '%s' contains a \
         lambda of type '%s' in its body. Handle types (move/reduction/morph) \
         are static structures of the topos, not dynamic values. Workaround: \
         declare the handles at the top level and use a named fun for the \
         composition."
        outer_kind inner_kind)

(* Free value-variables of a surface expression, binder-aware. Used by the
   closed-morphism discipline to detect capture of an enclosing local. Binders
   that introduce value variables (lambda/handle parameters, path abstraction,
   HIT-elim branch binders) are subtracted, so a name bound *inside* the body
   is never reported. ECall callees are top-level names (not free value-vars),
   so they are not collected. Produce/spawn statement blocks are not descended
   into (conservative): this can only miss a capture, never invent one. *)
(* free_vars_expr is in Surface_ast, where Type_root reaches it too. *)

(* Forward reference: infer (this rec group) reaches the statement
   checker of the later group, for produce blocks in expression
   position. Initialized right after check_stmts is defined. *)
let produce_check_ref :
  (Tyenv.env -> Reduce.ctx -> stmt list -> ty option -> Tyenv.env tc_result) ref =
  ref (fun env _ _ _ -> ok env)

(* The element type of the block that emits: the type of the first emit of the nearest produce or
   spawn. Each block has its own, so an emit belongs to the block that encloses it, as a return
   belongs to its fun. None until the first emit: a produce with none keeps the number element,
   a spawn with none is refused. *)
let block_emit_ty : ty option ref = ref None

let with_emits (check : unit -> 'a) : 'a * ty option =
  let saved = !block_emit_ty in
  block_emit_ty := None;
  let r = check () in
  let emitted = !block_emit_ty in
  block_emit_ty := saved;
  (r, emitted)

let rec subst_dim_in_expr (i : string) (d : dim) (e : expr) : expr =
  let r = subst_dim_in_expr i d in
  match e with
  | EPathApp (q, DIVar j, loc) when j = i -> EPathApp (r q, d, loc)
  | EPathApp (q, dd, loc) -> EPathApp (r q, dd, loc)
  | EPathAbs (j, b, loc) ->
      if j = i then e else EPathAbs (j, r b, loc)
  | EApp (h, args, loc) -> EApp (r h, List.map r args, loc)
  | ECall (name, args, loc) -> ECall (name, List.map r args, loc)
  | EHITElim (motive, branches, scrutinee, loc) ->
      EHITElim (r motive,
        List.map (fun (name, pat, body) -> (name, pat, r body)) branches,
        r scrutinee, loc)
  | EHITConstr (ctor, args, loc) -> EHITConstr (ctor, List.map r args, loc)
  | ENew (name, fields, loc) ->
      ENew (name, List.map (fun fa -> { fa with fa_value = r fa.fa_value }) fields, loc)
  | ENewIn (name, space, fields, loc) ->
      ENewIn (name, space,
        List.map (fun fa -> { fa with fa_value = r fa.fa_value }) fields, loc)
  | EBinop (op, a, b, loc) -> EBinop (op, r a, r b, loc)
  | EParen (x, loc) -> EParen (r x, loc)
  | EField (x, field, loc) -> EField (r x, field, loc)
  | EIn (x, context, loc) -> EIn (r x, context, loc)
  | ERefl (x, loc) -> ERefl (r x, loc)
  | EPathBack (x, loc) -> EPathBack (r x, loc)
  | EPathThrough (x, f, loc) -> EPathThrough (r x, r f, loc)
  | EPair (a, b, loc) -> EPair (r a, r b, loc)
  | EFst (x, loc) -> EFst (r x, loc)
  | ESnd (x, loc) -> ESnd (r x, loc)
  | EJ (c, base, path, loc) -> EJ (r c, r base, r path, loc)
  | ENot (x, loc) -> ENot (r x, loc)
  | EEscape (x, loc) -> EEscape (r x, loc)
  | EIfThenElse (a, b, c, loc) -> EIfThenElse (r a, r b, r c, loc)
  | ELam (params, body, loc) -> ELam (params, r body, loc)
  | EReductionLam (params, body, place, loc) ->
      EReductionLam (params, r body, place, loc)
  | EComposeWith (a, b, loc) -> EComposeWith (r a, r b, loc)
  | ESpawn (count, body, loc) -> ESpawn (Option.map r count, body, loc)
  | (ELit _ | EVar _ | EWireTo _ | EProduce _ | EAll _) -> e

(* A spawn body runs in forked replicas, and it holds no store at any depth of its
   blocks: the walk goes through every block a statement holds. A produce is a new
   boundary, in either form, and a spawn in an expression too: each runs its own
   check, and what a produce declares it can write. *)
let rec first_assign_loc (ss : stmt list) : location option =
  List.find_map (function
    | SAssignBecomes (_, _, l) -> Some l
    | SProduce _ -> None
    | s -> List.find_map first_assign_loc (sub_stmts s)) ss

(* A produce is a value: a Stream or a Wire, lazy and memoized, identified by its
   content. A store into a cell declared outside it would make it impure: the effect
   fires when the stream is consumed, and two streams with the same content would no
   longer be the same value. It is the runST criterion: what a produce declares it
   can write, and nothing else, at any depth of its blocks.
   A name resolves to the declaration it sees where it is written, so a cell of a
   finished inner block is outside too. A produce held by a statement is a new
   boundary; one held by an expression of the body runs its own check.
   This fixes what a store can reach. A match binder and a lambda parameter are bound
   in an expression, and an expression holds statements only in a produce or a spawn
   (Surface_ast.sub_exprs), so a store that sees one targets a cell declared after it,
   in a block nested deeper, and the binder outlives that cell. *)
let outer_store_loc (body : stmt list) : location option =
  let rec in_block declared = function
    | [] -> None
    | SLet (x, _, _) :: rest -> in_block (x :: declared) rest
    | SAssignBecomes ((LVar x | LField (x, _)), _, l) :: rest ->
        if List.mem x declared then in_block declared rest else Some l
    | SProduce (b, _) :: rest ->
        (match in_block [] b with
         | Some _ as r -> r
         | None -> in_block declared rest)
    | s :: rest ->
        let inside = match s with
          | SForEvery (x, _, _, _) -> x :: declared
          | _ -> declared in
        (match List.find_map (in_block inside) (sub_stmts s) with
         | Some _ as r -> r
         | None -> in_block declared rest) in
  in_block [] body

let outer_store_msg =
  "a store into a cell declared outside the block is not supported inside a `produce` \
   block: a produce is a value, identified by its content, and the store would fire \
   when the stream is consumed. Declare the cell inside the block, or compute the \
   value before the block and bind it with `:=`."

(* A function declared `internal` in a place is part of how that place is
   built, not of what it offers: it is reachable from the funs of its own
   house and from nowhere else. The table maps each internal fun, by its
   qualified name, to its house; the house of the fun being checked is the
   other half of the rule. *)
let internal_homes : (string, string) Hashtbl.t = Hashtbl.create 16
let current_home : string option ref = ref None

let with_home (fn : fun_decl) (k : unit -> 'a) : 'a =
  let saved = !current_home and saved_house = !Surface_ast.open_house in
  current_home := fn.fn_home;
  Surface_ast.open_house := fn.fn_home;
  Fun.protect ~finally:(fun () ->
    current_home := saved; Surface_ast.open_house := saved_house) k

(* The collections of the Leech heap hold their keys and values as 64 bits
   in a node of its trie: which types fit is derived from their carrier — a
   scalar of 32 or 64 bits (Int32; Int64, Number, a LatticePoint), or a
   content-addressed handle (a Text), whose 64 bits name its content — never
   listed per type. The parameters each place puts in a node, by position. *)
let lattice_slots = [ ("XRelMap", [ (0, `Key); (1, `Value) ]);
                      ("XRelSet", [ (0, `Element) ]) ]

let slot_carrier (env : Tyenv.env) (t : ty) : Carrier.t option =
  let prim = match t with
    | TyPrim p -> Some p
    | TyUser n ->
        (match Hashtbl.find_opt Surface_ast.fusion_places n with
         | Some p -> Some p
         | None -> Hashtbl.find_opt Surface_ast.internal_faces n)
    | _ -> None in
  ignore env;
  match prim with
  | Some p -> Carrier.prim_carrier p
  | None -> None

(* The first parameter of a Leech-heap collection that does not fit a node,
   with why; None when every one fits (or is still open). *)
let slot_misfit (env : Tyenv.env) (t : ty) : string option =
  let found = ref None in
  ignore (Ty_subst.map_leaves (function
    | TyApp (n, args) when !found = None && List.mem_assoc n lattice_slots ->
        List.iter (fun (i, role) ->
          match List.nth_opt args i with
          | Some (TyPrim "unknown" | TyUser "unknown" | TyVar _ | TyMetaVar _) | None -> ()
          | Some a ->
              let fits = match slot_carrier env a with
                | Some (Carrier.Scalar w) -> List.mem (Carrier.scalar_bits w) [32; 64]
                | Some (Carrier.Handle _) -> true
                | _ -> false in
              if not fits && !found = None then
                found := Some (Printf.sprintf
                  "%s<…>: %s does not fit a node of the Leech heap — by its \
                   carrier, a %s is a scalar of 32 or 64 bits or a content \
                   handle, and %s is not"
                  n (Tyenv.ty_to_string a)
                  (match role with `Key -> "key" | `Value -> "value" | `Element -> "element")
                  (Tyenv.ty_to_string a)))
                (List.assoc n lattice_slots);
        None
    | _ -> None) t);
  !found

(* The arms of a named sum at a type: `Lookup<Int64>` has the arms of Lookup
   with V := Int64; a generic sum named without arguments has its parameters
   open. *)
let named_sum_instance (env : Tyenv.env) (t : ty) : (string * variant list) option =
  let inst n args =
    match Tyenv.lookup_named_sum env n with
    | None -> None
    | Some vs ->
        let ps = Tyenv.named_sum_params env n in
        let args = if List.length args = List.length ps then args
                   else List.map (fun _ -> TyPrim "unknown") ps in
        let m = List.combine ps args in
        Some (n, List.map (fun v ->
          { v with v_args = List.map (Ty_subst.subst_type_vars m) v.v_args }) vs) in
  match t with
  | TyApp (n, args) -> inst n args
  | TyUser n -> inst n []
  | _ -> None

(* A named sum as a type: Name<args> for a generic one, Name otherwise. *)
let named_sum_ty (env : Tyenv.env) (n : string) (args : ty list) : ty =
  if Tyenv.named_sum_params env n = [] then TyUser n else TyApp (n, args)

(* Resolve the point-constructor signature of an inductive from the scrutinee's
   type: a declared sum (`TySum`/`TySumIn`), a named `inductive T = ...` (via
   lookup_named_sum), or a builtin HIT. `pc_result` is the scrutinee type itself.
   Shared by the hit_elim inference arm and the dependent-elimination check. *)
let arms_signature_of (env : Tyenv.env) (x_ty : ty)
    : (string * Hit_env.hit_signature) option =
  let sig_of_variants name variants =
    let points =
      List.map
        (fun variant ->
           let params =
             List.mapi (fun i ty -> (Printf.sprintf "arg%d" i, ty)) variant.v_args
           in
           { Hit_env.pc_name = variant.v_name; pc_params = params;
             pc_result = x_ty })
        variants
    in
    (name,
     { Hit_env.hit_name = name; hit_type_params = [];
       hit_points = points; hit_paths = [] })
  in
  match x_ty with
  | TySum variants | TySumIn (variants, _) ->
      Some (sig_of_variants (Tyenv.type_tag x_ty) variants)
  | TyApp _ ->
      Option.map (fun (n, vs) -> sig_of_variants n vs) (named_sum_instance env x_ty)
  | TyPrim n | TyPrimIn (n, _) | TyUser n ->
      (* a fused prim eliminates through its declared face: match on a
         `boolean` scrutinee sees Boolean's arms tt/ff *)
      let n = match Hashtbl.find_opt Surface_ast.fusion_of_prim n with
        | Some face -> face | None -> n in
      (match named_sum_instance env (TyUser n) with
       | Some (_, variants) -> Some (sig_of_variants n variants)
       | None ->
           Option.map (fun sig_ -> (n, sig_))
             (Hit_env.lookup !Hit_env.registry n))
  | _ -> None

(* The signature of a scrutinee, with the cells of a place whose laws are cells. *)
let hit_signature_of (env : Tyenv.env) (x_ty : ty) : (string * Hit_env.hit_signature) option =
  Option.map (fun ((name, sig_) as whole) ->
      match Hit_env.lookup !Hit_env.registry name with
      | Some d when Tyenv.lookup_named_sum env name <> None ->
          (name, { sig_ with Hit_env.hit_paths = d.Hit_env.hit_paths;
                             hit_type_params = d.Hit_env.hit_type_params })
      | _ -> whole) (arms_signature_of env x_ty)

(* The names an expression speaks of, the funs it calls among them: a binder with
   one of these names around the expression would capture it. *)
let names_in_expr (e : expr) : string list =
  let names = ref [] in
  ignore (Method_sugar.map_expr (function
      | EVar (n, _) | ECall (n, _, _) -> names := n :: !names; None
      | _ -> None) e);
  !names

let renamed_binder = Dispatcher.fresh_binder

(* Substitute the surface variable [xv] by the expression [repl] inside a type,
   reaching the term endpoints a dependent type carries (`TyTermExpr`). This is
   how the expected type P(x) becomes P[x := ctor] per branch in the dependent
   eliminator, and how the type of a call speaks of its arguments.

   Substitution under a binder: a binder named [xv] hides it, and a binder [repl]
   speaks of takes a new name, so [repl] means what it meant where it was written.
   The dimension of a walk is not among these binders: dimensions and terms are
   two kinds of names. *)
let rec subst_evar_in_ty (xv : string) (repl : expr) (t : ty) : ty =
  let r = subst_evar_in_ty xv repl in
  let rt = function
    | TyTermExpr ex -> TyTermExpr (subst_evar_in_term xv repl ex) in
  let under v c =
    if String.equal v xv then (v, c)
    else if List.mem v (names_in_expr repl) then
      let v' = renamed_binder v in
      (v', r (subst_evar_in_ty v (EVar (v', dummy_loc)) c))
    else (v, r c) in
  match deref_lambda_unknown t with
  | TyId (a, x, y) -> TyId (r a, rt x, rt y)
  | TyEl c -> TyEl (rt c)
  | TyArrow (a, b) -> TyArrow (r a, r b)
  | TyPi (v, d, c) -> let v', c' = under v c in TyPi (v', r d, c')
  | TySigma (v, d, c) -> let v', c' = under v c in TySigma (v', r d, c')
  | TyPathP ((i, a), x, y) -> TyPathP ((i, r a), rt x, rt y)
  | t -> t

and subst_evar_in_term (xv : string) (repl : expr) (e : expr) : expr =
  let go = subst_evar_in_term xv repl in
  let under names body =
    if List.mem xv names then (Fun.id, body)
    else
      let spoken = names_in_expr repl in
      let fresh = List.filter_map (fun n ->
          if List.mem n spoken then Some (n, renamed_binder n) else None) names in
      let body = List.fold_left (fun b (n, f) ->
          subst_evar_in_term n (EVar (f, dummy_loc)) b) body fresh in
      ((fun n -> Option.value (List.assoc_opt n fresh) ~default:n), go body) in
  (* A parameter is renamed in the body only. The types of the parameters are substituted, but
     they do not follow the renaming or the hiding of an earlier parameter: a lambda with
     dependent parameters inside an endpoint can still capture. *)
  let lam ps b =
    let name, b' = under (List.map fst ps) b in
    (List.map (fun (p, t) -> (name p, subst_evar_in_ty xv repl t)) ps, b') in
  let pat name = function
    | PatVars vs -> PatVars (List.map name vs)
    | PatWitness w -> PatWitness (name w)
    | PatFields fs -> PatFields (List.map (fun (f, b) -> (f, name b)) fs) in
  Method_sugar.map_expr (function
      | EVar (n, _) when String.equal n xv -> Some repl
      (* a parameter that is a function, called *)
      | ECall (n, args, l) when String.equal n xv ->
          let args' = List.map go args in
          Some (match repl with
              | EVar (f, _) -> ECall (f, args', l)
              | _ -> EApp (repl, args', l))
      | EHITElim (m, branches, x, l) ->
          Some (EHITElim (go m,
                          List.map (fun (c, p, b) ->
                              let name, b' = under (pat_bound_names p) b in
                              (c, pat name p, b')) branches,
                          go x, l))
      | ELam (ps, b, l) -> let ps', b' = lam ps b in Some (ELam (ps', b', l))
      | EReductionLam (ps, b, o, l) ->
          let ps', b' = lam ps b in Some (EReductionLam (ps', b', o, l))
      | _ -> None) e

(* ─── Dependent fields ──────────────────────────────────────────────
   The fields of a place are a telescope: the type of a field may name the
   fields before it. A point is checked with the values given in place of
   those names; the type of a field read off a point names the fields of that
   same point. *)

(* The names a type speaks of in its terms. *)
let rec names_in_ty (t : ty) : string list =
  let tm = function TyTermExpr e -> names_in_expr e in
  match t with
  | TyId (a, x, y) -> names_in_ty a @ tm x @ tm y
  | TyEl c -> tm c
  | TyPathP ((_, a), x, y) -> names_in_ty a @ tm x @ tm y
  | TyPi (v, a, b) | TySigma (v, a, b) ->
      names_in_ty a @ List.filter (fun n -> n <> v) (names_in_ty b)
  | TyArrow (a, b) -> names_in_ty a @ names_in_ty b
  | TyApp (_, args) -> List.concat_map names_in_ty args
  | _ -> []

(* The type of a field, with the fields before it read as the given terms. *)
let read_prior_fields (prior : (string * expr) list) (t : ty) : ty =
  (* all at once: each name first becomes a hole of its own, then every hole
     its value, so a value that speaks of a name of a field is not read again *)
  let hole n = "__prior_field__" ^ n in
  let t = List.fold_left (fun t (n, _) ->
      subst_evar_in_ty n (EVar (hole n, dummy_loc)) t) t prior in
  List.fold_left (fun t (n, e) -> subst_evar_in_ty (hole n) e t) t prior

(* The fields of a place, in the order they are written. *)
let place_fields (pd : place_decl) : field_decl list =
  List.filter_map (function FoField f -> Some f | _ -> None) pd.pd_members

(* The fields written before the field [name]. *)
let fields_before (pd : place_decl) (name : string) : string list =
  let rec go acc = function
    | [] -> List.rev acc
    | (f : field_decl) :: _ when f.fd_name = name -> List.rev acc
    | f :: rest -> go (f.fd_name :: acc) rest in
  go [] (place_fields pd)

(* An arm over its binders, as a term the kernel computes on. Its sites are its own: a site records
   what stands there. *)
let refined_sites = ref 0
let arm_as_term (ctor : string) (vars : string list) (loc : location) : expr =
  let own () =
    incr refined_sites;
    { loc with start_line = - !refined_sites } in
  if vars = [] then EVar (ctor, own ())
  else begin
    let l = own () in
    Hashtbl.replace arrow_sites (l.file, l.start_line, l.start_col, ctor) Inject;
    ECall (ctor, List.map (fun n -> EVar (n, own ())) vars, l)
  end

(* A type in the signature of a fun, at a call: wherever it speaks of a parameter, a path or a
   product of paths at any depth, the arguments stand in their place, all at once, since an
   argument may name another parameter. *)
let instantiate_at_arguments (params : (string * ty) list) (args : expr list) (t : ty) : ty =
  if List.length params <> List.length args then t
  else
    let held = List.mapi (fun i (p, _) -> (p, Printf.sprintf "__arg_%d" i)) params in
    let t = List.fold_left (fun acc (p, h) ->
        subst_evar_in_ty p (EVar (h, dummy_loc)) acc) t held in
    List.fold_left2 (fun acc (_, h) a -> subst_evar_in_ty h a acc) t held args

(* Does the type refer to [xv] at a term endpoint? Only then is the expected type
   a genuine motive that varies with the scrutinee, so the dependent check is
   warranted (otherwise the ordinary constant-motive path applies unchanged). *)
let rec ty_mentions_evar (xv : string) (t : ty) : bool =
  let in_tt = function TyTermExpr ex -> List.mem xv (free_vars_expr ex) in
  match deref_lambda_unknown t with
  | TyId (a, x, y) -> ty_mentions_evar xv a || in_tt x || in_tt y
  | TyEl c -> in_tt c
  | TyArrow (a, b) -> ty_mentions_evar xv a || ty_mentions_evar xv b
  | TyPi (v, d, c) ->
      ty_mentions_evar xv d || (not (String.equal v xv) && ty_mentions_evar xv c)
  | TySigma (v, d, c) ->
      ty_mentions_evar xv d || (not (String.equal v xv) && ty_mentions_evar xv c)
  | TyPathP ((_, a), x, y) -> ty_mentions_evar xv a || in_tt x || in_tt y
  | _ -> false

(* The context of a branch of a match. Dependent elimination on the context: when
   the scrutinee is a variable x, in the branch of an arm the arm stands for x in
   the type of every other variable that mentions x, and in the type the branch
   must have (the function returned here); a path over x becomes a path over the
   arm, which the kernel reduces. A wildcard has no arm, and neither has a scrutinee
   that is not a variable: nothing is refined.

   A binder of the branch is a new variable. A name it hides in a type that stays
   in scope is the outer variable, so the outer variable keeps its type under a
   name of its own: the types of the branch do not capture it. *)
let hidden_outer_vars = ref 0

let branch_context (env : Tyenv.env) (x : expr) (arm : (string * string list) option)
    (binders : string list) (loc : location) : Tyenv.env * (ty -> ty) =
  let vars = env.Tyenv.vars in
  let scrutinee = match x with
    | EVar (xv, _) when List.mem_assoc xv vars -> Some xv
    | _ -> None in
  let hidden = List.filter_map (fun b ->
      if b = "_" || Some b = scrutinee || not (List.mem_assoc b vars) then None
      else begin
        incr hidden_outer_vars;
        Some (b, Printf.sprintf "__outer_%s_%d" b !hidden_outer_vars)
      end) (List.sort_uniq compare binders) in
  let rename t = List.fold_left (fun t (b, outer) ->
      if ty_mentions_evar b t then subst_evar_in_ty b (EVar (outer, loc)) t else t)
      t hidden in
  (* the arm is built once, and only when a type speaks of it *)
  let arm_term = lazy (match arm with
      | Some ("true", _) -> ELit (LitBool true, loc)
      | Some ("false", _) -> ELit (LitBool false, loc)
      | Some (ctor, vs) -> arm_as_term ctor vs loc
      | None -> assert false) in
  let refine t =
    let t = rename t in
    match scrutinee, arm with
    | Some xv, Some _ when ty_mentions_evar xv t ->
        subst_evar_in_ty xv (Lazy.force arm_term) t
    | _ -> t in
  let refines_context = match scrutinee, arm with
    | Some xv, Some _ -> List.exists (fun (y, t) -> y <> xv && ty_mentions_evar xv t) vars
    | _ -> false in
  if hidden = [] && not refines_context then (env, refine)
  else
    let kept = List.map (fun (b, outer) -> (outer, rename (List.assoc b vars))) hidden in
    let refined = List.map (fun (y, t) ->
        (* the scrutinee keeps its own type *)
        (y, if Some y = scrutinee then rename t else refine t)) vars in
    ({ env with Tyenv.vars = kept @ refined }, refine)

(* The branches of a match are a cocone under the diagram of the place: a leg from each arm to the
   fibre of the motive, a square over each cell between two arms. The match is the one arrow the
   cocone corresponds to, so it exists only when the cocone factors through the universal cell of
   the place, every triangle verified, arrow by arrow (Catt_r_yon.factor_from). A constant motive
   is the case of a fibre that does not vary: the judgment is one for every match.

   A cell whose ends are not two arms (a cell between paths, a cell between any two points of a
   truncation) is attached along its own boundary: it has no arrow between objects of the diagram,
   and it enters as a generator of its own, with the branch as its leg. Whether the branch respects
   the boundary is judged at the branch, by conversion.

   `_` gives the leg of every arm with no branch before it, and with [wild_cells] the component of
   every cell too. A component is one: two branches for one constructor, or a branch after the `_`
   that already gave its leg, are two legs of one object; a `_` with nothing left to give is a leg
   of no object. None of the three is a cocone. *)
let certify_dependent_cone ~(wild_cells : bool) (hname : string) (sig_ : Hit_env.hit_signature)
    (branches : string list) : bool =
  let open Catt_r_yon in
  let head e = match e with
    | EVar (n, _) | ECall (n, _, _) -> Some n
    | _ -> None in
  let arms = List.map (fun (p : Hit_env.point_constructor) -> p.pc_name) sig_.Hit_env.hit_points in
  let (cells, attached) = List.partition_map (fun (c : Hit_env.path_constructor) ->
      match head c.hpc_left, head c.hpc_right with
      | Some s, Some t when List.mem s arms && List.mem t arms -> Left (c.hpc_name, s, t)
      | _ -> Right c.hpc_name) sig_.Hit_env.hit_paths in
  let objects = arms @ attached in
  let diagram = List.map (fun p -> (p, CellStar)) objects
                @ List.map (fun (c, s, t) -> (c, CellArr (TmVar s, TmVar t, CellStar))) cells in
  let fibre = TmVar ("__fibre_" ^ hname) in
  (* the components, in the order they are written: a constructor and the branch that gives it *)
  let covered seen =
    List.filter (fun c -> not (List.mem c seen)) (if wild_cells then objects @ List.map (fun (c, _, _) -> c) cells else arms) in
  let rec components seen = function
    | [] -> []
    | "_" :: rest ->
        let given = match covered seen with [] -> ["_"] | cs -> cs in
        List.map (fun c -> (c, TmVar "__branch__")) given @ components (given @ seen) rest
    | c :: rest -> (c, TmVar ("__branch_" ^ c)) :: components (c :: seen) rest in
  let given = components [] branches in
  let square c = List.find_opt (fun (n, _, _) -> n = c) cells in
  let branch c = Option.value (List.assoc_opt c given) ~default:(TmVar "") in
  let cocone = {
    apex = fibre;
    legs = List.filter_map (fun (p, b) ->
        if square p = None then Some (p, b, CellArr (TmVar p, fibre, CellStar)) else None) given;
    squares = List.filter_map (fun (c, b) ->
        Option.map (fun (_, s, t) ->
            (c, b, CellArr (compose (TmVar s) (TmVar t) fibre (TmVar c) (branch t),
                            branch s, CellArr (TmVar s, fibre, CellStar)))) (square c)) given } in
  match factor_from (universal_colimit_cell diagram (TmVar hname)) cocone with
  | Some _ -> true
  | None -> false

(* The one judgment on the branches of a match. A cocone that does not factor is refused with the
   constructors that have no component; [refusal] gives the words of the form that reads them. *)
let judge_branches ?(wild_cells = true) ?(cells_first = false) (hname : string)
    (sig_ : Hit_env.hit_signature) (branches : (string * _ * expr) list) (loc : location)
    (refusal : string -> string) : unit tc_result =
  let given = List.map (fun (n, _, _) -> n) branches in
  if certify_dependent_cone ~wild_cells hname sig_ given then ok ()
  else
    let absent = Hit_env.missing_constructors sig_ given in
    let is_cell n = List.exists (fun c -> c.Hit_env.hpc_name = n) sig_.Hit_env.hit_paths in
    let (cells, arms) = List.partition is_cell absent in
    let arms = if List.mem "_" given then [] else arms in
    let rec doubled seen = function
      | [] -> None
      | c :: rest -> if List.mem c seen then Some c else doubled (c :: seen) rest in
    let rec after_wildcard = function
      | [] -> None
      | "_" :: c :: _ -> Some c
      | _ :: rest -> after_wildcard rest in
    match (if cells_first then cells @ arms else arms @ cells) with
    | [] when doubled [] given <> None ->
        err loc (Printf.sprintf "match: two branches for %s: a constructor has one branch"
          (Option.get (doubled [] given)))
    | [] when after_wildcard given <> None ->
        err loc (Printf.sprintf "match: the branch %s is written after `_`, and no value reaches it"
          (Option.get (after_wildcard given)))
    | [] when List.mem "_" given ->
        err loc "match: `_` has no constructor left, and no value reaches it"
    | [] -> err loc "match: the branch cone does not factor through the \
                     inductive's universal cell (malformed dependent cocone)"
    | names -> err loc (refusal (String.concat ", " names))

(* The mobility of a closure over a cell (Harper ch. 31, 34, 41; Turbak
   ch. 16, 18). A local reassigned with `=`, and a cell declared `mut`,
   belong to the activation that creates them: both are freed when it returns
   (space_mark/space_reset). A lambda that mentions such a cell captures its
   HANDLE, not its value, so the closure lives in the fibre over this
   activation's world. Leaving the activation is a transport to another world,
   defined only for MOBILE values (Harper 34.6d: "the type returned by a
   declaration must be mobile"; Turbak's letregion: the region must not occur in
   what survives). The judgment has two parts, and a value is stopped only when
   both hold: its type is not mobile (a value of a mobile type cannot carry a
   closure, so `return g(1)` at `Number` is untouched), and it carries something
   of this activation.

   The analysis is flow-insensitive and syntax-total, so it never judges "does
   not escape" a value that escapes:
   - every binding of the function (`x := e`, `=`, at any depth, loops
     included) is recorded during checking and closed under a fixpoint at the
     end, so a cell assigned after the `return` that reads it is still seen;
   - the walks below match every expression and statement form with no
     wildcard: a new form fails to compile here until it is classified;
   - the walks of a value (mob_mentions, mob_carries) do not subtract the
     binders inside it (match patterns, `for every`): that can only make more
     names count, never fewer. What such a binder holds comes from its scrutinee
     or its collection, which the same walk visits.
   The escape sites are: `return` and the implicit tail (leaving the call), a
   store into a cell (`c <- e`), and the wire (`Wire.send*`, a call to a
   function imported from another Space). At a store or on the wire the
   function's own parameters of non-mobile type count too, since a closure
   that came in from a caller carries the caller's cells.

   The activation is the outermost block, and the same judgment holds at every
   block: a cell lives as long as the block that declares it, so a store is a
   transport into the world of its target, and it is defined only for what
   carries no cell of a block nested deeper than the target (Turbak's letregion,
   with a region for each block). This part knows the scopes of the statements:
   `x := e` and the binder of a loop are declarations, and at a store a name
   stands for the declaration it resolves to there, so a shadowing declaration
   or a same-named cell of a sibling block is another cell. The binders of a
   match and the parameters of a lambda are not declarations here: a store they
   are visible at targets a cell they outlive (outer_store_loc says why). Inside
   the value of a store the walks do not subtract the binders of a match, as
   above, and a binder that shadows a cell counts as the cell.
   An element of a stream outlives every cell: the stream is a value, and it
   can be consumed after any block is gone. *)
(* the cells of the body, and those written in the producers it holds, by name *)
let mob_cells : Desugar.V1SS.t ref = ref Desugar.V1SS.empty
let mob_params : string list ref = ref []
(* every binding: (name, its type is mobile, the value bound) *)
let mob_binds : (string * bool * expr) list ref = ref []
(* every escape site: (is a store or the wire, the type is mobile, value, loc) *)
let mob_sites : (bool * bool * expr * location) list ref = ref []
(* every write into a named cell: (cell, the type is mobile, value, loc) *)
let mob_stores : (string * bool * expr * location) list ref = ref []

(* A declaration, and the depth of the block that holds it. *)
type mob_decl = { md_id : int; md_depth : int; md_cell : bool }
type mob_scope_names = (string * mob_decl) list
let mob_depth = ref 0
let mob_scope : mob_scope_names ref = ref []
let mob_decls = ref 0
(* every binding of a declaration, with the names visible where it is written *)
let mob_scoped_binds : (mob_decl * bool * expr * mob_scope_names) list ref = ref []
(* every assignment: (target, depth of its block, the type is mobile, value,
   the names visible, loc) *)
let mob_assigns : (string * int * bool * expr * mob_scope_names * location) list ref = ref []
(* every element of a stream: (the type is mobile, value, the names visible, loc) *)
let mob_emits : (bool * expr * mob_scope_names * location) list ref = ref []

(* The cells written in the producers that [ss] holds, in either form. *)
let rec mob_producer_cells acc (ss : stmt list) : Desugar.V1SS.t =
  List.fold_left (fun acc s ->
    let acc = List.fold_left mob_producer_cells_expr acc (stmt_exprs s) in
    match s with
    | SProduce (b, _) -> mob_producer_cells (Desugar.v1_targets_stmts acc b) b
    | _ -> List.fold_left mob_producer_cells acc (sub_stmts s)) acc ss
and mob_producer_cells_expr acc (e : expr) : Desugar.V1SS.t =
  let es, blocks = sub_exprs e in
  let acc = List.fold_left mob_producer_cells_expr acc es in
  List.fold_left (fun acc b ->
    mob_producer_cells (Desugar.v1_targets_stmts acc b) b) acc blocks

let mob_lam (e : expr) : ((string * ty) list * expr) option =
  match e with
  | ELam (ps, b, _) | EReductionLam (ps, b, _, _) -> Some (ps, b)
  | _ -> None

(* Only `mut x := e` declares a cell. A store into anything else (a parameter, a value)
   is refused by its own rule, and it makes no cell of its target. *)
let mob_mut_site (l : location) : bool =
  Hashtbl.mem Surface_ast.mut_sites (l.file, l.start_line, l.start_col)

(* A declaration seen by the walk below: what it is, how many produces hold it, and
   whether it is a cell that is stored into. *)
type mob_origin =
  | Mob_declared of location            (* where it is written in the source *)
  | Mob_param of int                    (* a parameter of the function, by position *)
  | Mob_lam_param of int * ty           (* a parameter of a lambda, by position *)
type mob_held = { mh_origin : mob_origin; mh_depth : int; mutable mh_written : bool }

(* A call in the body: its callee (none for a function value, known only when it
   runs), its arguments, the names visible, and where it is. *)
type mob_call = {
  mc_callee : string option;
  mc_args : expr list;
  mc_names : (string * mob_held) list;
  mc_loc : location;
}

(* What the walk of a body sees: the names read inside a produce and declared outside
   it, each resolved to its declaration; the calls; the names read as values, which
   may name a function. A lambda parameter and a match binder hide what they
   shadow. *)
let mob_walk_body (params : string list) (body : stmt list)
    : (string * mob_held * location) list * mob_call list * string list =
  let reads = ref [] and calls = ref [] and values = ref [] in
  let held origin depth = { mh_origin = origin; mh_depth = depth; mh_written = false } in
  let hide xs names = List.filter (fun (y, _) -> not (List.mem y xs)) names in
  let read depth names x loc =
    match List.assoc_opt x names with
    | Some h when h.mh_depth < depth -> reads := (x, h, loc) :: !reads
    | _ -> () in
  let call names callee args loc =
    calls := { mc_callee = callee; mc_args = args; mc_names = names; mc_loc = loc } :: !calls in
  let named names n = if List.mem_assoc n names then None else Some n in
  let rec block depth names ss = List.fold_left (stmt depth) names ss
  and stmt depth names s =
    match s with
    | SLet (x, e, l) -> expr depth names e; (x, held (Mob_declared l) depth) :: names
    | SProduce (b, _) -> ignore (block (depth + 1) names b); names
    | SForEvery (x, e, b, l) ->
        expr depth names e;
        ignore (block depth ((x, held (Mob_declared l) depth) :: names) b);
        names
    | _ ->
        (match s with
         | SAssignBecomes (LVar x, _, _) ->
             (match List.assoc_opt x names with
              | Some ({ mh_origin = Mob_declared l; _ } as h) when mob_mut_site l ->
                  h.mh_written <- true
              | _ -> ())
         | SCall (n, args, l) ->
             read depth names n l;
             call names (named names n) args l
         | _ -> ());
        List.iter (expr depth names) (stmt_exprs s);
        List.iter (fun b -> ignore (block depth names b)) (sub_stmts s);
        names
  and expr depth names e =
    match e, mob_lam e with
    | _, Some (ps, b) ->
        let own = List.mapi (fun i (p, t) -> (p, held (Mob_lam_param (i, t)) depth)) ps in
        expr depth (own @ hide (List.map fst ps) names) b
    | EVar (x, l), _ ->
        read depth names x l;
        if not (List.mem_assoc x names) then values := x :: !values
    | ECall (n, args, l), _ ->
        read depth names n l;
        call names (named names n) args l;
        List.iter (expr depth names) args
    | EApp (f, args, l), _ ->
        expr depth names f;
        call names (match f with EVar (x, _) -> named names x | _ -> None) args l;
        List.iter (expr depth names) args
    | EProduce (b, _), _ -> ignore (block (depth + 1) names b)
    | EHITElim (c, branches, x, _), _ ->
        expr depth names c;
        expr depth names x;
        List.iter (fun (_, p, b) -> expr depth (hide (Desugar.v1_pat_names p) names) b) branches
    | _ ->
        let es, blocks = sub_exprs e in
        List.iter (expr depth names) es;
        List.iter (fun b -> ignore (block depth names b)) blocks in
  ignore (block 0 (List.mapi (fun i p -> (p, held (Mob_param i) 0)) params) body);
  (List.rev !reads, List.rev !calls, !values)

let mob_outer_reads : (string * mob_held * location) list ref = ref []
let mob_calls : mob_call list ref = ref []
let mob_value_names : string list ref = ref []
let mob_fn_params : string list ref = ref []
(* the declaration the checker made for the source position of a binding *)
let mob_decl_at : (location, mob_decl) Hashtbl.t = Hashtbl.create 16

(* A parameter is an arrow into the body of a function, and what it reads inside a
   produce depends on what the caller passes: the type does not say what a closure
   captures. So the verdict on a closure over a cell that enters through a parameter
   is taken on the whole program, once every body has been seen. Each body leaves its
   facts here; [Mob_value] stands for a function known only as a value, whichever it
   is: a lambda, or a function named where it is not called. *)
type mob_target = Mob_fun of string | Mob_value
type mob_fact =
  | Mob_reads of mob_target * int
      (* this parameter is read inside a produce *)
  | Mob_passes of mob_target * int * mob_target * int
      (* the argument at this position of a call holds this parameter *)
  | Mob_is_value of string
      (* this name is read as a value, not called *)
  | Mob_gets_closure of mob_target * int * location
      (* the argument at this position of a call holds a closure over a cell *)
let mob_facts : mob_fact list ref = ref []
let mob_escaping : string list ref = ref []

let rec mob_kids (e : expr) : expr list =
  match e with
  | ELit _ | EVar _ | EWireTo _ | EAll _ -> []
  | EField (o, _, _) | EParen (o, _) | ENot (o, _) | EEscape (o, _) | EIn (o, _, _) | ERefl (o, _) | EPathBack (o, _)
  | EFst (o, _) | ESnd (o, _) | EPathApp (o, _, _) | EPathAbs (_, o, _) -> [o]
  | ECall (_, a, _) | EHITConstr (_, a, _) -> a
  | EApp (f, a, _) -> f :: a
  | EHITElim (c, br, x, _) -> c :: x :: List.map (fun (_, _, b) -> b) br
  | EProduce (b, _) -> mob_stmts_kids b
  | ESpawn (n, b, _) -> Option.to_list n @ mob_stmts_kids b
  | ENew (_, fas, _) | ENewIn (_, _, fas, _) -> List.map (fun fa -> fa.fa_value) fas
  | EBinop (_, a, b, _) | EPair (a, b, _) | EPathThrough (a, b, _) | EComposeWith (a, b, _) -> [a; b]
  | EJ (a, b, c, _) | EIfThenElse (a, b, c, _) -> [a; b; c]
  | ELam (_, b, _) | EReductionLam (_, b, _, _) -> [b]
and mob_stmts_kids (ss : stmt list) : expr list = List.concat_map mob_stmt_kids ss
and mob_stmt_kids (s : stmt) : expr list =
  match s with
  | SLet (_, e, _) | SReturn (e, _) | SEmit (e, _) -> [e]
  | SAssignHolds (_, e, _) | SAssignBecomes (_, e, _) -> [e]
  | SCall (n, a, l) -> [ECall (n, a, l)]
  | SNew (_, fas, _) | SNewIn (_, _, fas, _) -> List.map (fun fa -> fa.fa_value) fas
  | SWhen (c, b, elifs, oth, _) ->
      c :: mob_stmts_kids b
      @ List.concat_map (fun (c, b) -> c :: mob_stmts_kids b) elifs
      @ (match oth with Some o -> mob_stmts_kids o | None -> [])
  | SForEvery (_, e, b, _) | SIter (e, b, _)
  | SWhile (e, b, _) -> e :: mob_stmts_kids b
  | SForever (b, _) | SProduce (b, _) -> mob_stmts_kids b
  | SScope (b, e, _) -> mob_stmts_kids b @ [e]
  | SForces (_, c, b, _) -> c :: mob_stmts_kids b
  | SDrop _ -> []

(* τ mobile: no arrow, no cell, no handle and no unknown anywhere in the
   value's shape (fields, arm payloads, the base a `this <` inherits from). A
   named type that is not a declared place, such as the cell type `Space`, is
   not mobile. *)
let ty_mobile (env : Tyenv.env) (t : ty) : bool =
  let rec go seen t =
    match t with
    | TyPrim "unknown" | TyUser "unknown" -> false
    | TyPrim _ | TyPrimIn _ | TyHeytInt _ -> true
    | TyApp ("List", [x]) | TyChannel x -> go seen x
    | TyMap (k, v) -> go seen k && go seen v
    | TyApp (p, args) -> go seen (TyUser p) && List.for_all (go seen) args
    | TySum vs | TySumIn (vs, _) -> List.for_all (fun v -> List.for_all (go seen) v.v_args) vs
    | TyUser p when List.mem p seen -> true
    | TyUser p when List.mem p Stdlib_runtime.process_local_places -> false
    | TyUser p ->
        (match Tyenv.lookup_place env p with
         | None -> false
         | Some pd ->
             let seen = p :: seen in
             List.for_all (function FoField f -> go seen f.fd_ty | _ -> true) pd.pd_members
             && List.for_all (fun v ->
                  List.for_all (go seen) v.v_args
                  && (match Tyenv.lookup_place env v.v_name with
                      | Some _ -> go seen (TyUser v.v_name) | None -> true)) pd.pd_arms
             && (match pd.pd_subcontains with
                 | Some b -> go seen (TyUser b) | None -> true))
    | _ -> false
  in
  go [] t

(* A call that makes a cell of this activation, and the cell operations. *)
let mob_allocates (n : string) : bool =
  List.mem n ["__cell_make"]
let mob_reads (n : string) : bool = List.mem n ["__cell_get"]
let mob_writes (n : string) : bool = List.mem n ["__cell_set"]

(* The cells this activation OWNS: locals bound only ever to a fresh cell.
   Reading one yields its contents, a name of its own ("h#"); writing one is a
   binding of those contents, not an escape. Set by mob_finish. *)
let mob_owned : (string -> bool) ref = ref (fun _ -> false)
let mob_contents (h : string) : string = h ^ "#"

(* Does a free occurrence of a name satisfying [s] appear in [e]? *)
let rec mob_mentions (s : string -> bool) (bound : string list) (e : expr) : bool =
  match e with
  | EVar (x, _) -> not (List.mem x bound) && s x
  | ECall (n, a, _) ->
      (not (List.mem n bound) && s n) || List.exists (mob_mentions s bound) a
  | _ ->
      (match mob_lam e with
       | Some (ps, b) -> mob_mentions s (List.map fst ps @ bound) b
       | None -> List.exists (mob_mentions s bound) (mob_kids e))

(* Does [e] carry something of this activation, given the names [s] already
   known to? Outside a lambda a cell occurrence is a read (a value); inside one
   it is a captured handle. *)
let rec mob_carries_over (cell : string -> bool) (s : string -> bool) (e : expr) : bool =
  let carries = mob_carries_over cell s in
  match e with
  | EVar (x, _) -> s x
  | ECall (n, [EVar (h, _)], _) when mob_reads n && !mob_owned h ->
      s (mob_contents h)
  | ECall (n, a, _) -> s n || mob_allocates n || List.exists carries a
  | _ ->
      (match mob_lam e with
       | Some (ps, b) ->
           mob_mentions (fun x -> s x || cell x) (List.map fst ps) b
       | None -> List.exists carries (mob_kids e))

let mob_carries (s : string -> bool) (e : expr) : bool =
  mob_carries_over (fun x -> Desugar.V1SS.mem x !mob_cells) s e

(* The least set of locals that carry, closed over every binding of the
   function: [seed] names carry from the start. *)
let mob_close (binds : (string * bool * expr) list) (seed : string -> bool)
    : string -> bool =
  let set = Hashtbl.create 16 in
  let mem x = seed x || Hashtbl.mem set x in
  let changed = ref true in
  while !changed do
    changed := false;
    List.iter (fun (x, mobile, e) ->
      if not mobile && not (Hashtbl.mem set x) && mob_carries mem e then begin
        Hashtbl.replace set x ();
        changed := true
      end) binds
  done;
  mem

let mob_begin (fn : fun_decl) (non_mobile_params : string list) =
  current_space := Hashtbl.find_opt Surface_ast.user_file_space fn.fn_loc.file;
  current_fun := fn.fn_name;
  mob_cells :=
    mob_producer_cells (Desugar.v1_targets_stmts Desugar.V1SS.empty fn.fn_body) fn.fn_body;
  mob_fn_params := List.map (fun p -> p.param_name) fn.fn_params;
  (let reads, calls, values = mob_walk_body !mob_fn_params fn.fn_body in
   mob_outer_reads := reads;
   mob_calls := calls;
   mob_value_names := values);
  Hashtbl.reset mob_decl_at;
  mob_emits := [];
  mob_params := non_mobile_params;
  mob_binds := [];
  mob_sites := [];
  mob_stores := [];
  mob_depth := 0;
  mob_scope := [];
  mob_scoped_binds := [];
  mob_assigns := []

let mob_bind (env : Tyenv.env) (x : string) (t : ty) (e : expr) =
  mob_binds := (x, ty_mobile env t, e) :: !mob_binds

(* A block opens a scope one level deeper; leaving it restores the outer one. *)
let mob_enter_block () : int * mob_scope_names =
  let saved = (!mob_depth, !mob_scope) in
  incr mob_depth;
  saved

let mob_leave_block ((depth, scope) : int * mob_scope_names) =
  mob_depth := depth;
  mob_scope := scope

(* `x := e`, and the binder of a loop over `e`: a new declaration, which [e]
   cannot name. *)
let mob_declare (env : Tyenv.env) (x : string) (t : ty) (e : expr) (loc : location) =
  incr mob_decls;
  let d = { md_id = !mob_decls; md_depth = !mob_depth; md_cell = mob_mut_site loc } in
  Hashtbl.replace mob_decl_at loc d;
  mob_scoped_binds := (d, ty_mobile env t, e, !mob_scope) :: !mob_scoped_binds;
  mob_scope := (x, d) :: !mob_scope

(* `x <- e`, `x.f <- e`: the declaration [x] resolves to takes [e]. A name with
   no declaration in the body is a parameter: it outlives every block. *)
let mob_assign (env : Tyenv.env) (x : string) (t : ty) (e : expr) (loc : location) =
  let mobile = ty_mobile env t in
  let depth = match List.assoc_opt x !mob_scope with
    | Some d ->
        mob_scoped_binds := (d, mobile, e, !mob_scope) :: !mob_scoped_binds;
        d.md_depth
    | None -> 0 in
  mob_assigns := (x, depth, mobile, e, !mob_scope, loc) :: !mob_assigns

let mob_site (env : Tyenv.env) ~(crossing : bool) (t : ty) (e : expr) (loc : location) =
  mob_sites := (crossing, ty_mobile env t, e, loc) :: !mob_sites

(* `emit e`: the stream holds [e] after every block. *)
let mob_emit (env : Tyenv.env) (t : ty) (e : expr) (loc : location) =
  mob_site env ~crossing:true t e loc;
  mob_emits := (ty_mobile env t, e, !mob_scope, loc) :: !mob_emits

(* A store into a cell, and the wire: the value arguments cross. The first
   argument of a cell write / Wire.send* is the cell or the channel itself. *)
let mob_note_call (env : Tyenv.env) (name : string) (args : expr list)
    (arg_tys : ty list) (locate : expr -> location) =
  let has_prefix p = String.length name >= String.length p
                     && String.sub name 0 (String.length p) = p in
  let values =
    if List.mem name ["__cell_set"]
       || has_prefix "Wire__send" || has_prefix "Wire.send" then
      (match args with _ :: rest -> Some (1, rest) | [] -> None)
    else if Hashtbl.mem wire_imports name then Some (0, args)
    (* a cross-Space call, after Module_prefix: (op_selector, args...) *)
    else if has_prefix "__yon_rpc2_invoke" then
      (match args with _ :: rest -> Some (1, rest) | [] -> None)
    else None in
  match values, args with
  | Some _, [EVar (h, _); v] when mob_writes name ->
      let t = match arg_tys with [_; t] -> t | _ -> TyPrim "unknown" in
      mob_stores := (h, ty_mobile env t, v, locate v) :: !mob_stores
  | None, _ -> ()
  | Some (skip, vs), _ ->
      List.iteri (fun i v ->
        let t = match List.nth_opt arg_tys (i + skip) with
          | Some t when List.length arg_tys = List.length args -> t
          | _ -> TyPrim "unknown" in
        mob_site env ~crossing:true t v (locate v)) vs

let mob_escape_msg =
  "this value carries a closure that captures a mutable local or a cell of this \
   function call, and it would outlive the call: the cell is freed on return, \
   so the closure would read a dead slot. A value leaving its activation must be \
   mobile (Harper ch. 34). Capture an immutable `be` binding instead (it is \
   captured by value), or apply the closure inside this function."

let mob_cross_msg =
  "this value may carry a closure over a cell, and it is stored into a cell or \
   sent across a Space: either way it would outlive the call that owns the \
   cell. Only a mobile value (no closure, no cell) crosses (Harper ch. 34, 41)."

(* The boundary between Spaces is the wire: what crosses it is what the wire
   can carry, a mobile value, and nothing else (Harper ch. 34: only a mobile
   type crosses between worlds). A call from a function of one Space into a
   function of another, a call to a function imported from another process,
   a value sent on a wire and the element of a producer's wire are crossings.
   A closure, a cell or a region handle has no meaning in the other Space, so
   it is refused there by its type, whatever it carries. *)
let resolve_fused (t : ty) : ty =
  match t with
  | TyUser n ->
      (match Hashtbl.find_opt Surface_ast.fusion_places n with
       | Some p -> TyPrim p | None -> t)
  | _ -> t

(* The types a wire carries, and how: a number as itself, a string by its
   bytes, a place by its fields, a list, a HashMap, a HashSet, an XRelMap or an
   XRelSet by its elements. Each type is registered under its root with the
   roots of its parts; anything else (a coproduct, a Boolean, a closure) is not
   carried, and None says so. *)
let wire_kind_scalar = 0
let wire_kind_string = 1
let wire_kind_list = 2
let wire_kind_map = 3
let wire_kind_place = 4
let wire_kind_set = 5
let wire_kind_xmap = 6
let wire_kind_xset = 7

let rec wire_desc (env : Tyenv.env) (seen : string list) (t : ty) : int64 option =
  let reg root kind kids =
    Hashtbl.replace Surface_ast.wire_types root (kind, kids); Some root in
  let rec all = function
    | [] -> Some []
    | x :: rest ->
        (match wire_desc env seen x, all rest with
         | Some r, Some rs -> Some (r :: rs)
         | _ -> None) in
  let coll kind parts =
    match all parts, Type_root.type_root env t with
    | Some kids, Some root -> reg root kind kids
    | _ -> None in
  match resolve_fused t with
  | TyPrim p ->
      (match Carrier.prim_carrier p with
       | Some (Carrier.Scalar (Carrier.W_f64 | Carrier.W_i64)) when p <> "unknown" ->
           reg (Type_root.prim_root p) wire_kind_scalar []
       | Some (Carrier.Handle "Text") -> reg (Type_root.prim_root p) wire_kind_string []
       | _ -> None)
  | TyUser p when List.mem p Stdlib_runtime.process_local_places -> None
  (* a place whose representation is internal crosses as its carrier, its
     eight bytes as they are, under its own root: the other side receives a
     value of the same place *)
  | TyUser p when Hashtbl.mem Surface_ast.internal_faces p ->
      (match Tyenv.lookup_place env p,
             Carrier.prim_carrier (Hashtbl.find Surface_ast.internal_faces p) with
       | Some pd, Some (Carrier.Scalar (Carrier.W_f64 | Carrier.W_i64)) ->
           reg (Type_root.root_of_place env pd) wire_kind_scalar []
       | _ -> None)
  | TyUser p ->
      (match Tyenv.lookup_place env p with
       | Some pd when pd.pd_arms = [] && pd.pd_type_params = [] ->
           let root = Type_root.root_of_place env pd in
           if List.mem p seen then Some root
           else
             let fields = List.filter_map (function
               | FoField f -> Some f.fd_ty | _ -> None) pd.pd_members in
             let rec kids = function
               | [] -> Some []
               | f :: rest ->
                   (match wire_desc env (p :: seen) f, kids rest with
                    | Some r, Some rs -> Some (r :: rs)
                    | _ -> None) in
             (match kids fields with
              | Some ks ->
                  let r = reg root wire_kind_place ks in
                  (* a sub-object travels where p is declared, by its own
                     frame: it gets one, and the runtime learns it is under p *)
                  List.iter (fun (q, _) ->
                    if q <> p && not (List.mem q seen)
                       && Tyenv.place_subcontains env q p then
                      match wire_desc env (p :: seen) (TyUser q) with
                      | Some qr -> Hashtbl.replace Surface_ast.wire_subs (root, qr) ()
                      | None -> ()) env.Tyenv.places;
                  r
              | None -> None)
       | _ -> None)
  | TyApp ("List", [e]) -> coll wire_kind_list [e]
  | TyApp ("HashMap", [k; v]) -> coll wire_kind_map [k; v]
  | TyApp ("HashSet", [e]) -> coll wire_kind_set [e]
  | TyApp ("XRelMap", [k; v]) -> coll wire_kind_xmap [k; v]
  | TyApp ("XRelSet", [e]) -> coll wire_kind_xset [e]
  | _ -> None

(* Whether a wire element travels as frames: anything but a number. *)
let wire_framed (root : int64) : bool =
  match Hashtbl.find_opt Surface_ast.wire_types root with
  | Some (k, _) -> k <> wire_kind_scalar
  | None -> true

(* The signature of an operation as a call between processes carries it: the
   root and the framing of the result and of each argument, and the root of
   the whole, which both sides compare. None when a part has no frame. *)
let call_sig (env : Tyenv.env) (params : ty list) (ret : ty) : int64 list option =
  let part t = match wire_desc env [] t with
    | Some r -> Some (r, if wire_framed r then 1L else 0L)
    | None -> None in
  let rec parts = function
    | [] -> Some []
    | t :: rest ->
        (match part t, parts rest with
         | Some p, Some ps -> Some (p :: ps) | _ -> None) in
  match part ret, parts params with
  | Some (rr, rf), Some ps ->
      let buf = Buffer.create 64 in
      List.iter (Type_root.add_u64 buf) (rr :: List.map fst ps);
      let root = Type_root.content_hash (Buffer.to_bytes buf) in
      Some (root :: Int64.of_int (List.length ps) :: rr :: rf
            :: List.concat_map (fun (r, f) -> [r; f]) ps)
  | _ -> None

(* What a call between processes carries: a scalar, as one f64. *)
let rpc_carries (t : ty) : bool =
  match resolve_fused t with
  | TyPrim p ->
      p <> "unknown"
      && (match Carrier.prim_carrier p with Some (Carrier.Scalar _) -> true | _ -> false)
  | _ -> false

(* The imported operation a call names, and its value arguments. A lowered
   call carries the selector first, then the arguments. *)
let remote_call (name : string) (args : expr list) : (string * int) option =
  let pre = "__yon_rpc2_invoke" in
  let lp = String.length pre in
  if Hashtbl.mem wire_imports name then Some (name, 0)
  else if String.length name > lp + 3 && String.sub name 0 lp = pre then
    let sp = String.sub name (lp + 3) (String.length name - lp - 3) in
    match args with
    | ELit (LitNumber sel, _) :: _ ->
        (match Hashtbl.find_opt Module_prefix.rpc_ops (sp, int_of_float sel) with
         | Some op -> Some (op, 1)
         | None -> None)
    | _ -> None
  else None

let boundary_msg what t =
  Printf.sprintf
    "%s of type %s crosses into another Space, and only what the wire can \
     carry crosses a Space: a closure, a cell or a region handle means \
     nothing on the other side (Harper ch. 34). Pass the values it is made of."
    what (Tyenv.ty_to_string t)

let rpc_msg what t =
  Printf.sprintf
    "%s of type %s crosses to another process, and a call between processes \
     carries what a wire carries: numbers, strings, places of carried fields \
     and collections of carried values. A %s has no frame."
    what (Tyenv.ty_to_string t) (Tyenv.ty_to_string t)

(* A call that keeps something in a runtime registry past the call: a stream,
   a wire, a pool of the runtime. The Space whose code makes it has state. *)
let keeps_state (name : string) : bool =
  List.exists (fun p ->
    let has q = String.length name > String.length q
                && String.sub name 0 (String.length q) = q in
    has (p ^ "__") || has (p ^ "."))
    ["Stream"; "Wire"; "XSet"; "VoyagerList"; "XSimplex"; "Spawn"; "Buffer"]

(* The crossings of one call: into a function of another Space of this
   program, or to an imported function of another process. *)
let check_boundary (env : Tyenv.env) (name : string) (args : expr list)
    (arg_tys : ty list) (loc : location) : unit tc_result =
  let rec first = function
    | [] -> ok ()
    | (bad, msg) :: rest -> if bad then err loc msg else first rest in
  let callee_space = Hashtbl.find_opt fun_space name in
  let is_send = String.length name >= 10
                && (String.sub name 0 10 = "Wire__send" || String.sub name 0 9 = "Wire.send") in
  if is_send then
    first (List.filteri (fun i _ -> i >= 1) arg_tys
           |> List.map (fun t -> (not (ty_mobile env t),
                                  boundary_msg "a value sent on a wire" t)))
  else
  match remote_call name args with
  | Some (op, skip) ->
      let vals = List.filteri (fun i _ -> i >= skip) arg_tys in
      let ret = match Hashtbl.find_opt remote_fun_returns (remote_key op) with
        | Some r -> r | None -> None in
      (match Hashtbl.find_opt remote_params (remote_key op) with
       | None -> ok ()
       | Some ps ->
           let ps = List.map resolve_fused ps in
           let* () = first (
             [ (List.length ps <> List.length vals,
                Printf.sprintf "%s takes %d arguments across the Space \
                  boundary, given %d" op (List.length ps) (List.length vals)) ]
             @ List.concat (List.mapi (fun i p ->
                 let what = Printf.sprintf "argument %d of %s" (i + 1) op in
                 let given = match List.nth_opt vals i with
                   | Some t -> resolve_fused t | None -> p in
                 [ (not (ty_mobile env p), boundary_msg what p);
                   (wire_desc env [] p = None, rpc_msg what p);
                   (not (Tyenv.simple_ty_compatible p given),
                    Printf.sprintf "%s expects %s, given %s" what
                      (Tyenv.ty_to_string p) (Tyenv.ty_to_string given)) ]) ps)
             @ (match ret with
                | Some r ->
                    let r = resolve_fused r in
                    let what = Printf.sprintf "the result of %s" op in
                    (match r with
                     | TyChannel _ -> []   (* a producer: its elements cross on the wire *)
                     | _ -> [ (not (ty_mobile env r), boundary_msg what r);
                              (wire_desc env [] r = None, rpc_msg what r) ])
                | None -> [])) in
           (match ret with
            | Some r when (match r with TyChannel _ -> false | _ -> true) ->
                (* the caller's signature, by the Space and the selector of
                   the operation, for the lowering of the call *)
                let bare = match String.index_opt op ':' with
                  | Some i -> String.sub op (i + 2) (String.length op - i - 2)
                  | None -> op in
                (match Hashtbl.find_opt wire_imports op, call_sig env ps r with
                 | Some (sp, _), Some sg ->
                     Hashtbl.replace Surface_ast.rpc_sigs
                       (sp, Module_prefix.op_selector bare) sg;
                     Hashtbl.replace Surface_ast.rpc_names
                       (sp, Module_prefix.op_selector bare) bare;
                     Hashtbl.replace Surface_ast.rpc_returns
                       (sp, Module_prefix.op_selector bare) r
                 | _ -> ());
                ok ()
            | _ -> ok ()))
  | None ->
      (match callee_space, !current_space with
       | Some there, Some here when there <> here ->
           (* the callee's declared types decide how each value crosses *)
           let (ps, r) = match Tyenv.lookup_fun env name with
             | Some fs -> (List.map snd fs.fs_params, Some fs.fs_return)
             | None -> (arg_tys, (match Hashtbl.find_opt wire_fun_returns name with
                                  | Some r -> r | None -> None)) in
           (* a number, a Boolean, a Unit: passed as is; any other value is
              copied by the codec of the wire, so it needs a frame *)
           let crossing t =
             let t = resolve_fused t in
             match t with
             | TyPrim p when (match Carrier.prim_carrier p with
                              | Some (Carrier.Scalar _) -> p <> "unknown" | _ -> false) ->
                 Some (Type_root.prim_root p, false)
             | _ -> (match wire_desc env [] t with
                     | Some root -> Some (root, true) | None -> None) in
           let channel_msg what =
             Printf.sprintf "%s is a channel, and a channel crosses no Space: it \
               names a stream of the Space that made it. To connect two Spaces \
               with a flow, subscribe: `sub := (wire to space S).awaits(producer)`." what in
           let checks what t =
             match resolve_fused t with
             | TyChannel _ -> [ (true, channel_msg what) ]
             | t -> [ (not (ty_mobile env t), boundary_msg what t);
                      (ty_mobile env t && crossing t = None, rpc_msg what t) ] in
           let what_arg i = Printf.sprintf "argument %d of %s" (i + 1) name in
           let what_res = "the result of " ^ name in
           let* () = first (List.concat (List.mapi (fun i t -> checks (what_arg i) t) ps)
                            @ (match r with Some r -> checks what_res r | None -> [])) in
           (* a value crosses as what it is: a sub-object passed where its
              super is declared is copied by the root its section carries,
              never by the declared type (the frame of the super does not
              describe it); wire_desc registered the sub-objects of every
              place that gets a frame, and the runtime reads the section's
              own root *)
           (match (match r with Some r -> crossing r | None -> Some (0L, false)),
                  List.map crossing ps with
            | Some res, args when List.for_all Option.is_some args ->
                let entry = (there, res, List.map Option.get args) in
                (match Hashtbl.find_opt Surface_ast.cross_calls (!current_fun, name) with
                 | Some prev when prev <> entry ->
                     err loc (Printf.sprintf
                       "%s calls %s twice with values of different types across \
                        the Space boundary; the copy of a call is decided once \
                        per caller. Pass values of one type, or call it from two \
                        functions." !current_fun name)
                 | _ ->
                     Hashtbl.replace Surface_ast.cross_calls (!current_fun, name) entry;
                     ok ())
            | _ -> ok ())
       | _ -> ok ())

(* a declaration whose source lives under prelude/ — the compiler's own
   source, prepended to every compilation: site-free by construction. *)
let in_prelude_file (loc : location) : bool =
  let f = loc.file and sub = "prelude/" in
  let ls = String.length sub and lf = String.length f in
  let rec go i = i + ls <= lf && (String.sub f i ls = sub || go (i + 1)) in
  go 0

(* A producer's wire carries its elements to another Space. *)
let producer_errors (env : Tyenv.env) (fn : fun_decl) : type_error list =
  (* an operation a call from another process can reach, with its signature *)
  (match fn.fn_return with
   | Some r when fn.fn_name <> "main" && not fn.fn_internal
                 (* the prelude is linked into every process and no Space
                    serves it: its funs are never called from another one *)
                 && not (in_prelude_file fn.fn_loc)
                 && (match fn.fn_home with
                     | Some h -> not (List.mem h Stdlib_runtime.process_local_places)
                     | None -> true)
                 && (match r with TyChannel _ -> false | _ -> true) ->
       (match call_sig env (List.map (fun p -> resolve_fused p.param_ty) fn.fn_params)
                (resolve_fused r) with
        | Some sg -> Hashtbl.replace Surface_ast.op_sigs fn.fn_name sg
        | None -> ())
   | _ -> ());
  match fn.fn_return with
  | Some (TyChannel t) when not (ty_mobile env t) ->
      [ { err_loc = fn.fn_loc; err_code = Error_codes.Type_check; err_msg = boundary_msg "the element of this wire" t } ]
  | Some (TyChannel t) ->
      (match wire_desc env [] t with
       | Some root ->
           Hashtbl.replace Surface_ast.producer_roots fn.fn_name (root, wire_framed root);
           []
       | None ->
           [ { err_loc = fn.fn_loc;
               err_code = Error_codes.Type_check; err_msg = Printf.sprintf
                 "the element of this wire has type %s, and a wire carries \
                  numbers, strings, places of carried fields, lists, HashMap, \
                  HashSet, XRelMap and XRelSet of carried values: a %s has no \
                  frame."
                 (Tyenv.ty_to_string t) (Tyenv.ty_to_string t) } ])
  | _ -> []

(* The declarations that carry what [cell] and [seed] say, and the question for a value
   written where [names] are visible: the least set closed over every binding of the
   function. [cell] counts inside a lambda, where an occurrence is a captured handle;
   [seed] is a name with no declaration in the body, and it counts anywhere. *)
let mob_carrier_of (cell : mob_scope_names -> string -> bool) (seed : string -> bool)
    : mob_scope_names -> expr -> bool =
  let set = Hashtbl.create 16 in
  let carries names e =
    let carrier x =
      match List.assoc_opt x names with
      | Some d -> Hashtbl.mem set d.md_id
      | None -> seed x in
    mob_carries_over (cell names) carrier e in
  let changed = ref true in
  while !changed do
    changed := false;
    List.iter (fun (d, mobile, e, names) ->
      if not mobile && not (Hashtbl.mem set d.md_id) && carries names e then begin
        Hashtbl.replace set d.md_id ();
        changed := true
      end) !mob_scoped_binds
  done;
  carries

(* The declarations that carry a cell of a block deeper than [depth]: a written `mut`
   declared there. A name with no declaration is a parameter, and a parameter is no
   cell. *)
let mob_carrier_below (depth : int) : mob_scope_names -> expr -> bool =
  mob_carrier_of (fun names x ->
    Desugar.V1SS.mem x !mob_cells
    && (match List.assoc_opt x names with
        | Some d -> d.md_cell && d.md_depth > depth
        | None -> false)) (fun _ -> false)

(* A store is stopped when its value carries a cell its target outlives. *)
let mob_block_errors () : type_error list =
  let carrier_at = Hashtbl.create 4 in
  let carrier depth =
    match Hashtbl.find_opt carrier_at depth with
    | Some c -> c
    | None ->
        let c = mob_carrier_below depth in
        Hashtbl.replace carrier_at depth c;
        c in
  List.filter_map (fun (x, depth, mobile, e, names, loc) ->
    if (not mobile) && carrier depth names e then
      Some { err_loc = loc; err_code = Error_codes.Type_check; err_msg = Printf.sprintf
        "this value carries a closure over a cell of an inner block, and `%s` \
         outlives the block: a cell lives as long as the block that declares \
         it, so the closure would read a dead slot. Declare the cell in the \
         block of `%s`, or apply the closure inside the block."
        x x }
    else None) (List.rev !mob_assigns)
  @ List.filter_map (fun (mobile, e, names, loc) ->
    (* every declaration is deeper than -1: an element outlives every cell *)
    if (not mobile) && carrier (-1) names e then
      Some { err_loc = loc; err_code = Error_codes.Type_check; err_msg =
        "this value carries a closure over a cell, and an element of a stream \
         outlives the block: a cell lives as long as the block that declares \
         it, and a stream is a value. Emit what the closure computes." }
    else None) (List.rev !mob_emits)

(* A read inside a produce obeys the store's criterion: the value of the stream would
   depend on when it is consumed, so a produce reads no cell declared outside it, at
   any depth of its blocks and through a closure over one. A copy made before the
   block is a value, and a `mut` never written holds a value: both are read freely.
   Whether a cell is written is known only at the end of the body, because the store
   can follow the produce. A closure that comes in through a parameter is the caller's:
   mob_note_flows leaves the facts, and mob_flow_errors gives the verdict. *)
let mob_producer_read_errors () : type_error list =
  let carrier = mob_carrier_below (-1) in
  let refused loc msg = Some { err_loc = loc; err_code = Error_codes.Type_check; err_msg = msg } in
  List.filter_map (fun (x, held, loc) ->
    let closure = match held.mh_origin with
      | Mob_declared l ->
          (match Hashtbl.find_opt mob_decl_at l with
           | Some d -> carrier [(x, d)] (EVar (x, loc))
           | None -> false)
      | Mob_param _ | Mob_lam_param _ -> false in
    if held.mh_written then refused loc (Printf.sprintf
      "`%s` is a cell declared outside the block, and it cannot be read inside a \
       `produce` block: a produce is a value, identified by its content, and its value \
       would depend on when the stream is consumed. Copy it into a value first: \
       `x := %s`, then `produce { emit x }`." x x)
    else if closure then refused loc (Printf.sprintf
      "`%s` holds a closure over a cell declared outside the block, and it cannot be \
       read inside a `produce` block: a produce is a value, identified by its content, \
       and its value would depend on when the stream is consumed. Compute the value \
       before the block and bind it with `:=`." x)
    else None) !mob_outer_reads

(* The facts of this body for the verdict on the whole program. A parameter of a
   non-mobile type counts: one of a mobile type holds no closure. A local holds a
   parameter when it carries it, and a value computed by the parameter is mobile, so it
   does not. A method call is resolved by the checker at its position. *)
let mob_note_flows (env : Tyenv.env) =
  let self = Mob_fun !current_fun in
  let fact f = mob_facts := f :: !mob_facts in
  let positioned = List.mapi (fun i p -> (i, p)) !mob_fn_params in
  let params = List.filter (fun (_, p) -> List.mem p !mob_params) positioned in
  let carriers =
    List.map (fun (i, p) -> (i, mob_carrier_of (fun _ _ -> false) (String.equal p))) params in
  List.iter (fun (x, held, _) ->
    match held.mh_origin with
    | Mob_param i ->
        if List.mem_assoc i params then fact (Mob_reads (self, i))
    | Mob_lam_param (i, t) ->
        if not (ty_mobile env t) then fact (Mob_reads (Mob_value, i))
    | Mob_declared l ->
        Option.iter (fun d ->
          List.iter (fun (i, carries) ->
            if carries [(x, d)] (EVar (x, l)) then fact (Mob_reads (self, i))) carriers)
          (Hashtbl.find_opt mob_decl_at l)) !mob_outer_reads;
  List.iter (fun n -> fact (Mob_is_value n)) !mob_value_names;
  let closure = mob_carrier_below (-1) in
  List.iter (fun c ->
    let callee = match c.mc_callee with
      | None -> Mob_value
      | Some n ->
          let key = (c.mc_loc.start_line, c.mc_loc.start_col) in
          Mob_fun (Option.value (Hashtbl.find_opt Surface_ast.method_resolutions key) ~default:n) in
    (* the names as the carriers see them: the declarations *)
    let names = List.filter_map (fun (x, h) ->
      match h.mh_origin with
      | Mob_declared l -> Option.map (fun d -> (x, d)) (Hashtbl.find_opt mob_decl_at l)
      | Mob_param _ | Mob_lam_param _ -> None) c.mc_names in
    List.iteri (fun pos arg ->
      if closure names arg then fact (Mob_gets_closure (callee, pos, c.mc_loc));
      List.iter (fun (i, carries) ->
        if carries names arg then fact (Mob_passes (callee, pos, self, i))) carriers;
      List.iter (fun (x, h) ->
        match h.mh_origin with
        | Mob_lam_param (i, t) when not (ty_mobile env t)
            && mob_carries_over (fun _ -> false) (String.equal x) arg ->
            fact (Mob_passes (callee, pos, Mob_value, i))
        | _ -> ()) c.mc_names) c.mc_args) !mob_calls

(* The verdict on the whole program: the least set of parameters read inside a produce,
   directly or by what they are passed to, and a closure over a cell given to one of
   them is a read of that cell inside the produce. A function named as a value can be
   any function value, so it reaches what it reaches through [Mob_value] too. *)
let mob_flow_errors () : type_error list =
  let reached = Hashtbl.create 16 in
  let mem t i = Hashtbl.mem reached (t, i) in
  let changed = ref true in
  let reach t i =
    if not (mem t i) then begin Hashtbl.replace reached (t, i) (); changed := true end in
  (* the funs named as values: the one set of Call_graph, the same the effects,
     the allocation and the termination read *)
  let values = !mob_escaping in
  let positions n =
    Hashtbl.fold (fun (t, i) () acc -> if t = Mob_fun n then i :: acc else acc) reached [] in
  while !changed do
    changed := false;
    List.iter (function
      | Mob_reads (t, i) -> reach t i
      | Mob_passes (callee, pos, owner, i) -> if mem callee pos then reach owner i
      | Mob_is_value _ | Mob_gets_closure _ -> ()) !mob_facts;
    List.iter (fun n -> List.iter (reach Mob_value) (positions n)) values
  done;
  List.filter_map (function
    | Mob_gets_closure (callee, pos, loc) when mem callee pos ->
        let who = match callee with
          | Mob_fun n -> Printf.sprintf "`%s`" n
          | Mob_value -> "this function value" in
        Some { err_loc = loc; err_code = Error_codes.Type_check; err_msg = Printf.sprintf
          "this argument holds a closure over a cell, and %s can read that parameter \
           inside a `produce` block: a produce is a value, identified by its content, and \
           its value would depend on when the stream is consumed. Compute the value before \
           the call and pass that." who }
    | _ -> None) (List.sort_uniq compare !mob_facts)

(* The verdicts, once the whole body has been seen. *)
let mob_finish (env : Tyenv.env) : type_error list =
  mob_note_flows env;
  let owned x =
    let bs = List.filter (fun (y, _, _) -> y = x) !mob_binds in
    bs <> [] && List.for_all (function
      | (_, _, ECall (n, _, _)) -> mob_allocates n | _ -> false) bs in
  mob_owned := owned;
  let contents =
    List.concat_map (function
      | (h, _, ECall (_, init, _)) when owned h ->
          List.map (fun v -> (mob_contents h, false, v)) init
      | _ -> []) !mob_binds
    @ List.filter_map (fun (h, _, v, _) ->
        if owned h then Some (mob_contents h, false, v) else None) !mob_stores in
  let foreign = List.filter_map (fun (h, mobile, v, loc) ->
    if owned h then None else Some (true, mobile, v, loc)) !mob_stores in
  let binds = contents @ !mob_binds in
  let local = mob_close binds (fun _ -> false) in
  let tainted = mob_close binds (fun x -> List.mem x !mob_params) in
  List.filter_map (fun (crossing, mobile, e, loc) ->
    if mobile then None
    else if crossing && mob_carries tainted e then
      Some { err_loc = loc; err_code = Error_codes.Type_check; err_msg = mob_cross_msg }
    else if (not crossing) && mob_carries local e then
      Some { err_loc = loc; err_code = Error_codes.Type_check; err_msg = mob_escape_msg }
    else None) (List.rev (foreign @ !mob_sites))
  @ mob_block_errors ()
  @ mob_producer_read_errors ()

(* The values a body yields when it falls off its end (the implicit tail):
   the last statement, and through a compound statement the tails of every
   block it can end in. *)
let rec mob_tails (body : stmt list) : (expr * location) list =
  match List.rev body with
  | [] -> []
  | last :: _ ->
      (match last with
       | SReturn _ | SDrop _ -> []
       | SLet (_, e, l) | SAssignHolds (_, e, l) | SAssignBecomes (_, e, l)
       | SEmit (e, l) -> [(e, l)]
       | SCall (n, a, l) -> [(ECall (n, a, l), l)]
       | SNew (p, fas, l) -> [(ENew (p, fas, l), l)]
       | SNewIn (s, p, fas, l) -> [(ENewIn (s, p, fas, l), l)]
       | SWhen (_, b, elifs, oth, _) ->
           mob_tails b @ List.concat_map (fun (_, b) -> mob_tails b) elifs
           @ (match oth with Some o -> mob_tails o | None -> [])
       | SForEvery (_, _, b, _) | SIter (_, b, _)
       | SWhile (_, b, _) | SForever (b, _)
       | SForces (_, _, b, _) -> mob_tails b
       (* the statement yields its stream, not the last statement of its body *)
       | SProduce _ -> []
       | SScope (b, e, l) -> (e, l) :: mob_tails b)

(* A path between types is an identity in the universe, Id(Type, A, B), whose
   endpoints are the codes of A and B (a type's name is its code). [code_of_ty]
   and [ty_of_code] are the two directions of that naming; a type with no name
   (an arrow, a Sigma) has no code here. *)
let code_of_ty (t : ty) : expr option =
  match t with
  | TyPrim p -> Some (EVar (p, dummy_loc))
  | TyUser n -> Some (EVar (n, dummy_loc))
  | _ -> None

let ty_of_code (env : Tyenv.env) (c : expr) : ty option =
  match c with
  | EVar (n, _) ->
      (match Hashtbl.find_opt Surface_ast.fusion_places n, Surface_ast.prim_of_face n with
       (* a place on a carrier, not the prelude's for it, is a place of its own *)
       | Some _, _ when not (Surface_ast.face_owner n) -> Some (TyUser n)
       | Some prim, _ | None, Some prim -> Some (TyPrim prim)
       | None, None ->
           (* the inverse of code_of_ty, whatever the environment has loaded:
              a primitive code names the primitive, any other name the named
              type (no value inhabits an undeclared one) *)
           ignore env;
           if Carrier.is_prim_name n then Some (TyPrim n) else Some (TyUser n))
  | _ -> None

(* The two ends of an equivalence, read from its type: forth A -> B, undo B -> A. *)
let equiv_ends (t : ty) : (ty * ty) option =
  match t with
  | TySigma (_, TyArrow (a, b), TyArrow (b', a')) when b = b' && a = a' -> Some (a, b)
  | _ -> None

(* Univalence, in one place: where a path between types is asked, an
   equivalence A ≃ B is that path, A = B. The site is kept so the lowering
   reads the equivalence as its path. *)
let as_type_path (l : location) (t : ty) : ty =
  match equiv_ends t with
  | Some (a, b) ->
      (match code_of_ty a, code_of_ty b with
       | Some ca, Some cb ->
           Hashtbl.replace Surface_ast.univalence_sites
             (l.file, l.start_line, l.start_col, l.end_line, l.end_col) ();
           TyId (TyUniverse 0, TyTermExpr ca, TyTermExpr cb)
       | _ -> t)
  | None -> t

(* The source and target types of a path in the universe, read from its type. *)
let universe_path_endpoints (env : Tyenv.env) (t : ty) : (ty * ty) option =
  match t with
  | TyId (TyUniverse _, TyTermExpr ca, TyTermExpr cb) ->
      (* an end that computes to a code is that code *)
      let known c = match c with
        | EVar _ -> ty_of_code env c
        | _ -> Option.bind (Dispatcher.code_of_term env c)
                 (fun n -> ty_of_code env (EVar (n, dummy_loc))) in
      (match known ca, known cb with
       | Some a, Some b -> Some (a, b)
       | _ -> None)
  | _ -> None

(* A proposition offered where a Boolean is expected: the arrow from Omega to 2
   exists only for a decided proposition. The diagnostic says how to get one. *)
let omega_hint (expected : ty) (actual : ty) : string =
  match expected, actual with
  | TyPrim "boolean", (TyPrim "proposition" | TyUser "proposition") ->
      ". A proposition is not a Boolean (it may be unknown): decide it and \
       answer each of its three values, \
       `match decide(p) { Present => ..., Absent => ..., Unknown => ... }`"
  | _ -> ""

(* ─── Arms and their coproducts ──────────────────────────────────────
   An arm belongs to every coproduct that lists it (the injection is an arrow
   of the sum: Harper ch. 11). A use of an arm names its coproduct by the
   expected type (checking mode), by a qualifier (`Decision.Absent`), or, when
   only one coproduct lists it, by its name; a shared arm with none of these
   is refused (E2004), never guessed. *)
let site_of (l : location) = (l.file, l.start_line, l.start_col)

(* the named coproducts listing the arm [x], in registration order, once *)
let coproducts_of_arm ?(nullary = false) (env : Tyenv.env) (x : string)
    : string list =
  List.fold_left
    (fun acc (n, vs) ->
       if List.exists (fun v -> v.v_name = x && (not nullary || v.v_args = [])) vs
          && not (List.mem n acc)
       then acc @ [n] else acc)
    [] env.Tyenv.named_sums

let coproduct_arm (env : Tyenv.env) (c : string) (x : string) : variant option =
  match Tyenv.lookup_named_sum env c with
  | Some vs -> List.find_opt (fun v -> v.v_name = x) vs
  | None -> None

(* the named coproduct a type names, if any *)
let named_coproduct_of_ty (env : Tyenv.env) (t : ty) : string option =
  match t with
  | TyUser n | TyApp (n, _) when Tyenv.lookup_named_sum env n <> None -> Some n
  | _ -> None

let is_builtin_hit_ctor (ctor : string) : bool =
  List.exists (fun (_, sig_) ->
      List.exists (fun (p : Hit_env.point_constructor) -> p.Hit_env.pc_name = ctor)
        sig_.Hit_env.hit_points
      || List.exists (fun (p : Hit_env.path_constructor) -> p.Hit_env.hpc_name = ctor)
           sig_.Hit_env.hit_paths)
    !Hit_env.registry

(* `C__arm`, the parsed form of `C.arm(..)`, when C is a coproduct listing arm *)
let qualified_arm_of (env : Tyenv.env) (name : string) : (string * string) option =
  match Method_sugar.split_method_name name with
  | Some (c, arm) when coproduct_arm env c arm <> None -> Some (c, arm)
  | _ -> None

let unnamed_coproduct_err (loc : location) (x : string) (cs : string list) =
  err_coded Error_codes.Arm_coproduct_unnamed loc (Printf.sprintf
    "`%s` is an arm of %s, and nothing here says which coproduct it injects \
     into: write %s, or use it where one of them is expected."
    x (String.concat " and " cs)
    (String.concat " or " (List.map (fun c -> Printf.sprintf "`%s.%s`" c x) cs)))

(* the coproduct of a match, recorded at its site for the desugar's tag switch *)
let record_match_coproduct (env : Tyenv.env) (loc : location) (x_ty : ty) : unit =
  match named_coproduct_of_ty env x_ty, x_ty with
  | Some c, _ -> Hashtbl.replace Surface_ast.arm_coproduct_sites (site_of loc) c
  | None, (TySum vs | TySumIn (vs, _)) ->
      Hashtbl.replace Surface_ast.arm_coproduct_sites (site_of loc)
        (Surface_ast.anon_sum_key vs)
  | None, _ -> ()

(* The fields of an arm that is a place, read by their names. *)
let place_arm_fields (env : Tyenv.env) (ctor : string) : field_decl list option =
  match Tyenv.lookup_place env ctor with
  | Some pd when pd.pd_arms = [] && not (Tyenv.is_synthetic_place env ctor) ->
      (match Tyenv.place_fields pd with [] -> None | fs -> Some fs)
  | _ -> None

let reads_place_arm_fields (env : Tyenv.env) branches : bool =
  List.exists (fun (c, pat, _) ->
      match pat with
      | PatFields _ -> place_arm_fields env c <> None
      | _ -> false) branches

(* `Found ⟨ _1 x ⟩`: the mediatrice is for a place with fields. *)
let arm_mediatrice_err (env : Tyenv.env) (place_name : string) loc =
  let n = match Tyenv.lookup_place env place_name with
    | Some pd -> List.length (Tyenv.place_fields pd)
    | None -> 1 in
  err loc (Printf.sprintf
    "an injection into the arm %s is written %s \xe2\x86\xaa %s" place_name
    (if n = 1 then "x"
     else "(" ^ String.concat ", " (List.init n (fun i -> Printf.sprintf "x%d" (i + 1))) ^ ")")
    place_name)

(* The declaration of a nullary says what it is: a pure one is a point 1 -> T, written
   without (); one with an effect takes Unit, and () is that argument. main is a fun as
   the others. *)
let nullary_decl_refusal (fn : fun_decl) : type_error list =
  if fn.fn_params <> [] || String.starts_with ~prefix:"__" fn.fn_name then [] else
  let shown = Str.global_replace (Str.regexp_string "__") "." fn.fn_name in
  let base = match fn.fn_home with
    | Some h -> Method_sugar.base_name h fn.fn_name
    | None -> fn.fn_name in
  let bare = Hashtbl.mem Surface_ast.bare_nullary_decls
      (fn.fn_loc.file, fn.fn_loc.start_line, fn.fn_loc.start_col) in
  let acts = Hashtbl.mem Tyenv.impure_funs fn.fn_name in
  let refuse err_msg =
    [{ err_loc = fn.fn_loc; err_code = Error_codes.Writing_refused; err_msg }] in
  if acts && bare then
    refuse (Printf.sprintf
      "`%s` %s: a fun with an effect is declared with (), and called %s()" shown
      (match fn.fn_visits with
       | [] -> "acts"
       | vs -> "visits " ^ String.concat ", " vs) shown)
  else if not acts && not bare then
    refuse (Printf.sprintf
      "a pure fun without arguments is declared without (): fun %s: T" base)
  else []

(* The names that left the language, with the way to write what they said. *)
let gone_name (name : string) : string option =
  if String.starts_with ~prefix:"Sequence__" name then
    Some "`Sequence` is not a place of Yon: a sequence is a List, and its funs are those of List \
          (List.map, List.filter, List.fold_left, List.range)"
  else match name with
    | "for_every" ->
        Some "`for_every` is not a method of Yon: a stream is read with the statement `for every v in s { … }`"
    | "Text__equal" ->
        Some "`Text.equal` is a second way to write `==`: two values are equal when they are the same value"
    | "transport" -> Some
        "`transport` is not a fun of Yon: a value is carried along an equivalence, or a path between types, with x \xe2\x86\xa6 e"
    | "inv" -> Some "the inverse of a path is written `back p`"
    | "pair" -> Some "`pair` is not a fun of Yon: a pair is written (a, b)"
    | "fst" | "snd" -> Some (Printf.sprintf
        "`%s(p)` is not a fun of Yon: the parts of a pair are its fields, p.fst and p.snd" name)
    | "ap" -> Some "the image of a path through a fun is written `p through f`"
    | _ -> None

(* The two places of a declared move, where the name is not a fun nor a variable. *)
let move_ends (env : Tyenv.env) (name : string) : (string * string) option =
  if Tyenv.lookup_fun env name <> None || Tyenv.lookup_var env name <> None then None
  else match Move_engine.lookup_move name with
    | Some { mv_from = [src]; mv_to = Some dst; _ } -> Some (src, dst)
    | _ -> None

(* A pure nullary is a point: it is named without (). One that acts is called with (). *)
let nullary_refusal (env : Tyenv.env) (name : string) (args : expr list) (loc : location)
    : string option =
  if args <> [] || String.starts_with ~prefix:"__" name then None else
  let shown = Str.global_replace (Str.regexp_string "__") "." name in
  let bare = Hashtbl.mem Surface_ast.bare_nullary_sites
      (loc.file, loc.start_line, loc.start_col, name) in
  let declared =
    match Tyenv.lookup_fun env name with
    | Some fs -> fs.Tyenv.fs_params = []
    | None -> false in
  if not (declared || Hashtbl.mem Surface_ast.nullary_operations name
          || List.mem name ["XTower__depth"; "Args__count"]) then None
  else if Tyenv.lookup_var env name <> None then None
  else if Hashtbl.mem Tyenv.impure_funs name then
    (if bare then Some (Printf.sprintf "%s acts: it is called %s()" shown shown) else None)
  else if bare then None
  else Some (Printf.sprintf "%s is a point: it is named %s, without ()" shown shown)

(* `x ↪ Found`: an injection. Its type is the coproduct, whose parameters are instantiated
   by unification, from the expected type and from the payload. *)
let arrow_kind (name : string) (loc : location) =
  Hashtbl.find_opt Surface_ast.arrow_sites (loc.file, loc.start_line, loc.start_col, name)

let is_arm_injection (env : Tyenv.env) (name : string) (loc : location) : bool =
  arrow_kind name loc = Some Surface_ast.Inject
  && Tyenv.lookup_fun env name = None
  && Tyenv.lookup_sum_constructor env name <> []

(* An argument as it is written in the text of a refusal; a long one is left out. *)
let rec written (e : expr) : string =
  match e with
  | EVar (n, _) -> n
  | ELit (LitNumber n, _) -> Printf.sprintf "%g" n
  | EParen (a, _) -> written a
  | EField (o, f, _) -> written o ^ "." ^ f
  | _ -> "\xe2\x80\xa6"

let applied_as_a_fun (shown : string) (args : expr list) : string =
  Printf.sprintf "%s(%s)" shown (String.concat ", " (List.map written args))

let no_bridge (shown : string) (kind : string) (args : expr list) : string =
  Printf.sprintf "`\xe2\x86\xa6` carries a value along a bridge: `%s` is a %s, and it is applied by \
                  writing its arguments, %s" shown kind (applied_as_a_fun shown args)

(* a bridge: an equivalence, or a path between types *)
let is_bridge (t : ty) : bool =
  equiv_ends t <> None || (match t with TyId (TyUniverse _, _, _) -> true | _ -> false)

(* What follows the dot: a part of a pair, or a field. *)
let read_part (e : expr) (name : string) (loc : location) : expr =
  match name with
  | "fst" -> EFst (e, loc)
  | "snd" -> ESnd (e, loc)
  | _ -> EField (e, name, loc)

(* Each arrow goes to its own kind of target: ↦ along a bridge, ↪ to an arm. *)
let arrow_refusal (env : Tyenv.env) (name : string) (args : expr list) (loc : location)
    : (Error_codes.code * string) option =
  let shown = Str.global_replace (Str.regexp_string "__") "." name in
  let is_arm =
    Tyenv.lookup_fun env name = None && Tyenv.lookup_var env name = None
    && (Tyenv.lookup_sum_constructor env name <> [] || qualified_arm_of env name <> None) in
  let is_fun = Tyenv.lookup_fun env name <> None || Tyenv.lookup_var env name <> None in
  let bridge = match Tyenv.lookup_var env name, Tyenv.lookup_fun env name with
    | Some t, _ -> is_bridge t
    | None, Some fs -> fs.Tyenv.fs_params = [] && is_bridge fs.Tyenv.fs_return
    | None, None -> false in
  match arrow_kind name loc with
  | _ when name = "transport" -> None
  | Some Surface_ast.Apply when is_fun && not bridge -> Some (Error_codes.Writing_refused, no_bridge shown "fun" args)
  | Some Surface_ast.Apply when Hit_env.cell_of_place name <> None && not is_arm ->
      Some (Error_codes.Writing_refused, no_bridge shown "cell" args)
  | Some Surface_ast.Apply when is_arm ->
      Some (Error_codes.Type_check, Printf.sprintf "%s is an arm: an injection is written x \xe2\x86\xaa %s" shown shown)
  | Some Surface_ast.Inject when is_fun ->
      Some (Error_codes.Type_check, Printf.sprintf "%s is a fun: it is applied by writing its arguments, %s" shown (applied_as_a_fun shown args))
  | Some Surface_ast.Inject when not is_arm ->
      Some (Error_codes.Type_check, Printf.sprintf "%s is no arm of a coproduct" shown)
  | _ -> None

(* ─── a parameter that uses a signature ───────────────────────────────────
   A call of `fun f<T uses Monoid>` writes the arguments of f; the arrows of the
   model come from here. The model is a pair: the place of the values and the
   algebra it is a model of. A place may be a model of the signature in more
   than one way, and then the call must name the algebra. *)

let bounded_target (env : Tyenv.env) (name : string) (args : expr list)
    : (string * Surface_ast.bounded_fun) option =
  let of_name n =
    match Hashtbl.find_opt Surface_ast.bounded_funs n with
    | Some bf when bf.bf_written = List.length args && Tyenv.lookup_fun env n <> None -> Some (n, bf)
    | _ -> None in
  match of_name name with
  | Some _ as found -> found
  | None ->
      (match !current_home with
       | Some h -> of_name (h ^ "__" ^ name)
       | None -> None)

(* `Additive.op(a, b)`: the operation of an algebra called on values, outside
   the statements of its laws, where it is the symbol of the theory. *)
let instance_operation (env : Tyenv.env) (name : string) : (string * string) option =
  match Method_sugar.split_method_name name with
  | Some (a, op)
    when Hashtbl.mem Surface_ast.algebra_places a
         && not (List.mem a env.Tyenv.current_effects)
         && List.mem op (Option.value ~default:[] (Hashtbl.find_opt Surface_ast.algebra_ops a)) ->
      Some (a, op)
  | _ -> None

(* The place of a value's type: a fused primitive has its face. *)
let place_of_value (t : ty) : string option =
  match t with
  | TyUser p | TyVar p -> Some p
  | TyApp (p, _) -> Some p
  | TyPrim "text" -> Some "Text"
  | TyPrim "number" -> Some "Number"
  | TyPrim "boolean" -> Some "Boolean"
  | TyPrim "i64" -> Some "Int64"
  | _ -> None

let resolve_model (env : Tyenv.env) ~(called : string) ~(signature : string)
    ~(named : string option) (value : string option) (loc : location)
    : (string * string) tc_result =
  let is_algebra a = Hashtbl.mem Surface_ast.algebra_places a in
  let structures_of p =
    List.filter (fun a -> Surface_ast.is_model_of a signature)
      (Option.value ~default:[] (Hashtbl.find_opt Surface_ast.place_algebras p)) in
  let no_value () = err loc (Printf.sprintf
      "the call of %s: no argument fixes the values of the parameter that uses %s"
      called signature) in
  if not (is_algebra signature) then
    err loc (Printf.sprintf "the parameter of %s uses %s, which is no algebra: an algebra is a place written `is algebra` or `this <` an algebra"
               called signature)
  else
  match named with
  | Some a when is_algebra a ->
      if not (Surface_ast.is_model_of a signature) then
        err loc (Printf.sprintf "the call of %s names %s, which is no %s: %s has no `this <` that reaches it"
                   called a signature a)
      else
        (match value with
         | None -> no_value ()
         | Some p ->
             (match List.filter (fun b -> Surface_ast.is_model_of b a) (structures_of p) with
              | b :: _ -> ok (p, b)
              | [] when p = a && Hashtbl.mem Surface_ast.carrier_models a ->
                  (* an instance on a carrier is a model of itself *)
                  ok (a, a)
              | [] -> err loc (Printf.sprintf
                  "the call of %s names %s, but %s is no model of it: the place does not `uses algebra %s`"
                  called a p a)))
  | named ->
      let place = match named with Some p -> Some p | None -> value in
      (match place with
       | None -> no_value ()
       | Some p when Tyenv.lookup_place env p = None
                     && Hashtbl.find_opt Surface_ast.place_algebras p = None ->
           err loc (Printf.sprintf "the call of %s: %s does not use %s, and the parameter takes a model of it"
                      called p signature)
       | Some p ->
           (match structures_of p with
            | [a] -> ok (p, a)
            | [] -> err loc (Printf.sprintf
                "the call of %s: %s does not use %s, and the parameter takes a model of it: a place that `uses algebra %s`, or an algebra below it"
                called p signature signature)
            | several ->
                err loc (Printf.sprintf
                  "the call of %s is ambiguous: %s has %d structures that use %s (%s); name the one: %s<%s>(...)"
                  called p (List.length several) signature (String.concat ", " several)
                  called (List.hd several))))

(* the values in the tail of a fun on error, by span (see tail_escape) *)
let tail_values : (string * int * int * int * int, unit) Hashtbl.t = Hashtbl.create 16

(* The one point where an expression of the program becomes an index of a type:
   an endpoint of a path, the term argument of a place. An index is a value: it
   does not read a variable, which can change under it (Landin; Harper ch. 34). *)
let index_of (env : Tyenv.env) (loc : location) (e : expr) : ty_term tc_result =
  match List.find_opt (Tyenv.is_cell env)
          (List.sort_uniq compare (Desugar.free_vars_in_expr [] e)) with
  | Some c ->
      err_coded Error_codes.Index_impure loc (Printf.sprintf
        "the index of a type reads the variable `%s`: the index of a type is a value, \
         and a variable can change under it. Bind its value first, `v := %s`, and \
         make the path on `v`." c c)
  | None -> ok (TyTermExpr e)

(* The indices of a type written in the program, each read by index_of. *)
let rec indices_of (env : Tyenv.env) (loc : location) (t : ty) : unit tc_result =
  let each ts = List.fold_left (fun acc t ->
      let* () = acc in indices_of env loc t) (ok ()) ts in
  let term (TyTermExpr e) = let* _ = index_of env loc e in ok () in
  match t with
  | TyId (a, x, y) -> let* () = indices_of env loc a in let* () = term x in term y
  | TyPathP ((_, a), x, y) -> let* () = indices_of env loc a in let* () = term x in term y
  | TyEl c -> term c
  | TyApp (n, args) ->
      let terms = match Hashtbl.find_opt Surface_ast.place_term_params n with
        | Some (ps, ts) -> List.filter_map (fun (p, a) ->
            if List.mem_assoc p ts then Some a else None)
            (try List.combine ps args with Invalid_argument _ -> [])
        | None -> [] in
      let* () = List.fold_left (fun acc a ->
          let* () = acc in
          match a with
          | TyUser x -> let* _ = index_of env loc (EVar (x, loc)) in ok ()
          | _ -> ok ()) (ok ()) terms in
      each (List.filter (fun a -> not (List.memq a terms)) args)
  | TyPi (_, a, b) | TySigma (_, a, b) | TyArrow (a, b) | TyMap (a, b) -> each [a; b]
  | TyChannel a -> each [a]
  | _ -> ok ()

(* The house of an internal fun, read from outside it: called or named as a value, the fun is no
   arrow of the interface. *)
let internal_to_another (name : string) : string option =
  match Hashtbl.find_opt internal_homes name with
  | Some h when !current_home <> Some h -> Some h
  | _ -> None

let reached_from_outside (name : string) (loc : location) : ty tc_result =
  let h = Hashtbl.find internal_homes name in
  let base = let lp = String.length h + 2 in
    String.sub name lp (String.length name - lp) in
  err_coded Error_codes.Internal_reached loc (Printf.sprintf
    "%s.%s is internal to %s: it is part of how %s is built, reachable \
     only from the funs of %s"
    h base h h h)

(* The type of the point [arm] of the coproduct [c], written at [loc]. A point of a generic
   coproduct is a point of one instance of it: its parameters are unknowns of this place, which
   the use fixes. *)
let type_of_point (env : Tyenv.env) (arm : string) (c : string) (loc : location) : ty =
  match Tyenv.named_sum_params env c with
  | [] -> TyUser c
  | ps -> TyApp (c, List.map (fun v -> Ty_subst.call_unknown arm v loc) ps)

(* An arrow is its name and its domain. A bare name that no fun of the program carries may still be
   the arrow of one or more houses: there the call wants the house, and the refusal says which. *)
let houses_of_arrow (env : Tyenv.env) (name : string) : string list =
  let sfx = "__" ^ name in
  let n = String.length sfx in
  List.sort_uniq compare
    (List.filter_map (fun ((k : string), _) ->
         let lk = String.length k in
         if lk > n && String.sub k (lk - n) n = sfx then
           let house = String.sub k 0 (lk - n) in
           if house <> "" && house.[0] <> '_' then Some house else None
         else None)
       env.Tyenv.funs)

let in_the_houses (name : string) (houses : string list) : string =
  let arrows = List.map (fun h -> h ^ "." ^ name) houses in
  match arrows with
  | [ one ] ->
      Printf.sprintf
        "%s is in the house %s: an arrow is its name and its domain, so write %s"
        name (List.hd houses) one
  | _ ->
      Printf.sprintf
        "%s is in %d houses, %s: an arrow is its name and its domain, so write the house"
        name (List.length arrows) (String.concat ", " arrows)

let rec infer (env : Tyenv.env) (ctx : Reduce.ctx) (e : expr) : ty tc_result =
  let before = !Surface_ast.bind_count in
  let r = Result.map deref_lambda_unknown (infer_node env ctx e) in
  (match r with Ok t -> note_conditional e before t | Error _ -> ());
  r

(* The call at the model each parameter resolves to. Inside a fun whose own
   parameter uses a signature, that parameter stays abstract: the arrows passed
   on are the ones received. *)
and elaborate_bounded_call env ctx name (bf : Surface_ast.bounded_fun) args loc : ty tc_result =
  let* arg_tys =
    List.fold_right (fun a acc ->
        let* rest = acc in
        let* t = infer env ctx a in
        ok (t :: rest)) args (ok []) in
  let fs = Option.get (Tyenv.lookup_fun env name) in
  let written = List.filteri (fun i _ -> i < bf.bf_written) fs.fs_params in
  let fresh = List.map (fun v -> (v, Ty_subst.fresh_metavar ())) bf.bf_tparams in
  let sigma = List.fold_left2 (fun sg (_, pt) at ->
      match Ty_subst.try_unify (Ty_subst.apply_subst sg (Ty_subst.subst_type_vars fresh pt))
              (Ty_subst.apply_subst sg at) with
      | Ok s -> Ty_subst.compose_subst s sg
      | Error _ -> sg) Ty_subst.empty_subst written arg_tys in
  let targs = Option.value ~default:[]
      (Hashtbl.find_opt Surface_ast.explicit_type_args (Surface_ast.site_of loc)) in
  let* () =
    if targs <> [] && List.length targs <> List.length bf.bf_tparams then
      err loc (Printf.sprintf "%s has %d type parameters, and the call names %d"
                 name (List.length bf.bf_tparams) (List.length targs))
    else ok () in
  let named_of t =
    if targs = [] then None
    else List.find_map (fun (v, a) -> if v = t then Some a else None)
        (List.combine bf.bf_tparams targs) in
  let value_of t = place_of_value (Ty_subst.apply_subst sigma (List.assoc t fresh)) in
  (* a parameter of the fun being checked, abstract in it, gives what it received *)
  let abstract_in_here x (members : Surface_ast.bound_member list) =
    List.exists (function
        | Surface_ast.BoundOp m -> Tyenv.lookup_var env (Surface_ast.bound_param x m) <> None
        | Surface_ast.BoundLaw _ -> false) members in
  let* dictionary =
    List.fold_right (fun (t, signature, members) acc ->
        let* rest = acc in
        let named = named_of t and value = value_of t in
        let abstract = match named, value with
          | Some x, _ | None, Some x when abstract_in_here x members -> Some x
          | _ -> None in
        match abstract with
        | Some x ->
            ok (List.map (function
                | Surface_ast.BoundOp m -> EVar (Surface_ast.bound_param x m, loc)
                | Surface_ast.BoundLaw q ->
                    if Tyenv.lookup_var env (Surface_ast.bound_param x q) <> None
                    then EVar (Surface_ast.bound_param x q, loc)
                    else ELit (LitBool false, loc)) members @ rest)
        | None ->
            let* (place, model) = resolve_model env ~called:name ~signature ~named value loc in
            let states law = match Tyenv.lookup_place env model with
              | Some apd -> Algebra_check.states_by_law apd law
              | None -> false in
            ok (List.map (function
                | Surface_ast.BoundOp m ->
                    let arrow = place ^ "__" ^ Surface_ast.model_fun place model m in
                    (* a constant of the model is a value; only an arrow is passed as one *)
                    (match Tyenv.lookup_fun env arrow with
                     | Some f when f.fs_params <> [] ->
                         Hashtbl.replace Surface_ast.model_arrows arrow ()
                     | _ -> ());
                    EVar (arrow, loc)
                | Surface_ast.BoundLaw q -> ELit (LitBool (states q), loc)) members @ rest))
      bf.bf_bounds (ok []) in
  let call = ECall (name, args @ dictionary, loc) in
  Hashtbl.replace Surface_ast.elaborated_calls (Surface_ast.span_of loc) call;
  if dictionary = [] then err loc (Printf.sprintf "%s has no arrows of a model to receive" name)
  else infer env ctx call

and infer_node (env : Tyenv.env) (ctx : Reduce.ctx) (e : expr) : ty tc_result =
  match e with
  | ELit (l, _) -> ok (ty_of_literal l)

  | ENew (place_name, _, loc) when Tyenv.is_synthetic_place env place_name ->
      arm_mediatrice_err env place_name loc

  | ECall (name, args, loc) when bounded_target env name args <> None ->
      let (target, bf) = Option.get (bounded_target env name args) in
      elaborate_bounded_call env ctx target bf args loc

  | ECall (name, (first :: _ as args), loc)
    when instance_operation env name <> None
         && not (Hashtbl.mem Surface_ast.own_instance_calls (Surface_ast.span_of loc)) ->
      let site = Surface_ast.span_of loc in
      (match Hashtbl.find_opt Surface_ast.instance_call_types site with
       | Some t -> ok t
       | None ->
           let (algebra, op) = Option.get (instance_operation env name) in
           let* v = infer env ctx first in
           let* t =
             if Hashtbl.mem Surface_ast.carrier_models algebra
                && Tyenv.lookup_fun env name <> None && v = TyUser algebra then begin
               (* on a value of the instance itself, the operation is its own fun *)
               Hashtbl.replace Surface_ast.own_instance_calls site ();
               infer env ctx (ECall (name, args, loc))
             end else
               let* (place, model) = resolve_model env ~called:name ~signature:algebra
                   ~named:(Some algebra) (place_of_value v) loc in
               let target = place ^ "__" ^ Surface_ast.model_fun place model op in
               let call = ECall (target, args, loc) in
               Hashtbl.replace Surface_ast.elaborated_calls site call;
               infer env ctx call in
           Hashtbl.replace Surface_ast.instance_call_types site t;
           ok t)

  | EVar (name, loc)
    when Tyenv.lookup_var env name = None
         && (match Hit_env.cell_of_place name with
             | Some (_, c) -> c.Hit_env.hpc_params = []
             | None -> false) ->
      Hashtbl.replace Surface_ast.cell_sites (loc.file, loc.start_line, loc.start_col, name) ();
      infer_cell env ctx name [] loc

  | ECall (name, args, loc)
    when Tyenv.lookup_fun env name = None && Tyenv.lookup_var env name = None
         && arrow_kind name loc = None
         && Hit_env.cell_of_place name <> None ->
      Hashtbl.replace Surface_ast.cell_sites (loc.file, loc.start_line, loc.start_col, name) ();
      infer_cell env ctx name args loc

  | EHITElim (EVar ("__match", _), branches, x, loc)
    when scrutinee_has_cells env ctx x ->
      cell_match env ctx branches x loc None

  | ECall (name, args, loc)
    when Tyenv.lookup_fun env name = None && Tyenv.lookup_var env name = None
         && gone_name name <> None && arrow_kind name loc = None
         && not (match args with
             | recv :: _ :: _ -> field_holds_a_fun env ctx name recv loc
             | _ -> false) ->
      err_coded Error_codes.Writing_refused loc (Option.get (gone_name name))

  | ECall ("apply_move", args, loc) ->
      let m = match args with EVar (m, _) :: _ -> m | _ -> "M" in
      err_coded Error_codes.Writing_refused loc (Printf.sprintf
        "`apply_move` is a second way to apply a move: a move is applied like a fun, %s(s)" m)

  (* A move from P to Q applied: its argument is a section of P, its value a section of Q. *)
  | ECall (name, args, loc) when move_ends env name <> None ->
      let (src, dst) = Option.get (move_ends env name) in
      (match args with
       | [arg] ->
           let* () = check env ctx arg (TyUser src) in
           Hashtbl.replace Surface_ast.elaborated_calls (Surface_ast.span_of loc)
             (ECall ("apply_move", [EVar (name, loc); arg], loc));
           ok (TyUser dst)
       | _ ->
           err loc (Printf.sprintf "%s is a move from %s to %s: it applies to one section of %s"
                      name src dst src))

  | ECall (name, args, loc) when nullary_refusal env name args loc <> None ->
      err loc (Option.get (nullary_refusal env name args loc))

  (* a ↦ add(y): the call of a fun that waits for one argument more *)
  | ECall ("transport", ECall (f, ys, _) :: xs, loc)
    when arrow_kind "transport" loc = Some Surface_ast.Apply
         && (match Tyenv.lookup_fun env f with
             | Some fs -> List.length fs.Tyenv.fs_params = List.length ys + List.length xs
             | None -> false) ->
      err_coded Error_codes.Writing_refused loc
        (no_bridge (Str.global_replace (Str.regexp_string "__") "." f) "fun" (xs @ ys))

  (* a bridge that a name gives, a path between types or a point of the program: the transport
     along it *)
  | ECall (name, [x], loc)
    when arrow_kind name loc = Some Surface_ast.Apply && name <> "transport"
         && arrow_refusal env name [x] loc = None
         && (match Tyenv.lookup_var env name, Tyenv.lookup_fun env name with
             | Some t, _ -> equiv_ends t = None && is_bridge t
             | None, Some _ -> true
             | None, None -> false) ->
      Hashtbl.replace Surface_ast.arrow_sites
        (loc.file, loc.start_line, loc.start_col, "transport") Surface_ast.Apply;
      let call = ECall ("transport", [EVar (name, loc); x], loc) in
      Hashtbl.replace Surface_ast.elaborated_calls (Surface_ast.span_of loc) call;
      infer env ctx call

  | ECall (name, args, loc) when arrow_refusal env name args loc <> None ->
      (let (code, msg) = Option.get (arrow_refusal env name args loc) in err_coded code loc msg)

  (* e.f(x), where f is a field of the place of e that holds a fun: the field applied *)
  | ECall (name, (recv :: (_ :: _ as args)), loc) when field_holds_a_fun env ctx name recv loc ->
      let call = EApp (read_part recv name loc, args, loc) in
      Hashtbl.replace Surface_ast.elaborated_calls (Surface_ast.span_of loc) call;
      infer env ctx call

  | ECall (name, _ :: _, loc)
    when qualified_arm_of env name <> None && Tyenv.lookup_fun env name = None
         && arrow_kind name loc <> Some Surface_ast.Inject ->
      err loc (Printf.sprintf "an injection into a qualified arm is written x \xe2\x86\xaa %s"
                 (Str.global_replace (Str.regexp_string "__") "." name))

  | ECall (name, args, loc) when is_arm_injection env name loc ->
      Hashtbl.replace Surface_ast.arm_call_sites (loc.file, loc.start_line, loc.start_col, name) ();
      infer env ctx (EHITConstr (name, args, loc))

  | EHITElim (EVar ("__match", _), branches, x, loc)
    when reads_place_arm_fields env branches ->
      place_arm_match env ctx branches x loc None

  | EField (EVar (c, _), arm, loc)
    when Tyenv.lookup_var env c = None
         && (match coproduct_arm env c arm with
             | Some v -> v.v_args = [] | None -> false) ->
      (* `C.arm`: the point of a nullary arm, injected into the coproduct the
         qualifier names. Lowered as the bare point at this site. *)
      Hashtbl.replace bare_point_sites (site_of loc) (arm, c);
      Hashtbl.replace Surface_ast.qualified_arm_sites (site_of loc) (c, arm);
      (match Hashtbl.find_opt Surface_ast.fusion_places c with
       | Some prim -> ok (TyPrim prim)
       | None -> ok (type_of_point env arm c loc))

  | ECall (name, args, loc)
    when Tyenv.lookup_fun env name = None
         && (match qualified_arm_of env name with
             | Some (c, arm) ->
                 (match coproduct_arm env c arm with
                  | Some v -> v.v_args <> [] | None -> false)
             | None -> false) ->
      (* `C.arm(..)`: the injection of a payload arm into C. A payload arm is
         listed by one coproduct only (check_decl), so the constructor rule
         below types it; the site keeps the qualifier for the desugar. *)
      let (c, arm) = Option.get (qualified_arm_of env name) in
      Hashtbl.replace Surface_ast.qualified_arm_sites (site_of loc) (c, arm);
      infer env ctx (EHITConstr (arm, args, loc))

  | EApp (f, args, loc) ->
      let* f_ty = infer env ctx f in
      (* each argument is a point of the domain, whatever the head is *)
      let rec apply ft = function
        | [] -> ok ft
        | a :: rest ->
            (match ft with
             | TyArrow (dom, cod) ->
                 let* () = check env ctx a dom in apply cod rest
             | TyPi (v, dom, cod) ->
                 (* a dependent function: its value at the argument has the
                    codomain at that argument *)
                 let* () = check env ctx a dom in
                 apply (subst_evar_in_ty v a cod) rest
             | TyVar v -> err loc (Printf.sprintf
                 "a value of the abstract type %s admits no operation: inside a \
                  generic function it can only be passed on (its type is known \
                  only at each call)" v)
             | other ->
                 err loc (Printf.sprintf
                   "application: head is not a function, got %s"
                   (Tyenv.ty_to_string other)))
      in apply f_ty args

  | EHITElim (EVar ("__match", _), branches, x, loc) ->
      (* `match x { ctor => v, .. }`: a non-dependent HIT eliminator whose motive
         is SYNTHESIZED. Infer the scrutinee's HIT type for the motive domain,
         and take the first POINT branch body (a plain value, not a `walk`) as a
         witness of the result type, giving the constant motive
         `fun(_: HIT) => <body> : HIT -> T`. Then reuse the standard rule below.
         A point branch that references its own payload binders cannot serve as
         the constant witness (payload-carrying HITs) — those keep hit_elim. *)
      let* x_ty = infer env ctx x in
      (match x_ty with
       | TyPrim p when Hashtbl.mem Surface_ast.fusion_of_prim p ->
           Hashtbl.replace Surface_ast.fused_elim_sites
             (loc.file, loc.start_line, loc.start_col) ()
       | _ -> ());
      record_match_coproduct env loc x_ty;
      (* a context the arms refine is not the outer env: no branch can be a
         witness read there *)
      let refines_context = match x with
        | EVar (xv, _) ->
            List.exists (fun (y, t) -> y <> xv && ty_mentions_evar xv t) env.E.vars
        | _ -> false in
      let point_body =
        if refines_context then None else
        List.fold_left
          (fun acc (_ctor, pat, body) ->
             let vars = pat_bound_names pat in
             match acc, body with
             | Some _, _ -> acc
             | None, EPathAbs _ -> None
             (* The synthesized motive is CONSTANT (fun _ => witness), so the
                witness body must type-check in the OUTER env. A point branch
                whose body reads its own payload binders (e.g. `Lit(n) => n`)
                cannot serve as that witness; skip it and keep looking for a
                base case whose body is closed (e.g. `Nil => 0`). The chosen
                type is then checked against every branch body in ITS branch
                env below, so payload-using branches are still verified. *)
             | None, v ->
                 let fv = free_vars_expr v in
                 if List.exists (fun b -> List.mem b fv) vars
                 then None else Some v)
          None branches
      in
      (match point_body with
       | None ->
           (* binder-aware synthesis: no closed base branch, but the payload
              TYPES are in the signature — infer the first point branch's body
              UNDER ITS BINDERS; that type is the constant motive, and every
              branch is then checked against it in its own env (the checking
              rule). This is what makes `match r { Number as v => v, E as e
              => ... }` synthesizable without a base case. *)
           (match hit_signature_of env x_ty with
            | None ->
                err loc "match: cannot synthesize the result type (the \
                         scrutinee is not an inductive/coproduct)."
            | Some (_, sig_) ->
                let first_point =
                  List.find_opt
                    (fun (ctor, _, body) ->
                       (match body with EPathAbs _ -> false | _ -> true)
                       && Hit_env.find_constructor
                            [sig_.Hit_env.hit_name, sig_] ctor <> None)
                    branches in
                (match first_point with
                 | None ->
                     err loc "match: cannot synthesize the result type \
                              (no point branch)."
                 | Some (ctor, pat, body) ->
                     let params =
                       match Hit_env.find_constructor
                               [sig_.Hit_env.hit_name, sig_] ctor with
                       | Some (_, kind) -> Hit_env.constructor_params kind
                       | None -> [] in
                     let vars = pat_bound_names pat in
                     let benv =
                       if List.length vars = List.length params then
                         let (renv, _) = branch_context env x (Some (ctor, vars)) vars loc in
                         Tyenv.add_vars renv
                           (List.filter (fun (n, _) -> n <> "_")
                              (List.combine vars (List.map snd params)))
                       else env in
                     let* motive_ty = infer benv ctx body in
                     (* check every branch against the constant motive *)
                     let* () =
                       List.fold_left (fun acc (c2, p2, b2) ->
                         let* () = acc in
                         let params2 =
                           match Hit_env.find_constructor
                                   [sig_.Hit_env.hit_name, sig_] c2 with
                           | Some (_, k2) -> Hit_env.constructor_params k2
                           | None -> [] in
                         let vars2 = pat_bound_names p2 in
                         let benv2 =
                           if List.length vars2 = List.length params2 then
                             let arm2 = if c2 = "_" then None else Some (c2, vars2) in
                             let (renv, _) = branch_context env x arm2 vars2 loc in
                             Tyenv.add_vars renv
                               (List.filter (fun (n, _) -> n <> "_")
                                  (List.combine vars2 (List.map snd params2)))
                           else env in
                         check benv2 ctx b2 motive_ty)
                         (ok ()) branches in
                     ok motive_ty))
       | Some body ->
           let motive = ELam ([("__m", x_ty)], body, loc) in
           infer env ctx (EHITElim (motive, branches, x, loc)))
  | EHITElim (c, branches, x, loc) ->
      (* hit_elim(C, [ctor => v, ...], x), Tarski-typed.
       *   target x : a HIT (known by name in Hit_env)
       *   motive C : HIT -> Type   (lands in the universe)
       *   point ctor: v : El(C ctor)
       *   result    : El(C x)
       * Path constructors carry a dependent (path-over) type; their branches
       * are inferred and accepted, and the dependent path-over check is not
       * performed here. *)
      let* c_ty = infer env ctx c in
      let* x_ty =
        match c_ty with
        | TyArrow (domain, _) | TyPi (_, domain, _) ->
            let* () = check env ctx x domain in
            ok domain
        | _ -> err loc "hit_elim: motive must be a function from the HIT"
      in
      record_match_coproduct env loc x_ty;
      let sig_of_variants name variants =
        let points =
          List.map
            (fun variant ->
               let params =
                 List.mapi
                   (fun i ty -> (Printf.sprintf "arg%d" i, ty))
                   variant.v_args
               in
               { Hit_env.pc_name = variant.v_name;
                 pc_params = params;
                 pc_result = x_ty })
            variants
        in
        (name,
         { Hit_env.hit_name = name; hit_type_params = [];
           hit_points = points; hit_paths = [] })
      in
      let hit_signature =
        match x_ty with
        | TySum variants | TySumIn (variants, _) ->
            Some (sig_of_variants (Tyenv.type_tag x_ty) variants)
        | TyApp _ ->
            Option.map (fun (n, vs) -> sig_of_variants n vs) (named_sum_instance env x_ty)
        | TyPrim n | TyPrimIn (n, _) | TyUser n ->
            (* a named sum (`inductive Tree = ...`) resolves to its variants; else a
               built-in HIT; else not an inductive. *)
            (match named_sum_instance env (TyUser n) with
             | Some (_, variants) -> Some (sig_of_variants n variants)
             | None ->
                 Option.map (fun sig_ -> (n, sig_))
                   (Hit_env.lookup !Hit_env.registry n))
        | _ -> None in
      (match hit_signature with
       | None ->
           err loc (Printf.sprintf "hit_elim: target is not a higher inductive type (got %s)"
                      (Tyenv.ty_to_string x_ty))
       | Some (hname, sig_) ->
                let rec lands_in_universe = function
                  | TyArrow (_, cod) | TyPi (_, _, cod) -> lands_in_universe cod
                  | TyUniverse _ -> true
                  | _ -> false in
                let handled = List.map (fun (name, _, _) -> name) branches in
                let rec duplicate = function
                  | [] -> None
                  | n :: ns -> if List.mem n ns then Some n else duplicate ns
                in
                let* () =
                  match duplicate handled with
                  | Some name ->
                      err loc (Printf.sprintf
                        "hit_elim: duplicate branch for constructor %s" name)
                  | None -> ok ()
                in
                let* () = judge_branches hname sig_ branches loc
                    (Printf.sprintf "hit_elim: missing branch(es): %s") in
                let concrete_param_types ctor params =
                  match x with
                  | EHITConstr (scrut_ctor, args, _) when scrut_ctor = ctor
                    && List.length args = List.length params ->
                      let rec infer_all acc = function
                        | [] -> ok (List.rev acc)
                        | arg :: rest ->
                            let* ty = infer env ctx arg in
                            infer_all (ty :: acc) rest
                      in
                      infer_all [] args
                  | _ -> ok (List.map snd params)
                in
                let constructor ctor =
                  match Hit_env.find_constructor [hname, sig_] ctor with
                  | Some (_, kind) -> ok kind
                  | None -> err loc (Printf.sprintf
                      "hit_elim: constructor %s does not belong to %s"
                      ctor hname)
                in
                (* co-mediatrice: a field pattern (`Cons { head tail }`)
                   binds projections BY NAME. On the bridge a registry arm's
                   projections are `_1.._n` (the synthesis convention);
                   declared arm places will supply their real names here.
                   Resolution happens ONCE, then the whole rule below works on
                   positional binders as it always did. *)
                let* branches =
                  let* rev =
                    List.fold_left (fun acc (ctor, pat, v) ->
                      let* acc = acc in
                      match pat with
                      | PatVars vs -> ok ((ctor, vs, v) :: acc)
                      | PatWitness w ->
                          let* kind = constructor ctor in
                          let n = List.length (Hit_env.constructor_params kind) in
                          if n = 1 then ok ((ctor, [w], v) :: acc)
                          else err loc (Printf.sprintf
                            "match %s as %s: the witness binds a SINGLE payload \
                             (this arm has %d); use field patterns or the bare \
                             point" ctor w n)
                      | PatFields _ ->
                          let* kind = constructor ctor in
                          let n = List.length (Hit_env.constructor_params kind) in
                          let fields =
                            List.init n (fun i -> Printf.sprintf "_%d" (i + 1)) in
                          (match pat_to_binders ~fields pat with
                           | Ok vs -> ok ((ctor, vs, v) :: acc)
                           | Error bad -> err loc (Printf.sprintf
                               "match %s { ... }: no projection named '%s' on \
                                this arm (bridge projections are _1.._%d)"
                               ctor bad n)))
                      (ok []) branches
                  in ok (List.rev rev)
                in
                let branch_env ctor vars params =
                  if List.length vars <> List.length params then
                    err loc (Printf.sprintf
                      "hit_elim: branch %s expects %d payload binder(s), got %d"
                      ctor (List.length params) (List.length vars))
                  else
                    let* tys = concrete_param_types ctor params in
                    let is_point = match Hit_env.find_constructor [hname, sig_] ctor with
                      | Some (_, Hit_env.KPoint _) -> true
                      | _ -> false in
                    let (renv, _) =
                      branch_context env x (if is_point then Some (ctor, vars) else None)
                        vars loc in
                    ok (Tyenv.add_vars renv (List.combine vars tys))
                in
                if lands_in_universe c_ty then
                  (* Tarski dependent eliminator: point branch : El(C ctor),
                   * path branch : El(C(ctor@i)) (path-over), result : El(C x). *)
                  let rec check_branches = function
                    | [] -> ok ()
                    | ("_", _, _) :: _ ->
                        err loc "hit_elim: the wildcard `_` needs a non-dependent \
                                 motive; with a dependent motive list every constructor"
                    | (ctor, vars, v) :: rest ->
                        let* kind = constructor ctor in
                        let params = Hit_env.constructor_params kind in
                        let* branch_env = branch_env ctor vars params in
                        let ctor_expr =
                          EHITConstr
                            (ctor, List.map (fun name -> EVar (name, loc)) vars, loc)
                        in
                        (match kind with
                         | Hit_env.KPoint _ ->
                             let expected =
                               TyEl (TyTermExpr (EApp (c, [ctor_expr], loc))) in
                             let* () = check branch_env ctx v expected in
                             check_branches rest
                         | Hit_env.KPath _ ->
                             (match v with
                              | EPathAbs (i, body, _) ->
                                  let line_i =
                                    TyEl (TyTermExpr
                                      (EApp (c,
                                        [EPathApp (ctor_expr, DIVar i, loc)], loc)))
                                  in
                                  let* () = check branch_env ctx body line_i in
                                  check_branches rest
                              | _ -> err loc (Printf.sprintf
                                  "hit_elim: path branch %s must be a path abstraction (walk i => ...)"
                                  ctor)))
                  in
                  let* () = check_branches branches in
                  ok (TyEl (TyTermExpr (EApp (c, [x], loc))))
                else
                  (* non-dependent recursor: motive C : HIT -> T for a concrete
                   * T. Point branch : T; path branch walk i => body, body : T
                   * (constant line); result : T. *)
                  (match c_ty with
                   | TyArrow (_, cod) | TyPi (_, _, cod) ->
                       let rec check_rec = function
                         | [] -> ok ()
                         | ("_", vars, v) :: rest ->
                             (* wildcard: binds nothing, body has the result type *)
                             if vars <> [] then
                               err loc "hit_elim: the wildcard branch `_` binds no payload"
                             else
                               let* () = check env ctx v cod in
                               check_rec rest
                         | (ctor, vars, v) :: rest ->
                             let* kind = constructor ctor in
                             let params = Hit_env.constructor_params kind in
                             let* branch_env = branch_env ctor vars params in
                             (match kind with
                              | Hit_env.KPoint _ ->
                                  let* () = check branch_env ctx v cod in
                                  check_rec rest
                              | Hit_env.KPath _ ->
                                  (match v with
                                   | EPathAbs (_, body, _) ->
                                       let* () = check branch_env ctx body cod in
                                       check_rec rest
                                   | _ -> err loc (Printf.sprintf
                                       "hit_elim: path branch %s must be a path abstraction (walk i => ...)"
                                       ctor)))
                       in
                       let* () = check_rec branches in
                       ok cod
                   | _ -> err loc "hit_elim: motive must be a function from the HIT"))

  | EPathApp (p, _d, loc) ->
      (* path application p @ d. p must be a path (Id type); the result is a
       * point of the carrier. The exact endpoint (p@0 = x, p@1 = y) is decided
       * by reduction in the core (PApp); the *type* is the carrier either way. *)
      let* p_ty = infer env ctx p in
      (match p_ty with
       | TyId (carrier, _x, _y) -> ok carrier
       | _ -> err loc "path application (@): the head is not a path (Id type)")

  | EPathAbs (i, e, loc) ->
      (* walk i => e : a path <i> e. Non-dependent typing: the body has type A
       * (the carrier); the path runs e[i:=0] ~> e[i:=1]. Keep the actual
       * endpoint expressions so Dispatcher conversion can normalize path
       * applications and certified deltas; each is an index (index_of). *)
      let* x = index_of env loc (subst_dim_in_expr i DI0 e) in
      let* y = index_of env loc (subst_dim_in_expr i DI1 e) in
      let* a_ty = infer env ctx e in
      ok (TyId (a_ty, x, y))

  | EHITConstr (ctor, args, loc) ->
      (* hit(ctor, args): a HIT constructor. Look it up in the registry.
       *   point constructor -> the HIT itself
       *   path  constructor -> a path Id(HIT, left, right) between its endpoints *)
      let found =
        List.fold_left (fun acc (_name, sig_) ->
          match acc with
          | Some _ -> acc
          | None ->
              if Tyenv.lookup_named_sum env sig_.Hit_env.hit_name <> None
                 || Tyenv.lookup_sum_constructor env ctor <> [] then None
              else if List.exists (fun (p : Hit_env.point_constructor) ->
                                p.Hit_env.pc_name = ctor) sig_.Hit_env.hit_points
              then Some (sig_, `Point)
              else if List.exists (fun (p : Hit_env.path_constructor) ->
                                     p.Hit_env.hpc_name = ctor) sig_.Hit_env.hit_paths
              then Some (sig_, `Path)
              else None)
          None !Hit_env.registry in
      (match found with
       | None when List.length (coproducts_of_arm env ctor) > 1
                   && not (Hashtbl.mem Surface_ast.qualified_arm_sites (site_of loc)) ->
           unnamed_coproduct_err loc ctor (coproducts_of_arm env ctor)
       | None ->
           (* a qualifier names the coproduct of an arm that several list *)
           let qualifier = Option.map fst
               (Hashtbl.find_opt Surface_ast.qualified_arm_sites (site_of loc)) in
           let named_of_ctor env ctor = match qualifier with
             | Some c ->
                 Option.map (fun vs -> (c, vs)) (Tyenv.lookup_named_sum env c)
             | None -> Tyenv.named_sum_of_ctor env ctor in
           (match named_of_ctor env ctor with
            | Some (c, _) ->
                Hashtbl.replace Surface_ast.arm_coproduct_sites (site_of loc) c
            | None -> ());
           (match (match qualifier with
                   | Some c ->
                       (match Tyenv.lookup_named_sum env c with
                        | Some vs ->
                            List.filter_map (fun (v : variant) ->
                                if v.v_name = ctor then Some (vs, v) else None) vs
                        | None -> [])
                   | None -> Tyenv.lookup_sum_constructor env ctor) with
            | [] -> err loc (Printf.sprintf "hit: unknown HIT constructor %s" ctor)
            | [(variants, variant)] ->
                let args = Surface_ast.payload_of_arm (List.length variant.v_args) args loc in
                if List.length args <> List.length variant.v_args then
                  err loc (Printf.sprintf "arm %s: expected %d payload(s), got %d"
                    ctor (List.length variant.v_args) (List.length args))
                else
                  let rec check_args actual expected =
                    match actual, expected with
                    | [], [] -> ok ()
                    | arg :: actual, ty :: expected ->
                        let* () = check env ctx arg ty in
                        check_args actual expected
                    | _ -> assert false
                  in
                  (* A generic named sum is instantiated at its constructor,
                     like a generic call: its parameters become fresh unknowns
                     solved by the arguments. *)
                  let generic =
                    match named_of_ctor env ctor with
                    | Some (name, _) -> Tyenv.named_sum_params env name <> []
                    | None -> false in
                  let* (arg_tys, result) =
                    if not generic then ok (variant.v_args, None) else
                    let name = match named_of_ctor env ctor with
                      | Some (n, _) -> n | None -> assert false in
                    let ps = Tyenv.named_sum_params env name in
                    let fresh = List.map (fun v -> (v, Ty_subst.fresh_metavar ())) ps in
                    let inst = Ty_subst.subst_type_vars fresh in
                    let want = List.map inst variant.v_args in
                    let* got = List.fold_right (fun a acc ->
                      let* acc = acc in let* t = infer env ctx a in ok (t :: acc)) args (ok []) in
                    let sigma = List.fold_left2 (fun sg w g ->
                      match Ty_subst.try_unify (Ty_subst.apply_subst sg w) (Ty_subst.apply_subst sg g) with
                      | Ok s -> Ty_subst.compose_subst s sg
                      | Error _ -> sg) Ty_subst.empty_subst want got in
                    (* a parameter nothing fixes is an error, not a generalization *)
                    let* () =
                      match List.find_opt (fun (_, m) ->
                          List.exists (fun n -> not (Ty_subst.is_lambda_unknown n))
                            (Ty_subst.free_metavars (Ty_subst.apply_subst sigma m))) fresh with
                      | Some (v, _) -> err loc (Printf.sprintf
                          "%s: the parameter %s of %s is fixed neither by the payload nor by \
                           an expected type: write the type where the value is used"
                          ctor v name)
                      | None -> ok () in
                    let close t = Ty_subst.apply_subst sigma t in
                    ok (List.map close want,
                        Some (TyApp (name, List.map (fun (_, m) -> close m) fresh))) in
                  let* () = check_args args arg_tys in
                  (* A named sum is nominal: `hit(Node, ..)` has type `Tree`, not
                     the expanded sum, so it unifies with `Tree`-typed positions
                     (including a constructor's own recursive arguments). An
                     anonymous inline sum keeps its structural type. *)
                  (match result, named_of_ctor env ctor with
                   | Some t, _ -> ok t
                   | None, Some (name, _) -> ok (TyUser name)
                   | None, None ->
                       Hashtbl.replace Surface_ast.arm_coproduct_sites
                         (site_of loc) (Surface_ast.anon_sum_key variants);
                       ok (TySum variants))
            | candidates ->
                let signatures =
                  List.map
                    (fun (variants, _) -> Tyenv.ty_to_string (TySum variants))
                    candidates
                in
                err loc (Printf.sprintf
                  "hit(%s): ambiguous sum constructor; candidates: %s"
                  ctor (String.concat "; " signatures)))
       | Some (sig_, `Point) ->
           let p = List.find (fun (p : Hit_env.point_constructor) ->
                                p.Hit_env.pc_name = ctor) sig_.Hit_env.hit_points in
           if List.length args <> List.length p.Hit_env.pc_params then
             err loc (Printf.sprintf "arm %s: expected %d payload(s), got %d"
                        ctor (List.length p.Hit_env.pc_params) (List.length args))
           else ok (TyUser sig_.Hit_env.hit_name)
       | Some (sig_, `Path) ->
           let p = List.find (fun (p : Hit_env.path_constructor) ->
                                p.Hit_env.hpc_name = ctor) sig_.Hit_env.hit_paths in
           ok (TyId (TyUser sig_.Hit_env.hit_name,
                     TyTermExpr p.Hit_env.hpc_left,
                     TyTermExpr p.Hit_env.hpc_right)))

  | EVar ("psh_id", _) ->
      (* Bare presheaf identity id_A : X -> X (same rule as the psh_id() call
       * form). It lowers to the kernel marker `__id`; the (F-id) law applies. *)
      ok (TyArrow (TyVar "__psh_X", TyVar "__psh_X"))
  | EVar (x, loc) ->
      (* HM let-polymorphism, with priority to the scheme store. If x is bound
       * to a scheme forall a. T, instantiate it with fresh meta-variables at
       * each call site (to support polymorphic use). *)
      (match lookup_scheme x with
       | Some scheme -> ok (Ty_subst.instantiate scheme)
       | None ->
      if Carrier.is_prim_name x
         || Hashtbl.mem Surface_ast.fusion_places x then
        (* A primitive type name in term position is its Tarski code (the
           surface entry point for paths in the universe); a FUSED FACE
           (Number) is the same code as its prim. *)
        ok (TyUniverse 0)
      else
      match Tyenv.lookup_var env x with
       | Some t -> ok t
       | None ->
           (* the bare point: `tt` names the unique point of its terminal arm
              (locals shadow — lookup_var already failed). Record the site for
              the desugar's spine lowering. *)
           match coproducts_of_arm ~nullary:true env x with
           | _ :: _ :: _ as cs -> unnamed_coproduct_err loc x cs
           | [sum_name] ->
               Hashtbl.replace bare_point_sites
                 (loc.file, loc.start_line, loc.start_col) (x, sum_name);
               (match Hashtbl.find_opt Surface_ast.fusion_places sum_name with
                | Some prim ->
                    (* fused coproduct: the point IS a literal of the carrier *)
                    ok (TyPrim prim)
                | None ->
                    ok (type_of_point env x sum_name loc))
           | [] ->
           match Tyenv.lookup_morph_decl env x with
           | Some mp -> ok (TyMorphHandle (Some mp.mp_source, Some mp.mp_target))
           | None ->
           match Tyenv.lookup_fun env x with
           | Some _ when internal_to_another x <> None -> reached_from_outside x loc
           | Some fs ->
               (* a generic function named as a value is a value at one instance: its type
                  parameters are unknowns of this site, which the use fixes, as those of a call *)
               let fs =
                 let tvs = List.concat_map (fun (_, t) -> Ty_subst.type_vars t)
                             fs.fs_params @ Ty_subst.type_vars fs.fs_return in
                 let m = List.map (fun v -> (v, Ty_subst.call_unknown x v loc)) tvs in
                 let fs = if tvs = [] then fs else
                   { fs with fs_params = List.map (fun (n, t) -> (n, Ty_subst.subst_type_vars m t)) fs.fs_params;
                             fs_return = Ty_subst.subst_type_vars m fs.fs_return } in
                 if fs.fs_params <> [] then begin
                   if tvs = [] then Hashtbl.replace Surface_ast.fun_values x ();
                   Hashtbl.replace Surface_ast.fun_value_sites (Surface_ast.span_of loc)
                     (tvs <> [], List.map snd fs.fs_params, fs.fs_return)
                 end;
                 fs in
               if fs.fs_params = [] then ok fs.fs_return
               else
                 let ty =
                   List.fold_right
                     (fun (pname, pty) acc ->
                        (* A function whose result type mentions a parameter is a
                           genuine dependent function (a Pi that binds the name),
                           not an arrow: dropping the binder would leak the
                           parameter as a free variable in the codomain and defeat
                           any comparison against the expected Pi (e.g. an equiv
                           coherence `Pi(a). Id(g(f a), a)`). A non-dependent
                           parameter stays an arrow, unchanged. *)
                        if ty_mentions_evar pname acc then TyPi (pname, pty, acc)
                        else TyArrow (pty, acc))
                     fs.fs_params fs.fs_return
                 in
                 ok ty
           | None ->
               (* try as a move name. *)
               (match Move_engine.lookup_move x with
                | Some md ->
                    let from_p = match md.mv_from with
                      | [p] -> Some p
                      | _ -> None
                    in
                    ok (TyMoveHandle (from_p, md.mv_to))
                | None ->
               (* try as a reduction name. *)
               (match Tyenv.lookup_reduction env x with
                | Some rd -> ok (TyReductionHandle (Some rd.rd_of))
                | None ->
               (* Try as a place name (used in patterns or contexts) *)
               match Tyenv.lookup_place env x with
               | Some _ -> ok (TyUser x)
               | None -> err loc (Printf.sprintf "unknown identifier: %s" x))))

  | EField (obj, "stream", loc) when
      (match obj with
       | EVar (n, _) ->
           (match Tyenv.lookup_var env n with
            | Some (TySubscription _) -> true
            | _ -> false)
       | _ -> false) ->
      (* subscription.stream: materialize the emissions as a stream whose
         element type is the one the subscription carries (the producer's
         declared element). For a place element the site records N (payload
         bytes) so the drain rebuilds DTOs locally; 0 keeps the scalar drain. *)
      let elem =
        (match obj with
         | EVar (n, _) ->
             (match Tyenv.lookup_var env n with
              | Some (TySubscription (_, e)) -> e
              | _ -> TyPrim "number")
         | _ -> TyPrim "number")
      in
      (* a number crosses as itself on the slot ring (0); anything else as
         frames on the byte ring (any n > 0 selects it) *)
      let root = match wire_desc env [] elem with Some r -> r | None -> 0L in
      let n_bytes = if wire_framed root then 256 else 0 in
      Hashtbl.replace substream_site_table (loc.start_line, loc.start_col) n_bytes;
      Hashtbl.replace Surface_ast.wire_elem_roots
        (loc.file, loc.start_line, loc.start_col) root;
      ok (TyChannel elem)

  | EField (obj, fld, loc) ->
      (* No cross-Space field-read gate: a place's space is its filesystem
       * directory; same-binary isolation is physical
       * (`backend=separate` + the process/package boundary), not a field-read
       * type-check. See chapter 10. *)
      let* obj_ty = infer env ctx obj in
      let* obj_ty = bound_or_self env ctx obj obj_ty in
      (match obj_ty with
       | TyVar v -> err loc (Printf.sprintf
                 "a value of the abstract type %s admits no operation: inside a \
                  generic function it can only be passed on (its type is known \
                  only at each call)" v)
       | (TyUser place_name | TyApp (place_name, _)) as pt ->
           let targs = (match pt with TyApp (_, a) -> a | _ -> []) in
           (match Tyenv.lookup_place env place_name with
            | None when Tyenv.lookup_named_sum env place_name <> None ->
                (* a field on every arm: the read is the copairing of the
                   projections of the arms *)
                let arms = Option.get (Tyenv.lookup_named_sum env place_name) in
                let rec field_of_arms acc = function
                  | [] -> ok acc
                  | (v : variant) :: rest ->
                      (match place_arm_fields env v.v_name with
                       | None -> err loc (Printf.sprintf
                           "place %s has no field %s: arm %s is not a place \
                            with fields" place_name fld v.v_name)
                       | Some fs ->
                           (match List.find_opt (fun (f : field_decl) -> f.fd_name = fld) fs, acc with
                            | None, _ -> err loc (Printf.sprintf
                                "place %s has no field %s: arm %s does not expose it"
                                place_name fld v.v_name)
                            | Some f, Some t when t <> f.fd_ty -> err loc (Printf.sprintf
                                "place %s: field %s has different types on its arms"
                                place_name fld)
                            | Some f, _ -> field_of_arms (Some f.fd_ty) rest))
                in
                let* fty = field_of_arms None arms in
                record_match_coproduct env loc (TyUser place_name);
                Hashtbl.replace Surface_ast.union_field_sites (site_of loc)
                  (List.map (fun (v : variant) -> v.v_name) arms);
                ok (Option.get fty)
            | None -> err loc
                (Printf.sprintf "place %s not found while looking up field %s" place_name fld)
            | Some pd ->
                let rec find_field = function
                  | [] -> err loc
                      (Printf.sprintf "place %s has no field %s" place_name fld)
                  | FoField f :: _ when f.fd_name = fld ->
                      (* precise on a type application (Box<number> -> value:number),
                         monomorphic-erased on a bare place; the fields before
                         it are the fields of this same point *)
                      let t = subst_place_tparams pd.pd_type_params targs f.fd_ty in
                      resolve_field_paths env ctx (read_prior_fields
                            (List.map (fun g -> (g, EField (obj, g, loc))) (fields_before pd fld)) t)
                  | _ :: rest -> find_field rest
                in
                find_field pd.pd_members)
       | TyId (carrier, _, _) when fld = "start" || fld = "end" ->
           Hashtbl.replace Surface_ast.path_end_sites (Surface_ast.span_of loc) ();
           ok carrier
       | TyId _ -> err loc (Printf.sprintf
           "a path has two fields, its ends `start` and `end`, and no field %s" fld)
       | TySigma _ -> err loc (Printf.sprintf
           "a pair has two fields, its parts `fst` and `snd`, and no field %s" fld)
       | other -> err loc
           (Printf.sprintf "field access requires a place; got %s"
              (Tyenv.ty_to_string other)))

  | ECall (name, args, loc) when name = "awaits" ->
      (* w.awaits(producer): the receiver must be a wire to a Space; the
         argument is a producer FUNCTION NAME, imported from that same
         Space and declared `Wire<T>`. All three are compile errors
         otherwise (design note, locked). *)
      (* Unified value-receiver form: `w.awaits(producer)` lowers to
         ECall("awaits", [EVar w; EVar producer]). The receiver is the first
         argument; the producer is the rest (a single producer function name). *)
      let recv_e, prod_args =
        (match args with r :: rest -> (r, rest) | [] -> (EVar ("", loc), [])) in
      let* recv_ty = infer env ctx recv_e in
      (match recv_ty with
       | TyWire sp ->
           (match prod_args with
            | [EVar (fname, floc)] ->
                (match Hashtbl.find_opt wire_imports fname with
                 | None ->
                     err floc (Printf.sprintf
                       "Space %s does not declare '%s' (or it is not \
imported: import <module>::%s from %s)" sp fname fname sp)
                 | Some (sp', _m) when sp' <> sp ->
                     err floc (Printf.sprintf
                       "'%s' is imported from Space %s, not %s" fname sp' sp)
                 | Some (_, m) ->
                     let bare =
                       match String.index_opt fname ':' with
                       | Some i -> String.sub fname (i + 2)
                                     (String.length fname - i - 2)
                       | None -> fname
                     in
                     let ret =
                       Hashtbl.find_opt remote_fun_returns (m ^ "::" ^ bare)
                     in
                     (match ret with
                      | Some (Some (TyChannel elem)) ->
                          let sel = Module_prefix.op_selector bare in
                          (match wire_desc env [] elem with
                           | None ->
                               err floc (Printf.sprintf
                                 "'%s' produces %s, and a wire does not carry a %s"
                                 bare (Tyenv.ty_to_string elem) (Tyenv.ty_to_string elem))
                           | Some root ->
                               (* a number on the slot ring (0), anything else
                                  as frames on the byte ring (n > 0) *)
                               let n_bytes = if wire_framed root then 256 else 0 in
                               Hashtbl.replace awaits_site_table
                                 (loc.start_line, loc.start_col) (sp, sel, sel, n_bytes);
                               Hashtbl.replace Surface_ast.wire_elem_roots
                                 (loc.file, loc.start_line, loc.start_col) root;
                               ok (TySubscription (sp, elem)))
                      | Some r ->
                          let shown = (match r with
                            | Some t -> Tyenv.ty_to_string t
                            | None -> "Number") in
                          err floc (Printf.sprintf
                            "'%s' is not a producer: it returns %s; a \
producer is declared `Wire<T>`" bare shown)
                      | None ->
                          err floc (Printf.sprintf
                            "Space %s does not declare '%s'" sp bare)))
            | _ ->
                err loc "awaits takes the name of a producer function")
       | other ->
           err loc (Printf.sprintf
             "awaits needs a wire receiver (w := wire to <Space>), \
got %s" (Tyenv.ty_to_string other)))

  | ECall (("__band" | "__bor" | "__bxor" | "__bnot") as name, args, loc)
    when List.exists (fun a -> match infer env ctx a with
           | Ok t -> is_int64_ty env ctx t | Error _ -> false) args ->
      (* the operators on the bits of a 64-bit integer: and, or, xor, not on
         its two's complement, never through a double; an integral literal
         beside a 64-bit operand is a 64-bit literal, as in arithmetic *)
      let tys = List.map (fun a -> match infer env ctx a with
        | Ok t -> t | Error _ -> TyPrim "unknown") args in
      let t0 = List.find (fun t -> is_int64_ty env ctx t) tys in
      let tys = List.map2 (fun a t -> admit_int_literal env ctx a t t0) args tys in
      if not (List.for_all (fun t -> Dispatcher.type_equal env ctx t t0) tys) then
        err loc (Printf.sprintf "%s needs operands of one type, got %s" name
          (String.concat " and " (List.map Tyenv.ty_to_string tys)))
      else begin
        Hashtbl.replace Surface_ast.int_arith_sites
          (loc.file, loc.start_line, loc.start_col, loc.end_line, loc.end_col)
          ("__i64_" ^ String.sub name 2 (String.length name - 2));
        ok t0
      end
  | ECall ("__is", [e; p], loc) ->
      (* `e is p`: is the value of e the value p. A decidable test, so a Boolean; a value of
         Omega has no such test, it is decided first. *)
      let* t = infer env ctx e in
      if is_prop_ty t then
        err loc "`is` tests a value, and this one is an Omega: a value of Omega becomes a Boolean \
                 only through decide, match decide(p) { Present => .., Absent => .., Unknown => .. }"
      else
        infer env ctx (EBinop (OpEq, e, p, loc))
  | ECall (("__heyt_and" | "__heyt_or" | "__heyt_imp" | "__heyt_not") as name, args, loc)
    when (match args with
          | a :: _ ->
              (match infer env ctx a with
               | Ok (TyUser p as t) ->
                   Hashtbl.mem Surface_ast.algebra_places p
                   && algebra_symbol env (heyting_symbol name) (List.length args) t <> None
               | _ -> false)
          | [] -> false) ->
      (* in the statement of a law of an algebra that writes its operations with
         the connectives of Omega, a connective between values of the algebra
         is its operation: the algebra stands for its carrier *)
      let* t = infer env ctx (List.hd args) in
      let* tys = List.fold_right (fun a acc ->
          let* l = acc in let* ta = infer env ctx a in ok (ta :: l)) args (ok []) in
      if List.for_all (fun ta -> Dispatcher.type_equal env ctx ta t) tys then
        (match algebra_symbol env (heyting_symbol name) (List.length args) t with
         | Some (_, ret) -> ok ret
         | None -> ok t)
      else err loc (Printf.sprintf "%s needs operands of one type, got %s" (heyting_symbol name)
                      (String.concat " and " (List.map Tyenv.ty_to_string tys)))
  | ECall (name, args, loc) ->
      (* B.2: directed-transport builtin. `coerce_incl(v, proof)` transports a
         value v along the directed inclusion cell m_f : c_P -> c_Q whose witness
         is `proof`. Under choice (alpha) the directed subobject is represented by
         its carrier, so the transport is a runtime no-op: the result has the same
         type as v (the carrier). The cell/witness live in the CaTT reducer (B.1,
         B.3); here we only type the surface form and let desugar lower it to v.
         We accept exactly two arguments and return the type of the first. *)
      if name = "__hcomp_surface" || name = "__comp_surface" then
        (match args with
         | [line_or_type; ECall ("__hcomp_system", sides, _); base] ->
             let* base_ty = infer env ctx base in
             let* () =
               if name = "__hcomp_surface" then
                 (match line_or_type with
                  | EVar (type_name, _) ->
                      let declared_ty =
                        if Carrier.is_prim_name type_name then TyPrim type_name
                        else TyUser type_name in
                      if Dispatcher.type_equal env ctx declared_ty base_ty then ok ()
                      else err loc (Printf.sprintf
                        "hcomp base has type %s, expected %s"
                        (Tyenv.ty_to_string base_ty)
                        (Tyenv.ty_to_string declared_ty))
                  | _ -> err loc "hcomp expects a nominal carrier type")
               else
                 let* line_ty = infer env ctx line_or_type in
                 let line_ty = as_type_path (location_of_expr line_or_type) line_ty in
                 (match line_ty with
                  | TyId _ | TyUser "Path" -> ok ()
                  | other -> err loc (Printf.sprintf
                      "comp expects a path in the universe, got %s"
                      (Tyenv.ty_to_string other)))
             in
               let rec check_sides = function
                 | [] -> ok base_ty
                 | ECall (("__hcomp_side_i0" | "__hcomp_side_i1"),
                          [_face; EPathAbs (_binder, body, _)], _) :: rest ->
                     let* () = check env ctx body base_ty in
                     check_sides rest
                 | _ -> err loc "malformed hcomp partial system"
               in
               check_sides sides
         | _ -> err loc "malformed hcomp surface form")
      else
      if name = "coerce_incl" then
        (match args with
         | [v; _proof] -> infer env ctx v
         | _ -> err loc
             "coerce_incl expects 2 arguments: (value, implication_proof)")
      else
      if name = "directed_cell" then
        (* Debt 2: inspect the directed cell generated for a geom_morphism.
           directed_cell(MorphismName) is a compile-time query returning whether
           a directed cell exists for that morphism. The argument names the
           morphism; the result is boolean (no runtime payload — the cell is a
           compile-time artifact). Surface-observable handle onto the reducer. *)
        (match args with
         | [_name] -> ok (TyPrim "boolean")
         | _ -> err loc "directed_cell expects 1 argument: (morphism_name)")
      else
      (* ── Presheaf arrow-action + composition (surface half) ──
       * These reserved calls give the surface counterparts of the kernel
       * conversion rules in reduce.ml (try_functoriality). The typing is the
       * standard categorical one, and it is SOUND-FIRST / conservative: each
       * rule fires ONLY on the exact presheaf shape (right head name, right
       * arity, arguments of the expected form). Whenever an object cannot be
       * read off nominally (HM metavars, `unknown`, non-arrow morphism) we fall
       * back to `unknown`, so ordinary application typing is never perturbed and
       * no well-typed program is falsely rejected. *)
      if name = "psh_id" then
        (* id_A : X -> X (polymorphic identity). __id is the reserved neutral;
         * a fresh generic binder makes it usable at any object. *)
        (match args with
         | [] -> ok (TyArrow (TyVar "__psh_X", TyVar "__psh_X"))
         | _ -> err loc "psh_id takes no arguments: it is the polymorphic identity id_A")
      else
      if name = "psh_compose" then
        (* g ∘ f : for g : B -> C and f : A -> B, the composite is A -> C.
         * Guard: fire only when both arguments are genuinely arrows; otherwise
         * stay `unknown` (never reject a program that merely reuses the name). *)
        (match args with
         | [g; f] ->
             let* g_ty = infer env ctx g in
             let* f_ty = infer env ctx f in
             (match g_ty, f_ty with
              | (TyArrow (_gb, gc) | TyPi (_, _gb, gc)),
                (TyArrow (fa, _fb) | TyPi (_, fa, _fb)) ->
                  ok (TyArrow (fa, gc))
              | _ -> ok (TyPrim "unknown"))
         | _ -> err loc "psh_compose expects 2 arguments: psh_compose(g, f) for g ∘ f")
      else
      if name = "psh_map" then
        (* F(f) : the contravariant arrow action of a presheaf F on a morphism
         * f : A -> B is F(f) : F(B) -> F(A). The object action F(X) is the
         * dependent carrier El(F X) (exactly how El(F x) is typed elsewhere).
         * We recover A and B from f's arrow type; the objects must be readable
         * as nominal codes to embed them in El. If not, degrade to `unknown`. *)
        (match args with
         | [ff; f] ->
             let* f_ty = infer env ctx f in
             (* object type -> surface code expr (nominal only) *)
             let obj_code (t : ty) : expr option =
               match t with
               | TyUser n | TyPrim n -> Some (EVar (n, loc))
               | _ -> None
             in
             (match f_ty with
              | (TyArrow (a_ty, b_ty) | TyPi (_, a_ty, b_ty)) ->
                  (match obj_code a_ty, obj_code b_ty with
                   | Some a_e, Some b_e ->
                       (* F(B) -> F(A), contravariant. F is the surface term ff. *)
                       let fb = TyEl (TyTermExpr (EApp (ff, [b_e], loc))) in
                       let fa = TyEl (TyTermExpr (EApp (ff, [a_e], loc))) in
                       ok (TyArrow (fb, fa))
                   | _ -> ok (TyPrim "unknown"))
              | _ -> ok (TyPrim "unknown"))
         | _ -> err loc "psh_map expects 2 arguments: psh_map(F, f) for the arrow action F(f)")
      else
      let (name, args) =
        (* a fun the program declares is called by its name, whatever the name *)
        if Tyenv.lookup_fun env name <> None then (name, args) else
        match name with
        | "map" -> ("__stream_map", args)
        | "filter" -> ("__stream_filter", args)
        | "fold" -> ("__stream_fold", args)
        | _ -> (name, args)
      in
      (* Special-case: apply_move's first argument is a move name (not
       * a value); skip type-inferring it as a regular variable.
       * __apply_move_in_<S> is a variant with an explicit target space, same
       * signature as apply_move (move_name, instance).
       *
       * __morph_in_<S>__<M> is another legitimate cross-space channel.
       * Syntactically
       *   LiftEU(eu) in USD_SPACE
       * desugars here into __morph_in_USD_SPACE__LiftEU(eu): the compiler
       * knows this is a categorical transport via the morph M, and bypasses
       * the space-leakage check. *)
      let is_apply_move =
        name = "apply_move"
        || (String.length name > 16
            && String.sub name 0 16 = "__apply_move_in_")
      in
      let is_morph_in_space =
        String.length name > 11
        && String.sub name 0 11 = "__morph_in_"
      in
      (* Stream METHOD sites: if the receiver (first rewritten arg)
         types as a stream, register the site so the desugar drains the
         wire; for_every exists ONLY for streams (lists keep the
         `for every x in xs` statement). fold on a stream is the
         accumulator: state threads through the lambda's parameters, so
         no closure capture is involved. *)
      let* () =
        if name = "__stream_fold"
           && args <> [] then begin
          let* recv_ty = infer env ctx (List.hd args) in
          (match recv_ty with
           | TyChannel _ ->
               Hashtbl.replace stream_method_table
                 (loc.start_line, loc.start_col) ();
               ok ()
           | _ -> ok ())
        end else ok ()
      in
      (* a method on a list is a fun of the prelude: the site says so for the desugar *)
      let (name, args) =
        match name, args with
        | ("__stream_map" | "__stream_filter" | "__stream_fold"), recv :: _
          when (match infer env ctx recv with Ok (TyApp ("List", _)) -> true | _ -> false) ->
            let p = match name with
              | "__stream_map" -> "List__map"
              | "__stream_filter" -> "List__filter"
              | _ -> "List__fold_left" in
            Hashtbl.replace Surface_ast.list_method_sites
              (loc.file, loc.start_line, loc.end_line, loc.end_col) p;
            (p, args)
        | _ -> (name, args) in
      if is_apply_move then begin
        match args with
        | [first; second] ->
            let _ = first in
            let* second_ty = infer env ctx second in
            check_call env ctx name args [TyPrim "unknown"; second_ty] loc
        | _ -> err loc (Printf.sprintf "%s expects exactly 2 arguments" name)
      end else if name = "__stream_map" || name = "__stream_filter" || name = "__stream_fold" then
        stream_operation env ctx name args loc
      else if is_morph_in_space then begin
        (* The morph-in-space transport accepts input from any space. It type
         * checks the args without the leakage check, then delegates to
         * check_call for the signature. *)
        let* arg_tys =
          List.fold_left (fun acc arg ->
            let* tys = acc in
            let* t = infer env ctx arg in
            ok (tys @ [t])
          ) (ok []) args
        in
        check_call env ctx name args arg_tys loc
      end else begin
      (* (No cross-Space argument gate either: see the field read above and
       * chapter 10.)
       * A call can be a user function, a qualified operation
       * (Place__op via the desugarer's mangling), or a built-in. *)
      (* an arm several coproducts list, passed where the parameter of a user
         function names one of them, is checked against it: the parameter is
         its expected type *)
      let param_ty i =
        match Tyenv.lookup_fun env name with
        | Some fs when i < List.length fs.fs_params ->
            Some (snd (List.nth fs.fs_params i))
        | _ -> None in
      let shared_arm_for pty arg =
        let arm = match arg with
          | EVar (x, _) when Tyenv.lookup_var env x = None -> Some x
          | EHITConstr (c, _, _) -> Some c
          | ECall (c, _, _) when Tyenv.lookup_fun env c = None -> Some c
          | _ -> None in
        match arm, named_coproduct_of_ty env pty with
        | Some x, Some c ->
            (List.length (coproducts_of_arm env x) > 1
             || Hashtbl.mem Surface_ast.place_term_params c)
            && coproduct_arm env c x <> None
        | _ -> false in
      let arg_tys_result =
        List.fold_left
          (fun acc arg ->
             let* tys = acc in
             let* t =
               match param_ty (List.length tys) with
               | Some pty when shared_arm_for pty arg ->
                   let* () = check env ctx arg pty in ok pty
               | Some pty ->
                   (match lambda_expected_by_call env ctx name args arg pty with
                    | Some want -> let* () = check env ctx arg want in ok want
                    | None -> infer env ctx arg)
               | _ -> infer env ctx arg in
             ok (tys @ [t]))
          (ok []) args
      in
      let* arg_tys = arg_tys_result in
      (* A primitive type name in term position is its Tarski code (TyUniverse),
       * legitimate only in a universe-code slot (refl/Id/El/hcomp, handled
       * above). It has no runtime f64 representation, so as an ordinary call
       * argument it would slip through the lax stdlib arg check and then crash
       * at emit ("variable '<T>' not in scope"). Reject it here, cleanly. *)
      let* () =
        (* The cubical/universe primitives (transport, transp, ua, idEquiv, refl,
         * …) legitimately CONSUME a type-code at compile time; only the ordinary
         * data path (List/Vec/Map/…) would lower it as an f64 and crash. So skip
         * the guard for the Cubical_bindings family. *)
        if (not (Cubical_bindings.is_primitive name))
           && List.exists (function TyUniverse _ -> true | _ -> false) arg_tys then
          err loc (Printf.sprintf
            "%s: a type name is a compile-time code, not a runtime value, so it \
             cannot be passed as an argument" name)
        else ok ()
      in
      check_call env ctx name args arg_tys loc
      end

  | EWireTo (sp, loc) ->
      if Hashtbl.mem wire_spaces sp then ok (TyWire sp)
      else err loc (Printf.sprintf
        "wire to %s: unknown Space. Import its producer first \
(import <module>::<producer> from %s)" sp sp)

  | EProduce (body, _) ->
      (* produce { ... } as an expression: the body's statements are
         checked like the statement form; the value is the stream id,
         a number, same convention as the Stream.* API. The stream's
         element type is inferred from the emits (number if none), and
         is checked against the declared return type by the caller. *)
      (match outer_store_loc body with
       | Some l -> err l outer_store_msg
       | None ->
         let (checked, emitted) = with_emits (fun () -> !produce_check_ref env ctx body None) in
         let* _ = checked in
         let elem = (match emitted with Some t -> t | None -> TyPrim "number") in
         ok (TyChannel elem))
  | ESpawn (count, body, loc) ->
      (* spawn { ... } / spawn in N parallel { ... } as an expression: the body
         runs in one or N isolated forked replicas; each `emit E` contributes
         an element of type T; the whole construct is `Wire<T>`, collected in
         the parent's heap. The count, if present, must be a number (evaluated in
         the parent before fork). A block with no emit is an error. *)
      let* () = (match count with
        | Some n -> let* _ = check env ctx n (TyPrim "number") in ok ()
        | None -> ok ()) in
      let* () = (match first_assign_loc body with
        | Some l ->
            err l "a store (`<-`) is not supported inside a `spawn` block: compute \
                   the value before the block and bind it with `:=`."
        | None -> ok ()) in
      (* spawn_index : number is in scope only inside the body (the replica's
         own index, 0..N-1). *)
      let body_env = Tyenv.add_var env "spawn_index" (TyPrim "number") in
      let (checked, emitted) = with_emits (fun () -> !produce_check_ref body_env ctx body None) in
      let* _ = checked in
      (match emitted with
       | Some elem -> ok (TyChannel elem)
       | None -> err loc "spawn block has no emit: it must emit at least one value")
  | ENew (place_name, fas, loc) ->
      (match Tyenv.lookup_place env place_name with
       | None -> err loc (Printf.sprintf "unknown place %s in new expression" place_name)
       | Some pd ->
           (* the parameters of a generic place are read from the values of
              its fields: each parameter a fresh unknown, solved by the
              fields whose types it meets *)
           let params = pd.pd_type_params in
           let args =
             if params = [] then None else begin
               let fresh = List.map (fun v -> (v, Ty_subst.fresh_metavar ())) params in
               let sigma = List.fold_left (fun sg (f : field_decl) ->
                   match List.find_opt (fun fa -> fa.fa_name = f.fd_name) fas with
                   | None -> sg
                   | Some fa ->
                       (match infer env ctx fa.fa_value with
                        | Error _ -> sg
                        | Ok vt ->
                            let want = Ty_subst.subst_type_vars fresh (resolve_tparams params f.fd_ty) in
                            (match Ty_subst.try_unify (Ty_subst.apply_subst sg want)
                                     (Ty_subst.apply_subst sg vt) with
                             | Ok s -> Ty_subst.compose_subst s sg
                             | Error _ -> sg)))
                   Ty_subst.empty_subst (place_fields pd) in
               let solved = List.map (fun (_, m) -> Ty_subst.apply_subst sigma m) fresh in
               if List.exists (function TyMetaVar _ -> true | _ -> false) solved then None
               else Some solved
             end in
           let fields = List.map (fun (f : field_decl) ->
               { f with fd_ty = (match args with
                    | Some a -> subst_place_tparams params a f.fd_ty
                    | None -> resolve_tparams params f.fd_ty) }) (place_fields pd) in
           let* () = check_field_assignments env ctx pd.pd_name fields fas loc in
           ok (match args with
               | Some a -> TyApp (place_name, a)
               | None -> TyUser place_name))

  | ENewIn (place_name, _space_name, fas, loc) ->
      (* Unreachable from source: the parser does not produce ENewIn (the
       * constructor is kept for exhaustive matches). Same type check as
       * ENew; the space name is not checked. *)
      (match Tyenv.lookup_place env place_name with
       | None -> err loc (Printf.sprintf "unknown place %s in 'new in' expression" place_name)
       | Some pd ->
           let fields = List.filter_map
             (function FoField f -> Some { f with fd_ty = resolve_tparams pd.pd_type_params f.fd_ty }
                     | FoOp _ -> None | FoCell _ -> None | FoLaw _ -> None)
             pd.pd_members in
           let* () = check_field_assignments env ctx pd.pd_name fields fas loc in
           ok (TyUser place_name))

  | EBinop (op, e1, e2, loc) ->
      let* t1 = infer env ctx e1 in
      let* t1 = bound_or_self env ctx e1 t1 in
      let* t2 = infer env ctx e2 in
      let* t2 = bound_or_self env ctx e2 t2 in
      (* an operator wants operands of one type: an open lambda unknown takes
         the type of the other side; two open ones become one, and the operator
         waits for it *)
      if open_lambda_unknown t1 <> None || open_lambda_unknown t2 <> None then
        ignore (Dispatcher.subtype env ctx ~sub:t1 ~super:t2);
      let t1 = deref_lambda_unknown t1 and t2 = deref_lambda_unknown t2 in
      if open_lambda_unknown t1 <> None then
        (match op with
         | OpAdd -> pending_text_concat := (loc, t1) :: !pending_text_concat; ok t1
         | OpSub | OpMul | OpDiv | OpMod -> ok t1
         | OpAnd | OpOr ->
             ignore (Dispatcher.subtype env ctx ~sub:t1 ~super:(TyPrim "boolean"));
             ok (TyPrim "boolean")
         | OpLt | OpGt | OpLeq | OpGeq | OpEq | OpNeq -> ok (TyPrim "boolean"))
      else
      (* 5 % 2, w == 0 - 1234: with an Int on the other side the integral
         literal adapts, and a literal EXPRESSION adapts through the
         bidirectional check (the EBinop rule pushes the face inward). *)
      let adapt e t other =
        let t = admit_int_literal env ctx e t other in
        if is_int_prim_ty env ctx other
           && Dispatcher.type_equal env ctx t (TyPrim "number")
           && (match check env ctx e other with Ok () -> true | Error _ -> false)
        then other else t in
      let t1 = adapt e1 t1 t2 in
      let t2 = adapt e2 t2 t1 in
      ty_of_binop op t1 t2 env ctx loc

  | EParen (inner, _) -> infer env ctx inner

  | EAll (place_name, cond, loc) ->
      (* "all P where cond" — returns a list of P, where cond is checked
       * in a context with a fresh variable of type P. *)
      (match Tyenv.lookup_place env place_name with
       | None -> err loc (Printf.sprintf "unknown place %s in all expression" place_name)
       | Some _ ->
           let env' = Tyenv.add_var env "_" (TyUser place_name) in
           let* _ = check_condition env' ctx cond in
           ok (TyApp ("List", [TyUser place_name])))

  | EIn (inner, _ctx_name, _loc) ->
      (* "e in Context" — the contextual type is
       * the same as the inner type. *)
      infer env ctx inner

  (* ── HoTT term constructors ──────────────────────────────────── *)
  | ERefl (e, loc) ->
      (* refl(t) : Id_A(t, t) — the endpoints ARE the argument t, tracked
       * faithfully (no placeholder). Endpoint comparison in type_equal is
       * now structural, so the real term must appear here. An endpoint is
       * an index of a type (index_of). *)
      let* t = index_of env loc e in
      let* a_ty = infer env ctx e in
      ok (TyId (a_ty, t, t))
  (* the algebra of paths: typed as the operation of the kernel each one is *)
  | EPathBack (p, loc) -> infer env ctx (ECall (Builtins.path_back, [p], loc))
  | EPathThrough (p, f, loc) ->
      let rec bare = function EParen (x, _) -> bare x | x -> x in
      infer env ctx (ECall (Builtins.path_through, [bare f; p], loc))
  | EPair (a, b, _loc) ->
      let* a_ty = infer env ctx a in
      let* b_ty = infer env ctx b in
      (* Non-dependent Sigma fallback: Sigma(_:A). B where B does not
       * mention the first component. For dependent pairs the user
       * must currently annotate. *)
      ok (TySigma ("_", a_ty, b_ty))
  | EFst (p, loc) ->
      let* p_ty = infer env ctx p in
      (match p_ty with
       | TySigma (_, a, _) -> ok a
       | (TyUser _ | TyApp _) when field_of_the_place "fst" env ctx p loc <> None ->
           ok (Option.get (field_of_the_place "fst" env ctx p loc))
       | TyVar v -> err loc (Printf.sprintf
                 "a value of the abstract type %s admits no operation: inside a \
                  generic function it can only be passed on (its type is known \
                  only at each call)" v)
       | other ->
           err loc (Printf.sprintf "`fst` is the first part of a pair; got %s"
                      (Tyenv.ty_to_string other)))
  | ESnd (p, loc) ->
      let* p_ty = infer env ctx p in
      (match p_ty with
       (* the fibre at the first component: the binder is not free in the type of a value *)
       | TySigma (x, _, b) -> ok (subst_evar_in_ty x (EFst (p, loc)) b)
       | (TyUser _ | TyApp _) when field_of_the_place "snd" env ctx p loc <> None ->
           ok (Option.get (field_of_the_place "snd" env ctx p loc))
       | TyVar v -> err loc (Printf.sprintf
                 "a value of the abstract type %s admits no operation: inside a \
                  generic function it can only be passed on (its type is known \
                  only at each call)" v)
       | other ->
           err loc (Printf.sprintf "`snd` is the second part of a pair; got %s"
                      (Tyenv.ty_to_string other)))
  | EJ (c, d, p, loc) ->
      (* Tarski motive engine. A GENUINE motive C is a term (a name or a
       * lambda) whose type is a function landing in the universe (U_omega /
       * Type). When C is such, J is typed dependently (Paulin-Mohring/based):
       *   p : Id_A(a, x)
       *   d : El(C a (refl a))      (base case)
       *   J(C, d, p) : El(C x p)    (motive applied to the far endpoint + path)
       * The applied codes live as Surface EApp inside TyEl and desugar natively
       * into Ast.TyEl(App ...), the world where subst_term_in_ty operates.
       * If C is NOT a genuine motive (e.g. a placeholder literal that some call
       * sites still pass), keep the honest non-dependent typing — read d's
       * codomain — so existing programs are preserved without faking it. *)
      let rec lands_in_universe = function
        | TyArrow (_, cod) | TyPi (_, _, cod) -> lands_in_universe cod
        | TyUniverse _ -> true
        | _ -> false
      in
      let* p_ty = infer env ctx p in
      (match p_ty with
       | TyId (_a_ty, TyTermExpr e_a, TyTermExpr e_x) ->
           let* c_ty = infer env ctx c in
           if lands_in_universe c_ty then begin
             (* genuine motive: dependent (Tarski) J *)
             let refl_a = ERefl (e_a, loc) in
             let expected_d = TyEl (TyTermExpr (EApp (c, [e_a; refl_a], loc))) in
             let* () = check env ctx d expected_d in
             ok (TyEl (TyTermExpr (EApp (c, [e_x; p], loc))))
           end else begin
             (* placeholder motive: honest non-dependent typing *)
             let* d_ty = infer env ctx d in
             (match d_ty with
              | TyArrow (_dom, cod) -> ok cod
              | TyPi (_, _dom, cod) -> ok cod
              | _ -> ok (TyPrim "unknown"))
           end
       | TyVar v -> err loc (Printf.sprintf
                 "a value of the abstract type %s admits no operation: inside a \
                  generic function it can only be passed on (its type is known \
                  only at each call)" v)
       | other ->
           err loc (Printf.sprintf "ind_path expects Id type as 3rd arg, got %s"
                      (Tyenv.ty_to_string other)))
  | EEscape (x, loc) -> escape_value env ctx x loc
  | ENot (e, _loc) ->
      (* `!` is the negation of the algebra of Boolean. On Omega the
       * pseudo-complement of Heyting is ¬; a Number is no truth value. *)
      let* t = infer env ctx e in
      (match t with
       | TyPrim "boolean" -> ok (TyPrim "boolean")
       | t when is_prop_ty t ->
           err (location_of_expr e) "`!` is the negation of Boolean, and this is an Omega: \
                                     on Omega it is written `\xc2\xac`"
       | t ->
           err (location_of_expr e) (Printf.sprintf
             "`!` takes a Boolean, and this is %s: compare it to make a Boolean (`x == 0`)"
             (Tyenv.ty_to_string t)))

  | EIfThenElse (c, a, b, _loc) ->
      (* if/then/else expression typing:
       * - c must be boolean
       * - a and b must have same type -> result type *)
      let* _ = check env ctx c (TyPrim "boolean") in
      let* ta = infer env ctx a in
      let* _ = check env ctx b ta in
      ok ta

  | ELam (params, body, _loc) ->
      (* Inline lambda: extend the env with the parameters, infer the body,
       * return the TyArrow chain. An annotated parameter has its annotation;
       * an unannotated one has its unknown, solved by the expected type of the
       * lambda and by its uses. *)
      let* () = List.fold_left (fun acc (_, t) ->
          let* () = acc in indices_of env _loc t) (ok ()) params in
      let params = lambda_params_with_unknowns params _loc in
      let env_ext = List.fold_left
        (fun env_acc (pname, pty) ->
           Tyenv.add_var env_acc pname pty)
        { env with Tyenv.bind_scope = Tyenv.BindLambda } params in
      let* body_ty = asks_annotation params (infer env_ext ctx body) in
      let result_ty = List.fold_right
        (fun (_pname, pty) acc -> TyArrow (pty, acc))
        params body_ty
      in
      ok result_ty

  | EReductionLam (_params, body, of_p, loc) ->
      let* () = forbid_handle_in_body "reduction" body loc in
      ok (TyReductionHandle (Some of_p))

  | EComposeWith (h1, h2, loc) ->
      (* compose h1 with h2 is h2 ∘ h1, written in diagrammatic order: h1 is
       * applied first, h2 to its result — result(x) = h2(h1(x)). The two
       * compose only where the target of h1 is the source of h2.
       *
       * Categorical composability check: the target of h1 must match the
       * source of h2.
       *
       * one case per kind:
       * - fun o fun                  -> fun
       * - move(P->Q) o move(Q->R)      -> move(P->R)
       * - morph(S1->S2) o morph(S2->S3) -> morph(S1->S3)
       * - reduction(P) o fun         -> reduction(P)
       *
       * Cross-kind compositions (e.g. move + morph) are WRONG
       * categoricamente: i tipi handle vivono in categorie distinte. *)
      let* t1 = infer env ctx h1 in
      let* t2 = infer env ctx h2 in
      (match t1, t2 with
       (* fun o fun: the output of h1 flows into the input of h2 *)
       | TyArrow (a, b), TyArrow (b', c) ->
           if Dispatcher.subtype env ctx ~sub:b ~super:b' then begin
             Hashtbl.replace Surface_ast.composite_ends (Surface_ast.span_of loc) (a, c);
             ok (TyArrow (a, c)) end
           else err loc (Printf.sprintf
             "compose with: the first function returns %s, but the second \
              takes %s; they compose only where the output of the first is \
              the input of the second"
             (Tyenv.ty_to_string b) (Tyenv.ty_to_string b'))
       (* move . move: the target of h1 = the source of h2 *)
       | TyMoveHandle (Some p1_from, Some p1_to),
         TyMoveHandle (Some p2_from, Some p2_to)
         when p1_to = p2_from ->
           ok (TyMoveHandle (Some p1_from, Some p2_to))
       | TyMoveHandle (Some _, Some p1_to),
         TyMoveHandle (Some p2_from, Some _) ->
           err loc (Printf.sprintf
             "compose with: move composition non valid — target di h1 '%s' \
              non match source di h2 '%s'."
             p1_to p2_from)
       (* morph . morph: the target topos of h1 = the source topos of h2 *)
       | TyMorphHandle (Some s1_from, Some s1_to),
         TyMorphHandle (Some s2_from, Some s2_to)
         when s1_to = s2_from ->
           ok (TyMorphHandle (Some s1_from, Some s2_to))
       | TyMorphHandle (Some _, Some s1_to),
         TyMorphHandle (Some s2_from, Some _) ->
           err loc (Printf.sprintf
             "compose with: morph composition non valid — target topos di h1 '%s' \
              non match source topos di h2 '%s'."
             s1_to s2_from)
       (* reduction or fun: post-compose the reduction with a fun *)
       | TyReductionHandle (Some p), TyArrow (_, _) ->
           ok (TyReductionHandle (Some p))
       (* Cross-kind: an error *)
       | _, _ ->
           err loc (Printf.sprintf
             "compose with: non-composable types (%s) . (%s). \
              Only handles of the same kind (fun, move, morph) or post-compose \
              of a reduction with fun are allowed."
             (Tyenv.ty_to_string t1) (Tyenv.ty_to_string t2)))

(* ─── Expression: check (delegate to infer when possible) ──────────── *)

(* A match that reads an arm that is a place by the names of its fields. *)
and place_arm_match env ctx branches x loc (expected : ty option) : ty tc_result =
  let* x_ty = infer env ctx x in
  record_match_coproduct env loc x_ty;
  match hit_signature_of env x_ty with
  | None -> err loc "match: the scrutinee is not a coproduct"
  | Some (hname, sig_) ->
      let* () = judge_branches hname sig_ branches loc
          (Printf.sprintf "match: missing branch(es) for %s") in
      let branch_env ctor pat =
        match place_arm_fields env ctor, pat with
        | Some fs, PatFields bound ->
            let* typed =
              List.fold_left (fun acc (f, b) ->
                let* acc = acc in
                match List.find_opt (fun (d : field_decl) -> d.fd_name = f) fs with
                | Some d -> ok (if b = "_" then acc else (b, d.fd_ty) :: acc)
                | None -> err loc (Printf.sprintf
                    "match %s { ... }: no field named '%s'" ctor f))
                (ok []) bound in
            (* an arm read by its fields has no term over its binders *)
            let (renv, at_arm) = branch_context env x None (List.map fst typed) loc in
            ok (Tyenv.add_vars renv typed, at_arm)
        | Some _, PatVars [] -> ok (env, Fun.id)
        | Some _, _ -> err loc (Printf.sprintf
            "match: arm %s is a place: it is read by the names of its fields, \
             %s { field as x }" ctor ctor)
        | None, _ when ctor = "_" -> ok (env, Fun.id)
        | None, _ ->
            (match Hit_env.find_constructor [hname, sig_] ctor with
             | None -> err loc (Printf.sprintf
                 "match: constructor %s does not belong to %s" ctor hname)
             | Some (_, kind) ->
                 let params = Hit_env.constructor_params kind in
                 let* vars =
                   match pat with
                   | PatVars vs when List.length vs = List.length params -> ok vs
                   | PatVars vs -> err loc (Printf.sprintf
                       "match: branch %s expects %d payload binder(s), got %d"
                       ctor (List.length params) (List.length vs))
                   | PatWitness w when List.length params = 1 -> ok [w]
                   | PatWitness w -> err loc (Printf.sprintf
                       "match %s as %s: the witness binds a SINGLE payload \
                        (this arm has %d)" ctor w (List.length params))
                   | PatFields _ ->
                       let fields =
                         List.init (List.length params)
                           (fun i -> Printf.sprintf "_%d" (i + 1)) in
                       (match pat_to_binders ~fields pat with
                        | Ok vs -> ok vs
                        | Error bad -> err loc (Printf.sprintf
                            "match %s { ... }: no projection named '%s'" ctor bad)) in
                 let (renv, at_arm) = branch_context env x (Some (ctor, vars)) vars loc in
                 ok (Tyenv.add_vars renv
                       (List.filter (fun (n, _) -> n <> "_")
                          (List.combine vars (List.map snd params))), at_arm)) in
      List.fold_left (fun acc (ctor, pat, body) ->
        let* acc = acc in
        let* (benv, at_arm) = branch_env ctor pat in
        match acc with
        | Some t -> let* () = check benv ctx body (at_arm t) in ok (Some t)
        | None -> let* t = infer benv ctx body in ok (Some t))
        (ok expected) branches
      |> fun r -> let* t = r in
         (match t with Some t -> ok t | None -> err loc "match: no branches")

(* A law in the body of a place with `this >` is a cell: its statement has two ends of
   one type. *)
and check_cells env ctx (pd : place_decl) : unit tc_result =
  List.fold_left (fun acc m ->
      let* () = acc in
      match m with
      | FoLaw (name, Some st) ->
          (match Hit_env.cell_ends st.ls_body with
           | None -> err pd.pd_loc (Printf.sprintf
               "law %s of %s: a law of a place with arms is a cell: its statement is \
                source = target" name pd.pd_name)
           | Some (premise, left, right) ->
               let vars = List.map (fun (_, x, _) -> x) st.ls_quants in
               let house_fun n = Tyenv.lookup_fun env (pd.pd_name ^ "__" ^ n) <> None in
               let own = Hit_env.qualify_arms ~house_fun pd vars in
               let left = own left and right = own right in
               let premise = Option.map own premise in
               let ps = pd.pd_type_params in
               let benv = Tyenv.add_vars env
                   (List.map (fun (x, t) -> (x, resolve_tparams ps t)) pd.pd_term_params
                    @ List.map (fun (_, x, t) -> (x, resolve_tparams ps t)) st.ls_quants) in
               let benv =
                 List.fold_left (fun e (x, t) ->
                     match t with
                     | TyId (TyMetaVar _, TyTermExpr l, r) ->
                         (match infer e ctx l with
                          | Ok c -> Tyenv.add_var e x (TyId (c, TyTermExpr l, r))
                          | Error _ -> e)
                     | _ -> e)
                   benv (List.map (fun (_, x, t) -> (x, t)) st.ls_quants) in
               let* () = match premise with
                 | Some p -> let* _ = infer benv ctx p in ok ()
                 | None -> ok () in
               (* with parameters that stand for terms, no end fixes them all: the end is a
                  point of the place itself, at its own parameters *)
               let self = if ps = [] then TyUser pd.pd_name
                 else TyApp (pd.pd_name, List.map (fun p -> TyVar p) ps) in
               let rec is_arm_end = function
                 | EParen (a, _) -> is_arm_end a
                 | EField (EVar (c, _), _, _) -> c = pd.pd_name
                 | ECall (n, _, l) ->
                     Hashtbl.find_opt arrow_sites (l.file, l.start_line, l.start_col, n)
                     = Some Inject
                 | _ -> false in
               let end_ty e =
                 if pd.pd_term_params <> [] || is_arm_end e then
                   let* () = check benv ctx e self in ok self
                 else infer benv ctx e in
               let* lt = end_ty left in
               let* rt = end_ty right in
               if Dispatcher.type_equal benv ctx lt rt then ok ()
               else err pd.pd_loc (Printf.sprintf
                   "law %s of %s: source and target have different types: %s and %s"
                   name pd.pd_name (Tyenv.ty_to_string lt) (Tyenv.ty_to_string rt)))
      | _ -> ok ()) (ok ()) pd.pd_members

(* A place applied to its arguments: where a parameter stands for a term, the argument is the
   name of a fun of that type. *)
and check_term_args env ctx loc (t : ty) : unit tc_result =
  let each ts = List.fold_left (fun acc t ->
      let* () = acc in check_term_args env ctx loc t) (ok ()) ts in
  match t with
  | TyArrow (a, b) -> each [a; b]
  | TyApp ("List", [a]) | TyChannel a -> each [a]
  | TyApp (n, args) ->
      let* () = each (List.filter (function TyUser _ -> false | _ -> true) args) in
      (match Hashtbl.find_opt Surface_ast.place_term_params n with
       | Some (ps, terms) ->
           if List.length ps <> List.length args then
             err loc (Printf.sprintf "place %s takes %d parameter(s), got %d"
                        n (List.length ps) (List.length args))
           else
             let bind = List.combine ps args in
             List.fold_left (fun acc (p, arg) ->
                 let* () = acc in
                 match List.assoc_opt p terms with
                 | None -> ok ()
                 | Some declared ->
                     let want = Ty_subst.subst_type_vars bind (resolve_tparams ps declared) in
                     let shown = Tyenv.ty_to_string want in
                     (match arg with
                      | TyUser f ->
                          (match Tyenv.lookup_fun env f with
                           | None -> err loc (Printf.sprintf
                               "the parameter %s of %s stands for a term of type %s: %s names no fun"
                               p n shown f)
                           | Some fs ->
                               let got = List.fold_right (fun (_, d) c -> TyArrow (d, c))
                                   fs.fs_params fs.fs_return in
                               if Dispatcher.type_equal env ctx got want then ok ()
                               else err loc (Printf.sprintf
                                   "the parameter %s of %s stands for a term of type %s: %s has type %s"
                                   p n shown f (Tyenv.ty_to_string got)))
                      | a -> err loc (Printf.sprintf
                          "the parameter %s of %s stands for a term of type %s: %s is not the name of a fun"
                          p n shown (Tyenv.ty_to_string a))))
               (ok ()) bind
       | _ -> ok ())
  | _ -> ok ()

(* The scrutinee of a place whose laws are cells. *)
and scrutinee_has_cells env ctx x : bool =
  match infer env ctx x with
  | Ok t ->
      (match hit_signature_of env t with
       | Some (name, sig_) ->
           sig_.Hit_env.hit_paths <> [] && Tyenv.lookup_named_sum env name <> None
       | None -> false)
  | Error _ -> false

(* A cell is an arrow: applied, it is a path between its ends. *)
(* `e.f(x)` is read with e as the first argument of f. Where f is no fun, and the place of e has a
   field f that holds one, it is the field that is applied. *)
and field_holds_a_fun env ctx name recv loc : bool =
  Tyenv.lookup_fun env name = None && Tyenv.lookup_var env name = None
  && arrow_kind name loc = None
  && (let l = location_of_expr recv in
      l.start_line = loc.start_line && l.start_col = loc.start_col)
  && (name = "fst" || name = "snd"
      || List.exists (fun (_, (pd : place_decl)) ->
             List.exists (function FoField f -> f.fd_name = name | _ -> false) pd.pd_members)
           env.Tyenv.places)
  && (match infer env ctx (read_part recv name loc) with
      | Ok (TyArrow _ | TyPi _) -> true
      | _ -> false)

(* The operations of a stream, each with the type of its arrow. Of a Wire<A>:
     map      A -> B            the action of Wire on an arrow, a Wire<B>
     filter   A -> Boolean      the part of the stream the predicate keeps, a Wire<A>
     fold     S, S -> A -> S    the one map out of the stream that a start and a step give, an S *)
and stream_operation env ctx name args loc : ty tc_result =
  let shown = String.sub name 9 (String.length name - 9) in
  let of_stream recv k =
    let* recv_ty = infer env ctx recv in
    let* recv_ty = bound_or_self env ctx recv recv_ty in
    match recv_ty with
    | TyChannel a -> k a
    | t -> err loc (Printf.sprintf
             "%s is an operation of a stream or of a list; got %s" shown (Tyenv.ty_to_string t)) in
  (* its type is known, and nothing carries it out: refused here, not in the lowering *)
  let not_run t = err loc (Printf.sprintf
    "%s of a stream is a %s, and it has no lowering yet: the function is applied in the step of a \
     fold, or in the body of a `for every`" shown (Tyenv.ty_to_string t)) in
  match name, args with
  | "__stream_map", [recv; f] ->
      of_stream recv (fun a ->
        let b = Ty_subst.call_unknown shown "B" loc in
        let* () = check env ctx f (TyArrow (a, b)) in
        not_run (TyChannel b))
  | "__stream_filter", [recv; f] ->
      of_stream recv (fun a ->
        let* () = check env ctx f (TyArrow (a, TyPrim "boolean")) in
        not_run (TyChannel a))
  | "__stream_fold", [recv; start; step] ->
      of_stream recv (fun a ->
        (* the state is the type the step writes for it, and otherwise that of the start *)
        let written = match step with
          | ELam ((_, t) :: _, _, _) when t <> TyPrim "unknown" -> Some t
          | EVar (f, _) when Tyenv.lookup_var env f = None ->
              (match Tyenv.lookup_fun env f with
               | Some { E.fs_params = (_, t) :: _; _ } when Ty_subst.type_vars t = [] -> Some t
               | _ -> None)
          | _ -> None in
        let* state = match written with
          | Some t -> let* () = check env ctx start t in ok t
          | None -> infer env ctx start in
        let* () = check env ctx step (TyArrow (state, TyArrow (a, state))) in
        ok state)
  | _ ->
      err loc (Printf.sprintf "%s expects %d argument(s) after the stream, got %d" shown
                 (if name = "__stream_fold" then 2 else 1) (List.length args - 1))

(* e.fst where e is a point of a place with a field of that name: the field. *)
and field_of_the_place fld env ctx p loc : ty option =
  match infer env ctx (EField (p, fld, loc)) with
  | Ok t -> Hashtbl.replace Surface_ast.part_field_sites (Surface_ast.span_of loc) (); Some t
  | Error _ -> None

and infer_cell env ctx name args loc : ty tc_result =
  let (sig_, cell) = Option.get (Hit_env.cell_of_place name) in
  let params = cell.Hit_env.hpc_params in
  if List.length args <> List.length params then
    err loc (Printf.sprintf "cell %s: expected %d argument(s), got %d"
               name (List.length params) (List.length args))
  else
    let ps = sig_.Hit_env.hit_type_params in
    let fresh = List.map (fun v -> (v, Ty_subst.fresh_metavar ())) ps in
    let inst t = Ty_subst.subst_type_vars fresh (resolve_tparams ps t) in
    let* got = List.fold_right (fun a acc ->
        let* acc = acc in let* t = infer env ctx a in ok (t :: acc)) args (ok []) in
    let sigma = List.fold_left2 (fun sg (_, want) g ->
        match Ty_subst.try_unify (Ty_subst.apply_subst sg (inst want)) (Ty_subst.apply_subst sg g) with
        | Ok s -> Ty_subst.compose_subst s sg
        | Error _ -> sg) Ty_subst.empty_subst params got in
    let subst e = List.fold_left2 (fun acc (v, _) a ->
        Desugar.subst_evar_in_expr v a acc) e params args in
    let carrier =
      if ps = [] then TyUser sig_.Hit_env.hit_name
      else TyApp (sig_.Hit_env.hit_name,
                  List.map (fun (_, m) -> Ty_subst.apply_subst sigma m) fresh) in
    ok (TyId (carrier, TyTermExpr (subst cell.Hit_env.hpc_left),
              TyTermExpr (subst cell.Hit_env.hpc_right)))

(* The eliminator of a computad: a branch for each arm and for each cell. A branch of a
   cell is a path between what the match gives at the two ends of the cell, so the kernel's
   conversion decides whether the map respects it. *)
and cell_match env ctx branches x loc (expected : ty option) : ty tc_result =
  let* x_ty = infer env ctx x in
  record_match_coproduct env loc x_ty;
  let (hname, sig_) = Option.get (hit_signature_of env x_ty) in
  let* () = judge_branches ~wild_cells:false ~cells_first:true hname sig_ branches loc
      (Printf.sprintf "match: missing branch(es) for %s") in
  let targs = match x_ty with TyApp (_, ts) -> ts | _ -> [] in
  let ps = sig_.Hit_env.hit_type_params in
  let inst t =
    let t = resolve_tparams ps t in
    if List.length ps = List.length targs
    then Ty_subst.subst_type_vars (List.combine ps targs) t else t in
  let binders ctor pat n =
    match pat with
    | PatVars vs when List.length vs = n -> ok vs
    | PatVars [] when n > 0 -> err loc (Printf.sprintf
        "match: branch %s binds its %d argument(s): %s as (..) =>" ctor n ctor)
    | PatVars vs -> err loc (Printf.sprintf
        "match: branch %s expects %d binder(s), got %d" ctor n (List.length vs))
    | PatWitness w when n = 1 -> ok [w]
    | _ -> err loc (Printf.sprintf "match: branch %s expects %d binder(s)" ctor n) in
  let point_env ctor pat =
    match List.find_opt (fun p -> p.Hit_env.pc_name = ctor) sig_.Hit_env.hit_points with
    | Some p ->
        let* vs = binders ctor pat (List.length p.Hit_env.pc_params) in
        let (renv, at_arm) = branch_context env x (Some (ctor, vs)) vs loc in
        ok (Tyenv.add_vars renv
              (List.combine vs (List.map snd p.Hit_env.pc_params)
               |> List.filter (fun (n, _) -> n <> "_")), at_arm)
    | None -> err loc (Printf.sprintf "match: %s does not belong to %s" ctor hname) in
  (* the type of the eliminator: the expected one, or that of the first point *)
  let* result =
    match expected with
    | Some t -> ok t
    | None ->
        (match List.find_opt (fun (c, _, _) ->
             List.exists (fun p -> p.Hit_env.pc_name = c) sig_.Hit_env.hit_points) branches with
         | Some (c, pat, body) -> let* (benv, _) = point_env c pat in infer benv ctx body
         | None -> err loc "match: no branch for a point") in
  let is_point c = List.exists (fun p -> p.Hit_env.pc_name = c) sig_.Hit_env.hit_points in
  let branch_of c = List.find_opt (fun (n, _, _) -> n = c) branches in
  (* what the match gives at a term of the place *)
  let rec at (e : expr) : expr =
    match e with
    | EParen (a, _) -> at a
    | ERefl (a, l) -> ERefl (at a, l)
    | EPathBack (a, l) -> EPathBack (at a, l)
    | EPathThrough (a, f, l) -> EPathThrough (at a, at f, l)
    | EVar (c, _) | ECall (c, [], _) when is_point c && branch_of c <> None ->
        let (_, _, b) = Option.get (branch_of c) in b
    | EField (EVar (h, _), c, _) when h = hname && is_point c && branch_of c <> None ->
        let (_, _, b) = Option.get (branch_of c) in b
    | ECall (c, args, _) | EHITConstr (c, args, _) when is_point c && branch_of c <> None ->
        let (_, pat, b) = Option.get (branch_of c) in
        let vs = match pat with
          | PatVars vs -> vs | PatWitness w -> [w] | PatFields _ -> [] in
        if List.length vs = List.length args then
          List.fold_left2 (fun acc v a -> Desugar.subst_evar_in_expr v a acc) b vs args
        else b
    | _ -> EHITElim (EVar ("__match", loc), branches, e, loc) in
  let* () =
    List.fold_left (fun acc (ctor, pat, body) ->
      let* () = acc in
      if ctor = "_" then check env ctx body result else
      match List.find_opt (fun c -> c.Hit_env.hpc_name = ctor) sig_.Hit_env.hit_paths with
      | None ->
          let* (benv, at_arm) = point_env ctor pat in
          check benv ctx body (at_arm result)
      | Some cell ->
          let params = cell.Hit_env.hpc_params in
          let* vs = binders ctor pat (List.length params) in
          (* a parameter that stands for a term is the arrow it is instantiated with *)
          let term_inst =
            match Hashtbl.find_opt Surface_ast.place_term_params hname with
            | Some (_, terms) when List.length ps = List.length targs ->
                List.filter_map (fun (p, t) ->
                    match t with
                    | TyUser n when List.mem_assoc p terms -> Some (p, n)
                    | _ -> None) (List.combine ps targs)
            | _ -> [] in
          let rename e =
            let e = List.fold_left (fun acc (p, n) -> Hit_env.rename_term p n acc) e term_inst in
            List.fold_left2 (fun acc (v, _) b ->
              if b = "_" then acc
              else Desugar.subst_evar_in_expr v (EVar (b, loc)) acc) e params vs in
          (* the binders in order: a premise's carrier is read off its left end *)
          let benv = List.fold_left2 (fun e (v, t) b ->
              (* the witness of a relation is the path that the relation returns *)
              let t =
                match v, Option.map rename cell.Hit_env.hpc_premise with
                | "__premise", Some (ECall (r, args, _)) ->
                    (match Hashtbl.find_opt Hit_env.path_relations r with
                     | Some (ps, l, rr) when List.length ps = List.length args ->
                         let at_args x = List.fold_left2 (fun acc p a ->
                             Desugar.subst_evar_in_expr p a acc) x ps args in
                         TyId (TyMetaVar (-424242), TyTermExpr (at_args l), TyTermExpr (at_args rr))
                     | _ -> t)
                | _ -> t in
              let t = match t with
                | TyId (TyMetaVar _, TyTermExpr l, TyTermExpr r) ->
                    let l' = rename l in
                    (match infer e ctx l' with
                     | Ok c -> TyId (c, TyTermExpr l', TyTermExpr (rename r))
                     | Error _ -> TyId (TyMetaVar (-424242), TyTermExpr l', TyTermExpr (rename r)))
                | t -> inst t in
              if b = "_" then e else Tyenv.add_var e b t) env params vs in
          (* a cell between paths lives one dimension up *)
          let rec dim_ty (e : expr) = match e with
            | EParen (x, _) -> dim_ty x
            | ERefl (x, _) -> TyId (dim_ty x, TyTermExpr (at x), TyTermExpr (at x))
            | _ -> result in
          let left = rename cell.Hit_env.hpc_left in
          let want = TyId (dim_ty left, TyTermExpr (at left),
                           TyTermExpr (at (rename cell.Hit_env.hpc_right))) in
          check benv ctx body want)
    (ok ()) branches in
  ok result

(* a product flows into a product component by component, whatever the names of
   their binders: the type of a path in it keeps its endpoints *)
and flows_into (env : Tyenv.env) (ctx : Reduce.ctx) ~(sub : ty) ~(super : ty) : bool =
  match deref_lambda_unknown sub, deref_lambda_unknown super with
  | TySigma (y, a, b), TySigma (x, c, d) ->
      flows_into env ctx ~sub:a ~super:c
      && (* the two fibres under one new binder: the binder of one of them, renamed to the binder
            of the other, would capture a variable of the caller that bears that name *)
      (let fresh = EVar (renamed_binder x, dummy_loc) in
       flows_into env ctx ~sub:(subst_evar_in_ty y fresh b) ~super:(subst_evar_in_ty x fresh d))
  | sub, super -> Dispatcher.subtype env ctx ~sub:(solved_ty sub) ~super:(solved_ty super)

(* The coproduct S + E that `on error E` builds, E an error place: its success
   type, the names of its two arms, and its key. *)
and as_error_sum (env : Tyenv.env) (ctx : Reduce.ctx) (t : ty)
    : (ty * string * string * string) option =
  match deref_lambda_unknown t with
  | TySum ([ { v_name = ok_arm; v_args = [s] }; { v_name = e; v_args = [TyUser e'] } ] as variants)
    when e = e' && ok_arm = Surface_ast.face_name_of_ty s
         && flows_into env ctx ~sub:(TyUser e) ~super:(TyUser "Error") ->
      Some (s, ok_arm, e, Surface_ast.anon_sum_key variants)
  | _ -> None

(* A value of S + E read where S is wanted. Inside a fun that declares
   `on error E'` with E <= E' this is the bind of the monad (-) + E': the
   site is recorded, the desugar eliminates the value with the match, the
   success arm goes on and the error arm leaves the fun through E' (along the
   mono E -> E'). Anywhere else the error has no way out, and the value is
   refused. None: the type is no error coproduct. *)
and bind_error_sum ?(escaped = false) (env : Tyenv.env) (ctx : Reduce.ctx) (e : expr) (t : ty)
    : ty option tc_result =
  match as_error_sum env ctx t with
  | None -> ok None
  | Some (s, _, e_name, _)
    when not escaped
         && not (Hashtbl.mem tail_values (Surface_ast.span_of (location_of_expr e))) ->
      let sname = Tyenv.ty_to_string s in
      err_coded Error_codes.Escape_missing (location_of_expr e) (Printf.sprintf
        "this value is a %s or the error %s, and it is read where a %s is wanted \
         without escape: write escape, or handle the error with match"
        sname e_name sname)
  | Some (s, ok_arm, e_name, key) ->
      let loc = location_of_expr e in
      let sname = Tyenv.ty_to_string s in
      let refuse msg = err_coded Error_codes.Error_undeclared loc msg in
      (match env.Tyenv.bind_scope with
       | Tyenv.BindOn (_, target)
         when flows_into env ctx ~sub:(TyUser e_name) ~super:(TyUser target) ->
           Hashtbl.replace Surface_ast.bind_sites (Surface_ast.span_of loc)
             { Surface_ast.bs_ok_arm = ok_arm; bs_ok_ty = s; bs_err_arm = e_name;
               bs_coproduct = key; bs_target = target };
           incr Surface_ast.bind_count;
           ok (Some s)
       | Tyenv.BindOn (f, target) ->
           refuse (Printf.sprintf
             "this value is a %s or the error %s, and it is read where a %s is wanted: \
              %s declares on error %s, which does not contain %s. Declare an error that \
              contains %s, or look at the value with match"
             sname e_name sname f target e_name e_name)
       | Tyenv.BindLambda ->
           refuse (Printf.sprintf
             "this value is a %s or the error %s, and it is read where a %s is wanted \
              inside a lambda: the arrow of a lambda carries no on error, so the error \
              has no way out. Look at the value with match"
             sname e_name sname)
       | Tyenv.BindNone f ->
           let who = if f = "" || String.length f > 1 && String.sub f 0 2 = "__"
             then "this code declares no on error"
             else Printf.sprintf "%s declares no on error" f in
           refuse (Printf.sprintf
             "this value is a %s or the error %s, and it is read where a %s is wanted: \
              %s, so the error has no way out. Declare on error %s in the signature, \
              or look at the value with match"
             sname e_name sname who e_name))

(* `escape x`: x is a value of S + E, bound at the site; its type is S. On a
   value that cannot fail there is nothing to escape. *)
and escape_value (env : Tyenv.env) (ctx : Reduce.ctx) (x : expr) (loc : location)
    : ty tc_result =
  let* t = infer env ctx x in
  match as_error_sum env ctx t with
  | None ->
      err_coded Error_codes.Escape_needless loc (Printf.sprintf
        "there is nothing to escape: this value is a %s, which cannot fail. \
         Write it without escape" (Tyenv.ty_to_string t))
  | Some _ ->
      let* b = bind_error_sum ~escaped:true env ctx x t in
      ok (match b with Some s -> s | None -> t)

(* The tail of a fun on error E': a value S + E there is the return of the
   fun as it is (along the mono E -> E'), so it is bound without escape, and an
   escape there has nothing to do. The tails are the value returned, inside its
   parentheses and in the branches of an if or a match. *)
and tail_escape (env : Tyenv.env) (ctx : Reduce.ctx) (e : expr) : unit tc_result =
  match env.Tyenv.bind_scope with
  | Tyenv.BindOn (_, target) ->
      let rec tails e =
        Hashtbl.replace tail_values (Surface_ast.span_of (location_of_expr e)) ();
        match e with
        | EParen (x, _) -> tails x
        | EIfThenElse (_, a, b, _) -> tails a @ tails b
        | EHITElim (_, branches, _, _) -> List.concat_map (fun (_, _, b) -> tails b) branches
        | EEscape (x, l) -> [ (x, l) ]
        | _ -> [] in
      List.fold_left (fun acc (x, l) ->
          let* () = acc in
          let* t = infer env ctx x in
          match as_error_sum env ctx t with
          | Some (_, _, e_name, _)
            when flows_into env ctx ~sub:(TyUser e_name) ~super:(TyUser target) ->
              err_coded Error_codes.Escape_needless l
                "escape is not needed here: the fun returns the error as it is"
          | _ -> ok ()) (ok ()) (tails e)
  | _ -> ok ()

(* the type an operand is read at: its success type, when it is bound *)
and bound_or_self env ctx (e : expr) (t : ty) : ty tc_result =
  let* b = bind_error_sum env ctx e t in
  ok (match b with Some s -> s | None -> t)

(* A conditional whose branches hold a bind is read in the monad: the type
   the checker gives it is recorded by span for the desugar. *)
and note_conditional (e : expr) (before : int) (t : ty) : unit =
  if !Surface_ast.bind_count > before then
    match e with
    | EIfThenElse (_, _, _, l) | EHITElim (_, _, _, l)
    | EBinop ((OpAnd | OpOr), _, _, l) ->
        Hashtbl.replace Surface_ast.cond_bind_sites (Surface_ast.span_of l) t
    | _ -> ()

and check (env : Tyenv.env) (ctx : Reduce.ctx) (e : expr) (expected : ty) : unit tc_result =
  let before = !Surface_ast.bind_count in
  let r = check_node env ctx e expected in
  (match r with Ok () -> note_conditional e before (deref_lambda_unknown expected) | Error _ -> ());
  r

and check_node (env : Tyenv.env) (ctx : Reduce.ctx) (e : expr) (expected : ty) : unit tc_result =
  let expected = deref_lambda_unknown expected in
  (* Universal property of the terminal object 1: for every object A there is
     a unique map `!_A : A -> 1`. So a term of any type checks against 1 (it
     maps to the unique inhabitant `()`). This is the constant functor toward 1;
     it fires only when the expected type is the terminal (a fieldless place),
     leaving every other checking judgement unchanged. *)
  if is_terminal_ty env expected then
    (* the term is still read: the map to 1 starts from a term of some
       type A, so the term is typed as such (its arguments checked against
       their parameters, its literals given their sites), and only its value
       is forgotten; a bare point read so is the point of 1 *)
    let* _ = infer env ctx e in ok ()
  else
  let fallback env e expected =
    let* actual = infer env ctx e in
    let actual = admit_int_literal env ctx e actual expected in
    let actual = match expected with
      | TyId _ -> as_type_path (location_of_expr e) actual
      | _ -> actual in
    if flows_into env ctx ~sub:actual ~super:expected
       || comprehension_coerces_to env ctx ~sub:actual ~super:expected then ok ()
    else if (match as_error_sum env ctx actual with
             | Some (st, _, _, _) -> flows_into env ctx ~sub:st ~super:expected
             | None -> false) then
      let* _ = bind_error_sum env ctx e actual in ok ()
    else err (location_of_expr e)
      (Printf.sprintf "type mismatch: expected %s, got %s%s"
         (Tyenv.ty_to_string expected) (Tyenv.ty_to_string actual)
         (omega_hint expected actual ^ house_hint expected actual))
  in
  match e, expected with
  (* Bidirectional integer arithmetic: `0 - 1` against Int pushes Int into
     both operands (the literal admission then fires leaf-by-leaf). The site
     of a / or % is recorded HERE too — this path never reaches ty_of_binop. *)
  | EBinop ((OpAdd | OpSub | OpMul | OpDiv | OpMod) as op, e1, e2, loc), _
    when is_int_prim_ty env ctx expected ->
      let* () = check env ctx e1 expected in
      let* () = check env ctx e2 expected in
      record_int_arith_site ~i64:(is_int64_ty env ctx expected) op loc;
      ok ()
  (* the same against a place of the program on number, or on text for `+` *)
  | EBinop ((OpAdd | OpSub | OpMul | OpDiv | OpMod) as op, e1, e2, loc), _
    when face_carrier expected = Some "number"
         || (face_carrier expected = Some "text" && op = OpAdd) ->
      let* () = check env ctx e1 expected in
      let* () = check env ctx e2 expected in
      if face_carrier expected = Some "text" then record_text_concat loc;
      ok ()
  (* a pair against a Sigma: the first component against the base, the second
     against the fibre at the first *)
  | EPair (a, b, _), TySigma (x, base, fibre) ->
      let* () = check env ctx a base in
      check env ctx b (subst_evar_in_ty x a fibre)
  | EHITConstr (ctor, args, loc), (TySum variants | TySumIn (variants, _)) ->
      (match List.find_opt (fun variant -> variant.v_name = ctor) variants with
       | None -> err loc (Printf.sprintf
           "arm %s does not belong to the expected sum %s"
           ctor (Tyenv.ty_to_string expected))
       | Some variant ->
           let args = Surface_ast.payload_of_arm (List.length variant.v_args) args loc in
           if List.length args <> List.length variant.v_args then
             err loc (Printf.sprintf "arm %s: expected %d payload(s), got %d"
               ctor (List.length variant.v_args) (List.length args))
           else
             let rec check_args actual expected =
               match actual, expected with
               | [], [] -> ok ()
               | arg :: actual, ty :: expected ->
                   let* () = check env ctx arg ty in
                   check_args actual expected
               | _ -> assert false
             in
             let* () = check_args args variant.v_args in
             Hashtbl.replace Surface_ast.arm_coproduct_sites (site_of loc)
               (Surface_ast.anon_sum_key variants);
             ok ())
  | EVar (x, loc), _
    when lookup_scheme x = None && Tyenv.lookup_var env x = None
         && not (Carrier.is_prim_name x)
         && not (Hashtbl.mem Surface_ast.fusion_places x)
         && (match named_coproduct_of_ty env expected with
             | Some c ->
                 (match coproduct_arm env c x with
                  | Some v -> v.v_args = [] | None -> false)
             | None -> false) ->
      (* checking side of the injection: the expected coproduct names the
         arrow a bare point takes, whichever other coproducts list it too *)
      let c = Option.get (named_coproduct_of_ty env expected) in
      Hashtbl.replace bare_point_sites (site_of loc) (x, c);
      (match expected with
       | TyApp _ -> ignore (flows_into env ctx ~sub:(type_of_point env x c loc) ~super:expected)
       | _ -> ());
      ok ()
  (* the result of a relation: the type of a path between two terms of one type *)
  (* a place named where a type is expected is its code *)
  | EVar (n, _), TyUniverse _
    when Tyenv.lookup_var env n = None && Tyenv.lookup_named_sum env n <> None -> ok ()
  | EIfThenElse (c, a, b, _), TyUniverse _ ->
      let* _ = infer env ctx c in
      let* () = check env ctx a expected in
      check env ctx b expected
  | EBinop (OpEq, a, b, loc), TyUniverse _ ->
      let* ta = infer env ctx a in
      let* tb = infer env ctx b in
      if Dispatcher.type_equal env ctx ta tb then ok ()
      else err loc (Printf.sprintf "the two ends of a path have different types: %s and %s"
                      (Tyenv.ty_to_string ta) (Tyenv.ty_to_string tb))
  (* x ↪ Arm against a coproduct with that arm: the injection of that sum *)
  | ECall (ctor, args, loc), _
    when Tyenv.lookup_fun env ctor = None
         && (match named_coproduct_of_ty env expected with
             | Some c -> coproduct_arm env c ctor <> None
                         && (Hashtbl.mem Surface_ast.place_term_params c
                             || List.length (coproducts_of_arm env ctor) > 1)
             | None -> false) ->
      check env ctx (EHITConstr (ctor, args, loc)) expected
  | EHITConstr (ctor, args, loc), _
    when (not (is_builtin_hit_ctor ctor)
          || (match named_coproduct_of_ty env expected with
              | Some c -> Hashtbl.mem Surface_ast.place_term_params c
                          || Hit_env.lookup !Hit_env.registry c <> None
              | None -> false))
         && (match named_coproduct_of_ty env expected with
             | Some c -> coproduct_arm env c ctor <> None
             | None -> false) ->
      (* hit(arm, ..) against a named coproduct: the injection of THAT sum.
         A generic coproduct takes its arguments from the expected type; with
         none to read, the constructor rule instantiates it. *)
      let c = Option.get (named_coproduct_of_ty env expected) in
      let v = Option.get (coproduct_arm env c ctor) in
      let args = Surface_ast.payload_of_arm (List.length v.v_args) args loc in
      let ps = Tyenv.named_sum_params env c in
      let targs = match expected with TyApp (_, ts) -> ts | _ -> [] in
      if ps <> [] && List.length ps <> List.length targs then
        fallback env e expected
      else if List.length args <> List.length v.v_args then
        err loc (Printf.sprintf "arm %s: expected %d payload(s), got %d"
          ctor (List.length v.v_args) (List.length args))
      else begin
        let inst = Ty_subst.subst_type_vars (List.combine ps targs) in
        let* () =
          List.fold_left2 (fun acc a t ->
              let* () = acc in check env ctx a (inst t))
            (ok ()) args v.v_args in
        Hashtbl.replace Surface_ast.arm_coproduct_sites (site_of loc) c;
        ok ()
      end
  | ELam ((params as lam_params), body, lam_loc), (TyPi _ | TyArrow _) ->
      let* () = List.fold_left (fun acc (_, t) ->
          let* () = acc in indices_of env lam_loc t) (ok ()) lam_params in
      let env = { env with Tyenv.bind_scope = Tyenv.BindLambda } in
      (* Bidirectional lambda checking.  A dependent expected type carries the
         information needed to type an unannotated surface lambda and to align
         its binder with endpoint terms in the codomain: the domain of the
         expected type solves the unknown of the parameter, the same one its
         uses solve. *)
      let bind env pn annotated dom k =
        if annotated <> TyPrim "unknown" then
          if Dispatcher.type_equal env ctx annotated dom then
            k (Tyenv.add_var env pn dom)
          else
            (* The annotation of a lambda parameter is read as a place, and the expected type
               comes from the signature, where a type parameter is a variable: written the same,
               they are not the same type here, and a refusal that printed both would say
               `expected X, got X`. The parameter of a generic fun is left unwritten: its type
               is the one the signature gives. *)
            let same_name =
              List.exists (fun v -> annotated = TyUser v) (Ty_subst.type_vars dom) in
            err (location_of_expr e)
              (if same_name then
                 Printf.sprintf
                   "lambda parameter %s: %s is the type parameter of the fun this lambda is written in, and an annotation names a place: leave it out, the signature gives the type"
                   pn (Tyenv.ty_to_string dom)
               else
                 Printf.sprintf "lambda parameter %s: expected %s, got %s"
                   pn (Tyenv.ty_to_string dom) (Tyenv.ty_to_string annotated))
        else
          let u = Ty_subst.lambda_unknown pn lam_loc in
          let was = Tyenv.ty_to_string u in
          if Dispatcher.subtype env ctx ~sub:u ~super:dom then
            k (Tyenv.add_var env pn u)
          else
            err (location_of_expr e)
              (Printf.sprintf
                 "lambda parameter %s: the expected type says %s, its uses say %s: \
                  annotate the parameter"
                 pn (Tyenv.ty_to_string dom) was) in
      let rec go env params expected =
        match params, expected with
        | [], _ ->
            asks_annotation (lambda_params_with_unknowns lam_params lam_loc)
              (check env ctx body expected)
        | (pn, annotated) :: rest, TyPi (x, dom, cod) ->
            bind env pn annotated dom @@ fun env' ->
              let cod' =
                if String.equal x pn then cod
                else Dispatcher.rename_ty x pn cod
              in
              go env' rest cod'
        | (pn, annotated) :: rest, TyArrow (dom, cod) ->
            bind env pn annotated dom @@ fun env' -> go env' rest cod
        | _ -> fallback env e expected
      in
      go env params expected
  | EIfThenElse (c, a, b, _), expected_any ->
      (* bidirectional if: the expected type is PUSHED into both branches —
         under an error coproduct each branch performs its own injection
         (mixed success/failure ifs are the normal raise shape) *)
      let* () = check env ctx c (TyPrim "boolean") in
      let* () = check env ctx a expected_any in
      check env ctx b expected_any
  | e_inj, (TySum variants as sum_ty)
      when List.for_all (fun v -> List.length v.v_args = 1) variants
           && (match e_inj with
               | EHITElim (EVar ("__match", _), _, _, _) -> false
               | _ -> true) ->
      (* INJECTION into the coproduct (the universal property, checking side):
         if e already HAS the sum type, pass through; else e must inhabit
         exactly one arm's payload — that arm's injection is recorded BY SITE
         (the ledger rule: never by name) for desugar to wrap. *)
      let loc_e = location_of_expr e_inj in
      let* ty_e =
        let mark = !lambda_unknown_trail in
        match infer env ctx e_inj with
        | Ok t -> ok (Some t)
        | Error _ -> undo_lambda_unknowns mark; ok None in
      (match ty_e with
       | Some t when Dispatcher.type_equal env ctx t sum_ty -> ok ()
       | _ ->
           (* each arm is a question: what a reading of it solves is undone,
              and the arm that answers is read again for good *)
           let hits =
             List.filter (fun v ->
                  let mark = !lambda_unknown_trail in
                  let r = check env ctx e_inj (List.hd v.v_args) in
                  undo_lambda_unknowns mark;
                  match r with
                  | Ok () -> true | Error _ -> false) variants in
           (match hits with
            | [v] ->
                let* () = check env ctx e_inj (List.hd v.v_args) in
                Hashtbl.replace Surface_ast.return_inject_sites
                  (Surface_ast.span_of loc_e)
                  (Surface_ast.anon_sum_key variants, v.v_name);
                ok ()
            | [] ->
                (* an arm refused for its escape (missing, needless, without a way out) says so *)
                let undeclared = List.find_map (fun v ->
                    let mark = !lambda_unknown_trail in
                    let r = check env ctx e_inj (List.hd v.v_args) in
                    undo_lambda_unknowns mark;
                    match r with
                    | Error ({ err_code = Error_codes.(Error_undeclared | Escape_missing
                                                     | Escape_needless); _ } as er) -> Some er
                    | _ -> None) variants in
                (match undeclared with
                 | Some er -> Error er
                 | None ->
                err loc_e (Printf.sprintf
                  "expected %s: the value inhabits neither arm of the coproduct"
                  (Tyenv.ty_to_string sum_ty)))
            | _ ->
                err loc_e (Printf.sprintf
                  "ambiguous injection into %s: the value inhabits more than \
                   one arm; annotate the intended side"
                  (Tyenv.ty_to_string sum_ty))))
  | EHITElim (EVar ("__match", _), branches, x, loc), _
    when scrutinee_has_cells env ctx x ->
      let* _ = cell_match env ctx branches x loc (Some expected) in
      ok ()
  | ENew (place_name, _, loc), _ when Tyenv.is_synthetic_place env place_name ->
      arm_mediatrice_err env place_name loc
  | ECall (name, args, loc), _ when nullary_refusal env name args loc <> None ->
      err loc (Option.get (nullary_refusal env name args loc))
  | ECall (name, args, loc), _ when arrow_refusal env name args loc <> None ->
      (let (code, msg) = Option.get (arrow_refusal env name args loc) in err_coded code loc msg)
  | ECall (name, args, loc), _ when is_arm_injection env name loc ->
      Hashtbl.replace Surface_ast.arm_call_sites (loc.file, loc.start_line, loc.start_col, name) ();
      check env ctx (EHITConstr (name, args, loc)) expected
  | EHITElim (EVar ("__match", _), branches, x, loc), _
      when reads_place_arm_fields env branches ->
      let* _ = place_arm_match env ctx branches x loc (Some expected) in
      ok ()
  | EHITElim (EVar ("__match", _), branches, x, loc), _
      when (match x with
            | EVar (xv, _) -> not (ty_mentions_evar xv expected)
            | _ -> true) ->
      (* CHECKING mode, non-dependent: the expected type IS the constant
         motive — bidirectionality removes the "needs a payload-free base
         branch" synthesis restriction (`fun total(t: Tree): number { return
         match t {...} }`: every branch may read its payload; each body is
         checked against the expected type in its branch env.
         POINT constructors only: a builtin HIT with path constructors
         (circle's loop, suspension's merid) has branches inhabiting a PATH
         over the motive, not the motive — those keep the synthesis path. *)
      let* x_ty = infer env ctx x in
      (match x_ty with
       | TyPrim p when Hashtbl.mem Surface_ast.fusion_of_prim p ->
           Hashtbl.replace Surface_ast.fused_elim_sites
             (loc.file, loc.start_line, loc.start_col) ()
       | _ -> ());
      record_match_coproduct env loc x_ty;
      (match hit_signature_of env x_ty with
       | None -> fallback env e expected
       | Some (_, sig_) when sig_.Hit_env.hit_paths <> [] ->
           fallback env e expected
       | Some (hname, sig_) ->
           let* () = judge_branches hname sig_ branches loc
               (Printf.sprintf "match: missing branch(es) for %s") in
           List.fold_left (fun acc (ctor, pat, body) ->
             let* () = acc in
             if ctor = "_" then check env ctx body expected
             else
               match Hit_env.find_constructor [hname, sig_] ctor with
               | None -> err loc (Printf.sprintf
                   "match: constructor %s does not belong to %s" ctor hname)
               | Some (_, kind) ->
                   let params = Hit_env.constructor_params kind in
                   let* vars =
                     match pat with
                     | PatVars vs ->
                         if List.length vs <> List.length params then
                           err loc (Printf.sprintf
                             "match: branch %s expects %d payload binder(s), got %d"
                             ctor (List.length params) (List.length vs))
                         else ok vs
                     | PatWitness w ->
                         if List.length params = 1 then ok [w]
                         else err loc (Printf.sprintf
                           "match %s as %s: the witness binds a SINGLE payload \
                            (this arm has %d); use field patterns or the bare \
                            point" ctor w (List.length params))
                     | PatFields _ ->
                         let fields =
                           List.init (List.length params)
                             (fun i -> Printf.sprintf "_%d" (i + 1)) in
                         (match pat_to_binders ~fields pat with
                          | Ok vs -> ok vs
                          | Error bad -> err loc (Printf.sprintf
                              "match %s { ... }: no projection named '%s'"
                              ctor bad)) in
                   let (renv, at_arm) = branch_context env x (Some (ctor, vars)) vars loc in
                   let benv =
                     Tyenv.add_vars renv
                       (List.filter (fun (n, _) -> n <> "_")
                          (List.combine vars (List.map snd params))) in
                   check benv ctx body (at_arm expected))
             (ok ()) branches)
  | EHITElim (_, branches, x, loc), _
      when (match x with
            | EVar (xv, _) -> ty_mentions_evar xv expected
            | _ -> false) ->
      (* Dependent elimination in CHECKING mode. The expected type varies with the
         scrutinee variable, so it IS the motive P(x): each branch is checked
         against P[x := ctor], the constructor substituted into the expected type,
         which then reduces (e.g. bit2b(b2bit(tt)) -> tt) so the branch proof
         type-checks. This is the induction principle — the unique dependent
         section given by the inductive's initial-algebra universal property,
         certified by factoring the branch cone. Fires ONLY when the
         expected type mentions the scrutinee; otherwise the constant-motive path
         (the `__match` infer arm) applies unchanged. The motive is compile-time
         only: desugar/emit/runtime stay byte-identical (match still lowers to the
         same tag switch). *)
      let* x_ty = infer env ctx x in
      (match x_ty with
       | TyPrim p when Hashtbl.mem Surface_ast.fusion_of_prim p ->
           Hashtbl.replace Surface_ast.fused_elim_sites
             (loc.file, loc.start_line, loc.start_col) ()
       | _ -> ());
      record_match_coproduct env loc x_ty;
      (match hit_signature_of env x_ty with
       | None -> fallback env e expected
       | Some (hname, sig_) ->
           let* () = judge_branches hname sig_ branches loc
               (Printf.sprintf
                  "match: a result type that varies with the scrutinee needs a \
                   branch for every constructor; missing %s") in
           let rec go_branches = function
             | [] -> ok ()
             | ("_", _, _) :: _ ->
                 err loc "match: a result type that varies with the scrutinee \
                          needs every constructor listed; `_` cannot refine it"
             | (ctor, pat, body) :: rest ->
                 (match Hit_env.find_constructor [hname, sig_] ctor with
                  | None ->
                      err loc (Printf.sprintf
                        "match: constructor %s does not belong to %s" ctor hname)
                  | Some (_, kind) ->
                      let params = Hit_env.constructor_params kind in
                      let* vars =
                        (* co-mediatrice: field patterns bind by name;
                           bridge projections are _1.._n. *)
                        match pat with
                        | PatVars vs -> ok vs
                        | PatWitness w ->
                            if List.length params = 1 then ok [w]
                            else err loc (Printf.sprintf
                              "match %s as %s: the witness binds a SINGLE \
                               payload (this arm has %d)" ctor w
                              (List.length params))
                        | PatFields _ ->
                            let fields =
                              List.init (List.length params)
                                (fun i -> Printf.sprintf "_%d" (i + 1)) in
                            (match pat_to_binders ~fields pat with
                             | Ok vs -> ok vs
                             | Error bad -> err loc (Printf.sprintf
                                 "match %s { ... }: no projection named '%s' \
                                  on this arm" ctor bad))
                      in
                      if List.length vars <> List.length params then
                        err loc (Printf.sprintf
                          "match: branch %s expects %d payload binder(s), got %d"
                          ctor (List.length params) (List.length vars))
                      else
                        (* the arm as a term the kernel reduces on *)
                        let (renv, at_arm) = branch_context env x (Some (ctor, vars)) vars loc in
                        let branch_env =
                          Tyenv.add_vars renv
                            (List.combine vars (List.map snd params)) in
                        let refined = at_arm expected in
                        let* () = check branch_env ctx body refined in
                        go_branches rest)
           in
           go_branches branches)
  | _ -> fallback env e expected

(* ─── Call checking ────────────────────────────────────────────────── *)

(* The type a call expects of a lambda with unannotated parameters, when the
   call knows it: its parameter, at the instance the other arguments fix. *)
and lambda_expected_by_call env ctx (name : string) (args : expr list)
    (arg : expr) (pty : ty) : ty option =
  let awaits = function
    | ELam (ps, _, _) -> List.exists (fun (_, t) -> is_placeholder_ty t) ps
    | _ -> false in
  match arg, pty with
  | ELam _, (TyArrow _ | TyPi _) when awaits arg ->
      if Ty_subst.type_vars pty = [] then Some pty
      else
        (match Tyenv.lookup_fun env name with
         | Some fs when List.length fs.fs_params = List.length args ->
             let tvs = List.concat_map (fun (_, t) -> Ty_subst.type_vars t) fs.fs_params in
             let fresh = List.map (fun v -> (v, Ty_subst.fresh_metavar ())) tvs in
             let inst = Ty_subst.subst_type_vars fresh in
             let sigma = List.fold_left2 (fun sg (_, pt) a ->
                 if awaits a then sg
                 else match infer env ctx a with
                   | Error _ -> sg
                   | Ok at ->
                       match Ty_subst.try_unify (Ty_subst.apply_subst sg (inst pt))
                               (Ty_subst.apply_subst sg at) with
                       | Ok s -> Ty_subst.compose_subst s sg
                       | Error _ -> sg) Ty_subst.empty_subst fs.fs_params args in
             let want = Ty_subst.apply_subst sigma (inst pty) in
             if List.for_all Ty_subst.is_lambda_unknown (Ty_subst.free_metavars want)
             then Some want else None
         | _ -> None)
  | _ -> None

and check_call (env : Tyenv.env) (ctx : Reduce.ctx)
               (name : string) (args : expr list) (arg_tys : ty list) (loc : location) : ty tc_result =
  match name with
  | _ when String.starts_with ~prefix:"Space__" name
           && List.mem (String.sub name 7 (String.length name - 7)) ["make"; "new"; "get"; "set"] ->
      err loc (Printf.sprintf
        "`Space.%s` is gone: a Space is a package, not where a cell is made. A cell is \
         `mut c := e`, written with `c <- e`, read with `c`"
        (String.sub name 7 (String.length name - 7)))
  | "__cell_make" | "__cell_get" | "__cell_set" ->
      err loc (Printf.sprintf "unknown function or operation: %s" name)
  | _ ->
  match Hashtbl.find_opt ambiguous_imports name with
  | Some ms when Tyenv.lookup_fun env name = None ->
      err loc (Printf.sprintf
        "`%s` is imported from %s, and the bare name names neither: write %s."
        name (String.concat " and " ms)
        (String.concat " or "
           (List.map (fun m -> Printf.sprintf "`%s::%s`" m name) ms)))
  | _ ->
  mob_note_call env name args arg_tys
    (fun v -> if loc.start_line = 0 then location_of_expr v else loc);
  let* () = check_boundary env name args arg_tys loc in
  (match !current_space with
   | Some sp when keeps_state name -> Hashtbl.replace Surface_ast.stateful_spaces sp ()
   | _ -> ());
  (* a call to an imported function has the type its remote signature declares *)
  let remote_ret = match remote_call name args with
    | Some (op, _) ->
        (match Hashtbl.find_opt remote_fun_returns (remote_key op) with
         | Some (Some (TyChannel _)) | Some None | None -> None
         | Some (Some r) -> Some r)
    | None -> None in
  match remote_ret with
  | Some r -> ok r
  | None ->
  (* Builtin: apply_move(MoveName, source) — applies a registered move.
   * __apply_move_in_<S> respects the same signature. *)
  let is_apply_move =
    name = "apply_move"
    || (String.length name > 16
        && String.sub name 0 16 = "__apply_move_in_")
  in
  if is_apply_move then begin
    if List.length arg_tys <> 2 then
      err loc (Printf.sprintf
                 "%s expects 2 arguments: (move_name, source_record)" name)
    else
      ok (TyPrim "unknown")
  end else
  (* If `name` is a local variable of type TyArrow (a higher-order function
   * passed as a parameter), treat the call as an application of the function
   * value. *)
  (match Tyenv.lookup_var env name with
   (* `x ↦ e` with e an equivalence: the transport of x along it. The type of
      x says the way: from the source of e it runs forth, from its target back;
      on an equivalence A ≃ A it runs forth, and back is `undo` of it. *)
   | Some var_ty when arrow_kind name loc = Some Surface_ast.Apply
                      && equiv_ends var_ty <> None ->
       let (a, b) = Option.get (equiv_ends var_ty) in
       let site = (loc.file, loc.start_line, loc.start_col, loc.end_line, loc.end_col) in
       (match args, arg_tys with
        | [x], [x_ty] ->
            let at t = Dispatcher.subtype env ctx ~sub:(admit_int_literal env ctx x x_ty t) ~super:t in
            if at a then (Hashtbl.replace Surface_ast.transport_sites site true; ok b)
            else if at b then (Hashtbl.replace Surface_ast.transport_sites site false; ok a)
            else err loc (Printf.sprintf
              "%s is an equivalence between %s and %s, and the value carried along it has type %s"
              name (Tyenv.ty_to_string a) (Tyenv.ty_to_string b) (Tyenv.ty_to_string x_ty))
        | _ -> err loc (Printf.sprintf
                 "%s is an equivalence: one value is carried along it, x \xe2\x86\xa6 %s" name name))
   (* a local that is a dependent function, a proof read off a field among them:
      its value at the argument has the codomain at that argument *)
   | Some (TyPi (v, dom, cod)) ->
       (match args with
        | [x] ->
            let* () = check env ctx x dom in
            ok (subst_evar_in_ty v x cod)
        | _ -> err loc (Printf.sprintf
                 "%s is a dependent function of one argument, applied to %d"
                 name (List.length args)))
   | Some var_ty when (match var_ty with TyArrow _ -> true | _ -> false) ->
       let call_exprs = args in
       let rec apply_arrow t args =
         match t, args with
         | TyArrow (param, ret), arg :: rest ->
             (* an integral literal is a point of an integer face, as at any
                call *)
             let arg =
               match List.nth_opt call_exprs (List.length call_exprs - List.length args) with
               | Some e -> admit_int_literal env ctx e arg param
               | None -> arg in
             if Dispatcher.subtype env ctx ~sub:arg ~super:param
             then apply_arrow ret rest
             else
               (* the arrow of a lambda: its parameter was read in its body *)
               let of_lambda = match param with
                 | TyMetaVar m when Ty_subst.is_lambda_unknown m ->
                     [((Hashtbl.find lambda_unknowns m).lu_param, param)]
                 | _ -> [] in
               asks_annotation of_lambda (err loc (Printf.sprintf
                 "HOF %s: parameter expects %s, got %s"
                 name (Tyenv.ty_to_string param) (Tyenv.ty_to_string arg)))
         | _, [] -> ok t  (* finished — return the residual type *)
         | _, _ :: _ ->
             err loc (Printf.sprintf
               "HOF %s: too many arguments — not enough arrows in %s"
               name (Tyenv.ty_to_string var_ty))
       in
       apply_arrow var_ty arg_tys
   | Some (TyMoveHandle (_, target_p_opt)) ->
       (* m(src) with m : TyMoveHandle. Returns the target place of the
        * move. *)
       (match target_p_opt with
        | Some tn -> ok (TyUser tn)
        | None -> ok (TyPrim "unknown"))
   | Some (TyReductionHandle _) ->
       (* r(args) with r : TyReductionHandle. A typical reduction is
        * (acc, x) -> acc'; we return unknown because the type of acc depends
        * on the binding. *)
       ok (TyPrim "unknown")
   | Some (TyMorphHandle (source_topos_opt, target_topos_opt)) ->
       (* multi-place lookup.
        * To derive the target place of m(src), look for a registered morph
        * (source = source_topos, target = target_topos) whose on_object
        * accepts the type of the first arg.
        *
        * If it finds a match, return the precise target place.
        * Fallback: the first place of the target topos. *)
       let source_place_opt = match arg_tys with
         | TyUser pname :: _ -> Some pname
         | _ -> None
       in
       (match target_topos_opt with
        | Some tn ->
            (match source_topos_opt, source_place_opt with
             | Some sn, Some sp ->
                 (match Tyenv.find_target_place_for_source env sn tn sp with
                  | Some pd -> ok (TyUser pd.pd_name)
                  | None -> ok (TyUser tn))
             | _ ->
                 (match Tyenv.first_place_in_topos env tn with
                  | Some pd -> ok (TyUser pd.pd_name)
                  | None -> ok (TyUser tn)))
        | None -> ok (TyPrim "unknown"))
   | _ ->
  (* SOUNDNESS: equiv(f, g, eta, eps) — full coherence check. The homotopies
   * must connect the right endpoints, verified with the actual terms f, g:
   *   eta : forall (a:A). Id(A, g(f a), a)
   *   eps : forall (b:B). Id(B, f(g b), b)
   * This is the dependent check above the structural gate: it does not merely
   * require eta/eps to be paths, it requires them to be the RIGHT paths. *)
  if name = "equiv" then
    (match args, arg_tys with
     | [f_e; g_e; eta_e; eps_e], [f_ty; g_ty; _; _] ->
         (match f_ty, g_ty with
          | (TyArrow (a_ty, _) | TyPi (_, a_ty, _)),
            (TyArrow (b_ty, _) | TyPi (_, b_ty, _)) ->
              let a = "__eq_a" and b = "__eq_b" in
              let eta_expected =
                TyPi (a, a_ty,
                      TyId (a_ty,
                            TyTermExpr (EApp (g_e, [EApp (f_e, [EVar (a, loc)], loc)], loc)),
                            TyTermExpr (EVar (a, loc)))) in
              let eps_expected =
                TyPi (b, b_ty,
                      TyId (b_ty,
                            TyTermExpr (EApp (f_e, [EApp (g_e, [EVar (b, loc)], loc)], loc)),
                            TyTermExpr (EVar (b, loc)))) in
              let* () = check env ctx eta_e eta_expected in
              let* () = check env ctx eps_e eps_expected in
              (* endpoints a_ty, b_ty (extracted for the coherence check) are
               * what the equivalence type must carry, so ua can name them *)
              ok (Cubical_bindings.mk_equiv_ty a_ty b_ty)
          | _ -> err loc "equiv: forward map (arg 1) and inverse (arg 2) must be functions")
     | _ -> err loc "equiv expects 4 arguments (f, g, eta, eps)")
  else
  (* ap : (f : A -> B) -> Id A x y -> Id B (f x) (f y).  Precise when f is a
   * simple (non-dependent) function and the path's endpoints are tracked: the
   * result endpoints are f applied to x and to y, built from the argument
   * EXPRESSION of f (available here in the ECall handler, unlike the types-only
   * cubical dispatch).  A carrier/domain mismatch is a clean type error; any
   * other shape (dependent f -> PathP, untracked-endpoint path) keeps the
   * existing loose cubical typing — no fake precision. *)
  (* two paths compose when the end of the first converts to the start of the second *)
  if name = "concat"
     && (match arg_tys with
         | [TyId (a1, _, y1); TyId (a2, y2, _)] ->
             Dispatcher.type_equal env ctx a1 a2 && Dispatcher.ty_term_equal env ctx y1 y2
         | _ -> false) then
    (match arg_tys with
     | [TyId (a1, x, _); TyId (_, _, z)] -> ok (TyId (a1, x, z))
     | _ -> assert false)
  else
  if name = Builtins.path_through then
    (match args, arg_tys with
     | [f_e; _], [TyArrow (dom, cod); TyId (carrier, x, y)]
       when Dispatcher.type_equal env ctx dom carrier ->
         let apf t = match t with
           | TyTermExpr ex ->
               (match f_e with
                | EVar (n, _) when Tyenv.lookup_fun env n <> None ->
                    index_of env loc (ECall (n, [ex], loc))
                | ELam ([(x, _)], body, _) -> index_of env loc (Desugar.subst_evar_in_expr x ex body)
                | _ -> index_of env loc (EApp (f_e, [ex], loc))) in
         let* fx = apf x in
         let* fy = apf y in
         ok (TyId (cod, fx, fy))
     | [_; _], [TyArrow (dom, _); TyId (carrier, _, _)]
       when not (Dispatcher.type_equal env ctx dom carrier) ->
         err loc "ap: the function's domain does not match the path's carrier type"
     | _ ->
         (* ap maps a FUNCTION over a path; a non-function head (a number/bool/
          * text scalar or a data value, e.g. the ill-typed `ap(75, p)` the
          * permissive cubical check would admit) has no action to apply. Reject
          * it cleanly here instead of letting the reducer fabricate `App(75, a)`,
          * which reaches emit as a call to a non-function and Fatal-crashes. A
          * genuine function types as an arrow (TyArrow/TyPi) or the loose fun
          * code; anything else is rejected. *)
         let is_fun = function
           | TyArrow _ | TyPi _ | TyPrim "fun" | TyUser "fun" -> true
           | _ -> false in
         (match arg_tys with
          | ftype :: _ when not (is_fun ftype) ->
              err loc "ap: the first argument must be a function (A -> B) — ap \
                       maps a function over a path, so a non-function head has \
                       no action to apply"
          | _ ->
              (match Cubical_bindings.check_call name arg_tys with
               | Ok ty -> ok ty
               | Error msg -> err loc msg)))
  else
  (* undo(e) : B ≃ A for e : A ≃ B, the equivalence read the other way: its
   * forth is the undo of e, and its two laws trade places. *)
  if name = "undo" && Tyenv.lookup_fun env name = None then
    (match arg_tys with
     | [t] ->
         (match equiv_ends t with
          | Some (a, b) -> ok (Cubical_bindings.mk_equiv_ty b a)
          | None -> err loc (Printf.sprintf
              "undo takes an equivalence, f <=> g, and this value has type %s"
              (Tyenv.ty_to_string t)))
     | _ -> err loc (Printf.sprintf "undo expects 1 argument (an equivalence), got %d"
                       (List.length arg_tys)))
  else
  (* idEquiv(T) : Equiv(T, T), the identity equivalence on the type whose
   * code is its argument. *)
  if name = "idEquiv" then
    (match args with
     | [c] ->
         (match ty_of_code env c with
          | Some t -> ok (Cubical_bindings.mk_equiv_ty t t)
          | None -> err loc "idEquiv expects a type, e.g. idEquiv(Number)")
     | _ -> err loc (Printf.sprintf "idEquiv expects 1 argument (the type), got %d"
                       (List.length args)))
  else
  (* ua : Equiv A B -> Id(Type, A, B). The equivalence's forward map names
   * the two endpoints. *)
  if name = "ua" then
    (match arg_tys with
     | [TySigma (_, TyArrow (a_ty, b_ty), _)] ->
         (match code_of_ty a_ty, code_of_ty b_ty with
          | Some ca, Some cb -> ok (TyId (TyUniverse 0, TyTermExpr ca, TyTermExpr cb))
          | _ -> err loc (Printf.sprintf
                   "ua: the equivalence runs between %s and %s; a path in the \
                    universe names its endpoints, and only a named type has a code"
                   (Tyenv.ty_to_string a_ty) (Tyenv.ty_to_string b_ty)))
     | _ ->
         (match Cubical_bindings.check_call name arg_tys with
          | Ok ty -> ok ty | Error msg -> err loc msg))
  else
  (* transport : Id(Type, A, B) -> A -> B. The target type is read from the
   * type of the path, whatever form the path has: written inline, named, or
   * received as a parameter. One rule, no syntactic case. `transp` is the
   * same transport with an explicit starting point between the two. *)
  if name = "transport" || name = "transp" then
    (match arg_tys with
     | [p_ty; x_ty] | [p_ty; _; x_ty] when name = "transp" || List.length arg_tys = 2 ->
         let p_ty = match args with p :: _ -> as_type_path (location_of_expr p) p_ty | [] -> p_ty in
         (match universe_path_endpoints env p_ty with
          | Some (a_ty, b_ty) ->
              (* an integer literal is admitted at A, as against any expected
                 type *)
              let x_ty = match List.rev args with
                | x :: _ -> admit_int_literal env ctx x x_ty a_ty
                | [] -> x_ty in
              let back () = match List.rev args with
                | x :: _ when name = "transport" && arrow_kind name loc = Some Surface_ast.Apply ->
                    Dispatcher.subtype env ctx
                      ~sub:(admit_int_literal env ctx x x_ty b_ty) ~super:b_ty
                | _ -> false in
              if Dispatcher.subtype env ctx ~sub:x_ty ~super:a_ty then ok b_ty
              (* the type of the value says the way *)
              else if back () then begin
                Hashtbl.replace Surface_ast.transport_sites (Surface_ast.span_of loc) false;
                ok a_ty
              end
              else err loc (Printf.sprintf
                     "transport: the path runs from %s to %s, but the value has \
                      type %s"
                     (Tyenv.ty_to_string a_ty) (Tyenv.ty_to_string b_ty)
                     (Tyenv.ty_to_string x_ty))
          | None when (match args, p_ty with
                       | EField _ :: _, (TyArrow _ | TyPi _) -> true | _ -> false) ->
              let e = List.hd args in
              err_coded Error_codes.Writing_refused loc
                (no_bridge (written e) "fun" (List.tl args))
          | None ->
              err loc (Printf.sprintf
                "transport needs a path between types, Id(Type, A, B), whose \
                 endpoints are known types; this path has type %s"
                (Tyenv.ty_to_string p_ty)))
     | _ -> err loc (Printf.sprintf "%s expects %s arguments, got %d" name
                       (if name = "transp" then "2 or 3" else "2")
                       (List.length arg_tys)))
  else
  (* First, try cubical primitives. *)
  if Cubical_bindings.is_primitive name then
    match Cubical_bindings.check_call name arg_tys with
    | Ok ty -> ok ty
    | Error msg -> err loc msg
  else
  (* Then try user-defined functions. Type-directed method resolution: a call
     `s.area()` parses to `area(s)`, so when the bare name is not a top-level
     fun, try the receiver-qualified name `TypeOf(args[0])__name` (methods are
     registered under that name by qualify_overloads). Record the resolution at
     the call site so the desugar lowers the call to the resolved target. This
     is the domain index of the arrow, carried from checking to emit. *)
  let name =
    match Tyenv.lookup_fun env name with
    | Some _ -> name
    | None ->
        (match arg_tys with
         | TyUser recv :: _ ->
             let qname = recv ^ "__" ^ name in
             (match Tyenv.lookup_fun env qname with
              | Some _ ->
                  Hashtbl.replace Surface_ast.method_resolutions
                    (loc.start_line, loc.start_col) qname;
                  qname
              | None -> name)
         | _ -> name)
  in
  match Tyenv.lookup_fun env name with
  | Some _ when internal_to_another name <> None ->
      reached_from_outside name loc
  | Some fs ->
      (* A generic function is instantiated at each call: its type
         parameters become fresh unknowns, solved by unifying the declared
         parameters with the arguments; the call is then checked, and typed,
         at that instance. A parameter the arguments do not determine is fixed
         by the context of use, and is ambiguous if nothing does. *)
      let declared_return = fs.fs_return
      and declared_params = fs.fs_params in
      let fs =
        let tvs = List.concat_map (fun (_, t) -> Ty_subst.type_vars t)
                    fs.fs_params @ Ty_subst.type_vars fs.fs_return in
        if tvs = [] then fs else
        let fresh = List.map (fun v -> (v, Ty_subst.fresh_metavar ())) tvs in
        let inst t = Ty_subst.subst_type_vars fresh t in
        let params = List.map (fun (n, t) -> (n, inst t)) fs.fs_params in
        let sigma =
          if List.length params <> List.length arg_tys then Ty_subst.empty_subst
          else List.fold_left2 (fun sg (_, pt) at ->
            match Ty_subst.try_unify (Ty_subst.apply_subst sg pt)
                                     (Ty_subst.apply_subst sg at) with
            | Ok s -> Ty_subst.compose_subst s sg
            | Error _ -> sg) Ty_subst.empty_subst params arg_tys in
        let name_of n =
          List.find_map (fun (v, m) ->
              match Ty_subst.apply_subst sigma m with
              | TyMetaVar k when k = n -> Some v
              | _ -> None) fresh in
        let close t =
          Ty_subst.map_leaves (function
            | TyMetaVar n when n >= 0 && not (Ty_subst.is_lambda_unknown n) ->
                Some (Ty_subst.call_unknown name
                        (Option.value (name_of n) ~default:"T") loc)
            | _ -> None) (Ty_subst.apply_subst sigma t) in
        { fs with fs_params = List.map (fun (n, t) -> (n, close t)) params;
                  fs_return = close (inst fs.fs_return) } in
      let* () =
        match List.find_map (slot_misfit env)
                (fs.fs_return :: List.map snd fs.fs_params) with
        | Some why -> err loc why
        | None -> ok () in
      let* () = check_call_signature ~arg_exprs:args env ctx name fs.fs_params arg_tys loc in
      (* Transitive effect propagation. If the called function declares
       * `visits E`, the caller must in turn cover E, either through its own
       * `visits E` (E in current_effects) or through an active handler for E.
       * This way the effect climbs the chain of callers up to main, and no
       * effect stays hidden. The same rule already applied to operation calls,
       * now extended to functions. *)
      let* () =
        List.fold_left (fun acc eff ->
          let* () = acc in
          if List.mem eff env.current_effects
             || List.exists
                  (fun rname ->
                     match Tyenv.lookup_reduction env rname with
                     | Some rd -> rd.rd_of = eff
                     | None -> false)
                  env.active_handlers
          then ok ()
          else err loc (Printf.sprintf
            "function '%s' visits effect '%s', but the caller does not \
             declare it. Add `visits %s` to the caller's signature (effects \
             propagate along the call chain)."
            name eff eff)
        ) (ok ()) fs.fs_visits
      in
      (* a result whose type parameter no argument carries as a whole: the
         instance is known here, at the call, not from the arguments *)
      (match declared_return with
       | (TyVar v | TyUser v)
         when List.mem v (Ty_subst.type_vars declared_return)
              && not (List.exists (fun (_, t) -> match t with
                        | TyVar w | TyUser w -> w = v | _ -> false) declared_params) ->
           Hashtbl.replace Surface_ast.phantom_return_sites
             (loc.file, loc.start_line, loc.start_col, loc.end_line, loc.end_col)
             fs.fs_return
       | _ -> ());
      ok (instantiate_at_arguments fs.fs_params args fs.fs_return)
  | None ->
      (* Try qualified operation (desugared name: "Place__op"). *)
      (match Tyenv.lookup_op env name with
       | Some op ->
           let* () = check_op_call env ctx op arg_tys loc in
           ok op.os_return
       | None ->
           (* Try as an unqualified operation name. *)
           (* inside a house, a bare name is first the house's own operation *)
           let candidates = Tyenv.lookup_op_unqualified env name in
           let candidates =
             match !Surface_ast.open_house, candidates with
             | Some h, _ :: _ :: _ ->
                 (match List.filter (fun o -> o.E.os_place = h) candidates with
                  | [] -> candidates | own -> own)
             | _ -> candidates in
           match candidates with
           | [op] ->
               let* () = check_op_call env ctx op arg_tys loc in
               ok op.os_return
           | [] ->
               (* Try as a HIT constructor (point or path). *)
               (match Hit_env.find_constructor !Hit_env.registry name with
                | Some (sig_, kind) ->
                    let params = Hit_env.constructor_params kind in
                    let result = Hit_env.constructor_result kind in
                    (* For HIT constructors with type parameters, we
                     * accept any argument types in the type-parameter
                     * positions (the type parameter A in Suspension A
                     * stands for any user type). This is a stand-in
                     * for proper parametric polymorphism. *)
                    let type_params = sig_.hit_type_params in
                    let is_type_param ty_ =
                      match ty_ with
                      | TyUser n -> List.mem n type_params
                      | _ -> false
                    in
                    if List.length params <> List.length arg_tys then
                      err loc (Printf.sprintf
                        "HIT constructor %s.%s: expected %d arguments, got %d"
                        sig_.hit_name name
                        (List.length params) (List.length arg_tys))
                    else
                      let rec check_args = function
                        | [], [] -> ok ()
                        | (pname, pty) :: prest, aty :: arest ->
                            if is_type_param pty
                            then check_args (prest, arest)
                            else if Dispatcher.subtype env ctx ~sub:aty ~super:pty
                            then check_args (prest, arest)
                            else err loc
                              (Printf.sprintf
                                 "HIT constructor %s.%s: parameter %s expects %s, got %s"
                                 sig_.hit_name name pname
                                 (Tyenv.ty_to_string pty)
                                 (Tyenv.ty_to_string aty))
                        | _ -> err loc "internal: arity mismatch in HIT check"
                      in
                      let* () = check_args (params, arg_tys) in
                      ok result
                | None ->
                    (* Try stdlib signatures: "List__cons", etc. *)
                    (match Stdlib_runtime.lookup_stdlib_signature name with
                     | Some (param_tys, return_ty) ->
                         (* a primitive is called as a fun is: its type parameters are
                            instantiated at this call, and every argument is checked *)
                         let vars = List.sort_uniq compare
                             (List.concat_map Ty_subst.type_vars (return_ty :: param_tys)) in
                         let m = List.map (fun v -> (v, Ty_subst.call_unknown name v loc)) vars in
                         let at t = if vars = [] then t else Ty_subst.subst_type_vars m t in
                         let params = List.mapi (fun i t ->
                             (string_of_int (i + 1), at t)) param_tys in
                         (* every type has its one map to 1: an argument where 1 is wanted is it *)
                         let arg_tys =
                           if List.length arg_tys <> List.length params then arg_tys else
                           List.map2 (fun t (_, p) ->
                             if p = TyPrim "unit" || is_terminal_ty env p then p else t)
                             arg_tys params in
                         let* () = check_call_signature ~arg_exprs:args env ctx name params
                                     arg_tys loc in
                         ok (at return_ty)
                     | None ->
                         (* Renamed family: channel ops moved from Stream to
                            Wire; say so instead of "unknown". *)
                         let renamed = ["make"; "send"; "recv"; "make_shm";
                                        "send_shm"; "recv_shm"; "produce_shm";
                                        "await_shm"; "close_shm"; "make_net";
                                        "send_net"; "recv_net"; "close_net"] in
                         (match String.index_opt name '_' with
                          | Some _ when String.length name > 8
                                        && String.sub name 0 8 = "Stream__"
                                        && List.mem (String.sub name 8 (String.length name - 8)) renamed ->
                              let op = String.sub name 8 (String.length name - 8) in
                              err loc (Printf.sprintf
                                "Stream.%s was renamed: the channel family lives under Wire (use Wire.%s). Stream is the sequence: map, filter, fold." op op)
                          | _ ->
                              (* An arrow is its name and its domain: the name may be the arrow of
                                 one or more houses, and then it is the house that is missing, not
                                 the arrow. *)
                              (match houses_of_arrow env name with
                               | [] ->
                                   err loc (Printf.sprintf "unknown function or operation: %s" name)
                               | houses -> err loc (in_the_houses name houses)))))
           | many ->
               err loc
                 (Printf.sprintf
                    "ambiguous operation name %s: declared in %d places (%s)"
                    name (List.length many)
                    (String.concat ", " (List.map (fun o -> o.E.os_place) many)))))

and check_call_signature ?(arg_exprs : expr list = [])
                         (env : Tyenv.env) (ctx : Reduce.ctx)
                         (fn_name : string)
                         (params : (string * ty) list)
                         (arg_tys : ty list)
                         (loc : location) : unit tc_result =
  (* a parameter whose type speaks of the other parameters *)
  let params =
    if List.length arg_exprs = List.length params then
      List.map (fun (p, t) -> (p, instantiate_at_arguments params arg_exprs t)) params
    else params in
  if List.length params <> List.length arg_tys then
    err loc (Printf.sprintf
      "%s: expected %d arguments, got %d"
      fn_name (List.length params) (List.length arg_tys))
  else
    (* integral literals — and literal EXPRESSIONS like `0 - 1234` — admit
       into integer-face parameters: first the literal admission, then the
       bidirectional check (the EBinop rule pushes the face into operands).
       Site-visible: the expr rides along exactly when the caller has it. *)
    let arg_tys =
      if List.length arg_exprs = List.length arg_tys then
        List.map2 (fun (e, aty) (_, pty) ->
          let aty = admit_int_literal env ctx e aty pty in
          (* an equivalence passed where the parameter is a path between types *)
          let aty = match pty with
            | TyId _ -> as_type_path (location_of_expr e) aty
            | _ -> aty in
          if is_int_prim_ty env ctx pty
             && Dispatcher.type_equal env ctx aty (TyPrim "number")
             && (match check env ctx e pty with Ok () -> true | Error _ -> false)
          then pty else aty)
          (List.combine arg_exprs arg_tys) params
      else arg_tys in
    (* a pair written at the call is checked against the Sigma, the fibre at its first component:
       its inferred type has forgotten which first component the fibre speaks of *)
    let pair_against_sigma position pty =
      List.length arg_exprs = List.length params
      && (match List.nth arg_exprs position, deref_lambda_unknown pty with
          | (EPair _ as e), (TySigma _ as sigma) ->
              (match check env ctx e sigma with Ok () -> true | Error _ -> false)
          | _ -> false) in
    let rec check_args = function
      | [], [] -> ok ()
      | (pname, pty) :: prest, aty :: arest ->
          let position = List.length params - List.length prest - 1 in
          if flows_into env ctx ~sub:aty ~super:pty
             || comprehension_coerces_to env ctx ~sub:aty ~super:pty
             || pair_against_sigma position pty
          then check_args (prest, arest)
          else if List.length arg_exprs = List.length params
                  && (match as_error_sum env ctx aty with
                      | Some (st, _, _, _) -> flows_into env ctx ~sub:st ~super:pty
                      | None -> false) then
            let* _ = bind_error_sum env ctx (List.nth arg_exprs position) aty in
            check_args (prest, arest)
          else
            let lambda_params =
              if List.length arg_exprs <> List.length params then []
              else match List.nth arg_exprs (List.length params - List.length prest - 1) with
                | ELam (ps, _, l) -> lambda_params_with_unknowns ps l
                | _ -> [] in
            asks_annotation lambda_params (err loc
            (Printf.sprintf
               "%s: parameter %s expects %s, got %s%s"
               fn_name pname
               (Tyenv.ty_to_string pty) (Tyenv.ty_to_string aty)
               (omega_hint pty aty)))
      | _ -> err loc "internal: signature length mismatch"
    in
    check_args (params, arg_tys)

and check_op_call (env : Tyenv.env) (ctx : Reduce.ctx)
                  (op : E.op_sig) (arg_tys : ty list) (loc : location) : unit tc_result =
  (* Operations expect their declared parameter types. Plus, the call
   * must occur in a context where the operation's place is one of the
   * current_effects (or an active handler covers it). *)
  let* () = check_call_signature env ctx
              (op.os_place ^ "." ^ op.os_op_name)
              op.os_params arg_tys loc in
  (* Effect check: the calling function must visit op.os_place. *)
  if List.mem op.os_place env.current_effects
     || List.exists
          (fun rname ->
             match Tyenv.lookup_reduction env rname with
             | Some rd -> rd.rd_of = op.os_place
             | None -> false)
          env.active_handlers
  then ok ()
  else err loc
    (Printf.sprintf
       "operation %s.%s requires effect on %s, but the current function does not declare it"
       op.os_place op.os_op_name op.os_place)

(* The right end of a path is read at the carrier its left end gives, so that its literals are
   admitted there as those of the left end are: an integer at Int64 is the integer its digits
   name, on both sides. The two ends are points of one type: an unknown of one is fixed by the
   other. Whether they agree is judged where the path is used. *)
(* A rigid type is one this scope decides: a type variable, an unknown, or a name the scope
   does not hold stands for whatever its binder gives it, and two such types are never two. *)
and rigid_ty (env : Tyenv.env) (t : ty) : bool =
  let rec go (t : ty) : bool =
    match t with
    | TyVar _ | TyMetaVar _ -> false
    | TyUser n ->
        Tyenv.lookup_place env n <> None || Tyenv.lookup_world env n <> None
        || Tyenv.lookup_named_sum env n <> None
        || List.mem n ["text"; "number"; "boolean"; "proposition"; "unit"; "money"; "person";
                       "address"; "tensor"; "cryptographic"; "duration"; "fun"; "world"; "sum"]
    | TyApp (_, args) -> List.for_all go args
    | TyPi (_, a, b) | TySigma (_, a, b) | TyArrow (a, b) | TyMap (a, b) -> go a && go b
    | TyChannel a | TyId (a, _, _) -> go a
    | _ -> true in
  go t

and read_right_end (env : Tyenv.env) (ctx : Reduce.ctx) (carrier : ty) (TyTermExpr y : ty_term) : unit =
  (* Reading the right end against the carrier is what fixes the unknowns of both, so it
     happens while the types are elaborated, where no verdict can be returned. Whether the two
     ends meet is judged where a written type is judged a type: check_type_well_formed. *)
  match infer env ctx y with
  | Ok t -> ignore (flows_into env ctx ~sub:(admit_int_literal env ctx y t carrier) ~super:carrier)
  | Error _ -> ()

(* The carrier of a path in the type of a field, read off its left endpoint once
   the fields it names are read: as the signature of a fun reads it, under the
   binders of the type. *)
and resolve_field_paths (env : Tyenv.env) (ctx : Reduce.ctx) (t : ty) : ty tc_result =
  match t with
  | TyId (TyMetaVar s, (TyTermExpr x as tx), ty_r) when s = -424242 ->
      let* c = infer env ctx x in
      read_right_end env ctx c ty_r;
      ok (TyId (c, tx, ty_r))
  | TyPi (x, a, b) ->
      let* a' = resolve_field_paths env ctx a in
      let* b' = resolve_field_paths (Tyenv.add_var env x a') ctx b in
      ok (TyPi (x, a', b'))
  | TySigma (x, a, b) ->
      let* a' = resolve_field_paths env ctx a in
      let* b' = resolve_field_paths (Tyenv.add_var env x a') ctx b in
      ok (TySigma (x, a', b'))
  | TyArrow (a, b) ->
      let* a' = resolve_field_paths env ctx a in
      let* b' = resolve_field_paths env ctx b in
      ok (TyArrow (a', b'))
  | TyApp (n, args) ->
      let* args = List.fold_right (fun a acc ->
          let* acc = acc in let* a = resolve_field_paths env ctx a in ok (a :: acc)) args (ok []) in
      ok (TyApp (n, args))
  | t -> ok t

and check_field_assignments (env : Tyenv.env) (ctx : Reduce.ctx)
                            (place_name : string)
                            (fields : field_decl list)
                            (fas : field_assignment list)
                            (loc : location) : unit tc_result =
  (* Each field assignment names a field of the place, once, and every
     field is given: a point gives a value to each field of its place. *)
  let rec given_once seen = function
    | [] -> ok ()
    | fa :: _ when List.mem fa.fa_name seen -> err fa.fa_loc
        (Printf.sprintf "place %s: field %s is given twice: a point gives each field once"
           place_name fa.fa_name)
    | fa :: rest -> given_once (fa.fa_name :: seen) rest in
  let* () = given_once [] fas in
  let* () = match List.find_opt (fun (f : field_decl) ->
      List.for_all (fun fa -> fa.fa_name <> f.fd_name) fas) fields with
    | Some f -> err loc (Printf.sprintf
        "place %s: field %s is not given: a point gives a value to each field of its place"
        place_name f.fd_name)
    | None -> ok () in
  let rec check_each = function
    | [] -> ok ()
    | fa :: rest ->
        match List.find_opt (fun f -> f.fd_name = fa.fa_name) fields with
        | None -> err fa.fa_loc
            (Printf.sprintf "place %s has no field %s" place_name fa.fa_name)
        | Some f ->
            (* the fields before it, read as the values given to them *)
            let rec before acc = function
              | [] -> List.rev acc
              | (g : field_decl) :: _ when g.fd_name = f.fd_name -> List.rev acc
              | (g : field_decl) :: more ->
                  (match List.find_opt (fun fa' -> fa'.fa_name = g.fd_name) fas with
                   | Some fa' -> before ((g.fd_name, fa'.fa_value) :: acc) more
                   | None -> before acc more) in
            let* want = resolve_field_paths env ctx (read_prior_fields (before [] fields) f.fd_ty) in
            let* () = check env ctx fa.fa_value want in
            check_each rest
  in
  check_each fas

(* ─── Conditions ───────────────────────────────────────────────────── *)

and check_condition (env : Tyenv.env) (ctx : Reduce.ctx) (c : condition) : unit tc_result =
  check env ctx c (TyPrim "boolean")

(* ─── Statement checking ───────────────────────────────────────────── *)

(* Statements may bind variables (let) and may have an implicit return
 * type (for the enclosing fun). The return type is threaded as
 * expected_return; a `return e` statement checks e against it.
 *)

(* Declare-once-per-scope (rule 1 of the `be :=` / `=` split, model A: every
   `x := e` binds a fresh mutable local, and `x = e` reassigns it). Re-binding
   the SAME name with `be ... :=` in the SAME block is a mistake, not a reassign;
   the fix is `x = ...`. A stack of frames, one per open block, records the names a
   block bound with `be ... :=`. check_stmts pushes a frame per nested block;
   check_stmts_accum resets and pushes at function entry. Names that begin with `_`
   are throwaways by convention (`_`, `_p`, `_1`) and are exempt. (Rule 2, `=` on an
   undeclared name, is already enforced by type_of_lvalue's "unbound variable".) *)
let scope_frames : string list ref list ref = ref []
let scope_reset () = scope_frames := []
let scope_push () = scope_frames := ref [] :: !scope_frames
let scope_pop () = match !scope_frames with _ :: t -> scope_frames := t | [] -> ()
let scope_throwaway name = String.length name = 0 || name.[0] = '_'
let scope_has name =
  match !scope_frames with f :: _ -> List.mem name !f | [] -> false
let scope_add name =
  match !scope_frames with f :: _ -> f := name :: !f | [] -> ()

let rec check_stmt (env : Tyenv.env) (ctx : Reduce.ctx)
                   (s : stmt) (expected_return : ty option) : Tyenv.env tc_result =
  match s with
  | SLet (name, e, loc) when (not (scope_throwaway name)) && scope_has name ->
      ignore e;
      err loc (Printf.sprintf
        "'%s' is already bound in this scope: a value is defined once. To \
         change it, declare it a cell where it is defined (`mut %s := ...`) and \
         write it with `%s <- ...`"
        name name name)
  | SLet (name, e, loc) ->
      scope_add name;
      let* t = infer env ctx e in
      (* A type is not a runtime value. `text`/`number`/... resolve to their
       * Tarski code (a citizen of the universe) in term position, which is right
       * for a type argument or `refl(T)`, but binding one as a value has no
       * runtime meaning and would leak past erasure to a Fatal at emit. Reject it
       * here so tycheck states the truth (a type in value position) rather than
       * emit crashing on the downstream consequence. *)
      let* () =
        match t with
        | TyUniverse _ ->
            err loc (Printf.sprintf
              "binding `%s` holds a type, not a value: a type is a compile-time \
               citizen of the universe with no runtime representation. Use it in a \
               type position (a type argument, or `refl(T)`), not a value binding"
              name)
        | _ -> ok ()
      in
      (* HM let-polymorphism: if the value is a lambda (ELam), generalize the
       * inferred type into a polymorphic scheme. Every meta-variable free in
       * the type but not free in the outer env is universally quantified.
       *
       * Later occurrences of `name` (EVar/ECall) instantiate the scheme with
       * fresh meta-variables. The unknown of an unannotated parameter is not
       * among them: it is one type (Ty_subst.generalize).
       *
       * For non-lambdas, monomorphic (the Damas-Milner value restriction). *)
      (match e with
       | ELam _ | EReductionLam _ ->
           (* Free meta-variables in the env: the union of the free
            * meta-variables of all current bindings (vars + scheme bodies). *)
           let env_metavars =
             List.concat_map (fun (_, ty) -> Ty_subst.free_metavars ty) env.E.vars
             @ List.concat_map (fun (_, sch) ->
                 List.filter (fun m -> not (List.mem m sch.Ty_subst.bound))
                   (Ty_subst.free_metavars sch.Ty_subst.body)
               ) !scheme_env
           in
           let scheme = Ty_subst.generalize env_metavars t in
           add_scheme name scheme;
           (* Also add it to the ordinary tyenv with its body as a fallback
            * (the ordinary lookup still works). *)
           ok (Tyenv.add_var env name t)
       | _ ->
           ok (Tyenv.add_var env name t))
      |> (fun r -> mob_bind env name t e; mob_declare env name t e loc; r)      (* the binding may carry a cell *)
      |> (fun r ->
            (* `mut c := e`: the binding is a cell *)
            if Hashtbl.mem Surface_ast.mut_sites
                 (loc.file, loc.start_line, loc.start_col)
            then Result.map (fun env -> Tyenv.add_cell env name) r else r)

  | SAssignHolds (lv, e, loc) | SAssignBecomes (lv, e, loc) ->
      let* expected = type_of_lvalue env ctx lv loc in
      let* () =
        match lv with
        | LVar x when not (Tyenv.is_cell env x) ->
            err_coded Error_codes.Write_to_value loc (Printf.sprintf
              "`%s` is a value, defined with `:=`, and a value does not change. \
               A cell is declared as one where it is born: write \
               `mut %s := ...` there, then `%s <- ...`."
              x x x)
        | _ -> ok () in
      let* () = check env ctx e expected in
      (* the target takes e; a field write makes its object carry *)
      (match lv with
       | LVar x ->
           mob_bind env x expected e;
           mob_assign env x expected e loc
       | LField (o, _) ->
           mob_bind env o (TyPrim "unknown") e;
           mob_assign env o (TyPrim "unknown") e loc);
      ok env

  | SReturn (e, loc) ->
      (* leaving the activation is a transport; it needs mobility *)
      (match expected_return with
       | Some t ->
           let* () = tail_escape env ctx e in
           let* () = check env ctx e t in
           mob_site env ~crossing:false t e loc;
           ok env
       | None ->
           let* t = infer env ctx e in
           mob_site env ~crossing:false t e loc;
           ok env)

  | SCall (name, _, loc)
    when Tyenv.lookup_fun env name = None && Tyenv.lookup_var env name = None
         && gone_name name <> None ->
      err_coded Error_codes.Writing_refused loc (Option.get (gone_name name))

  | SCall (name, args, loc)
    when name <> "fold"
         && not (Hashtbl.mem !value_sites (loc.file, loc.start_line, loc.start_col))
         && Tyenv.is_pure_expr { env with Tyenv.cells = [] } (ECall (name, args, loc)) ->
      (* a pure fun called as a statement: its value is computed and thrown away *)
      err_coded Error_codes.Value_discarded loc (Printf.sprintf
        "the value of `%s(\xe2\x80\xa6)` is computed and thrown away: a statement is a call \
         with an effect, and a pure value is used, or not computed"
        (Str.global_replace (Str.regexp_string "__") "." name))

  | SCall (name, args, loc) ->
      (* Stream method in STATEMENT position: s.fold(init, f).
         In the unified form the receiver is the FIRST argument (parser:
         recv.f(args) = f(recv, args) for a value receiver), so
         fold(s, init, f). If the receiver types as a stream, register the
         site for the drain lowering, and its type is that of the operation. *)
      let stream_method =
        if name = "fold" then Some 3
        else None
      in
      (match stream_method with
       | Some n_args when List.length args = n_args ->
           let recv = List.hd args in
           let* recv_ty = infer env ctx recv in
           (match recv_ty with
            | TyChannel _ ->
                Hashtbl.replace stream_method_table (loc.start_line, loc.start_col) ();
                let* _ = stream_operation env ctx "__stream_fold" args loc in
                ok env
            | _ ->
                (* list receiver with fold: the fused pipeline path *)
                let arg_tys_result = List.fold_left
                  (fun acc a ->
                     let* tys = acc in
                     let* t = infer env ctx a in
                     ok (tys @ [t]))
                  (ok []) args
                in
                let* arg_tys = arg_tys_result in
                let* _ = check_call env ctx name args arg_tys loc in
                ok env)
       | _ ->
      let arg_tys_result = List.fold_left
        (fun acc a ->
           let* tys = acc in
           let* t = infer env ctx a in
           ok (tys @ [t]))
        (ok []) args
      in
      let* arg_tys = arg_tys_result in
      let* _ = check_call env ctx name args arg_tys loc in
      ok env)

  | SNew (place_name, _, loc)
    when not (Hashtbl.mem !value_sites (loc.file, loc.start_line, loc.start_col)) ->
      (* a value indicated by the mediatrice and thrown away: it goes in a variable *)
      err_coded Error_codes.Value_discarded loc (Printf.sprintf
        "the value %s \xe2\x9f\xa8 \xe2\x80\xa6 \xe2\x9f\xa9 is written and thrown away: a value \
         written P \xe2\x9f\xa8 \xe2\x80\xa6 \xe2\x9f\xa9 goes in a variable, v := %s \xe2\x9f\xa8 \xe2\x80\xa6 \xe2\x9f\xa9"
        place_name place_name)

  | SNew (place_name, fas, loc) ->
      (* the mediatrice that is the value of its body: its fields are checked *)
      (match Tyenv.lookup_place env place_name with
       | None -> err loc (Printf.sprintf "unknown place %s in new" place_name)
       | Some pd ->
           let fields = List.filter_map
             (function FoField f -> Some { f with fd_ty = resolve_tparams pd.pd_type_params f.fd_ty }
                     | FoOp _ -> None | FoCell _ -> None | FoLaw _ -> None)
             pd.pd_members in
           let* () = check_field_assignments env ctx pd.pd_name fields fas loc in
           ok env)

  | SNewIn (place_name, _space, fas, loc) ->
      (* Same check as SNew (the space is a runtime value). *)
      (match Tyenv.lookup_place env place_name with
       | None -> err loc (Printf.sprintf "unknown place %s in 'new in'" place_name)
       | Some pd ->
           let fields = List.filter_map
             (function FoField f -> Some { f with fd_ty = resolve_tparams pd.pd_type_params f.fd_ty }
                     | FoOp _ -> None | FoCell _ -> None | FoLaw _ -> None)
             pd.pd_members in
           let* () = check_field_assignments env ctx pd.pd_name fields fas loc in
           ok env)

  | SWhen (cond, body, elifs, otherwise, _) ->
      let* () = check_condition env ctx cond in
      let* _ = check_stmts env ctx body expected_return in
      let* () = List.fold_left
        (fun acc (c, b) ->
           let* () = acc in
           let* () = check_condition env ctx c in
           let* _ = check_stmts env ctx b expected_return in
           ok ())
        (ok ()) elifs in
      let* () = match otherwise with
        | None -> ok ()
        | Some stmts ->
            let* _ = check_stmts env ctx stmts expected_return in
            ok ()
      in
      ok env

  | SForEvery (x, collection, body, loc) ->
      let* coll_ty = infer env ctx collection in
      let elem_ty = match coll_ty with
        | TyApp ("List", [inner]) -> Some inner
        | TyChannel inner ->
            (* stream collection: the desugar drains the wire instead of
               walking cons cells; register the site. *)
            Hashtbl.replace stream_foreach_table (loc.start_line, loc.start_col) ();
            Some inner
        | _ -> None
      in
      (match elem_ty with
       | None -> err loc
           (Printf.sprintf "for-every requires a list or stream, got %s"
              (Tyenv.ty_to_string coll_ty))
       | Some elem ->
           let env' = Tyenv.add_var env x elem in
           let* _ = check_loop_body env' ctx x elem collection body expected_return loc in
           ok env)

  | SForever (body, _) ->
      let* _ = check_stmts env ctx body expected_return in
      ok env

  | SScope (body, _ret, _) ->
      let* _ = check_stmts env ctx body expected_return in
      ok env

  | SProduce (body, _) ->
      (* produce { ... } — body emits values; result is a stream type. *)
      (match outer_store_loc body with
       | Some l -> err l outer_store_msg
       | None ->
         let* _ = check_stmts env ctx body expected_return in
         ok env)

  | SEmit (e, loc) ->
      let* t = infer env ctx e in
      if !block_emit_ty = None then block_emit_ty := Some t;
      mob_emit env t e loc;
      ok env

  | SForces (_stage, _cond, body, _) ->
      (* forcing semantics. Type-check body in current env;
       * Kripke-Joyal check on cond will be done by topos kernel. *)
      let* _env' = check_stmts env ctx body None in
      ok env

  | SIter (n_e, body, _) ->
      (* iter N do { body }: N must be number, body type-checked. *)
      let* _ = check env ctx n_e (TyPrim "number") in
      let* _env' = check_stmts env ctx body None in
      ok env

  | SWhile (c_e, body, _) ->
      (* while cond do { body }: cond must be boolean, body type-checked. *)
      let* _ = check env ctx c_e (TyPrim "boolean") in
      let* _env' = check_stmts env ctx body None in
      ok env

  | SDrop (_x, _) ->
      (* drop X: type-checks as unit here; the downstream-arc obligation is
         discharged by the separate Space_liveness.check_drops pass. *)
      ok env

and check_stmts (env : Tyenv.env) (ctx : Reduce.ctx)
                (stmts : stmt list) (expected_return : ty option) : Tyenv.env tc_result =
  scope_push ();
  let outer = mob_enter_block () in
  let result =
    List.fold_left
      (fun acc s ->
         let* env' = acc in
         check_stmt env' ctx s expected_return)
      (ok env) stmts
  in
  mob_leave_block outer;
  scope_pop ();
  result

(* The body of a loop over a collection: its binder holds what the collection
   holds, and it is visible only in the body. *)
and check_loop_body (env : Tyenv.env) (ctx : Reduce.ctx) (x : string) (elem : ty)
                    (collection : expr) (body : stmt list)
                    (expected_return : ty option) (loc : location) : Tyenv.env tc_result =
  let outer = !mob_scope in
  mob_bind env x elem collection;
  mob_declare env x elem collection loc;
  let result = check_stmts env ctx body expected_return in
  mob_scope := outer;
  result

(* Variant of check_stmts that accumulates errors across statements
 * instead of stopping at the first one. Each failing stmt contributes
 * an error to the list but does not halt the type-checking of
 * subsequent stmts. The environment is best-effort propagated. *)
and check_stmts_accum (env : Tyenv.env) (ctx : Reduce.ctx)
                      (stmts : stmt list) (expected_return : ty option)
    : Tyenv.env * type_error list =
  scope_reset ();
  scope_push ();
  let outer = mob_enter_block () in
  let result =
    List.fold_left
      (fun (env', errs) s ->
         match check_stmt env' ctx s expected_return with
         | Ok env'' -> (env'', errs)
         | Error e -> (env', e :: errs))
      (env, []) stmts
  in
  mob_leave_block outer;
  scope_pop ();
  result

(* Implicit-return tail check. A function body's VALUE is desugar_stmt of its
 * LAST statement (desugar_stmt_or_return): for a tail that is NOT a `return`,
 * that value must still inhabit the declared return type. tycheck only checks
 * `return e` statements against expected_ret, so a body ending in e.g.
 * `y := 3` while declaring a place return type silently produces the
 * wrong value. We check the tails whose value is a plain expression we can
 * infer (x := e / a bare call), evaluated in the post-body env (the
 * tail's own binding never feeds its own RHS), and ONLY when both the inferred
 * type and the declared type are CONCRETE — never the `unknown` f64-handle
 * placeholder, never a terminal (fieldless) place — so the loose handle
 * boundary is left untouched. Control-flow / effect tails (when / loops / scope
 * / emit / new) are not checked: conservative, no false reject. *)
and check_implicit_tail_return (env_after : Tyenv.env) (ctx : Reduce.ctx)
                               (body : stmt list) (rt : ty) : type_error list =
  if rt = TyPrim "unknown" || is_terminal_ty env_after rt then []
  else match List.rev body with
  | [] -> []
  | last :: _ ->
      let tail = match last with
        | SReturn _ -> None
        | SLet (_, e, loc) | SAssignHolds (_, e, loc) -> Some (e, loc)
        | SCall (name, args, loc) -> Some (ECall (name, args, loc), loc)
        | _ -> None
      in
      (match tail with
       | None -> []
       | Some (e, loc) ->
           (match infer env_after ctx e with
            | Error _ -> []
            | Ok t ->
                if t = TyPrim "unknown" then []
                else if flows_into env_after ctx ~sub:t ~super:rt then []
                else [{ err_loc = loc; err_code = Error_codes.Type_check; err_msg = Printf.sprintf
                          "function declares return type %s but its body ends with \
                           a value of type %s (add an explicit `return`)"
                          (Tyenv.ty_to_string rt) (Tyenv.ty_to_string t) }]))

(* Mobility at the end of a function: the implicit tail leaves the activation
   like a `return` does, then every recorded site gets its verdict. *)
and mob_check_function (env_after : Tyenv.env) (ctx : Reduce.ctx)
    (body : stmt list) (expected_ret : ty option) : type_error list =
  List.iter (fun (e, loc) ->
    let t = match expected_ret with
      | Some rt -> rt
      | None -> (match infer env_after ctx e with Ok t -> t | Error _ -> TyPrim "unknown") in
    mob_site env_after ~crossing:false t e loc) (mob_tails body);
  mob_finish env_after

and mob_non_mobile_params (env : Tyenv.env) (fn : fun_decl) : string list =
  List.filter_map (fun p ->
    if ty_mobile env p.param_ty then None else Some p.param_name) fn.fn_params

and type_of_lvalue (env : Tyenv.env) (ctx : Reduce.ctx)
                   (lv : lvalue) (loc : location) : ty tc_result =
  ignore ctx;
  match lv with
  | LVar x ->
      (match Tyenv.lookup_var env x with
       | Some t -> ok t
       | None -> err loc (Printf.sprintf "unbound variable %s" x))
  | LField (x, fld) ->
      (* Place sections are immutable, so assigning to a field (`x.f = e`
         or `be x.f := e`) is rejected by design. It has no lowering: it would
         desugar to __space_update_here and crash emit_mlir, so it is stopped here
         with a clean type error instead. Mutate through a Space cell (a `be`-bound
         local reassigned with `=`), or build a fresh section with the mediatrice `P ⟨ ... ⟩`. *)
      err loc (Printf.sprintf
        "cannot assign to place field '%s.%s': place sections are immutable. \
         Mutate through a cell (`mut c := e`, `c <- e`), or \
         build a new section with `P ⟨ ... ⟩`." x fld)

(* ─── Top-level declaration checking ───────────────────────────────── *)

(* For each top declaration, we:
 *   1. Register it in the environment first (so later decls can refer to it).
 *   2. Check its internal well-formedness (types of params, body, etc).
 *
 * Two-pass: first pass collects signatures; second pass checks bodies.
 * This permits mutual recursion between functions.
 *)

(* ─── Universe levels (HoTT / Russell-predicative) ─────────────────── *)

(* The universe level of a type T is the smallest n such that T : Type_n.
 * The standard rules:
 *   - level(Type_n) = n + 1               (Type_n : Type_{n+1})
 *   - level(A -> B) = max(level(A), level(B))
 *   - level(Pi(x:A). B) = max(level(A), level(B))
 *   - level(Sigma(x:A). B) = max(level(A), level(B))
 *   - level(Id_A(a,b)) = level(A)
 *   - level(base / user / list / map / stream) = 0
 *
 * This computes the *small-enough* universe a type fits in. The
 * cumulativity principle (Type_n : Type_m whenever m > n) ensures
 * that no type is "too big" for the universe we want to put it in.
 *)
let () = produce_check_ref := check_stmts

let rec level_of_type (t : ty) : int =
  match t with
  | TyUniverse n -> n + 1
  | TyPi (_, a, b) | TySigma (_, a, b) ->
      max (level_of_type a) (level_of_type b)
  | TyId (a, _, _) -> level_of_type a
  | TyPathP ((_, a), _, _) -> level_of_type a
  | TyApp ("List", [inner]) | TyChannel inner -> level_of_type inner
  | TyMap (k, v) -> max (level_of_type k) (level_of_type v)
  | TySum vs | TySumIn (vs, _) ->
      List.fold_left
        (fun acc v ->
           List.fold_left
             (fun acc' arg -> max acc' (level_of_type arg))
             acc v.v_args)
        0 vs
  | TyPrim _ | TyPrimIn _ | TyUser _ | TyApp _ | TyVar _ | TyMetaVar _ -> 0
  | TyHeytInt _ -> 0
  | TyArrow (a, b) -> max (level_of_type a) (level_of_type b)
  | TyMoveHandle _ -> 0
  | TyReductionHandle _ -> 0
  | TyMorphHandle _ -> 0
  | TyWire _ -> 0
  | TySubscription (_, inner) -> level_of_type inner
  | TyEl _ -> 0

(* ─── Place subtyping (row polymorphism) ─────────────────────────── *)

(* Width subtyping for places:
 *
 *   P2 <:_w P1   iff   every field of P1 with type T appears in P2
 *                       with a compatible type.
 *
 * P2 may have more fields than P1; the extra fields are "row variable"
 * components that don't affect subtyping. This realizes row
 * polymorphism on records.
 *
 * Used by:
 *   - apply_move when source/target accept any P2 with the right
 *     subset of fields
 *   - field projection: e.<f> works on any P2 <:_w P1 if P1 declares f
 *)
let place_field_subset (env : Tyenv.env) (ctx : Reduce.ctx)
    (p_super : place_decl) (p_sub : place_decl) : bool =
  let extract_fields p =
    List.filter_map (function FoField f -> Some f | FoOp _ -> None | FoCell _ -> None | FoLaw _ -> None) p.pd_members
  in
  let super_fields = extract_fields p_super in
  let sub_fields   = extract_fields p_sub in
  List.for_all
    (fun sf ->
       match List.find_opt (fun f -> f.fd_name = sf.fd_name) sub_fields with
       | Some f -> Dispatcher.type_equal env ctx sf.fd_ty f.fd_ty
       | None -> false)
    super_fields

(* A place "has effects" iff its arrow list SAYS so: it declares at least one
   operation. There is no flag: the effectfulness of a place is a theorem of
   its member list, not a separate declaration (fork 3 = inline, stage 5). *)
let place_has_effects (pd : place_decl) : bool =
  List.exists (function FoOp _ -> true | _ -> false) pd.pd_members

(* p_sub_name <:_w p_super_name: p_sub_name has all fields of p_super_name. *)
let place_is_subtype (env : Tyenv.env) (ctx : Reduce.ctx)
    (p_super_name : string) (p_sub_name : string) : bool =
  if p_super_name = p_sub_name then true
  else
    match Tyenv.lookup_place env p_super_name,
          Tyenv.lookup_place env p_sub_name with
    | Some pd_super, Some pd_sub ->
        place_field_subset env ctx pd_super pd_sub
    | _ -> false

let rec register_sum_types_in_ty (env : Tyenv.env) (t : ty) : Tyenv.env =
  match t with
  | TySum variants | TySumIn (variants, _) ->
      List.fold_left
        (fun env variant ->
           List.fold_left register_sum_types_in_ty env variant.v_args)
        (Tyenv.add_sum_type env variants) variants
  | TyApp ("List", [inner]) | TyChannel inner | TySubscription (_, inner) ->
      register_sum_types_in_ty env inner
  | TyMap (key, value) | TyArrow (key, value) ->
      register_sum_types_in_ty (register_sum_types_in_ty env key) value
  | TyPi (_, domain, codomain) | TySigma (_, domain, codomain) ->
      register_sum_types_in_ty (register_sum_types_in_ty env domain) codomain
  | TyId (carrier, _, _) | TyPathP ((_, carrier), _, _) ->
      register_sum_types_in_ty env carrier
  | TyPrim _ | TyPrimIn _ | TyUser _ | TyApp _ | TyVar _ | TyMetaVar _
  | TyUniverse _ | TyHeytInt _ | TyMoveHandle _ | TyReductionHandle _
  | TyMorphHandle _ | TyWire _ | TyEl _ -> env

(* A coproduct arm whose head names a place declared in this same program IS
   that place (the arm is the subobject; its injection is subcontains, not a
   fresh constructor). A head that does not resolve stays a positional
   constructor, lowered exactly as today. ONE rule, parameterized over the
   lookup: the env entry point serves registration/checking, the raw-program
   entry point serves world inference (which runs BEFORE any env exists). *)
(* A coproduct arm with a positional payload IS a place whose projections
   are unnamed: `Node(Tree, Tree)` is the place `Node { _1 Tree, _2 Tree }`.
   The synthesis gives the names; it does not change the nature of the arm
   (extensivity: every arm is a subobject of the union). PURE — no env: it
   also serves the pre-env world-inference path.

   Projection-name convention, fixed once: `_1`, `_2`, ... (no user field
   in the corpus is named `_N`). A place's root is name-nominal
   (Type_root.leaf_root hashes the name only), so the convention reaches no
   address; were roots arrow-profile hashes, these names would enter them,
   and a fixed convention keeps that change neutral.

   The self-reference is preserved nominally: a payload type equal to the
   union's own name stays `TyUser union` — never expanded (recursion). The
   synthetic place inherits the union's world: it is declared INSIDE it
   (a Constant union yields a constant synthetic arm). *)
let synth_place_of_arm (union_pd : place_decl) (v : variant) : place_decl =
  { pd_name = v.v_name;
    pd_type_params = union_pd.pd_type_params; pd_term_params = union_pd.pd_term_params; pd_fusion = None; pd_width = None;
    pd_arms = [];
    pd_world = union_pd.pd_world;
    pd_members =
      List.mapi (fun i ty ->
        FoField { fd_name = Printf.sprintf "_%d" (i + 1);
                  fd_ty = ty; fd_loc = union_pd.pd_loc })
        v.v_args;
 pd_laws = [];
    pd_subcontains = None; pd_on_error = None;
    pd_loc = union_pd.pd_loc }

(* Resolution, ONE rule: an empty-payload arm resolves iff its head names a
   declared place; a payload arm IS a place — the synthetic one — unless its
   head ALSO names a user place (a genuine conflict, rejected upstream by
   check_named_sum; the corpus has none). *)
let arm_resolves_with (lookup : string -> place_decl option)
    ?(union : place_decl option) (v : variant) : place_decl option =
  if v.v_args = [] then lookup v.v_name
  else match union with
    | None -> None            (* no union in hand: cannot synthesize *)
    | Some u ->
        (match lookup v.v_name with
         | Some _ -> None     (* head collides with a user place: no silent pick *)
         | None -> Some (synth_place_of_arm u v))

let arm_resolves_to_place (env : Tyenv.env) (v : variant) : place_decl option =
  arm_resolves_with (fun n -> Tyenv.lookup_place env n) v

(* Register a named sum `name = variants` (a place with arms): the sum
   itself and any sums nested in constructor argument types (the recursive
   self-reference `TyUser name` is not one of those). The arm -> union
   injections are NOT resolved here: they need the full program in the env
   first (a union may precede its arm places), so they are a second pass —
   resolve_arm_injections below. *)
let register_named_sum (env : Tyenv.env) (name : string)
    (variants : variant list) : Tyenv.env =
  let env = Tyenv.add_named_sum env name variants in
  List.fold_left
    (fun acc v ->
       List.fold_left register_sum_types_in_ty acc v.v_args)
    env variants

(* Place refactor stage 3, second pass: resolve the arm -> union injections
   AFTER every declaration is registered, so resolution does not depend on
   declaration order. An arm that resolves to a declared place IS that place,
   and it has one injection into EACH coproduct listing it: a pair of the
   arm_unions relation, which Tyenv.place_subcontains walks beside the
   declared monos (`this <`, kept as declared). A payload arm resolves to its
   SYNTHETIC place, which belongs to one union only (check_decl refuses a
   second): its injection stays the subcontains link of that place. *)
let resolve_arm_injections (env : Tyenv.env) (p : program) : Tyenv.env =
  List.fold_left
    (fun env td ->
       match td with
       | TopPlace pd when pd.pd_arms <> [] ->
           List.fold_left
             (fun acc v ->
                match arm_resolves_with
                        (fun n -> Tyenv.lookup_place acc n)
                        ~union:pd v with
                | Some apd when v.v_args = [] && apd.pd_name <> pd.pd_name ->
                    Tyenv.add_arm_union acc apd.pd_name pd.pd_name
                | Some apd when apd.pd_subcontains = None
                             && apd.pd_name <> pd.pd_name ->
                    let acc =
                      Tyenv.add_place acc
                        { apd with pd_subcontains = Some pd.pd_name } in
                    (* a payload arm resolved to its SYNTHETIC place: mark it,
                       so a section of it is not built directly. *)
                    if v.v_args <> [] then
                      Tyenv.add_synthetic_marker acc apd.pd_name
                    else acc
                | _ -> acc)
             env pd.pd_arms
       | _ -> env)
    env p

(* Delta-rule sweep (definitional equality): registered AFTER every
   declaration so a pure body's bare points resolve against the full
   named_sums (delta_rule_of_fun kernelizes them itself, scope-aware).
   Side-effect-free; None for non-pure-return bodies (sound: no rule, the
   call stays opaque). *)
let register_deltas (env : Tyenv.env) (p : program) : Tyenv.env =
  List.fold_left
    (fun env td ->
       match td with
       | TopFun fn ->
           (match Desugar.delta_rule_of_fun env fn with
            | Some body -> Tyenv.add_delta env fn.fn_name body
            | None -> env)
       | _ -> env)
    env p

let register_fusion (pd : place_decl) : unit =
  (* collision fence: the prelude owns its names — a user place redeclaring
     one is a LOUD error, never silent shadowing (the same doctrine as
     duplicate arms across unions). The prelude registers first (it is
     prepended to every compilation). *)
  let in_prelude = in_prelude_file pd.pd_loc in
  (* idempotent under the checker's multiple registration passes: the SAME
     fusion re-registering is not a collision; a DIFFERENT decl (no clause,
     or another prim) under an owned name is. *)
  (if not in_prelude then
     match Hashtbl.find_opt Surface_ast.fusion_places pd.pd_name with
     | Some owned when pd.pd_fusion <> Some owned ->
         failwith (Printf.sprintf
           "place %s collides with the prelude place of the same name: the prelude owns it (rename yours)" pd.pd_name)
     | _ -> ());
  match pd.pd_fusion with
  | None -> ()
  | Some prim ->
      if not (Carrier.is_prim_name prim) then
        failwith (Printf.sprintf
          "place %s is %s: '%s' is not a primitive code (prim_carrier is the            one source of truth)" pd.pd_name prim prim);
      (match pd.pd_width with
       | None -> ()
       | Some w ->
           let carrier_bits =
             match Carrier.prim_carrier prim with
             | Some (Carrier.Scalar sw) -> Some (Carrier.scalar_bits sw)
             | _ -> None in
           if carrier_bits <> Some w then
             failwith (Printf.sprintf
               "place %s<%d> is %s: width %d does not match the carrier of '%s'"
               pd.pd_name w prim w prim));
      (* same face name in TWO prelude worlds (Int in Num32 and Num64):
         the DEFAULT world's carrier wins the bare-name registry — never
         the parse order. The non-default twin stays a declared intent
         (its world distinguishes it; it has no native lowering). *)
      (* a representation internal to the house: carried as prim, an abstract
         type to every other reader, so never one object with prim *)
      let internal =
        Hashtbl.mem Surface_ast.internal_carrier_sites
          (pd.pd_loc.file, pd.pd_loc.start_line, pd.pd_loc.start_col) in
      (if internal then
         Hashtbl.replace Surface_ast.internal_faces pd.pd_name prim
       else if in_prelude
          && Hashtbl.mem Surface_ast.fusion_places pd.pd_name
          && Hashtbl.find Surface_ast.fusion_places pd.pd_name <> prim
          && pd.pd_world <> Surface_ast.prelude_default_world
       then ()
       else begin
         Hashtbl.replace Surface_ast.fusion_places pd.pd_name prim;
         (* the inverse, carrier -> place, belongs to the place of the prelude
            the carrier represents, whose values convert through it
            everywhere. Every other place on it, the program's and the
            instances of an algebra, converts through it inside its house
            only, and never takes the carrier over (it would answer a match on
            `unit` with its own arms). *)
         if in_prelude && not (Hashtbl.mem Surface_ast.algebra_places pd.pd_name)
         then Hashtbl.replace Surface_ast.fusion_of_prim prim pd.pd_name
       end);
      (match prim, pd.pd_arms with
       | "boolean", arms ->
           (* by NAME, not by position: the arm IS the literal *)
           List.iter (fun a ->
             match a.v_name with
             | "true" -> Hashtbl.replace Surface_ast.fused_points "true" (`Bool true)
             | "false" -> Hashtbl.replace Surface_ast.fused_points "false" (`Bool false)
             | other ->
                 failwith (Printf.sprintf
                   "place %s is boolean: arms must be the literals true/false, got %s"
                   pd.pd_name other)) arms
       | "unit", [a] ->
           Hashtbl.replace Surface_ast.fused_points a.v_name `Unit
       | _ -> ())

(* ─── Mono = composition ──────────────────────────────────────────────────
   If Wobble ↪ Error is a mono and Error has message : Error → Text, then
   message ∘ ι : Wobble → Text EXISTS BY COMPOSITION — nothing to redeclare.
   The sub-object is INSIDE the super, so it undergoes its projections, in
   both directions: observation (w.message is the composite) and construction
   (a section of Wobble carries message because its inhabitants ARE Error's).
   Mechanically: each place with a subcontains chain gets the super's fields
   (not shadowed by name) prepended to its members, ONCE, at the pipeline
   chokepoint — everything downstream (field lookup, mediatrice arity,
   subsumption, emit schema) then just works. Idempotent by the shadow check. *)
let expand_mono_fields (p : program) : program =
  let place_of n =
    List.find_map
      (function TopPlace q when q.pd_name = n -> Some q | _ -> None) p in
  let rec inherited (seen : string list) (base : string) : field_or_op list =
    if List.mem base seen then []   (* cycle guard: loud elsewhere, quiet here *)
    else match place_of base with
      | None -> []
      | Some bq ->
          let up = match bq.pd_subcontains with
            | Some b2 -> inherited (base :: seen) b2
            | None -> [] in
          up @ List.filter (function FoField _ -> true | _ -> false)
                 bq.pd_members
  in
  List.map
    (function
      | TopPlace pd when pd.pd_subcontains <> None ->
          let base = Option.get pd.pd_subcontains in
          let own_names =
            List.filter_map
              (function FoField f -> Some f.fd_name | _ -> None)
              pd.pd_members in
          let inh =
            List.filter
              (function
                | FoField f -> not (List.mem f.fd_name own_names)
                | _ -> false)
              (inherited [pd.pd_name] base) in
          TopPlace { pd with pd_members = inh @ pd.pd_members }
      | td -> td)
    p

let register_decl (env : Tyenv.env) (td : top_decl) : Tyenv.env =
  match td with
  | TopWorld wd -> Tyenv.add_world env wd
  | TopPlace pd when pd.pd_arms <> [] ->
      (* a place with arms IS the named sum: the same registration, not a
         field-place. One production, one rule. *)
      register_fusion pd;
      (* a generic sum's arms mention its parameters as rigid variables *)
      let rigid = Ty_subst.rigid_type_params pd.pd_type_params in
      let arms = List.map (fun v -> { v with v_args = List.map rigid v.v_args }) pd.pd_arms in
      let env = Tyenv.add_named_sum_params env pd.pd_name pd.pd_type_params in
      register_named_sum env pd.pd_name arms
  | TopPlace pd ->
      register_fusion pd;
      let env =
        List.fold_left
          (fun acc -> function
             | FoField field -> register_sum_types_in_ty acc field.fd_ty
             | FoOp op ->
                 let acc =
                   List.fold_left
                     (fun acc p -> register_sum_types_in_ty acc p.param_ty)
                     acc op.op_params
                 in
                 (match op.op_return with
                  | Some ty -> register_sum_types_in_ty acc ty
                  | None -> acc)
             | FoCell _ | FoLaw _ -> acc)
          env pd.pd_members
      in
      Tyenv.add_place env pd
  | TopFun fn ->
      (* Rebind TyUser -> TyVar wherever a TyUser refers to a generic
       * type parameter declared in fn_type_params. Same logic as in
       * check_fun_decl, but applied at registration time so that
       * callers see TyVar in the signature. *)
      let rebind_ty = Ty_subst.rigid_type_params fn.fn_type_params in
      let rebound_params = List.map
        (fun p -> (p.param_name, rebind_ty p.param_ty)) fn.fn_params in
      let rebound_return =
        match fn.fn_return with
        | Some t -> rebind_ty t
        | None -> TyPrim "unit"
      in
      (* `on error E`: the REGISTERED return type is the coproduct T + E.
         Arms are SUB-OBJECTS (extensivity), named by the faces: the success
         arm carries T under T's face name, the failure arm carries E. The
         sum is anonymous and content-addressed (type_tag), so two arrows
         failing the same way share one type. Elimination is the match with
         the witness pattern (`Number as v`, `QueryError as e`) — the
         classifier, not a constructor. *)
      let rebound_return =
        match fn.fn_on_error with
        | None -> rebound_return
        | Some e -> error_sum_of ~ret:rebound_return ~err:e
      in
      let env =
        List.fold_left
          (fun acc (_, t) -> register_sum_types_in_ty acc t)
          (register_sum_types_in_ty env rebound_return) rebound_params
      in
      let sig_ : E.fun_sig = {
        fs_params = rebound_params;
        fs_return = rebound_return;
        fs_visits = fn.fn_visits;
      } in
      Tyenv.add_fun env fn.fn_name sig_
      (* the delta-rule is NOT registered here: hoisted funs precede their
       * places in the decl fold, so named_sums would still be empty and a
       * bare point in the body would desugar to a free Var. The delta sweep
       * is register_deltas below, after every declaration is in the env —
       * same order-independence move as resolve_arm_injections. *)
  | TopMove _ -> env
  | TopReduction rd -> Tyenv.add_reduction env rd
  | TopOperation op ->
      let env =
        List.fold_left
          (fun acc p -> register_sum_types_in_ty acc p.param_ty)
          env op.op_params
      in
      (match op.op_return with
       | Some ty -> register_sum_types_in_ty env ty
       | None -> env)
  | TopImport _ -> env   (* import resolved physically pre-parse; no-op here *)
  | TopImportSym _ -> env   (* selective import: handled in 4b *)
  | TopImportFrom _ -> env   (* cross-Space import: handled at lowering *)
  | TopGeomMorphism gm ->
      (* The morphism's type is El(code) = El(src) -> El(tgt), derived from its
         CaTT code; register the name as a typed arrow so call sites are checked
         against it. Runtime wiring stays separate, at lowering. *)
      (match Catt_r_yon.el_decode (Catt_r_yon.cell_of_geom_morphism gm) with
       | Some (TyArrow (a, b)) ->
           Tyenv.add_fun env gm.gm_name
             ({ fs_params = [("x", a)]; fs_return = b;
                fs_visits = []} : E.fun_sig)
       | _ ->
           (* Code does not decode (El) to a 1-cell arrow. Leave the name
              unregistered: the coherence check below is the SOLE arbiter and
              rejects this case with a located error. Env-building stays
              best-effort and never raises, so the two phases agree. *)
           env)
  | TopReductionCompose _ -> env (* kernel-only *)
  | TopSpace sd ->
      (* Register the space name in declared_spaces for later validation of the
       * `topos T at S` binding. *)
      { env with declared_spaces = sd.sd_name :: env.declared_spaces }
  (* For now topoi are handled by expanding their objects as place_decls
   * recursively. Functors and nat_transforms are metadata at this stage. *)
  | TopTopos td ->
      (* Register the topos first as well, to allow lookup_topos. *)
      let env = Tyenv.add_topos env td in
      let env_with_objs = List.fold_left
        (fun acc pd -> Tyenv.add_place acc pd)
        env
        td.tp_objects in
      (* Register the props declared inside the topos as functions in the
       * tyenv, so they are callable from outside the topos. Equivalent to a
       * top-level `fun ... : proposition { ... }`. *)
      let env_with_props = List.fold_left
        (fun acc (pr : prop_decl) ->
          let fs : Tyenv.fun_sig = {
            fs_params = pr.pr_params;
            fs_return = TyPrim "proposition";
            fs_visits = [];
          } in
          Tyenv.add_fun acc pr.pr_name fs)
        env_with_objs
        td.tp_props in
      env_with_props
  | TopMorph mp ->
      (* Register the morph name in declared_morphs (and the full decl in
       * morph_decls) for validating a nat_transform's from/to. *)
      let env = { env with
        declared_morphs = mp.mp_name :: env.declared_morphs;
        morph_decls = (mp.mp_name, mp) :: env.morph_decls } in
      (* Register on_object both as the short alias (the morph name) and as the
       * canonical long name (`<morph_name>__on_object`). *)
      let env_with_obj = match mp.mp_on_object with
       | None -> env
       | Some fd ->
           let return_ty = match fd.fn_return with
             | Some t -> t
             | None -> TyPrim "unknown" in
           let params = List.map
             (fun (p : param) -> (p.param_name, p.param_ty)) fd.fn_params in
           let fs : Tyenv.fun_sig = {
             fs_params = params;
             fs_return = return_ty;
             fs_visits = [];
           } in
           let env1 = Tyenv.add_fun env mp.mp_name fs in
           Tyenv.add_fun env1 (mp.mp_name ^ "__on_object") fs
      in
      List.fold_left (fun env_acc (n_src, _m_tgt) ->
        let wrapper_name = mp.mp_name ^ "__" ^ n_src in
        let fs : Tyenv.fun_sig = {
          fs_params = [("x", TyPrim "number")];
          fs_return = TyPrim "number";
          fs_visits = [];
        } in
        Tyenv.add_fun env_acc wrapper_name fs
      ) env_with_obj mp.mp_on_morphism_map
  | TopNatTransform _ -> env
  | TopFunctor ft ->
      (* a nat transform `from F to G` finds the ends of F here; its fun is registered beside it *)
      let name = ft.ft_fun.fn_name in
      let mp : morph_decl = {
        mp_name = name; mp_on_error = None;
        mp_source = ft.ft_from; mp_target = ft.ft_to;
        mp_on_object = None; mp_on_morphism_map = []; mp_laws = [];
        mp_loc = ft.ft_loc } in
      { env with declared_morphs = name :: env.declared_morphs;
                 morph_decls = (name, mp) :: env.morph_decls }

(* The named sum's own check (a place with arms). The sum is registered by
   register_decl; constructors are checked
   structurally at their hit/match use sites (arity, exhaustive cover). Here we
   only reject a duplicated constructor name, which would make dispatch
   ambiguous. *)
let check_named_sum (name : string) (variants : variant list) (loc : location)
    : unit tc_result =
  let rec dup seen = function
    | [] -> ok ()
    | v :: rest ->
        if List.mem v.v_name seen then
          err loc (Printf.sprintf
            "inductive %s: duplicate constructor %s" name v.v_name)
        else dup (v.v_name :: seen) rest
  in
  dup [] variants

(* Place refactor stage 3: members declared ON a union. A map out of a
   coproduct is a tuple of maps, so a field on the union is an OBLIGATION on
   every arm: each arm must expose it. Verified with the same machine
   `this <` rides — place_field_subset, union as super, arm as sub —
   in the opposite direction. Ops/cells/laws on a union are not enabled yet
   (fork 3 / stage 5): fail closed, never accept-and-ignore. *)
let check_union_members (env : Tyenv.env) (ctx : Reduce.ctx)
    (pd : place_decl) : unit tc_result =
  let fields =
    List.filter_map (function FoField f -> Some f | _ -> None) pd.pd_members in
  let non_fields = List.filter (function
      | FoField _ -> false
      | FoLaw (_, Some _) -> false
      | _ -> true) pd.pd_members in
  let* () =
    match non_fields with
    | [] -> ok ()
    | fo :: _ ->
        let what = match fo with
          | FoOp o -> Printf.sprintf "operation %s" o.op_name
          | FoCell c -> Printf.sprintf "cell %s" c.cell_name
          | FoLaw (l, _) -> Printf.sprintf "law %s" l
          | FoField _ -> assert false in
        err pd.pd_loc (Printf.sprintf
          "place %s: %s on a union is not yet enabled -- only fields are \
           allowed alongside `this >` arms (operations/cells/laws on unions \
           are a later increment)." pd.pd_name what)
  in
  if fields = [] then ok ()
  else
    List.fold_left (fun acc v ->
      let* () = acc in
      match arm_resolves_to_place env v with
      | Some apd ->
          if place_field_subset env ctx pd apd then ok ()
          else
            let missing =
              List.filter_map (fun (f : field_decl) ->
                let apd_fields =
                  List.filter_map
                    (function FoField g -> Some g.fd_name | _ -> None)
                    apd.pd_members in
                if List.mem f.fd_name apd_fields then None else Some f.fd_name)
                fields in
            err pd.pd_loc (Printf.sprintf
              "place %s: field%s %s declared on the union %s not exposed \
               by arm %s -- a field on a disjoint union is an obligation on \
               every arm (a map out of a coproduct is a tuple of maps)."
              pd.pd_name
              (if List.length missing = 1 then "" else "s")
              (String.concat ", " missing)
              (if List.length missing = 1 then "is" else "are")
              apd.pd_name)
      | None ->
          err pd.pd_loc (Printf.sprintf
            "place %s: arm %s does not expose the field%s declared on the \
             union -- a field on a union is an obligation on every arm, so \
             every arm must be a declared place exposing it."
            pd.pd_name v.v_name
            (if List.length fields = 1 then " " ^ (List.hd fields).fd_name
             else "s")))
      (ok ()) pd.pd_arms

(* ─── The containment rule ───────────────────────────
   An arrow declared in the body of `place P` must TOUCH the house: P is the
   source or the target of its clause. It need not coincide with both —
   `morph Parse from Text to Number` inside `place Number` is legitimate.
   `fun` has no clause: the house IS the container, always valid. Entry is
   exempt (the entry pseudo-place hosts the program's arrows and is already
   world-exempt; retag_home records no home for it). The home rides the SITE
   (arrow_home_sites), never the name. *)
let check_arrow_containment (td : top_decl) : unit tc_result =
  let home (loc : location) =
    Hashtbl.find_opt Surface_ast.arrow_home_sites
      (loc.file, loc.start_line, loc.start_col) in
  let touch (loc : location) (descr : string) (ends : string list) =
    match home loc with
    | None -> ok ()
    | Some house ->
        if List.mem house ends then ok ()
        else
          let hint = match ends with e :: _ -> e | [] -> house in
          err loc (Printf.sprintf
            "`%s` does not touch `%s` — declare it in `%s`."
            descr house hint)
  in
  match td with
  | TopMorph mp ->
      touch mp.mp_loc
        (Printf.sprintf "morph %s from %s to %s"
           mp.mp_name mp.mp_source mp.mp_target)
        [mp.mp_source; mp.mp_target]
  | TopMove mv ->
      let ends =
        mv.mv_from @ (match mv.mv_to with Some t -> [t] | None -> []) in
      touch mv.mv_loc
        (Printf.sprintf "move %s (%s)" mv.mv_name (String.concat " -> " ends))
        ends
  | TopGeomMorphism gm ->
      touch gm.gm_loc
        (Printf.sprintf "geomorph %s from %s to %s"
           gm.gm_name gm.gm_source_site gm.gm_target_site)
        [gm.gm_source_site; gm.gm_target_site]
  | TopNatTransform nt ->
      touch nt.nt_loc
        (Printf.sprintf "nat transform %s from %s to %s"
           nt.nt_name nt.nt_source_morph nt.nt_target_morph)
        [nt.nt_source_morph; nt.nt_target_morph]
  | TopReduction rd ->
      touch rd.rd_loc
        (Printf.sprintf "reduction %s of %s" rd.rd_name rd.rd_of) [rd.rd_of]
  | _ -> ok ()

(* ─── The level check ──────────────────────────────────────────────────
   Containment says "the container appears among the endpoints". It does
   not say what KIND the endpoints are — and that is the question which
   blocks the four category errors:

     functor F from A to B   with A, B places  -> a functor does not go
                                                  between objects
     morph  M from A to B    with A, B worlds  -> a morphism does not go
                                                  between categories
     (and, composed with containment) a functor written in a place,
      a morph written in the package file.

   It is decidable and costs one comparison: the compiler already knows
   what is a world (from the toml) and what is a place (from the files).
   Verifying the LAWS is another matter — F(g∘f) = F(g)∘F(f) over
   arbitrary arrows is the halting problem — and it belongs to the algebra,
   where `law` acquires a mechanical meaning: there the reducer
   arbitrates over the generators (few by design, which is the point of a
   small site) and when it does not reduce it says "I could not
   verify", not "it is false". The same model as `clear`. *)
let check_arrow_level (env : Tyenv.env) (td : top_decl) : unit tc_result =
  let is_world n = Tyenv.lookup_world env n <> None in
  let is_place n = Tyenv.lookup_place env n <> None in
  (* The verdict is given only on what is unambiguous: a name that is both
     a world and a place (homonymy is legal) decides nothing, and an
     undeclared name is a different error, reported elsewhere. Never a
     verdict on a guess — the same discipline as the reducer, which
     refuses rather than guesses. *)
  let only_world n = is_world n && not (is_place n) in
  match td with
  | TopMorph mp ->
      let a = mp.mp_source and b = mp.mp_target in
      if only_world a && only_world b then
        err mp.mp_loc (Printf.sprintf
          "morph %s from %s to %s: %s and %s are WORLDS, and a morph goes \
           between OBJECTS — an arrow between categories is a `functor`. \
           (A morph's home is its target place; a functor's is the package file.)"
          mp.mp_name a b a b)
      else ok ()
  | _ -> ok ()

(* ─── One name, one arrow, in a home ───────────────────────────────
   The injections of a coproduct's arms and the arrows declared in its braces
   share one namespace: `Ask.Yes` names one arrow of the home Ask. An arm and
   an arrow of the same home with one name would make `Ask.Yes(..)` mean two
   things; it is refused (E2005), and the message asks to rename one. *)
let arm_name_clashes (p : program) : type_error list =
  let home (loc : location) =
    Hashtbl.find_opt Surface_ast.arrow_home_sites
      (loc.file, loc.start_line, loc.start_col) in
  let base h n =
    let pfx = h ^ "__" in
    let lp = String.length pfx in
    if String.length n > lp && String.sub n 0 lp = pfx
    then String.sub n lp (String.length n - lp) else n in
  let sited n l = match home l with Some h -> [(h, n, l)] | None -> [] in
  let homed =
    List.concat_map (function
      | TopFun fd ->
          (match fd.fn_home with
           | Some h -> [(h, base h fd.fn_name, fd.fn_loc)]
           | None -> [])
      | TopPlace pd ->
          List.filter_map (function
            | FoOp o -> Some (pd.pd_name, o.op_name, o.op_loc)
            | FoLaw (l, Some _) when pd.pd_arms <> [] ->
                Some (pd.pd_name, l, pd.pd_loc)
            | _ -> None) pd.pd_members
      | TopMorph mp -> sited mp.mp_name mp.mp_loc
      | TopMove mv -> sited mv.mv_name mv.mv_loc
      | TopFunctor ft -> sited ft.ft_fun.fn_name ft.ft_loc
      | TopGeomMorphism gm -> sited gm.gm_name gm.gm_loc
      | TopNatTransform nt -> sited nt.nt_name nt.nt_loc
      | TopReduction rd -> sited rd.rd_name rd.rd_loc
      | _ -> []) p in
  List.concat_map (function
    | TopPlace pd when pd.pd_arms <> [] ->
        List.filter_map (fun v ->
          match List.find_opt (fun (h, n, _) -> h = pd.pd_name && n = v.v_name)
                  homed with
          | Some (_, _, l) ->
              Some { err_loc = l; err_code = Error_codes.Arm_name_clash;
                     err_msg = Printf.sprintf
                       "`%s.%s` names two arrows: the injection of the arm %s \
                        of %s and an arrow declared in its braces. In the home \
                        of a place one name names one arrow; rename one of them."
                       pd.pd_name v.v_name v.v_name pd.pd_name }
          | None -> None) pd.pd_arms
        @ List.filter_map (function
            | FoLaw (l, Some _) ->
                (match List.filter (fun (h, n, _) -> h = pd.pd_name && n = l) homed with
                 | _ :: _ :: _ ->
                     Some { err_loc = pd.pd_loc; err_code = Error_codes.Arm_name_clash;
                            err_msg = Printf.sprintf
                              "`%s.%s` names two arrows: the cell of the law %s and an arrow \
                               declared in its braces. In the home of a place one name names \
                               one arrow; rename one of them." pd.pd_name l l }
                 | _ -> None)
            | _ -> None) pd.pd_members
    (* a name in a place means one thing: e.f is the field f, e.f(x) the field applied or the fun *)
    | TopPlace pd ->
        List.filter_map (function
          | FoField f ->
              (match List.find_opt (fun (h, n, _) -> h = pd.pd_name && n = f.fd_name) homed with
               | Some (_, n, l) ->
                   Some { err_loc = l; err_code = Error_codes.Arm_name_clash;
                          err_msg = Printf.sprintf
                            "`%s` is a field of %s and a fun of %s: a name in a place means one \
                             thing; rename one of them" n pd.pd_name pd.pd_name }
               | None -> None)
          | _ -> None) pd.pd_members
    | _ -> []) p

(* The library owns its place names: the prelude's (known by their site)
   and the registry's (List, Math, Time, ...). A user place with one of them
   would take the library's place for every reader keyed by the name, the
   library's own code included (HashMap.get returns the prelude's Lookup;
   Math.gcd is the registry's). Refused, E2006; a place that means to extend
   the library's declares itself under it with `this <`. *)
let library_name_collisions (p : program) : type_error list =
  let prelude =
    List.filter_map (function
      | TopPlace pd when in_prelude_file pd.pd_loc -> Some pd.pd_name
      | _ -> None) p in
  List.filter_map (function
    | TopPlace pd when not (in_prelude_file pd.pd_loc)
                    && (List.mem pd.pd_name prelude
                        || List.mem pd.pd_name Stdlib_runtime.stdlib_place_names) ->
        Some { err_loc = pd.pd_loc; err_code = Error_codes.Library_name_taken;
               err_msg = Printf.sprintf
                 "place %s takes the name of a place of the library, which \
                  owns it. Rename yours, or, to extend the library's, declare \
                  your own place under it: `place My%s { this < %s ... }`."
                 pd.pd_name pd.pd_name pd.pd_name }
    | _ -> None) p

(* A recursive place is strictly positive: within a group of places that name
   one another (a component of the condensation of the graph of their fields),
   no member occurs left of an arrow in the field of a member. A place p with
   `f p -> Number` would give p = not p: the logic of the types would prove
   anything, and the checker could loop (Lambek, Scott, Part I, Prop. 15.4;
   Pierce ch. 20; Harper ch. 16). Refused, E2020. *)
let positivity_errors (p : program) : type_error list =
  let decls = List.filter_map (function TopPlace pd -> Some pd | _ -> None) p in
  let names = List.map (fun pd -> pd.pd_name) decls in
  let rec mentions (t : ty) : string list =
    match t with
    | TyUser n | TyVar n -> [n]
    | TyApp (n, ts) -> n :: List.concat_map mentions ts
    | TyArrow (a, b) | TyMap (a, b) | TyPi (_, a, b) | TySigma (_, a, b) -> mentions a @ mentions b
    | TyChannel a | TySubscription (_, a) -> mentions a
    | TyId (a, _, _) -> mentions a
    | TySum vs | TySumIn (vs, _) -> List.concat_map (fun v -> List.concat_map mentions v.v_args) vs
    | _ -> [] in
  let field_tys (pd : place_decl) =
    List.filter_map (function FoField f -> Some (f.fd_name, f.fd_ty) | _ -> None) pd.pd_members
    @ List.concat_map (fun (v : variant) -> List.map (fun t -> (v.v_name, t)) v.v_args) pd.pd_arms in
  (* The parameters of a parametric place that stand left of an arrow in its fields: an argument
     there stands left of the arrow too. The least fixed point over the places, which only grows
     and is bounded by the parameters. *)
  let left_params : (string, string list) Hashtbl.t = Hashtbl.create 16 in
  (* the names left of an arrow, at any depth of the left *)
  let rec negative (t : ty) : string list =
    match t with
    | TyArrow (a, b) | TyPi (_, a, b) -> mentions a @ negative b
    | TyApp (n, ts) ->
        let left = Option.value (Hashtbl.find_opt left_params n) ~default:[] in
        let ps = match List.find_opt (fun pd -> pd.pd_name = n) decls with
          | Some pd -> pd.pd_type_params | None -> [] in
        List.concat (List.mapi (fun i a ->
            match List.nth_opt ps i with
            | Some x when List.mem x left -> mentions a
            | _ -> negative a) ts)
    | TyMap (a, b) | TySigma (_, a, b) -> negative a @ negative b
    | TyChannel a | TySubscription (_, a) | TyId (a, _, _) -> negative a
    | TySum vs | TySumIn (vs, _) -> List.concat_map (fun v -> List.concat_map negative v.v_args) vs
    | _ -> [] in
  let rec grow () =
    let changed = ref false in
    List.iter (fun pd ->
        if pd.pd_type_params <> [] then begin
          let left = List.concat_map (fun (_, t) -> negative t) (field_tys pd) in
          let now = List.filter (fun x -> List.mem x left) pd.pd_type_params in
          if now <> Option.value (Hashtbl.find_opt left_params pd.pd_name) ~default:[] then begin
            Hashtbl.replace left_params pd.pd_name now; changed := true end
        end) decls;
    if !changed then grow () in
  grow ();
  let succ n = match List.find_opt (fun pd -> pd.pd_name = n) decls with
    | Some pd -> List.filter (fun m -> List.mem m names)
                   (List.concat_map (fun (_, t) -> mentions t) (field_tys pd))
    | None -> [] in
  List.concat_map (fun group ->
      if not (Call_graph.recursive succ group) then [] else
      List.concat_map (fun n ->
          match List.find_opt (fun pd -> pd.pd_name = n) decls with
          | None -> []
          | Some pd ->
              List.filter_map (fun (f, t) ->
                  match List.find_opt (fun m -> List.mem m group) (negative t) with
                  | Some m ->
                      Some { err_loc = pd.pd_loc; err_code = Error_codes.Place_not_positive;
                             err_msg = Printf.sprintf
                               "a recursive place is not strictly positive: %s appears left of \
                                an arrow in the field %s of %s. A recursive place appears only \
                                right of the arrows of its fields." m f n }
                  | None -> None) (field_tys pd)) group)
    (Call_graph.condensation names succ)

(* The names the compiler and the runtime make are theirs: a name that begins
   with `__` (the names the compiler generates), with `yon_rt_` (the runtime),
   or that is the qualified name of a fun of a house, `House__f` (a place of
   the program or of the library, and the houses the lowering makes: Stream,
   Wire, Spawn). A user fun or place with such a name would take the place of
   the one the compiler means, in the program or at the link. Refused, E2025.
   A fun of the user is no symbol of the executable either (it is emitted with
   internal linkage), so `strlen` or `malloc` take nothing from the system. *)
(* A function the parser lifted out of an inline lambda (it made the name). *)
let is_lifted_lambda (name : string) : bool =
  Hashtbl.mem Surface_ast.lifted_lambdas name

let reserved_names (p : program) : type_error list =
  let places = List.filter_map (function TopPlace pd -> Some pd.pd_name | _ -> None) p in
  let houses = ["Stream"; "Wire"; "Spawn"] @ places in
  let written (fd : fun_decl) =
    match fd.fn_home with
    | Some h when String.starts_with ~prefix:(h ^ "__") fd.fn_name ->
        String.sub fd.fn_name (String.length h + 2) (String.length fd.fn_name - String.length h - 2)
    | _ -> fd.fn_name in
  let why n =
    if String.starts_with ~prefix:"__" n then Some "it begins with `__`, as the names the compiler makes"
    else if String.starts_with ~prefix:"yon_rt_" n then Some "it begins with `yon_rt_`, as the names of the runtime"
    else
      match Str.bounded_split (Str.regexp_string "__") n 2 with
      | [h; _] when List.mem h houses && String.length h < String.length n - 2 ->
          Some (Printf.sprintf "it is the qualified name of a fun of the house %s (%s.%s)"
                  h h (String.sub n (String.length h + 2) (String.length n - String.length h - 2)))
      | _ -> None in
  let refuse loc n w =
    { err_loc = loc; err_code = Error_codes.Name_reserved;
      err_msg = Printf.sprintf
        "the name `%s` is reserved: %s. Rename it." n w } in
  List.filter_map (function
    (* a declaration with no site is one the compiler made *)
    | TopFun fd when fd.fn_loc.file <> "" && not (in_prelude_file fd.fn_loc)
                     && not (is_lifted_lambda fd.fn_name) ->
        let n = written fd in
        Option.map (refuse fd.fn_loc n) (why n)
    | TopPlace pd when pd.pd_loc.file <> "" && not (in_prelude_file pd.pd_loc) ->
        Option.map (refuse pd.pd_loc pd.pd_name) (why pd.pd_name)
    | _ -> None) p

(* `is given` declares the face of a primitive of the runtime, which the
   compiler wires: the library's, so the prelude's only (E2007). A function
   of a user file has a body written in Yon. *)
let given_outside_prelude (p : program) : type_error list =
  List.filter_map (function
    | TopFun fd when fd.fn_given && not (Surface_ast.is_axiom_fun fd)
                     && not (in_prelude_file fd.fn_loc) ->
        Some { err_loc = fd.fn_loc; err_code = Error_codes.Given_outside_prelude;
               err_msg = Printf.sprintf
                 "fun %s is given: the primitives of the runtime are declared \
                  in the prelude only. Write its body in Yon, or call the \
                  library's function."
                 (Str.global_replace (Str.regexp_string "__") "." fd.fn_name) }
    | _ -> None) p

(* `axiom fun` states what nothing proves, and the language proves what it holds: it stands
   only in the house of the raw word, the one that declares the word of a value and the value
   of a word as primitives of the runtime (CLAUDE.md: SystemOs and the raw memory of a heap).
   The house is read off the program, never from a list of names: a place is that house when
   it declares both `word_of` and `value_of` given. Anywhere else the axiom is E2027. *)
let house_of (name : string) : string option =
  let n = String.length name in
  let rec go i =
    if i + 1 >= n then None
    else if name.[i] = '_' && name.[i + 1] = '_' then Some (String.sub name 0 i)
    else go (i + 1) in
  go 0

let houses_of_the_raw_word (p : program) : string list =
  let given = List.filter_map (function
      | TopFun fd when fd.fn_given -> Some fd.fn_name
      | _ -> None) p in
  List.filter_map (fun n -> match house_of n with
      | Some h when n = h ^ "__word_of" && List.mem (h ^ "__value_of") given -> Some h
      | _ -> None) given

let axiom_outside_raw_word (p : program) : type_error list =
  let houses = houses_of_the_raw_word p in
  List.filter_map (function
    | TopFun fd when Surface_ast.is_axiom_fun fd
                     && not (match house_of fd.fn_name with
                             | Some h -> List.mem h houses
                             | None -> false) ->
        Some { err_loc = fd.fn_loc; err_code = Error_codes.Axiom_outside_raw_word;
               err_msg = Printf.sprintf
                 "axiom fun %s stands outside the house of the raw word: an axiom is what                   nothing proves, and only the word of a value and the value of a word are                   taken for granted. Prove it with a proof fun, or take it as a hypothesis,                   a refined parameter `{ x : A where P }`"
                 (Str.global_replace (Str.regexp_string "__") "." fd.fn_name) }
    | _ -> None) p

(* A fun whose body is only the mediatrice of its parameters, each in the field of its
   place and in their order, adds nothing to P ⟨ … ⟩: it is a second way to write it
   (E2019), as `List.cons` would be for `↪ Cons`. A fun that computes a field, gives a
   default, takes the parameters in another order or declares `on error` (its value is
   injected into a coproduct) is not this. *)
let masked_ctors (p : program) : type_error list =
  let written (fd : fun_decl) =
    match fd.fn_home with
    | Some h when String.starts_with ~prefix:(h ^ "__") fd.fn_name ->
        String.sub fd.fn_name (String.length h + 2) (String.length fd.fn_name - String.length h - 2)
    | _ -> fd.fn_name in
  let masked (fd : fun_decl) =
    match fd.fn_body with
    | [SReturn (ENew (pl, fas, _), _)]
      when fd.fn_on_error = None && fd.fn_params <> [] && List.length fas = List.length fd.fn_params
           && List.for_all2 (fun (fa : field_assignment) (pa : param) ->
                match fa.fa_value with EVar (x, _) -> x = pa.param_name | _ -> false)
                fas fd.fn_params ->
        Some (pl, fas)
    | _ -> None in
  List.filter_map (function
    | TopFun fd when fd.fn_loc.file <> "" && not (is_lifted_lambda fd.fn_name) ->
        Option.map (fun (pl, fas) ->
          let example = String.concat " " (List.map2 (fun (fa : field_assignment) (pa : param) ->
            fa.fa_name ^ " " ^ pa.param_name) fas fd.fn_params) in
          { err_loc = fd.fn_loc; err_code = Error_codes.Writing_refused;
            err_msg = Printf.sprintf
              "`%s` repeats %s \xe2\x9f\xa8 \xe2\x80\xa6 \xe2\x9f\xa9: a fun whose body is only the \
               mediatrice of its parameters, in their order, is a second way to write it. \
               Write the mediatrice where it is called: %s \xe2\x9f\xa8 %s \xe2\x9f\xa9."
              (written fd) pl pl example }) (masked fd)
    | _ -> None) p

let rec check_decl (env : Tyenv.env) (ctx : Reduce.ctx) (td : top_decl) : unit tc_result =
  let* () = check_arrow_containment td in
  let* () = check_arrow_level env td in
  match td with
  | TopWorld _ -> ok ()
  | TopPlace pd when pd.pd_arms <> [] ->
      (* a place with arms IS the named sum: the sum check plus the stage-3
         member obligations. Not the field-place check. *)
      let* () = check_named_sum pd.pd_name pd.pd_arms pd.pd_loc in
      (* a payload arm whose head also names another place is a genuine
         conflict — never picked silently.
         Two cases, both loud: (i) the head names a USER place; (ii) the head
         names the SYNTHETIC of a payload arm in ANOTHER union — synthetic
         identity is name-nominal (leaf_root hashes the name only), so
         same-named arms in two unions would share a root AND the injection
         chain is single-parent: the second would mis-resolve in silence. *)
      let* () =
        List.fold_left (fun acc v ->
          let* () = acc in
          if v.v_args = [] then ok ()
          else match Tyenv.lookup_place env v.v_name with
            | None -> ok ()
            | Some other ->
                if Tyenv.is_synthetic_place env v.v_name then
                  (* our own synthetic (this union's arm, registered by the
                     second pass) is fine; another union's synthetic is not. *)
                  (match other.pd_subcontains with
                   | Some parent when parent = pd.pd_name -> ok ()
                   (* an arm with a payload may be listed by more than one coproduct:
                      the expected type or a qualifier says which injection it is *)
                   | _ -> ok ())
                else
                  err pd.pd_loc (Printf.sprintf
                    "place %s: arm %s carries a payload but also names a \
                     declared place — rename one; a payload arm synthesizes \
                     its own place and cannot shadow a user declaration"
                    pd.pd_name v.v_name))
          (ok ()) pd.pd_arms
      in
      let* () = check_algebra_models env ctx pd in
      let* () = check_cells env ctx pd in
      check_union_members env ctx pd
  | TopPlace pd -> check_place_decl env ctx pd
  | TopFun fn -> check_fun_decl env ctx fn
  | TopMove md -> check_move_decl env ctx md
  | TopReduction rd -> check_reduction_decl env ctx rd
  | TopOperation _ -> ok ()
  | TopImport _ -> ok ()   (* import resolved physically pre-parse; no-op here *)
  | TopImportSym _ -> ok ()   (* selective import: handled in 4b *)
  | TopImportFrom _ -> ok ()   (* cross-Space import: handled at lowering *)
  | TopGeomMorphism gm ->
      (* type-check the optional pull/push functions if present.
       * Lawfulness (adjunction pull-push, left exactness of pull) is
       * verified separately by the topos kernel; at this layer we
       * check syntactic well-formedness only. *)
      let gm_env =
        Tyenv.with_transport_pair env gm.gm_source_site gm.gm_target_site
      in
      let* () = match gm.gm_pull with
        | Some pull -> check_fun_decl gm_env ctx pull
        | None -> ok () in
      let* () = (match gm.gm_push with
       | Some push -> check_fun_decl gm_env ctx push
       | None -> ok ()) in
      (* Derived-El coherence: the morphism's CaTT code must decode (El) to the
         directed arrow El(src) -> El(tgt). This wires el_decode into the
         checker; a well-formed morphism satisfies it by construction. *)
      let cell = Catt_r_yon.cell_of_geom_morphism gm in
      (match Catt_r_yon.el_decode cell with
       | Some (TyArrow (_, _)) -> ok ()
       | _ ->
           err gm.gm_loc
             (Printf.sprintf
                "geom morphism %s: code does not decode (El) to a directed arrow El(%s) -> El(%s)"
                gm.gm_name gm.gm_source_site gm.gm_target_site))
  | TopReductionCompose _ -> ok ()  (* kernel-only *)
  | TopSpace _ -> ok ()             (* a space is a directory *)
  (* Topoi are validated object by object via check_place_decl recursively. *)
  | TopTopos td ->
      (* Validate the explicit binding `topos T at S`: if present, the space S
       * must actually be declared. *)
      let* () =
        match td.tp_at_space with
        | None -> ok ()
        | Some s ->
            if List.mem s env.declared_spaces then ok ()
            else err td.tp_loc (Printf.sprintf
                "topos %s declares 'at %s' but space %s is not declared. \
                 Add 'space %s' before the topos declaration."
                td.tp_name s s s)
      in
      let rec check_all = function
        | [] -> ok ()
        | pd :: rest ->
            let* () = check_place_decl env ctx pd in
            check_all rest
      in
      let* () = check_all td.tp_objects in
      (* Structural check of the prop bodies. For each prop with a body, we
       * build an equivalent fun_decl with return type proposition and pass it
       * to check_fun_decl. This verifies:
       *  - the parameters are well-typed in the topos context
       *  - the body is a valid expression
       *  - the final expression has a type compatible with proposition
       *    (boolean == proposition via simple_ty_compatible) *)
      let env_with_objs = List.fold_left
        (fun acc pd -> Tyenv.add_place acc pd)
        env td.tp_objects in
      let rec check_props = function
        | [] -> ok ()
        | (pr : prop_decl) :: rest when pr.pr_quants <> [] ->
            (* a quantifier left over a type that is not finite *)
            let (_, x, ty) = List.hd pr.pr_quants in
            ignore rest;
            err pr.pr_loc (Printf.sprintf
              "prop %s quantifies %s over %s, which is not a place of nullary arms: a prop is a proposition the program computes, and a quantifier has a value only over a finite place (the meet or the join of its arms)"
              pr.pr_name x (Tyenv.ty_to_string ty))
        | (pr : prop_decl) :: rest ->
            (match pr.pr_body_opt with
             | None -> check_props rest
             | Some body ->
                 let params : param list = List.map
                   (fun (n, t) -> { param_name = n; param_ty = t }) pr.pr_params in
                 let fn : fun_decl = {
                   fn_name = pr.pr_name;
                   fn_type_params = [];
                   fn_params = params;
                   fn_return = Some (TyPrim "proposition");
                   fn_on_error = None; fn_visits = []; fn_internal = false; fn_given = false; fn_home = None;
                   fn_body = [ SReturn (body, pr.pr_loc) ];
                   fn_loc = pr.pr_loc;
                 } in
                 let* () = check_fun_decl env_with_objs ctx fn in
                 let body_core = Desugar.desugar_expr_pure env_with_objs body in
                 let sheaf_ctx =
                   { ctx with Reduce.deltas = Dispatcher.certified_deltas env_with_objs }
                 in
                 let* () = List.fold_left
                   (fun acc (param_name, param_ty) ->
                      let* () = acc in
                      match param_ty with
                      | TyUser place_name ->
                          (match Tyenv.lookup_place env_with_objs place_name with
                           | Some pd ->
                               (match Tyenv.lookup_world env_with_objs pd.pd_world with
                                | Some wd ->
                                    (match quotient_rel_of_world wd with
                                     | Some rel ->
                                         let domain = C.TyPlace place_name in
                                         let canon =
                                           Sheaf.quotient_canon ~rel ~domain
                                         in
                                         (match body_core with
                                          | Some core ->
                                              let field =
                                                C.Lam (param_name, domain, core)
                                              in
                                              if Sheaf.field_factors_through
                                                   sheaf_ctx ~canon ~field
                                              then ok ()
                                              else err pr.pr_loc (Printf.sprintf
                                                "prop %s parameter %s reads finer than %s and does not descend through quotient world %s"
                                                pr.pr_name param_name rel wd.wd_name)
                                          | None ->
                                              err pr.pr_loc (Printf.sprintf
                                                "prop %s parameter %s cannot be proven to descend through %s"
                                                pr.pr_name param_name rel))
                                     | None -> ok ())
                                | None -> ok ())
                           | None -> ok ())
                      | _ -> ok ())
                   (ok ()) pr.pr_params
                 in
                 check_props rest)
      in
      check_props td.tp_props
  | TopMorph mp ->
      (* Validate the on_object body if present. *)
      let* () =
        match mp.mp_on_object with
        | None -> ok ()
        | Some fd ->
            let on_obj_name = mp.mp_name ^ "__on_object" in
            let fd_renamed = { fd with fn_name = on_obj_name } in
            check_fun_decl env ctx fd_renamed
      in
      (* Validate the `on_morphism N via M` bindings. M may be:
       *   (a) an ordinary `fun` -> the wrapper calls M(x) directly
       *   (b) a `reduction` with a clause named N -> the wrapper calls
       *       M__N(x), the reduction clause that categorically realizes the
       *       morphism N
       *
       * If M is neither a fun nor a reduction, error. If M is a reduction but
       * has no clause N, error with an explicit message. *)
      let rec check_via_bindings = function
        | [] -> ok ()
        | (n_src, m_tgt) :: rest ->
            (match Tyenv.lookup_fun env m_tgt with
             | Some fs ->
                 (* Functoriality (W6): when the source topos is DECLARED and
                  * n_src is one of its morphisms, the via-target M must have the
                  * signature F applied to n_src's, where F is the object action
                  * (on_object: src_obj |-> tgt_obj). Skips (accepts) when the
                  * topos is undeclared / n_src is not a declared morphism / there
                  * is no on_object — so morphs over undeclared topoi (the
                  * f64-handle placeholder convention, e.g. c_morph_on_morphism)
                  * are untouched. *)
                 let* () =
                   (match Tyenv.lookup_topos env mp.mp_source, mp.mp_on_object with
                    | Some src_topos, Some on_obj ->
                        (match
                           List.find_opt
                             (fun (op : operation_decl) -> op.op_name = n_src)
                             src_topos.tp_morphisms,
                           on_obj.fn_params, on_obj.fn_return
                         with
                         | Some op, src_param :: _, Some tgt_obj ->
                             let src_obj = src_param.param_ty in
                             let apply_f t =
                               if Dispatcher.type_equal env ctx t src_obj
                               then tgt_obj else t in
                             let exp_params =
                               List.map (fun (p : param) -> apply_f p.param_ty)
                                 op.op_params in
                             let exp_ret =
                               (match op.op_return with
                                | Some r -> apply_f r | None -> TyPrim "number") in
                             let act_params = List.map snd fs.Tyenv.fs_params in
                             let params_ok =
                               List.length exp_params = List.length act_params
                               && List.for_all2
                                    (fun e a -> Dispatcher.type_equal env ctx e a)
                                    exp_params act_params in
                             if params_ok
                                && Dispatcher.type_equal env ctx exp_ret
                                     fs.Tyenv.fs_return
                             then ok ()
                             else err mp.mp_loc (Printf.sprintf
                               "morph %s: 'on morphism %s via %s' violates \
                                functoriality. The object action maps %s to %s, \
                                so %s must have type F(dom)->F(cod) of %s."
                               mp.mp_name n_src m_tgt
                               (Tyenv.ty_to_string src_obj)
                               (Tyenv.ty_to_string tgt_obj) m_tgt n_src)
                         | _ -> ok ())
                    | _ -> ok ())
                 in
                 check_via_bindings rest
             | None ->
                 match Tyenv.lookup_reduction env m_tgt with
                 | Some rd ->
                     (* Check that the reduction has a clause named n_src. *)
                     let has_clause = List.exists (function
                       | RcOn (cname, _, _, _) -> cname = n_src
                       | RcLet _ -> false
                     ) rd.rd_clauses in
                     if has_clause then check_via_bindings rest
                     else err mp.mp_loc (Printf.sprintf
                       "morph %s declares 'on_morphism %s via %s' but \
                        reduction %s has no clause 'on %s'. The 'via' \
                        target must be either a function in scope or a \
                        reduction with a matching clause."
                       mp.mp_name n_src m_tgt m_tgt n_src)
                 | None ->
                     err mp.mp_loc (Printf.sprintf
                       "morph %s declares 'on_morphism %s via %s' but \
                        %s is neither a function nor a reduction. The \
                        'via' target must be a fun or a reduction with \
                        a matching clause."
                       mp.mp_name n_src m_tgt m_tgt))
      in
      check_via_bindings mp.mp_on_morphism_map
  | TopFunctor _ -> ok ()   (* its fun is checked as a fun *)
  | TopNatTransform nt ->
      (* Validate each binding
       *   for each X by Y
       * where Y must be a fun or a reduction with a clause named X.
       *
       * Also validate that the two ends are declared functors sharing the same
       * source and target topos: eta : F => G requires F, G : A -> B with A and
       * B in common. *)
      let* () =
        let src_opt = List.assoc_opt nt.nt_source_morph env.morph_decls in
        let tgt_opt = List.assoc_opt nt.nt_target_morph env.morph_decls in
        match src_opt, tgt_opt with
        | None, _ ->
            err nt.nt_loc (Printf.sprintf
              "nat transform %s goes from %s, and %s is no functor: a transformation goes \
               between two functors, each declared beside the topos it starts from"
              nt.nt_name nt.nt_source_morph nt.nt_source_morph)
        | _, None ->
            err nt.nt_loc (Printf.sprintf
              "nat transform %s goes to %s, and %s is no functor: a transformation goes \
               between two functors, each declared beside the topos it starts from"
              nt.nt_name nt.nt_target_morph nt.nt_target_morph)
        | Some src, Some tgt ->
            if src.mp_source <> tgt.mp_source then
              err nt.nt_loc (Printf.sprintf
                "nat transform %s goes between the functors %s and %s, which start from two \
                 topos (%s and %s): a transformation goes between two functors with the same \
                 ends"
                nt.nt_name nt.nt_source_morph nt.nt_target_morph
                src.mp_source tgt.mp_source)
            else if src.mp_target <> tgt.mp_target then
              err nt.nt_loc (Printf.sprintf
                "nat transform %s goes between the functors %s and %s, which arrive in two \
                 topos (%s and %s): a transformation goes between two functors with the same \
                 ends"
                nt.nt_name nt.nt_source_morph nt.nt_target_morph
                src.mp_target tgt.mp_target)
            else ok ()
      in
      let rec check_components = function
        | [] -> ok ()
        | (obj, tgt) :: rest ->
            (match Tyenv.lookup_fun env tgt with
             | Some _ -> check_components rest
             | None ->
                 match Tyenv.lookup_reduction env tgt with
                 | Some rd ->
                     let has_clause = List.exists (function
                       | RcOn (cname, _, _, _) -> cname = obj
                       | RcLet _ -> false
                     ) rd.rd_clauses in
                     if has_clause then check_components rest
                     else err nt.nt_loc (Printf.sprintf
                       "nat_transform %s declares 'for each %s by %s' but \
                        reduction %s has no clause 'on %s'. The 'by' \
                        target must be a fun or a reduction with a \
                        matching clause."
                       nt.nt_name obj tgt tgt obj)
                 | None ->
                     err nt.nt_loc (Printf.sprintf
                       "nat_transform %s declares 'for each %s by %s' but \
                        %s is neither a function nor a reduction. The \
                        'by' target must be a fun or a reduction with a \
                        matching clause."
                       nt.nt_name obj tgt tgt))
      in
      let* () = check_components nt.nt_via_bindings in
      (* Structural check of naturality. Honest upfront: this is NOT the
       * verification of the equation eta_Y . F(f) = G(f) . eta_X (which would
       * require term equality with metaprogramming). It checks instead the
       * necessary structural precondition:
       *
       *   For every `N` declared in the `on_morphism` of both F and G,
       *   there is a component eta for (at least one of) the objects
       *   involved.
       *
       * If F and G declare the same morphism N without eta having a component
       * for it, the naturality square cannot even be expressed, let alone
       * commute. This check catches that case. *)
      (match List.assoc_opt nt.nt_source_morph env.morph_decls,
             List.assoc_opt nt.nt_target_morph env.morph_decls with
       | Some src, Some tgt ->
           let src_morphisms = List.map fst src.mp_on_morphism_map in
           let tgt_morphisms = List.map fst tgt.mp_on_morphism_map in
           let common = List.filter (fun n -> List.mem n tgt_morphisms) src_morphisms in
           let nt_objs = List.map fst nt.nt_via_bindings in
           let missing = List.filter (fun n -> not (List.mem n nt_objs)) common in
           (match missing with
            | [] -> ok ()
            | n :: _ ->
                err nt.nt_loc (Printf.sprintf
                  "nat_transform %s: morphs %s and %s both declare \
                   'on_morphism %s' but η has no component for %s. \
                   Structural naturality requires a component η_%s — \
                   add 'for each %s by <handler>' to the nat_transform. \
                   (NB: this is a structural precondition; the full \
                   naturality equation η_Y o F(f) = G(f) o η_X is not \
                   checked statically.)"
                  nt.nt_name nt.nt_source_morph nt.nt_target_morph
                  n n n n))
       | _ -> ok ())

and check_place_decl (env : Tyenv.env) (ctx : Reduce.ctx) (pd : place_decl) : unit tc_result =
  let* () = check_field_order pd in
  let* () = check_algebra_models env ctx pd in
  (* Check that the world is declared. There is no Constant world:
     a fused or prelude place is NOT exempt — it lives in its
     package's world (Num, Txt, Logic, Err), stamped from its space by the
     loaders. The only standing exemptions: __Builtin (Text) and the
     fieldless Entry marker (the entrypoint is not a site object). *)
  let* () =
    if pd.pd_world = "__Builtin"
       || (pd.pd_name = "Entry"
           && List.for_all (function FoField _ -> false | _ -> true)
                pd.pd_members) then ok ()
    else match Tyenv.lookup_world env pd.pd_world with
    | Some _ -> ok ()
    | None -> err pd.pd_loc
        (Printf.sprintf "place %s refers to unknown world %s" pd.pd_name pd.pd_world)
  in
  (* Sheaf coherence on a quotient world. If the place's world is Q = W / Rel,
   * every field of the place must be invariant under Rel: it must factor
   * through the relation field's projection (canon = λu. u.Rel, via Sheaf). A
   * field that reads W finer than Rel identifies makes the place fail to
   * descend to the quotient -- two W-elements the relation calls equal could
   * carry different values -- a static sheaf-coherence violation, rejected here
   * on the existing diagnostics channel (cr_errors / exit 3).
   *)
  let* () =
    match Tyenv.lookup_world env pd.pd_world with
    | Some wd ->
        (match wd.wd_quotient_of with
         | Some (base, rel_field) ->
             let fields =
               List.filter_map
                 (function FoField fd -> Some fd.fd_name | _ -> None)
                 pd.pd_members in
             (match Sheaf.quotient_violations ctx ~world:base ~rel_field ~fields with
              | [] -> ok ()
              | viol -> err pd.pd_loc (Printf.sprintf
                  "place `%s` is not a sheaf on the quotient world `%s = %s / %s`: \
                   field(s) %s are not invariant under `%s`. On a quotient world \
                   every field must be determined by the relation field `%s` \
                   (two elements the relation identifies would otherwise carry \
                   different values)."
                  pd.pd_name pd.pd_world base rel_field
                  (String.concat ", " viol) rel_field rel_field))
         | None -> ok ())
    | None -> ok ()
  in
  (* Check the monomorphism `this < B` of a place A. A is a sub-object of B
   * (A -> B) iff A has all the fields of B (structural subsumption). Reuses
   * place_is_subtype: place_is_subtype env ctx B A == true iff A has all the
   * fields of B. If A does not, the mono does not exist -> error. *)
  let* () =
    match pd.pd_subcontains with
    | None -> ok ()
    (* a PRELUDE place's mono (DomainError < Error) is validated by the
       toolchain's own gates; re-checking it here against the USER env is a
       name-capture bug — a user place named Error would shadow the prelude's
       and the subsumption would be judged against the wrong place. *)
    | Some _ when in_prelude_file pd.pd_loc -> ok ()
    | Some base ->
        (match Tyenv.lookup_place env base with
         | None ->
             err pd.pd_loc (Printf.sprintf
               "place %s subcontains %s, but %s is not declared."
               pd.pd_name base base)
         | Some _ ->
             if place_is_subtype env ctx base pd.pd_name then ok ()
             else err pd.pd_loc (Printf.sprintf
               "invalid place %s subcontains %s: %s does not have all the fields \
                of %s. A sub-object A -> B requires A to have at least the \
                structure of B (subsumption: A is usable wherever B is expected)."
               pd.pd_name base pd.pd_name base))
  in
  (* Check the error morphism `place P on_error E`. E must be a declared place
   * under Error: an error is a subobject of Error (`this < Error`). *)
  let* () =
    match pd.pd_on_error with
    | None -> ok ()
    | Some etarget ->
        (match Tyenv.lookup_place env etarget with
         | None ->
             err pd.pd_loc (Printf.sprintf
               "place %s on_error %s, but error %s is not declared."
               pd.pd_name etarget etarget)
         | Some epd ->
             if place_below env epd.pd_name "Error" then ok ()
             else err pd.pd_loc (Printf.sprintf
               "invalid place %s on_error %s: %s is not an error. The target \
                of on_error is a place under Error: place %s { this < Error … }."
               pd.pd_name etarget etarget etarget))
  in
  List.fold_left
    (fun acc fo ->
       let* () = acc in
       match fo with
       | FoField f ->
           check_type_well_formed env (resolve_tparams pd.pd_type_params f.fd_ty) f.fd_loc
       | FoOp op ->
           let* () = List.fold_left
             (fun acc p ->
                let* () = acc in
                check_type_well_formed env p.param_ty op.op_loc)
             (ok ()) op.op_params in
           (match op.op_return with
            | Some t -> check_type_well_formed env t op.op_loc
            | None -> ok ())
       | FoCell _cd ->
           (* cell declarations are recorded in the
            * environment but their detailed type-checking
            * (dimension coherence, source/target well-formedness
            * within the place's cellular structure) is delegated
            * to CATT_R_Yon kernel. At this layer we accept the
            * declaration as syntactically well-formed. *)
           ok ()
       | FoLaw (_, None) ->
           (* a law named only: its certification is the algebra's *)
           ok ()
       | FoLaw (name, Some st) ->
           (* the statement of a law: its variables range over the carrier,
              the place itself, and it is a proposition *)
           (* a statement is certified, never run: the operations of the
              place are the symbols of its theory there, not effects *)
           let* () =
             List.fold_left (fun acc (_, x, t) ->
                 let* () = acc in
                 if t = TyUser pd.pd_name then ok ()
                 else err pd.pd_loc (Printf.sprintf
                     "law %s of the algebra %s: the variable %s ranges over the carrier: \
                      write %s : %s" name pd.pd_name x x pd.pd_name))
               (ok ()) st.ls_quants in
           let env' = Tyenv.add_vars
               { env with Tyenv.current_effects = pd.pd_name :: env.Tyenv.current_effects }
               (List.map (fun (_, x, _) -> (x, TyUser pd.pd_name)) st.ls_quants) in
           (* in its statement a name of an operation of the algebra is
              that operation, before any fun of the same name *)
           let own = List.filter_map (function FoOp o -> Some o.op_name | _ -> None)
               pd.pd_members in
           let rec qualify e = match e with
             | ECall (f, args, l) ->
                 let f' = if List.mem f own then pd.pd_name ^ "__" ^ f else f in
                 ECall (f', List.map qualify args, l)
             | EBinop (o, a, b, l) -> EBinop (o, qualify a, qualify b, l)
             | EParen (a, l) -> EParen (qualify a, l)
             | ENot (a, l) -> ENot (qualify a, l)
             | EEscape (a, l) -> EEscape (qualify a, l)
             | EIfThenElse (c, a, b, l) -> EIfThenElse (qualify c, qualify a, qualify b, l)
             | e -> e in
           let saved_house = !Surface_ast.open_house in
           Surface_ast.open_house := Some pd.pd_name;
           let r = infer env' ctx (qualify st.ls_body) in
           Surface_ast.open_house := saved_house;
           let* t = r in
           if Dispatcher.type_equal env ctx t (TyPrim "boolean")
              || Dispatcher.type_equal env ctx t (TyPrim "proposition") then ok ()
           else err pd.pd_loc (Printf.sprintf
             "the statement of law %s of %s is a %s; a law states a proposition"
             name pd.pd_name (Tyenv.ty_to_string t)))
    (ok ()) pd.pd_members

(* `this < B` on an algebra: B is an algebra, and an operation declared again has
   the type it has in B, with the heir's name for the carrier. *)
and check_signature_above (env : Tyenv.env) (ctx : Reduce.ctx) (pd : place_decl) : unit tc_result =
  match pd.pd_subcontains with
  | Some b when Hashtbl.mem Surface_ast.algebra_places pd.pd_name ->
      if not (Hashtbl.mem Surface_ast.algebra_places b) then
        err pd.pd_loc (Printf.sprintf
          "algebra %s is `this < %s`, which is no algebra: a signature inherits from an algebra"
          pd.pd_name b)
      else
        let above = match Tyenv.lookup_place env b with Some apd -> apd.pd_members | None -> [] in
        let read t = match t with TyUser x when x = b -> TyUser pd.pd_name | t -> t in
        (* `this <` is a mono: following it from an algebra never comes back *)
        let rec chain seen x =
          match Tyenv.lookup_place env x with
          | Some xpd ->
              (match xpd.pd_subcontains with
               | Some y when Hashtbl.mem Surface_ast.algebra_places y ->
                   if y = pd.pd_name then Some (List.rev (y :: seen))
                   else if List.mem y seen then None
                   else chain (y :: seen) y
               | _ -> None)
          | None -> None in
        (match chain [pd.pd_name] pd.pd_name with
        | Some loop ->
            err pd.pd_loc (Printf.sprintf
              "algebra %s is `this <` itself through %s: the models of an heir are a subobject of the models above it, and a chain of signatures does not come back"
              pd.pd_name (String.concat " < " loop))
        | None when Hashtbl.mem Surface_ast.algebra_written pd.pd_name ->
            (* below an algebra a place is one already: `is algebra` names a root *)
            err pd.pd_loc (Printf.sprintf
              "place %s is already an algebra by `this < %s`: `is algebra` is written only at a root, a signature below no algebra; write `place %s%s { this < %s ... }`"
              pd.pd_name b pd.pd_name
              (match Hashtbl.find_opt Surface_ast.carrier_headers pd.pd_name with
               | Some (c, true, _) -> " carried by " ^ c ^ " is given"
               | Some (c, false, _) -> " carried by " ^ c
               | None -> "")
              b)
        | None ->
        List.fold_left (fun acc m ->
          let* () = acc in
          match m with
          | FoLaw (law, _)
            when List.exists (function FoLaw (x, _) -> x = law | _ -> false) above
                 && not (Hashtbl.mem Surface_ast.law_origin (pd.pd_name, law)) ->
              err pd.pd_loc (Printf.sprintf
                "law %s of %s is a law of %s, which %s inherits: an heir adds laws and does not state again one of the signature above it; give the new law its own name"
                law pd.pd_name b pd.pd_name)
          | FoOp o ->
              (match List.find_map (function
                   | FoOp u when u.op_name = o.op_name -> Some u | _ -> None) above with
               | None -> ok ()
               | Some u ->
                   let same =
                     List.length u.op_params = List.length o.op_params
                     && List.for_all2 (fun (p : param) (q : param) ->
                         Dispatcher.type_equal env ctx (read p.param_ty) q.param_ty)
                       u.op_params o.op_params
                     && (match u.op_return, o.op_return with
                         | Some a, Some c -> Dispatcher.type_equal env ctx (read a) c
                         | None, None -> true
                         | _ -> false) in
                   if same then ok ()
                   else err pd.pd_loc (Printf.sprintf
                     "operation %s of %s does not have the type it has in %s"
                     o.op_name pd.pd_name b))
          | _ -> ok ()) (ok ()) pd.pd_members)
  | _ -> ok ()

(* The type of a field names only the fields written before it: a telescope
   is read from the left. *)
and check_field_order (pd : place_decl) : unit tc_result =
  let fields = place_fields pd in
  let rec go = function
    | [] -> ok ()
    | (f : field_decl) :: rest ->
        let later = List.map (fun (g : field_decl) -> g.fd_name) (f :: rest) in
        (match List.find_opt (fun n -> List.mem n later) (names_in_ty f.fd_ty) with
         | Some n ->
             err f.fd_loc (Printf.sprintf
               "place %s: the type of field %s names %s: the type of a field names only the fields before it"
               pd.pd_name f.fd_name
               (if n = f.fd_name then "the field itself" else "field " ^ n ^ ", written after it"))
         | None -> go rest) in
  go fields

(* A place that uses an algebra is a model of it: the algebra is the theory
   (its operations and its laws, over its own name as the carrier), the place
   gives the interpretation. Each operation of the algebra is a fun of the
   place of the same name, with the algebra's name read as the place: the
   model provides it, the algebra never does, since an algebra has no carrier
   of its own to compute on. A name that is no algebra, written `is algebra` or
   `this <` one, is unknown. *)
and check_algebra_models (env : Tyenv.env) (ctx : Reduce.ctx) (pd : place_decl) : unit tc_result =
  let* () = match Hashtbl.find_opt Surface_ast.carrier_headers pd.pd_name with
    | Some (c, true, _) when not (Hashtbl.mem Surface_ast.algebra_places pd.pd_name) ->
        err pd.pd_loc (Printf.sprintf
          "place %s: `carried by %s is given` declares the axioms of an algebra on its carrier, and %s is no algebra: an instance is `this <` an algebra (`place %s carried by %s is given { this < A ... }`), a place that is no algebra writes `place %s carried by %s`"
          pd.pd_name c pd.pd_name pd.pd_name c pd.pd_name c)
    | _ -> ok () in
  let* () = check_signature_above env ctx pd in
  let algebras = match Hashtbl.find_opt Surface_ast.place_algebras pd.pd_name with
    | Some l -> l | None -> [] in
  let subst a t = match t with TyUser x when x = a -> TyUser pd.pd_name | t -> t in
  List.fold_left (fun acc a ->
    let* () = acc in
    match Tyenv.lookup_place env a with
    | Some apd when Hashtbl.mem Surface_ast.algebra_places a ->
        List.fold_left (fun acc m ->
          let* () = acc in
          match m with
          | FoOp o ->
              let want_params = List.map (fun p -> subst a p.param_ty) o.op_params in
              let want_ret = match o.op_return with Some r -> subst a r | None -> TyUser pd.pd_name in
              let shown = Printf.sprintf "fun %s(%s): %s" o.op_name
                  (String.concat ", " (List.map (fun p ->
                     p.param_name ^ ": " ^ Tyenv.ty_to_string (subst a p.param_ty)) o.op_params))
                  (Tyenv.ty_to_string want_ret) in
              (match Tyenv.lookup_fun env (pd.pd_name ^ "__" ^ Surface_ast.model_fun pd.pd_name a o.op_name) with
               | None ->
                   let hidden =
                     Hashtbl.mem Surface_ast.internal_carrier_sites
                       (apd.pd_loc.file, apd.pd_loc.start_line, apd.pd_loc.start_col)
                     && Hashtbl.mem Surface_ast.carrier_models a in
                   err pd.pd_loc (Printf.sprintf
                   "place %s uses algebra %s but does not give its operation %s: a model gives each operation of the algebra as its own fun, %s%s"
                   pd.pd_name a o.op_name shown
                   (if hidden then Printf.sprintf " (%s is internal: outside its house its carrier is opaque, and no model takes the operations from it)" a
                    else ""))
               | Some fs ->
                   let same_params =
                     List.length fs.fs_params = List.length want_params
                     && List.for_all2 (fun (_, t) w -> Dispatcher.type_equal env ctx t w)
                          fs.fs_params want_params in
                   if same_params && Dispatcher.type_equal env ctx fs.fs_return want_ret then ok ()
                   else err pd.pd_loc (Printf.sprintf
                     "place %s uses algebra %s: its fun %s does not have the operation's type, %s"
                     pd.pd_name a o.op_name shown))
          | _ -> ok ()) (ok ()) apd.pd_members
    | _ -> err pd.pd_loc (Printf.sprintf
        "place %s uses algebra %s, which is no algebra: an algebra is a place written `is algebra` or `this <` an algebra"
        pd.pd_name a)) (ok ()) algebras

and check_type_well_formed (env : Tyenv.env) (t : ty) (loc : location) : unit tc_result =
  match slot_misfit env t with
  | Some why -> err loc why
  | None ->
  (* Primitive types of Yon. `boolean` and `proposition` are two types:
   * `proposition` is the subobject classifier Omega (three values: present,
   * absent, unknown), `boolean` its two decided values; Boolean enters
   * proposition by the characteristic mono, and nothing leaves proposition
   * toward Boolean (decide lands in the three arms of Decision). *)
  let primitives = ["text"; "number"; "boolean"; "proposition";
                    "money"; "person";
                    "address"; "tensor"; "cryptographic"; "unit";
                    "duration"; "fun"; "world"; "sum"; "unknown"] in
  let cubical_builtin = ["Path"; "Identity"; "Eq"; "Equiv"; "Glue";
                         "U"; "S1"; "S2"; "Suspension";
                         "Quotient"; "PropTrunc"; "SetTrunc";
                         "Pushout"] in
  (* Parameterizable runtime user-types. Lets one write
   * `fun f(R: Space): ...` and `fun g(m: Map): ...` without having to register
   * them with `place`. *)
  let runtime_builtin = ["Map"; "HashSet"; "HashMap"; "HSH";
                         "List"; "Stream"; "Wire"; "XSet"; "XRelSet"; "XRelMap"; "XSimplex"; "XTower"; "MerkleTree";
                         "VoyagerList"; "Text"; "Buffer"] in
  match t with
  | TyPrim n | TyPrimIn (n, _) ->
      if List.mem n primitives then ok ()
      else err loc (Printf.sprintf "unknown primitive type: %s" n)
  | TyUser n ->
      if List.mem n primitives then ok ()
      else if List.mem n cubical_builtin then ok ()
      else if n = "Space" && Tyenv.lookup_place env n = None then
        err loc "`Space` is not a type: a Space is a package. A cell has the type of its \
                 content, and it is `mut c := e`"
      else if List.mem n runtime_builtin then ok ()
      else if Tyenv.lookup_place env n <> None then ok ()
      else if Tyenv.lookup_world env n <> None then ok ()
      else if Tyenv.lookup_named_sum env n <> None then ok ()  (* inductive Tree = ... *)
      else err loc (Printf.sprintf "unknown user type: %s" n)
  | TyApp (n, args) ->
      (* A type application `Box<number>`: the head must be a known type and each
         argument must be well-formed. Arity against the declared parameters is
         not checked here (the head's type-param count is not threaded here). *)
      let* () = check_type_well_formed env (TyUser n) loc in
      let* () = check_term_args env Reduce.empty_ctx loc t in
      (* an argument that stands for a term is not a type: check_term_args reads it *)
      let is_term i =
        match Hashtbl.find_opt Surface_ast.place_term_params n with
        | Some (ps, terms) ->
            (match List.nth_opt ps i with
             | Some p -> List.mem_assoc p terms
             | None -> false)
        | None -> false in
      List.fold_left
        (fun acc (i, a) ->
           let* () = acc in
           if is_term i then ok () else check_type_well_formed env a loc)
        (ok ()) (List.mapi (fun i a -> (i, a)) args)
  | TyVar _ ->
      (* Type variables are always well-formed in the context of their
       * binder (function signature with <T1, T2>). *)
      ok ()
  | TyMetaVar _ ->
      (* HM meta-variables are well-formed by construction (they come from
       * Ty_subst's fresh_metavar). *)
      ok ()
  | TyUniverse n ->
      (* Type_n is well-formed for any non-negative level n. *)
      if n < 0 then
        err loc (Printf.sprintf "negative universe level: Type_%d" n)
      else ok ()
  | TyPi (x, a, b) | TySigma (x, a, b) ->
      (* the body is read under the binder: a comprehension says what holds of the point it
         binds, and without that point its own words cannot be read *)
      let* () = check_type_well_formed env a loc in
      check_type_well_formed (Tyenv.add_var env x a) b loc
  | TyId (a, TyTermExpr x, TyTermExpr y) ->
      (* The carrier is a type, and the right end is a point of it. A carrier that is still an
         unknown was read where the point it speaks of was not in scope - the comprehension
         binds it - so it is read again here, under the binder, off the left end: the two ends
         of a path are points of one type, and nothing else makes it a path. *)
      let* () = check_type_well_formed env a loc in
      Ty_subst.without_new_unknowns (fun () ->
      let carrier =
        if rigid_ty env a then Some a
        else match infer env Reduce.empty_ctx x with
          | Ok c when rigid_ty env c -> Some c
          | _ -> None in
      (match carrier with
       | None -> ok ()
       | Some c ->
           (match infer env Reduce.empty_ctx y with
            | Error _ -> ok ()
            | Ok t ->
                let t = admit_int_literal env Reduce.empty_ctx y t c in
                if (not (rigid_ty env t))
                   || flows_into env Reduce.empty_ctx ~sub:t ~super:c then ok ()
                else err (Surface_ast.location_of_expr y) (Printf.sprintf
                  "the two ends of a path are points of one type: this path is written at %s, \
                   and its right end is a point of %s"
                  (Tyenv.ty_to_string c) (Tyenv.ty_to_string t)))))
  | TyPathP ((_, a), _, _) -> check_type_well_formed env a loc
  | TyChannel inner ->
      check_type_well_formed env inner loc
  | TyMap (k, v) ->
      let* () = check_type_well_formed env k loc in
      check_type_well_formed env v loc
  | TySum vs | TySumIn (vs, _) ->
      List.fold_left
        (fun acc v ->
           let* () = acc in
           List.fold_left
             (fun acc' arg ->
                let* () = acc' in
                check_type_well_formed env arg loc)
             (ok ()) v.v_args)
        (ok ()) vs
  | TyHeytInt n ->
      (* heyt_int<N> requires 1 <= N <= 64. *)
      if n < 1 || n > 64 then
        err loc (Printf.sprintf
          "heyt_int<N> requires 1 <= N <= 64; found N=%d" n)
      else ok ()
  | TyArrow (a, b) ->
      (* TyArrow is well-formed if both of its types are well-formed. *)
      let* () = check_type_well_formed env a loc in
      check_type_well_formed env b loc
  | TyMoveHandle (p1, p2) ->
      (* TyMoveHandle is well-formed if the named places (when present) are
       * declared. None is a wildcard. Note: Yon syntax uses place names for a
       * move's from/to (mv_from/mv_to in surface_ast). *)
      let check_p po =
        match po with
        | None -> ok ()
        | Some n ->
            if Tyenv.lookup_place env n <> None then ok ()
            else err loc (Printf.sprintf "unknown place '%s' in move handle" n)
      in
      let* () = check_p p1 in
      check_p p2
  | TyReductionHandle p ->
      (* TyReductionHandle is well-formed if the named place is declared.
       * None is a wildcard. *)
      (match p with
       | None -> ok ()
       | Some n ->
           if Tyenv.lookup_place env n <> None then ok ()
           else err loc (Printf.sprintf "unknown place '%s' in reduction handle" n))
  | TyMorphHandle (_s1, _s2) ->
      (* TyMorphHandle is opaque. Topos names are not uniformly registered as
       * places or worlds, so we accept any identifier syntactically; the
       * semantic check happens in the inlining pattern at the call site. *)
      ok ()
  | TyWire _ ->
      (* Wire handle: opaque runtime handle, well-formed by construction. *)
      ok ()
  | TySubscription (_, inner) ->
      (* A subscription carries a stream element type; check that. *)
      check_type_well_formed env inner loc
  | TyEl c ->
      (* El(c) is well-formed iff the code c inhabits a universe. When c is an
         application `f(args)`, f must be a type FAMILY (return type a universe
         Type_n) — El decodes a type code, not a value. Catching a call to a
         value-returning function here gives a surface error with a location; the
         Core well-formedness gate (Core_wf) is the downstream backstop. We reject
         only the unambiguous case (f returns a PRIMITIVE value type) and defer
         everything else (generic/place/bare code) to the decode fallback + the
         Core gate, so a valid family like `El(Fam x)` is never false-rejected. *)
      let e = (match c with TyTermExpr e -> e) in
      let head_return =
        match e with
        | ECall (f, _, _) | EApp (EVar (f, _), _, _) ->
            (match Tyenv.lookup_fun env f with
             | Some s -> Some s.Tyenv.fs_return
             | None -> None)
        | _ -> None
      in
      (* A function used as a code family MUST return a universe. If the head of the
         code is a call to a function returning a PRIMITIVE value type (number, text,
         boolean, ...), the code is a value, not a type code: reject with a surface
         location. Universe / generic / place returns are left to the decode
         fallback and the Core gate, so a real family `El(Fam x)` is never rejected. *)
      let returns_value_prim =
        match head_return with
        | Some (TyPrim n | TyPrimIn (n, _) | TyUser n) -> List.mem n primitives
        | _ -> false
      in
      if returns_value_prim then
        err loc (Printf.sprintf
          "El(%s): the code computes a value of type %s, not a type code — El \
           decodes a universe code (a function returning Type_n), not a value"
          (ty_term_to_name e)
          (match head_return with Some rt -> Tyenv.ty_to_string rt | None -> "?"))
      else
        (match Catt_r_yon.el_decode (Catt_r_yon.TmVar (ty_term_to_name e)) with
         | Some _ -> ok ()
         | None ->
             err loc (Printf.sprintf
               "El(%s): code does not decode to a carrier (only 0/1-cells supported)"
               (ty_term_to_name e)))

(* TWIN CHECKERS, one reason (write it or they diverge — they already did
   once, eating the on-error clause): check_fun_decl is FAIL-FAST, used for
   synthetic/nested arrows (geomorph pull/push, morph on_object, place-hosted
   validation); check_fun_decl_accum ACCUMULATES errors, used by
   check_program's main loop so the user sees every problem at once. Any
   semantic rule (expected_ret, coproduct, effects) MUST land in BOTH — or
   better, be factored into a shared helper like error_sum_of. *)
(* ─── `axiom fun`: the statement is a type, and nothing is wired ────────
   An axiom has no body to check and no primitive to find: what is checked is
   that its statement is a type at all, under its parameters. Where it may
   stand is E2027, read off the program before this point. *)
and check_axiom_fun (env : Tyenv.env) (ctx : Reduce.ctx)
    (fn : fun_decl) : unit tc_result =
  let rebind_ty = Ty_subst.rigid_type_params fn.fn_type_params in
  let env' = Tyenv.add_vars env
      (List.map (fun p -> (p.param_name, rebind_ty p.param_ty)) fn.fn_params) in
  match fn.fn_return with
  | None ->
      err fn.fn_loc (Printf.sprintf
        "axiom fun %s states nothing: its statement is its return type" fn.fn_name)
  | Some ret -> ignore ctx; check_type_well_formed env' (rebind_ty ret) fn.fn_loc

(* ─── `is given`: the check that makes the declaration a fact ───────────
   The body is axiomatic, so there is nothing to type-check inside — and
   everything to check outside: the wired implementation must really
   exist, and the declared signature must be the wired one. Without this,
   `is given` would be a mute promise: a word the compiler does not check
   says nothing.

   The wired name is the one qualified by the house (Text__length): the
   house gives the name, and the name is the registry's key. *)
and check_given_fun (env : Tyenv.env) (ctx : Reduce.ctx)
    (fn : fun_decl) : unit tc_result =
  (* the check runs after qualify_homes, so the name may already be
     qualified: idempotence lives in the prefix, as in the naming walk
     (never qualify twice -> Text__Text__length). *)
  let qname = match fn.fn_home with
    | Some h ->
        let pfx = h ^ "__" in
        let lp = String.length pfx in
        if String.length fn.fn_name >= lp
           && String.sub fn.fn_name 0 lp = pfx
        then fn.fn_name else pfx ^ fn.fn_name
    | None -> fn.fn_name in
  Hashtbl.replace Surface_ast.given_decls qname
    (fn.fn_loc.file, fn.fn_loc.start_line, fn.fn_loc.start_col);
  match Stdlib_runtime.lookup_stdlib_signature qname with
  | None ->
      err fn.fn_loc (Printf.sprintf
        "fun %s is given, but no implementation is wired under `%s`. \
         `is given` declares the face of a body the compiler realizes: \
         if nothing realizes it, the declaration is a mute promise — \
         write the body in Yon, or wire the primitive first."
        fn.fn_name qname)
  | Some (wired_params, wired_ret) ->
      (* a generic face declares its parameters as rigid variables *)
      let rigid = Ty_subst.rigid_type_params fn.fn_type_params in
      let fn = { fn with fn_return = Option.map rigid fn.fn_return } in
      let declared = List.map (fun (p : param) -> rigid p.param_ty) fn.fn_params in
      if List.length declared <> List.length wired_params then
        err fn.fn_loc (Printf.sprintf
          "fun %s is given: declared %d parameter(s), the wired `%s` takes %d"
          fn.fn_name (List.length declared) qname (List.length wired_params))
      else
        let mismatch =
          List.find_opt (fun (d, w) ->
            not (Dispatcher.type_equal env ctx d w))
            (List.combine declared wired_params) in
        (match mismatch with
         | Some (d, w) ->
             err fn.fn_loc (Printf.sprintf
               "fun %s is given: parameter declared %s, the wired `%s` \
                takes %s — the declared face must be the wired truth"
               fn.fn_name (Tyenv.ty_to_string d) qname (Tyenv.ty_to_string w))
         | None ->
             (match fn.fn_return with
              | Some r when not (Dispatcher.type_equal env ctx r wired_ret) ->
                  err fn.fn_loc (Printf.sprintf
                    "fun %s is given: declared return %s, the wired `%s` \
                     returns %s"
                    fn.fn_name (Tyenv.ty_to_string r) qname
                    (Tyenv.ty_to_string wired_ret))
              | _ -> ok ()))

(* The binds of a body that the desugar cannot reach, each refused with the
   reason: the error has a way out of a statement, a block, a branch, a loop;
   it has none out of a producer or a spawn (a process of its own), out of the
   right side of && and || in a condition (read only when the left side does
   not decide), or out of a form that is no computation (a path, a proof). *)
and unreachable_binds (body : stmt list) : type_error list =
  let found = ref [] in
  let bind_at e = Hashtbl.find_opt Surface_ast.bind_sites
      (Surface_ast.span_of (location_of_expr e)) <> None in
  let rec binds_in e =
    (if bind_at e then [location_of_expr e] else [])
    @ (let (es, bodies) = Surface_ast.sub_exprs e in
       List.concat_map binds_in es
       @ List.concat_map (List.concat_map binds_in_stmt) bodies)
  and binds_in_stmt st =
    List.concat_map binds_in (Surface_ast.stmt_exprs st)
    @ List.concat_map (List.concat_map binds_in_stmt) (Surface_ast.sub_stmts st) in
  let refuse why ls =
    List.iter (fun l -> found := (l, why) :: !found) ls in
  let rec walk e =
    let conditional () =
      Hashtbl.mem Surface_ast.cond_bind_sites (Surface_ast.span_of (location_of_expr e)) in
    match e with
    | ECall _ | EApp _ | EField _ | EBinop _ | EParen _ | ENot _ | EEscape _ | EIn _ | EFst _
    | ESnd _ | EPair _ | EPathBack _ | EPathThrough _ | EHITConstr _ | ENew _ | ENewIn _
    | ELit _ | EVar _ ->
        (match e with
         | EBinop ((OpAnd | OpOr), _, b, _)
           when binds_in b <> [] && not (conditional ()) ->
             refuse "the right side of && or || holds it, and the checker gave the \
                     whole no type" (binds_in b)
         | _ -> ());
        List.iter walk (fst (Surface_ast.sub_exprs e))
    | EIfThenElse (c, a, b, _) ->
        walk c;
        if (binds_in a <> [] || binds_in b <> []) && not (conditional ()) then
          refuse "a branch of this if holds it, and the checker gave the if no type"
            (binds_in a @ binds_in b)
        else (walk a; walk b)
    | EHITElim (_, branches, x, _) ->
        walk x;
        let inside = List.concat_map (fun (_, _, b) -> binds_in b) branches in
        if inside <> [] && not (conditional ()) then
          refuse "a branch of this match holds it, and the checker gave the match no type" inside
        else List.iter (fun (_, _, b) -> walk b) branches
    | EProduce _ ->
        refuse "a producer is a process of its own: an error inside it has no way \
                out to the fun" (binds_in e)
    | ESpawn _ ->
        refuse "a spawn is a process of its own: an error inside it has no way \
                out to the fun" (binds_in e)
    | _ ->
        refuse "this form is no computation (a path, a proof, a quote): an error \
                has no place in it" (binds_in e)
  and walk_stmt st =
    match st with
    | SWhen (c, b, alts, oth, _) ->
        walk c; List.iter walk_stmt b;
        List.iter (fun (ac, ab) -> walk ac; List.iter walk_stmt ab) alts;
        Option.iter (List.iter walk_stmt) oth
    | SForces (_, c, b, _) -> walk c; List.iter walk_stmt b
    | SProduce (b, _) ->
        refuse "a producer is a process of its own: an error inside it has no way \
                out to the fun" (List.concat_map binds_in_stmt b)
    | _ ->
        List.iter walk (Surface_ast.stmt_exprs st);
        List.iter (List.iter walk_stmt) (Surface_ast.sub_stmts st) in
  List.iter walk_stmt body;
  List.rev_map (fun (l, why) ->
      { err_loc = l; err_code = Error_codes.Error_undeclared;
        err_msg = "this value is bound here, and its error has no way out: " ^ why })
    !found

(* a is b, or a reaches b by the monos its places declare (`this <`) *)
and place_below (env : Tyenv.env) (a : string) (b : string) : bool =
  let rec go seen a =
    a = b
    || (not (List.mem a seen)
        && match Tyenv.lookup_place env a with
           | Some { pd_subcontains = Some up; _ } -> go (a :: seen) up
           | _ -> false) in
  go [] a

(* `on error E: T` makes the codomain the coproduct T + E, and a return goes to
   the arm its value is in. When T and E overlap (the same place, or one a
   subobject of the other) a value of the smaller is in both arms and no arm is
   the right one: the signature is refused, before any return is read. *)
and on_error_overlap (env : Tyenv.env) (_ctx : Reduce.ctx) (fn : fun_decl) : type_error list =
  let place_of = function TyUser n | TyApp (n, _) -> Some n | _ -> None in
  let below _seen a b = place_below env a b in
  match Option.bind fn.fn_return place_of, fn.fn_on_error with
  | Some t, Some e when below [] t e || below [] e t ->
      let how =
        if t = e then "they are the same place"
        else if below [] t e then Printf.sprintf "%s is a subobject of %s" t e
        else Printf.sprintf "%s is a subobject of %s" e t in
      [ { err_loc = fn.fn_loc; err_code = Error_codes.Type_check;
          err_msg = Printf.sprintf
            "function %s: its value %s and its error %s overlap (%s), so a return \
             could go to either arm of %s + %s. The error of `on error` is a place \
             apart from the value."
            (Str.global_replace (Str.regexp_string "__") "." fn.fn_name) t e how t e } ]
  | _ -> []

and check_fun_decl (env : Tyenv.env) (ctx : Reduce.ctx) (fn : fun_decl) : unit tc_result =
  match on_error_overlap env ctx fn with
  | e :: _ -> Error e
  | [] -> with_home fn (fun () -> check_fun_decl_at_home env ctx fn)

and check_fun_decl_at_home (env : Tyenv.env) (ctx : Reduce.ctx) (fn : fun_decl)
    : unit tc_result =
  in_fun_body := true;
  Fun.protect ~finally:(fun () -> in_fun_body := false) @@ fun () ->
  if Surface_ast.is_axiom_fun fn then check_axiom_fun env ctx fn
  else if fn.fn_given then check_given_fun env ctx fn else
  (* Step 1: rebind TyUser -> TyVar wherever the parser produced TyUser
   * for an identifier that's actually a declared type parameter. This
   * gives a clean view: TyVar means "generic, unifies with anything",
   * TyUser means "concrete place/world". *)
  let rebind_ty = Ty_subst.rigid_type_params fn.fn_type_params in
  let rebound_params =
    List.map (fun p -> { p with param_ty = rebind_ty p.param_ty })
             fn.fn_params
  in
  let rebound_return = Option.map rebind_ty fn.fn_return in
  let fn = { fn with fn_params = rebound_params; fn_return = rebound_return } in
  (* Reject duplicate parameter names: the second would shadow the first
   * silenziosamente e si va in build-fail a valle. *)
  let* () =
    let rec dups seen = function
      | [] -> ok ()
      | p :: rest ->
          if List.mem p.param_name seen then
            err fn.fn_loc (Printf.sprintf
              "function %s: duplicate parameter '%s'" fn.fn_name p.param_name)
          else dups (p.param_name :: seen) rest
    in
    dups [] fn.fn_params
  in
  (* Reject an empty body with a declared return type: emit would crash
   * ("term form cannot be analyzed") non avendo un valore da inferire. *)
  let* () =
    if fn.fn_body = [] && fn.fn_return <> None then
      err fn.fn_loc (Printf.sprintf
        "function %s: empty body but a return type is declared (must return a value)"
        fn.fn_name)
    else ok ()
  in
  (* main is the program entry: its interface to the world is the effect system
   * (a `visits` clause), not value arguments, and nothing would supply them. A
   * parameterized main also desugars to a nested Lambda the backend cannot lower,
   * so reject it here with a clean diagnostic rather than a Fatal at emit. *)
  let* () =
    if fn.fn_name = "main" && fn.fn_params <> [] then
      err fn.fn_loc
        "main takes no value parameters: a program receives input from the world \
         through effects (a `visits` clause), not through arguments"
    else ok ()
  in
  (* Step 2: well-formedness checks. TyVar is always well-formed. *)
  let* () = List.fold_left
    (fun acc p ->
       let* () = acc in
       check_type_well_formed env p.param_ty fn.fn_loc)
    (ok ()) fn.fn_params
  in
  (* Check return type well-formed. *)
  let* () = match fn.fn_return with
    | Some t -> check_type_well_formed env t fn.fn_loc
    | None -> ok ()
  in
  (* Check each visited effect refers to a real place-with-effects. *)
  let* () = List.fold_left
    (fun acc eff ->
       let* () = acc in
       match Tyenv.lookup_place env eff with
       | None -> err fn.fn_loc
           (Printf.sprintf "function %s visits unknown place %s" fn.fn_name eff)
       | Some pd ->
           if place_has_effects pd then ok ()
           else err fn.fn_loc
             (Printf.sprintf "function %s visits %s but %s has no operations"
                fn.fn_name eff eff))
    (ok ()) fn.fn_visits
  in
  (* Build the body environment: params in scope, effects active. *)
  let body_env =
    fn.fn_params
    |> List.fold_left
         (fun e p -> Tyenv.add_var e p.param_name p.param_ty)
         env
    |> (fun e -> Tyenv.set_effects e fn.fn_visits)
    |> (fun e -> { e with Tyenv.bind_scope =
                            (match fn.fn_on_error with
                             | Some er -> Tyenv.BindOn (fn.fn_name, er)
                             | None -> Tyenv.BindNone fn.fn_name) })
  in
  let expected_ret = match fn.fn_return, fn.fn_on_error with
    | Some t, Some e ->
        (* the body is checked against the COPRODUCT: `return 7` inhabits the
           success arm, `return E ⟨..⟩` the failure arm — the injection
           rule below records which, per site, for desugar *)
        Some (Surface_ast.error_sum_of ~ret:t ~err:e)
    | Some t, None -> Some t
    | None, _ -> None
  in
  (* Body stmts: accumulate errors instead of stopping at first.
   * This gives the user the full picture of what's wrong, instead
   * of a one-error-at-a-time edit-fix-recompile cycle. *)
  mob_begin fn (mob_non_mobile_params env fn);
  let (final_env, body_errs) = check_stmts_accum body_env ctx fn.fn_body expected_ret in
  let tail_errs = (match expected_ret with
    | Some rt -> check_implicit_tail_return final_env ctx fn.fn_body rt
    | None -> []) @ mob_check_function final_env ctx fn.fn_body expected_ret
    @ producer_errors env fn
    @ (if fn.fn_on_error <> None then unreachable_binds fn.fn_body else []) in
  match body_errs @ tail_errs with
  | [] -> ok ()
  | e :: _ ->
      (* Return only the first; multi-error report is at program level *)
      Error e

(* Variant that returns ALL errors from a function declaration. *)
(* the ACCUMULATING twin of check_fun_decl — see the reason there; keep the
   two semantically identical or factor shared pieces. *)
and check_fun_decl_accum (env : Tyenv.env) (ctx : Reduce.ctx) (fn : fun_decl)
    : type_error list =
  match on_error_overlap env ctx fn with
  | _ :: _ as errs -> errs
  | [] ->
      (* whether a fun acts is read off its body: of a body that does not check it is not known *)
      (match with_home fn (fun () -> check_fun_decl_accum_at_home env ctx fn) with
       | [] -> nullary_decl_refusal fn
       | errs -> errs)

and check_fun_decl_accum_at_home (env : Tyenv.env) (ctx : Reduce.ctx)
    (fn : fun_decl) : type_error list =
  in_fun_body := true;
  Fun.protect ~finally:(fun () -> in_fun_body := false) @@ fun () ->
  (* `is given` and `axiom fun`: no body to accumulate, but the external check holds
     here as in the fail-fast twin (every semantic rule lives in both). *)
  if Surface_ast.is_axiom_fun fn then
    (match check_axiom_fun env ctx fn with Ok () -> [] | Error e -> [e])
  else if fn.fn_given then
    (match check_given_fun env ctx fn with Ok () -> [] | Error e -> [e])
  else
  (* Re-do the same logic but always accumulating. *)
  let rebind_ty = Ty_subst.rigid_type_params fn.fn_type_params in
  let rebound_params =
    List.map (fun p -> { p with param_ty = rebind_ty p.param_ty })
             fn.fn_params
  in
  let rebound_return = Option.map rebind_ty fn.fn_return in
  let fn = { fn with fn_params = rebound_params; fn_return = rebound_return } in
  let errs = ref [] in
  let collect r = match r with Ok () -> () | Error e -> errs := e :: !errs in
  (* Reject duplicate parameter names (come check_fun_decl). *)
  (let rec dups seen = function
     | [] -> ()
     | p :: rest ->
         if List.mem p.param_name seen then
           collect (err fn.fn_loc (Printf.sprintf
             "function %s: duplicate parameter '%s'" fn.fn_name p.param_name))
         else dups (p.param_name :: seen) rest
   in
   dups [] fn.fn_params);
  (if fn.fn_body = [] && fn.fn_return <> None then
     collect (err fn.fn_loc (Printf.sprintf
       "function %s: empty body but a return type is declared" fn.fn_name)));
  (* main is the program entry: its interface to the world is the effect system
   * (a `visits` clause), not value arguments. Reject a parameterized main with a
   * clean diagnostic rather than a Fatal at emit (nested Lambda not lowerable). *)
  (if fn.fn_name = "main" && fn.fn_params <> [] then
     collect (err fn.fn_loc
       "main takes no value parameters: a program receives input from the world \
        through effects (a `visits` clause), not through arguments"));
  List.iter
    (fun p -> collect (check_type_well_formed env p.param_ty fn.fn_loc))
    fn.fn_params;
  (match fn.fn_return with
   | Some t -> collect (check_type_well_formed env t fn.fn_loc)
   | None -> ());
  List.iter
    (fun eff ->
       match Tyenv.lookup_place env eff with
       | None ->
           errs := { err_loc = fn.fn_loc;
                     err_code = Error_codes.Type_check; err_msg = Printf.sprintf
                       "function %s visits unknown place %s" fn.fn_name eff }
                   :: !errs
       | Some pd ->
           if not (place_has_effects pd) then
             errs := { err_loc = fn.fn_loc;
                       err_code = Error_codes.Type_check; err_msg = Printf.sprintf
                         "function %s visits %s but %s has no operations"
                         fn.fn_name eff eff }
                     :: !errs)
    fn.fn_visits;
  let body_env =
    fn.fn_params
    |> List.fold_left
         (fun e p -> Tyenv.add_var e p.param_name p.param_ty)
         env
    |> (fun e -> Tyenv.set_effects e fn.fn_visits)
    |> (fun e -> { e with Tyenv.bind_scope =
                            (match fn.fn_on_error with
                             | Some er -> Tyenv.BindOn (fn.fn_name, er)
                             | None -> Tyenv.BindNone fn.fn_name) })
  in
  let expected_ret = match fn.fn_return, fn.fn_on_error with
    | Some t, Some e -> Some (Surface_ast.error_sum_of ~ret:t ~err:e)
    | r, _ -> r in
  mob_begin fn (mob_non_mobile_params env fn);
  let (final_env, body_errs) = check_stmts_accum body_env ctx fn.fn_body expected_ret in
  let tail_errs = (match expected_ret with
    | Some rt -> check_implicit_tail_return final_env ctx fn.fn_body rt
    | None -> []) @ mob_check_function final_env ctx fn.fn_body expected_ret
    @ producer_errors env fn
    @ (if fn.fn_on_error <> None then unreachable_binds fn.fn_body else []) in
  List.rev_append (body_errs @ tail_errs) (List.rev !errs)

and check_reduction_decl (env : Tyenv.env) (ctx : Reduce.ctx) (rd : reduction_decl) : unit tc_result =
  (* The target place must exist and have effects. *)
  let* target = match Tyenv.lookup_place env rd.rd_of with
    | None -> err rd.rd_loc
        (Printf.sprintf "reduction %s targets unknown place %s" rd.rd_name rd.rd_of)
    | Some p when not (place_has_effects p) ->
        err rd.rd_loc
          (Printf.sprintf "reduction %s targets place %s which has no effects"
             rd.rd_name rd.rd_of)
    | Some p -> ok p
  in
  (* Collect operations declared on the target. *)
  let target_ops = List.filter_map
    (function FoOp o -> Some o | FoField _ -> None | FoCell _ -> None | FoLaw _ -> None)
    target.pd_members in
  (* Check each clause: on op_name(params) { body } *)
  let handled = ref [] in
  let* () = List.fold_left
    (fun acc rc ->
       let* () = acc in
       match rc with
       | RcOn (op_name, params, body, loc) ->
           (match List.find_opt (fun o -> o.op_name = op_name) target_ops with
            | None -> err loc
                (Printf.sprintf "reduction %s handles operation %s which is not declared in place %s"
                   rd.rd_name op_name rd.rd_of)
            | Some op_decl ->
                handled := op_name :: !handled;
                (* Check parameter signatures match. *)
                if List.length params <> List.length op_decl.op_params then
                  err loc
                    (Printf.sprintf
                       "handler for %s.%s expects %d parameters, declared %d"
                       rd.rd_of op_name
                       (List.length op_decl.op_params)
                       (List.length params))
                else
                  let body_env =
                    params
                    |> List.fold_left
                         (fun e p -> Tyenv.add_var e p.param_name p.param_ty)
                         env
                  in
                  let ret_ty = match op_decl.op_return with
                    | Some t -> Some t
                    | None -> None
                  in
                  let* _ = check_stmts body_env ctx body ret_ty in
                  ok ())
       | RcLet (name, e, _) ->
           let* _ = infer env ctx e in
           ignore name; ok ())
    (ok ()) rd.rd_clauses
  in
  (* Coverage check: every operation in target must be handled, unless
   * we're a partial reduction (we don't track that explicitly). *)
  ignore !handled;
  ok ()

and check_move_decl (env : Tyenv.env) (ctx : Reduce.ctx) (md : move_decl) : unit tc_result =
  (* A move goes from P to Q with mappings on individual fields. We verify:
   *   1. Source and target places exist
   *   2. Each mapping refers to a real source field f_from with type T_from
   *   3. Each mapping's target field f_to exists in target place with type T_to
   *   4. The handler function m_by, if registered, has signature
   *      compatible with T_from -> T_to.
   *
   * Width subtyping (row polymorphism): if the source place has MORE
   * fields than mapped, those extra fields are simply ignored — they
   * don't need to map to anything. If the target place has MORE fields
   * than mapped, the unmapped target fields must be inferrable: a
   * "pass-through" by same name is the most permissive interpretation.
   *
   * This realizes row polymorphism on moves: a move declared on the
   * minimum required field set works on any place that's a width
   * supertype.
   *)
  let* () = List.fold_left
    (fun acc p ->
       let* () = acc in
       match Tyenv.lookup_place env p with
       | Some _ -> ok ()
       | None -> err md.mv_loc
           (Printf.sprintf "move %s refers to unknown place %s" md.mv_name p))
    (ok ()) md.mv_from
  in
  let* () = match md.mv_to with
    | Some t ->
        (match Tyenv.lookup_place env t with
         | Some _ -> ok ()
         | None -> err md.mv_loc
             (Printf.sprintf "move %s targets unknown place %s" md.mv_name t))
    | None -> ok ()
  in
  (* Check the field mappings. *)
  (match md.mv_body, md.mv_from, md.mv_to with
   | MoveMapping mappings, [src_name], Some tgt_name ->
       (* Fetch the field types. *)
       let src_pd = Tyenv.lookup_place env src_name in
       let tgt_pd = Tyenv.lookup_place env tgt_name in
       (match src_pd, tgt_pd with
        | Some src, Some tgt ->
            let field_ty_of pd name =
              let rec find = function
                | [] -> None
                | FoField f :: _ when f.fd_name = name -> Some f.fd_ty
                | _ :: rest -> find rest
              in
              find pd.pd_members
            in
            (* Check each mapping. *)
            let* () = List.fold_left
              (fun acc m ->
                 let* () = acc in
                 let open Surface_ast in
                 let src_ty = field_ty_of src m.m_from in
                 let tgt_ty = field_ty_of tgt m.m_to in
                 match src_ty, tgt_ty with
                 | None, _ ->
                     err m.m_loc (Printf.sprintf
                       "move %s: source field '%s' not found in %s"
                       md.mv_name m.m_from src_name)
                 | _, None ->
                     err m.m_loc (Printf.sprintf
                       "move %s: target field '%s' not found in %s"
                       md.mv_name m.m_to tgt_name)
                 | Some st, Some tt ->
                     (* Check handler function (if registered). *)
                     match Tyenv.lookup_fun env m.m_by with
                     | None ->
                         (* Pass-through: source field must be usable as target. *)
                         if Dispatcher.subtype env ctx ~sub:st ~super:tt then ok ()
                         else err m.m_loc (Printf.sprintf
                           "move %s: field '%s' (%s) to '%s' (%s) without handler — types incompatible"
                           md.mv_name m.m_from (Tyenv.ty_to_string st)
                           m.m_to (Tyenv.ty_to_string tt))
                     | Some fs ->
                         (* Handler should have signature ~ T_from -> T_to. *)
                         if List.length fs.fs_params <> 1 then
                           err m.m_loc (Printf.sprintf
                             "move %s: handler '%s' must take exactly 1 argument, got %d"
                             md.mv_name m.m_by (List.length fs.fs_params))
                         else
                           let (_, param_ty) = List.hd fs.fs_params in
                           let ret_ty = fs.fs_return in
                           let ok_in = Dispatcher.subtype env ctx ~sub:st ~super:param_ty in
                           let ok_out = Dispatcher.subtype env ctx ~sub:ret_ty ~super:tt in
                           if ok_in && ok_out then ok ()
                           else err m.m_loc (Printf.sprintf
                             "move %s: handler '%s' has signature %s -> %s, expected %s -> %s"
                             md.mv_name m.m_by
                             (Tyenv.ty_to_string param_ty)
                             (Tyenv.ty_to_string ret_ty)
                             (Tyenv.ty_to_string st)
                             (Tyenv.ty_to_string tt)))
              (ok ()) mappings
            in
            let* () =
              match Tyenv.lookup_world env src.pd_world with
              | Some wd ->
                  (match quotient_rel_of_world wd with
                   | Some rel ->
                       let domain = C.TyPlace src_name in
                       let canon = Sheaf.quotient_canon ~rel ~domain in
                       let sheaf_ctx =
                         { ctx with Reduce.deltas = Dispatcher.certified_deltas env }
                       in
                       List.fold_left
                         (fun acc m ->
                            let* () = acc in
                            let point = "__move_s" in
                            let field =
                              C.Lam (point, domain,
                                C.App
                                  (C.Var ("__field_" ^ m.m_from),
                                   C.Var point))
                            in
                            if Sheaf.field_factors_through sheaf_ctx
                                 ~canon ~field
                            then ok ()
                            else err m.m_loc (Printf.sprintf
                              "move %s source field '%s' reads finer than %s and does not descend through quotient world %s"
                              md.mv_name m.m_from rel wd.wd_name))
                         (ok ()) mappings
                   | None -> ok ())
              | None -> ok ()
            in
            (* Row polymorphism / width check:
             * Verify that for every target field T NOT in the mapping
             * list, either:
             *   (a) the source has a field of the same name and
             *       compatible type (pass-through), OR
             *   (b) the field can be defaulted (left to runtime).
             * We accept (a) silently and (b) with a warning placeholder.
             *)
            let mapped_targets =
              List.map (fun m -> m.Surface_ast.m_to) mappings in
            let tgt_fields = List.filter_map
              (function FoField f -> Some f | FoOp _ -> None | FoCell _ -> None | FoLaw _ -> None) tgt.pd_members in
            List.fold_left
              (fun acc f ->
                 let* () = acc in
                 if List.mem f.fd_name mapped_targets then ok ()
                 else
                   match field_ty_of src f.fd_name with
                   | Some src_ty when Dispatcher.subtype env ctx ~sub:src_ty ~super:f.fd_ty ->
                       (* Pass-through: source has matching field. *)
                       ok ()
                   | Some src_ty ->
                       err md.mv_loc (Printf.sprintf
                         "move %s: target field '%s' (%s) has source candidate of incompatible type %s — explicit mapping required"
                         md.mv_name f.fd_name (Tyenv.ty_to_string f.fd_ty)
                         (Tyenv.ty_to_string src_ty))
                   | None ->
                       (* No source counterpart and no mapping: would
                        * require a default value. Defer to runtime. *)
                       ok ())
              (ok ()) tgt_fields
        | _ -> ok ())  (* Places not found, already reported above *)
   | _ -> ok ())

and quotient_rel_of_world (wd : world_decl) : string option =
  match wd.wd_quotient_of with
  | Some (_, rel) -> Some rel
  | None -> None

(* A fun of a place over a quotient world is an operation of that site: it is defined on the
   classes, so on each parameter that is a section of a place over a quotient world it factors
   through the map to the class, as a prop and the fields of a move do.

   Where the fields of the place are all invariant, a section is its class (a record is its
   fields), and every pure fun of it factors. Elsewhere the body is read: a certified body is
   reduced and must keep no trace of the section, and a body that is not a certified term (it
   acts, or it is not proven to terminate) is not proven to factor. *)
and descent_errors (env : Tyenv.env) (ctx : Reduce.ctx) (fn : fun_decl) : type_error list =
  let over_quotient place_name =
    Option.bind (Tyenv.lookup_place env place_name) (fun pd ->
        Option.bind (Tyenv.lookup_world env pd.pd_world) (fun wd ->
            Option.map (fun (base, rel) -> (pd, wd, base, rel)) wd.wd_quotient_of)) in
  match Option.bind fn.fn_home over_quotient with
  | None -> []
  | Some _ ->
      let shown = Str.global_replace (Str.regexp_string "__") "." fn.fn_name in
      let refuse msg = Some { err_loc = fn.fn_loc; err_code = Error_codes.Type_check; err_msg = msg } in
      let deltas = Dispatcher.certified_deltas env in
      let sheaf_ctx = { ctx with Reduce.deltas } in
      let acts = Hashtbl.mem Tyenv.impure_funs fn.fn_name in
      List.filter_map (fun (q : param) ->
          match q.param_ty with
          | TyUser place_name ->
              Option.bind (over_quotient place_name) (fun (pd, wd, base, rel) ->
                  let fields = List.map (fun f -> f.fd_name) (Tyenv.place_fields pd) in
                  let unproven () = refuse (Printf.sprintf
                    "fun %s cannot be proven to factor through %s" shown rel) in
                  if acts then unproven ()
                  else if Sheaf.quotient_violations ctx ~world:base ~rel_field:rel ~fields = [] then None
                  else match List.assoc_opt fn.fn_name deltas with
                    | None -> unproven ()
                    | Some _ ->
                        let domain = C.TyPlace place_name in
                        let point = "#descent-point" in
                        let call = List.fold_left (fun f (r : param) ->
                            C.App (f, C.Var (if r.param_name = q.param_name then point
                                             else "#other-" ^ r.param_name)))
                            (C.Var fn.fn_name) fn.fn_params in
                        if Sheaf.field_factors_through sheaf_ctx
                             ~canon:(Sheaf.quotient_canon ~rel ~domain)
                             ~field:(C.Lam (point, domain, call))
                        then None
                        else refuse (Printf.sprintf
                          "fun %s reads finer than %s through its parameter %s; the funs of a place over quotient world %s must factor through %s"
                          shown rel q.param_name wd.wd_name rel))
          | _ -> None) fn.fn_params
      |> List.sort_uniq compare

(* ─── Program-level entry point ────────────────────────────────────── *)

(* Two passes:
 *   Pass 1: register all signatures (places, worlds, funs, reductions).
 *   Pass 2: check each declaration's body.
 *
 * Errors from any decl accumulate into a list returned at the end.
 *)

type check_result = {
  cr_env : Tyenv.env;
  cr_errors : type_error list;
}

(* ─── Pass 0: world parameter inference for places ────────────────── *)

(* The site of a place with arms is the common world of its arms, DERIVED
   (not declared): a union is a coproduct, and the coproduct is taken in the
   category where the addends live. A bare-constructor union (Bool = 1+1)
   resolves no arm and is a CONSTANT presheaf — no site, available in every
   topos; operationally identical to before. Arms in two different worlds
   are INCOHERENT: a coproduct across topoi does not exist (it needs a
   geometric morphism).

   arm_site_of does NOT consume payload arms (no ~union passed here), so the
   places synthesized for payload arms do not move its outcome: folding the
   payload types' worlds in would change rule (f)'s verdict on unions that are
   Constant. That is a different rule, not a refinement of this one. *)
type arm_site = Constant | Sited of string | Incoherent of string * string

let arm_site_of (lookup : string -> place_decl option)
    (pd : place_decl) : arm_site =
  List.fold_left
    (fun acc v ->
       match arm_resolves_with lookup v with
       | None -> acc                       (* bare constructor: no contribution *)
       | Some apd ->
           (match apd.pd_world with
            | "__INFER" | "" -> acc        (* arm world not resolved (yet) *)
            | w ->
                (match acc with
                 | Constant -> Sited w
                 | Sited w0 when w0 = w -> acc
                 | Sited w0 -> Incoherent (w0, w)
                 | Incoherent _ -> acc)))
    Constant pd.pd_arms


(* Yoneda-native world inference.
 *
 * A place is a functor P : C^op -> Set where C is the site (the world).
 * When a place is declared without `in W`, the world is recovered
 * structurally by looking at how the place is used in the rest of the
 * program. We don't introduce metavariables nor a unification engine;
 * we apply nominal lookup rules in priority order:
 *
 *   (a) Unique-world rule: if the program declares exactly one world,
 *       every unannotated place lives there.
 *
 *   (b) Reduction-target rule: if `reduction R of P` appears and R
 *       lives in a place whose world is W, then P lives in W.
 *
 *   (c) Move-edge rule: if `move M from P to Q` appears and Q has a
 *       known world W, P (and the move) live in W.
 *
 *   (d) Effect-signature rule: if a function `fun f(... : P, ...) visits Q`
 *       declares Q with known world W, P lives in W.
 *
 *   (e) Place-sibling rule: if another place P' annotated `in W` shares
 *       a field with the same name and compatible type as P, P lives
 *       in W (a coarse heuristic, fired last).
 *
 * If after all rules a place's world remains unresolved, OR if two
 * rules give incompatible worlds, an error is raised.
 *)
let infer_place_worlds (p : program) : (program, type_error) result =
  (* Collect declared worlds. *)
  let worlds = List.filter_map
    (function
      | TopWorld wd
        when not (Hashtbl.mem Surface_ast.prelude_world_names wd.wd_name) ->
          Some wd.wd_name
      | _ -> None) p in
  let known_place_worlds = List.filter_map
    (function
      | TopPlace pd when pd.pd_world <> "__INFER" -> Some (pd.pd_name, pd.pd_world)
      | _ -> None) p in
  (* Look up a place's world, returns Some W if known *)
  let world_of_place name =
    try Some (List.assoc name known_place_worlds) with Not_found -> None
  in
  (* For each unannotated place, derive a candidate world. *)
  let infer_for (pd : place_decl) : (string, type_error) result =
    let candidates = ref [] in
    let add_candidate origin w =
      if not (List.exists (fun (_, w') -> w' = w) !candidates) then
        candidates := (origin, w) :: !candidates
    in
    (* Rule (a): unique world *)
    (match worlds with
     | [w] -> add_candidate "unique-world" w
     | _ -> ());
    (* Rule (b): reduction target. Scan reductions for `of pd.pd_name`. *)
    List.iter (function
      | TopReduction rd when rd.rd_of = pd.pd_name ->
          (* Walk other places that *contain* operations the reduction
           * handles; their world propagates back. For now we use the
           * structural fact: if R reduces P and R's clauses mention
           * operations declared on another already-annotated place,
           * that place's world matches. *)
          List.iter (function
            | RcOn (op_name, _, _, _) ->
                List.iter (fun (n, w) ->
                  (* If any known place declares this op_name as one of
                   * its operations, propagate w. *)
                  match world_of_place n with
                  | Some _ when n = pd.pd_name -> ()  (* trivial *)
                  | _ ->
                    List.iter (function
                      | TopPlace pd' when pd'.pd_world = w ->
                          List.iter (function
                            | FoOp os when os.op_name = op_name ->
                                add_candidate ("reduction-handles-op:" ^ n) w
                            | _ -> ()) pd'.pd_members
                      | _ -> ()) p)
                  known_place_worlds
            | _ -> ()) rd.rd_clauses
      | _ -> ()) p;
    (* Rule (c): move edges. If move M from pd.pd_name to Q (or vice-versa)
     * and Q's world is known, propagate. *)
    List.iter (function
      | TopMove md ->
          let mentioned = md.mv_from @ (match md.mv_to with Some t -> [t] | None -> []) in
          if List.mem pd.pd_name mentioned then
            List.iter (fun other ->
              if other <> pd.pd_name then
                match world_of_place other with
                | Some w -> add_candidate ("move-with:" ^ other) w
                | None -> ()) mentioned
      | _ -> ()) p;
    (* Rule (d): effect signature. If fun f(... : pd.pd_name ...) visits Q,
     * and Q has known world, propagate. *)
    List.iter (function
      | TopFun fn ->
          let mentions_pd =
            List.exists (fun p_ ->
              match p_.param_ty with
              | TyUser n when n = pd.pd_name -> true
              | _ -> false) fn.fn_params
            || (match fn.fn_return with
                | Some (TyUser n) when n = pd.pd_name -> true
                | _ -> false)
          in
          if mentions_pd then
            List.iter (fun visited ->
              match world_of_place visited with
              | Some w -> add_candidate ("visits:" ^ visited) w
              | None -> ()) fn.fn_visits
      | _ -> ()) p;
    (* Rule (e): sibling place — same field name + type. *)
    let pd_fields = List.filter_map
      (function FoField f -> Some f | _ -> None) pd.pd_members in
    if pd_fields <> [] then
      List.iter (function
        | TopPlace pd' when pd'.pd_world <> "__INFER"
                        && pd'.pd_name <> pd.pd_name ->
            let pd'_fields = List.filter_map
              (function FoField f -> Some f | _ -> None) pd'.pd_members in
            if List.exists
                 (fun f -> List.exists (fun f' ->
                              f.fd_name = f'.fd_name
                              && Tyenv.simple_ty_compatible f.fd_ty f'.fd_ty)
                            pd'_fields)
                 pd_fields
            then add_candidate ("sibling:" ^ pd'.pd_name) pd'.pd_world
        | _ -> ()) p;
    (* Coherence: all candidates must agree. *)
    let unique = List.sort_uniq compare (List.map snd !candidates) in
    match unique with
    | [] ->
        Error { err_loc = pd.pd_loc;
                err_code = Error_codes.Type_check; err_msg = Printf.sprintf
                  "cannot infer world for place %s: no contextual rule applies"
                  pd.pd_name }
    | [w] -> Ok w
    | ws ->
        Error { err_loc = pd.pd_loc;
                err_code = Error_codes.Type_check; err_msg = Printf.sprintf
                  "place %s has conflicting world candidates: %s"
                  pd.pd_name (String.concat ", " ws) }
  in
  (* Rewrite each TopPlace with __INFER — ONE inferrer, two phases, the
     outcome DERIVED from the arrow list (rule (f)).
     Phase 1: the armless places, by contextual inference (as always).
     Phase 2: the places WITH arms — their site is the common world of the
     arms that resolve (the coproduct is taken in the category where the
     addends live): Sited stamps that world; Constant (no arm resolves —
     Bool = 1+1, a constant presheaf) leaves the place EXACTLY as it was;
     Incoherent (arms in two worlds) is an error — a coproduct across topoi
     needs a geometric morphism. Phase 2 runs to a fixpoint so a union of
     sited unions resolves regardless of declaration order. *)
  let phase1 = List.fold_left
    (fun acc td ->
       match acc with
       | Error _ -> acc
       | Ok decls ->
           match td with
           | TopPlace pd when pd.pd_world = "__INFER" && pd.pd_arms = []
                           && not (pd.pd_name = "Entry"
                                   && List.for_all
                                        (function FoField _ -> false | _ -> true)
                                        pd.pd_members) ->
               (* the ENTRY CONTAINER is not a site object (the project mode
                  already strips it): a fieldless Entry hosting only hoisted
                  arrows has no world to infer, in single-file mode too. *)
               (* No place skips the inference: the prelude places arrive
                  STAMPED from their space (never __INFER), and a user's
                  fused place infers or errors like any other. An exemption
                  would be a way around the check. *)
               (match infer_for pd with
                | Ok w ->
                    Ok (TopPlace { pd with pd_world = w } :: decls)
                | Error e -> Error e)
           | other -> Ok (other :: decls))
    (Ok []) p
  in
  match phase1 with
  | Error e -> Error e
  | Ok rev_decls ->
      let rec phase2 decls =
        let lookup n =
          List.find_map
            (function TopPlace q when q.pd_name = n -> Some q | _ -> None)
            decls in
        let changed = ref false in
        let step = List.fold_left
          (fun acc td ->
             match acc with
             | Error _ -> acc
             | Ok out ->
                 match td with
                 | TopPlace pd when pd.pd_world = "__INFER"
                                 && pd.pd_arms <> [] ->
                     (match arm_site_of lookup pd with
                      | Sited w ->
                          changed := true;
                          Ok (TopPlace { pd with pd_world = w } :: out)
                      | Constant -> Ok (td :: out)
                      | Incoherent (w1, w2) ->
                          Error { err_loc = pd.pd_loc;
                                  err_code = Error_codes.Type_check; err_msg = Printf.sprintf
                                    "place %s: a union of places from \
                                     different worlds (%s, %s) needs a \
                                     geometric morphism, not a coproduct"
                                    pd.pd_name w1 w2 })
                 | other -> Ok (other :: out))
          (Ok []) decls
        in
        match step with
        | Error e -> Error e
        | Ok rev_out ->
            let out = List.rev rev_out in
            if !changed then phase2 out else Ok out
      in
      (* No Constant UNDER A MANIFEST: `Constant` is only the fixpoint's
         in-flight state.
         In a manifested compilation a union still __INFER after the fixpoint
         goes through the SAME contextual rules as an armless place — the
         unique world sites it, nothing applying is an error: a project
         declares its worlds. A BARE file (Yon0, the selfhost substrate)
         carries no world machinery at all and keeps the historic verdict. *)
      (match phase2 (List.rev rev_decls) with
       | Error e -> Error e
       | Ok decls when not !Surface_ast.user_manifest_present -> Ok decls
       | Ok decls ->
           List.fold_left
             (fun acc td ->
                match acc with
                | Error _ -> acc
                | Ok out ->
                    match td with
                    | TopPlace pd when pd.pd_world = "__INFER"
                                    && pd.pd_arms <> [] ->
                        (match infer_for pd with
                         | Ok w ->
                             Ok (TopPlace { pd with pd_world = w } :: out)
                         | Error e -> Error e)
                    | other -> Ok (other :: out))
             (Ok []) decls
           |> Result.map List.rev)

(* ─── Pass 1.5: effect inference (transitive closure of `visits`) ────── *)

(* Yoneda-coherent effect inference.
 *
 * If a function f calls g, and g visits W, then f must transitively
 * visit W too: at runtime, when f is called, the handler stack must
 * already contain a reduction for W (so that g's operations can be
 * dispatched). Declaring this explicitly is annoying; we compute the
 * fixpoint and silently extend each function's `fs_visits`.
 *
 * This is closure under the dependency relation on the call graph.
 * Non-monotonic refinement (e.g., with's that handle effects locally
 * and "discharge" them) is NOT modeled here — `with R { ... }`
 * activates an in-scope reduction but doesn't remove the effect from
 * f's surface signature. Future work: subtract handled effects when
 * the with's reduction targets a place in the inferred set. *)
let collect_calls_in_stmts (stmts : stmt list) : string list =
  let calls = ref [] in
  let rec walk_expr e =
    match e with
    | ECall (name, args, _) ->
        if not (List.mem name !calls) then calls := name :: !calls;
        List.iter walk_expr args
    | EBinop (_, a, b, _) -> walk_expr a; walk_expr b
    | EField (a, _, _) -> walk_expr a
    | EParen (e, _) -> walk_expr e
    | ENew (_, fas, _) -> List.iter (fun fa -> walk_expr fa.fa_value) fas
    | ENewIn (_, _, fas, _) -> List.iter (fun fa -> walk_expr fa.fa_value) fas
    | EAll (_, _, _) -> ()
    | EIn (e, _, _) -> walk_expr e
    | EPair (a, b, _) | EPathThrough (a, b, _) -> walk_expr a; walk_expr b
    | EFst (e, _) | ESnd (e, _) | ERefl (e, _) | EPathBack (e, _) -> walk_expr e
    | EJ (a, b, c, _) -> walk_expr a; walk_expr b; walk_expr c
    | EWireTo (_, _) -> ()
    | ENot (e, _) -> walk_expr e
    | EEscape (e, _) -> walk_expr e
    | EIfThenElse (c, a, b, _) -> walk_expr c; walk_expr a; walk_expr b
    | ELam (_, body, _) -> walk_expr body
    | EReductionLam (_, body, _, _) -> walk_expr body
    | EComposeWith (h1, h2, _) -> walk_expr h1; walk_expr h2
    | EProduce (body, _) -> List.iter walk_stmt body
    | ESpawn (count, body, _) ->
        (match count with Some e -> walk_expr e | None -> ());
        List.iter walk_stmt body
    | EApp (f, args, _) -> walk_expr f; List.iter walk_expr args
    | EHITElim (c, branches, x, _) ->
        walk_expr c;
        List.iter (fun (_, _, e) -> walk_expr e) branches;
        walk_expr x
    | EPathApp (p, _, _) -> walk_expr p
    | EPathAbs (_, e, _) -> walk_expr e
    | EHITConstr (_, args, _) -> List.iter walk_expr args
    | ELit _ | EVar _ -> ()
  and walk_stmt s =
    match s with
    | SLet (_, e, _) | SReturn (e, _) -> walk_expr e
    | SAssignHolds (_, e, _) | SAssignBecomes (_, e, _) -> walk_expr e
    | SCall (name, args, _) ->
        if not (List.mem name !calls) then calls := name :: !calls;
        List.iter walk_expr args
    | SNew (_, fas, _) -> List.iter (fun fa -> walk_expr fa.fa_value) fas
    | SNewIn (_, _, fas, _) -> List.iter (fun fa -> walk_expr fa.fa_value) fas
    | SWhen (c, body, alts, otherwise, _) ->
        walk_expr c;
        List.iter walk_stmt body;
        List.iter (fun (ac, b) -> walk_expr ac; List.iter walk_stmt b) alts;
        (match otherwise with Some os -> List.iter walk_stmt os | None -> ())
    | SForEvery (_, e, body, _) -> walk_expr e; List.iter walk_stmt body
    | SForever (body, _) -> List.iter walk_stmt body
    | SScope (body, e, _) -> List.iter walk_stmt body; walk_expr e
    | SProduce (body, _) -> List.iter walk_stmt body
    | SEmit (e, _) -> walk_expr e
    | SForces (_, c, body, _) -> walk_expr c; List.iter walk_stmt body
    | SIter (n, body, _) -> walk_expr n; List.iter walk_stmt body
    | SWhile (c, body, _) -> walk_expr c; List.iter walk_stmt body
    | SDrop _ -> ()
  in
  List.iter walk_stmt stmts;
  !calls

(* ─── Heap code allocates nothing ──────────────────────────────────── *)

(* A heap is the handler of allocation: the values of the language are put
 * in it. Its own code therefore puts no value anywhere; it reads and writes
 * the words of its region and computes with numbers.
 *
 * Heap code is the code of the houses that own a primitive writing the raw
 * memory of a region (Stdlib_runtime.raw_memory_writers): a house is heap
 * code because of what it holds, not because of its name.
 *
 * A fun allocates when its body builds a section (the mediatrice, a coproduct value
 * with a payload, a pair), creates a closure, writes a Text literal, makes a producer or a
 * spawn, or calls a fun that allocates. A primitive (`is given`) allocates
 * unless the registry declares it does not (Stdlib_runtime.
 * non_allocating_primitives: the read and the write of a word); a call of a
 * function value allocates, its body not being known here. Arithmetic and
 * comparison are not calls. The relation is closed along the calls, by the
 * same fixpoint as `visits`.
 *
 * Masking. Allocation is an effect whose handler is the heap. The effect of a
 * fun is masked, unobservable from outside, when the region it allocates in
 * does not appear in the type of its result: by parametricity on the region
 * nothing outside can tell (the criterion of runST). A heap's put allocates
 * in its own region and answers a slot, never the region: from outside it is
 * pure. *)
(* What a proof fun refuses. A proof fun is a proof of the statement its type writes: it
   terminates (the size-change check), it is neither given nor a loop, every fun it calls is a
   proof fun or a fun the termination check certifies, and it has no run time, so no other fun
   calls it. *)
let proof_rule_errors (env : Tyenv.env) (p : program) : type_error list =
  let shown n = Str.global_replace (Str.regexp_string "__") "." n in
  let proofs = List.filter_map (function
      | TopFun fd when Surface_ast.is_proof_fun fd -> Some fd.fn_name | _ -> None) p in
  if proofs = [] then [] else begin
    let certified = List.map fst (Dispatcher.certified_deltas env) in
    let refuse fd msg =
      { err_loc = fd.fn_loc; err_code = Error_codes.Proof_rule;
        err_msg = Printf.sprintf "proof fun %s: %s" (shown fd.fn_name) msg } in
    let funs = List.filter_map (function TopFun fd -> Some (fd.fn_name, fd) | _ -> None) p in
    (* the funs a body names; with [~laws:false] the two laws of an equivalence
       (`f <=> g by eta, eps`) are left out: they are proved at compile time, and at run
       time the equivalence is its two funs *)
    let callees ?(laws = true) name =
      let inside = function
        | ECall ("equiv", f :: g :: _, l) when not laws -> ECall ("equiv", [f; g], l)
        | e -> e in
      match List.assoc_opt name funs with
      | None -> []
      | Some fd -> List.filter (fun n -> List.mem_assoc n funs) (names_read ~inside fd) in
    let reaches_itself name =
      let seen = Hashtbl.create 16 in
      let rec go n =
        List.exists (fun c ->
            c = name
            || (not (Hashtbl.mem seen c) && (Hashtbl.replace seen c (); go c)))
          (callees n) in
      go name in
    let rec loops = function
      | SForever _ -> Some "forever"
      | SWhile _ -> Some "while"
      | s -> List.find_map (List.find_map loops) (sub_stmts s) in
    List.concat_map (function
        | TopFun fd when Surface_ast.is_proof_fun fd ->
            if fd.fn_given then [refuse fd "is given is refused: a proof states no axiom"]
            else (match List.find_map loops fd.fn_body with
                | Some kw -> [refuse fd (kw ^ " is refused: a proof terminates")]
                | None ->
                    (* a fun the kernel does not unfold terminates if it calls itself nowhere *)
                    if not (List.mem fd.fn_name certified) && reaches_itself fd.fn_name then
                      [refuse fd "it does not pass the termination check (SCT)"]
                    else
                      List.filter_map (fun c ->
                          if c = fd.fn_name || List.mem c proofs || List.mem c certified then None
                          else Some (refuse fd (Printf.sprintf
                              "it calls %s, which the termination check (SCT) does not certify: a proof calls only proof funs and certified funs"
                              (shown c))))
                        (callees fd.fn_name))
        | TopFun fd ->
            List.filter_map (fun c ->
                if List.mem c proofs then
                  Some { err_loc = fd.fn_loc; err_code = Error_codes.Proof_rule;
                         err_msg = Printf.sprintf
                             "fun %s calls proof fun %s: a proof has no run time, so code that runs does not call it"
                             (shown fd.fn_name) (shown c) }
                else None)
              (callees ~laws:false fd.fn_name)
        | _ -> []) p
  end

let heap_alloc_errors (p : program) : type_error list =
  let shown n = Str.global_replace (Str.regexp_string "__") "." n in
  let given = Hashtbl.create 64 and bodies = Hashtbl.create 256 in
  List.iter (function
    | TopFun fd when fd.fn_given -> Hashtbl.replace given fd.fn_name fd
    | TopFun fd -> Hashtbl.replace bodies fd.fn_name fd
    | _ -> ()) p;
  let houses = List.sort_uniq compare (List.filter_map (fun w ->
    match Hashtbl.find_opt given w with
    | Some fd -> fd.fn_home
    | None -> None) Stdlib_runtime.raw_memory_writers) in
  if houses = [] then [] else
  (* the first thing the body builds itself, if any *)
  let rec in_expr e =
    let own = match e with
      | ENew (q, _, _) | ENewIn (q, _, _, _) -> Some (Printf.sprintf "builds a section of %s (the mediatrice ⟨ ⟩)" q)
      | ECall (c, _, l)
        when Hashtbl.find_opt Surface_ast.arrow_sites (l.file, l.start_line, l.start_col, c)
             = Some Surface_ast.Inject ->
          Some (Printf.sprintf "builds the coproduct value %s" c)
      (* an arm with a payload is a section on the heap; a nullary arm is a
         constant and allocates nothing *)
      | EHITConstr (c, _ :: _, _) -> Some (Printf.sprintf "builds the coproduct value %s" c)
      | EPair _ -> Some "builds a pair"
      | ELit (LitString _, _) -> Some "writes a Text literal"
      | ELam _ | EReductionLam _ | EComposeWith _ -> Some "creates a closure"
      | EProduce _ -> Some "makes a producer"
      | ESpawn _ -> Some "spawns processes"
      | _ -> None in
    match own with
    | Some _ -> own
    | None ->
        let (es, bs) = Surface_ast.sub_exprs e in
        (match List.find_map in_expr es with
         | Some r -> Some r
         | None -> List.find_map in_stmts bs)
  and in_stmts ss = List.find_map in_stmt ss
  and in_stmt s =
    let own = match s with
      | SNew (q, _, _) | SNewIn (q, _, _, _) -> Some (Printf.sprintf "builds a section of %s (the mediatrice \xe2\x9f\xa8 \xe2\x9f\xa9)" q)
      | _ -> None in
    match own with
    | Some _ -> own
    | None ->
        (match List.find_map in_expr (Surface_ast.stmt_exprs s) with
         | Some r -> Some r
         | None -> List.find_map in_stmts (Surface_ast.sub_stmts s)) in
  let reason : (string, string) Hashtbl.t = Hashtbl.create 64 in
  Hashtbl.iter (fun n fd ->
    match in_stmts fd.fn_body with
    | Some r -> Hashtbl.replace reason n r
    | None -> ()) bodies;
  let calls = Hashtbl.create 256 in
  Hashtbl.iter (fun n fd -> Hashtbl.replace calls n (collect_calls_in_stmts fd.fn_body)) bodies;
  let values = Call_graph.escaping p in
  (* a call through a function value reaches every fun named as a value *)
  let value_call n g =
    not (Hashtbl.mem bodies g)
    && (match Hashtbl.find_opt bodies n with
        | Some fd -> List.mem g (Call_graph.local_names fd)
        | None -> false) in
  (* a primitive is a leaf of the graph: it allocates, or it does not *)
  let primitive g =
    not (Hashtbl.mem bodies g)
    && not (List.mem g Stdlib_runtime.non_allocating_primitives)
    && (Hashtbl.mem given g || Stdlib_runtime.lookup_stdlib_signature g <> None) in
  let succ n = match Hashtbl.find_opt calls n with
    | None -> []
    | Some cs -> List.concat_map (fun g -> if value_call n g then values else [g]) cs in
  let nodes = Hashtbl.fold (fun n cs acc -> n :: cs @ acc) calls [] |> List.sort_uniq compare in
  (* a name that is no fun of the program, no primitive and no value of the
     caller is not known here: it is taken to allocate *)
  let own g =
    if Hashtbl.mem bodies g then Hashtbl.find_opt reason g
    else if primitive g then Some ""
    else if List.mem g Stdlib_runtime.non_allocating_primitives then None
    else Some "?" in
  let through g r =
    if r = "" then Printf.sprintf "calls %s, a primitive that allocates" (shown g)
    else if r = "?" then Printf.sprintf "calls %s, a function whose body is not known here" (shown g)
    else Printf.sprintf "calls %s, which %s" (shown g) r in
  let found = Call_graph.first nodes succ own through in
  Hashtbl.iter (fun n r -> if Hashtbl.mem bodies n then Hashtbl.replace reason n r) found;
  Hashtbl.fold (fun n fd acc ->
    match fd.fn_home with
    | Some h when List.mem h houses ->
        (match Hashtbl.find_opt reason n with
         | Some r ->
             { err_loc = fd.fn_loc; err_code = Error_codes.Heap_allocates;
               err_msg = Printf.sprintf
                 "%s is the code of a heap (%s owns a primitive that writes the \
                  raw memory of its region), and a heap allocates nothing: it is \
                  where the values are put. %s %s. Read and write the words of \
                  the region, and compute with numbers."
                 (shown n) h (shown n) r } :: acc
         | None -> acc)
    | _ -> acc) bodies []
  |> List.sort (fun a b -> compare a.err_loc b.err_loc)

(* ─── HM type inference opt-in ──────────── *)
(*
 * Pre-pass: for each fun_decl with fn_return = None, infer the return type by
 * looking at the return statements of the body.
 *
 * A best-effort strategy (not full Algorithm W):
 *   1. expr_ty_heuristic produces base types from literals, binops, and ECall
 *      of known functions.
 *   2. Scan the body for SReturn and apply the heuristic.
 *   3. Substitute.
 *
 * Honest limits:
 *   - Does not handle polymorphic recursion (Mycroft-Tofte would be needed).
 *   - It fixes only missing return types: a parameter without annotation is left
 *     to Hm_infer, which types it or generalizes it.
 *)

let rec expr_ty_heuristic
    (param_types : (string * ty) list)
    (let_types : (string * ty) list)
    (fun_returns : (string * ty) list)
    (e : expr) : ty option =
  match e with
  | ELit (LitNumber _, _) -> Some (TyPrim "number")
  | ELit (LitString _, _) -> Some (TyPrim "text")
  | ELit (LitBool _, _) -> Some (TyPrim "boolean")
  | ELit (LitDuration _, _) -> Some (TyPrim "number")
  | EVar (x, _) ->
      (match List.assoc_opt x let_types with
       | Some t -> Some t
       | None -> List.assoc_opt x param_types)
  | EBinop (op, _, _, _) ->
      (match op with
       | OpAdd | OpSub | OpMul | OpDiv | OpMod -> Some (TyPrim "number")
       | OpEq | OpNeq | OpLt | OpGt | OpLeq | OpGeq -> Some (TyPrim "boolean")
       | OpAnd | OpOr -> Some (TyPrim "boolean"))
  | EParen (inner, _) ->
      expr_ty_heuristic param_types let_types fun_returns inner
  | EIfThenElse (_, then_e, _else_e, _) ->
      expr_ty_heuristic param_types let_types fun_returns then_e
  | ECall (name, _, _) ->
      List.assoc_opt name fun_returns
  | ENot (_, _) -> Some (TyPrim "boolean")
  | _ -> None  (* ENew, EField, EAll, EPair, etc — None = unknown *)

(* Extract the inferred type from a body by looking for SReturn and applying the heuristic. *)
let infer_body_return_type
    (param_types : (string * ty) list)
    (fun_returns : (string * ty) list)
    (stmts : stmt list) : ty option =
  let let_types = ref [] in
  let candidates = ref [] in
  let add_let name t =
    if not (List.mem_assoc name !let_types) then
      let_types := (name, t) :: !let_types
  in
  let rec walk_stmt s =
    match s with
    | SLet (name, e, _) ->
        (match expr_ty_heuristic param_types !let_types fun_returns e with
         | Some t -> add_let name t
         | None -> ())
    | SReturn (e, _) ->
        (match expr_ty_heuristic param_types !let_types fun_returns e with
         | Some t -> candidates := t :: !candidates
         | None -> ())
    | SWhen (_, body, alts, otherwise, _) ->
        List.iter walk_stmt body;
        List.iter (fun (_, b) -> List.iter walk_stmt b) alts;
        (match otherwise with Some os -> List.iter walk_stmt os | None -> ())
    | SIter (_, body, _) | SWhile (_, body, _)
    | SForever (body, _) -> List.iter walk_stmt body
    | SScope (body, e, _) ->
        List.iter walk_stmt body;
        (match expr_ty_heuristic param_types !let_types fun_returns e with
         | Some t -> candidates := t :: !candidates
         | None -> ())
    | _ -> ()
  in
  List.iter walk_stmt stmts;
  (* Majority among the candidates: takes the first if all equal. *)
  match !candidates with
  | [] -> None
  | [t] -> Some t
  | t :: rest when List.for_all (fun u -> u = t) rest -> Some t
  | _ -> None  (* a conflict -> None, leaving "_" -> the tycheck will error *)

(* Pre-pass: infer the types of fun_decls with "_" or return None. *)
let infer_fun_signatures (p : program) : (program, type_error) result =
  (* Build the initial mapping fun_name -> return type for the functions whose
   * type is already known. Used to infer ECall calls to them. *)
  let known_fun_returns = List.filter_map
    (function
      | TopFun fn ->
          (match fn.fn_return with
           | Some t -> Some (fn.fn_name, t)
           | None -> None)
      | _ -> None) p
  in
  let needs_inference (fn : fun_decl) : bool =
    List.exists (fun p -> p.param_ty = TyUser "_") fn.fn_params
    || fn.fn_return = None
  in
  let infer_one (fn : fun_decl) : fun_decl =
    if not (needs_inference fn) then fn
    else begin
      (* A parameter without annotation stays marked: Hm_infer gives it its type
         variable, fixed by the uses in the body or generalized. The call sites
         say nothing about it. *)
      let inferred_params = fn.fn_params in
      (* Infer the return type if missing. *)
      let inferred_return =
        match fn.fn_return with
        | Some t -> Some t
        | None ->
            let param_types = List.map (fun p -> (p.param_name, p.param_ty))
                                inferred_params in
            (* a return read off a parameter still marked waits for Hm_infer *)
            (match infer_body_return_type param_types known_fun_returns fn.fn_body with
             | Some (TyUser "_") -> None
             | r -> r)
      in
      { fn with fn_params = inferred_params; fn_return = inferred_return }
    end
  in
  let p' = List.map (function
    | TopFun fn -> TopFun (infer_one fn)
    | other -> other) p in
  Ok p'

(* The effects a fun visits: its own, and those of every fun it calls. One pass
   over the condensation of the calls (Call_graph.reach), with no bound on the
   rounds. A call through a function value adds nothing here: the effect of a
   function value belongs to its arrow type. *)
let infer_effects (env : Tyenv.env) (p : program) : Tyenv.env =
  let calls = Hashtbl.create 64 and locals = Hashtbl.create 64 in
  List.iter (function
    | TopFun fn ->
        Hashtbl.replace calls fn.fn_name (collect_calls_in_stmts fn.fn_body);
        Hashtbl.replace locals fn.fn_name (Call_graph.local_names fn)
    | _ -> ()) p;
  let succ f =
    match Hashtbl.find_opt calls f with
    | None -> []
    | Some cs ->
        let own = Option.value (Hashtbl.find_opt locals f) ~default:[] in
        List.filter (fun g -> not (List.mem g own && not (Hashtbl.mem calls g))) cs in
  let nodes = List.filter_map (function TopFun fn -> Some fn.fn_name | _ -> None) p in
  let seed n = match List.assoc_opt n env.Tyenv.funs with
    | Some fs -> fs.Tyenv.fs_visits
    | None -> [] in
  let fact = Call_graph.reach nodes succ seed in
  let updated_funs = List.map
    (fun (name, fs) ->
       match Hashtbl.find_opt fact name with
       | Some v -> (name, { fs with Tyenv.fs_visits = v })
       | None -> (name, fs))
    env.Tyenv.funs
  in
  { env with Tyenv.funs = updated_funs }

(* ─── Id-proposition sugar elaboration (Same / bare clear) ────────────────
   Runs on the surface AST before check_program AND desugar, lowering the two
   sugar sentinels into kernel Id / refl so nothing downstream must know they
   existed:
     - `Same(X, Y)` parses as TyId(TyMetaVar same_sentinel, X, Y): the sentinel
       carrier is replaced by the INFERRED type of the left endpoint X (reusing
       `infer`, since the dependent layer has no unification engine of its own).
     - bare `clear` parses as refl(__plainly__): the placeholder endpoint is
       replaced by the left endpoint of the enclosing function's return-type Id.
   The env for inference is built with the same prelude check_program uses, but
   we map over the ORIGINAL program (preserving __INFER world markers for the
   backend), touching only the two sentinels. Best-effort: on any inference
   failure the node is left as-is and check_program reports the visible error. *)
let same_sentinel = -424242

(* The result of a fun that does not write its type and that no use of a name fixed is an unknown
   of that fun: its body solves it, and its uses agree with it. *)
let results_as_unknowns (p : program) : program =
  List.map (function
    | TopFun fn ->
        let n = ref 0 in
        TopFun { fn with fn_return = Option.map (Ty_subst.map_leaves (function
          | TyPrim "unknown" ->
              incr n;
              Some (Ty_subst.result_unknown fn.fn_name !n fn.fn_loc)
          | _ -> None)) fn.fn_return }
    | d -> d) p

let elaborate_id_sugar (p : program) : program =
  Hit_env.register_places p;
  let p = Method_sugar.qualify_homes p in
  (* mono = composition: expand inherited fields FIRST, so every path below
     (and everything downstream of this chokepoint) sees the composed place *)
  let p = expand_mono_fields p in
  let built =
    match infer_place_worlds (Method_sugar.normalize_program p) with
    | Error _ -> None
    | Ok p1 ->
      (match infer_fun_signatures p1 with
       | Error _ -> None
       | Ok p2 -> Some (results_as_unknowns (Hm_infer.infer_program p2)))
  in
  match built with
  | None -> p
  | Some p3 ->
    let genv = List.fold_left register_decl (Tyenv.with_builtins Tyenv.empty) p3 in
    let genv = resolve_arm_injections genv p3 in
    let genv = register_deltas genv p3 in
    let ctx = Reduce.empty_ctx in
    (* a branch of a match on a variable proves the end at the arm of that branch *)
    let rec fix_plainly (ep : expr) (e : expr) : expr =
      match e with
      | ERefl (EVar ("__plainly__", _), l) -> ERefl (ep, l)
      | EParen (a, l) -> EParen (fix_plainly ep a, l)
      | EHITElim ((EVar ("__match", _) as m), branches, x, l) ->
          let at_arm c pat =
            match x with
            | EVar (v, _) ->
                let point = match c, pat with
                  | "true", _ -> ELit (LitBool true, l)
                  | "false", _ -> ELit (LitBool false, l)
                  | _, PatVars vs -> arm_as_term c vs l
                  | _, PatWitness w -> arm_as_term c [w] l
                  | _, PatFields _ -> EVar (v, l) in
                Desugar.subst_evar_in_expr v point ep
            | _ -> ep in
          EHITElim (m, List.map (fun (c, pat, b) -> (c, pat, fix_plainly (at_arm c pat) b)) branches, x, l)
      | _ -> e
    in
    (* the carrier of a path is read off its left endpoint, under the binders of its type;
       a type at the endpoint is a point of the universe *)
    let rec resolve_ty env (t : ty) : ty =
      match t with
      (* a carrier with an unknown in it was read by an earlier elaboration, whose unknowns are
         gone: it is read again *)
      | TyId (c, (TyTermExpr x as tx), ty_r)
        when c = TyMetaVar same_sentinel || List.exists (fun n -> n >= 0) (Ty_subst.free_metavars c) ->
          let s = same_sentinel in
          let carrier =
            match infer env ctx x, x with
            | Ok c, _ -> c
            | Error _, EVar (n, _)
              when Tyenv.lookup_place env n <> None || Surface_ast.prim_of_face n <> None ->
                TyUniverse 0
            | Error _, _ -> TyMetaVar s in
          read_right_end env ctx carrier ty_r;
          TyId (carrier, tx, ty_r)
      | TyPi (x, a, b) ->
          let a' = resolve_ty env a in
          TyPi (x, a', resolve_ty (Tyenv.add_var env x a') b)
      | TySigma (x, a, b) ->
          let a' = resolve_ty env a in
          TySigma (x, a', resolve_ty (Tyenv.add_var env x a') b)
      | TyArrow (a, b) -> TyArrow (resolve_ty env a, resolve_ty env b)
      | TyApp (n, args) -> TyApp (n, List.map (resolve_ty env) args)
      | TyMap (k, v) -> TyMap (resolve_ty env k, resolve_ty env v)
      | TyChannel a -> TyChannel (resolve_ty env a)
      | t -> t in
    let resolve_fun (fd : fun_decl) : fun_decl =
      let lenv, fn_params = List.fold_left
          (fun (e, acc) (pm : param) ->
             let t = resolve_ty e pm.param_ty in
             (Tyenv.add_var e pm.param_name t, { pm with param_ty = t } :: acc))
          (genv, []) fd.fn_params in
      let fn_params = List.rev fn_params in
      let fn_return = Option.map (resolve_ty lenv) fd.fn_return in
      let endpoint =
        match fn_return with
        | Some (TyId (_, TyTermExpr x, _)) -> Some x
        | _ -> None
      in
      let fn_body =
        match endpoint with
        | None -> fd.fn_body
        | Some ep ->
            List.map (function
              | SReturn (e, l) -> SReturn (fix_plainly ep e, l)
              | SLet (n, e, l) -> SLet (n, fix_plainly ep e, l)
              | s -> s) fd.fn_body
      in
      { fd with fn_params; fn_return; fn_body }
    in
    (* the signature Hm_infer gave a fun with parameters without annotation goes
       downstream: its type parameters are the ones of a fun written with <T> *)
    let inferred (fd : fun_decl) : fun_decl =
      if not (Hm_infer.is_open fd) then fd
      else
        match List.find_map (function
            | TopFun g when g.fn_name = fd.fn_name && not (Hm_infer.is_open g) -> Some g
            | _ -> None) p3 with
        | Some g -> { fd with fn_params = g.fn_params; fn_return = g.fn_return;
                              fn_type_params = g.fn_type_params }
        | None -> fd in
    List.map (function TopFun fd -> TopFun (resolve_fun (inferred fd)) | d -> d) p

let check_program (p : program) : check_result =
  mob_facts := [];
  pending_text_concat := [];
  let p = expand_mono_fields p in   (* idempotent: shadow-check on the names *)
  Hashtbl.reset Surface_ast.method_resolutions;
  Hashtbl.reset Surface_ast.given_decls;
  (* Method-call sugar (`s.add(...)`) is normalized away before any checking.
     Idempotent, so it is also safe to run at the start of desugar_program. *)
  (* Lower Same / bare clear first so every check path (LSP, driver, project) sees
     kernel Id / refl. Idempotent on already-lowered programs. *)
  (* the unknowns of a statement are made while its ends are read, and fixed by its proof *)
  Ty_subst.reset_metavars ();
  let p = elaborate_id_sugar p in
  let p = Method_sugar.normalize_program p in
  reset_scheme_env ();  (* let-poly schemes reset *)
  collect_wire_knowledge p;
  (* Pass 0: infer world parameters for unannotated places. *)
  match infer_place_worlds p with
  | Error e ->
      { cr_env = Tyenv.with_builtins Tyenv.empty;
        cr_errors = [e] }
  | Ok p ->
  match library_name_collisions p @ reserved_names p @ positivity_errors p @ given_outside_prelude p
        @ axiom_outside_raw_word p @ arm_name_clashes p @ masked_ctors p with
  | _ :: _ as errs ->
      { cr_env = Tyenv.with_builtins Tyenv.empty; cr_errors = errs }
  | [] ->
  (* Qualify overloaded method names by their receiver place, so same-named
     methods on distinct places (`Square.area`, `Circle.area`) become distinct
     top-level names and the passes below stay on unique names. A no-op when no
     name is shared. *)
  let p = Method_sugar.qualify_homes p in   (* the house gives the name *)
  (* an axiom is named by its house too: the base of a program reads FnvHeap.retract,
     not a bare retract that two houses would share *)
  List.iter (function
    | TopFun fd when Surface_ast.is_axiom_fun fd ->
        Hashtbl.replace Surface_ast.axiom_funs (Surface_ast.proof_site fd) fd.fn_name
    | _ -> ()) p;
  collect_local_returns p;
  Hashtbl.reset internal_homes;
  current_home := None;
  List.iter (function
    | TopFun fd when fd.fn_internal ->
        (match fd.fn_home with
         | Some h -> Hashtbl.replace internal_homes fd.fn_name h
         | None -> ())
    | _ -> ()) p;
  let p = Method_sugar.qualify_overloads p in
  Desugar.impure_funs p;
  value_sites := Tail_position.value_sites p;
  Hashtbl.reset fun_space;
  Hashtbl.reset Surface_ast.producer_roots;
  Hashtbl.reset Surface_ast.wire_types;
  Hashtbl.reset Surface_ast.wire_subs;
  Hashtbl.reset Surface_ast.rpc_sigs;
  Hashtbl.reset Surface_ast.rpc_names;
  Hashtbl.reset Surface_ast.rpc_returns;
  Hashtbl.reset Surface_ast.op_sigs;
  Hashtbl.reset Surface_ast.cross_calls;
  Hashtbl.reset Surface_ast.stateful_spaces;
  List.iter (function
    | TopFun fd ->
        (match Hashtbl.find_opt Surface_ast.user_file_space fd.fn_loc.file with
         | Some sp -> Hashtbl.replace fun_space fd.fn_name sp
         | None -> ())
    | _ -> ()) p;
  (* Pre-check before infer_fun_signatures/Hm_infer (which crash or
   * failwith on these inputs): a duplicate top-level function name, and a
   * functional return type `: T -> U` (a returned closure — unsupported,
   * it would crash emit with a wrong arity). A clean rejection instead of
   * a crash or a build failure.
   * After qualify_overloads, a remaining duplicate is a genuine ambiguity:
   * same name with the same (or no) receiver type, which cannot be told apart. *)
  let fun_decls = List.filter_map (function TopFun fd -> Some fd | _ -> None) p in
  let dup_fun =
    let rec go seen = function
      | [] -> None
      | fd :: rest ->
          if List.mem fd.fn_name seen then Some fd else go (fd.fn_name :: seen) rest
    in go [] fun_decls
  in
  match dup_fun with
  | Some fd ->
      { cr_env = Tyenv.with_builtins Tyenv.empty;
        cr_errors = [ { err_loc = fd.fn_loc;
                        err_code = Error_codes.Type_check; err_msg = Printf.sprintf
                          "duplicate top-level function '%s' (same name and \
                           receiver type; methods on distinct places are fine, \
                           but these two cannot be distinguished)" fd.fn_name } ] }
  | None ->
  (* A functional return type (T -> U) is supported: the function returns a
     first-class content-addressed closure, an f64 handle. *)
  (* HM-light for fun
   * signatures with "_" param or missing return type. Heuristic best-effort
   * on call-sites. *)
  match infer_fun_signatures p with
  | Error e ->
      { cr_env = Tyenv.with_builtins Tyenv.empty;
        cr_errors = [e] }
  | Ok p ->
  (* Proper Algorithm W constraint generation + unification. Refines and
   * completes what the light pass could not infer. Handles parameters of type
   * TyArrow (HOF). *)
  let p = results_as_unknowns (Hm_infer.infer_program p) in
  match !Hm_infer.parameter_errors with
  | _ :: _ as errs ->
      { cr_env = Tyenv.with_builtins Tyenv.empty;
        cr_errors = List.map (fun (loc, msg) ->
          { err_loc = loc; err_code = Error_codes.Type_check; err_msg = msg }) errs }
  | [] ->
  (* Register moves in Move_engine before type checking, so EVar can identify
   * move names as TyMoveHandle. *)
  List.iter (function
    | TopMove md -> Move_engine.register_move md
    | _ -> ()
  ) p;
  let env0 = Tyenv.with_builtins Tyenv.empty in
  let ctx = Reduce.empty_ctx in
  let env_with_sigs = List.fold_left register_decl env0 p in
  let env_with_sigs = resolve_arm_injections env_with_sigs p in
  let env_with_sigs = register_deltas env_with_sigs p in
  (* Register the builtin functions the desugar synthesizes. *)
  let env_with_sigs =
    let num = TyPrim "number" in
    let env = env_with_sigs in
    (* standard ops *)
    let env = Tyenv.add_fun env "floor"
      { fs_params = [("x", num)]; fs_return = num;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__pow2"
      { fs_params = [("n", num)]; fs_return = num;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__shl"
      { fs_params = [("a", num); ("n", num)]; fs_return = num;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__shr"
      { fs_params = [("a", num); ("n", num)]; fs_return = num;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__band"
      { fs_params = [("a", num); ("b", num)]; fs_return = num;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__bxor"
      { fs_params = [("a", num); ("b", num)]; fs_return = num;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__bor"
      { fs_params = [("a", num); ("b", num)]; fs_return = num;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__bnot"
      { fs_params = [("a", num)]; fs_return = num;
        fs_visits = []} in
    (* simboli logici intuizionisti.
     * Firme: proposition -> proposition. Coercion boolean/number -> proposition
     * gestita a livello tycheck call (vedi check_call). *)
    let prop = TyPrim "proposition" in
    let env = Tyenv.add_fun env "__heyt_and"
      { fs_params = [("a", prop); ("b", prop)]; fs_return = prop;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__heyt_or"
      { fs_params = [("a", prop); ("b", prop)]; fs_return = prop;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__heyt_imp"
      { fs_params = [("a", prop); ("b", prop)]; fs_return = prop;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__heyt_not"
      { fs_params = [("a", prop)]; fs_return = prop;
        fs_visits = []} in
    (* Register the signatures of the 5 builtins for heyt_int<N>. The signatures
     * accept an opaque `heyt_int` (N implicit).
     *
     * Honest upfront: the parameter N is "anonymous" here. Type-level
     * parametricity over N would require dependent type inference. For now we
     * use TyHeytInt 64 as the default (max). *)
    let hi = TyHeytInt 64 in
    let env = Tyenv.add_fun env "__heyt_int_make"
      { fs_params = [("value", num); ("mask", num)]; fs_return = hi;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__heyt_int_and"
      { fs_params = [("a", hi); ("b", hi)]; fs_return = hi;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__heyt_int_or"
      { fs_params = [("a", hi); ("b", hi)]; fs_return = hi;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__heyt_int_xor"
      { fs_params = [("a", hi); ("b", hi)]; fs_return = hi;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__heyt_int_not"
      { fs_params = [("a", hi)]; fs_return = hi;
        fs_visits = []} in
    (* The value/mask projections. They extract i64 (exposed as number in Yon
     * after sitofp). *)
    let env = Tyenv.add_fun env "__heyt_int_value"
      { fs_params = [("a", hi)]; fs_return = num;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__heyt_int_mask"
      { fs_params = [("a", hi)]; fs_return = num;
        fs_visits = []} in
    (* the Merkle DAG primitives operate on number (f64 in the lowering) —
     * the content-addressing in the XLeech2 runtime is transparent. *)
    let env = Tyenv.add_fun env "__merkle_leaf"
      { fs_params = [("label", num)]; fs_return = num;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__merkle_node2"
      { fs_params = [("label", num); ("c1", num); ("c2", num)]; fs_return = num;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__merkle_label"
      { fs_params = [("node", num)]; fs_return = num;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__merkle_child"
      { fs_params = [("node", num); ("idx", num)]; fs_return = num;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__merkle_equal"
      { fs_params = [("a", num); ("b", num)]; fs_return = num;
        fs_visits = []} in
    (* observe via geom_morphism (pull/push lazy a read-time).
     * gm_kind: 0=identity, 1=scale10, 2=scale100, 3=centesimi, 4=negate. *)
    let env = Tyenv.add_fun env "__observe_alloc"
      { fs_params = [("value", num)]; fs_return = num;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__observe_via_gm"
      { fs_params = [("slot", num); ("gm_kind", num); ("default", num)];
        fs_return = num;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__xheap_used"
      { fs_params = []; fs_return = num;
        fs_visits = []} in
    (* multi-process via fork(). *)
    let env = Tyenv.add_fun env "__spawn_self"
      { fs_params = [("n", num)]; fs_return = num;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__spawn_index"
      { fs_params = []; fs_return = num;
        fs_visits = []} in
    (* Codice Golay (24,12,8). *)
    let env = Tyenv.add_fun env "__voyagerlist_seal"
      { fs_params = [("data12", num)]; fs_return = num;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__voyagerlist_open"
      { fs_params = [("codeword24", num)]; fs_return = num;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__voyagerlist_corrupt"
      { fs_params = [("codeword24", num); ("n_bits", num)]; fs_return = num;
        fs_visits = []} in
    (* capability tokens via Co_0 action su Leech. *)
    let env = Tyenv.add_fun env "__conway_gen_key"
      { fs_params = [("seed", num)]; fs_return = num;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__conway_seal_slot"
      { fs_params = [("slot", num); ("key", num)]; fs_return = num;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__conway_unseal_slot"
      { fs_params = [("sealed", num); ("key", num)]; fs_return = num;
        fs_visits = []} in
    let env = Tyenv.add_fun env "__conway_key_equal"
      { fs_params = [("a", num); ("b", num)]; fs_return = num;
        fs_visits = []} in
    (* Sequence.from_list/map/filter/fold are registered in stdlib_signatures
     * (stdlib_runtime.ml). The deep-matching pattern in emit_mlir recognizes
     * Sequence.fold(Sequence.filter(Sequence.map(... Sequence.from_list(l)... ))) and lowers it to
     * a single scf.while with zero intermediate buffers. f, p, g are top-level
     * function names (passed as unknown and bypassed by the type checker via
     * is_seq_with_fun_arg). *)
    env
  in
  (* A pass to register the mangled functions `__morph_in_<S>__<M>` created by
   * the desugar. The type checker does not see these names in the original
   * top_decls, but it must accept calls like `LiftEU(eu) in USD` that the
   * parser has already desugared into `__morph_in_USD__LiftEU(eu)`. We add the
   * fun_sig for each pair (morph M, space S). *)
  let env_with_sigs =
    let morphs = List.filter_map
      (function TopMorph mp -> Some mp | _ -> None) p in
    let spaces = List.filter_map
      (function TopSpace sd -> Some sd | _ -> None) p in
    let toposes = List.filter_map
      (function TopTopos td -> Some td | _ -> None) p in
    List.fold_left (fun env_acc (mp : morph_decl) ->
      match mp.mp_on_object with
      | None -> env_acc
      | Some fd ->
          let return_ty = match fd.fn_return with
            | Some t -> t
            | None -> TyPrim "unknown" in
          let params = List.map
            (fun (p : param) -> (p.param_name, p.param_ty)) fd.fn_params in
          let fs : Tyenv.fun_sig = {
            fs_params = params;
            fs_return = return_ty;
            fs_visits = [];
          } in
          (* The variant __morph_in_<S>__<M> for each space S *)
          let env_acc1 = List.fold_left (fun env_acc' (sd : space_decl) ->
            let mangled = "__morph_in_" ^ sd.sd_name ^ "__" ^ mp.mp_name in
            Tyenv.add_fun env_acc' mangled fs
          ) env_acc spaces in
          (* The variant __morph_in_<T>__<M> for each topos T with `at <S>`.
           * The syntax `LiftEU(eu) in AccountUSD` desugars in the parser to
           * __morph_in_AccountUSD__LiftEU; the type checker must recognize this
           * symbol when AccountUSD is a topos with at_space. *)
          List.fold_left (fun env_acc' (td : topos_decl) ->
            match td.tp_at_space with
            | None -> env_acc'
            | Some _ ->
                let space_names = List.map
                  (fun (sd : space_decl) -> sd.sd_name) spaces in
                if List.mem td.tp_name space_names then env_acc'
                else
                  let mangled = "__morph_in_" ^ td.tp_name ^ "__" ^ mp.mp_name in
                  Tyenv.add_fun env_acc' mangled fs
          ) env_acc1 toposes
    ) env_with_sigs morphs
  in
  (* An extra pass to re-register the on_morphism wrappers
   * `<MorphName>__<N>` with a DYNAMIC signature derived from the target M (a
   * fun or reduction clause). The registration done in
   * register_decl uses an approximate signature (number->number); here we
   * replace it with the real one so calls with composite types are not
   * blocked. *)
  let env_with_sigs =
    let morphs = List.filter_map
      (function TopMorph mp -> Some mp | _ -> None) p in
    let fun_idx = List.filter_map
      (function TopFun fd -> Some (fd.fn_name, fd) | _ -> None) p in
    let red_idx = List.filter_map
      (function TopReduction rd -> Some (rd.rd_name, rd) | _ -> None) p in
    List.fold_left (fun env_acc (mp : morph_decl) ->
      List.fold_left (fun env_acc' (n_src, m_tgt) ->
        let wrapper_name = mp.mp_name ^ "__" ^ n_src in
        let (params, ret_ty) =
          match List.assoc_opt m_tgt fun_idx with
          | Some fd ->
              let rt = match fd.fn_return with
                | Some t -> t
                | None -> TyPrim "number"
              in
              let ps = List.map
                (fun (p : param) -> (p.param_name, p.param_ty))
                fd.fn_params in
              (ps, rt)
          | None ->
              match List.assoc_opt m_tgt red_idx with
              | Some rd ->
                  let clause_ps = List.find_map (function
                    | RcOn (cname, ps, _, _) when cname = n_src ->
                        Some (List.map
                          (fun (p : param) -> (p.param_name, p.param_ty)) ps)
                    | _ -> None
                  ) rd.rd_clauses in
                  (match clause_ps with
                   | Some ps -> (ps, TyPrim "number")
                   | None -> ([("x", TyPrim "number")], TyPrim "number"))
              | None ->
                  ([("x", TyPrim "number")], TyPrim "number")
        in
        let fs : Tyenv.fun_sig = {
          fs_params = params;
          fs_return = ret_ty;
          fs_visits = [];
        } in
        Tyenv.add_fun env_acc' wrapper_name fs
      ) env_acc mp.mp_on_morphism_map
    ) env_with_sigs morphs
  in
  (* A pass to register the wrappers `<NatTransform>__<obj>` synthesized for a
   * nat_transform's via clause. Same structure as the on_morphism via M pass,
   * applied to nt_via_bindings. *)
  let env_with_sigs =
    let nats = List.filter_map
      (function TopNatTransform nt -> Some nt | _ -> None) p in
    let fun_idx = List.filter_map
      (function TopFun fd -> Some (fd.fn_name, fd) | _ -> None) p in
    let red_idx = List.filter_map
      (function TopReduction rd -> Some (rd.rd_name, rd) | _ -> None) p in
    List.fold_left (fun env_acc (nt : nat_transform_decl) ->
      List.fold_left (fun env_acc' (obj, tgt) ->
        let wrapper_name = nt.nt_name ^ "__" ^ obj in
        let (params, ret_ty) =
          match List.assoc_opt tgt fun_idx with
          | Some fd ->
              let rt = match fd.fn_return with
                | Some t -> t
                | None -> TyPrim "number"
              in
              let ps = List.map
                (fun (p : param) -> (p.param_name, p.param_ty))
                fd.fn_params in
              (ps, rt)
          | None ->
              match List.assoc_opt tgt red_idx with
              | Some rd ->
                  let clause_ps = List.find_map (function
                    | RcOn (cname, ps, _, _) when cname = obj ->
                        Some (List.map
                          (fun (p : param) -> (p.param_name, p.param_ty)) ps)
                    | _ -> None
                  ) rd.rd_clauses in
                  (match clause_ps with
                   | Some ps -> (ps, TyPrim "number")
                   | None -> ([("x", TyPrim "number")], TyPrim "number"))
              | None ->
                  ([("x", TyPrim "number")], TyPrim "number")
        in
        let fs : Tyenv.fun_sig = {
          fs_params = params;
          fs_return = ret_ty;
          fs_visits = [];
        } in
        Tyenv.add_fun env_acc' wrapper_name fs
      ) env_acc nt.nt_via_bindings
    ) env_with_sigs nats
  in
  (* A pass to register __morph_in_<S>__<NatWrapper> for each synthesized
   * nat_transform component. Enables the syntax
   *   Upgrade__USDState(x) in AccountUSD
   * which the parser desugars to __morph_in_AccountUSD__Upgrade__USDState
   * (a single symbol); the type checker must recognize it. We reuse the
   * fun_idx / red_idx already built above. *)
  let env_with_sigs =
    let nats = List.filter_map
      (function TopNatTransform nt -> Some nt | _ -> None) p in
    let fun_idx = List.filter_map
      (function TopFun fd -> Some (fd.fn_name, fd) | _ -> None) p in
    let red_idx = List.filter_map
      (function TopReduction rd -> Some (rd.rd_name, rd) | _ -> None) p in
    let spaces = List.filter_map
      (function TopSpace sd -> Some sd | _ -> None) p in
    let toposes = List.filter_map
      (function TopTopos td -> Some td | _ -> None) p in
    List.fold_left (fun env_acc (nt : nat_transform_decl) ->
      List.fold_left (fun env_acc' (obj, tgt) ->
        let wrapper_short = nt.nt_name ^ "__" ^ obj in
        let (params, ret_ty) =
          match List.assoc_opt tgt fun_idx with
          | Some fd ->
              let rt = match fd.fn_return with
                | Some t -> t
                | None -> TyPrim "number"
              in
              let ps = List.map
                (fun (p : param) -> (p.param_name, p.param_ty))
                fd.fn_params in
              (ps, rt)
          | None ->
              match List.assoc_opt tgt red_idx with
              | Some rd ->
                  let clause_ps = List.find_map (function
                    | RcOn (cname, ps, _, _) when cname = obj ->
                        Some (List.map
                          (fun (p : param) -> (p.param_name, p.param_ty)) ps)
                    | _ -> None
                  ) rd.rd_clauses in
                  (match clause_ps with
                   | Some ps -> (ps, TyPrim "number")
                   | None -> ([("x", TyPrim "number")], TyPrim "number"))
              | None ->
                  ([("x", TyPrim "number")], TyPrim "number")
        in
        let fs : Tyenv.fun_sig = {
          fs_params = params;
          fs_return = ret_ty;
          fs_visits = [];
        } in
        (* The variant __morph_in_<S>__<wrapper_short> for each space *)
        let env_after_spaces = List.fold_left (fun env_acc'' (sd : space_decl) ->
          let mangled = "__morph_in_" ^ sd.sd_name ^ "__" ^ wrapper_short in
          Tyenv.add_fun env_acc'' mangled fs
        ) env_acc' spaces in
        (* The variant for each topos with at_space *)
        List.fold_left (fun env_acc'' (td : topos_decl) ->
          match td.tp_at_space with
          | None -> env_acc''
          | Some _ ->
              let space_names = List.map
                (fun (sd : space_decl) -> sd.sd_name) spaces in
              if List.mem td.tp_name space_names then env_acc''
              else
                let mangled = "__morph_in_" ^ td.tp_name ^ "__" ^ wrapper_short in
                Tyenv.add_fun env_acc'' mangled fs
        ) env_after_spaces toposes
      ) env_acc nt.nt_via_bindings
    ) env_with_sigs nats
  in
  (* A pass to register the `__check_naturality_<NT>__<N>` functions
   * synthesized by the desugar. Fixed signature (input: number) -> number. *)
  let env_with_sigs =
    let nats = List.filter_map
      (function TopNatTransform nt -> Some nt | _ -> None) p in
    let morph_idx = List.filter_map
      (function TopMorph mp -> Some (mp.mp_name, mp) | _ -> None) p in
    List.fold_left (fun env_acc (nt : nat_transform_decl) ->
      match nt.nt_via_bindings with
      | [] -> env_acc
      | bindings ->
          (match List.assoc_opt nt.nt_source_morph morph_idx,
                 List.assoc_opt nt.nt_target_morph morph_idx with
           | Some src, Some tgt ->
               let src_morphisms = List.map fst src.mp_on_morphism_map in
               let tgt_morphisms = List.map fst tgt.mp_on_morphism_map in
               let common = List.filter
                 (fun n -> List.mem n tgt_morphisms) src_morphisms in
               let many = (match bindings with [_] -> false | _ -> true) in
               List.fold_left (fun env_acc_b (obj, _) ->
                 List.fold_left (fun env_acc' n_common ->
                   let check_name =
                     if many then
                       "__check_naturality_" ^ nt.nt_name ^ "__" ^ n_common
                       ^ "__via_" ^ obj
                     else
                       "__check_naturality_" ^ nt.nt_name ^ "__" ^ n_common in
                   let fs : Tyenv.fun_sig = {
                     fs_params = [("input", TyPrim "number")];
                     fs_return = TyPrim "number";
                     fs_visits = [];
                   } in
                   let env_acc'' = Tyenv.add_fun env_acc' check_name fs in
                   let pbt_name = check_name ^ "_pbt" in
                   let fs_pbt : Tyenv.fun_sig = {
                     fs_params = [("seed", TyPrim "number")];
                     fs_return = TyPrim "number";
                     fs_visits = [];
                   } in
                   Tyenv.add_fun env_acc'' pbt_name fs_pbt
                 ) env_acc_b common
               ) env_acc bindings
           | _ -> env_acc)
    ) env_with_sigs nats
  in
  (* Pass 1.5: transitive closure of effects. *)
  let env_with_sigs = infer_effects env_with_sigs p in
  let heap_errors = heap_alloc_errors p @ proof_rule_errors env_with_sigs p in
  (* Multi-error accumulation: for TopFun use the accumulating variant
   * to collect ALL body errors. For other decls, the single-error
   * variant is fine (their checks are smaller). *)
  (* A lambda with a block body, or given to `by`, is lifted to a function: its
     unannotated parameters have their unknowns in the signature the bodies read
     and in the body of the function. What leaves the checker keeps the lifted
     signature as it was written. *)
  let lifted_with_unknowns (fn : fun_decl) : fun_decl =
    if not (is_lifted_lambda fn.fn_name) then fn
    else
      { fn with fn_params = List.map (fun q ->
            if is_placeholder_ty q.param_ty
            then { q with param_ty = Ty_subst.lambda_unknown q.param_name fn.fn_loc }
            else q) fn.fn_params } in
  let env_of_bodies = List.fold_left (fun env td ->
      match td with
      | TopFun fn when is_lifted_lambda fn.fn_name ->
          (match Tyenv.lookup_fun env fn.fn_name with
           | Some fs ->
               let fn' = lifted_with_unknowns fn in
               Tyenv.add_fun env fn.fn_name
                 { fs with fs_params = List.map (fun q -> (q.param_name, q.param_ty)) fn'.fn_params }
           | None -> env)
      | _ -> env) env_with_sigs p in
  let errors = List.fold_left
    (fun errs td ->
       match td with
       | TopFun fn ->
           let fn_errs = check_fun_decl_accum env_of_bodies ctx (lifted_with_unknowns fn) in
           let fn_errs = if fn_errs = [] then descent_errors env_of_bodies ctx fn else fn_errs in
           List.rev_append (List.rev fn_errs) errs
       | _ ->
           match check_decl env_of_bodies ctx td with
           | Ok () -> errs
           | Error e -> e :: errs)
    [] p
  in
  mob_escaping := Call_graph.escaping p;
  let errors = List.rev_append (mob_flow_errors ()) errors in
  (* the verdict on what the whole program left open *)
  let errors =
    if errors <> [] then errors else
    Hashtbl.fold (fun _ lu acc ->
        if lu.lu_solution <> None then acc
        else (lu.lu_loc, lu.lu_param, lu.lu_call) :: acc) lambda_unknowns []
    |> List.sort compare
    |> List.rev_map (fun (loc, param, call) ->
         { err_loc = loc; err_code = Error_codes.Type_check; err_msg =
             match call with
             | Some f when param = "" -> Printf.sprintf
                 "the result of %s: neither its body nor its uses give it a type: \
                  annotate the result" f
             | Some f -> Printf.sprintf
                 "ambiguous call of %s: neither its arguments nor the use of its result \
                  fix its type parameter %s: annotate the type where the value is used"
                 f param
             | None -> Printf.sprintf
                 "lambda parameter %s: neither the expected type of the lambda nor a \
                  use of the parameter gives it a type: annotate the parameter"
                 param }) in
  (* the `+` of a lambda whose parameter turned out to be text *)
  List.iter (fun (loc, t) ->
      match deref_lambda_unknown t with
      | TyPrim "text" | TyUser "Text" -> record_text_concat loc
      | t when face_carrier t = Some "text" -> record_text_concat loc
      | _ -> ()) !pending_text_concat;
  { cr_env = env_with_sigs;
    cr_errors = List.rev errors @ heap_errors; }

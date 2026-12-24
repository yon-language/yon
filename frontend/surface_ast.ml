(* SPDX-License-Identifier: AGPL-3.0-only *)
(* Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com> *)
(* surface_ast.ml — abstract syntax tree of surface Yon.
 *
 * This is the AST produced by the parser. It is distinct from the
 * Yon Core AST (in ast.ml) which is the target of desugaring.
 *
 * The structure follows the grammar in parser.mly
 * closely. Each grammar nonterminal has a corresponding type here.
 *)

(* Source location for error reporting and diagnostics. *)

type dim =
  | DI0
  | DI1
  | DIVar of string

type location = {
  start_line : int;
  start_col : int;
  end_line : int;
  end_col : int;
  file : string;      (* originating file (from Lexing.pos_fname); "" if unknown *)
}

let dummy_loc = { start_line = 0; start_col = 0; end_line = 0; end_col = 0; file = "" }

(* Compile-time membership table (same pattern as stage_forces): the
   tycheck registers here every for-every whose collection types as a
   STREAM, keyed by source position; the desugar consults it to choose
   the drain lowering over the list walk. *)
let stream_foreach_table : (int * int, unit) Hashtbl.t = Hashtbl.create 16

(* Same mechanism for the stream METHOD calls (s.fold):
   sites whose receiver types as a stream take the drain lowering. *)
let stream_method_table : (int * int, unit) Hashtbl.t = Hashtbl.create 16

(* Wire subscription sites, registered by the tycheck for the desugar:
   awaits sites carry (space, producer selector, channel id); stream
   field sites just the membership. *)
let awaits_site_table : (int * int, string * int * int * int) Hashtbl.t = Hashtbl.create 16
let substream_site_table : (int * int, int) Hashtbl.t = Hashtbl.create 16
(* The type root a subscription awaits, at its awaits site and at its .stream
   site: the consumer's own type of the element. *)
let wire_elem_roots : (string * int * int, int64) Hashtbl.t = Hashtbl.create 16
(* The producers of the program: function name -> the type root of its wire's
   element and whether the element is a place (carried as frames). *)
let producer_roots : (string, int64 * bool) Hashtbl.t = Hashtbl.create 8
(* The types the wires of the program carry: type root -> its kind (the
   kinds of the runtime) and the roots of its parts. *)
let wire_types : (int64, int * int64 list) Hashtbl.t = Hashtbl.create 16
(* The places a wire may carry where another is declared: (root of the
   declared place, root of a sub-object of it, `this <`). A value crosses
   with the root its section carries, and the receiver accepts it where the
   declared one was awaited only when this table says the one is under the
   other. *)
let wire_subs : (int64 * int64, unit) Hashtbl.t = Hashtbl.create 8
(* The signatures of calls between processes, as the runtime reads them:
   [signature root; n; result root; result framed; (arg root; arg framed)...].
   rpc_sigs: the caller's, by (Space, operation selector); op_sigs: this
   program's operations, by function name. *)
let rpc_sigs : (string * int, int64 list) Hashtbl.t = Hashtbl.create 8
(* the bare name of each operation a caller calls, by (Space, selector): with
   its signature it is the description the session compares *)
let rpc_names : (string * int, string) Hashtbl.t = Hashtbl.create 8
(* the names of the funs the parser lifts out of an inline lambda: the compiler's, not the user's *)
let lifted_lambdas : (string, unit) Hashtbl.t = Hashtbl.create 16
let op_sigs : (string, int64 list) Hashtbl.t = Hashtbl.create 16
(* The calls from a function of one Space into a function of another Space of
   the same program: (caller, callee) -> the callee's Space, then the root and
   the framing (1 = copied by the codec, 0 = a scalar, passed as is) of the
   result and of each argument. *)
let cross_calls : (string * string, string * (int64 * bool) * (int64 * bool) list) Hashtbl.t =
  Hashtbl.create 8
(* The Spaces with state that survives a call: their code keeps something in a
   runtime registry (a stream, a pool) past the call. Every other Space is
   stateless, and each call into it is a region of its own (with a declared
   fold a Space has state too; the emitter adds those). *)
let stateful_spaces : (string, unit) Hashtbl.t = Hashtbl.create 8

(* Method resolution: a call `s.area()` parses to `area(s)`; when `area` is an
   overloaded method the tycheck resolves it to the receiver-qualified name
   (`Square__area`) by the receiver's type, and records it here keyed by the
   call site. The desugar reads it when lowering the call, so the resolved
   (name-only) target flows to emit. Yoneda: an arrow is indexed by its
   domain object; this carries that index from checking to code. *)
let method_resolutions : (int * int, string) Hashtbl.t = Hashtbl.create 64

(* Value-level identity injection (mono) at call boundaries: an arm PLACE's
   section is usable where its union is expected, and the cast is identity on
   the handle (topos.subtype_cast lowers to identity). Filled by the desugar
   (arm place name -> the union's ind-section MLIR type); consulted by emit's
   is_section_subtype. Bare-constructor arms and synthetic payload arms never
   enter (no sections of theirs exist). A relation: an arm place listed by
   several unions has one binding per union (Hashtbl.add, read with
   find_all). *)
let union_arm_upcasts : (string, string) Hashtbl.t = Hashtbl.create 16

(* Fusion places (prelude): place name -> primitive code it IS the face of
   (`place Number carried by number`). Filled at registration; consulted by
   type equality (Number = number), desugar (TyUser fused -> prim), and the
   literal/point bridge (Boolean's tt/ff <-> true/false). *)
let fusion_places : (string, string) Hashtbl.t = Hashtbl.create 8
(* inverse: prim code -> fusion place name *)
let fusion_of_prim : (string, string) Hashtbl.t = Hashtbl.create 8

(* Places whose representation is internal (`internal place P carried by <prim>`):
   P is carried as <prim> at runtime and is an abstract type everywhere else.
   The sites of their declarations (file, line, column) as the parser saw
   them, and the faces themselves, name -> prim, filled at registration;
   consulted by the lowering (TyUser P -> its carrier) and the lattice-slot
   rule, never by type equality. *)
let internal_carrier_sites : (string * int * int, unit) Hashtbl.t = Hashtbl.create 4

(* The `is given` declarations, by provenance: qualified name -> the site
   (file, line, column) of the declaration the checker verified. A primitive
   binds to such a declaration, never to a name alone: a name with a body in
   its declaration is not here, so no rewrite aimed at a primitive reaches it. *)
let given_decls : (string, string * int * int) Hashtbl.t = Hashtbl.create 64

(* The Space of each user source file: file path -> Space (its directory under
   the root, "" for the root itself). Prelude files are not here: the prelude
   is a library, not a Space a value lives in. A call from a function of one
   Space into a function of another crosses the boundary between them. *)
let user_file_space : (string, string) Hashtbl.t = Hashtbl.create 16
let internal_faces : (string, string) Hashtbl.t = Hashtbl.create 4
(* The places declared `is algebra`, and the algebras each place uses
   (`uses algebra A, B`), by the name of the place. *)
let algebra_places : (string, unit) Hashtbl.t = Hashtbl.create 8
let place_algebras : (string, string list) Hashtbl.t = Hashtbl.create 8
(* An operator written on a value of a place that an algebra gives it
   (`a + b` on a Word64, by Additive's `as "+"`): the site, by its full span,
   and the fun it calls. *)
(* The carrier each instance is a model on (`carried by C` in its header):
   algebra -> (carrier, declared an axiom, site). *)
let carrier_models : (string, (string * bool * location) list) Hashtbl.t = Hashtbl.create 8
(* The algebras written `is algebra`: the roots, signatures below no algebra. *)
let algebra_written : (string, unit) Hashtbl.t = Hashtbl.create 8
(* The carrier in the header of each place: (carrier, declared `is given`, site). *)
let carrier_headers : (string, string * bool * location) Hashtbl.t = Hashtbl.create 16

(* A place `this <` an algebra is an algebra, a subobject of its models: the
   algebras are the roots written `is algebra` and every place below one. An
   heir with its carrier in its header is an instance, a model of itself on
   that carrier. *)
let deduce_algebras (heirs : (string * string) list) : unit =
  let rec go () =
    let grew = List.fold_left (fun grew (p, above) ->
        if Hashtbl.mem algebra_places above && not (Hashtbl.mem algebra_places p) then begin
          Hashtbl.replace algebra_places p ();
          (match Hashtbl.find_opt carrier_headers p with
           | Some h -> Hashtbl.replace carrier_models p [h]
           | None -> ());
          true
        end else grew) false heirs in
    if grew then go () in
  go ()
let algebra_op_sites : (string * int * int * int * int, string) Hashtbl.t = Hashtbl.create 16
(* The house whose funs are being checked. Inside the house of a place
   `internal place P carried by <carrier>` the place is its carrier, in both directions;
   outside it the place is abstract (the rule of the abstract type). *)
let open_house : string option ref = ref None
(* The place of the prelude a carrier represents (Int64, represented by i64):
   its values convert through the representation everywhere. Every other place
   on that carrier, the program's and the instances of an algebra, converts
   through it only inside its house. *)
let face_owner (u : string) : bool =
  match Hashtbl.find_opt fusion_places u with
  | Some p -> Hashtbl.find_opt fusion_of_prim p = Some u
  | None -> false

(* Whether t, inside the open house, converts through the carrier p of that
   house's place: a place that is not the place of the prelude for its carrier,
   internal or not, converts in its house only. *)
let in_house_carrier (u : string) : string option =
  match !open_house with
  | Some h when h = u ->
      (match Hashtbl.find_opt internal_faces u with
       | Some p -> Some p
       | None -> if face_owner u then None else Hashtbl.find_opt fusion_places u)
  | _ -> None

(* The faces the language fuses to their primitive codes: a capitalized face
   and its code are one object, as a type (the parser) and as a code (a type
   named in a term). *)
let prim_of_face (name : string) : string option =
  match name with
  | "Number" -> Some "number"
  | "Text" -> Some "text"
  | "Boolean" -> Some "boolean"
  | "Omega" -> Some "proposition"
  | "Unit" -> Some "unit"
  | _ -> None
(* Integer arithmetic sites: `/` and `%` on INTEGER-carrier operands diverge
   from the f64 operators (divsi truncates, divf does not) — the tycheck,
   which knows the operand types, records the site here; desugar consumes it
   and routes the op to __idiv/__imod. Keyed by SITE, never by name. *)
(* keyed by the FULL span (start AND end): nested binops share the left
   corner (`x % 2 + f(x / 2)` — the + and the % start at the same column),
   so a start-only key collapses distinct sites. Fifth occurrence of the
   rule: no table keyed without the (complete) site. *)
let int_arith_sites : (string * int * int * int * int, string) Hashtbl.t =
  Hashtbl.create 16
(* integral literals the tycheck admitted at Int64: they lower to an i64
   constant, never to a double converted afterwards. Keyed by the full span. *)
let int64_literal_sites : (string * int * int * int * int, unit) Hashtbl.t =
  Hashtbl.create 16
(* the digits of every integral literal, as written, by the position where
   it starts: a literal is a double only where it is a Number; at Int64 it
   is the exact integer these digits name, past 2^53 too *)
(* The reading `p.start` or `p.end` of a path p: the field is an end of the interval, which the
   checker reads off the type of p. *)
(* The reads `e.fst`, `e.snd` where e is a point of a place with a field of that name, by span. *)
let part_field_sites : (string * int * int * int * int, unit) Hashtbl.t = Hashtbl.create 8
let path_end_sites : (string * int * int * int * int, unit) Hashtbl.t = Hashtbl.create 32

let exact_int_literals : (string * int * int, string) Hashtbl.t = Hashtbl.create 64

(* Below 2^53 in absolute value a double names one integer; from there on it is the rounding of
   several. *)
let names_one_integer (v : float) : bool =
  Float.is_integer v && Float.abs v < 9007199254740992.0

(* The Int64 a literal is: the one its digits name, or the one its double names where it has no
   digits of its own (the compiler made it). A literal folded from two keeps the place of the left
   one, so the digits count only where they give its value. *)
let int64_of_literal (v : float) (l : location) : Int64.t option =
  match Hashtbl.find_opt exact_int_literals (l.file, l.start_line, l.start_col) with
  | Some d when float_of_string_opt d = Some v -> Int64.of_string_opt d
  | _ -> if names_one_integer v then Some (Int64.of_float v) else None
(* points of FUSED coproducts -> their literal value ("tt" -> true, "ff" ->
   false, "star" -> unit): a fused place's arms never build spines — the
   carrier already has canonical values, the arms are their declared NAMES. *)
let fused_points : (string, [ `Bool of bool | `Unit ]) Hashtbl.t = Hashtbl.create 8
(* match sites whose SCRUTINEE tycheck resolved to a fused prim (boolean):
   only those lower to __if_expr — a user coproduct that happens to reuse the
   arm names tt/ff keeps its spine elimination. Keyed like bare_point_sites. *)
let fused_elim_sites : (string * int * int, unit) Hashtbl.t = Hashtbl.create 8

(* `on error E`: return sites where the checker proved the
   expression inhabits ONE ARM of the coproduct T + E and desugar must wrap
   it in that arm's injection. Keyed by the whole span: an expression and its
   first operand start at the same place (the ledger rule), value = arm
   index (0 = success, 1 = error). Value: (the key of the coproduct, as
   sum_key names it, the arm). *)
let return_inject_sites : (string * int * int * int * int, string * string) Hashtbl.t = Hashtbl.create 16


(* arrows DECLARED IN THE PRELUDE (qualified names, post-qualify_homes).
   Two consumers: emit TREE-SHAKES them (a program carries only what it
   reaches — the library is large and universal, the binary is not), and the
   dispatch table EXCLUDES them (the wire namespace belongs to user spaces;
   a prelude bare name in every table would collide with any user arrow). *)
let prelude_arrow_names : (string, unit) Hashtbl.t = Hashtbl.create 64
(* UNFUSED prelude places (Error, DomainError): declared normally, but the
   emitter keeps them ON USE only — same shake philosophy as the arrows. *)
let prelude_place_names : (string, unit) Hashtbl.t = Hashtbl.create 8

(* The prelude package's WORLDS (Num, Txt, Logic, Err): they ride into every
   compilation but are IMPLICIT — the user-facing world-inference heuristics
   (unique-world above all) must not see them, or a bare file with one user
   world stops inferring. Filled by the loaders when the prelude wm rides in. *)
let prelude_world_names : (string, unit) Hashtbl.t = Hashtbl.create 8

(* The numeric tower's DEFAULT world: bare `Int`/`Number` in user code mean
   the 64-bit site: 64-bit Number is the language default. The 32-bit twins
   exist in Num32 and are reached through their own site; on a same-name
   collision between prelude worlds, the default world's entry wins every
   bare-name table. *)
let prelude_default_world = "Num64"

(* Compilation mode: does the USER compilation carry a manifest (yon.toml)?
   Set by both loaders at entry. Phase 3 of world inference enforces
   "no place without a world" ONLY under a manifest: a project must declare
   its worlds; a BARE file (Yon0, the selfhost substrate) has no world
   machinery at all and keeps the historic behavior. *)
let user_manifest_present : bool ref = ref false

(* The prelude package's spaces and topoi are recognized BY SITE (their
   decl's loc.file lives under prelude/), never by name: a user space named
   `text` is a different site and keeps its own runtime behavior. *)
let loc_in_prelude (loc : location) : bool =
  let f = loc.file and sub = "prelude/" in
  let ls = String.length sub and lf = String.length f in
  let rec go i = i + ls <= lf && (String.sub f i ls = sub || go (i + 1)) in
  go 0

(* The containment rule: loc-keyed home of the
   NON-fun arrows hoisted from a place body — (file, start_line, start_col)
   of the arrow decl -> house name. fun rides fn_home; the other seven forms
   ride the SITE (never the name: two arrows may share a name across houses). *)
let arrow_home_sites : (string * int * int, string) Hashtbl.t = Hashtbl.create 64

(* The reconstruction house: where the arrow was written, for every form and
   ogni casa, Entry inclusa. Distinta da arrow_home_sites (che serve al
   contenimento e ne esclude Entry, perché Entry è esente dalla regola) e
   da fn_home (che serve al naming e per Entry resta None, perché Entry non
   dà il nome). Qui il fatto è solo topografico: il formatter deve
   ristampare le frecce DENTRO la casa che le ospitava — sollevarle a
   column zero would produce a file the containment stone forbids. *)
let arrow_written_in : (string * int * int, string) Hashtbl.t = Hashtbl.create 64

(* Bare nullary points: `tt` in expression position IS the unique point of
   its terminal arm (the name denotes the point — no constructor call). The
   tycheck resolves the name (scope-aware: locals shadow) and records the
   site; the desugar lowers it to the arm's spine leaf. *)
(* value: (point name, OWNING sum name) — the sum is recorded so desugar can
   tell a fused coproduct's point (a literal) from an ordinary spine leaf,
   scoped exactly as tycheck resolved it (a user Bool's tt is NOT the prelude
   Boolean's tt). *)
let bare_point_sites : (string * int * int, string * string) Hashtbl.t = Hashtbl.create 32

(* `mut c := e`: the sites (file, line, column of the statement) of the
   bindings declared as cells. A write `c <- e` is legal only to a name whose
   binding in scope is one of them. Filled by the parser. *)
let mut_sites : (string * int * int, unit) Hashtbl.t = Hashtbl.create 32

(* An arm belongs to EVERY coproduct that lists it: the injection is an arrow
   of the sum, not of the arm (Harper ch. 11), so `Absent` is one name for two
   arrows, into Decision and into Lookup. The name alone does not say which
   sum a use builds or takes apart; the tycheck records it site by site:
   (file, line, col) of a `hit(arm, ..)` or of a `match` -> the coproduct it
   resolved. A bare point rides bare_point_sites, which already carries it. *)
let arm_coproduct_sites : (string * int * int, string) Hashtbl.t = Hashtbl.create 32

(* The arrows, by site and name: the transport along a bridge ↦, the injection ↪. *)
type arrow_kind = Apply | Inject
let arrow_sites : (string * int * int * string, arrow_kind) Hashtbl.t = Hashtbl.create 32
let arm_call_sites : (string * int * int * string, unit) Hashtbl.t = Hashtbl.create 32
(* a name, or an application, that is a cell of a place, by site *)
let cell_sites : (string * int * int * string, unit) Hashtbl.t = Hashtbl.create 16

(* A nullary fun or operation, named without (), by site and name; the funs declared
   without (), by the site of the declaration; the operations with no parameters. *)
let bare_nullary_sites : (string * int * int * string, unit) Hashtbl.t = Hashtbl.create 64
let bare_nullary_decls : (string * int * int, unit) Hashtbl.t = Hashtbl.create 64
let nullary_operations : (string, unit) Hashtbl.t = Hashtbl.create 16

(* The field read on a coproduct at a site, with the arms that give it: the
   read is the copairing of the projections of the arms. *)
let union_field_sites : (string * int * int, string list) Hashtbl.t = Hashtbl.create 16
(* the qualified forms `C.arm` and `C.arm(..)`: site -> (coproduct, arm). The
   desugar lowers them as the injection of the arm into C. *)
let qualified_arm_sites : (string * int * int, string * string) Hashtbl.t = Hashtbl.create 16

(* ─── Type expressions ─────────────────────────────────────────────── *)

(* Types in Yon surface — covers first-order schema types plus
 * universe hierarchy and dependent constructors for HoTT.
 *
 * Universe levels are Russell-predicative: Type_n : Type_{n+1}.
 * No Type : Type (which would yield Girard's paradox).
 *
 * Cumulativity: Type_n <: Type_{n+1}, so any term of type Type_n
 * can be used where Type_{n+1} is expected.
 *
 * The Pi (dependent function), Sigma (dependent pair), and Id (path
 * equality) constructors expose HoTT-level dependent types in the
 * surface syntax. A non-dependent arrow A -> B is sugar for
 * Pi(_:A). B (TyPi with unused binder).
 *)
type ty =
  | TyPrim of string                                  (* text, number, boolean, money, etc. *)
  | TyPrimIn of string * string list                  (* "money in EUR, USD" *)
  | TySum of variant list                             (* "EUR | USD | JPY" *)
  | TySumIn of variant list * string list             (* "(...) in W" *)
  | TyMap of ty * ty                                  (* "map of K to V" *)
  | TyChannel of ty                                  (* Wire<T>: a channel of T *)
  | TyWire of string                                  (* the handle of "wire to Space"; carries the Space name *)
  | TySubscription of string * ty                     (* the handle of w.awaits(f); carries the Space name and the stream element type *)
  | TyUser of string                                  (* user-defined place name *)
  | TyApp of string * ty list                         (* type application: Box<number>, HashMap<text, number> *)
  | TyVar of string                                   (* type variable (generic binder) *)
  | TyMetaVar of int                                  (* HM fresh tyvar alpha_N *)
  | TyUniverse of int                                 (* Type_n : universe of level n *)
  | TyPi of string * ty * ty                          (* Pi(x:A). B(x) — dependent function *)
  | TySigma of string * ty * ty                       (* Sigma(x:A). B(x) — dependent pair *)
  | TyId of ty * ty_term * ty_term                    (* Id_A(a, b) — identity / path type *)
  | TyPathP of (string * ty) * ty_term * ty_term      (* PathP (<i> A) x y : dependent path; i binds in A, endpoints are terms *)
  | TyEl of ty_term                                   (* El(c): c is the CaTT code-index (derived El) *)
  (* The Heyt-int type, parametric in the number of trits. Each "trit" is
   * {Present, Absent, Unknown}. Surface syntax: heyt_int<N> with N trits.
   * MLIR lowering: tuple<i64, i64> = (value, mask). Intuitionistic bit-by-bit
   * operations: &?, |?, ^?, ~? *)
  | TyHeytInt of int                                  (* heyt_int<N>: N trit *)
  (* A first-class function type, for higher-order functions. Surface syntax
     "T -> U", curried for several arguments (T -> U -> V is
     TyArrow (T, TyArrow (U, V))). Lowered to an LLVM function pointer. *)
  | TyArrow of ty * ty
  (* A first-class move handle, a cross-world map. Surface syntax
     "move from W1 to W2". Lets a move be passed as a parameter:
     fun apply_m(m: move from EU to Reporting, x: Trade) { ... }.
     None is a wildcard (for HM inference). *)
  | TyMoveHandle of string option * string option
  (* A first-class reduction handle, the algebra that interprets the
     operations of a place P. Surface syntax "reduction of P". Lets a reduction
     be passed in: fun run(r: reduction of Output, ...) { with r { ... } }.
     None is a wildcard. *)
  | TyReductionHandle of string option
  (* A first-class morph handle, cross-space transport realized by a natural
     transformation. Surface syntax "morph from S1 to S2". Lets a morph be
     passed as a parameter. None is a wildcard. *)
  | TyMorphHandle of string option * string option

(* A "ty_term" is a placeholder for an expression appearing inside a
 * type (e.g., the endpoints of Id_A(a,b)). At surface level, we keep
 * this as the expression AST (which we'll define below); we forward-
 * reference it here via abstraction over expr. *)
and ty_term = TyTermExpr of expr                     (* a Surface term-tree appearing inside a type (Tarski code) *)

and variant = {
  v_name : string;
  v_args : ty list;
}

and match_pat =
  | PatVars of string list                (* positional binders (legacy) *)
  | PatWitness of string                  (* `Place as w`: classify-and-bind —
                                             the WHOLE section as witness (the
                                             classifier's answer, not a
                                             constructor unpacking). Coexists
                                             with field patterns: witness =
                                             the object, fields = the pieces *)
  | PatFields of (string * string) list   (* (field, bound name); `head` alone
                                             binds as itself, `head as h` as h *)

(* No channel back-pressure modifiers (buffer/drop): they would be parsed and
   never consumed, so a channel type is just `Wire<T>` (TyChannel of ty). *)

(* ─── Expressions ──────────────────────────────────────────────────── *)

and literal =
  | LitNumber of float
  | LitString of string
  | LitBool of bool
  | LitDuration of float * string                     (* "100 ms", "5 s" *)
  | LitCurrency of float * string                     (* "10.50 EUR" *)
  | LitHeytPresent                                    (* present as value *)
  | LitHeytAbsent                                     (* absent as value *)
  | LitHeytUnknown                                    (* unknown as value *)

and binop =
  | OpAdd | OpSub | OpMul | OpDiv | OpMod
  | OpLt | OpGt | OpLeq | OpGeq | OpEq | OpNeq
  | OpAnd | OpOr

and expr =
  | ELit of literal * location
  | EVar of string * location
  | EField of expr * string * location                (* "obj.field" *)
  | ECall of string * expr list * location            (* "f(a, b, c)" *)
  | EApp of expr * expr list * location               (* general application: head is an expr (a name, a lambda, ...) applied to args *)
  | EHITElim of expr * (string * match_pat * expr) list * expr * location
      (* one eliminator, two branch spellings during the transition:
         PatVars   — legacy positional `Cons(h, t)` (dies with the parens);
         PatFields — the co-mediatrice `Cons { head tail }` / `{ head as h }`:
         field names bind projections BY NAME (resolved to positions where
         the arm's field order is known — tycheck/desugar), the mirror of
         the mediatrice literal `Cons ⟨ head 5 tail rest ⟩`. *)
  | EPathApp of expr * dim * location
  | EPathAbs of string * expr * location              (* walk i => e : path abstraction <i> e *)
  | EHITConstr of string * expr list * location       (* hit(base), hit(loop), hit(merid, a): HIT constructor *)
  | EWireTo of string * location                      (* "wire to Space": open the transport toward a Space *)
  | EProduce of stmt list * location                  (* "produce { ... }" as an expression: the value is the stream id *)
  | ESpawn of expr option * stmt list * location      (* "spawn { ... }" / "spawn in N parallel { ... }": value is the collection stream; None = single replica, Some e = e replicas *)
  | ENew of string * field_assignment list * location (* "new Place { field1 e1, ... }" *)
  | ENewIn of string * string * field_assignment list * location  (* retired: `new P in Space` removed (a place's space is its filesystem directory); constructor kept for exhaustive matches, no longer produced *)
  | EBinop of binop * expr * expr * location
  | EParen of expr * location
  | EAll of string * condition * location             (* no surface form produces it (`all P where cond` is not in the grammar); kept for exhaustive matches *)
  | EIn of expr * string * location                   (* "e in Context" *)
  (* HoTT-level term constructors *)
  | ERefl of expr * location                          (* refl(t) *)
  | EPathBack of expr * location                      (* back p: the inverse of a path *)
  | EPathThrough of expr * expr * location            (* p through f: the action of f on p *)
  | EPair of expr * expr * location                   (* (a, b) *)
  | EFst of expr * location                           (* p.fst *)
  | ESnd of expr * location                           (* snd(p) *)
  | EJ of expr * expr * expr * location               (* ind_path(C, d, p) *)
    (* Unary boolean/Heyting not. Type check: bool -> bool, Heyt -> Heyt.
   * Lowered to an MLIR xor with true for booleans. *)
  | ENot of expr * location
  (* `escape e`: e is a value of S + E, bound at the site (the bind of the
     monad (-) + E'); the checker records the site on e, the desugar reads e *)
  | EEscape of expr * location
  (* if/then/else as an EXPRESSION.
   * Tycheck: T_cond=bool, T_then=T_else=T_result.
   * Lowered to scf.if with scf.yield of the value. *)
  | EIfThenElse of expr * expr * expr * location
  (* An inline lambda as an expression. Syntax `fun(x: T) => expr` or
     `fun(x) => expr` (with HM inference on x). The body is a single expression,
     no statements and no return. Lowered to a synthetic top-level function
     __lam_<N>. *)
  | ELam of (string * ty) list * expr * location
  (* The inline reduction, `reduction(acc: T, x: U) => expr of P`: it has type
     `reduction of P`, and a plain `fun(x) => ...` is not accepted in its place. Lowered by
     lifting to a function, __reduction_inline_<N>. *)
  | EReductionLam of (string * ty) list * expr * string * location
  (* params, body_expr, of_place, loc *)
  (* Handle composition. `compose h1 with h2` produces a composed handle. The
     direction reads left to right: "apply h1, then h2", which categorically is
     h2 o h1. Polymorphic over the handle types:
   * - compose <fun> with <fun>          -> fun
   * - compose <move from P to Q> with <move from Q to R>   -> move from P to R
   * - compose <morph from S1 to S2> with <morph from S2 to S3>  -> morph from S1 to S3
   * - compose <reduction of P> with <fun> -> reduction of P (post-compose) *)
  | EComposeWith of expr * expr * location
  (* h1, h2, loc — semantics: result(x) = h2(h1(x)) *)

and field_assignment = {
  fa_name : string;
  fa_value : expr;
  fa_loc : location;
}

(* a condition is an expression of type Boolean; `e is p` is one of them, written
   ECall ("__is", [e; p]), and `e is not p` its negation *)
and condition = expr

(* ─── Statements ───────────────────────────────────────────────────── *)

and stmt =
  | SLet of string * expr * location                  (* "x := e", or "mut x := e" (its site in mut_sites) *)
  | SAssignHolds of lvalue * expr * location          (* internal: no surface form *)
  | SAssignBecomes of lvalue * expr * location        (* "c <- e" (c a cell), or "x.f <- e" (refused: sections are immutable) *)
  | SReturn of expr * location
  | SCall of string * expr list * location            (* function call as statement *)
  | SNew of string * field_assignment list * location (* "new P { ... }" *)
  | SNewIn of string * string * field_assignment list * location  (* retired: `new P in Space` removed (space = filesystem directory); constructor kept for exhaustive matches, no longer produced *)
  | SWhen of condition * stmt list *
             (condition * stmt list) list *           (* additional "when" branches *)
             stmt list option *                        (* optional "otherwise" *)
             location
  | SForEvery of string * expr * stmt list * location
  | SForever of stmt list * location
  | SScope of stmt list * expr * location             (* "scope { ... }" *)
  | SProduce of stmt list * location                  (* "produce { ... }" *)
  | SEmit of expr * location
    (* "emit E": E goes to the nearest produce or spawn that encloses it *)
  | SForces of string * condition * stmt list * location
    (* Forcing semantics. "forces <stage> <cond> { body }" runs body only if
     * the stage `stage` forces (|-) the condition `cond` in the Kripke-Joyal
     * sense. The stage is the name bound to a place or to a current
     * observation situation. *)
  (* Explicit loops.
   * iter N do { body }: bounded, always terminates. Lowered to scf.for.
   * while cond do { body }: general. Lowered to scf.while. *)
  | SIter of expr * stmt list * location
  | SWhile of expr * stmt list * location
  | SDrop of string * location
    (* "drop X": reclaim Space X at this point. The checker proves no arc toward
     * X is reachable downstream (Space_liveness.downstream_arcs); an arc to X
     * after the drop is a compile error. X is a Space name, unambiguous from the
     * communication graph. *)

and lvalue =
  | LVar of string
  | LField of string * string                         (* "obj.field" *)

(* The blocks of statements a statement holds, every form at once: a pass
   that has to look inside every block walks this, and a new form of
   statement fails to compile here until it says what it holds, so no pass
   forgets it. *)
let sub_stmts (s : stmt) : stmt list list =
  match s with
  | SWhen (_, body, alts, otherwise, _) ->
      body :: List.map snd alts
      @ (match otherwise with Some o -> [o] | None -> [])
  | SForEvery (_, _, body, _)
  | SForever (body, _) | SScope (body, _, _) | SProduce (body, _)
  | SForces (_, _, body, _) | SIter (_, body, _) | SWhile (_, body, _) ->
      [body]
  | SLet _ | SAssignHolds _ | SAssignBecomes _ | SReturn _ | SCall _
  | SNew _ | SNewIn _ | SEmit _ | SDrop _ -> []

(* The expressions a statement holds directly, every form at once (its
   blocks are sub_stmts). *)
let stmt_exprs (s : stmt) : expr list =
  match s with
  | SLet (_, e, _) | SAssignHolds (_, e, _) | SAssignBecomes (_, e, _)
  | SReturn (e, _) | SEmit (e, _) -> [e]
  | SCall (_, args, _) -> args
  | SNew (_, fas, _) | SNewIn (_, _, fas, _) -> List.map (fun fa -> fa.fa_value) fas
  | SWhen (c, _, alts, _, _) -> c :: List.map fst alts
  | SForEvery (_, e, _, _) | SIter (e, _, _)
  | SWhile (e, _, _) | SScope (_, e, _) -> [e]
  | SForces (_, c, _, _) -> [c]
  | SForever _ | SProduce _ | SDrop _ -> []

(* The expressions an expression holds, and the blocks of statements it holds
   (a producer, a spawn), every form at once. *)
let sub_exprs (e : expr) : expr list * stmt list list =
  match e with
  | ELit _ | EVar _ | EWireTo _ -> ([], [])
  | EField (a, _, _) | EPathApp (a, _, _) | EPathAbs (_, a, _) | EParen (a, _)
  | EIn (a, _, _) | ERefl (a, _) | EPathBack (a, _) | EFst (a, _) | ESnd (a, _)
  | ENot (a, _) | EEscape (a, _) | ELam (_, a, _)
  | EReductionLam (_, a, _, _) -> ([a], [])
  | ECall (_, args, _) | EHITConstr (_, args, _) -> (args, [])
  | EApp (f, args, _) -> (f :: args, [])
  | EHITElim (c, bs, x, _) -> (c :: x :: List.map (fun (_, _, b) -> b) bs, [])
  | EProduce (b, _) -> ([], [b])
  | ESpawn (n, b, _) -> ((match n with Some n -> [n] | None -> []), [b])
  | ENew (_, fas, _) | ENewIn (_, _, fas, _) -> (List.map (fun fa -> fa.fa_value) fas, [])
  | EBinop (_, a, b, _) | EPair (a, b, _) | EPathThrough (a, b, _) | EComposeWith (a, b, _) -> ([a; b], [])
  | EAll (_, c, _) -> ([c], [])
  | EJ (a, b, c, _) | EIfThenElse (a, b, c, _) -> ([a; b; c], [])

(* The FACE name of a type (prelude spelling) — used to name the success arm
   of an error coproduct. *)
let face_name_of_ty (t : ty) : string =
  match t with
  | TyPrim "number" -> "Number" | TyPrim "text" -> "Text"
  | TyPrim "boolean" -> "Boolean" | TyPrim "unit" -> "Unit"
  | TyUser n -> n
  | TyPrim p -> p
  | _ -> "Value"

(* The key of a coproduct in the tables keyed by (coproduct, arm): its name
   for a named coproduct, the sequence of its arm names for an anonymous sum
   (an inline `A | B`, the error coproduct T + E), which has no name. *)
let anon_sum_key (vs : variant list) : string =
  "(" ^ String.concat " :U " (List.map (fun v -> v.v_name) vs) ^ ")"

(* `on error E` with declared return T: the coproduct T + E. ONE builder,
   shared by tycheck (registration, checking) and desugar (registry, spine):
   the two must agree on the arms or the tags diverge.
   DISJOINTNESS AUTHORITY: in this coproduct the SPINE TAG is the authority,
   not the content-address — an f64 success value in the child slot carries
   NO identity root (it is an immediate, not a section); the root travels
   only inside a section payload (the error arm). Anyone reading the spine
   expecting the root-in-payload invariant of sections: it does not apply to
   coproduct children that are primitives. *)
let error_sum_of ~(ret : ty) ~(err : string) : ty =
  TySum [ { v_name = face_name_of_ty ret; v_args = [ret] };
          { v_name = err; v_args = [TyUser err] } ]

(* The bind of the monad (-) + E', inside a fun that declares `on error E'`:
   an expression of the coproduct S + E (E <= E') read where S is wanted is
   bound, i.e. eliminated by the match that exists, its success arm going on
   with the rest and its error arm leaving the fun through E'. Keyed by the
   span of the expression. *)
type bind_site = {
  bs_ok_arm : string;        (* the success arm of S + E, named after S *)
  bs_ok_ty : ty;             (* S *)
  bs_err_arm : string;       (* E *)
  bs_coproduct : string;     (* the key of S + E *)
  bs_target : string;        (* E', the error the fun declares *)
}
let bind_sites : (string * int * int * int * int, bind_site) Hashtbl.t = Hashtbl.create 16
let bind_count = ref 0

(* A conditional (an `if`, a `match`) with a bind inside a branch: the branch
   cannot be hoisted, so the conditional itself is read in the monad. The
   value is the type the checker gave the conditional. Keyed by span. *)
let cond_bind_sites : (string * int * int * int * int, ty) Hashtbl.t = Hashtbl.create 16

let span_of (l : location) = (l.file, l.start_line, l.start_col, l.end_line, l.end_col)

(* A call the checker has read again: the fun it reaches, with the arguments
   that the model adds, by the full span of the call. *)
let elaborated_calls : (string * int * int * int * int, expr) Hashtbl.t = Hashtbl.create 8

(* Canonical NAME of a Tarski code term (for carrier lookup, pretty-printing,
 * El_<name> mangling). Simple codes are variables, exactly the old string;
 * applied codes (ECall / ERefl) get a readable synthesized name. *)
let rec ty_term_to_name (e : expr) : string =
  match e with
  | EVar (s, _) ->
      (* a fused face (Number) names the SAME code as its prim (number):
         one object, one canonical name — El_<name> mangling included *)
      (match Hashtbl.find_opt fusion_places s with
       | Some prim -> prim
       | None -> s)
  | EParen (e, _) -> ty_term_to_name e
  | ERefl (t, _) -> "stay " ^ ty_term_to_name t
  | EPathBack (t, _) -> "back " ^ ty_term_to_name t
  | EPathThrough (p, f, _) -> ty_term_to_name p ^ " through " ^ ty_term_to_name f
  (* a call read as the application of a field: the application *)
  | ECall (_, _, l) when (match Hashtbl.find_opt elaborated_calls (span_of l) with
                          | Some (EApp _) -> true | _ -> false) ->
      ty_term_to_name (Hashtbl.find elaborated_calls (span_of l))
  | ECall (f, args, _) ->
      f ^ "(" ^ String.concat "," (List.map ty_term_to_name args) ^ ")"
  | EField (o, f, _) -> ty_term_to_name o ^ "." ^ f
  (* e.f(x), a field that holds a fun applied: written as it is written *)
  | EApp ((EField _ as h), args, _) ->
      ty_term_to_name h ^ "(" ^ String.concat ", " (List.map ty_term_to_name args) ^ ")"
  | _ -> "_code"

(* ─── Declarations ─────────────────────────────────────────────────── *)

type param = {
  param_name : string;
  param_ty : ty;
}

type place_descriptor =
  | PdBy of string                                    (* "is by Identifier" *)
  | PdIdList of string list                           (* "is hello, world" *)
  | PdType of ty                                      (* "is text" *)

(* A simple place declaration inside a world: "Color is red, green, blue" *)
type world_place = {
  wp_name : string;
  wp_descriptor : place_descriptor;
  wp_loc : location;
}

(* The statement of a law (or a prop) in the symbols of mathematical logic:
   its quantifiers, in order, each binding a variable over the carrier, and
   the proposition they reach. *)
type quantifier = Forall | Exists
type law_statement = {
  ls_quants : (quantifier * string * ty) list;
  ls_body : expr;
}

type operation_decl = {
  op_name : string;
  op_symbol : string option;   (* `as "+"`: the operator that writes it *)
  op_params : param list;
  op_return : ty option;
  op_on_error : string option;      (* as fn_on_error, on a mediated arrow *)
  op_algebra : string option;  (* `uses algebra <Name>`: instantiates an
                            algebra from the certified catalog. The place's laws
                            are verified against the catalog. *)
  op_loc : location;
}

type field_decl = {
  fd_name : string;
  fd_ty : ty;
  fd_loc : location;
}

type field_or_op =
  | FoField of field_decl
  | FoOp of operation_decl
  | FoCell of cell_decl                               (* cell custom *)
  | FoLaw of string * law_statement option
                                (* `law <name>`, and its statement when it has
                                   one: `law commutative ∀a ∀b (a + b = b + a)` *)

(* An explicit cell declaration inside a place.
 *
 * By default 0-cells (fields) and 1-cells (operations) are implicit; an
 * explicit `cell` is needed for:
 *   - 1-cell path constructors (for HITs: loop, merid, glue)
 *   - 2-cells (homotopies between paths)
 *   - cells of dimension >= 3
 *
 * Syntax:
 *   cell <name> from <src> to <tgt>
 *
 * The declared cell has dimension dim(src) + 1 = dim(tgt) + 1.
 *)
and cell_decl = {
  cell_name : string;
  cell_src : expr;
  cell_tgt : expr;
  cell_loc : location;
}

(* One entry in a block place body. A data member (field/cell), a coproduct
   clause (`this > A :U B`, carrying the arms), or an arrow. Arrows are pushed
   to the top level as a side effect by the parser, so they carry no payload
   here. The parser splits these back into members and variants: a place with
   variants and no fields IS its coproduct object and lowers like a sum. *)
(* A canonical clause written as a BODY line: `over X`, `this < B` (the
   PcSubcontains clause), `on error E`. A clause also spelled in the header
   merges with the body line in the parser action; duplicates are rejected. *)
type place_clause =
  | PcSubcontains of string
  | PcOnError of string
  | PcCarriedBy of string * bool * location
                         (* in an algebra: `carried by C` — the carrier C is a
                            model, with the machine's operation for each
                            symbol; `is given` makes it an axiom *)

type place_body_item =
  | PbiMember of field_or_op
  | PbiVariants of variant list
  | PbiClause of place_clause
  | PbiArrow

type place_decl = {
  pd_name : string;
  pd_term_params : (string * ty) list;  (* those of pd_type_params that stand for a term, with its type *)
  pd_type_params : string list;     (* generic parameters: `place Box<T> { value T }` *)
  pd_fusion : string option;        (* `carried by <prim>`: the AXIOMATIC carrier — this place
                                       IS the declared face of that primitive code (the
                                       leaf of the carrier functor's recursion, not a
                                       bypass of it). Prelude-only in practice. *)
  pd_width : int option;            (* `place Number<64>`: declared width, validated
                                       against the fused prim's carrier *)
  pd_arms : variant list;           (* the coproduct arms `this > A :U B` — the ways this
                                       place is a disjoint union. [] = empty generator
                                       set (the former "record"). One construct, not two
                                       natures: a place with or without arms. *)
  pd_world : string;
  pd_members : field_or_op list;
  pd_laws : string list;            (* algebraic laws declared on the place *)
  pd_subcontains : string option;       (* `this < B` in the body declares the injection
                                       A -> B (A is a sub-object of B). A is usable
                                       wherever B is expected (subsumption).
                                       Checked: A must have all of B's fields. *)
  pd_on_error : string option;       (* `place P ... on_error E` declares the error
                                       morphism P -> E. On failure, place P is
                                       transformed into the error E. The effect is
                                       contained: the morphism does not leave the space. *)
  pd_loc : location;
}

type fun_decl = {
  fn_name : string;
  fn_type_params : string list;     (* generic type parameters: fun id<A, B>(...) *)
  fn_params : param list;
  fn_return : ty option;
  fn_on_error : string option;      (* `on error E`: the return type is the
                                       coproduct T + E; raising = returning a
                                       section of E, handling = a match branch *)
  fn_home : string option;          (* the HOUSE: the place whose braces declare
                                       this fun (qualified name = Home.name; the
                                       bare name stays valid inside the house).
                                       None = the entry container / legacy. *)
  fn_visits : string list;          (* effect signature — Yoneda-native "constraint":
                                       visits Ord means the function requires the
                                       place Ord with its operations to be active *)
  fn_internal : bool;
  fn_given : bool;            (* `is given`: the body is axiomatic — the
                                 realizzazione è cablata nel compilatore (il
                                 `native` di Java). Il tycheck VERIFICA che
                                 l'implementazione esista davvero: una
                                 mute promise is worse than absence. *)               (* `internal fun`: not exported from its module *)
  fn_body : stmt list;
  fn_loc : location;
}

type mapping_decl = {
  m_from : string;
  m_to : string;
  m_by : string;
  m_loc : location;
}

type move_body =
  | MoveMapping of mapping_decl list

type move_decl = {
  mv_name : string;
  mv_on_error : string option;   (* `on error E`: T + E, the arrow stone *)
  mv_from : string list;  (* [from] *)
  mv_to : string option;
  mv_body : move_body;
  mv_policy : string list;  (* lawful policy tags (e.g. ["GDPR"; "HIPAA"]). The
                               topos kernel checks that the move is compatible
                               with the target world's compliance requirements. *)
  mv_loc : location;
}

type reduction_clause =
  | RcOn of string * param list * stmt list * location
  | RcLet of string * expr * location

(* A reduction carries no runtime materialization policy. The distributed
 * semantics live in the declared geometric morphism (see geom_morphism_decl
 * with gm_f_star_exact) and in the reduction's `fold`
 * clause. *)

(* Ordering of multi-shot effects.
 *   Sequential : apply the shots one after another in declaration order
 *   Parallel   : all in parallel, no dependency
 *   ByPriority : apply in priority order (lower = first) *)
type shot_ordering =
  | OrdSequential
  | OrdParallel
  | OrdByPriority

type reduction_decl = {
  rd_name : string;
  rd_on_error : string option;   (* `on error E`: T + E, the arrow stone *)
  rd_of : string;
  rd_multi_shot : bool;
  rd_shot_ordering : shot_ordering;
  rd_type_params : string list;
  rd_clauses : reduction_clause list;
  rd_loc : location;
}

type world_decl = {
  wd_name : string;
  wd_places : world_place list;
  wd_product_of : string list;      (* categorical product *)
  wd_coproduct_of : string list;    (* categorical coproduct *)
  wd_coequalizer_of : (string * string * string) option;  (* coequalizer *)
  wd_quotient_of : (string * string) option;  (* quoziente (W, R) *)
  wd_subset_of : string option;     (* world hierarchy — EU_Region subset_of Region *)
  wd_loc : location;
}

(* Geometric morphism as a first-class construct. *)
type geom_morphism_decl = {
  gm_name : string;
  gm_on_error : string option;   (* `on error E`: T + E, the arrow stone *)
  gm_source_site : string;          (* source site (Sh(C)) *)
  gm_target_site : string;          (* target site (Sh(D)) *)
  gm_pull : fun_decl option;        (* f^* inverse image *)
  gm_push : fun_decl option;        (* f_* direct image *)
  (* Explicitly declared categorical properties. The runtime derives the
   * cross-space coordination shape from these.
   *
   * (pull, push) are read as an adjoint pair f^* |- f_*; the unit/counit
   * are not checked here.
   *
   * f_star_exact = true means f^* preserves finite limits;
   * f_lower_star_exact = true means f_* preserves finite colimits. These guide
   * the dispatch:
   *   both exact          -> strong coordination (linearizable)
   *   only lax monoidal   -> eventual coordination (lax)
   *   neither/semilattice -> free_merge coordination (CRDT)
   *)
  gm_f_star_exact : bool;
  gm_loc : location;
}

(* Helper sum used by the parser for geom_morphism_item productions. *)
type geom_morphism_item_kind =
  | GmItemPull of fun_decl
  | GmItemPush of fun_decl
  (* Categorical properties declared inside the geomorph block. They
     are the mechanism for declaring distributed semantics (there is no
     policy enum). *)

(* A topos as a first-class declaration.
 *
 * A topos T groups together:
 *  - objects: the objects of the topos (the typed "states")
 *  - terminal: the terminal object, never declared (synthesized: 1_T)
 *  - morphisms: internal operations as a list of operation_decl
 *  - props: classified sub-objects (predicates on objects)
 *
 * Surface: see examples/kw_topos_block/bank and examples/c_prop_abstract/bank.
 *
 * For compatibility, topos_decl keeps a list of place_decl under sd_objects,
 * so the rest of the compiler (tycheck, emit) can keep seeing each object as a
 * place until the full lowering refactor is done. *)
type topos_decl = {
  tp_name : string;
  tp_anonymous : bool;      (* `topos where {}`: the name comes from the file,
                               it is not written. The formatter must reprint
                               the form it read — otherwise it invents a name
                               the source does not have. *)
  tp_world : string option;
  (* Explicit topos -> space binding. Syntax
   * `topos Account at EU_SPACE where { ... }`. When present, the space is the
   * concrete home where the topos instances live at runtime. Used by the emit
   * of __morph_in_<S>__<M>
   * to derive the array of heap_ids to pass to yon_rt_begin_cross_space_op,
   * without heuristics. *)
  tp_at_space : string option;
  tp_objects : place_decl list;            (* the objects of the topos *)
  tp_morphisms : operation_decl list;      (* internal operations *)
  tp_props : prop_decl list;               (* proposizioni classified *)
  (* The equations of the site: a generator declares an arrow and the fun of its name
     realizes it, and a law says which composites of those arrows are one arrow. A site
     without them is the free category on its graph, which is not what the mathematics
     gives. Same form as the law of an algebra, and certified on the funs that realize
     the generators. *)
  tp_laws : (string * law_statement) list;
  tp_loc : location;
}

and prop_decl = {
  pr_name : string;
  pr_params : (string * ty) list;
  pr_quants : (quantifier * string * ty) list;  (* `∀x : T` before its body *)
  pr_body_opt : expr option;               (* None = abstract, Some = with body *)
  pr_loc : location;
}

(* A morph as a first-class declaration.
 *
 * A morph in the category of topoi is precisely a functor: a map that takes
 * objects to objects and morphisms to morphisms, preserving composition and
 * identities. In Yon it is the top-level declaration of a map between topoi.
 *
 * Terminological note: "morph" is the ordinary case of a map between
 * topoi; the geometric morphism (geomorph) is a separate declaration
 * (geom_morphism_decl).
 *
 * The two aspects (objects, morphisms) are optional:
 *   - if mp_on_object is missing, identity on objects
 *   - if mp_on_morphism_map is [], identity on morphisms *)
type morph_decl = {
  mp_name : string;
  mp_on_error : string option;   (* `on error E`: T + E, the arrow stone *)
  mp_source : string;                       (* source topos *)
  mp_target : string;                       (* target topos *)
  mp_on_object : fun_decl option;
  (* on_morphism_map is a correspondence of morphism names, not inline
   * functions. Syntax: `on_morphism deposit_eu via deposit_global`. Meaning:
   * the morphism `deposit_eu` of the source topos is mapped onto the morphism
   * `deposit_global` of the target. *)
  mp_on_morphism_map : (string * string) list;
  mp_laws : string list;      (* `law involutive` — declared = respected;
                                 undeclared = not claimed. One word for the
                                 obligations; the algebra checks them. *)
  mp_loc : location;
}

(* A functor from a topos to another, written with the head of a fun and its two ends. [ft_fun]
   is its action on the points of an object: in the whole program it is a fun like the others
   (Functor_funs.lift), and the functor keeps the ends. *)
type functor_decl = {
  ft_fun : fun_decl;
  ft_from : string;
  ft_to : string;
  ft_laws : (string * law_statement) list;   (* where a generator goes, when not to its namesake *)
  ft_loc : location;
}

(* Helper sum used by the parser for the morph_item productions. *)
type morph_item_kind =
  | MItemOnObject of fun_decl
  | MItemOnMorphism of string * string
  | MItemLaw of string

(* A natural transformation as a first-class declaration.
 *
 * A nat_transform is a coherent family of morphisms that transforms one morph
 * into another morph (both with the same source and target). *)
type nat_transform_decl = {
  nt_name : string;
  nt_on_error : string option;   (* `on error E`: T + E, the arrow stone *)
  nt_source_morph : string;
  nt_target_morph : string;
  (* nt_components has two variants:
   *   - an inline fun_decl (for an anonymous body, left as a future option)
   *   - a via_name (the name of an existing fun or reduction): the component
   *     eta_X is realized by a fun or a reduction clause of the same name.
   *
   * Syntax (the via variant, current):
   *   nat_transform Upgrade from LiftEU_v1 to LiftEU_v2 {
   *     for each State by upgrade_state
   *     for each USDState by upgrade_usd
   *   }
   *
   * We store the pairs (obj_name, via_target_name). The desugar synthesizes
   * wrappers analogous to on_morphism via M. *)
  nt_components : (string * fun_decl) list;       (* legacy inline (currently empty) *)
  nt_via_bindings : (string * string) list;       (* (obj_name, target_name) *)
  nt_loc : location;
}

type top_decl =
  | TopWorld of world_decl
  | TopSpace of space_decl                            (* cross-Space *)
  | TopPlace of place_decl
  | TopFun of fun_decl
  | TopMove of move_decl
  | TopReduction of reduction_decl
  | TopOperation of operation_decl                    (* top-level operation outside place *)
  | TopGeomMorphism of geom_morphism_decl
  | TopReductionCompose of reduction_compose_decl     (* R = R1 . R2 *)
  | TopTopos of topos_decl
  | TopMorph of morph_decl
  | TopNatTransform of nat_transform_decl
  | TopFunctor of functor_decl
  | TopImport of string * location                    (* import "path-or-dep" *)
  | TopImportSym of string * string * location
      (* import mod::name [as alias]: module, name, optional local alias *)
  | TopImportFrom of string * string * string * location
      (* import mod::name from Space: module, name, Space — cross-package RPC *)

(* space declaration.
 *
 * There is NO surface `space ...` syntax: a space is a directory (filesystem-
 * derived; package_layout.space_decls builds one space_decl per directory).
 * The space is a logical runtime heap. sd_world optionally records the world
 * the space belongs to (from the toml), e.g. EU and US under Region.
 *
 * A space is not bound to a reduction. *)
(* space_decl.
 *
 * The space has no policy enum. Distributed properties are declared via the
 * geomorph that connects it to other spaces. The only attribute the space
 * itself has besides its name and world is sd_fold (a semilattice operation
 * internal to the topos); package_layout.space_decls, which builds every
 * space_decl, sets it to None.
 *)
and space_decl = {
  sd_name      : string;
  sd_world     : string option;
  sd_fold      : string option;(* the canonical fold name *)
  sd_loc       : location;
}

(* Explicit composition of reductions.
 *   reduction R = R1 . R2
 * R applies R2 first, then R1. *)
and reduction_compose_decl = {
  rcm_name : string;
  rcm_left : string;
  rcm_right : string;
  rcm_loc : location;
}

(* universal construction declaration. *)
and universal_decl = {
  uni_name : string;
  uni_f : string;
  uni_g : string;
  uni_loc : location;
}

(* A Lawvere-Tierney topology on a place.
 *
 * An LT topology on Omega is j: Omega -> Omega with three axioms:
 *   j(true) = true
 *   j(j(p)) = j(p)
 *   j(p and q) = j(p) and j(q)
 *
 * It determines a sub-topos (the sheaves for j) of the base topos.
 * No surface form produces it: `topology` is not a word of Yon. *)
and topology_decl = {
  tp_name : string;
  tp_of_place : string;
  tp_body : stmt list;
  tp_loc : location;
}

type program = top_decl list

(* Resolve a match pattern to POSITIONAL binders, given the arm's field names
   in declaration order. PatVars is already positional. PatFields binds by
   NAME: every named field must exist; unmentioned fields bind to "_" (the
   discard). Pure — callers (tycheck, desugar) supply the field order from
   their own registries. Returns Error field on an unknown name. *)
let pat_to_binders ~(fields : string list) (p : match_pat)
    : (string list, string) result =
  match p with
  | PatVars vs -> Ok vs
  | PatWitness w ->
      (* witness on a 1-payload arm binds the payload; the arity mismatch
         cases are the CALLER's judgment (tycheck restricts) — here the
         dense binder list is just [w] against a single slot. *)
      Ok [w]
  | PatFields fs ->
      (match List.find_opt (fun (f, _) -> not (List.mem f fields)) fs with
       | Some (bad, _) -> Error bad
       | None ->
           Ok (List.map (fun f ->
                 match List.assoc_opt f fs with
                 | Some bound -> bound
                 | None -> "_")
               fields))

(* The names a pattern BINDS (for scoping/shadowing walks): positional binders
   as-is; field patterns bind their bound names ("_" discards never bind). *)
let pat_bound_names (p : match_pat) : string list =
  match p with
  | PatVars vs -> vs
  | PatWitness w -> [w]
  | PatFields fs -> List.map snd fs

(* The variables a term uses that it does not bind. *)
let free_vars_expr (e0 : expr) : string list =
  let rec go bound e =
    let s = go bound in
    match e with
    | ELit _ -> []
    | EVar (x, _) -> if List.mem x bound then [] else [x]
    | EField (e, _, _) -> s e
    | ECall (_, args, _) ->
        List.concat_map s args
    | EApp (h, args, _) -> s h @ List.concat_map s args
    | EHITElim (t, branches, m, _) ->
        s t
        @ List.concat_map (fun (_, pat, e) ->
            go (pat_bound_names pat @ bound) e) branches
        @ s m
    | EPathApp (e, _, _) -> s e
    | EPathAbs (i, e, _) -> go (i :: bound) e
    | EHITConstr (_, args, _) -> List.concat_map s args
    | EWireTo _ -> []
    | EProduce (_, _) -> []
    | ESpawn (eo, _, _) -> (match eo with Some e -> s e | None -> [])
    | ENew (_, fas, _) -> List.concat_map (fun (fa : field_assignment) -> s fa.fa_value) fas
    | ENewIn (_, _, fas, _) -> List.concat_map (fun (fa : field_assignment) -> s fa.fa_value) fas
    | EBinop (_, a, b, _) -> s a @ s b
    | EParen (e, _) -> s e
    | EAll (_, _, _) -> []
    | EIn (e, _, _) -> s e
    | ERefl (e, _) | EPathBack (e, _) -> s e
    | EPathThrough (a, b, _) -> s a @ s b
    | EPair (a, b, _) -> s a @ s b
    | EFst (e, _) -> s e
    | ESnd (e, _) -> s e
    | EJ (a, b, c, _) -> s a @ s b @ s c
    | ENot (e, _) -> s e
    | EEscape (e, _) -> s e
    | EIfThenElse (a, b, c, _) -> s a @ s b @ s c
    | ELam (ps, body, _) -> go (List.map fst ps @ bound) body
    | EReductionLam (ps, body, _, _) -> go (List.map fst ps @ bound) body
    | EComposeWith (a, b, _) -> s a @ s b
  in
  go [] e0

(* The slot of a closure: one word, where a captured value travels whatever its type. It is a
   carrier and no type of the language: no program writes it, and no value is checked against it. *)
let slot_ty : ty = TyPrim "__slot"

(* Is a name read here one that a binder around it binds? *)
let bound_here (bound : string list) (n : string) : bool =
  List.mem n bound

(* A walk with the scopes: [f bound e] sees every expression with the names bound where it is
   written, and gives the expression the walk goes on inside, if any. A name bound there is that
   binder, whatever fun of the program has the same name. *)
let rec walk_scoped_expr (f : string list -> expr -> expr option) (bound : string list) (e : expr) : unit =
  match f bound e with
  | None -> ()
  | Some e ->
    let go = walk_scoped_expr f in
    let under = match e with
      | ELam (ps, b, _) | EReductionLam (ps, b, _, _) -> [(List.map fst ps @ bound, b)]
      | EPathAbs (i, b, _) -> [(i :: bound, b)]
      | EHITElim (c, bs, x, _) ->
          (bound, c) :: (bound, x)
          :: List.map (fun (_, pat, b) -> (pat_bound_names pat @ bound, b)) bs
      | _ -> List.map (fun e -> (bound, e)) (fst (sub_exprs e)) in
    List.iter (fun (bound, e) -> go bound e) under;
    List.iter (fun b -> ignore (walk_scoped_block f (fun _ _ -> ()) bound b)) (snd (sub_exprs e))

(* the statements of a block, each under the names of those before it; [g] sees every statement.
   The answer is the names bound at the end of the block. *)
and walk_scoped_block (f : string list -> expr -> expr option) (g : string list -> stmt -> unit)
    (bound : string list) (ss : stmt list) : string list =
  List.fold_left (fun bound s ->
      g bound s;
      let block = walk_scoped_block f g in
      match s with
      | SScope (b, e, _) -> walk_scoped_expr f (block bound b) e; bound
      | _ ->
          List.iter (walk_scoped_expr f bound) (stmt_exprs s);
          let inner = match s with SForEvery (x, _, _, _) -> x :: bound | _ -> bound in
          List.iter (fun b -> ignore (block inner b)) (sub_stmts s);
          (match s with SLet (x, _, _) -> x :: bound | _ -> bound)) bound ss

(* The names a fun reads that it does not bind: the heads of its calls, and the names it uses as
   values. [inside] gives what an expression is read as. *)
let names_read ?(inside = fun (e : expr) -> e) (fd : fun_decl) : string list =
  let out = Hashtbl.create 16 in
  let note bound n = if not (bound_here bound n) then Hashtbl.replace out n () in
  let f bound e =
    (match e with
     | EVar (n, _) | ECall (n, _, _) -> note bound n
     | _ -> ());
    Some (inside e) in
  let g bound = function SCall (n, _, _) -> note bound n | _ -> () in
  ignore (walk_scoped_block f g (List.map (fun p -> p.param_name) fd.fn_params) fd.fn_body);
  List.sort compare (Hashtbl.fold (fun n () acc -> n :: acc) out [])

(* Does the term variable [x] occur free in a type? A type depends on a term only through
   the terms it holds (the endpoints of a path, the code of an El); a Pi or a Sigma that
   binds [x] again hides it in its body, and so does a PathP over its interval variable. *)
let rec ty_mentions_var (x : string) (t : ty) : bool =
  let in_term (TyTermExpr e) = List.mem x (free_vars_expr e) in
  let under v b = not (String.equal v x) && ty_mentions_var x b in
  match t with
  | TyPrim _ | TyPrimIn _ | TyWire _ | TyUser _ | TyVar _ | TyMetaVar _ | TyUniverse _
  | TyHeytInt _ | TyMoveHandle _ | TyReductionHandle _ | TyMorphHandle _ ->
      false
  | TySum vs | TySumIn (vs, _) -> List.exists (fun v -> List.exists (ty_mentions_var x) v.v_args) vs
  | TyMap (k, v) -> ty_mentions_var x k || ty_mentions_var x v
  | TyChannel a | TySubscription (_, a) -> ty_mentions_var x a
  | TyApp (_, args) -> List.exists (ty_mentions_var x) args
  | TyPi (v, a, b) | TySigma (v, a, b) -> ty_mentions_var x a || under v b
  | TyId (a, l, r) -> ty_mentions_var x a || in_term l || in_term r
  | TyPathP ((i, a), l, r) -> under i a || in_term l || in_term r
  | TyEl c -> in_term c
  | TyArrow (a, b) -> ty_mentions_var x a || ty_mentions_var x b

(* The declared result of a call between processes, by (Space, operation
   selector): the lowering gives the answer the carrier its type gives, as
   for a local call (a place is a section, an Int64 is i64). *)
let rpc_returns : (string * int, ty) Hashtbl.t = Hashtbl.create 8

(* The calls of a generic fun whose result type is a parameter no argument
   carries (a parameter of a place only, as V in FnvHeap<V>): the type the
   call is instantiated at, by its full site. The value comes back as its
   word, and the call site reads it as that type's carrier. *)
let phantom_return_sites : (string * int * int * int * int, ty) Hashtbl.t = Hashtbl.create 16

(* The places whose parameters stand for terms: all the parameters in order, and those that
   stand for a term with its type. *)
let place_term_params : (string, string list * (string * ty) list) Hashtbl.t = Hashtbl.create 8

(* The funs declared `proof fun`, by the site of their declaration. A proof fun is a proof of
   the statement its type writes: it terminates, it is neither given nor a loop, it calls only
   funs the termination check certifies, and it has no run time. *)
let proof_funs : (string * int * int, unit) Hashtbl.t = Hashtbl.create 64
let proof_site (fd : fun_decl) = (fd.fn_loc.file, fd.fn_loc.start_line, fd.fn_loc.start_col)
let is_proof_fun (fd : fun_decl) = Hashtbl.mem proof_funs (proof_site fd)

(* The funs declared `axiom fun`, by the site of their declaration, each with its name. An axiom
   fun states what nothing proves: the statement is its return type, there is no body, and the
   house it stands in is the raw word's. The names are what a program rests on, and the kernel
   certifies it with that list. *)
let axiom_funs : (string * int * int, string) Hashtbl.t = Hashtbl.create 8
let is_axiom_fun (fd : fun_decl) = Hashtbl.mem axiom_funs (proof_site fd)
let axiom_names () =
  List.sort_uniq compare (Hashtbl.fold (fun _ n acc -> n :: acc) axiom_funs [])

(* The sites where a method on a list is that fun of the prelude. *)
let list_method_sites : (string * int * int * int, string) Hashtbl.t = Hashtbl.create 16

(* The unknown of an unannotated lambda parameter: one per parameter of the
   source, whichever way and however many times its lambda is read. Its solution
   is shared by the expected type of the lambda and by every use of the
   parameter (Hindley-Milner): a parameter has one type, never one per use. The
   trail records every solution in order, so that a reading the checker
   abandons leaves nothing behind. *)
type lambda_unknown = {
  lu_param : string;
  lu_loc : location;
  lu_call : string option;   (* the generic fun of the call, when this is a T of a call *)
  mutable lu_solution : ty option;
}
let lambda_unknowns : (int, lambda_unknown) Hashtbl.t = Hashtbl.create 16
let lambda_unknown_sites : (location * string, int) Hashtbl.t = Hashtbl.create 16
let lambda_unknown_trail : int list ref = ref []

let rec deref_lambda_unknown (t : ty) : ty =
  match t with
  | TyMetaVar n ->
      (match Hashtbl.find_opt lambda_unknowns n with
       | Some { lu_solution = Some s; _ } -> deref_lambda_unknown s
       | _ -> t)
  | _ -> t

(* the type with the solution of every unknown in it *)
let rec solved_ty (t : ty) : ty =
  match deref_lambda_unknown t with
  | TyArrow (a, b) -> TyArrow (solved_ty a, solved_ty b)
  | TyApp (n, args) -> TyApp (n, List.map solved_ty args)
  | TyChannel a -> TyChannel (solved_ty a)
  | TyMap (k, v) -> TyMap (solved_ty k, solved_ty v)
  | TySigma (x, a, b) -> TySigma (x, solved_ty a, solved_ty b)
  | TyPi (x, a, b) -> TyPi (x, solved_ty a, solved_ty b)
  | t -> t

(* the parameter whose type is still open, if t is its unknown *)
let open_lambda_unknown (t : ty) : lambda_unknown option =
  match deref_lambda_unknown t with
  | TyMetaVar n -> Hashtbl.find_opt lambda_unknowns n
  | _ -> None

let undo_lambda_unknowns (mark : int list) : unit =
  while !lambda_unknown_trail != mark do
    match !lambda_unknown_trail with
    | [] -> failwith "lambda unknown trail: the mark is not on the trail"
    | n :: rest ->
        (Hashtbl.find lambda_unknowns n).lu_solution <- None;
        lambda_unknown_trail := rest
  done

(* ─── the signatures and the funs that use them ─────────────────────────── *)

let site_of (l : location) = (l.file, l.start_line, l.start_col)

(* The algebras an algebra is a subobject of (`this < B`), nearest first, and
   the operations each declares once its signature is read whole. *)
let algebra_ancestors : (string, string list) Hashtbl.t = Hashtbl.create 8
let algebra_ops : (string, string list) Hashtbl.t = Hashtbl.create 8
(* The laws of an algebra that came down from a signature above it: the pair
   (algebra, law) gives the signature that states the law. *)
let law_origin : (string * string, string) Hashtbl.t = Hashtbl.create 16
(* The structures a place takes whole from a carrier model, so that its values
   keep the carrier's own operators: (place, algebra). *)
let carrier_taken : (string * string, unit) Hashtbl.t = Hashtbl.create 8

let is_model_of (a : string) (signature : string) : bool =
  a = signature
  || (match Hashtbl.find_opt algebra_ancestors a with
      | Some l -> List.mem signature l
      | None -> false)

(* The name, in a place, of the fun that gives an operation of an algebra: the
   operation's own, unless another algebra the place uses declares the same
   name; then each is told apart by its algebra. *)
let model_fun (place : string) (algebra : string) (op : string) : string =
  let others = List.filter (fun b -> b <> algebra)
      (Option.value ~default:[] (Hashtbl.find_opt place_algebras place)) in
  let declares b = List.mem op (Option.value ~default:[] (Hashtbl.find_opt algebra_ops b)) in
  if List.exists declares others then algebra ^ "__" ^ op else op

(* `fun f<T uses Monoid>`: the parameters that use an algebra, by the site of the fun. *)
let fun_bounds : (string * int * int, (string * string) list) Hashtbl.t = Hashtbl.create 8

(* `f<Additive>(xs)`: the type arguments written at a call, by the site of the call. *)
let explicit_type_args : (string * int * int, string list) Hashtbl.t = Hashtbl.create 8

(* A parameter that uses a signature receives the arrows of a model after the
   arguments the program writes: the signature's operations, and a truth for
   each law the body asks about. *)
type bound_member = BoundOp of string | BoundLaw of string
type bounded_fun = {
  bf_written : int;                      (* the arguments the program writes *)
  bf_tparams : string list;              (* all its type parameters, in order *)
  bf_bounds : (string * string * bound_member list) list;   (* T, its signature, its members *)
}
let bounded_funs : (string, bounded_fun) Hashtbl.t = Hashtbl.create 8

let bound_param (t : string) (member : string) : string = "__" ^ t ^ "__" ^ member

(* The source and the target of a composite of two funs, `compose f with g`, by its span: the
   types the checker read, which the lowering gives to the composite. *)
let composite_ends : (string * int * int * int * int, ty * ty) Hashtbl.t = Hashtbl.create 8
(* The calls of an operation of an algebra already checked, by site: their
   type, so a nesting of them is checked once per level; and those that are the
   instance's own fun, on a value of the instance itself. *)
let instance_call_types : (string * int * int * int * int, ty) Hashtbl.t = Hashtbl.create 8
(* An injection takes exactly the payload of its arm: a tuple is spread over the payloads of an arm
   that has several, and is the one payload of an arm that has one. *)
let payload_of_arm (arity : int) (args : expr list) (loc : location) : expr list =
  let rec pair = function
    | [x] -> x
    | x :: more -> EPair (x, pair more, loc)
    | [] -> assert false in
  if arity = 1 && List.length args > 1 then [pair args] else args

(* The site of an expression: where it is written. *)
let location_of_expr (e : expr) : location =
  match e with
  | EProduce (_, l) | EWireTo (_, l)
  | ELit (_, l) | EVar (_, l) | EField (_, _, l) | ECall (_, _, l)
  | ENew (_, _, l) | ENewIn (_, _, _, l) | EBinop (_, _, _, l) | EParen (_, l)
  | EAll (_, _, l) | EIn (_, _, l)
  | ERefl (_, l) | EPathBack (_, l) | EPathThrough (_, _, l) | EPair (_, _, l) | EFst (_, l) | ESnd (_, l)
  | EJ (_, _, _, l)
  | ENot (_, l) -> l
  | EEscape (_, l) -> l
  | EIfThenElse (_, _, _, l) -> l
  | ELam (_, _, l) -> l
  | EReductionLam (_, _, _, l) -> l
  | EComposeWith (_, _, l) -> l
  | ESpawn (_, _, l) -> l
  | EApp (_, _, l) -> l
  | EHITElim (_, _, _, l) -> l
  | EPathApp (_, _, l) -> l
  | EPathAbs (_, _, l) -> l
  | EHITConstr (_, _, l) -> l

(* A call written with the dot, r.f(x): it is read with r as the first argument, and it starts
   where r starts; f(r, x) starts at f. *)
let dot_call (name : string) (args : expr list) (l : location) : (expr * expr list) option =
  match args with
  | r :: rest when name <> "" && name.[0] <> '_' && l.start_line > 0 ->
      let lr = location_of_expr r in
      if lr.start_line = l.start_line && lr.start_col = l.start_col then Some (r, rest) else None
  | _ -> None

(* The transports written as an application, `x ↦ e` with e an equivalence: the
   site of the arrow, and whether it runs forth (from the source of e) or back. *)
let transport_sites : (string * int * int * int * int, bool) Hashtbl.t = Hashtbl.create 8
(* The equivalences given where a path between types is asked: by univalence
   each is that path, `ua` of it, at its site. *)
let univalence_sites : (string * int * int * int * int, unit) Hashtbl.t = Hashtbl.create 8
(* The `+` between two values of text, by the full span of the operator: the
   concatenation of the two, never the sum of their handles. *)
let text_concat_sites : (string * int * int * int * int, unit) Hashtbl.t = Hashtbl.create 8
let own_instance_calls : (string * int * int * int * int, unit) Hashtbl.t = Hashtbl.create 8

(* The funs passed as the arrows of a model: first-class on any carrier. *)
let model_arrows : (string, unit) Hashtbl.t = Hashtbl.create 8

(* The funs named as values: first-class on any carrier. *)
let fun_values : (string, unit) Hashtbl.t = Hashtbl.create 16

(* The places where a fun is named as a value: whether it is generic, and the domains and the
   codomain it has there; those of a generic fun are of the instance it stands at, whose unknowns
   the use fixes. *)
let fun_value_sites : (string * int * int * int * int, bool * ty list * ty) Hashtbl.t =
  Hashtbl.create 16

let elaborated_call (name : string) (args : expr list) (l : location) : expr option =
  match Hashtbl.find_opt elaborated_calls (span_of l) with
  | Some (ECall (n, full, _)) as found
    when n <> name || List.length full <> List.length args -> found
  (* a field that holds a fun, called: the application of the field *)
  | Some (EApp _) as found -> found
  | _ -> None

(* The tables the parser fills and the formatter reads, emptied before a reading that stands alone
   (the formatter, the rewriter): two readings of two texts in one process must not see each
   other's sites. A compilation does not empty them: it reads many files, and their sites add up. *)
let reset_parse_tables () =
  Hashtbl.reset exact_int_literals; Hashtbl.reset arrow_sites; Hashtbl.reset explicit_type_args;
  Hashtbl.reset mut_sites; Hashtbl.reset fun_bounds; Hashtbl.reset bare_nullary_decls;
  Hashtbl.reset internal_carrier_sites; Hashtbl.reset arrow_written_in;
  Hashtbl.reset carrier_headers; Hashtbl.reset algebra_written; Hashtbl.reset place_algebras;
  Hashtbl.reset proof_funs; Hashtbl.reset axiom_funs; Hashtbl.reset arrow_home_sites; Hashtbl.reset carrier_models;
  Hashtbl.reset lifted_lambdas;
  Hashtbl.reset algebra_places; Hashtbl.reset place_term_params

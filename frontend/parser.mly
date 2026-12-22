(* SPDX-License-Identifier: AGPL-3.0-only *)
(* Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com> *)
/* parser.mly — Menhir grammar for the Yon surface syntax.
 *
 * Menhir builds an LR(1) parser; conflicts are resolved by the precedence
 * declarations below.
 *
 * DESIGN NOTE — new syntax in TYPE position must be keyword-first.
 *   `expr` and `type_expr` overlap (both admit `Foo`, `Foo(...)`, ...). Any
 *   production that puts an `expr` at the START of a type (e.g. an infix
 *   `X same as Y` with X an expression) makes expr-lists and type_expr-lists
 *   indistinguishable in every comma context -> a fatal reduce/reduce conflict,
 *   and Menhir refuses to generate the parser. A leading keyword + delimiters
 *   (`Id(A,x,y)`, `Same(x,y)`, `El(c)`) lets the parser commit immediately and
 *   avoids the clash. This is a property of the grammar, not of one feature:
 *   design future type-level sugar keyword-first. */

%{
  open Surface_ast

  (* A form of the language that is gone: the refusal carries its code, and the
     message writes the form to use instead. *)
  let form_gone msg = raise (Error_codes.Refused (Error_codes.Form_gone, msg))

  (* an operation with parameters, from what follows them: on error, the return type, the
     symbol, the algebra *)
  let operation_with_params name params (oerr, ret, sym, alg) loc =
    (if params = [] then
       failwith (Printf.sprintf
         "operation %s has no parameters: it is a constant: operation %s: T" name name));
    (if oerr <> None && ret = None then
       failwith (Printf.sprintf
         "operation %s: `on error` requires an explicit return type \
          (`) on error E : T`)" name));
    { Surface_ast.op_name = name; op_symbol = sym; op_params = params; op_return = ret;
      op_on_error = oerr; op_algebra = alg; op_loc = loc }
  
  let mk_loc start_pos end_pos =
    { start_line = start_pos.Lexing.pos_lnum;
      start_col = start_pos.Lexing.pos_cnum - start_pos.Lexing.pos_bol;
      end_line = end_pos.Lexing.pos_lnum;
      end_col = end_pos.Lexing.pos_cnum - end_pos.Lexing.pos_bol;
      file = start_pos.Lexing.pos_fname; }

  (* ∧ in an endpoint of a path, outside its own parentheses. The search goes under
     ∨, →, &&, || and =>, whose encoding ¬a || b is why it goes under ¬ too. p ↔ q has
     its own case: the parser's meet of two implications, all three at the location
     of the ↔, with its operands searched; a ∧ of the source spans its operands strictly. *)
  let rec bare_meet = function
    | ECall ("__heyt_and", [ECall ("__heyt_imp", [a; b], l1); ECall ("__heyt_imp", [c; d], l2)], l)
      when l = l1 && l = l2 -> List.exists bare_meet [a; b; c; d]
    | ECall (("__heyt_or" | "__heyt_imp"), [a; b], _)
    | EBinop ((OpAnd | OpOr), a, b, _) -> bare_meet a || bare_meet b
    | ENot (a, _) -> bare_meet a
    | ECall ("__heyt_and", _, _) -> true
    | _ -> false

  (* The grammar lets an endpoint take a ∧ in; this is what keeps it out, because
     the precedence table cannot stop at ∧ without also stopping at ∨, which stays
     among the endpoints. *)
  let refuse_bare_meet endpoints =
    if List.exists bare_meet endpoints then
      form_gone "in a type \xe2\x88\xa7 does not stand bare among the endpoints of a path: a conjunction of paths is written (a = b) \xe2\x88\xa7 (c = d), and an endpoint that is a meet keeps its parentheses, a = (b \xe2\x88\xa7 c)"

  let path_type x y =
    refuse_bare_meet [x; y];
    TyId (TyMetaVar (-424242), TyTermExpr x, TyTermExpr y)

  (* Split a qualified name "a::b::c" into (module="a::b", name="c").
   * The name is the last segment; the module is everything before it. *)
  let split_qident (q : string) : string * string =
    let sep = "::" in
    match List.rev (Str.split_delim (Str.regexp_string sep) q) with
    | last :: rest -> (String.concat sep (List.rev rest), last)
    | [] -> ("", q)

  (* `recv.f(args)` dispatch on the case of the receiver head, the ML-like
   * convention shared by the corpus. An UPPERCASE head is a MODULE / namespace
   * (Text, List, Wire, Space, ...): the call is the qualified function
   * `Module__f(args)`, the receiver is a prefix of the name, not a value. A
   * lowercase head is a VALUE — a place section, a stream/wire handle: the
   * receiver enters as the FIRST ARGUMENT, recv.f(args) = f(recv, args). That
   * second branch is the Yoneda reading (f composed with recv), and it is the
   * single representation, identical in statement and expression position — no
   * name mangling for values, no string-splitting downstream. *)
  let dot_is_module (obj : string) : bool =
    String.length obj > 0 && obj.[0] >= 'A' && obj.[0] <= 'Z'

  (* `law l ∀a (..)`: a quantifier carries its type. *)
  let untyped_quantifier l q =
    let sym = function Forall -> "\xe2\x88\x80" | Exists -> "\xe2\x88\x83" in
    form_gone (Printf.sprintf
      "law %s: a quantifier carries its type: write %s, then the statement"
      l (String.concat " " (List.map (fun (k, x) -> sym k ^ x ^ " : T") q) ^ ","))

  (* The components of a tuple written in one pair of parentheses, which a pipe
     spreads into the arguments: a pair written inside them stays a value. *)
  let rec tuple_components (e : expr) : expr list =
    match e with
    | EPair (a, (EPair (_, _, l2) as rest), l1) when l1 = l2 -> a :: tuple_components rest
    | EPair (a, b, _) -> [a; b]
    | _ -> [e]

  let dot_call_expr obj fld args loc =
    if dot_is_module obj then ECall (obj ^ "__" ^ fld, args, loc)
    else ECall (fld, EVar (obj, loc) :: args, loc)

  (* `<T uses Monoid>`: the name of the parameter, and its signature kept by
     the site of the fun. *)
  let bound_params (tparams : (string * string option) list) (loc : location) : string list =
    (match List.filter_map (fun (t, a) -> Option.map (fun a -> (t, a)) a) tparams with
     | [] -> Hashtbl.remove Surface_ast.fun_bounds (Surface_ast.site_of loc)
     | bounds -> Hashtbl.replace Surface_ast.fun_bounds (Surface_ast.site_of loc) bounds);
    List.map fst tparams

  (* `proof fun`: the mark is kept by the site of the declaration. *)
  let mark_proof (proof : bool) (fd : fun_decl) : fun_decl =
    if proof then Hashtbl.replace Surface_ast.proof_funs (Surface_ast.proof_site fd) ();
    fd

  (* `f<A>(args)`: the type arguments, kept by the site of the call. *)
  let with_type_args (targs : string list) (e : expr) : expr =
    (match e with
     | ECall (_, _, l) -> Hashtbl.replace Surface_ast.explicit_type_args (Surface_ast.site_of l) targs
     | _ -> ());
    e

  (* a ↦ f, a ↪ Arm: the left side enters as the first argument, a tuple spreads. The
     checker knows whether the name is a fun or an arm, and holds each arrow to its own. *)
  let arrow kind a b (loc : location) =
    let lhs = tuple_components a in
    let call =
      match b with
      (* x ↦ clear: the trivial path at x *)
      | ERefl (EVar ("__plainly__", _), _) -> ERefl (a, loc)
      | ECall (name, _, _) ->
          (* the right of an arrow is a name: its arguments are the tuple on the left *)
          let shown = Str.global_replace (Str.regexp_string "__") "." name in
          let sym = match kind with
            | Surface_ast.Inject -> "\xe2\x86\xaa"
            | _ -> "\xe2\x86\xa6" in
          failwith (Printf.sprintf
            "the right of an arrow is a name: write (a, y) %s %s, not a %s %s(y)" sym shown sym shown)
      | EVar (name, _) -> ECall (name, lhs, loc)
      | EField (EVar (obj, _), fld, _) when dot_is_module obj -> dot_call_expr obj fld lhs loc
      (* x ↦ e.forth: a field read off a point is applied *)
      | EField (_, _, _) when kind = Surface_ast.Apply -> EApp (b, lhs, loc)
      | _ when kind = Surface_ast.Apply ->
          failwith "[parser] the right of \xe2\x86\xa6 is a name or a field read off a point: x \xe2\x86\xa6 f, x \xe2\x86\xa6 e.f"
      | _ -> failwith "[parser] the right of an arrow must be a name" in
    (match call with
     | ECall (n, _, _) ->
         Hashtbl.replace Surface_ast.arrow_sites (loc.file, loc.start_line, loc.start_col, n) kind
     | _ -> ());
    call

  let dot_call_stmt obj fld args loc =
    if dot_is_module obj then SCall (obj ^ "__" ^ fld, args, loc)
    else SCall (fld, EVar (obj, loc) :: args, loc)

  (* support `by fun(...)` inline lambda in move
   * conversion/mapping. Lifting via the Parser_state module. *)
  let lift_inline_lambda_to_fun = Parser_state.lift_inline_lambda_to_fun

  (* The fold name is never inferred from a reduction's name: a substring
   * heuristic would be categorically impure. The fold is declared
   * explicitly on the reduction, with the `fold` clause (fold_decl_opt):
   *   reduction R of P fold "sum_f64" { ... } *)

  (* Builder for the geomorph declaration. Extracts the declared
   * categorical flags and rebuilds the AST declaration. *)
  let build_geom_morphism (name : string) (src_site : string)
                          (dst_site : string)
                          (items : geom_morphism_item_kind list)
                          (loc : location) : geom_morphism_decl =
    let pull = List.find_map
      (function GmItemPull p -> Some p | _ -> None) items in
    let push = List.find_map
      (function GmItemPush p -> Some p | _ -> None) items in
    let f_lower_ex = List.exists
      (function GmItemExactFLowerStar -> true | _ -> false) items in
    { gm_name = name; gm_on_error = None;
      gm_source_site = src_site;
      gm_target_site = dst_site;
      gm_pull = pull;
      gm_push = push;
      gm_f_star_exact = true;   (* f^* is exact by definition *)
      gm_f_lower_star_exact = f_lower_ex;
      gm_loc = loc }

  (* Whitelist of the canonical folds the runtime supports. Called on an
     explicit `fold "name"`; raises if the name is unknown. Only the runtime
     truly knows the supported folds, but the parser front-runs the diagnostic
     with a clear error instead of letting malformed MLIR through. *)
  let validate_fold_name (name : string) (loc_start : Lexing.position) : string =
    let known = [
      "sum_f64"; "max_f64"; "min_f64";
      "sum_i64"; "max_i64"; "min_i64";
      "sum_vec_f64"; "max_vec_f64"; "or_bitset"
    ] in
    if List.mem name known then name
    else
      failwith (Printf.sprintf
        "[parser] line %d: fold name '%s' not recognized. Canonical folds: %s"
        loc_start.Lexing.pos_lnum
        name
        (String.concat ", " known))
%}

/* ─── Tokens ────────────────────────────────────────────────────────── */

/* Literals */
%token <float> NUM_LIT
%token <string> STR_LIT
%token <bool> BOOL_LIT
/* No DUR_LIT: a duration is a number of milliseconds (see lexer.mll). */

/* Identifiers */
%token <string> IDENT
%token <string> QIDENT

/* Top-level keywords */
%token PLACE FUN MOVE VIEW REDUCTION OPERATION MUT LARROW
%token SPACE
/* A space is not declared in the surface: it is a directory. */
%token CELL
%token GEOM_MORPHISM PULL PUSH
%token FUNCTOR
%token IMPORT
%token INTERNAL PROOF
%token CARRIED
%token LAW
%token USES
%token ALGEBRA
%token ERROR_KW
%token ON_ERROR
/* Distributed semantics has no policy keywords: it is declared with
 * geomorph and the reduction's `fold` clause. */
%token FOLD  /* explicit fold name, e.g. fold "sum_f64" */

/* First-class topos constructs. */
/* MORPHISM_KW: one line per morphism of a topos, and the word of the
 * `on morphism N via M` clause. */
%token TOPOS_KW MORPHISM_KW PROP_KW
%token MORPH_KW VIA_KW
%token NAT
%token EXACT_KW
(* OVER is already declared below in the WHEN/SEQUENCE token group *)

/* Type-related */
%token OF IN TO STREAM IS NOT BY FROM WITH UNIFIES REQUIRES
%token ESCAPE             /* `escape e`: the bind of the monad (-) + E at the site */
/* `is given`: the axiomatic body — Java's `native` */
%token GIVEN
%token WIRE
%token SPAWN PROMOTE PARALLEL
%token COMPOSE
%token HCOMP
%token COMP
%token SHARE RESOLVES

/* No stream back-pressure modifiers (BUFFER/DROP): they would be inert. */

/* Control flow */
%token WHEN OTHERWISE FOR EVERY EACH HERE SEQUENCE OVER REPEAT AT MOST TIMES
%token FORCES
%token FOREVER SCOPE RETURN PRODUCE EMIT DOTARROW DROP
%token LMED RMED
/* Expression-level if/then/else + iter/while */
%token IF_KW THEN_KW ELSE_KW
%token ITER_KW DO_KW WHILE_KW

/* Statement keywords */

/* Boolean operators */
/* No ALL ("all P where c"): its condition would be inert. */
%token AND OR WHERE
/* The symbols &&/|| as aliases for and/or. */
%token AMPAMP PIPEPIPE
/* ! as an alias for unary `not`.
 * `=>` as implies (Heyting on Heyt args, classical elsewhere). */
%token BANG FATARROW
%token ARROW       /* tipo funzione T -> U */
/* Classic bitwise ops on number (cast f64->i64). */
%token AMP CARET TILDE
/* intuitionistic logic symbols with a `?` tag.
 * Lowering: dispatch su algebra Heyt (h_and/h_or/h_not/h_imp). */
%token AMPAMPQ PIPEPIPEQ BANGQ FATARROWQ
/* the quantifiers of a statement, and ↔ (the two implications) */
%token FORALL EXISTS IFFQ
/* from the lexer, see its trailer: the end of a `this >` clause, the statement that
   follows the name of a law on its line, and a type that is a path */
%token ARMS_END LAW_STATEMENT PATH_TYPE
/* Intuitionistic bitwise ops with the `?` tag. They lower to topos.heyt_int_*
 * ops on !topos.heyt_int<64> carrying a (value, mask) pair (see emit_mlir). */
%token AMPQ PIPEQ CARETQ TILDEQ

/* View keywords */
%token SHOW AS

/* Mapping kinds */
%token MAPS CONVERTS AGGREGATES

/* Multi-shot */
%token MULTI_SHOT

/* Function effect signature */
%token VISITS

/* Heyting tri-value */
%token PRESENT ABSENT UNKNOWN

/* HoTT / dependent types */
/* place-as-object block form: `this` heads the coproduct clause,
   `:U` unions arms, `:=` binds a record field. */
%token THIS COLON_U COLONEQ
%token TYPE_KW PI SIGMA ID REFL PAIR FST SND IND_PATH
%token EL QUOTE EL_MATCH
%token HIT_ELIM LBRACKET RBRACKET
%token ATSIGN I0 I1 WALK PLAM PATHP HIT_KW
/* Metonymic surface sugar (journey metaphor): desugar to the cubical primitives. */
%token BACK CARRY ALONG THROUGH
%token PLUSPLUS          /* p ++ q = concat */
%token LRARROW           /* f <=> g = equivalence */
%token MATCH_KW          /* match x { ctor => .. } = hit_elim with synthesized motive */
%token SAME CLEAR        /* `Same(X, Y)` = Id(A,X,Y) (A inferred); `clear` = the surface refl */
%token INDUCT            /* `induct(d, p)` = ind_path(0, d, p): J with the operational placeholder motive */
/* heyt_int<N> type keyword. */
%token HEYT_INT_KW
%token <int> TYPE_LEVEL

/* Operators and punctuation */
%token PLUS MINUS STAR SLASH PERCENT
%token LT GT LEQ GEQ EQ EQEQ NEQ
/* the `<` of `f<A, B>(`: a name, then type arguments that a `(` follows */
%token LT_TYPE_ARGS
%token PIPE DOT COMMA COLON
%token PIPEGT                          (* the old pipe, refused *)
%token MAPSTO INJ                      (* application ↦, injection into an arm ↪ *)
%token LPAREN RPAREN LBRACE RBRACE

%token EOF

/* ─── Precedence ───────────────────────────────────────────────────── */
/* The grammar is read by levels, and no precedence decides a choice of it but two, at the end of
   a construct that may end with an optional part, where a statement (or a member) that has no
   terminator meets the next one; continuing wins:
     - `clear e` is reflexivity on e: a bare `clear` closes only when no atom follows;
     - `functor (…) => e from W to V law L`: the law belongs to the functor.
   regression/test_grammar_guard.py holds the list of these two and the form that removes each. */
%nonassoc CLAUSE_END
%nonassoc LAW IDENT QIDENT VIEW REDUCTION PRODUCE MOVE MORPH_KW FUNCTOR FUN DOTARROW

/* ─── Start symbol ──────────────────────────────────────────────────── */

%start <Surface_ast.program> program

%%

/* ─── Program ───────────────────────────────────────────────────────── */

program:
  | decls = list(top_decl) EOF        { decls }

top_decl:
  | fnd = functor_decl                { fnd }
  | IMPORT s = STR_LIT                 { TopImport (s, mk_loc $startpos $endpos) }
  | IMPORT q = QIDENT                  { let (m,n) = split_qident q in
                                         TopImportSym (m, n, None, mk_loc $startpos $endpos) }
  | IMPORT q = QIDENT AS a = IDENT     { let (m,n) = split_qident q in
                                         TopImportSym (m, n, Some a, mk_loc $startpos $endpos) }
  | IMPORT q = QIDENT FROM sp = IDENT  { let (m,n) = split_qident q in
                                         TopImportFrom (m, n, sp, mk_loc $startpos $endpos) }
  | t = place_decl                    { t }
  | fd = fun_decl                     { TopFun fd }
  | md = move_decl                    { TopMove md }
  | vd = view_decl                    { TopView vd }
  | rd = reduction_decl               { TopReduction rd }
  | od = standalone_op                { TopOperation od }
  | gm = geom_morphism_decl           { TopGeomMorphism gm }
  | ld = top_let                      { ld }

  | td = topos_decl                   { TopTopos td }
  | mp = morph_decl                   { TopMorph mp }
  | nt = nat_transform_decl           { TopNatTransform nt }

(* topos as a first-class declaration: zero or more `morphism` lines and
 * zero or more props, in one `where` block; the places of the topos live in
 * their own files beside it. See examples/kw_topos_block/bank (morphisms and
 * a prop with a body) and examples/c_prop_abstract/bank (an abstract prop).
 *
 * The props are subobject classifiers: given one or more objects of the topos,
 * a `prop` is a function into the classifier Omega (the proposition type). It
 * desugars internally to a fun_decl with return type proposition, but
 * syntactically it signals the categorical intent (a sub-object versus an
 * arbitrary function). *)
(* topos-per-space: a topos declares neither `objects { }`, nor `at Space`,
 * nor `in World` in the surface. The objects are inferred from the
 * filesystem (one source file per object) by a separate pass; the at/in
 * bindings are likewise inferred. The parser therefore produces a well-formed
 * topos_decl with empty objects and no at/in: tp_objects = [], tp_at_space =
 * None, tp_world = None. What the surface declares is its morphisms (one
 * `morphism` line each) and its props. *)
topos_decl:
  (* the NAMELESS form: the name derives from the file (num/num.yon -> num) —
     one name, one home, nothing to diverge. The named form is admitted too. *)
  | TOPOS_KW
    WHERE LBRACE
      morph_opt = topos_morphisms_opt
      props = list(topos_prop_decl)
    RBRACE
    { let stem =
        Filename.remove_extension
          (Filename.basename $startpos.Lexing.pos_fname) in
      { tp_name = stem;
        tp_anonymous = true;
        tp_world = None;
        tp_at_space = None;
        tp_objects = [];
        tp_morphisms = morph_opt;
        tp_props = props;
        tp_loc = mk_loc $startpos $endpos } }
  | TOPOS_KW name = IDENT
    WHERE LBRACE
      morph_opt = topos_morphisms_opt
      props = list(topos_prop_decl)
    RBRACE
    { { tp_name = name;
        tp_anonymous = false;
        tp_world = None;            (* inferred from the filesystem *)
        tp_at_space = None;         (* inferred from the filesystem *)
        tp_objects = [];            (* inferred from the filesystem *)
        tp_morphisms = morph_opt;
        tp_props = props;
        tp_loc = mk_loc $startpos $endpos } }

(* topos-per-space: no `at <SPACE>` annotation — the residence space is
 * inferred from the filesystem, so the topos surface does not carry it. *)

(* prop declaration as a subobject classifier.
 *   prop NAME(p1: T1, ..., pn: Tn) = EXPR
 *
 * Its type is proposition, implied by `prop`; no return type is
 * written. EXPR is a proposition in the tri-value Heyting algebra
 * (present/absent/unknown). *)
(* ∀x ∃y ...: each binds a variable; the statement follows in parentheses *)
quantifiers:
  | q = quantifier rest = quantifiers   { q :: rest }
  | q = quantifier                      { [q] }

quantifier:
  | FORALL x = IDENT   { (Forall, x) }
  | EXISTS x = IDENT   { (Exists, x) }

law_quantifiers:
  | q = law_quantifier rest = law_quantifiers   { q :: rest }
  | q = law_quantifier                          { [q] }

law_quantifier:
  | FORALL x = IDENT COLON t = type_expr   { (Forall, x, t) }
  | EXISTS x = IDENT COLON t = type_expr   { (Exists, x, t) }

(* in a prop the quantifier carries its type: `∀x : T`. The type
   is a place, named: a written type could go on with `(`, which opens the
   statement. *)
typed_quantifiers:
  | q = typed_quantifier rest = typed_quantifiers   { q :: rest }
  | q = typed_quantifier                            { [q] }

typed_quantifier:
  | k = quantifier_kw x = IDENT COLON t = IDENT   { (k, x, TyUser t) }

quantifier_kw:
  | FORALL   { Forall }
  | EXISTS   { Exists }

topos_prop_decl:
  (* no return type: `prop` already implies proposition, so writing it
     would only repeat it. *)
  | PROP_KW name = IDENT
    LPAREN params = param_list RPAREN
    EQ body = expr
    { { pr_name = name;
        pr_params = List.map (fun p -> (p.param_name, p.param_ty)) params;
        pr_quants = [];
        pr_body_opt = Some body;
        pr_loc = mk_loc $startpos $endpos } }
  (* with quantifiers, each carrying its type: `∀y : T` *)
  | PROP_KW name = IDENT
    LPAREN params = param_list RPAREN
    EQ q = typed_quantifiers LPAREN body = expr RPAREN
    { { pr_name = name;
        pr_params = List.map (fun p -> (p.param_name, p.param_ty)) params;
        pr_quants = q;
        pr_body_opt = Some body;
        pr_loc = mk_loc $startpos $endpos } }
  (* Abstract variant: signature only, no body. *)
  | PROP_KW name = IDENT
    LPAREN params = param_list RPAREN
    { { pr_name = name;
        pr_params = List.map (fun p -> (p.param_name, p.param_ty)) params;
        pr_quants = [];
        pr_body_opt = None;
        pr_loc = mk_loc $startpos $endpos } }

(* topos-per-space: no `in <World>` annotation — the world is inferred from
 * the filesystem. The IN token is used elsewhere (`place P in W`). *)

(* a topos declares its morphisms one `morphism` line each (morphism_decl),
 * not with the place-level `operation`. The result is a list of
 * operation_decl, the same record as for operations. *)
topos_morphisms_opt:
  |                                                 { [] }
  | ops = nonempty_list(morphism_decl)              { ops }

(* morph_decl.
 *
 * Syntax:
 *   morph LiftEU from Account to AccountEU {
 *     on object(s: State): EUState = ...
 *     on morphism deposit via deposit_eu
 *     on morphism withdraw via withdraw_eu
 *   }
 *
 * A morph is a morphism in the category of topoi (that is, a functor). Future
 * editions may add other kinds of morphisms (the geometric morphism,
 * geomorph, is already separate; one could imagine lex_morph,
 * regular_morph, etale_morph).
 *
 * The two aspects (on object and on morphism) are both optional and
 * orthogonal. They may appear in any order in the body. *)
morph_decl:
  | MORPH_KW name = IDENT FROM src = IDENT TO tgt = IDENT
    LBRACE items = list(morph_item) RBRACE
    { let on_obj = List.find_map
        (function MItemOnObject fd -> Some fd | _ -> None) items in
      let mm = List.filter_map
        (function MItemOnMorphism (a, b) -> Some (a, b) | _ -> None) items in
      let laws = List.filter_map
        (function MItemLaw l -> Some l | _ -> None) items in
      { mp_name = name; mp_on_error = None;
        mp_source = src;
        mp_target = tgt;
        mp_on_object = on_obj;
        mp_on_morphism_map = mm;
        mp_laws = laws;
        mp_loc = mk_loc $startpos $endpos } }

morph_item:
  (* `on object` / `on morphism` are two-word contextual phrases, not
   * reserved keywords: the parser reads two identifiers and validates
   * the strings, the same scheme used by the reduction `on` clause.
   * This keeps `on`, `object` and `morphism` free as user names. *)
  | tag = IDENT kind = IDENT
    LPAREN params = param_list RPAREN
    ret = option(return_type_decl)
    LBRACE body = stmt_list RBRACE
    { if tag <> "on" || kind <> "object" then
        failwith ("expected 'on object' clause in morph body, got '"
                  ^ tag ^ " " ^ kind ^ "'");
      (* on object uses an inline syntax without a redundant `fun` keyword. We
       * synthesize a fun_decl with a name derived from the morph context; the
       * real name is patched by the desugar (mp_name + "__on_object"). *)
      let fd = { fn_name = "__on_object";
                 fn_type_params = [];
                 fn_params = params;
                 fn_return = ret;
                 fn_on_error = None; fn_visits = []; fn_internal = false; fn_given = false; fn_home = None;
                 fn_body = body;
                 fn_loc = mk_loc $startpos $endpos } in
      MItemOnObject fd }
  (* An inline lambda as the body. Syntax:
   * `on object: fun(s: State): USDState => expr`. Equivalent to the block
   * { return expr }. *)
  | tag = IDENT kind = IDENT COLON FUN
    LPAREN params = param_list RPAREN
    ret = option(preceded(COLON, closed_type))
    FATARROW body_expr = expr
    { if tag <> "on" || kind <> "object" then
        failwith ("expected 'on object' clause in morph body, got '"
                  ^ tag ^ " " ^ kind ^ "'");
      let loc = mk_loc $startpos $endpos in
      let fd = { fn_name = "__on_object";
                 fn_type_params = [];
                 fn_params = params;
                 fn_return = ret;
                 fn_on_error = None; fn_visits = []; fn_internal = false; fn_given = false; fn_home = None;
                 fn_body = [SReturn (body_expr, loc)];
                 fn_loc = loc } in
      MItemOnObject fd }
  (* `morphism` is a keyword (MORPHISM_KW), so the `on morphism N via
   * M` clause consumes the keyword directly instead of reading it as an IDENT
   * with a string check. `on` stays a plain IDENT (it is NOT a keyword). *)
  | tag = IDENT MORPHISM_KW src_op = IDENT VIA_KW tgt_op = IDENT
    { if tag <> "on" then
        failwith ("expected 'on morphism' clause in morph body, got '"
                  ^ tag ^ " morphism'");
      MItemOnMorphism (src_op, tgt_op) }
  | LAW l = IDENT
    { (* one word for the obligations, on the morph as on the place *)
      MItemLaw l }

(* natural transformation.
 *
 * Syntax:
 *   nat transform Upgrade from LiftEU_v1 to LiftEU_v2 {
 *     for each State by upgrade_state
 *     for each USDState by upgrade_usd
 *   }
 *
 * Each binding `for each X by Y` declares that the component eta_X of the
 * naturality is realized by the fun (or reduction clause of the same name) Y.
 * Y must exist in scope (validated by the type checker). *)
(* `nat transform t from F to G { for each X by fnX }` — `nat transform`
 * is a two-word contextual phrase, not a reserved keyword pair: `nat`
 * and `transform` stay free as user identifiers. *)
nat_transform_decl:
  (* `is given`: the naturality is declared an axiom, accepted without a
     proof — as `is given` on a fun declares its body. *)
  | NAT kind = IDENT name = IDENT FROM src = IDENT TO tgt = IDENT
    given = boption(preceded(IS, GIVEN))
    LBRACE bindings = list(nat_transform_binding) RBRACE
    { if kind <> "transform" then
        failwith ("expected 'nat transform' declaration, got 'nat " ^ kind ^ "'");
      { nt_name = name; nt_given = given; nt_on_error = None;
        nt_source_morph = src;
        nt_target_morph = tgt;
        nt_components = [];
        nt_via_bindings = bindings;
        nt_loc = mk_loc $startpos $endpos } }

nat_transform_binding:
  | FOR EACH obj = IDENT BY tgt = IDENT
    { (obj, tgt) }



(* Geometric morphism as a first-class construct.
 *
 *   geomorph F from SiteA to SiteB {
 *     pull(x: TypeFromB): TypeInA { ... }
 *     push(x: TypeFromA): TypeInB { ... }
 *   }
 *)
geom_morphism_decl:
  | GEOM_MORPHISM name = IDENT
    FROM src_site = IDENT TO dst_site = IDENT
    LBRACE items = list(geom_morphism_item) RBRACE
    { build_geom_morphism name src_site dst_site items
        (mk_loc $startpos $endpos) }

geom_morphism_item:
  | PULL LPAREN params = param_list RPAREN
    ret = option(return_type_decl)
    LBRACE body = stmt_list RBRACE
    { GmItemPull { fn_name = "pull";
                   fn_type_params = [];
                   fn_params = params;
                   fn_return = ret;
                   fn_on_error = None; fn_visits = []; fn_internal = false; fn_given = false; fn_home = None;
                   fn_body = body;
                   fn_loc = mk_loc $startpos $endpos } }
  | PUSH LPAREN params = param_list RPAREN
    ret = option(return_type_decl)
    LBRACE body = stmt_list RBRACE
    { GmItemPush { fn_name = "push";
                   fn_type_params = [];
                   fn_params = params;
                   fn_return = ret;
                   fn_on_error = None; fn_visits = []; fn_internal = false; fn_given = false; fn_home = None;
                   fn_body = body;
                   fn_loc = mk_loc $startpos $endpos } }
  (* Categorical clauses declaring properties of the geometric morphism. The
     runtime reads them to derive the coordination shape. `exact pull` is
     RETIRED: f^* is left exact by definition in every geometric morphism —
     declaring the implied is noise (same reason adjunction retired); the
     flag below is stamped true at construction. `exact push` says something
     real: the exactness of f_* is never automatic. *)
  | EXACT_KW PUSH                                   { GmItemExactFLowerStar }

/* `x := e` defines x as e: `:=` reads "is defined as", the same symbol
   that defines a field (`side := Number`). x equals e by definition for its
   whole scope. */
top_let:
  | name = IDENT COLONEQ e = expr
    { TopLet (name, e, mk_loc $startpos $endpos) }

/* ─── Place declaration ─────────────────────────────────────────────── */

%inline place_kw:
  | PLACE     { false }
  | ERROR_KW  { true }   /* `error E { ... }` = sugar: a place marked is_error */

(* `place Number<64>` (numeric width, precedent heyting<64>) and
   `place Box<T>` (IDENT generics) share the `<`: ONE nonterminal keeps the
   grammar LR(1)-clean (two consecutive nullable `<`-starting nonterminals
   would conflict). Returns (width, tparams). *)
place_param:
  | x = IDENT                     { (x, None) }
  | x = IDENT COLON t = type_expr { (x, Some t) }

(* The last parameter is closed by `>`: the endpoint of a bare path would take it as a comparison,
   so a bare path is a parameter only before a comma. *)
last_place_param:
  | x = IDENT                       { (x, None) }
  | x = IDENT COLON t = closed_type { (x, Some t) }

place_param_list:
  | p = last_place_param                           { [p] }
  | p = place_param COMMA rest = place_param_list  { p :: rest }

place_params:
  | (* empty *)                                        { (None, []) }
  | LT n = NUM_LIT GT                                  { (Some (int_of_float n), []) }
  | LT ps = place_param_list GT
    { (None, ps) }

(* `place Number carried by number { }` — the carrier clause: the place is the
   declared face of that PRIMITIVE CODE (the prim name, not a layout: layout names are
   ambiguous — f64 realizes four codes — while the prim name keys prim_carrier,
   the one source of truth). A primitive is the place whose carrier is
   axiomatic instead of derived: the leaf of the carrier functor's recursion.
   Written `internal place P carried by C`, the representation is internal to
   the house: inside it the place is C; outside it the place is an abstract
   type, no literal is one of its points, no arithmetic of C applies, and its
   values come only from its own funs. The place itself stays usable
   everywhere: `internal` before `place` hides how it is carried, not the
   place (unlike `internal fun`, which hides the fun). *)
carried_clause:
  | CARRIED BY c = IDENT  { c }

(* What follows the name of a place, up to its uses: the carrier, the `is` of the
   carrier model, the `is` of an algebra. ONE nonterminal, so the `is` after
   `carried by C` is read by its next word (GIVEN or ALGEBRA) and the grammar
   stays LR(1). `place A carried by C is algebra` is an instance of an algebra
   on the carrier C, whose laws are certified on the machine of C;
   `carried by C is given` makes axioms of the laws the certification does not
   decide there. Returns (carrier, given, location of the carrier, is). *)
carrier_and_is:
  | (* empty *)                       { (None, false, None, None) }
  | ic = is_clause                    { (None, false, None, Some ic) }
  | c = carried_clause                { (Some c, false, Some (mk_loc $startpos $endpos), None) }
  | c = carried_clause IS GIVEN       { (Some c, true, Some (mk_loc $startpos $endpos), None) }
  | c = carried_clause ic = is_clause
    { (Some c, false, Some (mk_loc $startpos(c) $endpos(c)), Some ic) }
  | c = carried_clause IS GIVEN ic = is_clause
    { (Some c, true, Some (mk_loc $startpos(c) $endpos(c)), Some ic) }

(* `is algebra`: the place is an algebra, a theory its users are models of.
   The carrier is no longer written with `is`: `is C` and `is internal C` are
   refused with the form that replaced them. *)
is_clause:
  | IS ALGEBRA             { `Algebra }
  | IS c = IDENT
    { form_gone (Printf.sprintf
        "`is %s` after a place name is no longer the carrier: write `place P carried by %s`" c c) }
  | IS INTERNAL c = IDENT
    { form_gone (Printf.sprintf
        "`is internal %s` after a place name is no longer the carrier: write `internal place P carried by %s`" c c) }

(* `uses algebra A, B`: the place is a model of each, on the one carrier *)
place_uses_clause:
  | USES ALGEBRA names = separated_nonempty_list(COMMA, IDENT)   { names }

place_decl:
  | internal = boption(INTERNAL) is_err = place_kw name = IDENT
    wp = place_params
    ci = carrier_and_is
    uses = option(place_uses_clause)
    option(over_clause)
    oerr = option(on_error_clause)
    LBRACE mv = place_member_list RBRACE
    { let (carried, given, carried_loc, is_c) = ci in
      (* parsed again (an editor reads a file many times), a place is what this
         text says: an algebra it no longer writes is deduced again, or none *)
      (match is_c with
       | Some `Algebra ->
           Hashtbl.replace Surface_ast.algebra_places name ();
           Hashtbl.replace Surface_ast.algebra_written name ()
       | None ->
           Hashtbl.remove Surface_ast.algebra_places name;
           Hashtbl.remove Surface_ast.algebra_written name);
      (match carried, carried_loc with
       | Some c, Some l -> Hashtbl.replace Surface_ast.carrier_headers name (c, given, l)
       | _ -> Hashtbl.remove Surface_ast.carrier_headers name);
      (let (_, _, clauses, _) = mv in
       if List.exists (function PcCarriedBy _ -> true | _ -> false) clauses then
         failwith (Printf.sprintf
           "place %s: `carried by` is not written in the body of a place: the carrier of an instance of an algebra is in its header, `place %s carried by C { this < A ... }` (`carried by C is given` when its laws are axioms on C)" name name);
       match is_c, carried, carried_loc with
       | Some `Algebra, Some c, Some l ->
           Hashtbl.replace Surface_ast.carrier_models name [(c, given, l)]
       | _ -> Hashtbl.remove Surface_ast.carrier_models name);
      if internal && carried = None then
        failwith (Printf.sprintf
          "internal place %s has no carrier: `internal` hides how a place is carried, write `internal place %s carried by C`" name name);
      let fusion = Option.map (fun c -> (c, internal)) carried in
      let (members, variants, clauses, _n_arrows) = mv in
      (* ONE production: a place, with or without arms; `error` is the same
         production marked. The canonical clauses may be written in the header
         (deprecated synonym) or as body lines (stage 4); the two merge here
         and a duplicate is rejected. *)
      let merge what header body =
        match header, body with
        | Some _, Some _ ->
            failwith ("place '" ^ name ^ "': " ^ what
                      ^ " declared both in the header and in the body")
        | Some x, None | None, Some x -> Some x
        | None, None -> None in
      let fold_clause what sel =
        List.fold_left (fun acc c ->
          match sel c with
          | None -> acc
          | Some x ->
              (match acc with
               | Some _ -> failwith ("place '" ^ name ^ "': " ^ what
                                     ^ " declared twice in the body")
               | None -> Some x)) None clauses in
      let b_sub  = fold_clause "subcontains" (function PcSubcontains x -> Some x | _ -> None) in
      let b_oerr = fold_clause "on error" (function PcOnError x -> Some x | _ -> None) in
      let ext  = b_sub in   (* the mono is a body clause only: this < B *)
      let oerr = merge "on error" oerr b_oerr in
      if is_err && oerr <> None then
        failwith ("error '" ^ name ^ "': an error place takes only "
                  ^ "subcontains (no on error)");
      if is_err && variants <> [] then
        failwith ("error '" ^ name ^ "': an error place declares fields, "
                  ^ "not `this >` arms");
      let (width, all_params) = wp in
      let tparams = List.map fst all_params in
      let term_params = List.filter_map (fun (x, t) -> Option.map (fun t -> (x, t)) t) all_params in
      if term_params <> [] then
        Hashtbl.replace Surface_ast.place_term_params name (tparams, term_params);
      (* the house gives the name: retag this body's hoisted funs *)
      (let (_, _, _, n_arrows) = mv in
       Parser_state.retag_home name n_arrows);
      (* collision fence at the SOURCE: the prelude owns its four names. *)
      (if List.mem name ["Number"; "Text"; "Boolean"; "Unit"]
          && fusion = None then
         failwith (Printf.sprintf
           "place %s collides with the prelude place of the same name: the             prelude owns it (rename yours)" name));
      (match fusion with
       | Some (_, true) ->
           Hashtbl.replace Surface_ast.internal_carrier_sites
             ($startpos.Lexing.pos_fname, $startpos.Lexing.pos_lnum,
              $startpos.Lexing.pos_cnum - $startpos.Lexing.pos_bol) ()
       | _ -> ());
      (match uses with
       | Some names -> Hashtbl.replace Surface_ast.place_algebras name names
       | None -> ());
      let fusion = Option.map fst fusion in
      TopPlace { pd_name = name;
                 pd_type_params = tparams; pd_term_params = term_params;
                 pd_fusion = fusion;
                 pd_width = width;
                 pd_arms = variants;
                 pd_world = "__INFER";
                 pd_members = members;
                 pd_laws = List.filter_map
                   (function FoLaw (l, _) -> Some l | _ -> None) members;
                 pd_subcontains = ext;
                 pd_is_error = is_err;
                 pd_on_error = oerr;
                 pd_loc = mk_loc $startpos $endpos } }
(* Slice category: a place over X. The inhabitants of the place carry a
 * canonical reference to an instance of X. *)
over_clause:
  | OVER IDENT
    { (form_gone "place P over X is gone: a family over X is a place with a projection to X, a field or a fun; its fibres are said in the laws" : unit) }

(* place P ... on error E — an error morphism P -> E. `on` is read as a
 * plain identifier and validated contextually, the same scheme used by
 * the morph body clauses: `on` stays free as a user name. *)
on_error_clause:
  | ON_ERROR e = IDENT  { e }

field_or_cell:
  | f = field_decl                          { FoField f }
  | c = cell_decl                           { FoCell c }

(* The body of a place: it groups its data members (fields, cells) and its
   behaviour (the arrows). Data members stay in pd_members; each arrow is
   emitted as a synthetic top-level declaration via Parser_state, so the rest
   of the front-end sees it as an ordinary top-level arrow while the source
   keeps it inside the place. *)
place_member_list:
  | items = member_items
    { let members =
        List.filter_map (function PbiMember fc -> Some fc | _ -> None) items in
      let variants =
        List.concat_map (function PbiVariants vs -> vs | _ -> []) items in
      let clauses =
        List.filter_map (function PbiClause c -> Some c | _ -> None) items in
      let n_arrows =
        List.length (List.filter (function PbiArrow -> true | _ -> false) items) in
      (members, variants, clauses, n_arrows) }

(* `this > A :U B :U ...` — the coproduct clause. It names the arms this place
   is the sum of; each arm is a variant (an existing place, optionally with a
   payload). Reuses the `variant` grammar shared with `inductive`. *)
variant_clause:
  | THIS GT vs = separated_nonempty_list(COLON_U, arm) ARMS_END   { vs }

member_items:
  | (* empty *)                                     { [] }
  | m = place_member rest = member_items            { m :: rest }
  | o = bare_operation rest = members_after_bare    { PbiMember (FoOp o) :: rest }

members_after_bare:
  | (* empty *)                                       { [] }
  | m = place_member_no_on_error rest = member_items  { m :: rest }
  | o = bare_operation rest = members_after_bare      { PbiMember (FoOp o) :: rest }

place_member:
  | m = place_member_no_on_error          { m }
  | ON_ERROR e = IDENT
    { PbiClause (PcOnError e) }

place_member_no_on_error:
  | fc = field_or_cell                    { PbiMember fc }
  | vs = variant_clause                   { PbiVariants vs }
  /* an operation is a mediated arrow, listed with the other arrows; a law is
     an algebraic obligation on the list. There is no `with effects` block —
     effectfulness is a theorem of the list. */
  | od = operation_decl                   { PbiMember (FoOp od) }
  | LAW l = IDENT                         { PbiMember (FoLaw (l, None)) }
  /* no quantifier: the statement follows the name, to the end of the line */
  | LAW l = IDENT LAW_STATEMENT body = expr g = boption(preceded(IS, GIVEN))
    { match body with
      | EParen _ -> failwith (Printf.sprintf
          "law %s: the statement follows the name without parentheses: they only group" l)
      | _ -> PbiMember (FoLaw (l, Some { ls_quants = []; ls_body = body; ls_given = g })) }
  | LAW l = IDENT q = law_quantifiers COMMA body = expr g = boption(preceded(IS, GIVEN))
    { PbiMember (FoLaw (l, Some { ls_quants = q; ls_body = body; ls_given = g })) }
  /* the quantifier without its type is the old form: refused, the new one shown */
  | LAW l = IDENT q = quantifiers LPAREN expr RPAREN boption(preceded(IS, GIVEN))
    { untyped_quantifier l q }
  | LAW l = IDENT q = quantifiers COMMA expr boption(preceded(IS, GIVEN))
    { untyped_quantifier l q }
  /* the canonical clauses as body lines. `on` stays a bare IDENT
     (the header's contextual-keyword tactic), validated in the action. */
  | OVER IDENT
    { form_gone "place P over X is gone: a family over X is a place with a projection to X, a field or a fun; its fibres are said in the laws"  }
  /* the mono as containment arrow: `this < B` = this ⊂ B, a sub-object of B
     (mirror of the coproduct's `this > arms` = this ⊃ arms). The AST clause
     is PcSubcontains. */
  | THIS LT base = IDENT                  { PbiClause (PcSubcontains base) }
  /* in an algebra: the carrier C is a model, with the machine's operation
     for each symbol; its laws are certified like those of any model */
  | CARRIED BY c = IDENT g = boption(preceded(IS, GIVEN))
    { PbiClause (PcCarriedBy (c, g, mk_loc $startpos $endpos)) }
  | fd = fun_decl                         { Parser_state.push_decl (TopFun fd); PbiArrow }
  | md = move_decl                        { Parser_state.push_decl (TopMove md); PbiArrow }
  | fct = functor_decl                    { Parser_state.push_decl fct; PbiArrow }
  | gm = geom_morphism_decl               { Parser_state.push_decl (TopGeomMorphism gm); PbiArrow }
  | vd = view_decl                        { Parser_state.push_decl (TopView vd); PbiArrow }
  | rd = reduction_decl                   { Parser_state.push_decl (TopReduction rd); PbiArrow }
  | mp = morph_decl                       { Parser_state.push_decl (TopMorph mp); PbiArrow }
  | nt = nat_transform_decl               { Parser_state.push_decl (TopNatTransform nt); PbiArrow }


field_decl:
  | name = IDENT t = type_expr
    { { fd_name = name; fd_ty = t;
        fd_loc = mk_loc $startpos $endpos } }
  (* `side := number` — the explicit "has a field" binder. Same field, the
     `:=` just makes the product component read as a definition and removes any
     ambiguity with a bare arm name. *)
  | name = IDENT COLONEQ t = type_expr
    { { fd_name = name; fd_ty = t;
        fd_loc = mk_loc $startpos $endpos } }

(* A custom cell inside a place.
 *   cell <name> from <src> to <tgt>
 *
 * src and tgt are expressions denoting lower-dimensional cells. *)
cell_decl:
  | CELL name = IDENT FROM src = expr TO tgt = expr
    { { cell_name = name; cell_src = src; cell_tgt = tgt;
        cell_loc = mk_loc $startpos $endpos } }

operation_decl:
  (* a constant of an algebra: no parentheses *)
  | OPERATION name = IDENT ret = return_type_decl sym = option(op_symbol)
    alg = option(uses_algebra_clause)
    { { op_name = name; op_symbol = sym; op_params = []; op_return = Some ret;
        op_on_error = None;
        op_algebra = alg;
        op_loc = mk_loc $startpos $endpos } }
  (* `) on error E : T` — the clause sits BEFORE the
     return type, and the `:` after E disambiguates (no place member can
     start with `:`). Return type MANDATORY with the clause. *)
  | OPERATION name = IDENT LPAREN params = param_list RPAREN t = operation_tail
    { operation_with_params name params t (mk_loc $startpos $endpos) }

(* What follows the parameters of an operation, when something does. *)
operation_tail:
  | e = on_error_clause ret = option(return_type_decl) sym = option(op_symbol)
    alg = option(uses_algebra_clause)
    { (Some e, ret, sym, alg) }
  | ret = return_type_decl sym = option(op_symbol) alg = option(uses_algebra_clause)
    { (None, Some ret, sym, alg) }
  | sym = op_symbol alg = option(uses_algebra_clause)
    { (None, None, Some sym, alg) }
  | alg = uses_algebra_clause
    { (None, None, None, Some alg) }

(* An operation that ends with its parameters. An `on error` after them is its clause, so the
   member after it does not begin with `on error` (members_after_bare). *)
bare_operation:
  | OPERATION name = IDENT LPAREN params = param_list RPAREN
    { operation_with_params name params (None, None, None, None) (mk_loc $startpos $endpos) }

(* A topos's morphism declaration. Mirrors operation_decl but uses the
 * `morphism` keyword (MORPHISM_KW) instead of `operation`, and produces the
 * SAME operation_decl record (op_functorial = false, op_algebra = None). This
 * keeps `operation` for place members and `morphism` for topos morphisms,
 * while the downstream compiler keeps seeing operation_decl. *)
morphism_decl:
  | MORPHISM_KW name = IDENT LPAREN params = param_list RPAREN
    ret = option(return_type_decl)
    { { op_name = name; op_symbol = None; op_params = params; op_return = ret; op_on_error = None;

        op_algebra = None;
        op_loc = mk_loc $startpos $endpos } }

(* `as "+"`: the operator symbol that writes the operation *)
op_symbol:
  | AS s = STR_LIT   { s }

(* operation uses algebra <Name> — instantiates a catalog algebra *)
uses_algebra_clause:
  | USES ALGEBRA name = IDENT  { name }

(* A top-level functor as a named declaration.
 * `functor F(params) from W to V (law ...)* { body }` is sugar for a function
 * F that returns the corresponding functor-lambda. This reuses all the
 * (syntactic and semantic) law checking already done on EFunctorLam. *)
functor_decl:
  | FUNCTOR name = IDENT LPAREN params = separated_list(COMMA, lambda_param) RPAREN
    FROM from_w = IDENT TO to_w = IDENT
    laws = functor_laws
    LBRACE RETURN body = expr RBRACE
    { TopFunctor {
        ft_name = name; ft_on_error = None;
        ft_from_world = from_w;
        ft_to_world = to_w;
        ft_params = List.map (fun (n, t) -> (n, t)) params;
        ft_body = body;
        ft_laws = laws;
        ft_loc = mk_loc $startpos $endpos;
      } }

(* The functor laws declared on a functor-lambda. *)
functor_law:
  | LAW name = IDENT  { name }

functor_laws:
  | %prec CLAUSE_END                          { [] }
  | l = functor_law rest = functor_laws       { l :: rest }

standalone_op:
  | o = operation_decl                    { o }
  | o = bare_operation                    { o }

return_type_decl:
  | COLON t = type_expr                   { t }

param_list:
  | items = separated_list(COMMA, param)  { items }

param:
  | name = IDENT COLON t = type_expr
    { { param_name = name; param_ty = t } }
  (* A parameter without an annotation becomes the marker TyUser "_", which
   * Hm_infer resolves: fixed by the uses in the body, or generalized. *)
  | name = IDENT
    { { param_name = name; param_ty = TyUser "_" } }

(* A lambda_param is a (string * ty) pair, not a record. Used only in the
   ELam constructor. *)
lambda_param:
  | name = IDENT COLON t = type_expr
    { (name, t) }
  | name = IDENT
    { (name, TyPrim "unknown") }

/* ─── Type expressions ──────────────────────────────────────────────── */

/* type_atom + arrow chain.
 * Syntax: T -> U -> V parses as T -> (U -> V) (right-associative). */
type_expr:
  (* a path: the carrier is inferred from the endpoints (Tycheck.elaborate_id_sugar) *)
  | PATH_TYPE x = expr EQ y = expr
    { path_type x y }
  (* a path has two ends *)
  | PATH_TYPE x = expr EQ y = expr EQ z = expr
    { refuse_bare_meet [x; y; z];
      form_gone "a path has two ends: a = b = c has no reading in a type" }
  | PATH_TYPE m = path_meet
    { m }
  | t = open_type
    { t }
  | t = arrow_type
    { t }

(* A type that does not end with the endpoint of a bare path, which would take a `>` or a `=>`
   that follows as a comparison or an implication. *)
(* before a `>` that closes, and before the `=>` of a lambda's body *)
closed_type:
  (* a conjunction of paths: the meet is the product *)
  | PATH_TYPE m = path_meet
    { m }
  | t = closed_open_type
    { t }
  | t = closed_arrow_type
    { t }

(* The same forms, closed: their last body is a closed type. *)
closed_open_type:
  | PI x = IDENT COLON a = type_expr COMMA b = closed_type
    { TyPi (x, a, b) }
  | SIGMA x = IDENT COLON a = type_expr COMMA b = closed_type
    { TySigma (x, a, b) }

closed_arrow_type:
  | a = type_atom
    { a }
  | a = arrow_domain ARROW b = closed_arrow_codomain
    { TyArrow (a, b) }
  | LPAREN a = type_expr COMMA rest = separated_nonempty_list(COMMA, type_expr) RPAREN ARROW b = closed_arrow_codomain
    { List.fold_right (fun d c -> TyArrow (d, c)) (a :: rest) b }

closed_arrow_codomain:
  | t = closed_arrow_type { t }
  | t = closed_open_type { t }

(* The forms whose body extends to the right as far as it can: at the top of the types, and as
   the codomain of an arrow. *)
open_type:
  | PI x = IDENT COLON a = type_expr COMMA b = type_expr
    { TyPi (x, a, b) }
  | SIGMA x = IDENT COLON a = type_expr COMMA b = type_expr
    { TySigma (x, a, b) }

(* The arrow, to the right: T -> U -> V is T -> (U -> V). The arguments of a fun are a product
   as a domain, `(A, B) -> C`; the same parentheses with no arrow are the product. *)
arrow_type:
  | a = type_atom
    { a }
  | a = arrow_domain ARROW b = arrow_codomain
    { TyArrow (a, b) }
  | LPAREN a = type_expr COMMA rest = separated_nonempty_list(COMMA, type_expr) RPAREN ARROW b = arrow_codomain
    { List.fold_right (fun d c -> TyArrow (d, c)) (a :: rest) b }

arrow_codomain:
  | t = arrow_type { t }
  | t = open_type { t }

(* (a = b) ∧ (c = d) in a type is the non-dependent product of the two paths: its
   values are built with pair and read with fst and snd. Left-associative, as ∧
   among the expressions; each `=` stands in its parentheses. *)
path_meet:
  | a = parenthesized_path AMPAMPQ b = parenthesized_path
    { TySigma ("_", a, b) }
  | m = path_meet AMPAMPQ b = parenthesized_path
    { TySigma ("_", m, b) }

parenthesized_path:
  | LPAREN x = expr EQ y = expr RPAREN
    { path_type x y }

named_type:
  (* a term parameter's argument: an arrow of another place, by name *)
  | home = IDENT DOT name = IDENT
    { TyUser (home ^ "__" ^ name) }
  (* Type application at use: `Box<number>`, `HashMap<text, number>`.
     List/Map/Wire map to their own nodes; any other name applied to
     arguments is a TyApp. Wrong arity on List/Map/Wire fails at parse
     time. *)
  | name = IDENT LT args = type_argument_list GT
    { (* The container types ARE generics: List<T>, Map<K,V> and Wire<T>,
         the channel (what produce, spawn and a subscription give), have
         dedicated nodes. Wrong arity is an honest parse-time failure, not a
         silent TyApp. *)
      match name, args with
      | "Map", [k; v] -> TyMap (k, v)
      | "Wire", [t] -> TyChannel t
      | ("Map" | "Wire"), _ ->
          failwith (Printf.sprintf
            "%s expects %s type argument(s): Map<K, V> | Wire<T>"
            name (if name = "Map" then "2" else "1"))
      | _ -> TyApp (name, args) }
  | name = IDENT
    { (* prelude fusion, canonicalized AT THE SOURCE: the capitalized face
         and its primitive code are one object; parsing them to one node
         means no comparator downstream can ever tell them apart (the same
         move as the Text/text normalization in desugar, one layer up). *)
      match Surface_ast.prim_of_face name, name with
      | Some prim, _ -> TyPrim prim
      | None, ("number" | "text" | "boolean" | "unit" | "proposition") when
          not (let f = $startpos.Lexing.pos_fname in
               (* the prelude and the kernel corpus may speak the codes *)
               let has sub =
                 let ls = String.length sub and lf = String.length f in
                 let rec go i = i + ls <= lf
                   && (String.sub f i ls = sub || go (i + 1)) in
                 go 0 in
               has "prelude/") ->
          failwith (Printf.sprintf
            "type `%s` is the kernel code: write `%s` (the prelude place)"
            name (if name = "proposition" then "Omega" else String.capitalize_ascii name))
      | None, _ -> TyUser name }

(* An atom of a type: a domain of an arrow is one, but for the product, whose parentheses before an
   arrow are the arguments of a fun. *)
(* An argument of a type: an atom, or a Π or a Σ, whose body ends at the comma or at `>`; the last
   is closed by `>`, which the endpoint of a bare path would take as a comparison. *)
type_argument:
  | t = type_atom { t }
  | t = open_type { t }

last_type_argument:
  | t = type_atom { t }
  | t = closed_open_type { t }

type_argument_list:
  | t = last_type_argument                            { [t] }
  | t = type_argument COMMA rest = type_argument_list { t :: rest }

type_atom:
  | t = arrow_domain { t }
  (* (K, V) is the non-dependent product, the Sigma whose fibre ignores its point: values
     by pair, read by fst and snd. *)
  | LPAREN a = type_expr COMMA rest = separated_nonempty_list(COMMA, type_expr) RPAREN
    { match rest with
      | [b] -> TySigma ("_", a, b)
      | _ -> form_gone "a product has two components: (A, B, C) has no reading in a type, the components nest as (A, (B, C))" }

arrow_domain:
  | TYPE_KW
    { TyUniverse 0 }
  | n = TYPE_LEVEL
    { TyUniverse n }
  | PI LPAREN
    { form_gone "Pi(x: A). B is gone: a dependent function is written \xce\xa0x : A, B" }
  | SIGMA LPAREN
    { form_gone "Sigma(x: A). B is gone: a dependent pair is written \xce\xa3x : A, B" }
  (* the old forms *)
  | ID LPAREN type_expr COMMA expr COMMA expr RPAREN
    { form_gone "the type of a path is written x = y: Id(A, x, y) is gone, its carrier is read off the endpoints" }
  | SAME LPAREN expr COMMA expr RPAREN
    { form_gone "the type of a path is written x = y: Same(x, y) is gone" }
  | PATHP LPAREN i = IDENT COMMA a = type_expr COMMA x = IDENT COMMA y = IDENT RPAREN
    { TyPathP ((i, a), TyTermExpr (EVar (x, mk_loc $startpos $endpos)), TyTermExpr (EVar (y, mk_loc $startpos $endpos))) }
  | EL LPAREN c = expr RPAREN
    { TyEl (TyTermExpr c) }   (* c may be an APPLIED code El(Fam(x)), not just a bare name *)
  | t = named_type { t }
  | IDENT IN
    { form_gone "`T in A, B` is not a type: a currency is a place, not an annotation on a type" }
  | first = IDENT PIPE rest = separated_nonempty_list(PIPE, variant)
    { TySum ({v_name = first; v_args = []} :: rest) }
  | name = IDENT LPAREN args = separated_list(COMMA, type_expr) RPAREN
    PIPE rest = separated_nonempty_list(PIPE, variant)
    { TySum ({v_name = name; v_args = args} :: rest) }
  | HEYT_INT_KW LT n = NUM_LIT GT
    { TyHeytInt (int_of_float n) }
  (* The move handle type "move from W1 to W2". Lets a move be passed as a
   * parameter. *)
  | MOVE FROM w1 = IDENT TO w2 = IDENT
    { TyMoveHandle (Some w1, Some w2) }
  (* tipo reduction handle
   * "reduction of P". Allows passing a reduction as a parameter. *)
  | REDUCTION OF p = IDENT
    { TyReductionHandle (Some p) }
  (* tipo morph handle
   * "morph from S1 to S2" (cross-Space natural transformation). *)
  | MORPH_KW FROM s1 = IDENT TO s2 = IDENT
    { TyMorphHandle (Some s1, Some s2) }
  (* The view handle type "view of P" (a representable functor). *)
  | VIEW OF p = IDENT
    { TyViewHandle (Some p) }
  | LPAREN t = type_expr RPAREN
    { t }
  (* Comprehension { x : A where P }: the subobject of A carved out by the
     mere-proposition fibre P (which may mention x). Desugars to the dependent
     pair Sigma(x:A). P, whose first projection is a mono exactly when P is a
     mere proposition. We use the WHERE keyword as separator rather than PIPE,
     because PIPE is already the sum-type separator (A | B | C) and reusing it
     here creates a genuine parse ambiguity. The fibre is written as a type
     (proposition-as-type, HoTT reading), keeping types and terms separated. *)
  | LBRACE x = IDENT COLON a = type_expr WHERE p = type_expr RBRACE
    { TySigma (x, a, p) }

hit_branch:
  | ctor = IDENT FATARROW v = expr { (ctor, PatVars [], v) }
  (* `Place as w =>` — classify-and-bind: `as` in the same trade it has in
     field patterns (bind to a name), applied to the whole section. *)
  | ctor = IDENT AS w = IDENT FATARROW v = expr { (ctor, PatWitness w, v) }
  (* the literals as patterns on the fused Boolean: `match b { true => ..,
     false => .. }` — they NAME the kernel arms tt/ff. *)
  | b = BOOL_LIT FATARROW v = expr { ((if b then "true" else "false"), PatVars [], v) }
  (* more payloads: the tuple of the binders, a product *)
  | ctor = IDENT AS LPAREN vars = separated_nonempty_list(COMMA, IDENT) RPAREN FATARROW v = expr
    { (ctor, PatVars vars, v) }
  (* the old form: the parentheses are for products *)
  | ctor = IDENT LPAREN vars = separated_list(COMMA, IDENT) RPAREN FATARROW expr
    { form_gone (match vars with
        | [] -> Printf.sprintf "a pattern with no payload is the bare name: %s =>" ctor
        | [x] -> Printf.sprintf "a pattern on a payload is written %s as %s =>" ctor x
        | _ -> Printf.sprintf "a pattern on a payload is written %s as (%s) =>" ctor
                 (String.concat ", " vars)) }
  /* the co-mediatrice: field names bind projections BY NAME — the mirror of
     `Cons ⟨ head 5 tail rest ⟩`. `head` binds as itself, `head as h`
     renames. Unmentioned fields are discarded. */
  | ctor = IDENT LBRACE fs = list(pat_field) RBRACE FATARROW v = expr
    { (match List.find_opt (fun (f, _) ->
          String.length f > 1 && f.[0] = '_' && f.[1] >= '0' && f.[1] <= '9') fs with
       | Some _ ->
           failwith (Printf.sprintf
             "a pattern on a payload is written %s as x =>, or %s as (x, y) => for more \
              payloads: the braces are for the fields of a place" ctor ctor)
       | None -> ());
      (ctor, PatFields fs, v) }

pat_field:
  | f = IDENT              { (f, f) }
  | f = IDENT AS b = IDENT { (f, b) }


variant:
  | name = IDENT
    { { v_name = name; v_args = [] } }
  (* the literals as ARM NAMES (prelude Boolean: `this > true :U false`).
     One name only — the tt/ff translation layer is dead. *)
  | b = BOOL_LIT
    { { v_name = (if b then "true" else "false"); v_args = [] } }
  | name = IDENT LPAREN args = separated_list(COMMA, type_expr) RPAREN
    { { v_name = name; v_args = args } }

arm:
  (* an arm is a name and its payload, as a field is a name and a type *)
  | name = IDENT args = list(named_type)
    { { v_name = name; v_args = args } }
  | b = BOOL_LIT
    { { v_name = (if b then "true" else "false"); v_args = [] } }
  (* a path is no arm: it is a cell, a law of the place *)
  | name = IDENT list(named_type) COLON PATH_TYPE expr EQ expr
    { form_gone (Printf.sprintf
        "a path is not an arm: it is a cell of the place: write law %s source = target" name) }
  (* the old form: the parentheses are for products *)
  | name = IDENT LPAREN first = separated_list(COMMA, type_expr) RPAREN
    { let show = function
        | TyUser n -> n
        | TyPrim p -> String.capitalize_ascii p
        | TyApp (n, _) -> n ^ "<..>"
        | _ -> "T" in
      form_gone (Printf.sprintf
        "the payload of arm %s is written after its name, without parentheses: this > %s %s"
        name name (String.concat " " (List.map show first))) }

(* A named sum type is a coproduct place: `place Tree { this > Leaf :U Node(Tree, Tree) }`
   (see place_decl, whose pd_arms carry the `this >` clause). The
   `variant` grammar above is shared with that clause; a constructor argument that
   names the type being defined (Tree) is a plain type_expr (TyUser "Tree"), so
   recursion is expressible. There is no separate `inductive`/`place X = ...` form. *)

(* No stream_modifier / stream_mod_list: BUFFER/DROP would be inert. *)

(* x.f1.f2: the fields after the head, as one path *)
field_path:
  | f = IDENT                                      { [f] }
  | f = IDENT DOT rest = field_path                { f :: rest }

ident_list:
  | x = IDENT                                      { [x] }
  | x = IDENT COMMA rest = ident_list              { x :: rest }

/* ─── Function declaration ──────────────────────────────────────────── */

fun_decl:
  (* `is given` — the axiomatic body (Java's `native`): the signature lives
     nel linguaggio, la realizzazione è cablata nel compilatore. Il tycheck
     verifica che esista davvero. Niente graffe: un corpo vuoto direbbe
     "returns nothing", this says "the body is elsewhere, and it is a
     fact". *)
  | internal = boption(INTERNAL) proof = boption(PROOF) FUN name = IDENT
    tparams = type_params_opt
    LPAREN params = param_list RPAREN
    oerr = option(on_error_clause)
    ret = option(return_type_decl)
    visits = visits_clause
    IS GIVEN
    { (if oerr <> None && ret = None then
         failwith (Printf.sprintf
           "fun %s: `on error` requires an explicit return type \
            (`) on error E : T`)" name));
      mark_proof proof { fn_name = name; fn_type_params = bound_params tparams (mk_loc $startpos $endpos); fn_params = params;
        fn_return = ret; fn_on_error = oerr;
        fn_visits = visits; fn_internal = internal; fn_given = true;
        fn_home = None;
        fn_body = []; fn_loc = mk_loc $startpos $endpos } }
  (* no parentheses: a point 1 -> X, whose purity the checker holds it to *)
  | internal = boption(INTERNAL) proof = boption(PROOF) FUN name = IDENT tparams = type_params_opt
    ret = option(return_type_decl) visits = visits_clause IS GIVEN
    { let loc = mk_loc $startpos $endpos in
      Hashtbl.replace Surface_ast.bare_nullary_decls (loc.file, loc.start_line, loc.start_col) ();
      mark_proof proof { fn_name = name; fn_type_params = bound_params tparams loc; fn_params = [];
        fn_return = ret; fn_on_error = None;
        fn_visits = visits; fn_internal = internal; fn_given = true;
        fn_home = None; fn_body = []; fn_loc = loc } }
  | internal = boption(INTERNAL) proof = boption(PROOF) FUN name = IDENT tparams = type_params_opt
    ret = option(return_type_decl) visits = visits_clause LBRACE body = stmt_list RBRACE
    { let loc = mk_loc $startpos $endpos in
      Hashtbl.replace Surface_ast.bare_nullary_decls (loc.file, loc.start_line, loc.start_col) ();
      mark_proof proof { fn_name = name; fn_type_params = bound_params tparams loc; fn_params = [];
        fn_return = ret; fn_on_error = None;
        fn_visits = visits; fn_internal = internal; fn_given = false;
        fn_home = None; fn_body = body; fn_loc = loc } }
  | boption(INTERNAL) boption(PROOF) FUN name = IDENT type_params_opt option(return_type_decl)
    visits_clause IS GIVEN LBRACE stmt_list RBRACE
    { failwith (Printf.sprintf
        "fun %s is given and has a body: `is given` declares that the body is \
         the compiler's primitive, a body declares it is this one; write one \
         of the two" name) }
  (* `is given` and a body exclude each other: `is given` says the body is
     the compiler's (a primitive), a body says it is this one. *)
  | boption(INTERNAL) boption(PROOF) FUN name = IDENT type_params_opt
    LPAREN param_list RPAREN option(on_error_clause) option(return_type_decl)
    visits_clause IS GIVEN LBRACE stmt_list RBRACE
    { failwith (Printf.sprintf
        "fun %s is given and has a body: `is given` declares that the body is \
         the compiler's primitive, a body declares it is this one; write one \
         of the two" name) }
  | internal = boption(INTERNAL) proof = boption(PROOF) FUN name = IDENT
    tparams = type_params_opt
    LPAREN params = param_list RPAREN
    oerr = option(on_error_clause)
    ret = option(return_type_decl)
    visits = visits_clause
    LBRACE body = stmt_list RBRACE
    { (* UNIFORM order across the arrow family: `) on error E : T` — after E
         comes `:`, which no other construct can start, so the clause is
         unambiguous in every host (the operation lesson). The return type is
         MANDATORY with `on error`: an arrow that can fail declares what it
         returns when it succeeds. *)
      (if oerr <> None && ret = None then
         failwith (Printf.sprintf
           "fun %s: `on error` requires an explicit return type \
            (`) on error E : T`)" name));
      mark_proof proof { fn_name = name; fn_type_params = bound_params tparams (mk_loc $startpos $endpos); fn_params = params;
        fn_return = ret; fn_on_error = oerr;
        fn_visits = visits; fn_internal = internal; fn_given = false; fn_home = None;
        fn_body = body; fn_loc = mk_loc $startpos $endpos } }

/* Optional type parameters: <A>, <A, B>, or empty. */
type_params_opt:
  | (* empty *)                                   { [] }
  | LT ps = separated_nonempty_list(COMMA, type_param) GT
                                                  { ps }
  | LT_TYPE_ARGS names = separated_nonempty_list(COMMA, IDENT) GT
                                                  { List.map (fun n -> (n, None)) names }

(* `T uses Monoid`: a parameter whose instances are the models of a signature *)
type_param:
  | t = IDENT                                     { (t, None) }
  | t = IDENT USES a = IDENT                      { (t, Some a) }

visits_clause:
  | (* empty *)                           { [] }
  | VISITS ids = ident_list               { ids }

/* ─── Move declaration ─────────────────────────────────────────────── */

move_decl:
  | MOVE name = IDENT FROM src = IDENT TO dst = IDENT
    caps = optional_requires
    LBRACE body = list(mapping_decl) RBRACE
    { { mv_name = name; mv_from = [src]; mv_to = Some dst; mv_on_error = None;
        mv_body = MoveMapping body;
        mv_policy = [];
        mv_requires_caps = caps;
        mv_loc = mk_loc $startpos $endpos } }
  | MOVE name = IDENT UNIFIES srcs = ident_list
    caps = optional_requires
    LBRACE body = merge_body RBRACE
    { { mv_name = name; mv_from = srcs; mv_to = None; mv_on_error = None;
        mv_body = MoveMerge body;
        mv_policy = [];
        mv_requires_caps = caps;
        mv_loc = mk_loc $startpos $endpos } }

(* optional `requires CAP1, CAP2` clause. *)
optional_requires:
  | /* empty */         { [] }
  | REQUIRES cs = separated_nonempty_list(COMMA, IDENT)  { cs }

mapping_decl:
  | src = IDENT MAPS TO dst = IDENT BY fn = IDENT
    { { m_from = src; m_kind = MapsTo; m_to = dst; m_by = fn;
        m_loc = mk_loc $startpos $endpos } }
  | src = IDENT CONVERTS TO dst = IDENT BY fn = IDENT
    { { m_from = src; m_kind = ConvertsTo; m_to = dst; m_by = fn;
        m_loc = mk_loc $startpos $endpos } }
  | src = IDENT AGGREGATES TO dst = IDENT BY fn = IDENT
    { { m_from = src; m_kind = AggregatesTo; m_to = dst; m_by = fn;
        m_loc = mk_loc $startpos $endpos } }
  (* An inline lambda in the BY clause. Lifted parser-side: the lambda becomes
   * a synthetic top-level function __by_inline_p_N, and that name is used as
   * m_by. *)
  | src = IDENT MAPS TO dst = IDENT BY FUN LPAREN
    params = separated_list(COMMA, lambda_param) RPAREN FATARROW body = expr
    { let loc = mk_loc $startpos $endpos in
      let name = lift_inline_lambda_to_fun params body loc in
      { m_from = src; m_kind = MapsTo; m_to = dst; m_by = name; m_loc = loc } }
  | src = IDENT CONVERTS TO dst = IDENT BY FUN LPAREN
    params = separated_list(COMMA, lambda_param) RPAREN FATARROW body = expr
    { let loc = mk_loc $startpos $endpos in
      let name = lift_inline_lambda_to_fun params body loc in
      { m_from = src; m_kind = ConvertsTo; m_to = dst; m_by = name; m_loc = loc } }
  | src = IDENT AGGREGATES TO dst = IDENT BY FUN LPAREN
    params = separated_list(COMMA, lambda_param) RPAREN FATARROW body = expr
    { let loc = mk_loc $startpos $endpos in
      let name = lift_inline_lambda_to_fun params body loc in
      { m_from = src; m_kind = AggregatesTo; m_to = dst; m_by = name; m_loc = loc } }

merge_body:
  | shares = option(share_clause)
    conflicts = list(conflict_clause)
    { { merge_shares = (match shares with Some s -> s | None -> []);
        merge_conflicts = conflicts;
        merge_loc = mk_loc $startpos $endpos } }

share_clause:
  | SHARE ids = ident_list                { ids }

(* `conflict on F resolves to fn` — `conflict on` is a two-word
 * contextual phrase, not a reserved keyword: both words stay free as
 * user identifiers. *)
conflict_clause:
  | tag = IDENT prep = IDENT field = IDENT RESOLVES TO fn = IDENT
    { if tag <> "conflict" || prep <> "on" then
        failwith ("expected 'conflict on' clause, got '"
                  ^ tag ^ " " ^ prep ^ "'");
      (field, fn) }

/* ─── View declaration ─────────────────────────────────────────────── */

view_decl:
  | VIEW name = IDENT OF p = IDENT
    LBRACE items = list(view_item) RBRACE
    { { vw_name = name; vw_of = p; vw_items = items; vw_on_error = None;
        vw_loc = mk_loc $startpos $endpos } }

view_item:
  | SHOW name = IDENT                            { VShowSimple name }
  | SHOW name = IDENT EQ e = expr                { VShowAs (name, e) }
  | SHOW name = IDENT AS lbl = STR_LIT           { VShowLabel (name, lbl) }

/* ─── Reduction declaration ────────────────────────────────────────── */

reduction_decl:
  | REDUCTION name = IDENT
    tp = loption(reduction_type_params)
    OF target = IDENT
    multi = boption(WITH_MULTI_SHOT)
    explicit_fold = fold_decl_opt
    LBRACE clauses = list(reduction_clause) RBRACE
    { (* No more distributed policy. The fold, if present, is explicit. The
       * cross-space semantics live in geom_morphism, not in the reduction. *)
      { rd_name = name; rd_of = target; rd_multi_shot = multi; rd_on_error = None;
        rd_clauses = clauses;
        rd_shot_ordering = OrdSequential;
        rd_type_params = tp;
        rd_fold_name = explicit_fold;
        rd_loc = mk_loc $startpos $endpos } }

(* The explicit keyword `fold "sum_f64"` declares the canonical fold. When
   absent the reduction has no fold. *)
fold_decl_opt:
  |                          { None }
  | FOLD name = STR_LIT      { Some (validate_fold_name name $startpos(name)) }

(* A reduction carries no distribution policy clause: the distributed
 * semantics lives entirely in geomorph. *)

(* The optional list of type parameters in angle brackets.
 *   reduction R<T1, T2> of P { ... } *)
reduction_type_params:
  | LT tps = separated_nonempty_list(COMMA, IDENT) GT  { tps }

%inline WITH_MULTI_SHOT:
  | WITH MULTI_SHOT { () }

reduction_clause:
  | rc = on_clause                        { rc }
  | name = IDENT COLONEQ e = expr
    { RcLet (name, e, mk_loc $startpos $endpos) }

on_clause:
  | tag = IDENT name = IDENT LPAREN params = param_list RPAREN
    LBRACE body = stmt_list RBRACE
    { if tag <> "on" then
        failwith ("expected 'on' keyword in reduction clause, got '" ^ tag ^ "'");
      RcOn (name, params, body, mk_loc $startpos $endpos) }

/* ─── Statements ───────────────────────────────────────────────────── */

(* A list of statements. A `when` that ends without `otherwise` takes the `when` after it as the
   next arm of its chain, so the statement after it does not begin with `when`. *)
stmt_list:
  | (* empty *)                                   { [] }
  | s = stmt rest = stmt_list                     { s :: rest }
  | w = closed_when rest = stmt_list              { w :: rest }
  | w = open_when rest = stmts_after_open_when    { w :: rest }

stmts_after_open_when:
  | (* empty *)                                   { [] }
  | s = stmt rest = stmt_list                     { s :: rest }

stmt:
  | s = let_stmt                          { s }
  | s = assign_stmt                       { s }
  | s = return_stmt                       { s }
  | s = call_or_new_stmt                  { s }
  | s = for_stmt                          { s }
  | s = in_seq_stmt                       { s }
  | s = repeat_stmt                       { s }
  | s = forever_stmt                      { s }
  | s = scope_stmt                        { s }
  | s = produce_stmt                      { s }
  | s = emit_stmt                         { s }
  | s = promote_stmt                      { s }
  | DROP sp = IDENT                       { SDrop (sp, mk_loc $startpos $endpos) }
  (* `f(args) in S`: after a call an `in` begins a statement, and only `in sequence` is one *)
  | IN IDENT
    { form_gone "`f(args) in S` is not a call of Yon: a call to another Space goes through a wire" }
  | s = iter_stmt                         { s }
  | s = while_stmt                        { s }
  | s = forces_stmt                       { s }

iter_stmt:
  | ITER_KW n = expr DO_KW LBRACE body = stmt_list RBRACE
    { (* iter N do { body } — a bounded loop, always terminates.
       * Lowered to scf.for with upper bound N. *)
      SIter (n, body, mk_loc $startpos $endpos) }

while_stmt:
  | WHILE_KW c = expr DO_KW LBRACE body = stmt_list RBRACE
    { (* while cond do { body } may not terminate.
       * Lowered to scf.while + scf.condition + scf.yield. *)
      SWhile (c, body, mk_loc $startpos $endpos) }

/* `x := e` defines a value; `mut c := e` declares a cell. The site of a
   `mut` is recorded (Surface_ast.mut_sites): the checker refuses a write to
   a name that is not a cell. */
let_stmt:
  | name = IDENT COLONEQ e = expr
    { SLet (name, e, mk_loc $startpos $endpos) }
  | MUT name = IDENT COLONEQ e = expr
    { let loc = mk_loc $startpos $endpos in
      Hashtbl.replace Surface_ast.mut_sites
        (loc.file, loc.start_line, loc.start_col) ();
      SLet (name, e, loc) }

assign_stmt:
  | lv = lvalue LARROW e = expr
    { (* `c <- e` writes the cell c (declared `mut`). Snapshot semantics, no
         aliasing; the cell is a Space cell (the desugar's promotion of the
         names written). *)
      SAssignBecomes (lv, e, mk_loc $startpos $endpos) }

lvalue:
  | x = IDENT                             { LVar x }
  | x = IDENT DOT f = IDENT               { LField (x, f) }

return_stmt:
  | RETURN e = expr                       { SReturn (e, mk_loc $startpos $endpos) }
  (* a fun whose result is a type may return the type of a path *)
  | RETURN PATH_TYPE x = expr EQ y = expr
    { refuse_bare_meet [x; y];
      let l = mk_loc $startpos $endpos in SReturn (EBinop (OpEq, x, y, l), l) }

call_or_new_stmt:
  | obj = IDENT DOT fld = IDENT LPAREN args = expr_list RPAREN
    { dot_call_stmt obj fld args (mk_loc $startpos $endpos) }
  | obj = IDENT DOT FOLD LPAREN args = expr_list RPAREN
    { dot_call_stmt obj "fold" args (mk_loc $startpos $endpos) }
  | obj = IDENT DOT PUSH LPAREN args = expr_list RPAREN
    { dot_call_stmt obj "push" args (mk_loc $startpos $endpos) }
  | name = IDENT LPAREN args = expr_list RPAREN
    { SCall (name, args, mk_loc $startpos $endpos) }
  | name = QIDENT LPAREN args = expr_list RPAREN
    { SCall (name, args, mk_loc $startpos $endpos) }   (* mod::fun(args) *)
  /* the arrow form of the mediatrice is gone: it is written with its brackets */
  | DOTARROW name = IDENT LBRACE _fas = field_assign_list RBRACE
    { form_gone (Printf.sprintf
        "`.->` is not a form of Yon: the value of a place given by its fields is written %s \xe2\x9f\xa8 \xe2\x80\xa6 \xe2\x9f\xa9" name) }
  /* the mediatrice as a statement is read so that the checker refuses it with
     its reason: a value indicated and thrown away */
  | name = IDENT LMED fas = field_assign_list RMED
    { SNew (name, fas, mk_loc $startpos $endpos) }

forces_stmt:
  | FORCES stage = IDENT c = condition LBRACE body = stmt_list RBRACE
    { SForces (stage, c, body, mk_loc $startpos $endpos) }

(* when … { } (when … { })* (otherwise { })?: open when it ends without `otherwise` *)
open_when:
  | WHEN c = condition LBRACE body = stmt_list RBRACE rest = open_chain
    { let (elifs, other) = rest in
      SWhen (c, body, elifs, other, mk_loc $startpos $endpos) }

closed_when:
  | WHEN c = condition LBRACE body = stmt_list RBRACE rest = closed_chain
    { let (elifs, other) = rest in
      SWhen (c, body, elifs, other, mk_loc $startpos $endpos) }

open_chain:
  | /* empty */
    { ([], None) }
  | WHEN c = condition LBRACE body = stmt_list RBRACE rest = open_chain
    { let (elifs, other) = rest in
      ((c, body) :: elifs, other) }

closed_chain:
  | WHEN c = condition LBRACE body = stmt_list RBRACE rest = closed_chain
    { let (elifs, other) = rest in
      ((c, body) :: elifs, other) }
  | OTHERWISE LBRACE body = stmt_list RBRACE
    { ([], Some body) }

for_stmt:
  | FOR EVERY x = IDENT IN e = expr WHEN HERE LBRACE body = stmt_list RBRACE
    { SForEvery (ForWhenHere, x, e, body, mk_loc $startpos $endpos) }
  | FOR EVERY x = IDENT IN e = expr LBRACE body = stmt_list RBRACE
    { SForEvery (ForParallel, x, e, body, mk_loc $startpos $endpos) }

in_seq_stmt:
  | IN SEQUENCE OVER x = IDENT IN e = expr LBRACE body = stmt_list RBRACE
    { SInSequence (x, e, body, mk_loc $startpos $endpos) }

repeat_stmt:
  | REPEAT AT MOST n = NUM_LIT TIMES LBRACE body = stmt_list RBRACE
    other = repeat_tail
    { SRepeat (int_of_float n, body, other, mk_loc $startpos $endpos) }

repeat_tail:
  | /* empty */
    { None }
  | OTHERWISE LBRACE body = stmt_list RBRACE
    { Some body }

forever_stmt:
  | FOREVER LBRACE body = stmt_list RBRACE
    { SForever (body, mk_loc $startpos $endpos) }

scope_stmt:
  | SCOPE name = IDENT LBRACE body = stmt_list RBRACE
    { (* An always-true scope predicate is top in Omega, not a classical
         boolean. *)
      SScope (Some name, body,
              ELit (LitHeytPresent, dummy_loc),
              mk_loc $startpos $endpos) }
  | SCOPE LBRACE body = stmt_list RBRACE
    { SScope (None, body,
              ELit (LitHeytPresent, dummy_loc),
              mk_loc $startpos $endpos) }

produce_stmt:
  | PRODUCE LBRACE body = stmt_list RBRACE
    { SProduce (body, mk_loc $startpos $endpos) }

emit_stmt:
  | EMIT e = expr
    { SEmit (e, mk_loc $startpos $endpos) }

promote_stmt:
  | PROMOTE e = expr
    { SPromote (e, mk_loc $startpos $endpos) }

/* ─── Expressions ──────────────────────────────────────────────────── */

/* The expressions by levels, from the weakest: one nonterminal for each level, the associativity
   written in the recursion. `if`, the lambda and `walk`, whose body extends to the right as far as
   it can, stand at the top; inside an operator they are written in parentheses (open_in_operator). */
expr:
  | e = open_form { e }
  (* the laws of an equivalence given as funs of proof, the last one written as a lambda: it
     extends to the right, as at the top of an expression *)
  | f = bor_expr LRARROW g = operand(bor_expr) BY eta = expr COMMA eps = open_form
    { ECall ("equiv", [f; g; eta; eps], mk_loc $startpos $endpos) }
  | e = iff_expr { e }

open_form:
  | IF_KW c = expr THEN_KW a = expr ELSE_KW b = expr
    { (* if/then/else as an expression. Lowered to scf.if with a yield of the
       * value. The else branch extends to the right as far as it can. *)
      EIfThenElse (c, a, b, mk_loc $startpos $endpos) }
  (* Inline lambda. Syntax: `fun(x: T, y: U) => expr` or `fun(x) => expr`.
   * Unannotated types receive TyPrim "unknown", to be resolved via HM. *)
  | FUN LPAREN params = separated_list(COMMA, lambda_param) RPAREN FATARROW body = expr
    { ELam (params, body, mk_loc $startpos $endpos) }
  | walk_kw i = IDENT FATARROW body = expr
    { EPathAbs (i, body, mk_loc $startpos $endpos) }

(* The operand of an operator, after its symbol: an expression of the level, or a form that extends
   to the right, refused there with the parentheses it asks for. *)
operand(level):
  | e = level { e }
  | e = open_in_operator { e }

open_in_operator:
  | IF_KW
    { form_gone "an `if` inside an operator is written in parentheses: (if c then a else b)" }
  | walk_kw
    { form_gone "a `walk` inside an operator is written in parentheses: (walk i => e)" }
  | FUN LPAREN separated_list(COMMA, lambda_param) RPAREN FATARROW chained_expr
    { form_gone "a lambda inside an operator is written in parentheses: (fun(x) => e)" }

(* p ↔ q is (p → q) ∧ (q → p); to the right *)
iff_expr:
  | e1 = imp_expr IFFQ e2 = operand(iff_expr)
    { let l = mk_loc $startpos $endpos in
      ECall ("__heyt_and", [ECall ("__heyt_imp", [e1; e2], l);
                            ECall ("__heyt_imp", [e2; e1], l)], l) }
  | e = imp_expr { e }

(* to the right *)
imp_expr:
  | e1 = or_expr FATARROW e2 = operand(imp_expr)
    { (* implies `a => b`. Syntactic transformation: (not a) or b. *)
      let loc = mk_loc $startpos $endpos in
      EBinop (OpOr, ENot (e1, loc), e2, loc) }
  | e1 = or_expr FATARROWQ e2 = operand(imp_expr)
    { ECall ("__heyt_imp", [e1; e2], mk_loc $startpos $endpos) }
  | e = or_expr { e }

or_expr:
  | e1 = or_expr OR e2 = operand(and_expr)
    { EBinop (OpOr, e1, e2, mk_loc $startpos $endpos) }
  | e1 = or_expr PIPEPIPE e2 = operand(and_expr)
    { EBinop (OpOr, e1, e2, mk_loc $startpos $endpos) }
  | e1 = or_expr PIPEPIPEQ e2 = operand(and_expr)
    { ECall ("__heyt_or", [e1; e2], mk_loc $startpos $endpos) }
  | e = and_expr { e }

and_expr:
  | e1 = and_expr AND e2 = operand(cmp_expr)
    { EBinop (OpAnd, e1, e2, mk_loc $startpos $endpos) }
  | e1 = and_expr AMPAMP e2 = operand(cmp_expr)
    { EBinop (OpAnd, e1, e2, mk_loc $startpos $endpos) }
  | e1 = and_expr AMPAMPQ e2 = operand(cmp_expr)
    { (* AND intuizionista (Heyting).
       * Lowering: __heyt_and(a, b) -> topos.heyt_and MLIR op. *)
      ECall ("__heyt_and", [e1; e2], mk_loc $startpos $endpos) }
  | e = cmp_expr { e }

cmp_expr:
  | e1 = cmp_expr LT e2 = operand(at_expr)
    { EBinop (OpLt, e1, e2, mk_loc $startpos $endpos) }
  | e1 = cmp_expr GT e2 = operand(at_expr)
    { EBinop (OpGt, e1, e2, mk_loc $startpos $endpos) }
  | e1 = cmp_expr LEQ e2 = operand(at_expr)
    { EBinop (OpLeq, e1, e2, mk_loc $startpos $endpos) }
  | e1 = cmp_expr GEQ e2 = operand(at_expr)
    { EBinop (OpGeq, e1, e2, mk_loc $startpos $endpos) }
  | e1 = cmp_expr EQEQ e2 = operand(at_expr)
    { EBinop (OpEq, e1, e2, mk_loc $startpos $endpos) }
  | e1 = cmp_expr NEQ e2 = operand(at_expr)
    { EBinop (OpNeq, e1, e2, mk_loc $startpos $endpos) }
  | e = at_expr { e }

(* path application p @ i, a postfix below the arrows and the arithmetic: `a + p @ i` is
   (a + p) @ i. An operator that binds tighter after it asks for the parentheses: (p @ i) + 1. *)
at_expr:
  | e = path_point { e }
  | path_point tighter_than_at
    { form_gone "a path applied with @ is written in parentheses before an operator that binds tighter: (p @ i) + 1" }
  | e = map_expr { e }

path_point:
  | e = at_expr ATSIGN I0
    { EPathApp (e, DI0, mk_loc $startpos $endpos) }
  | e = at_expr ATSIGN I1
    { EPathApp (e, DI1, mk_loc $startpos $endpos) }
  | e = at_expr ATSIGN id = IDENT
    { EPathApp (e, DIVar id, mk_loc $startpos $endpos) }

%inline tighter_than_at:
  | PIPEGT | MAPSTO | INJ | LRARROW | PIPE | PIPEQ | CARET | CARETQ | AMP | AMPQ
  | PLUS | MINUS | PLUSPLUS | STAR | SLASH | PERCENT | THROUGH { () }

(* application ↦ and injection ↪ (and the old pipe, refused) *)
map_expr:
  | a = map_expr MAPSTO b = operand(equiv_expr) { arrow Surface_ast.Apply a b (mk_loc $startpos $endpos) }
  | a = map_expr INJ b = operand(equiv_expr)    { arrow Surface_ast.Inject a b (mk_loc $startpos $endpos) }
  | a = map_expr PIPEGT b = operand(equiv_expr) { arrow Surface_ast.Old_pipe a b (mk_loc $startpos $endpos) }
  | e = equiv_expr { e }

(* Metonymic infix sugar: f <=> g = equivalence with refl coherences (valid when f,g are
   definitional inverses); with its two laws given as funs of proof: eta for undo after forth, eps
   for forth after undo. Does not chain. *)
equiv_expr:
  | f = bor_expr LRARROW g = operand(bor_expr)
    { let l = mk_loc $startpos $endpos in
      let refl_lam v = ELam ([(v, TyPrim "unknown")], ERefl (EVar (v, l), l), l) in
      ECall ("equiv", [f; g; refl_lam "a"; refl_lam "b"], l) }
  | f = bor_expr LRARROW g = operand(bor_expr) BY eta = expr COMMA eps = bor_expr
    { ECall ("equiv", [f; g; eta; eps], mk_loc $startpos $endpos) }
  | e = bor_expr { e }

bor_expr:
  | e1 = bor_expr PIPE e2 = operand(bhor_expr)
    { (* Classic bitwise OR on a number. The collision with TySum variants
       * (`A | B`) is only in type expressions, where value expressions do not
       * apply. *)
      ECall ("__bor", [e1; e2], mk_loc $startpos $endpos) }
  | e = bhor_expr { e }

bhor_expr:
  | e1 = bhor_expr PIPEQ e2 = operand(bxor_expr)
    { ECall ("__heyt_int_or", [e1; e2], mk_loc $startpos $endpos) }
  | e = bxor_expr { e }

bxor_expr:
  | e1 = bxor_expr CARET e2 = operand(band_expr)
    { (* bitwise XOR su number. *)
      ECall ("__bxor", [e1; e2], mk_loc $startpos $endpos) }
  | e1 = bxor_expr CARETQ e2 = operand(band_expr)
    { ECall ("__heyt_int_xor", [e1; e2], mk_loc $startpos $endpos) }
  | e = band_expr { e }

band_expr:
  | e1 = band_expr AMP e2 = operand(add_expr)
    { (* bitwise AND su number. *)
      ECall ("__band", [e1; e2], mk_loc $startpos $endpos) }
  | e1 = band_expr AMPQ e2 = operand(add_expr)
    { (* Intuitionistic bitwise AND. Bit-by-bit semantics with Unknown-mask
       * propagation. *)
      ECall ("__heyt_int_and", [e1; e2], mk_loc $startpos $endpos) }
  | e = add_expr { e }

add_expr:
  | e1 = add_expr PLUS e2 = operand(concat_expr)
    { EBinop (OpAdd, e1, e2, mk_loc $startpos $endpos) }
  | e1 = add_expr MINUS e2 = operand(concat_expr)
    { EBinop (OpSub, e1, e2, mk_loc $startpos $endpos) }
  | e = concat_expr { e }

(* p ++ q = concat(p, q) *)
concat_expr:
  | e1 = concat_expr PLUSPLUS e2 = operand(mul_expr)
    { ECall ("concat", [e1; e2], mk_loc $startpos $endpos) }
  | e = mul_expr { e }

mul_expr:
  | e1 = mul_expr STAR e2 = operand(unary_expr)
    { EBinop (OpMul, e1, e2, mk_loc $startpos $endpos) }
  | e1 = mul_expr SLASH e2 = operand(unary_expr)
    { EBinop (OpDiv, e1, e2, mk_loc $startpos $endpos) }
  | e1 = mul_expr PERCENT e2 = operand(unary_expr)
    { EBinop (OpMod, e1, e2, mk_loc $startpos $endpos) }
  | e = unary_expr { e }

unary_expr:
  | e = prefixed { e }
  | e = through_expr { e }

(* The prefixes: their operand extends over `through`, the one operator that binds tighter. *)
prefixed:
  | NOT e = operand(unary_expr)
    { ENot (e, mk_loc $startpos $endpos) }
  | BANG e = operand(unary_expr)
    { ENot (e, mk_loc $startpos $endpos) }
  (* `escape e`, a prefix as `not`: e is S + E inside a fun on error E', the
     success goes on as S and the error leaves the fun. *)
  | ESCAPE e = operand(unary_expr)
    { EEscape (e, mk_loc $startpos $endpos) }
  | TILDE e = operand(unary_expr)
    { (* Unary bitwise NOT on a number. *)
      ECall ("__bnot", [e], mk_loc $startpos $endpos) }
  | BANGQ e = operand(unary_expr)
    { ECall ("__heyt_not", [e], mk_loc $startpos $endpos) }
  | TILDEQ e = operand(unary_expr)
    { ECall ("__heyt_int_not", [e], mk_loc $startpos $endpos) }
  | MINUS e = operand(unary_expr)
    { (* -e is 0 - e; the 0 stands where the sign is, so a site keyed by
         location names this one and no other *)
      EBinop (OpSub, ELit (LitNumber 0.0, mk_loc $startpos $endpos($1)), e,
              mk_loc $startpos $endpos) }

(* p through f = ap(f, p), the tightest operator, to the left. A prefixed operand closes it: in
   `a through -b through c` the `-` takes `b through c`. *)
through_expr:
  | e = closed_through { e }
  | p = closed_through THROUGH f = prefixed
    { ECall ("ap", [f; p], mk_loc $startpos $endpos) }
  | closed_through THROUGH e = open_in_operator { e }

closed_through:
  | p = closed_through THROUGH f = chained_expr
    { ECall ("ap", [f; p], mk_loc $startpos $endpos) }
  | e = chained_expr { e }

(* method chaining.
 * `e.method(args)` itera su expr_atom, costruendo ECall(method, e :: args).
 * Tipico use: Sequence.from_list(l).map(f).filter(p).fold(0, g). *)
chained_expr:
  | e = name_ending { e }
  | e = receiver { e }

(* a bare name or a field path, or a prefix of an atom that ends with one *)
name_ending:
  | e = name_atom { e }
  | e = prefixed_atom(name_ending) { e }

(* A name and its field path take every `.` that follows them: `a.b.c` is one path, and a method
   is called on an atom that is not a bare name (`a.m(…)` is the call of the dot, dot_call_expr). *)
receiver:
  | e = other_atom              { e }
  | recv = receiver DOT meth = IDENT LPAREN args = expr_list RPAREN
    { ECall (meth, recv :: args, mk_loc $startpos $endpos) }
  | recv = receiver DOT FOLD LPAREN args = expr_list RPAREN
    { ECall ("fold", recv :: args, mk_loc $startpos $endpos) }

expr_atom:
  | e = name_ending { e }
  | e = other_atom { e }

name_atom:
  | x = IDENT DOT fs = field_path
    {
      (* Build a left-associative chain: x.f1.f2.f3 -> EField(EField(EField(x, f1), f2), f3) *)
      List.fold_left
        (fun acc f -> EField (acc, f, mk_loc $startpos $endpos))
        (EVar (x, dummy_loc))
        fs
    }
  | x = IDENT
    { EVar (x, mk_loc $startpos $endpos) }

(* The prefixes that take an atom: they end as their operand ends, with a bare name or not. *)
prefixed_atom(operand):
  (* Handle composition: `compose <h1> with <h2>` produces a composed handle;
     result(x) = h2(h1(x)). *)
  | COMPOSE h1 = expr_atom WITH h2 = operand
    { EComposeWith (h1, h2, mk_loc $startpos $endpos) }
  | CLEAR e = operand
    { ERefl (e, mk_loc $startpos $endpos) }
  (* back p = inv(p) *)
  | BACK e = operand
    { ECall ("inv", [e], mk_loc $startpos $endpos) }
  | CARRY expr_atom ALONG operand
    { form_gone "carry x along e is not written: the transport is the application of the equivalence, x \xe2\x86\xa6 e" }

other_atom:
  | e = prefixed_atom(other_atom) { e }
  | l = literal                                                       
    { ELit (l, mk_loc $startpos $endpos) }
  | FUN LPAREN params = separated_list(COMMA, lambda_param) RPAREN FATARROW
    LBRACE body = stmt_list RBRACE
    { (* block-bodied inline lambda: lifted to a synthetic function,
         the expression's value is its name *)
      let loc = mk_loc $startpos $endpos in
      EVar (Parser_state.lift_inline_block_lambda_to_fun params body loc, loc) }
  (* The constructor heyt_int(value, mask). Lowers to an ECall of a
   * synthesized builtin. *)
  | HEYT_INT_KW LPAREN v = expr COMMA m = expr RPAREN
    { ECall ("__heyt_int_make", [v; m], mk_loc $startpos $endpos) }
  | HEYT_INT_KW LPAREN v = expr RPAREN
    { (* heyt_int(value): no mask means mask 0 (no Unknown bits) *)
      let loc = mk_loc $startpos $endpos in
      ECall ("__heyt_int_make", [v; ELit (LitNumber 0.0, loc)], loc) }
  (* handle lambdas inline.
   * Categorical stratification preserved: the lambda has a dedicated tag
   * (move/reduction/morph), produces TyMoveHandle/etc.
   * Syntax:
   *   move(s: P1) => expr from P1 to P2
   *   reduction(acc, x) => expr of P
   *   morph(s: P_src) => expr from S1 to S2 *)
  | MOVE LPAREN params = separated_list(COMMA, lambda_param) RPAREN
    FATARROW body = expr FROM from_p = IDENT TO to_p = IDENT
    { EMoveLam (params, body, from_p, to_p, mk_loc $startpos $endpos) }
  | REDUCTION LPAREN params = separated_list(COMMA, lambda_param) RPAREN
    FATARROW body = expr OF of_p = IDENT
    { EReductionLam (params, body, of_p, mk_loc $startpos $endpos) }
  | MORPH_KW LPAREN params = separated_list(COMMA, lambda_param) RPAREN
    FATARROW body = expr FROM from_s = IDENT TO to_s = IDENT
    { EMorphLam (params, body, from_s, to_s, mk_loc $startpos $endpos) }
  | FUNCTOR LPAREN params = separated_list(COMMA, lambda_param) RPAREN
    FATARROW body = expr FROM from_w = IDENT TO to_w = IDENT
    laws = functor_laws
    { (* An anonymous first-class functor. Maps from world from_w to world
       * to_w. The declared functor laws (identity, composition) are checkable
       * by the compiler. *)
      EFunctorLam (params, body, from_w, to_w, laws, mk_loc $startpos $endpos) }
  (* EViewLam, an inline view lambda:
   *   view(s: P) => expr of P
   * Produces TyViewHandle (Some P). A single projection, unlike a top-level
   * view which can show several fields. *)
  | VIEW LPAREN params = separated_list(COMMA, lambda_param) RPAREN
    FATARROW body = expr OF of_p = IDENT
    { EViewLam (params, body, of_p, mk_loc $startpos $endpos) }
  | HCOMP ty_name = IDENT LBRACKET
      sides = separated_list(COMMA, hcomp_side) RBRACKET base = hcomp_base
    {
      let loc = mk_loc $startpos $endpos in
      let encoded_sides = List.map (fun (face_var, at_one, binder, body) ->
        let tag = if at_one then "__hcomp_side_i1" else "__hcomp_side_i0" in
        ECall (tag,
          [EVar (face_var, loc); EPathAbs (binder, body, loc)], loc)) sides in
      ECall ("__hcomp_surface",
        [EVar (ty_name, loc); ECall ("__hcomp_system", encoded_sides, loc); base],
        loc)
    }
  | COMP LPAREN line = expr RPAREN LBRACKET
      sides = separated_list(COMMA, hcomp_side) RBRACKET base = hcomp_base
    {
      let loc = mk_loc $startpos $endpos in
      let encoded_sides = List.map (fun (face_var, at_one, binder, body) ->
        let tag = if at_one then "__hcomp_side_i1" else "__hcomp_side_i0" in
        ECall (tag,
          [EVar (face_var, loc); EPathAbs (binder, body, loc)], loc)) sides in
      ECall ("__comp_surface",
        [line; ECall ("__hcomp_system", encoded_sides, loc); base], loc)
    }
  | PRESENT
    { ELit (LitHeytPresent, mk_loc $startpos $endpos) }
  | ABSENT
    { ELit (LitHeytAbsent, mk_loc $startpos $endpos) }
  | UNKNOWN
    { ELit (LitHeytUnknown, mk_loc $startpos $endpos) }
  | REFL LPAREN e = expr RPAREN
    { ERefl (e, mk_loc $startpos $endpos) }
  (* `clear` — THE surface spelling of reflexivity (refl stays the KERNEL
     form). Two shapes, one keyword:
       clear e   = refl(e)                       (was: stay e / refl(e))
       clear     = refl(inferred endpoint)       (was: plainly)
     The bare form's endpoint is filled by Tycheck.elaborate_id_sugar from
     the enclosing function's return-type Id; here it is a sentinel var.
     After CLEAR, a token that can start an atom continues it (greedy, as
     every prefix metonym): the bare form closes only when no atom follows
     (CLAUSE_END, see the precedence block). *)
  | CLEAR %prec CLAUSE_END
    { ERefl (EVar ("__plainly__", mk_loc $startpos $endpos), mk_loc $startpos $endpos) }
  | PAIR LPAREN a = expr COMMA b = expr RPAREN
    { EPair (a, b, mk_loc $startpos $endpos) }
  /* a tuple, a product: right-nested pairs of one location */
  | LPAREN a = expr COMMA rest = separated_nonempty_list(COMMA, expr) RPAREN
    { let l = mk_loc $startpos $endpos in
      let rec nest = function
        | [] -> assert false
        | [x] -> x
        | x :: more -> EPair (x, nest more, l) in
      nest (a :: rest) }
  | FST LPAREN e = expr RPAREN
    { EFst (e, mk_loc $startpos $endpos) }
  | SND LPAREN e = expr RPAREN
    { ESnd (e, mk_loc $startpos $endpos) }
  (* `induct(d, p)` = path induction with the operational placeholder motive
     (`match` omits the HIT motive the same way). Desugars to ind_path(0, d, p);
     the raw `ind_path(C, d, p)` below stays available in the lower stratum. *)
  | INDUCT LPAREN d = expr COMMA p = expr RPAREN
    { let l = mk_loc $startpos $endpos in EJ (ELit (LitNumber 0.0, l), d, p, l) }
  | IND_PATH LPAREN c = expr COMMA d = expr COMMA p = expr RPAREN
    { EJ (c, d, p, mk_loc $startpos $endpos) }
  | QUOTE LPAREN c = IDENT COMMA a = expr RPAREN
    { EQuote (TyTermExpr (EVar (c, mk_loc $startpos $endpos)), a, mk_loc $startpos $endpos) }
  | EL_MATCH LPAREN t = expr COMMA r = expr COMMA b = expr RPAREN
    { EElMatch (t, r, b, mk_loc $startpos $endpos) }
  (* the kernel's forms, refused on the surface *)
  | HIT_ELIM LPAREN expr COMMA LBRACKET separated_list(COMMA, hit_branch) RBRACKET COMMA expr RPAREN
    { form_gone "hit_elim is a form of the kernel: the eliminator is written match x { arm => .. }" }
  (* Metonymic: `match x { ctor => .., loop => walk i => .. }` = hit_elim with a
     SYNTHESIZED motive (non-dependent). The sentinel motive __match tells the
     type checker to infer the result type from the branches. *)
  | MATCH_KW x = expr_atom LBRACE branches = separated_list(COMMA, hit_branch) RBRACE
    { let l = mk_loc $startpos $endpos in
      EHITElim (EVar ("__match", l), branches, x, l) }
  | HIT_KW LPAREN ctor = IDENT RPAREN
    { form_gone (Printf.sprintf "hit is a form of the kernel: a nullary arm is its name: %s" ctor) }
  | HIT_KW LPAREN ctor = IDENT COMMA separated_nonempty_list(COMMA, expr) RPAREN
    { form_gone (Printf.sprintf
        "hit is a form of the kernel: an injection is written x \xe2\x86\xaa %s, a cell is applied with x \xe2\x86\xa6 %s"
        ctor ctor) }
  | obj = IDENT DOT fld = IDENT LPAREN args = expr_list RPAREN
    { dot_call_expr obj fld args (mk_loc $startpos $endpos) }
  (* `concat_all<Additive>(xs)`: the parameter named at the call. The lexer tells
     this `<` from a comparison, which has no `>` that closes it before `(`. *)
  | name = IDENT LT_TYPE_ARGS targs = separated_nonempty_list(COMMA, IDENT) GT LPAREN args = expr_list RPAREN
    { with_type_args targs (ECall (name, args, mk_loc $startpos $endpos)) }
  | obj = IDENT DOT fld = IDENT LT_TYPE_ARGS targs = separated_nonempty_list(COMMA, IDENT) GT LPAREN args = expr_list RPAREN
    { with_type_args targs (dot_call_expr obj fld args (mk_loc $startpos $endpos)) }
  (* FOLD is a keyword token (the reduction's `fold "..."` clause), so it
   * does not match IDENT in method-name position: explicit rule for
   * Class.fold(args). PUSH is a keyword too (geometric-morphism
   * f_lower_star), so Vec.push(...) needs the same treatment. `map` is a
   * plain IDENT: it is not a keyword. *)
  | obj = IDENT DOT FOLD LPAREN args = expr_list RPAREN
    { dot_call_expr obj "fold" args (mk_loc $startpos $endpos) }
  | obj = IDENT DOT PUSH LPAREN args = expr_list RPAREN
    { dot_call_expr obj "push" args (mk_loc $startpos $endpos) }

  | name = IDENT LPAREN args = expr_list RPAREN
    { (match name with
       | "ua" -> failwith "ua(e) is not written: by univalence an equivalence is the path between its types wherever a path is asked, so write e, and carry a value along it with x \xe2\x86\xa6 e"
       | "equiv" -> failwith "equiv(f, g, eta, eps) is not written: an equivalence is f <=> g by eta, eps, or f <=> g when its laws close by computation"
       | _ -> ());
      ECall (name, args, mk_loc $startpos $endpos) }
  | name = QIDENT LPAREN args = expr_list RPAREN
    { ECall (name, args, mk_loc $startpos $endpos) }   (* mod::fun(args) *)
  | x = IDENT DOT STREAM
    { (* subscription.stream: STREAM is a keyword, so the generic field
         chain above cannot accept it; dedicated rule *)
      EField (EVar (x, dummy_loc), "stream", mk_loc $startpos $endpos)
    }
  | x = QIDENT
    { EVar (x, mk_loc $startpos $endpos) }   (* qualified name mod::fun *)
  /* the arrow form of the mediatrice is gone: it is written with its brackets */
  | DOTARROW name = IDENT LBRACE _fas = field_assign_list RBRACE
    { form_gone (Printf.sprintf
        "`.->` is not a form of Yon: the value of a place given by its fields is written %s \xe2\x9f\xa8 \xe2\x80\xa6 \xe2\x9f\xa9" name) }
  /* the mediatrice: `Voto ⟨ valore 7 ⟩` indicates the value of the place its
     fields give, and makes nothing: the same node as the arrow form. */
  | name = IDENT LMED fas = field_assign_list RMED
    { ENew (name, fas, mk_loc $startpos $endpos) }
  | WIRE TO SPACE sp = IDENT
    { EWireTo (sp, mk_loc $startpos $endpos) }
  | PRODUCE LBRACE body = stmt_list RBRACE
    { EProduce (body, mk_loc $startpos $endpos) }
  | SPAWN LBRACE body = stmt_list RBRACE
    { ESpawn (None, body, mk_loc $startpos $endpos) }
  | SPAWN IN n = expr PARALLEL LBRACE body = stmt_list RBRACE
    { ESpawn (Some n, body, mk_loc $startpos $endpos) }
  | LPAREN e = expr RPAREN                                             
    { EParen (e, mk_loc $startpos $endpos) }
  (* No EAll ("all P where c"): the condition would be dropped at desugar
     and __all has no lowering. *)

walk_kw:
  | WALK { () }
  | PLAM { form_gone "plam is refused: the abstraction of a path is written walk i => e" }

hcomp_side:
  | face_var = IDENT EQ I0 FATARROW walk_kw binder = IDENT FATARROW body = expr
    { (face_var, false, binder, body) }
  | face_var = IDENT EQ I1 FATARROW walk_kw binder = IDENT FATARROW body = expr
    { (face_var, true, binder, body) }

hcomp_base:
  | l = literal { ELit (l, mk_loc $startpos $endpos) }
  | x = IDENT { EVar (x, mk_loc $startpos $endpos) }
  | LPAREN e = expr RPAREN { EParen (e, mk_loc $startpos $endpos) }

expr_list:
  | items = separated_list(COMMA, expr)       { items }

literal:
  | n = NUM_LIT                               { LitNumber n }
  | s = STR_LIT                               { LitString s }
  | b = BOOL_LIT                              { LitBool b }

/* Note: currency literals "100 EUR" with whitespace are not supported
 * in this version of the parser. A NUM_LIT followed by an IDENT would
 * unsafely match here regardless of whether the IDENT is a real
 * currency code. Currency literals are tracked as separate tokens
 * (NUM_LIT + IDENT) and combined at the semantic phase if desired. */

field_assign_list:
  | items = list(field_assign)                { items }

field_assign:
  | name = IDENT e = expr
    { { fa_name = name; fa_value = e; fa_loc = mk_loc $startpos $endpos } }

/* ─── Conditions ───────────────────────────────────────────────────── */

/* ─── Conditions ─────────────────────────────────────────────────────
 *
 * A condition is built on top of expr (which already handles AND/OR
 * via boolean operators) plus pattern-matching atoms `IS` / `IS NOT`.
 * We avoid adding AND/OR at the condition level to prevent ambiguity
 * with the expression-level boolean operators.
 *
 * Surface programs that want `cond1 AND cond2` use the boolean
 * expression form directly (since `IS` patterns produce booleans
 * conceptually).
 */

/* ─── Conditions ─────────────────────────────────────────────────────
 *
 * A condition is built on top of expr with optional pattern-matching
 * atoms `IS` / `IS NOT`, plus AND/OR for chaining. The AND/OR in
 * conditions reuse the boolean operator precedence levels declared
 * above; this is the same precedence used by expr-level booleans, so
 * `x is present and x > 0` parses as `(x is present) AND (x > 0)`.
 */

(* `and` and `or` join conditions, `and` binding tighter, both to the left. An expression takes
   the `and` and the `or` that follow it (they are its operators too); an atom `e is p` ends there,
   and the `and` or `or` after it joins two conditions. So the conditions whose last atom is an
   expression close the chain: cond_and_closed and cond_or_closed end with an `is`. *)
condition:
  | c = cond_or { c }

is_atom:
  | e = expr IS p = pattern                   { CondIs (e, p) }
  | e = expr IS NOT p = pattern               { CondIsNot (e, p) }

cond_and_closed:
  | c = is_atom                                       { c }
  | c1 = cond_and_closed AND c2 = is_atom             { CondAnd (c1, c2) }

cond_and:
  | c = cond_and_closed                               { c }
  | c1 = cond_and_closed AND e = expr                 { CondAnd (c1, CondExpr e) }
  | e = expr                                          { CondExpr e }

cond_or_closed:
  | c = cond_and_closed                               { c }
  | c1 = cond_or_closed OR c2 = cond_and_closed       { CondOr (c1, c2) }

cond_or:
  | c = cond_and                                      { c }
  | c1 = cond_or_closed OR c2 = cond_and              { CondOr (c1, c2) }

pattern:
  | x = IDENT                                 { PatVar x }
  | l = literal                               { PatLit l }
  | PRESENT                                   { PatPresent }
  | ABSENT                                    { PatAbsent }
  | UNKNOWN                                   { PatUnknown }

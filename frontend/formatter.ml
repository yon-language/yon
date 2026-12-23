(* SPDX-License-Identifier: AGPL-3.0-only *)
(* Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com> *)
(* formatter.ml — the Yon formatter, as a shared library.
 *
 * A pretty printer over the surface AST that produces re-parsable Yon (not the
 * debug printer of pretty.ml, which operates on the core with Unicode
 * symbols). Safety guarantee: the formatter re-parses its own output and
 * verifies the top-level structure is preserved AND that formatting is
 * idempotent; if not, it leaves the file unchanged. A formatter must never
 * change the meaning of the code.
 *
 * Both the `yonfmt` CLI and the language server (textDocument/formatting) call
 * `safe_format` here -- one formatter, so a `yonc fmt` and a "format on save"
 * can never disagree.
 *
 * Coverage: the common constructs (fun, be, return, expr, world, place with
 * operation/law, functor). Uncovered constructs -> the round-trip fails and
 * the file stays unchanged (fail-safe), never a wrong output.
 *)

open Surface_ast

(* ─── Indented output buffer ────────────────────────────────────────── *)

type fmt = { buf : Buffer.t; mutable indent : int }
let mk () = { buf = Buffer.create 1024; indent = 0 }
let pad f = Buffer.add_string f.buf (String.make (f.indent * 2) ' ')
let line f s = pad f; Buffer.add_string f.buf s; Buffer.add_char f.buf '\n'

(* ─── Operatori e literal (non ricorsivi) ───────────────────────────── *)

let binop_str = function
  | OpAdd -> "+" | OpSub -> "-" | OpMul -> "*" | OpDiv -> "/" | OpMod -> "%"
  | OpEq -> "==" | OpNeq -> "!=" | OpLt -> "<" | OpGt -> ">"
  | OpLeq -> "<=" | OpGeq -> ">=" | OpAnd -> "&&" | OpOr -> "||"

(* the operators the parser reads as calls: the connectives of Omega, the operations on the bits
   and on a heyting integer *)
let connectives =
  [ "__heyt_and", "\xe2\x88\xa7"; "__heyt_or", "\xe2\x88\xa8"; "__heyt_imp", "\xe2\x86\x92";
    "__band", "&"; "__bor", "|"; "__bxor", "^";
    "__heyt_int_and", "&?"; "__heyt_int_or", "|?"; "__heyt_int_xor", "^?" ]
let negations = [ "__heyt_not", "\xc2\xac"; "__bnot", "~"; "__heyt_int_not", "~?" ]

(* the shortest decimal writing that reads back as the same float, without an exponent (the
   lexer reads `digits.digits`): %g kept six digits and changed the number (3.14159265358979
   became 3.14159), and wrote 2.22e-16, which does not lex *)
let float_str (n : float) : string =
  let rec go p =
    let s = Printf.sprintf "%.*f" p n in
    if p >= 340 || float_of_string s = n then s else go (p + 1) in
  go 1

let lit_str = function
  | LitNumber n ->
      (* integer if possible, otherwise float *)
      if Float.is_integer n && Float.abs n < 1e15
      then Printf.sprintf "%d" (int_of_float n)
      else float_str n
  | LitString s -> Printf.sprintf "\"%s\"" s
  | LitBool b -> if b then "true" else "false"
  | LitCurrency (n, c) -> Printf.sprintf "%s %s" (float_str n) c
  | LitDuration (n, u) -> Printf.sprintf "%s %s" (float_str n) u
  | LitHeytPresent -> "present"
  | LitHeytAbsent -> "absent"
  | LitHeytUnknown -> "unknown"

(* ─── Tipi ed espressioni (mutuamente ricorsivi: un tipo dipendente porta
       terms, an expression carries type annotations) ────────────────── *)

(* a product of paths: each component a path, or on the left a product of paths *)
let rec is_meet (t : ty) : bool =
  match t with
  | TySigma ("_", l, TyId _) -> (match l with TyId _ -> true | _ -> is_meet l)
  | _ -> false

let rec fmt_ty (t : ty) : string =
  match t with
  | TyPrim s ->
      (match s with
       | "number" -> "Number" | "text" -> "Text"
       | "boolean" -> "Boolean" | "unit" -> "Unit"
       | other -> other)
  | TyPrimIn (s, opts) -> s ^ " in " ^ String.concat ", " opts
  | TyApp ("List", [t]) -> "List<" ^ fmt_ty t ^ ">"
  | TyMap (k, v) -> "Map<" ^ fmt_ty k ^ ", " ^ fmt_ty v ^ ">"
  | TyChannel t -> "Wire<" ^ fmt_ty t ^ ">"
  | TyArrow (a, TyArrow (b, c)) ->
      let rec doms = function TyArrow (d, r) -> let (ds, e) = doms r in (d :: ds, e) | e -> ([], e) in
      let (ds, e) = doms c in
      "(" ^ String.concat ", " (List.map fmt_ty (a :: b :: ds)) ^ ") -> " ^ fmt_ty e
  | TyArrow (a, b) -> fmt_ty a ^ " -> " ^ fmt_ty b
  | TyUser s -> s
  | TyApp (n, args) -> n ^ "<" ^ String.concat ", " (List.map fmt_ty args) ^ ">"
  | TyVar s -> s
  | TyUniverse 0 -> "Type"
  | TyUniverse n -> Printf.sprintf "Type_%d" n
  | TyHeytInt n -> Printf.sprintf "heyt_int<%d>" n
  | TyPi (x, a, b) -> Printf.sprintf "\xce\xa0%s : %s, %s" x (fmt_ty a) (fmt_ty b)
  (* the Sigma whose fibre ignores its point is a product, written as it is read: the meet of
     paths `(a = b) ∧ (c = d)`, left-associative, or the pair of types `(A, B)` *)
  | TySigma ("_", a, b) when is_meet t ->
      let rec meet = function
        | TySigma ("_", l, r) -> meet l ^ " \xe2\x88\xa7 (" ^ fmt_ty r ^ ")"
        | p -> "(" ^ fmt_ty p ^ ")" in
      ignore (a, b); meet t
  | TySigma ("_", a, b) -> Printf.sprintf "(%s, %s)" (fmt_ty a) (fmt_ty b)
  | TySigma (x, a, b) -> Printf.sprintf "\xce\xa3%s : %s, %s" x (fmt_ty a) (fmt_ty b)
  | TyId (_, x, y) -> Printf.sprintf "%s = %s" (fmt_ty_term x) (fmt_ty_term y)
  | TyEl c -> Printf.sprintf "El(%s)" (fmt_ty_term c)
  | TyPathP ((i, a), x, y) ->
      Printf.sprintf "PathP(%s, %s, %s, %s)" i (fmt_ty a) (fmt_ty_term x) (fmt_ty_term y)
  | TySum variants ->
      String.concat " | "
        (List.map (fun v ->
           if v.v_args = [] then v.v_name
           else Printf.sprintf "%s(%s)" v.v_name
                  (String.concat ", " (List.map fmt_ty v.v_args)))
           variants)
  | TyMoveHandle (Some w1, Some w2) -> Printf.sprintf "move from %s to %s" w1 w2
  | TyReductionHandle (Some p) -> "reduction of " ^ p
  | TyMorphHandle (Some s1, Some s2) -> Printf.sprintf "morph from %s to %s" s1 s2
  | TyViewHandle (Some p) -> "view of " ^ p
  | _ -> raise Exit   (* inference-only or uncovered type: fail-safe *)

and fmt_ty_term (TyTermExpr e) = fmt_expr e

and fmt_expr (e : expr) : string =
  match e with
  | ELit (LitNumber _, loc)
    when Hashtbl.mem Surface_ast.exact_int_literals
           (loc.file, loc.start_line, loc.start_col) ->
      (* an integral literal is printed with the digits it was written with *)
      Hashtbl.find Surface_ast.exact_int_literals
        (loc.file, loc.start_line, loc.start_col)
  | ELit (l, _) -> lit_str l
  | EVar (x, _) -> x
  | EField (o, f, _) -> fmt_expr o ^ "." ^ f
  | ECall (name, args, l)
    when Hashtbl.mem Surface_ast.arrow_sites (l.file, l.start_line, l.start_col, name) ->
      (* an arrow: application, or injection into an arm *)
      let sym = match Hashtbl.find Surface_ast.arrow_sites (l.file, l.start_line, l.start_col, name) with
        | Surface_ast.Apply -> "\xe2\x86\xa6"
        | Surface_ast.Inject -> "\xe2\x86\xaa" in
      let target = Str.global_replace (Str.regexp_string "__") "." name in
      (match args with
       | [(ELit _ | EVar _ | ECall _ | EField _ | EParen _) as a] ->
           fmt_expr a ^ " " ^ sym ^ " " ^ target
       | [a] -> "(" ^ fmt_expr a ^ ") " ^ sym ^ " " ^ target
       | _ -> "(" ^ String.concat ", " (List.map fmt_expr args) ^ ") " ^ sym ^ " " ^ target)
  | ECall ("equiv", [f; g; eta; eps], _) ->
      (* an equivalence: its laws closed by computation, or given by two funs *)
      let closes v = function
        | ELam ([(x, TyPrim "unknown")], ERefl (EVar (y, _), _), _) -> x = v && y = v
        | _ -> false in
      if closes "a" eta && closes "b" eps then fmt_expr f ^ " <=> " ^ fmt_expr g
      else Printf.sprintf "%s <=> %s by %s, %s" (fmt_expr f) (fmt_expr g) (fmt_expr eta) (fmt_expr eps)
  | ECall (_, _, l) when Hashtbl.mem Surface_ast.explicit_type_args (Surface_ast.site_of l) ->
      (* `f<A>(args)`: the call as any other, with its type arguments before `(` *)
      let site = Surface_ast.site_of l in
      let targs = Hashtbl.find Surface_ast.explicit_type_args site in
      Hashtbl.remove Surface_ast.explicit_type_args site;
      let call = fmt_expr e in
      Hashtbl.replace Surface_ast.explicit_type_args site targs;
      let open_paren = String.index call '(' in
      String.sub call 0 open_paren ^ "<" ^ String.concat ", " targs ^ ">"
      ^ String.sub call open_paren (String.length call - open_paren)
  | ECall ("__is", [a; p], _) -> fmt_expr a ^ " is " ^ fmt_expr p
  | ECall (name, [a; b], _) when List.mem_assoc name connectives ->
      Printf.sprintf "%s %s %s" (fmt_expr a) (List.assoc name connectives) (fmt_expr b)
  | ECall (name, [a], _) when List.mem_assoc name negations ->
      List.assoc name negations ^ fmt_expr a
  | ECall (name, args, _) ->
      (* Undo the parser's normalization, to reprint the surface syntax the
       * user wrote:
       *   - "Obj__method"                -> "Obj.method(...)"
       * so the round-trip preserves the form, not just the semantics. *)
      (match args, name with
       | recv :: rest, ("fold" | "map") ->
           Printf.sprintf "%s.%s(%s)" (fmt_expr recv) name
             (String.concat ", " (List.map fmt_expr rest))
       | _ ->
           (* method call Obj__method(args) -> Obj.method(args).
            * Recognizes a single "__" separating a receiver IDENT from the
            * method. *)
           let dunder =
             let rec find i =
               if i + 1 >= String.length name then None
               else if name.[i] = '_' && name.[i+1] = '_' && i > 0 then Some i
               else find (i + 1)
             in find 0 in
           (match dunder with
            | Some i ->
                let obj = String.sub name 0 i in
                let meth = String.sub name (i + 2) (String.length name - i - 2) in
                Printf.sprintf "%s.%s(%s)" obj meth
                  (String.concat ", " (List.map fmt_expr args))
            | None ->
                name ^ "(" ^ String.concat ", " (List.map fmt_expr args) ^ ")"))
  | EBinop (op, a, b, _) ->
      Printf.sprintf "%s %s %s" (fmt_expr a) (binop_str op) (fmt_expr b)
  | EParen (inner, _) -> "(" ^ fmt_expr inner ^ ")"
  | ENot (ECall ("__is", [a; p], _), _) -> fmt_expr a ^ " is not " ^ fmt_expr p
  | ENot (a, _) -> "!" ^ fmt_expr a
  | EEscape (a, _) -> "escape " ^ fmt_expr a
  | EIfThenElse (c, t, f, _) ->
      Printf.sprintf "if %s then %s else %s" (fmt_expr c) (fmt_expr t) (fmt_expr f)
  | ELam (params, body, _) ->
      (* explicit `fun` keyword: valid anywhere, even as an argument *)
      Printf.sprintf "fun(%s) => %s" (lam_params params) (fmt_expr body)
  | EFunctorLam (params, body, fw, tw, laws, _) ->
      let ps = String.concat ", "
        (List.map (fun (n, t) -> n ^ ": " ^ fmt_ty t) params) in
      let ls = String.concat "" (List.map (fun l -> " law " ^ l) laws) in
      Printf.sprintf "functor (%s) => %s from %s to %s%s"
        ps (fmt_expr body) fw tw ls
  | ENew (place, fas, _) ->
      (* field assignments are space-juxtaposed in the surface (`{ x 1 y 2 }`),
         NOT comma-separated -- a comma here would never re-parse. *)
      let assigns = String.concat " "
        (List.map (fun fa -> fa.fa_name ^ " " ^ fmt_expr fa.fa_value) fas) in
      Printf.sprintf "%s ⟨ %s ⟩" place assigns
  | ENewIn (place, space, fas, _) ->
      (* field assignments are space-juxtaposed in the surface (`{ x 1 y 2 }`),
         NOT comma-separated -- a comma here would never re-parse. *)
      let assigns = String.concat " "
        (List.map (fun fa -> fa.fa_name ^ " " ^ fmt_expr fa.fa_value) fas) in
      Printf.sprintf "new %s in %s { %s }" place space assigns
  | ERefl (EVar ("__plainly__", _), _) -> "clear"  (* bare clear: inferred endpoint *)
  | ERefl (e, _) ->
      (* `clear` binds an ATOM: parenthesize anything that is not one. *)
      (match e with
       | EVar _ | ELit _ | EParen _ -> "clear " ^ fmt_expr e
       | _ -> "clear (" ^ fmt_expr e ^ ")")
  | EPair (a, b, _) -> Printf.sprintf "pair(%s, %s)" (fmt_expr a) (fmt_expr b)
  | EFst (e, _) -> "fst(" ^ fmt_expr e ^ ")"
  | ESnd (e, _) -> "snd(" ^ fmt_expr e ^ ")"
  | EComposeWith (h1, h2, _) ->
      Printf.sprintf "compose %s with %s" (fmt_expr h1) (fmt_expr h2)
  | EWireTo (sp, _) -> "wire to space " ^ sp
  | EMoveLam (ps, body, a, b, _) ->
      Printf.sprintf "move(%s) => %s from %s to %s" (lam_params ps) (fmt_expr body) a b
  | EMorphLam (ps, body, a, b, _) ->
      Printf.sprintf "morph(%s) => %s from %s to %s" (lam_params ps) (fmt_expr body) a b
  | EViewLam (ps, body, p, _) ->
      Printf.sprintf "view(%s) => %s of %s" (lam_params ps) (fmt_expr body) p
  | EReductionLam (ps, body, p, _) ->
      Printf.sprintf "reduction(%s) => %s of %s" (lam_params ps) (fmt_expr body) p
  | EApp ((EField _ as head), args, _) ->
      (* x ↦ e.f: a field read off a point, applied *)
      let target = fmt_expr head in
      (match args with
       | [(ELit _ | EVar _ | ECall _ | EField _ | EParen _ | EApp (EField _, _, _)) as a] ->
           fmt_expr a ^ " \xe2\x86\xa6 " ^ target
       | [a] -> "(" ^ fmt_expr a ^ ") \xe2\x86\xa6 " ^ target
       | _ -> "(" ^ String.concat ", " (List.map fmt_expr args) ^ ") \xe2\x86\xa6 " ^ target)
  | EApp (head, args, _) ->
      Printf.sprintf "%s(%s)" (fmt_expr head) (String.concat ", " (List.map fmt_expr args))
  | EIn (e, ctx, _) -> fmt_expr e ^ " in " ^ ctx
  | EPathAbs (i, e, _) -> Printf.sprintf "walk %s => %s" i (fmt_expr e)
  | EPathApp (e, d, _) ->
      Printf.sprintf "%s @ %s" (fmt_expr e)
        (match d with DI0 -> "I0" | DI1 -> "I1" | DIVar v -> v)
  | EHITConstr (name, args, _) ->
      (match args with
       | [] -> name
       | [a] -> fmt_expr a ^ " \xe2\x86\xaa " ^ name
       | _ -> "(" ^ String.concat ", " (List.map fmt_expr args) ^ ") \xe2\x86\xaa " ^ name)
  | EHITElim (motive, branches, target, _) ->
      let br (name, pat, body) =
        let hd = match pat with
          | PatVars [] -> name
          | PatVars binders ->
              Printf.sprintf "%s as (%s)" name (String.concat ", " binders)
          | PatWitness w -> Printf.sprintf "%s as %s" name w
          | PatFields fs ->
              Printf.sprintf "%s { %s }" name
                (String.concat " "
                   (List.map (fun (f, b) ->
                      if f = b then f else Printf.sprintf "%s as %s" f b) fs)) in
        Printf.sprintf "%s => %s" hd (fmt_expr body) in
      ignore motive;
      let scrutinee = match target with
        | EVar _ | ELit _ | EParen _ | ECall _ | EField _ -> fmt_expr target
        | _ -> "(" ^ fmt_expr target ^ ")" in
      Printf.sprintf "match %s { %s }" scrutinee (String.concat ", " (List.map br branches))
  | EJ (ELit (LitNumber n, _), d, p, _) when n = 0.0 ->
      (* `induct(d, p)` sugar: J with the placeholder motive 0 (parser.mly). *)
      Printf.sprintf "induct(%s, %s)" (fmt_expr d) (fmt_expr p)
  | EJ (c, d, p, _) ->
      Printf.sprintf "ind_path(%s, %s, %s)" (fmt_expr c) (fmt_expr d) (fmt_expr p)
  | EQuote (c, a, _) -> Printf.sprintf "quote(%s, %s)" (fmt_ty_term c) (fmt_expr a)
  | EElMatch (target, ret, body, _) ->
      Printf.sprintf "el_match(%s, %s, %s)"
        (fmt_expr target) (fmt_expr ret) (fmt_expr body)
  | _ -> raise Exit   (* construct not covered: abort the format (fail-safe) *)

and lam_params (ps : (string * ty) list) : string =
  (* an untyped lambda param `fun(a) => ...` parses to (a, TyPrim "unknown");
     emit it back bare, not as `a: unknown`. *)
  String.concat ", "
    (List.map (fun (n, t) -> if t = TyPrim "unknown" then n else n ^ ": " ^ fmt_ty t) ps)

(* ─── Statement ─────────────────────────────────────────────────────── *)

let lvalue_str = function
  | LVar x -> x
  | LField (x, f) -> x ^ "." ^ f

(* `mut ` before a binding the parser recorded as a cell *)
let mut_kw (l : location) : string =
  if Hashtbl.mem Surface_ast.mut_sites (l.file, l.start_line, l.start_col)
  then "mut " else ""

let rec fmt_stmt (f : fmt) (s : stmt) : unit =
  match s with
  (* `x := produce/spawn { ... }`: the rhs carries a statement block, so it
     is rendered multi-line here rather than through the single-line fmt_expr. *)
  | SLet (name, EProduce (body, _), loc) ->
      line f (Printf.sprintf "%s%s := produce {" (mut_kw loc) name);
      f.indent <- f.indent + 1; List.iter (fmt_stmt f) body; f.indent <- f.indent - 1;
      line f "}"
  | SLet (name, ESpawn (n_opt, body, _), loc) ->
      let hdr = match n_opt with
        | None -> Printf.sprintf "%s%s := spawn {" (mut_kw loc) name
        | Some n -> Printf.sprintf "%s%s := spawn in %s parallel {" (mut_kw loc) name (fmt_expr n) in
      line f hdr;
      f.indent <- f.indent + 1; List.iter (fmt_stmt f) body; f.indent <- f.indent - 1;
      line f "}"
  | SLet (name, e, loc) ->
      line f (Printf.sprintf "%s%s := %s" (mut_kw loc) name (fmt_expr e))
  | SAssignBecomes (lv, e, _) ->
      (* the write of a cell: `c <- e` *)
      line f (Printf.sprintf "%s <- %s" (lvalue_str lv) (fmt_expr e))
  | SReturn (e, _) -> line f ("return " ^ fmt_expr e)
  | SEmit (e, _) -> line f ("emit " ^ fmt_expr e)
  | SCall (name, args, _) ->
      line f (name ^ "(" ^ String.concat ", " (List.map fmt_expr args) ^ ")")
  | SIter (e, body, _) ->
      line f ("iter " ^ fmt_expr e ^ " do {");
      f.indent <- f.indent + 1; List.iter (fmt_stmt f) body; f.indent <- f.indent - 1;
      line f "}"
  | SWhile (e, body, _) ->
      line f ("while " ^ fmt_expr e ^ " do {");
      f.indent <- f.indent + 1; List.iter (fmt_stmt f) body; f.indent <- f.indent - 1;
      line f "}"
  | SWhen (c, body, branches, otherwise, _) ->
      line f (Printf.sprintf "when %s {" (fmt_expr c));
      f.indent <- f.indent + 1; List.iter (fmt_stmt f) body; f.indent <- f.indent - 1;
      List.iter (fun (bc, bbody) ->
        line f (Printf.sprintf "} otherwise when %s {" (fmt_expr bc));
        f.indent <- f.indent + 1; List.iter (fmt_stmt f) bbody; f.indent <- f.indent - 1
      ) branches;
      (match otherwise with
       | Some ob ->
           line f "} otherwise {";
           f.indent <- f.indent + 1; List.iter (fmt_stmt f) ob; f.indent <- f.indent - 1
       | None -> ());
      line f "}"
  | SForEvery (fk, var, e, body, _) ->
      line f (Printf.sprintf "for every %s in %s%s {" var (fmt_expr e)
                (match fk with ForWhenHere -> " when here" | ForParallel -> ""));
      f.indent <- f.indent + 1; List.iter (fmt_stmt f) body; f.indent <- f.indent - 1;
      line f "}"
  | SForces (stage, c, body, _) ->
      line f (Printf.sprintf "forces %s %s {" stage (fmt_expr c));
      f.indent <- f.indent + 1; List.iter (fmt_stmt f) body; f.indent <- f.indent - 1;
      line f "}"
  | SScope (name, body, _, _) ->
      (* the third field is a synthetic scope predicate (top in Omega), not
         surface syntax -- do not print it. *)
      line f (match name with Some n -> "scope " ^ n ^ " {" | None -> "scope {");
      f.indent <- f.indent + 1; List.iter (fmt_stmt f) body; f.indent <- f.indent - 1;
      line f "}"
  | SProduce (body, _) ->
      line f "produce {";
      f.indent <- f.indent + 1; List.iter (fmt_stmt f) body; f.indent <- f.indent - 1;
      line f "}"
  | SForever (body, _) ->
      line f "forever {";
      f.indent <- f.indent + 1; List.iter (fmt_stmt f) body; f.indent <- f.indent - 1;
      line f "}"
  | SPromote (e, _) -> line f ("promote " ^ fmt_expr e)
  | SDrop (sp, _) -> line f ("drop " ^ sp)
  | SNew (place, fas, _) ->
      (* field assignments are space-juxtaposed in the surface (`{ x 1 y 2 }`),
         NOT comma-separated -- a comma here would never re-parse. *)
      let assigns = String.concat " "
        (List.map (fun fa -> fa.fa_name ^ " " ^ fmt_expr fa.fa_value) fas) in
      line f (Printf.sprintf "%s \xe2\x9f\xa8 %s \xe2\x9f\xa9" place assigns)
  | SInSequence (x, e, body, _) ->
      line f (Printf.sprintf "in sequence over %s in %s {" x (fmt_expr e));
      f.indent <- f.indent + 1; List.iter (fmt_stmt f) body; f.indent <- f.indent - 1;
      line f "}"
  | SRepeat (n, body, other, _) ->
      line f (Printf.sprintf "repeat at most %d times {" n);
      f.indent <- f.indent + 1; List.iter (fmt_stmt f) body; f.indent <- f.indent - 1;
      line f "}";
      (match other with
       | Some ob ->
           line f "otherwise {";
           f.indent <- f.indent + 1; List.iter (fmt_stmt f) ob; f.indent <- f.indent - 1;
           line f "}"
       | None -> ())
  | _ -> raise Exit   (* uncovered stmt: abort (fail-safe) *)

(* ─── Top-level ─────────────────────────────────────────────────────── *)

let fmt_fun (f : fmt) (fn : fun_decl) : unit =
  let bounds = Option.value ~default:[]
      (Hashtbl.find_opt Surface_ast.fun_bounds (Surface_ast.site_of fn.fn_loc)) in
  let shown t = match List.assoc_opt t bounds with
    | Some a -> t ^ " uses " ^ a
    | None -> t in
  let tps = match fn.fn_type_params with
    | [] -> "" | ps -> "<" ^ String.concat ", " (List.map shown ps) ^ ">" in
  let params = String.concat ", "
    (List.map (fun p -> p.param_name ^ ": " ^ fmt_ty p.param_ty) fn.fn_params) in
  let ret = match fn.fn_return with Some t -> ": " ^ fmt_ty t | None -> "" in
  let visits = match fn.fn_visits with
    | [] -> "" | vs -> " visits " ^ String.concat ", " vs in
  let prefix = (if fn.fn_internal then "internal " else "")
               ^ (if Surface_ast.is_proof_fun fn then "proof " else "") in
  let oerr = match fn.fn_on_error with
    | Some e -> " on error " ^ e | None -> "" in
  let dom =
    if fn.fn_params = []
       && Hashtbl.mem Surface_ast.bare_nullary_decls
            (fn.fn_loc.file, fn.fn_loc.start_line, fn.fn_loc.start_col)
    then "" else "(" ^ params ^ ")" in
  if fn.fn_given then
    (* `is given`: no body to print — the signature and the word *)
    line f (Printf.sprintf "%sfun %s%s%s%s%s%s is given"
              prefix fn.fn_name tps dom oerr ret visits)
  else begin
    line f (Printf.sprintf "%sfun %s%s%s%s%s%s {" prefix fn.fn_name tps dom oerr ret visits);
    f.indent <- f.indent + 1;
    List.iter (fmt_stmt f) fn.fn_body;
    f.indent <- f.indent - 1;
    line f "}"
  end

let descriptor_str = function
  | PdBy s -> "by " ^ s
  | PdIdList ids -> String.concat ", " ids
  | PdType t -> fmt_ty t

let fmt_world (f : fmt) (wd : world_decl) : unit =
  (* prodotti/coproduct/quotient/subset -> forme speciali, Exit (fail-safe) *)
  if wd.wd_product_of <> [] || wd.wd_coproduct_of <> []
     || wd.wd_quotient_of <> None || wd.wd_subset_of <> None
     || wd.wd_coequalizer_of <> None
  then raise Exit;
  line f (Printf.sprintf "world %s {" wd.wd_name);
  f.indent <- f.indent + 1;
  List.iter (fun (wp : world_place) ->
    line f (Printf.sprintf "%s is %s" wp.wp_name (descriptor_str wp.wp_descriptor))
  ) wd.wd_places;
  f.indent <- f.indent - 1;
  line f "}"

(* A coproduct arm as written in `this > A :U B t u`. One printer for the one
   production (fmt_place). *)
let fmt_arm (v : variant) : string =
  if v.v_args = [] then v.v_name
  else Printf.sprintf "%s %s" v.v_name
         (String.concat " " (List.map fmt_ty v.v_args))

(* ?close=false leaves the house open (brace unclosed, indent raised):
   the caller prints the hosted arrows inside it and closes it. *)
(* The statement of a law, in the symbols it is written with: = ≠ ∧ ∨ → ¬,
   and ↔ for the conjunction of the two implications. *)
let rec fmt_statement (e : expr) : string =
  let sub e = match e with
    | ECall (("__heyt_and" | "__heyt_or" | "__heyt_imp"), _, _) | EParen _ ->
        "(" ^ fmt_statement e ^ ")"
    | EBinop ((OpEq | OpNeq), _, _, _) | EVar _ | ECall _ | ELit _ -> fmt_statement e
    | _ -> "(" ^ fmt_statement e ^ ")" in
  match e with
  | EParen (a, _) -> fmt_statement a
  | EBinop (OpEq, a, b, _) -> fmt_expr a ^ " = " ^ fmt_expr b
  | EBinop (OpNeq, a, b, _) -> fmt_expr a ^ " \xe2\x89\xa0 " ^ fmt_expr b
  | ECall ("__heyt_and", [ECall ("__heyt_imp", [p; q], _); ECall ("__heyt_imp", [q'; p'], _)], _)
    when p = p' && q = q' ->
      sub p ^ " \xe2\x86\x94 " ^ sub q
  | ECall ("__heyt_and", [a; b], _) -> sub a ^ " \xe2\x88\xa7 " ^ sub b
  | ECall ("__heyt_or", [a; b], _) -> sub a ^ " \xe2\x88\xa8 " ^ sub b
  | ECall ("__heyt_imp", [a; b], _) -> sub a ^ " \xe2\x86\x92 " ^ sub b
  | ECall ("__heyt_not", [a], _) -> "\xc2\xac" ^ sub a
  | _ -> fmt_expr e

let fmt_law (l : string) (st : law_statement) : string =
  let q = String.concat " " (List.map (fun (k, x, t) ->
      (match k with Forall -> "\xe2\x88\x80" | Exists -> "\xe2\x88\x83") ^ x ^ " : " ^ fmt_ty t)
      st.ls_quants) in
  Printf.sprintf "law %s %s%s%s" l q
    ((if st.ls_quants = [] then "" else ", ") ^ fmt_statement st.ls_body)
    (if st.ls_given then " is given" else "")

let fmt_place ?(close = true) (f : fmt) (pd : place_decl) : unit =
  (* `internal place P carried by C` / `place P carried by C` *)
  let internal = pd.pd_fusion <> None
    && Hashtbl.mem Surface_ast.internal_carrier_sites
         (pd.pd_loc.file, pd.pd_loc.start_line, pd.pd_loc.start_col) in
  let params = match pd.pd_type_params with
    | [] -> ""
    | ps ->
        "<" ^ String.concat ", " (List.map (fun p ->
            match List.assoc_opt p pd.pd_term_params with
            | Some t -> p ^ " : " ^ fmt_ty t
            | None -> p) ps) ^ ">" in
  let head kw = (if internal then "internal " else "") ^ kw ^ " " ^ pd.pd_name ^ params
    ^ (match pd.pd_fusion with Some c -> " carried by " ^ c | None -> "") in
  if close && pd.pd_arms <> [] && pd.pd_members = [] then
    (* a place declared by the arms it is the coproduct of: the canonical
       single-line form. *)
    line f (Printf.sprintf "%s { this > %s }" (head "place")
              (String.concat " :U " (List.map fmt_arm pd.pd_arms)))
  else if pd.pd_arms <> [] then begin
    (* sum-of-products (stage 3): the `this >` clause line, then the union's
       field obligations, multi-line. *)
    line f (Printf.sprintf "%s {" (head "place"));
    f.indent <- f.indent + 1;
    line f (Printf.sprintf "this > %s"
              (String.concat " :U " (List.map fmt_arm pd.pd_arms)));
    List.iter (fun m ->
      match m with
      | FoField fd -> line f (fd.fd_name ^ " " ^ fmt_ty fd.fd_ty)
      | FoLaw (l, None) -> line f ("law " ^ l)
      | FoLaw (l, Some st) -> line f (fmt_law l st)
      | FoOp _ | FoCell _ -> raise Exit  (* not enabled on unions *)
    ) pd.pd_members;
    if close then begin f.indent <- f.indent - 1; line f "}" end
  end
  else begin
  (* The surface
     never writes `in W` (the world is filesystem-inferred, pd_world = "__INFER");
     only emit `in W` if a concrete world was actually annotated. Clause order
     mirrors the parser: <on error>? in the header; the mono is a BODY
     clause (`this < B`), emitted as the first body line below. *)
  let world =
    if pd.pd_world = "__INFER" || pd.pd_world = "" then "" else " in " ^ pd.pd_world in
  let on_error = match pd.pd_on_error with Some e -> " on error " ^ e | None -> "" in
  let given = match Hashtbl.find_opt Surface_ast.carrier_headers pd.pd_name with
    | Some (_, true, _) -> " is given" | _ -> "" in
  let algebra = given ^ (if Hashtbl.mem Surface_ast.algebra_written pd.pd_name then " is algebra" else "") in
  let uses = match Hashtbl.find_opt Surface_ast.place_algebras pd.pd_name with
    | Some names -> " uses algebra " ^ String.concat ", " names | None -> "" in
  line f (Printf.sprintf "%s%s%s%s%s {"
            (head "place") algebra uses world on_error);
  f.indent <- f.indent + 1;
  (match pd.pd_subcontains with
   | Some b -> line f ("this < " ^ b)
   | None -> ());
  List.iter (fun m ->
    match m with
    | FoField fd -> line f (fd.fd_name ^ " " ^ fmt_ty fd.fd_ty)
    | FoOp op ->
        let params = String.concat ", "
          (List.map (fun p -> p.param_name ^ ": " ^ fmt_ty p.param_ty) op.op_params) in
        let ret = match op.op_return with Some t -> ": " ^ fmt_ty t | None -> "" in
        let alg = match op.op_algebra with
          | Some a -> " uses algebra " ^ a | None -> "" in
        let sym = match op.op_symbol with
          | Some s -> Printf.sprintf " as \"%s\"" s | None -> "" in
        let dom = if op.op_params = [] then "" else "(" ^ params ^ ")" in
        line f (Printf.sprintf "operation %s%s%s%s%s" op.op_name dom ret sym alg)
    | FoLaw (l, None) -> line f ("law " ^ l)
    | FoLaw (l, Some st) -> line f (fmt_law l st)
    | FoCell c ->
        line f (Printf.sprintf "cell %s from %s to %s"
                  c.cell_name (fmt_expr c.cell_src) (fmt_expr c.cell_tgt))
  ) pd.pd_members;
  if close then begin f.indent <- f.indent - 1; line f "}" end
  end

let fmt_functor (f : fmt) (ft : functor_decl) : unit =
  let params = String.concat ", "
    (List.map (fun (n, t) -> n ^ ": " ^ fmt_ty t) ft.ft_params) in
  let laws = String.concat "" (List.map (fun l -> "\n  law " ^ l) ft.ft_laws) in
  line f (Printf.sprintf "functor %s(%s) from %s to %s%s {"
            ft.ft_name params ft.ft_from_world ft.ft_to_world laws);
  f.indent <- f.indent + 1;
  line f ("return " ^ fmt_expr ft.ft_body);
  f.indent <- f.indent - 1;
  line f "}"

let fmt_nat_transform (f : fmt) (nt : nat_transform_decl) : unit =
  (* the surface keyword is two words, `nat transform`, not `nat_transform`. *)
  line f (Printf.sprintf "nat transform %s from %s to %s%s {"
            nt.nt_name nt.nt_source_morph nt.nt_target_morph
            (if nt.nt_given then " is given" else ""));
  f.indent <- f.indent + 1;
  List.iter (fun (obj, tgt) ->
    line f (Printf.sprintf "for each %s by %s" obj tgt)
  ) nt.nt_via_bindings;
  f.indent <- f.indent - 1;
  line f "}"

let fmt_space (f : fmt) (sd : space_decl) : unit =
  (* a non-trivial fold -> Exit (fail-safe). Common form: space N (in W)? *)
  if sd.sd_fold <> None then raise Exit;
  match sd.sd_world with
  | None -> line f (Printf.sprintf "space %s" sd.sd_name)
  | Some w -> line f (Printf.sprintf "space %s in %s" sd.sd_name w)

let mapping_kind_str = function
  | MapsTo -> "maps to"
  | ConvertsTo -> "converts to"
  | AggregatesTo -> "aggregates to"

let fmt_move (f : fmt) (mv : move_decl) : unit =
  match mv.mv_body with
  | MoveMerge m ->
      (* Form B: `move N unifies A, B { share ...; conflict on w resolves to fn }` *)
      line f (Printf.sprintf "move %s unifies %s {"
                mv.mv_name (String.concat ", " mv.mv_from));
      f.indent <- f.indent + 1;
      if m.merge_shares <> [] then
        line f ("share " ^ String.concat ", " m.merge_shares);
      List.iter (fun (field, fn) ->
        line f (Printf.sprintf "conflict on %s resolves to %s" field fn))
        m.merge_conflicts;
      f.indent <- f.indent - 1;
      line f "}"
  | MoveMapping maps ->
      (* Form A: `move N from W1 to W2 (requires Cap)? { mappings }` *)
      let from_w = match mv.mv_from with [w] -> w | _ -> raise Exit in
      let to_w = match mv.mv_to with Some w -> w | None -> raise Exit in
      let reqs = match mv.mv_requires_caps with
        | [] -> "" | cs -> " requires " ^ String.concat ", " cs in
      line f (Printf.sprintf "move %s from %s to %s%s {" mv.mv_name from_w to_w reqs);
      f.indent <- f.indent + 1;
      List.iter (fun (m : mapping_decl) ->
        line f (Printf.sprintf "%s %s %s by %s"
                  m.m_from (mapping_kind_str m.m_kind) m.m_to m.m_by))
        maps;
      f.indent <- f.indent - 1;
      line f "}"

let fmt_top (f : fmt) (td : top_decl) : unit =
  (match td with
   | TopFun fn -> fmt_fun f fn
   | TopPlace pd -> fmt_place f pd
   | TopWorld wd -> fmt_world f wd
   | TopFunctor ft -> fmt_functor f ft
   | TopNatTransform nt -> fmt_nat_transform f nt
   | TopSpace sd -> fmt_space f sd
   | TopMove mv -> fmt_move f mv
   | TopImport (s, _) -> line f (Printf.sprintf "import \"%s\"" s)
   | TopImportSym (m, name, alias, _) ->
       (match alias with
        | Some a -> line f (Printf.sprintf "import %s::%s as %s" m name a)
        | None   -> line f (Printf.sprintf "import %s::%s" m name))
   | TopImportFrom (m, name, sp, _) ->
       line f (Printf.sprintf "import %s::%s from %s" m name sp)
   | TopGeomMorphism gm ->
       line f (Printf.sprintf "geomorph %s from %s to %s {"
                 gm.gm_name gm.gm_source_site gm.gm_target_site);
       f.indent <- f.indent + 1;
       if gm.gm_f_lower_star_exact then line f "exact push";
       let fmt_dir kw (fd : fun_decl) =
         let params = String.concat ", "
           (List.map (fun p -> p.param_name ^ ": " ^ fmt_ty p.param_ty)
              fd.fn_params) in
         let ret = match fd.fn_return with Some t -> ": " ^ fmt_ty t | None -> "" in
         line f (Printf.sprintf "%s(%s)%s {" kw params ret);
         f.indent <- f.indent + 1; List.iter (fmt_stmt f) fd.fn_body;
         f.indent <- f.indent - 1; line f "}"
       in
       (match gm.gm_pull with Some fd -> fmt_dir "pull" fd | None -> ());
       (match gm.gm_push with Some fd -> fmt_dir "push" fd | None -> ());
       f.indent <- f.indent - 1;
       line f "}"
   | TopTopos td ->
       (* topos-per-space: objects/at/in are filesystem-inferred; the surface
          is `topos <name> where { <terminal>? <prop>* }`. The morphisms block is
          not covered -> Exit. *)
       (* the form that was read, not an invented one: a nameless topos
          takes its name from the file, and reprinting it would write a
          name the source does not have (which the round-trip fail-safe
          rejects, rightly). *)
       line f (if td.tp_anonymous then "topos where {"
               else Printf.sprintf "topos %s where {" td.tp_name);
       f.indent <- f.indent + 1;
       if td.tp_morphisms <> [] then begin
         (* a topos lists its morphisms as bare `morphism` lines. *)
         List.iter (fun op ->
           let kw = "morphism" in
           let params = String.concat ", "
             (List.map (fun p -> p.param_name ^ ": " ^ fmt_ty p.param_ty) op.op_params) in
           let ret = match op.op_return with Some t -> ": " ^ fmt_ty t | None -> "" in
           line f (Printf.sprintf "%s %s(%s)%s" kw op.op_name params ret))
           td.tp_morphisms
       end;
       List.iter (fun pr ->
         let params = String.concat ", "
           (List.map (fun (n, t) -> n ^ ": " ^ fmt_ty t) pr.pr_params) in
         let body = match pr.pr_body_opt with
           | Some e when pr.pr_quants <> [] ->
               " = " ^ String.concat " " (List.map (fun (k, x, t) ->
                   (match k with Forall -> "\xe2\x88\x80" | Exists -> "\xe2\x88\x83")
                   ^ x ^ " : " ^ fmt_ty t) pr.pr_quants)
               ^ " (" ^ fmt_statement e ^ ")"
           | Some e -> " = " ^ fmt_expr e | None -> "" in
         line f (Printf.sprintf "prop %s(%s)%s" pr.pr_name params body))
         td.tp_props;
       f.indent <- f.indent - 1;
       line f "}"
   | TopView vw ->
       line f (Printf.sprintf "view %s of %s {" vw.vw_name vw.vw_of);
       f.indent <- f.indent + 1;
       List.iter (function
         | VShowSimple n -> line f ("show " ^ n)
         | VShowAs (n, e) -> line f (Printf.sprintf "show %s = %s" n (fmt_expr e))
         | VShowLabel (n, l) -> line f (Printf.sprintf "show %s as \"%s\"" n l))
         vw.vw_items;
       f.indent <- f.indent - 1;
       line f "}"
   | TopMorph mp ->
       line f (Printf.sprintf "morph %s from %s to %s {"
                 mp.mp_name mp.mp_source mp.mp_target);
       f.indent <- f.indent + 1;
       (match mp.mp_on_object with
        | Some fd ->
            let params = String.concat ", "
              (List.map (fun p -> p.param_name ^ ": " ^ fmt_ty p.param_ty) fd.fn_params) in
            let ret = match fd.fn_return with Some t -> ": " ^ fmt_ty t | None -> "" in
            line f (Printf.sprintf "on object(%s)%s {" params ret);
            f.indent <- f.indent + 1; List.iter (fmt_stmt f) fd.fn_body;
            f.indent <- f.indent - 1; line f "}"
        | None -> ());
       List.iter (fun (a, b) -> line f (Printf.sprintf "on morphism %s via %s" a b))
         mp.mp_on_morphism_map;
       List.iter (fun l -> line f ("law " ^ l)) mp.mp_laws;
       f.indent <- f.indent - 1;
       line f "}"
   | TopReduction rd ->
       (* common form: `reduction <name> of <place> fold "<fn>" { <clauses> }`. *)
       if rd.rd_shot_ordering <> OrdSequential then raise Exit;  (* not surfaced *)
       let tps = match rd.rd_type_params with
         | [] -> "" | ps -> "<" ^ String.concat ", " ps ^ ">" in
       let multi = if rd.rd_multi_shot then " with multishot" else "" in
       let fold = match rd.rd_fold_name with
         | Some n -> Printf.sprintf " fold \"%s\"" n | None -> "" in
       line f (Printf.sprintf "reduction %s%s of %s%s%s {"
                 rd.rd_name tps rd.rd_of multi fold);
       f.indent <- f.indent + 1;
       List.iter (function
         | RcLet (n, e, _) -> line f (Printf.sprintf "%s := %s" n (fmt_expr e))
         | RcOn (ev, params, body, _) ->
             let ps = String.concat ", "
               (List.map (fun p -> p.param_name ^ ": " ^ fmt_ty p.param_ty) params) in
             line f (Printf.sprintf "on %s(%s) {" ev ps);
             f.indent <- f.indent + 1; List.iter (fmt_stmt f) body; f.indent <- f.indent - 1;
             line f "}")
         rd.rd_clauses;
       f.indent <- f.indent - 1;
       line f "}"
   | _ -> raise Exit);
  Buffer.add_char f.buf '\n'   (* blank line between top-level decls *)

(* ─── Parsing (reuses the frontend parser) ──────────────────────────── *)

let parse (source : string) : program option =
  Parser_state.reset ();   (* avoid stale synth_decls on re-parse *)
  Surface_ast.reset_parse_tables ();   (* and the sites of a previous reading *)
  Lexer.reset_statement ();
  let lexbuf = Lexing.from_string source in
  try
    let p = Parser.program Lexer.token lexbuf in
    (* the arrows declared in a place body are HOISTED by push_decl and
       live in the drain — without it the formatter never sees them and
       `--write` would silently DELETE every fun in a place body. Since
       the containment stone put every arrow inside a house, that is the
       whole corpus. The drain comes first: push_decl prepends, so the
       reversed order is the source order. *)
    Some (Parser_state.drain () @ p)
  with _ -> None

(* A reading: the program and the sites the parser wrote beside it (Ast_compare.sites). *)
let parse_reading (source : string) : (program * Ast_compare.site list) option =
  match parse source with
  | None -> None
  | Some prog -> Some (prog, Ast_compare.sites ())

(* The site of a declaration, to find the house it was written in. *)
let site_of_top (td : top_decl) : (string * int * int) option =
  let s (l : location) = Some (l.file, l.start_line, l.start_col) in
  match td with
  | TopFun fn -> s fn.fn_loc          | TopMorph mp -> s mp.mp_loc
  | TopView vd -> s vd.vw_loc         | TopMove mv -> s mv.mv_loc
  | TopFunctor ft -> s ft.ft_loc      | TopGeomMorphism gm -> s gm.gm_loc
  | TopNatTransform nt -> s nt.nt_loc | TopReduction rd -> s rd.rd_loc
  | _ -> None

let house_of_top (td : top_decl) : string option =
  match site_of_top td with
  | None -> None
  | Some k -> Hashtbl.find_opt Surface_ast.arrow_written_in k

let format_program (prog : program) : string option =
  try
    let f = mk () in
    (* The arrows go back to their houses. The parser hoists them to
       top level (push_decl), but the containment stone says an arrow
       lives in the body of the place it touches: reprinting them at
       column zero would produce a file the compiler itself rejects. The
       topography is recorded by site, so two arrows with the same name in
       different houses are never confused. *)
    let hosted = List.filter_map (fun td ->
      match house_of_top td with Some h -> Some (h, td) | None -> None) prog in
    List.iter (fun td ->
      match td with
      | TopPlace pd ->
          let mine = List.filter_map
            (fun (h, d) -> if h = pd.pd_name then Some d else None) hosted in
          if mine = [] then fmt_place f pd
          else begin
            (* the house reopens to take in its arrows *)
            fmt_place ~close:false f pd;
            List.iter (fun d -> fmt_top f d) mine;
            f.indent <- f.indent - 1;
            line f "}"
          end
      | _ when house_of_top td <> None -> ()   (* already printed inside its house *)
      | _ -> fmt_top f td) prog;
    Some (Buffer.contents f.buf)
  with Exit -> None   (* uncovered construct: no output (fail-safe) *)

(* ─── Round-trip: the formatter never corrupts ──────────────────────── *)

(* The names and kinds of the top-level declarations: what a reader of a program sees first. The
 * round-trip compares more: the whole tree, but for the positions (Ast_compare). *)
let top_names (prog : program) : string list =
  List.filter_map (function
    | TopFun fn -> Some ("fun:" ^ fn.fn_name)
    | TopPlace pd -> Some ("place:" ^ pd.pd_name)
    | TopWorld wd -> Some ("world:" ^ wd.wd_name)
    | TopFunctor ft -> Some ("functor:" ^ ft.ft_name)
    | TopNatTransform nt ->
        Some ("nat:" ^ nt.nt_name ^ (if nt.nt_given then ":given" else ""))
    | TopSpace sd -> Some ("space:" ^ sd.sd_name)
    | TopMove mv -> Some ("move:" ^ mv.mv_name)
    | TopTopos td -> Some ("topos:" ^ td.tp_name)
    | TopView vw -> Some ("view:" ^ vw.vw_name)
    | TopMorph mp -> Some ("morph:" ^ mp.mp_name)
    | TopReduction rd -> Some ("reduction:" ^ rd.rd_name)
    | _ -> None) prog

(* Format with a guarantee. Return the output only if BOTH hold:
 *   - the output re-parses to the same program: the whole tree is equal but for
 *     the positions (Ast_compare), so no change inside a body goes unseen, and the
 *     sites the parser writes beside the tree agree (the digits of an integral
 *     literal, the arrow of a call: Ast_compare.sites), and
 *   - formatting is idempotent: formatting the re-parsed output reproduces it
 *     byte-for-byte (a fixed point). Idempotence catches a formatter that is
 *     unstable under its own output -- a real proxy for "the AST round-tripped".
 * Otherwise None, and the caller leaves the file unchanged (fail-safe). *)
let safe_format (source : string) : string option =
  match parse_reading source with
  | None -> None   (* invalid source: leave it untouched *)
  | Some (prog, sites) ->
      match format_program prog with
      | None -> None   (* construct not covered *)
      | Some formatted ->
          match parse_reading formatted with
          | None -> None   (* the output does not re-parse: do NOT use it *)
          | Some (prog2, sites2) ->
              if not (Ast_compare.equal_readings (prog, sites) (prog2, sites2))
              then None  (* the program changed, in its tree or in its sites *)
              else match format_program prog2 with
                   | Some formatted2 when formatted2 = formatted -> Some formatted
                   | _ -> None   (* not idempotent: do NOT use it *)

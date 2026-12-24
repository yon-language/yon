(* SPDX-License-Identifier: AGPL-3.0-only *)
(* Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com> *)
(* algebra_check.ml — the certification of the laws of an algebra on each of
 * its models.
 *
 * A place that uses an algebra is a model of it: each law of the algebra,
 * stated over the algebra's own name, is read on the place, with the place's
 * funs for the algebra's operations. Each fun is unfolded to the terms of its
 * carrier, and the statement is decided:
 *   - on a finite carrier (a place of nullary arms), by evaluating the
 *     statement at every assignment of arms to its variables;
 *   - on a 64-bit word carried internally (the ring Z/2^64, whose sum and
 *     product wrap), by z3 over 64-bit bitvectors;
 *   - anything else is not decided.
 * The verdict is the one of the declared laws: proven, refuted (with a
 * counterexample), or unknown, which is not certified. *)

module S = Surface_ast

type law_result = {
  lr_place : string;
  lr_algebra : string;
  lr_law : string;
  lr_loc : S.location;
  lr_given : bool;            (* the model is declared an axiom (`is given`) *)
  lr_verdict : Law_check.verdict;
}

exception Not_modelled of string

let places (p : S.program) : (string * S.place_decl) list =
  List.filter_map (function S.TopPlace pd -> Some (pd.S.pd_name, pd) | _ -> None) p

(* The funs of a house, by their name in it. *)
let house_funs (p : S.program) (house : string) : (string * S.fun_decl) list =
  let prefix = house ^ "__" in
  let lp = String.length prefix in
  List.filter_map (function
    | S.TopFun fd when fd.S.fn_home = Some house -> Some (fd.S.fn_name, fd)
    | S.TopFun fd when String.length fd.S.fn_name > lp
                       && String.sub fd.S.fn_name 0 lp = prefix ->
        Some (String.sub fd.S.fn_name lp (String.length fd.S.fn_name - lp), fd)
    | _ -> None) p

(* The single expression a fun returns, when its body is one. *)
let returned (fd : S.fun_decl) : S.expr option =
  match fd.S.fn_body with
  | [S.SReturn (e, _)] -> Some e
  | _ -> None

let rec subst (env : (string * S.expr) list) (e : S.expr) : S.expr =
  let s = subst env in
  match e with
  | S.EVar (x, _) -> (match List.assoc_opt x env with Some v -> v | None -> e)
  | S.EParen (a, l) -> S.EParen (s a, l)
  | S.EBinop (o, a, b, l) -> S.EBinop (o, s a, s b, l)
  | S.ECall (f, args, l) -> S.ECall (f, List.map s args, l)
  | S.EIfThenElse (c, a, b, l) -> S.EIfThenElse (s c, s a, s b, l)
  | S.ENot (a, l) -> S.ENot (s a, l)
  | S.EEscape (a, l) -> S.EEscape (s a, l)
  | S.EHITElim (m, branches, x, l) ->
      S.EHITElim (m, List.map (fun (c, pat, b) -> (c, pat, s b)) branches, s x, l)
  | _ -> e

(* The statement on the model: the algebra's operators and operations become
   the house's funs, and every fun of the house is unfolded to its body,
   until only the carrier's own terms remain. *)
let short_name (f : string) : string =
  match String.rindex_opt f '_' with
  | Some i when i > 0 && f.[i - 1] = '_' -> String.sub f (i + 1) (String.length f - i - 1)
  | _ -> f

(* The funs of a house as a resolver: a call of one of them is its body, with
   the arguments for the parameters. *)
let house_resolver (funs : (string * S.fun_decl) list) (f : string) (args : S.expr list)
    : S.expr option =
  match List.assoc_opt (short_name f) funs with
  | Some fd ->
      (match returned fd with
       | Some body when List.length fd.S.fn_params = List.length args ->
           Some (subst (List.map2 (fun (p : S.param) a -> (p.S.param_name, a)) fd.S.fn_params args) body)
       | _ -> raise (Not_modelled ("fun " ^ short_name f ^ ", whose body is not one returned value")))
  | None -> None

(* The statement on the model: the algebra's operators become its
   operations, and each call is replaced by what the resolver gives for it,
   until only the carrier's own terms remain. *)
let unfold (algebra_ops : S.operation_decl list)
    (resolve : string -> S.expr list -> S.expr option) (e : S.expr) : S.expr =
  let sym_of = function
    | S.OpAdd -> Some "+" | S.OpSub -> Some "-" | S.OpMul -> Some "*"
    | S.OpDiv -> Some "/" | S.OpMod -> Some "%" | _ -> None in
  let rec go depth e =
    if depth > 32 then raise (Not_modelled "a fun of the house that does not unfold");
    let g = go depth in
    match e with
    | S.EParen (a, _) -> g a
    | S.EBinop (o, a, b, l) ->
        (match sym_of o with
         | Some sym when depth = 0
                         && List.exists (fun (op : S.operation_decl) -> op.S.op_symbol = Some sym) algebra_ops ->
             let op = List.find (fun (op : S.operation_decl) -> op.S.op_symbol = Some sym) algebra_ops in
             g (S.ECall (op.S.op_name, [a; b], l))
         | _ -> S.EBinop (o, g a, g b, l))
    | S.ECall (("__heyt_and" | "__heyt_or" | "__heyt_imp" | "__heyt_not" | "__text_concat") as f, args, l) ->
        S.ECall (f, List.map g args, l)
    | S.ECall (f, args, _) ->
        let args = List.map g args in
        (match resolve f args with
         | Some body -> go (depth + 1) body
         | None -> raise (Not_modelled ("a call of " ^ f)))
    | S.EIfThenElse (c, a, b, l) -> S.EIfThenElse (g c, g a, g b, l)
    | S.ENot (a, l) -> S.ENot (g a, l)
    | S.EEscape (a, l) -> S.EEscape (g a, l)
    | S.EHITElim (m, branches, x, l) ->
        S.EHITElim (m, List.map (fun (c, pat, b) -> (c, pat, g b)) branches, g x, l)
    | S.EVar (x, _) ->
        (* the name of a constant, or of a nullary fun of the house, is its value *)
        (match (try resolve x [] with Not_modelled _ -> None) with
         | Some body -> go (depth + 1) body
         | None -> e)
    | S.ELit _ -> e
    | _ -> raise (Not_modelled "a form outside the modelled fragment")
  in
  go 0 e

(* ─── a finite carrier: every assignment of arms ─────────────────────── *)

type value = Arm of string | Truth of bool

let rec eval (arms : string list) (env : (string * value) list) (e : S.expr) : value =
  let ev = eval arms env in
  let truth e = match ev e with Truth b -> b | Arm _ -> raise (Not_modelled "an arm where a truth was due") in
  match e with
  | S.EVar (x, _) ->
      (match List.assoc_opt x env with
       | Some v -> v
       | None when List.mem x arms -> Arm x
       | None -> raise (Not_modelled ("the name " ^ x)))
  | S.ELit (S.LitBool b, _) -> Truth b
  | S.EBinop (S.OpEq, a, b, _) -> Truth (ev a = ev b)
  | S.EBinop (S.OpNeq, a, b, _) -> Truth (ev a <> ev b)
  | S.EBinop (S.OpAnd, a, b, _) -> Truth (truth a && truth b)
  | S.EBinop (S.OpOr, a, b, _) -> Truth (truth a || truth b)
  | S.ENot (a, _) -> Truth (not (truth a))
  | S.ECall ("__heyt_and", [a; b], _) -> Truth (truth a && truth b)
  | S.ECall ("__heyt_or", [a; b], _) -> Truth (truth a || truth b)
  | S.ECall ("__heyt_imp", [a; b], _) -> Truth ((not (truth a)) || truth b)
  | S.ECall ("__heyt_not", [a], _) -> Truth (not (truth a))
  | S.EIfThenElse (c, a, b, _) -> if truth c then ev a else ev b
  | S.EHITElim (S.EVar ("__match", _), branches, x, _) ->
      (match ev x with
       | Arm a ->
           (match List.find_opt (fun (c, _, _) -> c = a || c = "_") branches with
            | Some (_, _, b) -> ev b
            | None -> raise (Not_modelled "a match without the arm"))
       | Truth _ -> raise (Not_modelled "a match on a truth"))
  | _ -> raise (Not_modelled "a form outside the modelled fragment")

let decide_finite (arms : string list) (st : S.law_statement) (body : S.expr) : Law_check.verdict =
  let rec all qs env =
    match qs with
    | [] -> (match eval arms env body with Truth b -> Ok b
                                          | Arm _ -> raise (Not_modelled "a statement that is no truth"))
    | (q, x) :: rest ->
        let results = List.map (fun a -> (a, all rest ((x, Arm a) :: env))) arms in
        (match q with
         | S.Forall ->
             (match List.find_opt (fun (_, r) -> r <> Ok true) results with
              | None -> Ok true
              | Some (a, Ok false) -> Error (Printf.sprintf "%s = %s" x a)
              | Some (a, Error w) -> Error (Printf.sprintf "%s = %s, %s" x a w)
              | Some (_, Ok true) -> Ok true)
         | S.Exists ->
             if List.exists (fun (_, r) -> r = Ok true) results then Ok true
             else Error (Printf.sprintf "no %s makes it true" x))
  in
  match all (List.map (fun (q, x, _) -> (q, x)) st.S.ls_quants) [] with
  | Ok true -> Law_check.Proven (Printf.sprintf "every assignment of the %d arms" (List.length arms))
  | Ok false -> Law_check.Refuted "the statement is false"
  | Error w -> Law_check.Refuted w

(* ─── a machine carrier: z3 over its values ──────────────────────────── *)

(* The machine values the solver models: a 64-bit two's-complement word,
   whose sum and product wrap, an IEEE double, rounded to nearest-even, and a
   text, whose one operation is the concatenation; two values are the same iff
   they have the same bits. *)
type machine = Word | Double | Characters

let machine_of_carrier = function
  | "i64" -> Some Word
  | "f64" -> Some Double
  | "text" -> Some Characters
  | _ -> None

let sort = function
  | Word -> "(_ BitVec 64)"
  | Double -> "(_ FloatingPoint 11 53)"
  | Characters -> "String"

let machine_name = function
  | Word -> "64-bit words"
  | Double -> "IEEE doubles"
  | Characters -> "texts"

let text_literal (s : string) : string =
  "\"" ^ String.concat "\"\"" (String.split_on_char '"' s) ^ "\""

(* A division has a value only where the divisor has one: the quotient of a machine is
   modelled where the divisor is a literal that is not zero - and on the words, where the
   pair is not the least over minus one, which leaves the range. Everywhere else the
   divisor can be zero, where the arrow reaches no value, and the term is not modelled. *)
let total_divisor (m : machine) (b : S.expr) : bool =
  let rec lit = function
    | S.EParen (a, _) -> lit a
    | S.ELit (S.LitNumber n, loc) -> S.int64_of_literal n loc
    | _ -> None in
  match m, lit b with
  | Word, Some k -> not (Int64.equal k 0L) && not (Int64.equal k (-1L))
  | Double, Some k -> not (Int64.equal k 0L)
  | _ -> false

let rec to_term (m : machine) (e : S.expr) : string =
  let t = to_term m in
  match m, e with
  | _, S.EVar (x, _) -> "|" ^ x ^ "|"
  | _, S.EParen (a, _) -> t a
  | Word, S.ELit (S.LitNumber n, loc) ->
      (match S.int64_of_literal n loc with
       | Some k -> Printf.sprintf "(_ bv%Lu 64)" k
       | None -> raise (Not_modelled "a literal that is no Int64"))
  | Double, S.ELit (S.LitNumber n, loc) ->
      (match Naturality_smtcheck.literal Naturality_smtcheck.F64 n loc with
       | Some l -> l | None -> raise (Not_modelled "a literal"))
  | Word, S.EBinop (S.OpAdd, a, b, _) -> Printf.sprintf "(bvadd %s %s)" (t a) (t b)
  | Word, S.EBinop (S.OpSub, a, b, _) -> Printf.sprintf "(bvsub %s %s)" (t a) (t b)
  | Word, S.EBinop (S.OpMul, a, b, _) -> Printf.sprintf "(bvmul %s %s)" (t a) (t b)
  (* The quotient is modelled only where the arrow is total: a divisor that is a literal
     other than zero, and not the pair that leaves the range. Where it is partial the term
     is not modelled, so nothing is certified of a point the machine refuses. *)
  | Word, S.EBinop (S.OpDiv, a, b, _) when total_divisor Word b ->
      Printf.sprintf "(bvsdiv %s %s)" (t a) (t b)
  | Double, S.EBinop (S.OpAdd, a, b, _) -> Printf.sprintf "(fp.add RNE %s %s)" (t a) (t b)
  | Double, S.EBinop (S.OpSub, a, b, _) -> Printf.sprintf "(fp.sub RNE %s %s)" (t a) (t b)
  | Double, S.EBinop (S.OpMul, a, b, _) -> Printf.sprintf "(fp.mul RNE %s %s)" (t a) (t b)
  | Double, S.EBinop (S.OpDiv, a, b, _) when total_divisor Double b ->
      Printf.sprintf "(fp.div RNE %s %s)" (t a) (t b)
  | Characters, S.ELit (S.LitString s, _) -> text_literal s
  | Characters, S.ECall ("__text_concat", [a; b], _) -> Printf.sprintf "(str.++ %s %s)" (t a) (t b)
  | _, S.EIfThenElse (c, a, b, _) -> Printf.sprintf "(ite %s %s %s)" (to_prop m c) (t a) (t b)
  | _ -> raise (Not_modelled "a term outside the machine fragment")

and to_prop (m : machine) (e : S.expr) : string =
  let t = to_term m and p = to_prop m in
  let cmp w d a b = match m with
    | Word -> Printf.sprintf "(%s %s %s)" w (t a) (t b)
    | Double -> Printf.sprintf "(%s %s %s)" d (t a) (t b)
    | Characters -> raise (Not_modelled "an order of texts") in
  match e with
  | S.EBinop (S.OpEq, a, b, _) -> Printf.sprintf "(= %s %s)" (t a) (t b)
  | S.EBinop (S.OpNeq, a, b, _) -> Printf.sprintf "(not (= %s %s))" (t a) (t b)
  | S.EBinop (S.OpLt, a, b, _) -> cmp "bvslt" "fp.lt" a b
  | S.EBinop (S.OpGt, a, b, _) -> cmp "bvsgt" "fp.gt" a b
  | S.EBinop (S.OpLeq, a, b, _) -> cmp "bvsle" "fp.leq" a b
  | S.EBinop (S.OpGeq, a, b, _) -> cmp "bvsge" "fp.geq" a b
  | S.EBinop (S.OpAnd, a, b, _) | S.ECall ("__heyt_and", [a; b], _) ->
      Printf.sprintf "(and %s %s)" (p a) (p b)
  | S.EBinop (S.OpOr, a, b, _) | S.ECall ("__heyt_or", [a; b], _) ->
      Printf.sprintf "(or %s %s)" (p a) (p b)
  | S.ECall ("__heyt_imp", [a; b], _) -> Printf.sprintf "(=> %s %s)" (p a) (p b)
  | S.ENot (a, _) | S.ECall ("__heyt_not", [a], _) -> Printf.sprintf "(not %s)" (p a)
  | S.EParen (a, _) -> p a
  | _ -> raise (Not_modelled "a proposition outside the machine fragment")

(* The first line of z3's model of a variable, `x = value`, for the
   counterexample. *)
let model_of (out : string) : string =
  let flat = String.concat " " (List.map String.trim (String.split_on_char '\n' out)) in
  match String.index_opt flat '(' with
  | Some i -> String.sub flat i (String.length flat - i)
  | None -> flat

(* ─── the machine's own arithmetic, on fixed candidates ───────────────── *)

(* A value of the machine: a word, or a double, compared by its bits. *)
type mvalue = W of int64 | D of float | C of string

let candidates = function
  | Word -> List.map (fun x -> W x)
              [0L; 1L; -1L; 2L; Int64.max_int; Int64.min_int; 4294967296L; 3L]
  | Double -> List.map (fun x -> D x)
                [0.0; -0.0; 1.0; -1.0; 0.1; 0.2; 0.3; 1e16; 1e308; nan; infinity]
  | Characters -> List.map (fun x -> C x) [""; "a"; "b"; "ab"]

let rec mterm (env : (string * mvalue) list) (e : S.expr) : mvalue =
  let t = mterm env in
  match e with
  | S.EVar (x, _) -> (match List.assoc_opt x env with Some v -> v | None -> raise (Not_modelled x))
  | S.EParen (a, _) -> t a
  | S.ELit (S.LitNumber n, loc) ->
      (match env, S.int64_of_literal n loc with
       | (_, D _) :: _, _ -> D n
       | _, Some k -> W k
       | _, None -> raise (Not_modelled "a literal that is no Int64"))
  | S.ELit (S.LitString s, _) -> C s
  | S.ECall ("__text_concat", [a; b], _) ->
      (match t a, t b with
       | C x, C y -> C (x ^ y)
       | _ -> raise (Not_modelled "a term outside the machine fragment"))
  | S.EBinop (o, a, b, _) ->
      (match o, t a, t b with
       | S.OpAdd, W x, W y -> W (Int64.add x y)
       | S.OpSub, W x, W y -> W (Int64.sub x y)
       | S.OpMul, W x, W y -> W (Int64.mul x y)
       | S.OpAdd, D x, D y -> D (x +. y)
       | S.OpSub, D x, D y -> D (x -. y)
       | S.OpMul, D x, D y -> D (x *. y)
       (* at a point the model knows both sides, so the quotient is modelled exactly where
          it has a value: not by zero, and not the least over minus one *)
       | S.OpDiv, W x, W y
         when not (Int64.equal y 0L)
              && not (Int64.equal x Int64.min_int && Int64.equal y (-1L)) ->
           W (Int64.div x y)
       | S.OpDiv, D x, D y when y <> 0.0 -> D (x /. y)
       | _ -> raise (Not_modelled "a term outside the machine fragment"))
  | S.EIfThenElse (c, a, b, _) -> if mprop env c then t a else t b
  | _ -> raise (Not_modelled "a term outside the machine fragment")

and mprop (env : (string * mvalue) list) (e : S.expr) : bool =
  let same a b = match a, b with
    | W x, W y -> Int64.equal x y
    (* the same value iff the same bits; every NaN is the one NaN *)
    | D x, D y -> (Float.is_nan x && Float.is_nan y) || Int64.equal (Int64.bits_of_float x) (Int64.bits_of_float y)
    | C x, C y -> String.equal x y
    | _ -> false in
  (* the machine's order: signed on a word, IEEE on a double, where NaN is
     below nothing and above nothing *)
  let less a b = match a, b with
    | W x, W y -> Int64.compare x y < 0
    | D x, D y -> x < y
    | _ -> false in
  let at_most a b = match a, b with
    | W x, W y -> Int64.compare x y <= 0
    | D x, D y -> x <= y
    | _ -> false in
  let p = mprop env in
  match e with
  | S.EBinop (S.OpEq, a, b, _) -> same (mterm env a) (mterm env b)
  | S.EBinop (S.OpNeq, a, b, _) -> not (same (mterm env a) (mterm env b))
  | S.EBinop (S.OpLt, a, b, _) -> less (mterm env a) (mterm env b)
  | S.EBinop (S.OpGt, a, b, _) -> less (mterm env b) (mterm env a)
  | S.EBinop (S.OpLeq, a, b, _) -> at_most (mterm env a) (mterm env b)
  | S.EBinop (S.OpGeq, a, b, _) -> at_most (mterm env b) (mterm env a)
  | S.EBinop (S.OpAnd, a, b, _) | S.ECall ("__heyt_and", [a; b], _) -> p a && p b
  | S.EBinop (S.OpOr, a, b, _) | S.ECall ("__heyt_or", [a; b], _) -> p a || p b
  | S.ECall ("__heyt_imp", [a; b], _) -> (not (p a)) || p b
  | S.ENot (a, _) | S.ECall ("__heyt_not", [a], _) -> not (p a)
  | S.EParen (a, _) -> p a
  | _ -> raise (Not_modelled "a proposition outside the machine fragment")

let show = function
  | W x -> Int64.to_string x
  | D x -> Printf.sprintf "%h (%g)" x x
  | C x -> Printf.sprintf "%S" x

(* An assignment of candidates where a statement with only ∀ is false: a
   counterexample in the machine's own arithmetic. *)
let search (m : machine) (st : S.law_statement) (body : S.expr) : string option =
  let rec go vars env =
    match vars with
    | [] -> if mprop env body then None
            else Some (String.concat ", " (List.rev_map (fun (x, v) -> x ^ " = " ^ show v) env))
    | x :: rest ->
        List.fold_left (fun acc v -> match acc with Some _ -> acc | None -> go rest ((x, v) :: env))
          None (candidates m) in
  go (List.map (fun (_, x, _) -> x) st.S.ls_quants) []

let decide_machine (m : machine) (st : S.law_statement) (body : S.expr) : Law_check.verdict =
  let all_forall = List.for_all (fun (q, _, _) -> q = S.Forall) st.S.ls_quants in
  match (if all_forall then search m st body else None) with
  | Some cex -> Law_check.Refuted (Printf.sprintf "in the arithmetic of %s, at %s" (machine_name m) cex)
  | None ->
  let all_forall = List.for_all (fun (q, _, _) -> q = S.Forall) st.S.ls_quants in
  let program =
    if all_forall then
      String.concat "" (List.map (fun (_, x, _) ->
          Printf.sprintf "(declare-const |%s| %s)\n" x (sort m)) st.S.ls_quants)
      ^ Printf.sprintf "(assert (not %s))\n(check-sat)\n(get-model)\n" (to_prop m body)
    else
      let formula = List.fold_right (fun (q, x, _) acc ->
          Printf.sprintf "(%s ((|%s| %s)) %s)"
            (match q with S.Forall -> "forall" | S.Exists -> "exists") x (sort m) acc)
          st.S.ls_quants (to_prop m body) in
      Printf.sprintf "(assert (not %s))\n(check-sat)\n" formula in
  if not (Law_check.z3_available ()) then Law_check.Unknown "z3 is not installed"
  else
    match Naturality_smtcheck.run_z3 program with
    | Error e -> Law_check.Unknown e
    | Ok out ->
        let lines = String.split_on_char '\n' out in
        let what = machine_name m in
        (match String.trim (List.hd lines) with
         | "unsat" -> Law_check.Proven ("z3, over " ^ what)
         | "sat" ->
             let rest = String.concat "\n" (List.tl lines) in
             Law_check.Refuted (Printf.sprintf "z3 finds %s where it is false%s" what
                                  (if all_forall then ": " ^ model_of rest else ""))
         | r -> Law_check.Unknown ("z3 answers " ^ r))

(* ─── Omega: the three truth values of Heyting G3 ───────────────────── *)

(* The carrier proposition has three points, absent < unknown < present: the
   meet is the least, the join the greatest, a → b is present where a is at
   most b and b elsewhere, and ¬a is a → absent. A connective between two
   points is the operation of Omega; between two statements it is the
   connective of the statement, its meet on the two decided points. Every
   assignment of the three points is read. *)
let rec g3_term (env : (string * int) list) (e : S.expr) : int =
  let t = g3_term env in
  match e with
  | S.EVar (x, _) -> (match List.assoc_opt x env with Some v -> v | None -> raise (Not_modelled x))
  | S.EParen (a, _) -> t a
  | S.ELit (S.LitHeytAbsent, _) -> 0
  | S.ELit (S.LitHeytUnknown, _) -> 1
  | S.ELit (S.LitHeytPresent, _) -> 2
  | S.ECall ("__heyt_and", [a; b], _) -> min (t a) (t b)
  | S.ECall ("__heyt_or", [a; b], _) -> max (t a) (t b)
  | S.ECall ("__heyt_imp", [a; b], _) -> let x = t a and y = t b in if x <= y then 2 else y
  | S.ECall ("__heyt_not", [a], _) -> if t a = 0 then 2 else 0
  | _ -> raise (Not_modelled "a term outside the truth values of Omega")

and g3_prop (env : (string * int) list) (e : S.expr) : bool =
  let p = g3_prop env and t = g3_term env in
  match e with
  | S.EBinop (S.OpEq, a, b, _) -> t a = t b
  | S.EBinop (S.OpNeq, a, b, _) -> t a <> t b
  | S.EBinop (S.OpAnd, a, b, _) | S.ECall ("__heyt_and", [a; b], _) -> p a && p b
  | S.EBinop (S.OpOr, a, b, _) | S.ECall ("__heyt_or", [a; b], _) -> p a || p b
  | S.ECall ("__heyt_imp", [a; b], _) -> (not (p a)) || p b
  | S.ENot (a, _) | S.ECall ("__heyt_not", [a], _) -> not (p a)
  | S.EParen (a, _) -> p a
  | _ -> raise (Not_modelled "a statement outside the truth values of Omega")

let g3_name = function 0 -> "absent" | 1 -> "unknown" | _ -> "present"

let decide_g3 (st : S.law_statement) (body : S.expr) : Law_check.verdict =
  let rec all qs env =
    match qs with
    | [] -> if g3_prop env body then None else Some []
    | (q, x) :: rest ->
        let at v = all rest ((x, v) :: env) in
        (match q with
         | S.Forall ->
             List.fold_left (fun acc v -> match acc with
                 | Some _ -> acc
                 | None -> Option.map (fun w -> (x, v) :: w) (at v)) None [0; 1; 2]
         | S.Exists ->
             if List.exists (fun v -> at v = None) [0; 1; 2] then None
             else Some []) in
  match all (List.map (fun (q, x, _) -> (q, x)) st.S.ls_quants) [] with
  | None -> Law_check.Proven "every assignment of the three truth values of Omega"
  | Some [] -> Law_check.Refuted "the statement is false on the three truth values of Omega"
  | Some w -> Law_check.Refuted (String.concat ", "
                (List.map (fun (x, v) -> x ^ " = " ^ g3_name v) w))

(* ─── the models of the program ──────────────────────────────────────── *)

let laws_of (apd : S.place_decl) =
  List.filter_map (function S.FoLaw (law, Some st) -> Some (law, st) | _ -> None) apd.S.pd_members

let ops_of (apd : S.place_decl) =
  List.filter_map (function S.FoOp o -> Some o | _ -> None) apd.S.pd_members

(* ─── a law proved on the signature ─────────────────────────────────────
   A signature's law that follows from the laws stated before it holds on every
   model of the signature, whatever the model: it is a theorem, proved once, by
   z3 over an uninterpreted carrier and uninterpreted operations, with those laws
   as the assumptions. A law that does not follow is an axiom, and it is
   certified on each model. *)

let rec signature_term (ops : S.operation_decl list) (e : S.expr) : string =
  let t = signature_term ops in
  match e with
  | S.EVar (x, _) -> "|" ^ x ^ "|"
  | S.EParen (a, _) -> t a
  | S.ECall (f, [], _) when List.exists (fun (o : S.operation_decl) -> o.S.op_name = short_name f) ops ->
      (* a constant is applied to nothing: it is its own name *)
      "|" ^ short_name f ^ "|"
  | S.ECall (f, args, _) when List.exists (fun (o : S.operation_decl) -> o.S.op_name = short_name f) ops ->
      Printf.sprintf "(|%s| %s)" (short_name f) (String.concat " " (List.map t args))
  | _ -> raise (Not_modelled "a term outside the signature")

let rec signature_prop (ops : S.operation_decl list) (e : S.expr) : string =
  let t = signature_term ops and p = signature_prop ops in
  match e with
  | S.EBinop (S.OpEq, a, b, _) -> Printf.sprintf "(= %s %s)" (t a) (t b)
  | S.EBinop (S.OpNeq, a, b, _) -> Printf.sprintf "(not (= %s %s))" (t a) (t b)
  | S.ECall ("__heyt_and", [a; b], _) -> Printf.sprintf "(and %s %s)" (p a) (p b)
  | S.ECall ("__heyt_or", [a; b], _) -> Printf.sprintf "(or %s %s)" (p a) (p b)
  | S.ECall ("__heyt_imp", [a; b], _) -> Printf.sprintf "(=> %s %s)" (p a) (p b)
  | S.ECall ("__heyt_not", [a], _) -> Printf.sprintf "(not %s)" (p a)
  | S.EParen (a, _) -> p a
  | _ -> raise (Not_modelled "a proposition outside the signature")

let signature_formula ops (st : S.law_statement) : string =
  List.fold_right (fun (q, x, _) acc ->
      Printf.sprintf "(%s ((|%s| C)) %s)"
        (match q with S.Forall -> "forall" | S.Exists -> "exists") x acc)
    st.S.ls_quants (signature_prop ops st.S.ls_body)

(* The names of the operations a statement speaks of. *)
let mentioned (ops : S.operation_decl list) (e : S.expr) : string list =
  let named x = List.exists (fun (o : S.operation_decl) -> o.S.op_name = x) ops in
  let rec go e = match e with
    | S.EVar (x, _) when named x -> [x]
    | S.ECall (f, args, _) ->
        (if named (short_name f) then [short_name f] else []) @ List.concat_map go args
    | S.EBinop (_, a, b, _) -> go a @ go b
    | S.EParen (a, _) -> go a
    | _ -> [] in
  go e

let follows (ops : S.operation_decl list) (assumed : S.law_statement list) (st : S.law_statement) : bool =
  (* a law that first speaks of an operation says what nothing before it says *)
  let known = List.concat_map (fun (a : S.law_statement) -> mentioned ops a.S.ls_body) assumed in
  List.for_all (fun x -> List.mem x known) (mentioned ops st.S.ls_body)
  &&
  try
    let declared = String.concat "" (List.map (fun (o : S.operation_decl) ->
        let c = String.concat " " (List.map (fun _ -> "C") o.S.op_params) in
        Printf.sprintf "(declare-fun |%s| (%s) C)\n" o.S.op_name c) ops) in
    let program =
      "(declare-sort C 0)\n" ^ declared
      ^ String.concat "" (List.map (fun a ->
          Printf.sprintf "(assert %s)\n" (signature_formula ops a)) assumed)
      ^ Printf.sprintf "(assert (not %s))\n(check-sat)\n" (signature_formula ops st) in
    Law_check.z3_available ()
    && (match Naturality_smtcheck.run_z3 program with
        | Ok out -> String.trim (List.hd (String.split_on_char '\n' out)) = "unsat"
        | Error _ -> false)
  with Not_modelled _ -> false

(* What a model answers for `V.associative` and `V.commutative`: the law the word
   names, not a law that happens to carry the name. The statement is the
   canonical one over the operation `op`, and the answer is whether it follows
   from the laws of the algebra, proved by z3 over an uninterpreted carrier; a
   law written with the operator of `op` is read as `op`. Another name is
   answered by the law of that name. *)
let canonical_law (carrier : string) (law : string) : S.law_statement option =
  let l = S.dummy_loc in
  let v x = S.EVar (x, l) and op a b = S.ECall ("op", [a; b], l) in
  let all xs = List.map (fun x -> (S.Forall, x, S.TyUser carrier)) xs in
  match law with
  | "commutative" ->
      Some { S.ls_quants = all ["a"; "b"];
             ls_body = S.EBinop (S.OpEq, op (v "a") (v "b"), op (v "b") (v "a"), l) }
  | "associative" ->
      Some { S.ls_quants = all ["a"; "b"; "c"];
             ls_body = S.EBinop (S.OpEq, op (op (v "a") (v "b")) (v "c"),
                                 op (v "a") (op (v "b") (v "c")), l) }
  | _ -> None

let read_symbols (ops : S.operation_decl list) (e : S.expr) : S.expr =
  let sym_of = function
    | S.OpAdd -> Some "+" | S.OpSub -> Some "-" | S.OpMul -> Some "*"
    | S.OpDiv -> Some "/" | S.OpMod -> Some "%" | _ -> None in
  let rec go e = match e with
    | S.EParen (a, _) -> go a
    | S.EBinop (o, a, b, l) ->
        (match sym_of o with
         | Some sym when List.exists (fun (op : S.operation_decl) ->
               op.S.op_symbol = Some sym && List.length op.S.op_params = 2) ops ->
             let op = List.find (fun (op : S.operation_decl) ->
                 op.S.op_symbol = Some sym && List.length op.S.op_params = 2) ops in
             S.ECall (op.S.op_name, [go a; go b], l)
         | _ -> S.EBinop (o, go a, go b, l))
    | S.ECall (f, args, l) -> S.ECall (f, List.map go args, l)
    | e -> e in
  go e

let states_by_law (apd : S.place_decl) (law : string) : bool =
  match canonical_law apd.S.pd_name law with
  | None -> List.exists (function S.FoLaw (l, _) -> l = law | _ -> false) apd.S.pd_members
  | Some st ->
      let ops = ops_of apd in
      List.exists (fun (o : S.operation_decl) -> o.S.op_name = "op") ops
      &&
      let assumed = List.filter_map (fun (_, (a : S.law_statement)) ->
          let a = { a with S.ls_body = read_symbols ops a.S.ls_body } in
          match signature_formula ops a with
          | _ -> Some a
          | exception Not_modelled _ -> None) (laws_of apd) in
      assumed <> [] && follows ops assumed st

(* The theorems of the signatures: (the signature that states it, the law). Only
   a signature is asked, an algebra another algebra is below; its assumptions
   are the laws above it and the ones it states first. *)
let theorems (ps : (string * S.place_decl) list) : (string * string) list =
  let is_signature a = List.exists (fun (_, (pd : S.place_decl)) ->
      pd.S.pd_subcontains = Some a && Hashtbl.mem S.algebra_places pd.S.pd_name) ps in
  List.concat_map (fun (a, (apd : S.place_decl)) ->
      if not (Hashtbl.mem S.algebra_places a && is_signature a) then [] else
      let ops = ops_of apd in
      let (found, _) = List.fold_left (fun (found, assumed) (law, st) ->
          if Hashtbl.mem S.law_origin (a, law) then (found, assumed @ [st])
          else if assumed <> [] && follows ops assumed st then ((a, law) :: found, assumed)
          else (found, assumed @ [st])) ([], []) (laws_of apd) in
      found) ps

let is_theorem (theorems : (string * string) list) (a : string) (law : string) : bool =
  let origin = Option.value ~default:a (Hashtbl.find_opt S.law_origin (a, law)) in
  List.mem (origin, law) theorems

(* The funs of a house that give the operations of one algebra, by the
   operations' names. *)
let funs_of_model (pname : string) (a : string) (ops : S.operation_decl list)
    (funs : (string * S.fun_decl) list) : (string * S.fun_decl) list =
  List.filter_map (fun (o : S.operation_decl) ->
      Option.map (fun fd -> (o.S.op_name, fd))
        (List.assoc_opt (S.model_fun pname a o.S.op_name) funs)) ops
  @ funs

(* A place that uses an algebra: its laws read on the place's funs. *)
let check_models (p : S.program) (ps : (string * S.place_decl) list)
    (theorems : (string * string) list) : law_result list =
  List.concat_map (fun (pname, (pd : S.place_decl)) ->
    let algebras = match Hashtbl.find_opt S.place_algebras pname with Some l -> l | None -> [] in
    let house = house_funs p pname in
    let internal = Hashtbl.mem S.internal_carrier_sites
        (pd.S.pd_loc.S.file, pd.S.pd_loc.S.start_line, pd.S.pd_loc.S.start_col) in
    List.concat_map (fun a ->
      match List.assoc_opt a ps with
      | Some apd when Hashtbl.mem S.algebra_places a ->
          let ops = ops_of apd in
          let funs = funs_of_model pname a ops house in
          (* the concatenation is the carrier's own, and has no body to unfold; a
             fun of that name with a body is that body *)
          let resolve f args =
            match pd.S.pd_fusion, short_name f, List.assoc_opt "concat" funs with
            | Some "text", "concat", Some fd when fd.S.fn_given ->
                Some (S.ECall ("__text_concat", args, pd.S.pd_loc))
            | _ -> house_resolver funs f args in
          (* a model that does not give every operation is refused by the
             checker of models; its laws are not read on it. A place that shows
             its carrier and takes the structure whole from it is the carrier
             model, certified as such *)
          if not (List.for_all (fun (o : S.operation_decl) -> List.mem_assoc o.S.op_name funs) ops)
             || (Hashtbl.mem S.carrier_taken (pname, a) && not internal)
          then [] else
          List.map (fun (law, st) ->
            let verdict =
              try
                let body = unfold ops resolve st.S.ls_body in
                let nullary = pd.S.pd_arms <> []
                  && List.for_all (fun (v : S.variant) -> v.S.v_args = []) pd.S.pd_arms in
                if nullary && pd.S.pd_fusion = None then
                  decide_finite (List.map (fun (v : S.variant) -> v.S.v_name) pd.S.pd_arms) st body
                else
                  match pd.S.pd_fusion with
                  | Some c when (internal || c = "text") && machine_of_carrier c <> None ->
                      (match machine_of_carrier c with
                       | Some m -> decide_machine m st body
                       | None -> assert false)
                  | _ ->
                      Law_check.Unknown (Printf.sprintf
                        "%s is neither a finite place of arms nor a machine word carried internally (i64, f64)"
                        pname)
              with Not_modelled why -> Law_check.Unknown ("the statement on " ^ pname ^ " contains " ^ why)
            in
            { lr_place = pname; lr_algebra = a; lr_law = law; lr_loc = pd.S.pd_loc;
              lr_given = false; lr_verdict = verdict })
            (List.filter (fun (law, _) -> not (is_theorem theorems a law)) (laws_of apd))
      | _ -> []) algebras) ps

(* The carrier models an algebra declares (`carried by C`): its laws read on
   the machine's operation of each symbol. *)
let check_carriers (ps : (string * S.place_decl) list) (theorems : (string * string) list) : law_result list =
  List.concat_map (fun (a, (apd : S.place_decl)) ->
    match Hashtbl.find_opt S.carrier_models a with
    | None -> []
    | Some models ->
        let ops = ops_of apd in
        List.concat_map (fun (c, given, loc) ->
          let resolve f args =
            match List.find_opt (fun (o : S.operation_decl) -> o.S.op_name = short_name f) ops with
            | Some o ->
                (match o.S.op_symbol with
                 | Some sym ->
                     (match Algebra_models.machine_term sym args loc with
                      | Some t -> Some t
                      | None -> raise (Not_modelled ("the operation " ^ o.S.op_name ^ ", whose symbol " ^ sym ^ " the machine has no operation for")))
                 | None -> raise (Not_modelled ("the operation " ^ o.S.op_name ^ ", which has no symbol")))
            | None -> None in
          List.map (fun (law, st) ->
            let verdict =
              if c = "proposition" then
                (try decide_g3 st (unfold ops resolve st.S.ls_body)
                 with Not_modelled why -> Law_check.Unknown ("the statement on " ^ c ^ " contains " ^ why))
              else
              match machine_of_carrier c with
              | None -> Law_check.Unknown (Printf.sprintf "the machine of %s is not modelled (i64, f64 are)" c)
              | Some m ->
                  (try decide_machine m st (unfold ops resolve st.S.ls_body)
                   with Not_modelled why -> Law_check.Unknown ("the statement on " ^ c ^ " contains " ^ why))
            in
            { lr_place = "the carrier " ^ c; lr_algebra = a; lr_law = law; lr_loc = loc;
              lr_given = given; lr_verdict = verdict })
            (List.filter (fun (law, _) -> not (is_theorem theorems a law)) (laws_of apd))) models) ps

(* The catalog of the algebras is the set of the places declared `is algebra`.
   An operation that names one (`operation op(...) uses algebra A`) names such
   a place, by the same rule as `place P uses algebra A`, and a law its house
   declares by name alone, with no statement, must be a law of A, stated or
   named there: the only check is that A declares it, and that certifies nothing. *)
let not_certified (house : string) (a : string) (law : string) (loc : S.location) (why : string)
    : law_result =
  { lr_place = house; lr_algebra = a; lr_law = law; lr_loc = loc;
    lr_given = false; lr_verdict = Law_check.Unknown why }

let laws_by_name (pd : S.place_decl) =
  List.filter_map (function S.FoLaw (law, None) -> Some law | _ -> None) pd.S.pd_members

let check_named_algebra (ps : (string * S.place_decl) list) (house : string)
    (by_name : string list) (o : S.operation_decl) : law_result list =
  match o.S.op_algebra with
  | None -> []
  | Some a ->
      (match List.assoc_opt a ps with
       | Some apd when Hashtbl.mem S.algebra_places a ->
           List.filter_map (fun law ->
             if List.mem law apd.S.pd_laws then None
             else Some (not_certified house a law o.S.op_loc
               (Printf.sprintf "%s does not state it, and the operation %s takes its laws from %s"
                  a o.S.op_name a))) by_name
       | _ ->
           [not_certified house a ("of the operation " ^ o.S.op_name) o.S.op_loc
              (Printf.sprintf "%s is no algebra: an algebra is a place written `is algebra` or `this <` an algebra" a)])

let check_named_algebras (p : S.program) (ps : (string * S.place_decl) list) : law_result list =
  List.concat_map (function
    | S.TopPlace pd ->
        List.concat_map (check_named_algebra ps pd.S.pd_name (laws_by_name pd)) (ops_of pd)
    | S.TopOperation o -> check_named_algebra ps o.S.op_name [] o
    | _ -> []) p

let check (p : S.program) : law_result list =
  (* the driver's diagnostics read the program as it was parsed: the signatures
     are read whole here, and reading them again changes nothing *)
  let p = Algebra_models.read_signatures p in
  let ps = places p in
  let proved = theorems ps in
  check_carriers ps proved @ check_models p ps proved @ check_named_algebras p ps

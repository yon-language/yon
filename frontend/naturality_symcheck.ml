(* SPDX-License-Identifier: AGPL-3.0-only *)
(* Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com> *)
(* naturality_symcheck.ml — when two terms of a carrier are one term.
 *
 * Two questions the checker asks of a pair of expressions, and nothing else:
 *
 *   1. are they the same term (expr_equal), literals compared by the digits
 *      that were written, so a value a double would round is not read as the
 *      value a Int64 names;
 *   2. are they the same element of the free commutative ring over their
 *      opaque leaves (ring_equal), the normal form of a polynomial: this
 *      closes distributivity and the collecting of like terms, and it is a
 *      decision on that fragment. It decides identities between Int64 values
 *      (Dispatcher.ty_term_equal), never a square between Number functions:
 *      Number is an IEEE double, and a double is no ring.
 *
 * The leaves are keyed by their canonical form (canonicalize below), which
 * orders the operands of + and *, so x*2 and 2*x are one atom.
 *
 * The square of a natural transformation is not decided here: it is decided
 * where the arrow lives, by the machine of the functor (Functor_check), which
 * reads the clause of each object and the fun that realizes each generator. *)

module S = Surface_ast

(* Alpha-equivalence: structural comparison up to variable renaming. For the
 * naturality check the free variables are the function parameters (usually
 * "input" or "x").
 *
 * For now this is a purely syntactic comparison (no alpha-renaming), which is
 * enough for the common case where parameters have standardized names. *)
let rec expr_equal (a : S.expr) (b : S.expr) : bool =
  match a, b with
  | S.ELit (la, sa), S.ELit (lb, sb) -> literal_equal la lb && same_digits (la, sa) (lb, sb)
  | S.EVar (na, _), S.EVar (nb, _) -> na = nb
  | S.EField (ea, fa, _), S.EField (eb, fb, _) ->
      fa = fb && expr_equal ea eb
  | S.ECall (fa, asa, _), S.ECall (fb, asb, _) ->
      fa = fb
      && List.length asa = List.length asb
      && List.for_all2 expr_equal asa asb
  | S.EBinop (opa, la, ra, _), S.EBinop (opb, lb, rb, _) ->
      opa = opb && expr_equal la lb && expr_equal ra rb
  | S.EApp (ha, asa, _), S.EApp (hb, asb, _) ->
      expr_equal ha hb
      && List.length asa = List.length asb
      && List.for_all2 expr_equal asa asb
  | S.EHITConstr (ca, asa, _), S.EHITConstr (cb, asb, _) ->
      ca = cb
      && List.length asa = List.length asb
      && List.for_all2 expr_equal asa asb
  | S.ERefl (ea, _), S.ERefl (eb, _) -> expr_equal ea eb
  | S.EPathBack (ea, _), S.EPathBack (eb, _) -> expr_equal ea eb
  | S.EPathThrough (pa, fa, _), S.EPathThrough (pb, fb, _) -> expr_equal pa pb && expr_equal fa fb
  | S.EPathApp (pa, da, _), S.EPathApp (pb, db, _) -> da = db && expr_equal pa pb
  | S.EParen (ea, _), eb -> expr_equal ea eb
  | ea, S.EParen (eb, _) -> expr_equal ea eb
  | _ -> false  (* altre forme: pessimistico *)

and literal_equal (a : S.literal) (b : S.literal) : bool =
  match a, b with
  | S.LitNumber x, S.LitNumber y -> Float.equal x y
  | S.LitString x, S.LitString y -> x = y
  | _ -> a = b

(* Two integer literals are one text when their digits are: a double holds 53 bits, so past 2^53 two
   integers round to one double, and at Int64 they are two values. A literal the compiler made (a
   folded sum keeps the place of its left operand) has no digits of its own: its value is all it is. *)
and same_digits ((la, sa) : S.literal * S.location) ((lb, sb) : S.literal * S.location) : bool =
  let digits l (s : S.location) = match l with
    | S.LitNumber v ->
        (match Hashtbl.find_opt S.exact_int_literals (s.S.file, s.S.start_line, s.S.start_col) with
         | Some d when float_of_string_opt d = Some v ->
             Some (match Int64.of_string_opt d with Some n -> Int64.to_string n | None -> d)
         | _ -> None)
    | _ -> None in
  match digits la sa, digits lb sb with
  | Some da, Some db -> da = db
  | _ -> true


(* A total order on expressions, used for commutative canonicalization. The
 * order is arbitrary but consistent: literal < var < field < call < binop;
 * within the same family, lexicographic on the data. *)
let rec compare_expr (a : S.expr) (b : S.expr) : int =
  let tag e = match e with
    | S.ELit _ -> 0
    | S.EVar _ -> 1
    | S.EField _ -> 2
    | S.ECall _ -> 3
    | S.EBinop _ -> 4
    | S.EParen _ -> 5
    | _ -> 99
  in
  let ta = tag a and tb = tag b in
  if ta <> tb then compare ta tb
  else
    match a, b with
    | S.ELit (la, _), S.ELit (lb, _) -> compare la lb
    | S.EVar (na, _), S.EVar (nb, _) -> compare na nb
    | S.EField (ea, fa, _), S.EField (eb, fb, _) ->
        let c = compare fa fb in
        if c <> 0 then c else compare_expr ea eb
    | S.ECall (na, asa, _), S.ECall (nb, asb, _) ->
        let c = compare na nb in
        if c <> 0 then c
        else compare_lists asa asb
    | S.EBinop (opa, la, ra, _), S.EBinop (opb, lb, rb, _) ->
        let c = compare opa opb in
        if c <> 0 then c
        else let c2 = compare_expr la lb in
             if c2 <> 0 then c2 else compare_expr ra rb
    | S.EParen (ea, _), S.EParen (eb, _) -> compare_expr ea eb
    | _ -> 0  (* same tag but uncovered form: arbitrary *)

and compare_lists xs ys =
  match xs, ys with
  | [], [] -> 0
  | [], _ -> -1
  | _, [] -> 1
  | x :: xs', y :: ys' ->
      let c = compare_expr x y in
      if c <> 0 then c else compare_lists xs' ys'

(* Canonicalize commutative ops by ordering the operands *)
let rec canonicalize (e : S.expr) : S.expr =
  match e with
  | S.EBinop (op, l, r, loc) when op = S.OpAdd || op = S.OpMul ->
      (* Flatten the associative chain: collect all the left and right operands
       * that use the same operator *)
      let rec flatten acc e =
        match e with
        | S.EBinop (op', l', r', _) when op' = op ->
            flatten (flatten acc l') r'
        | _ -> canonicalize e :: acc
      in
      let operands = flatten [] (S.EBinop (op, l, r, loc)) in
      (* Ordina e ricostrui-left-associativo *)
      let sorted = List.sort compare_expr operands in
      (match sorted with
       | [] -> e  (* impossibile *)
       | [x] -> x
       | first :: rest ->
           List.fold_left
             (fun acc operand -> S.EBinop (op, acc, operand, loc))
             first rest)
  | S.EBinop (op, l, r, loc) ->
      S.EBinop (op, canonicalize l, canonicalize r, loc)
  | S.ECall (n, args, loc) -> S.ECall (n, List.map canonicalize args, loc)
  | S.EField (obj, fld, loc) -> S.EField (canonicalize obj, fld, loc)
  | S.EParen (inner, _) -> canonicalize inner
  | _ -> e

(* ─── Ring solver: decide equality in a free commutative ring ───────────
 *
 * canonicalize above handles commutativity of + and * (it sorts operands),
 * but it does NOT distribute: x*(a+b) and x*a + x*b stay distinct, so the
 * naturality check reports Inconclusive on them. This solver closes that gap
 * for the pure polynomial fragment.
 *
 * The idea is the standard normal form for polynomials. Treat every leaf the
 * normalizer cannot reduce (a variable, a field access, an opaque call) as an
 * indeterminate, an "atom". Then any expression built from atoms with +, -, *
 * and numeric constants is a multivariate polynomial, and two polynomials are
 * equal in the ring exactly when they have the same normal form:
 *
 *     polynomial = a finite sum of monomials
 *     monomial   = a rational coefficient times a product of atoms with
 *                  multiplicities, e.g. 3 * x^2 * y
 *
 * Addition adds coefficients of like monomials; multiplication distributes
 * (monomial times monomial multiplies coefficients and adds exponents). On
 * this fragment the procedure is complete and decidable: it always returns a
 * verdict, never a false Inconclusive. The honest boundary is the fragment
 * itself: as soon as a leaf is an atom the normalizer could not inline away,
 * it is treated as an opaque indeterminate. That is sound (an opaque leaf is
 * just a variable), but it means an equality that depends on the meaning of
 * that leaf will not be decided here. *)

(* A monomial: atoms (in their canonical printed form) mapped to their positive
   integer exponents. The empty map is the constant monomial 1. We key atoms by
   a canonical string so monomials compare and merge structurally. *)
module AtomMap = Map.Make (String)
type monomial = int AtomMap.t

(* A polynomial: monomials (keyed by a canonical string of the monomial) mapped
   to their coefficient. A monomial absent from the map has coefficient zero. *)
module MonoMap = Map.Make (String)

(* The ring is Z/2^64, the ring Int64 is: a coefficient is an Int64, and
   OCaml's Int64 addition and multiplication wrap, which is exactly that ring,
   so a coefficient never leaves its domain. Division is not a ring operation
   and never enters (to_poly leaves the ring on it). *)
type coeff = Int64.t

let coeff_add = Int64.add
let coeff_mul = Int64.mul
let coeff_is_zero a = Int64.equal a 0L

(* Print a monomial (its atom->exponent map) to a canonical key. Atoms are
   already sorted by AtomMap, so the key is unique for the monomial. *)
let monomial_key (m : monomial) : string =
  AtomMap.bindings m
  |> List.filter (fun (_, e) -> e <> 0)
  |> List.map (fun (a, e) -> Printf.sprintf "%s^%d" a e)
  |> String.concat "*"

(* Multiply two monomials: add exponents atom by atom. *)
let monomial_mul (a : monomial) (b : monomial) : monomial =
  AtomMap.union (fun _ ea eb -> Some (ea + eb)) a b

type polynomial = (monomial * coeff) MonoMap.t

let poly_zero : polynomial = MonoMap.empty

(* Add one monomial with a coefficient into a polynomial, merging like terms
   and dropping the term if the coefficient becomes zero. *)
let poly_add_term (p : polynomial) (m : monomial) (c : coeff) : polynomial =
  if coeff_is_zero c then p
  else
    let k = monomial_key m in
    match MonoMap.find_opt k p with
    | None -> MonoMap.add k (m, c) p
    | Some (_, c0) ->
        let c' = coeff_add c0 c in
        if coeff_is_zero c' then MonoMap.remove k p
        else MonoMap.add k (m, c') p

let poly_add (a : polynomial) (b : polynomial) : polynomial =
  MonoMap.fold (fun _ (m, c) acc -> poly_add_term acc m c) b a

let poly_neg (a : polynomial) : polynomial =
  MonoMap.map (fun (m, c) -> (m, Int64.neg c)) a

let poly_mul (a : polynomial) (b : polynomial) : polynomial =
  MonoMap.fold (fun _ (ma, ca) acc ->
    MonoMap.fold (fun _ (mb, cb) acc2 ->
      poly_add_term acc2 (monomial_mul ma mb) (coeff_mul ca cb)
    ) b acc
  ) a poly_zero

(* The constant polynomial c (the empty monomial with coefficient c). *)
let poly_const (c : coeff) : polynomial =
  poly_add_term poly_zero AtomMap.empty c

(* A single atom as a polynomial: the monomial atom^1 with coefficient 1. *)
let poly_atom (key : string) : polynomial =
  poly_add_term poly_zero (AtomMap.singleton key 1) 1L

(* Raised when an opaque leaf has no INJECTIVE printed key, i.e. it contains a
   form outside the rendered fragment (a non-arithmetic operator, or a
   constructor not in [render]'s explicit list). Such a leaf must NOT be keyed
   to a shared sentinel ("?"): two distinct un-renderable leaves would then
   alias to the same atom and could make [poly_equal] report a FALSE Proven.
   We signal the gap instead; [to_poly] turns it into None, the leaf leaves the
   ring, and the verdict degrades to Inconclusive. Sound by construction:
   never a false Proven, only the (correct) loss of a claim we cannot justify
   injectively. *)
exception Opaque_unrenderable

(* The value of a constant of Int64 of the kernel, `__i64_<digits>`: the integer itself, never
   through a double. *)
let int64_constant (name : string) : Int64.t option =
  if String.length name > 6 && String.sub name 0 6 = "__i64_"
  then Int64.of_string_opt (String.sub name 6 (String.length name - 6))
  else None

(* Try to read an expression as a polynomial over its opaque leaves. Returns
   None when the expression leaves the ring fragment in a way we will not model
   (for example OpMod, or a non-integer/non-constant division), so the caller
   falls back to the existing Inconclusive path rather than guessing. *)
let rec to_poly (e : S.expr) : polynomial option =
  match e with
  | S.ELit (S.LitNumber f, _) ->
      (* a double names one integer below 2^53 only: past it, it is the rounding of several, and
         which one was meant is lost. A fraction is no element of the ring either. *)
      if S.names_one_integer f
      then Some (poly_const (Int64.of_float f))
      else None
  | S.EVar (name, _) when int64_constant name <> None ->
      Option.map poly_const (int64_constant name)
  | S.EParen (inner, _) -> to_poly inner
  | S.EBinop (S.OpAdd, l, r, _) ->
      (match to_poly l, to_poly r with
       | Some pl, Some pr -> Some (poly_add pl pr)
       | _ -> None)
  | S.EBinop (S.OpSub, l, r, _) ->
      (match to_poly l, to_poly r with
       | Some pl, Some pr -> Some (poly_add pl (poly_neg pr))
       | _ -> None)
  | S.EBinop (S.OpMul, l, r, _) ->
      (match to_poly l, to_poly r with
       | Some pl, Some pr -> Some (poly_mul pl pr)
       | _ -> None)
  | S.EBinop ((S.OpDiv | S.OpMod), _, _, _) -> None
  | _ ->
      (* Any other leaf (variable, field access, opaque call) is an opaque
         indeterminate. We key it by its canonical printed form, so two
         syntactically identical leaves are the same atom. If the leaf has no
         injective key (Opaque_unrenderable), it leaves the ring -> None, which
         the caller reads as Inconclusive. Never a false Proven via alias. *)
      (match expr_to_atom_key e with
       | exception Opaque_unrenderable -> None
       | key -> Some (poly_atom key))

(* Canonical string for an opaque leaf, reusing canonicalize so that two leaves
   equal up to operator commutativity hash to the same atom. *)
and expr_to_atom_key (e : S.expr) : string =
  let rec render x =
    match x with
    | S.EVar (n, _) -> "v:" ^ n
    | S.ELit (S.LitNumber f, _) -> "n:" ^ string_of_float f
    | S.ELit (S.LitString s, _) -> "s:" ^ s
    | S.ELit (S.LitBool b, _) -> "b:" ^ string_of_bool b
    | S.EField (o, f, _) -> "f:" ^ f ^ "(" ^ render o ^ ")"
    | S.ECall (n, args, _) ->
        "c:" ^ n ^ "(" ^ String.concat "," (List.map render args) ^ ")"
    | S.EParen (i, _) -> render i
    | S.EBinop (op, l, r, _) ->
        let ops = (match op with
          | S.OpAdd -> "+" | S.OpSub -> "-" | S.OpMul -> "*"
          | S.OpDiv -> "/" | S.OpMod -> "%"
          | _ -> raise Opaque_unrenderable) in
        "(" ^ render l ^ ops ^ render r ^ ")"
    | _ -> raise Opaque_unrenderable
  in
  render (canonicalize e)

(* Two polynomials are equal iff they have the same monomials with the same
   coefficients. Since the maps are keyed canonically, structural equality of
   the coefficient maps is exactly ring equality. *)
let poly_equal (a : polynomial) (b : polynomial) : bool =
  let coeffs p =
    MonoMap.bindings p
    |> List.map (fun (k, (_, c)) -> (k, c))
    |> List.sort compare
  in
  coeffs a = coeffs b

(* Decide whether two expressions are equal as elements of the free commutative
   ring over their opaque leaves. Returns None when either side leaves the
   ring fragment. *)
let ring_equal (l : S.expr) (r : S.expr) : bool option =
  match to_poly l, to_poly r with
  | Some pl, Some pr -> Some (poly_equal pl pr)
  | _ -> None

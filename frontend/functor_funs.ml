(* SPDX-License-Identifier: AGPL-3.0-only *)
(* Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com> *)
(* The action of a functor on the points of an object is an arrow of the target topos, and an
   arrow is a fun: in the whole program each functor stands beside its fun, which every pass reads
   as any other. The functor itself keeps the two ends and its laws.

   The component of a nat transform from F to G at an object A is an arrow F(A) -> G(A): its fun is
   found in the place it ends in, G(A), or in the one it starts from, as the fun of a generator is. *)

module S = Surface_ast

let place_of (t : S.ty) : string option =
  match t with
  | S.TyUser n -> Some n
  | S.TyPrim "number" -> Some "Number"
  | S.TyPrim "text" -> Some "Text"
  | S.TyPrim "boolean" -> Some "Boolean"
  | _ -> None

(* the object a functor takes A to *)
let value_at (p : S.program) (functor_ : string) (a : string) : string option =
  List.find_map (function
    | S.TopFunctor { S.ft_fun = { S.fn_params = [ x ]; fn_return = Some r; _ } as fd; _ }
      when fd.S.fn_name = functor_ && place_of x.S.param_ty = Some a -> place_of r
    | _ -> None) p

let component (p : S.program) (nt : S.nat_transform_decl) ((a, f) : string * string) : string * string =
  let in_house h = List.exists (function
      | S.TopFun fd -> fd.S.fn_home = Some h && fd.S.fn_name = f | _ -> false) p in
  let houses = List.filter_map (fun g -> value_at p g a) [ nt.S.nt_target_morph; nt.S.nt_source_morph ] in
  match List.find_opt in_house houses with
  | Some h -> (a, h ^ "__" ^ f)
  | None -> (a, f)

let lift (p : S.program) : S.program =
  List.concat_map (function
    | S.TopFunctor ft as d -> [ S.TopFun ft.S.ft_fun; d ]
    | S.TopNatTransform nt ->
        [ S.TopNatTransform { nt with S.nt_via_bindings = List.map (component p nt) nt.S.nt_via_bindings } ]
    | d -> [ d ]) p

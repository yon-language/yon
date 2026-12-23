(* SPDX-License-Identifier: AGPL-3.0-only *)
(* Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com> *)
(* The action of a functor on the points of an object is an arrow of the target topos, and an
   arrow is a fun: in the whole program each functor stands beside its fun, which every pass reads
   as any other. The functor itself keeps the two ends. *)

module S = Surface_ast

let lift (p : S.program) : S.program =
  List.concat_map (function
    | S.TopFunctor ft as d -> [ S.TopFun ft.S.ft_fun; d ]
    | d -> [ d ]) p

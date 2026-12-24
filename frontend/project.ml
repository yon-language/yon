(* SPDX-License-Identifier: AGPL-3.0-only *)
(* Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com> *)
(* project.ml — the canonical project loader and whole-program diagnostic pass.
 *
 * The LSP and (later) the driver share this: load a package (its files + the
 * manifest + the place->Space census) and run the whole-program / project-context
 * semantic checks, returning canonical Diagnostics. One source of truth for "what
 * a project's diagnostics are", so the editor and the compiler cannot disagree.
 *
 * The CHECK LOGIC is reused verbatim from the pure functions the driver already
 * calls (Space_liveness.check_drops and the Manifest.check_ family), so there is
 * no duplicated logic; this module unifies only the loading and orchestration.
 * `overrides` lets
 * the LSP substitute an open buffer's unsaved text for its file on disk.
 *)

module S = Surface_ast

type file_info = {
  fi_space : string;      (* the file's Space (directory); "" = project root *)
  fi_path  : string;
  fi_prog  : S.program;   (* its parsed, drained declarations *)
}

type loaded = {
  root        : string;                       (* the package root (holds yon.toml) *)
  declared    : string list;                 (* Spaces declared in the manifest *)
  place_space : (string, string) Hashtbl.t;  (* place name -> its Space (directory) *)
  merged      : S.program;                    (* all files, merged *)
  space_nodes : S.program;                    (* filesystem-derived TopSpace decls (one per directory) *)
  files       : file_info list;               (* per-file, for the layout/boundary/entry checks *)
  wm          : Manifest.world_map option;    (* the manifest (worlds), if any *)
  place_acc   : (string * string * string) list;  (* (place name, file, Space) *)
  main_files  : string list;                  (* files that define `fun main` *)
  entry_name  : string;                       (* the entrypoint place name (default "Entry") *)
}

let parse_text ?(file : string = "") (src : string) : S.program =
  let lexbuf = Lexing.from_string src in
  (* Stamp the file onto every location parsed from this buffer, so a
     whole-program diagnostic (drop, boundary) can be attributed to the exact file
     it came from -- not by matching (line, col), which two files can share. *)
  Lexing.set_filename lexbuf file;
  Parser_state.reset ();
  let p = Parser.program Lexer.token lexbuf in
  p @ Parser_state.drain ()

let read_file (fn : string) : string =
  let ic = open_in fn in
  let s = really_input_string ic (in_channel_length ic) in
  close_in ic; s

(* Walk up from a file to the nearest directory carrying a yon.toml. None if the
 * file is not inside a package (the LSP then stays in single-file mode). *)
let root_of_file (path : string) : string option =
  let rec up dir =
    if Sys.file_exists (Filename.concat dir Package_layout.manifest_name) then Some dir
    else
      let parent = Filename.dirname dir in
      if parent = dir then None else up parent
  in
  try up (Filename.dirname path) with _ -> None

(* Load a project. A file with an override uses that in-memory text instead of
 * disk; a file that fails to read or parse contributes nothing (the open file's
 * own parse error is reported through the LSP's single-file path). *)
(* ─── The prelude ────────────────────────────────────────────────────
   Real Yon source that travels WITH THE COMPILER (Rust's core/std model),
   read into every compilation BEFORE user files. Resolution: $YON_PRELUDE,
   else <exe>/../../../prelude (the dev tree), else ./prelude. A missing
   directory is an empty prelude — never an error (so minimal
   environments still compile). *)
let prelude_dir () : string option =
  let cands =
    (match Sys.getenv_opt "YON_PRELUDE" with Some d -> [d] | None -> [])
    @ [ Filename.concat (Filename.dirname Sys.executable_name)
          "../../../prelude" ] in
  (* NO cwd fallback: the prelude travels WITH THE COMPILER and must not be
     user-writable — a project-local prelude/ would grant Constant (site-free
     status) to arbitrary user places. $YON_PRELUDE stays for dev overrides. *)
  List.find_opt (fun d -> Sys.file_exists d && Sys.is_directory d) cands

(* ─── The prelude as a PACKAGE ──────────────────────────────────────────
   prelude/ carries a yon.toml ([world.Num] spaces=["num"], …) and its files
   live in spaces (num/, text/, logic/, err/). Each unit rides with its SPACE
   and the world map rides along, merging into every compilation (the USER
   wins a collision). A flat file directly under prelude/ keeps space "".
   A missing directory is an empty prelude — never an error. *)
let prelude_units_cache :
  ((string * string * string) list * Manifest.world_map option) option ref =
  ref None

let prelude_units () :
  (string * string * string) list * Manifest.world_map option =
  match !prelude_units_cache with
  | Some c -> c
  | None ->
      let c =
        match prelude_dir () with
        | None -> ([], None)
        | Some d ->
            let wm =
              let mp = Filename.concat d Package_layout.manifest_name in
              if Sys.file_exists mp then
                (try Some (Manifest.parse_file mp)
                 with Manifest.Manifest_error _ -> None)
              else None in
            let units =
              Package_layout.layout ~root:d
              |> List.filter_map (fun (u : Package_layout.unit_loc) ->
                   try Some (u.Package_layout.ul_path,
                             u.Package_layout.ul_space,
                             read_file u.Package_layout.ul_path)
                   with _ -> None) in
            (units, wm) in
      prelude_units_cache := Some c; c

let prelude_space_nodes () : Surface_ast.top_decl list =
  match prelude_dir () with
  | None -> []
  | Some d ->
      (* the synthesized decls carry the PRELUDE SITE in their loc.file —
         every downstream skip keys on the site, never on the bare name
         (a user space named `text` must keep its runtime registration) *)
      Package_layout.space_decls ~root:d
      |> List.map (function
        | Surface_ast.TopSpace sd ->
            Surface_ast.TopSpace
              { sd with Surface_ast.sd_loc =
                  { Surface_ast.dummy_loc with
                    Surface_ast.file =
                      Filename.concat d sd.Surface_ast.sd_name } }
        | other -> other)

let prelude_sources () : (string * string) list =
  List.map (fun (p, _, t) -> (p, t)) (fst (prelude_units ()))

(* the place names the prelude declares — the collision fence consults this *)
let prelude_place_names () : string list =
  prelude_sources ()
  |> List.concat_map (fun (path, text) ->
       try
         parse_text ~file:path text
         |> List.filter_map
              (function S.TopPlace pd -> Some pd.S.pd_name | _ -> None)
       with _ -> [])

let load ~(root : string) ?(overrides : (string * string) list = []) () : loaded =
  (* the cells of a previous compilation are not this one's (the LSP
     compiles many times in one process) *)
  Hashtbl.reset Surface_ast.mut_sites;
  Hashtbl.reset Surface_ast.explicit_type_args;
  Hashtbl.reset Surface_ast.elaborated_calls;
  Hashtbl.reset Surface_ast.composite_ends;
  Hashtbl.reset Surface_ast.instance_call_types;
  Hashtbl.reset Surface_ast.own_instance_calls;
  Hashtbl.reset Surface_ast.transport_sites;
  Hashtbl.reset Surface_ast.text_concat_sites;
  Hashtbl.reset Surface_ast.univalence_sites;
  Hashtbl.reset Surface_ast.bounded_funs;
  Hashtbl.reset Surface_ast.fun_bounds;
  Hashtbl.reset Surface_ast.algebra_ancestors;
  Hashtbl.reset Surface_ast.algebra_ops;
  Hashtbl.reset Surface_ast.law_origin;
  Hashtbl.reset Surface_ast.carrier_taken;
  Hashtbl.reset Surface_ast.model_arrows;
  Hashtbl.reset Surface_ast.fun_values;
  Hashtbl.reset Surface_ast.fun_value_sites;
  (* the algebras are read again from these sources: written, deduced, with
     their carriers and their models *)
  Hashtbl.reset Surface_ast.algebra_places;
  Hashtbl.reset Surface_ast.algebra_written;
  Hashtbl.reset Surface_ast.carrier_headers;
  Hashtbl.reset Surface_ast.carrier_models;
  Hashtbl.reset Surface_ast.place_algebras;
  let wm =
    let mpath = Filename.concat root Package_layout.manifest_name in
    if Sys.file_exists mpath then
      (try Some (Manifest.parse_file mpath) with Manifest.Manifest_error _ -> None)
    else None
  in
  let declared = match wm with
    | Some wm ->
        List.sort compare (Hashtbl.fold (fun k _ acc -> k :: acc) wm.Manifest.space_world [])
    | None -> []
  in
  let files =
    List.filter_map
      (fun (u : Package_layout.unit_loc) ->
         let text =
           match List.assoc_opt u.Package_layout.ul_path overrides with
           | Some t -> Some t
           | None -> (try Some (read_file u.Package_layout.ul_path) with _ -> None)
         in
         match text with
         | None -> None
         | Some t ->
             (try Some { fi_space = u.Package_layout.ul_space;
                         fi_path = u.Package_layout.ul_path;
                         fi_prog = parse_text ~file:u.Package_layout.ul_path t }
              with _ -> None))
      (Package_layout.layout ~root)
  in
  let files =
    (fst (prelude_units ())
     |> List.filter_map (fun (p, sp, t) ->
          try Some { fi_space = sp; fi_path = p;
                     fi_prog = parse_text ~file:p t }
          with _ -> None))
    @ files in
  let merged = Prop_quantifiers.expand (Algebra_models.complete (Functor_funs.lift (List.concat_map (fun f -> f.fi_prog) files))) in
  let place_space : (string, string) Hashtbl.t = Hashtbl.create 32 in
  let place_acc = ref [] and main_files = ref [] in
  List.iter
    (fun f ->
       List.iter
         (function
           | S.TopPlace pd ->
               if f.fi_space <> "" then Hashtbl.replace place_space pd.S.pd_name f.fi_space;
               place_acc := (pd.S.pd_name, f.fi_path, f.fi_space) :: !place_acc
           | S.TopFun fd when fd.S.fn_name = "main" -> main_files := f.fi_path :: !main_files
           | _ -> ())
         f.fi_prog)
    files;
  let entry_name =
    match wm with Some w -> (match w.Manifest.pkg_entry with Some e -> e | None -> "Entry")
                | None -> "Entry"
  in
  { root; declared; place_space; merged;
    space_nodes = Package_layout.space_decls ~root;
    files; wm;
    place_acc = !place_acc; main_files = !main_files; entry_name }

(* ---- the whole-program diagnostic pass ---- *)

let drop_diags (l : loaded) : Error_codes.t list =
  List.map
    (fun (e : Space_liveness.drop_error) ->
       let dl = e.Space_liveness.de_drop in
       (* Message text is canonical here and matches the driver byte-for-byte,
          including the drop-site location inline: to_cli prints only the message,
          not the range, so the site must live in the text to reach the CLI. *)
       match e.Space_liveness.de_fault with
       | Space_liveness.Unknown_space ->
           Error_codes.make ~range:dl Error_codes.Drop_unknown_space
             (Printf.sprintf
                "unknown Space %s at %d:%d (not a declared Space in any world)"
                e.Space_liveness.de_space
                dl.Surface_ast.start_line dl.Surface_ast.start_col)
       | Space_liveness.Still_live arc ->
           Error_codes.make ~range:dl Error_codes.Drop_still_live
             (Printf.sprintf
                "cannot drop Space %s at %d:%d: an arc toward it is still \
                 reachable downstream (at %d:%d)"
                e.Space_liveness.de_space
                dl.Surface_ast.start_line dl.Surface_ast.start_col
                arc.Surface_ast.start_line arc.Surface_ast.start_col))
    (Space_liveness.check_drops ~declared:l.declared ~place_space:l.place_space l.merged)

(* One-topos-per-space: count the topos DECLARATIONS per Space over the whole
 * project (a file with two toposes counts two), matching the driver's per-file
 * topos tally exactly. *)
let topos_layout_diags (l : loaded) : Error_codes.t list =
  let count sp =
    List.fold_left
      (fun n f ->
         if f.fi_space = sp then
           n + List.length
                 (List.filter (function S.TopTopos _ -> true | _ -> false) f.fi_prog)
         else n)
      0 l.files
  in
  (* Over the FILESYSTEM spaces (the directories on disk), exactly as the driver:
     an on-disk space with the wrong topos count is flagged whether or not the
     toml lists it. *)
  let fs_spaces =
    List.filter_map (function S.TopSpace sd -> Some sd.S.sd_name | _ -> None)
      l.space_nodes in
  Manifest.check_one_topos_per_space ~topos_count_of_space:count fs_spaces
  |> List.map (Error_codes.make Error_codes.Topos_layout)

(* File-layout rules (basename = place name, one place per file, a topos must
 * live in Topos.yon, ...). The driver renders these under the SAME prefix and
 * code as the topos-per-space rule (E4001, "TOPOS LAYOUT ERROR"), so check_all
 * matches it -- the differential gate pins that they agree. *)
let file_layout_diags (l : loaded) : Error_codes.t list =
  let is_prelude_path p =
    let sub = "prelude/" in
    let ls = String.length sub and lp = String.length p in
    let rec go i = i + ls <= lp && (String.sub p i ls = sub || go (i + 1)) in
    go 0 in
  List.concat_map
    (fun f ->
       if f.fi_space = "" then []   (* the layout rules apply to Space files *)
       else if is_prelude_path f.fi_path then []
         (* the prelude ships WITH the compiler under the package convention
            (num/num.yon is its topos file, the mod.rs lesson): the user
            layout rules do not judge it — the driver is silent there too. *)
       else
         let basename = Filename.remove_extension (Filename.basename f.fi_path) in
         let place_names =
           List.filter_map (function S.TopPlace pd -> Some pd.S.pd_name | _ -> None) f.fi_prog in
         let has_topos = List.exists (function S.TopTopos _ -> true | _ -> false) f.fi_prog in
         Manifest.check_file_layout ~basename ~place_names ~has_topos
         |> List.map (Error_codes.make Error_codes.Topos_layout))
    l.files

(* Wire boundary: an import may only reach a Space in the sender's own world.
 * Mirrors the driver exactly: the GLOBAL orphan-space check (a Space in no world)
 * over the whole program, plus the PER-FILE target checks (a wire reaching a
 * Space in another world). The global check reads TopSpace nodes, which live only
 * in the filesystem-derived space decls (never in a .yon file), so it runs on
 * `space_nodes` -- the same nodes the driver prepends before check_program; running
 * it on `merged` would silently never fire (case D would be blind). *)
let boundary_diags (l : loaded) : Error_codes.t list =
  match l.wm with
  | None -> []
  | Some wm ->
      let mk (loc, msg) =
        let full =
          if loc.S.start_line > 0 then
            Printf.sprintf "%d:%d: %s" loc.S.start_line loc.S.start_col msg
          else msg in
        Error_codes.make ~range:loc Error_codes.Wire_boundary full in
      let global = Manifest.check_program wm l.space_nodes in
      let per_file =
        List.concat_map
          (fun f ->
             let sender_world = Manifest.world_of_space wm f.fi_space in
             Manifest.check_targets wm ~sender_world (Manifest.import_targets f.fi_prog))
          l.files in
      List.map mk (global @ per_file)

(* Entrypoint: the place `Entry` (or [package] entry) declared once, in the root,
 * in the file that defines main. Mirrors the driver's inline rule. *)
let entrypoint_diags (l : loaded) : Error_codes.t list =
  match l.wm with
  | None -> []
  | Some _ ->
      let en = l.entry_name in
      let mk msg = [ Error_codes.make Error_codes.Entrypoint msg ] in
      (match List.filter (fun (n, _, _) -> n = en) l.place_acc with
       | [] ->
           mk (Printf.sprintf
                 "the project declares no entrypoint: add `place %s` in the project \
                  root, in the file that defines main" en)
       | [ (_, file, sp) ] ->
           if sp <> "" then
             mk (Printf.sprintf
                   "the entrypoint place `%s` must live in the project root, not in \
                    space `%s`" en sp)
           else if not (List.mem file l.main_files) then
             mk (Printf.sprintf
                   "the entrypoint place `%s` must contain main: its file defines no \
                    `fun main`" en)
           else []
       | entries ->
           mk (Printf.sprintf
                 "the entrypoint place `%s` must be unique; it is declared %d times"
                 en (List.length entries)))

(* Every project-context diagnostic, from one place. The Space-semantic classes
 * (drop, boundary) are the crown jewels -- diagnostics no other language server
 * can give, from the communication graph; the layout/entrypoint classes guard the
 * project's structure. *)
(* The arms of a union must be places of ONE Space: the space IS the topos,
   and a coproduct is taken inside one topos — across spaces there is the
   wire (a geometric morphism), not a coproduct. Rule (f) already rejects
   cross-WORLD unions in the tycheck; this is the finer, space-level half,
   checked here because file->space truth lives at the project layer. Arms
   in project-root files count as the root space (""). *)
let union_arm_space_diags (l : loaded) : Error_codes.t list =
  let armless =
    List.filter_map
      (function S.TopPlace pd when pd.S.pd_arms = [] -> Some pd.S.pd_name
              | _ -> None) l.merged in
  List.concat_map
    (function
      | S.TopPlace pd when pd.S.pd_arms <> [] ->
          let arm_spaces =
            List.filter_map (fun (v : S.variant) ->
              if v.S.v_args = [] && List.mem v.S.v_name armless then
                Some (v.S.v_name,
                      match Hashtbl.find_opt l.place_space v.S.v_name with
                      | Some sp -> sp | None -> "")
              else None)
              pd.S.pd_arms in
          (match arm_spaces with
           | [] | [_] -> []
           | (n0, s0) :: rest ->
               (match List.find_opt (fun (_, sp) -> sp <> s0) rest with
                | None -> []
                | Some (n1, s1) ->
                    [ Error_codes.make ~range:pd.S.pd_loc
                        Error_codes.Union_arms_cross_space
                        (Printf.sprintf
                           "place %s: arms %s (space %s) and %s (space %s) live in \
                            different Spaces -- the arms of a union must be \
                            places of the SAME space (the space is the topos; \
                            across spaces there is the wire)"
                           pd.S.pd_name
                           n0 (if s0 = "" then "<root>" else s0)
                           n1 (if s1 = "" then "<root>" else s1)) ]))
      | _ -> []) l.merged

(* A `return` is the value of its body: one that does not stand at the end of
   a body would be a non-local jump, and the language has none. *)
let tail_diags (l : loaded) : Error_codes.t list =
  List.map
    (fun loc ->
       Error_codes.make ~range:loc Error_codes.Return_not_in_tail
         (Printf.sprintf "[%s] " (Tyenv.loc_to_string loc) ^
         "this `return` is not at the end of its body. A function's value is \
          the value of its body, so `return` names it where the body ends. \
          Write the alternatives as one case analysis whose branches each end \
          in a `return` (`when c { return a } otherwise { return b }`, or \
          `return if c then a else b`), or move the `return` after the \
          branch."))
    (Tail_position.check l.merged)

(* The declared laws: a refuted one rejects the program with its
   counterexample, and one that is not certified rejects it too. A naturality
   is proved, never assumed: nothing declares it an axiom. *)
let law_diags (l : loaded) : Error_codes.t list =
  List.filter_map
    (fun (sq : Law_check.square) ->
       let nt = sq.Law_check.sq_nat in
       let what = Printf.sprintf "naturality of %s at %s (via %s)"
           nt.S.nt_name sq.Law_check.sq_morphism sq.Law_check.sq_object in
       match sq.Law_check.sq_verdict with
       | Law_check.Proven _ -> None
       | Law_check.Refuted model ->
           Some (Error_codes.make ~range:nt.S.nt_loc Error_codes.Law_refuted
                   (Printf.sprintf "%s is refuted; counterexample: %s" what model))
       | Law_check.Unknown why ->
           Some (Error_codes.make ~range:nt.S.nt_loc Error_codes.Law_uncertified
                   (Printf.sprintf
                      "%s is not certified (%s). A naturality is proved: give the component \
                       the fun the square needs, or a `proof fun` of the square"
                      what why)))
    (Law_check.check l.merged)

(* The laws of each algebra, on each place that uses it: a refuted one
   rejects the program with its counterexample, one not decided is not
   certified and rejects it too. *)
let algebra_law_diags (l : loaded) : Error_codes.t list =
  let results = Algebra_check.check l.merged in
  (* `is given` makes axioms of the laws the certification does not decide on
     that carrier; the laws it decides stay checked. Declared where it decides
     every law, it makes no axiom at all, and it is refused. *)
  let given_models = List.sort_uniq compare (List.filter_map (fun (r : Algebra_check.law_result) ->
      if r.Algebra_check.lr_given then Some (r.Algebra_check.lr_algebra, r.Algebra_check.lr_place)
      else None) results) in
  let idle_given = List.filter_map (fun (a, on) ->
      let mine = List.filter (fun (r : Algebra_check.law_result) ->
          r.Algebra_check.lr_given && r.Algebra_check.lr_algebra = a
          && r.Algebra_check.lr_place = on) results in
      if List.exists (fun (r : Algebra_check.law_result) ->
          match r.Algebra_check.lr_verdict with Law_check.Unknown _ -> true | _ -> false) mine
      then None
      else
        let r = List.hd mine in
        Some (Error_codes.make ~range:r.Algebra_check.lr_loc Error_codes.Type_check
                (Printf.sprintf "algebra %s on %s is declared `is given`, but the certification decides every one of its laws: remove `is given`" a on)))
      given_models in
  idle_given @ List.filter_map
    (fun (r : Algebra_check.law_result) ->
       let on = r.Algebra_check.lr_place in
       let what = Printf.sprintf "law %s of algebra %s on %s"
           r.Algebra_check.lr_law r.Algebra_check.lr_algebra
           (if String.length on > 12 && String.sub on 0 12 = "the carrier " then on
            else "place " ^ on) in
       match r.Algebra_check.lr_verdict with
       | Law_check.Proven _ -> None
       | Law_check.Unknown _ when r.Algebra_check.lr_given -> None
       | Law_check.Refuted model ->
           Some (Error_codes.make ~range:r.Algebra_check.lr_loc Error_codes.Law_refuted
                   (Printf.sprintf "%s is refuted; counterexample: %s" what model))
       | Law_check.Unknown why ->
           Some (Error_codes.make ~range:r.Algebra_check.lr_loc Error_codes.Law_uncertified
                   (Printf.sprintf "%s is not certified: %s%s" what why
                      (if String.length r.Algebra_check.lr_place > 12
                          && String.sub r.Algebra_check.lr_place 0 12 = "the carrier "
                       then ". If it holds, declare it an axiom on that carrier: `place "
                            ^ r.Algebra_check.lr_algebra ^ " carried by "
                            ^ String.sub r.Algebra_check.lr_place 12 (String.length r.Algebra_check.lr_place - 12)
                            ^ " is given is algebra`"
                       else ""))))
    results

(* A declaration of the package <name> of the prelude, read by the directory its file comes from.
   The units of the prelude are not user files -- they carry no entry, no drop and no space graph,
   so they stay out of `files` -- and a topos of the prelude would have neither objects nor
   generators. The directory is the package there as it is for a Space of a program. *)
(* the directory of the prelude that is the package <name>, if there is one *)
let prelude_package (name : string) : string option =
  match prelude_dir () with
  | None -> None
  | Some root ->
      let d = Filename.concat root name in
      if Sys.file_exists d && Sys.is_directory d then Some d else None

let of_prelude_package (name : string) (l : S.location) : bool =
  match prelude_package name with
  | None -> false
  | Some d ->
      let pfx = Filename.concat d "" in
      let n = String.length pfx in
      String.length l.S.file > n && String.sub l.S.file 0 n = pfx

(* The topos a name stands for: the package with that name, or whose package file declares it, or the
   packages of a world, the prelude's included. *)
let topos_of (l : loaded) (name : string) : Functor_check.topos option =
  let has_topos f = List.exists (function S.TopTopos _ -> true | _ -> false) f.fi_prog in
  let declares f = List.exists (function
      | S.TopTopos td -> not td.S.tp_anonymous && td.S.tp_name = name | _ -> false) f.fi_prog in
  let of_world wm = Hashtbl.fold (fun sp w acc -> if w = name then sp :: acc else acc)
      wm.Manifest.space_world [] in
  let packages =
    if List.exists (fun f -> f.fi_space = name && has_topos f) l.files then [ name ]
    else match List.find_opt declares l.files with
      | Some f -> [ f.fi_space ]
      | None when prelude_package name <> None -> [ name ]
      | None ->
          List.concat_map of_world
            (Option.to_list l.wm @ Option.to_list (snd (prelude_units ()))) in
  if packages = [] then None
  else
    let of_them f = f.fi_space <> "" && List.mem f.fi_space packages in
    let mine = List.concat_map (fun f -> f.fi_prog) (List.filter of_them l.files) in
    (* no user file carries this package: it is one of the prelude's, and the merged program says
       which of its declarations come from that directory *)
    let mine =
      if mine <> [] then mine
      else
        let here (loc : S.location) = List.exists (fun p -> of_prelude_package p loc) packages in
        List.filter (function
            | S.TopPlace pd -> here pd.S.pd_loc
            | S.TopTopos td -> here td.S.tp_loc
            | _ -> false) l.merged in
    let names = List.filter_map (function S.TopPlace pd -> Some pd.S.pd_name | _ -> None) mine in
    Some { Functor_check.tp = name;
           objects = List.filter_map (function
               | S.TopPlace pd when List.mem pd.S.pd_name names
                                    && not (Hashtbl.mem S.algebra_places pd.S.pd_name) -> Some pd
               | _ -> None) l.merged;
           generators = List.concat_map (function
               | S.TopTopos td -> td.S.tp_morphisms | _ -> []) mine }

(* A functor goes between toposes, so it is written in a package file, beside the topos. *)
let functor_home_diags (l : loaded) : Error_codes.t list =
  List.concat_map (fun f ->
    let topos = List.exists (function S.TopTopos _ -> true | _ -> false) f.fi_prog in
    List.filter_map (function
      | S.TopFunctor ft ->
          let loc = ft.S.ft_loc in
          let house = Hashtbl.find_opt S.arrow_written_in (loc.S.file, loc.S.start_line, loc.S.start_col) in
          if topos && house = None then None
          else Some (Error_codes.make ~range:loc Error_codes.Topos_layout
                       (Printf.sprintf
                          "functor %s is written %s: a functor belongs in the package file of one of its ends, beside the topos"
                          ft.S.ft_fun.S.fn_name
                          (match house with
                           | Some h -> "in the place " ^ h
                           | None -> "in a file that declares no topos")))
      | _ -> None) f.fi_prog) l.files

let functor_diags (l : loaded) : Error_codes.t list =
  match functor_home_diags l with
  | [] ->
      List.map (fun (f : Functor_check.fault) ->
          Error_codes.make ~range:f.Functor_check.at f.Functor_check.code f.Functor_check.words)
        (Functor_check.check ~topos_of:(topos_of l) (Algebra_models.read_signatures l.merged))
  | misplaced -> misplaced

(* An operation is an effect: the program reaches a value only if every
   operation it calls is handled by a reduction of its place (in the Kleisli
   category of the effect, main must arrive at a value). A call to an
   operation nothing handles is refused; it never runs into a body that
   returns 0. *)
let unhandled_op_diags (l : loaded) : Error_codes.t list =
  let handled (place : string) (op : string) =
    List.exists (function
      | S.TopReduction rd when rd.S.rd_of = place ->
          List.exists (function
            | S.RcOn (n, _, _, _) -> n = op
            | _ -> false) rd.S.rd_clauses
      | _ -> false) l.merged in
  let ops =
    List.concat_map (function
      | S.TopPlace pd ->
          List.filter_map (function
            (* the operation of an algebra is an arrow of its models, no effect *)
            | S.FoOp o when not (Hashtbl.mem S.algebra_places pd.S.pd_name) ->
                Some (pd.S.pd_name ^ "__" ^ o.S.op_name, (pd.S.pd_name, o.S.op_name))
            | _ -> None) pd.S.pd_members
      | _ -> []) l.merged in
  List.concat_map (function
    | S.TopFun fd ->
        List.filter_map (fun call ->
          match List.assoc_opt call ops with
          | Some (place, op) when not (handled place op) ->
              Some (Error_codes.make ~range:fd.S.fn_loc Error_codes.Effect_unhandled
                (Printf.sprintf
                   "[%s] %s calls the operation %s.%s, but no reduction of %s \
                    handles it: the effect is never discharged. Declare one \
                    (`reduction R of %s { on %s(...) { ... } }`)."
                   (Tyenv.loc_to_string fd.S.fn_loc) fd.S.fn_name place op place
                   place op))
          | _ -> None)
          (Tycheck.collect_calls_in_stmts fd.S.fn_body)
    | _ -> []) l.merged

(* Record the Space of every user file, for the boundary check of the type
   checker (prelude files are left out). *)
let record_file_spaces (l : loaded) : unit =
  let prelude = List.map fst (prelude_sources ()) in
  Hashtbl.reset Surface_ast.user_file_space;
  List.iter (fun f ->
    if not (List.mem f.fi_path prelude) then
      Hashtbl.replace Surface_ast.user_file_space f.fi_path f.fi_space) l.files

let check_all (l : loaded) : Error_codes.t list =
  record_file_spaces l;
  drop_diags l @ boundary_diags l @ union_arm_space_diags l @ topos_layout_diags l
  @ file_layout_diags l @ entrypoint_diags l @ tail_diags l @ law_diags l @ algebra_law_diags l
  @ functor_diags l
  @ unhandled_op_diags l

(* ---- whole-program type check ---- *)

(* Load the SIGNATURES of every module named in a cross-Space import (the import is
 * nominal; the code lives in another process). Resolution mirrors the driver:
 * sibling <module>.yon, else yon_modules/<module>/*.yon, relative to the root. The
 * subscriber's reference to a remote producer then type-checks. *)
let load_remote_signatures (l : loaded) : unit =
  Tycheck.reset_remote_signatures ();
  List.iter
    (function
      | S.TopImportFrom (m, _, _, _) ->
          let candidates =
            let sib = Filename.concat l.root (m ^ ".yon") in
            if Sys.file_exists sib then [ sib ]
            else
              let dir = Filename.concat (Filename.concat l.root "yon_modules") m in
              if Sys.file_exists dir && Sys.is_directory dir then
                Sys.readdir dir |> Array.to_list
                |> List.filter (fun f -> Filename.check_suffix f ".yon")
                |> List.map (Filename.concat dir)
              else []
          in
          List.iter
            (fun fn ->
               try
                 List.iter
                   (function
                     | S.TopFun fd ->
                         let ps = List.map (fun p -> p.S.param_ty) fd.S.fn_params in
                         Tycheck.register_remote_signature
                           (m ^ "::" ^ fd.S.fn_name) fd.S.fn_return;
                         Tycheck.register_remote_params (m ^ "::" ^ fd.S.fn_name) ps
                     | _ -> ())
                   (parse_text ~file:fn (read_file fn))
               with _ -> ())
            candidates
      | _ -> ())
    l.merged

(* Transform the merged program up to (but not including) the type check, exactly
 * as the compiler driver does before Tycheck.check_program: prepend the toml worlds
 * and the filesystem spaces, strip the entrypoint container, fill each topos's
 * filesystem structure, bind every unannotated place to its space's world, and
 * expand views. Type-checking the WHOLE program (not one buffer) is what lets a
 * cross-file reference resolve -- a place/type/function defined in a sibling file is
 * present here. The codegen-only rewrites (lower_cross_space, mangle) are omitted:
 * they do not change what type-checks in a package (no `::` names, symbols still
 * local), and skipping them keeps type-error messages in surface names. *)
let prepare_for_typecheck (l : loaded) : S.program =
  Surface_ast.user_manifest_present := (l.wm <> None);
  match l.wm with
  | None ->
      (* bare root: NO user project machinery (no container strip, no user
         space nodes) — but the PRELUDE package's worlds still ride in, so
         its places get their world from their space, never from a grant. *)
      (match snd (prelude_units ()) with
       | None -> l.merged
       | Some pwm ->
           Hashtbl.iter (fun _ w ->
             Hashtbl.replace Surface_ast.prelude_world_names w ())
             pwm.Manifest.space_world;
           let prog =
             Manifest.world_decls pwm @ prelude_space_nodes () @ l.merged in
           let world_of_place n =
             match Hashtbl.find_opt l.place_space n with
             | Some sp -> Manifest.world_of_space pwm sp
             | None -> None in
           Manifest.assign_place_worlds
             ~world_of_space:(Manifest.world_of_space pwm) world_of_place prog)
  | Some wm ->
      load_remote_signatures l;
      (* the prelude worlds merge into the user manifest; the USER wins *)
      (match snd (prelude_units ()) with
       | Some pwm ->
           Hashtbl.iter (fun _ w ->
             Hashtbl.replace Surface_ast.prelude_world_names w ())
             pwm.Manifest.space_world;
           Manifest.merge_into wm pwm
       | None -> ());
      let prog =
        Manifest.world_decls wm @ prelude_space_nodes ()
        @ l.space_nodes @ l.merged in
      let prog = Manifest.remove_entrypoint_container ~entry_name:l.entry_name prog in
      (* topos name -> space, and space -> its place decls, from the per-file facts *)
      let ts_tbl : (string, string) Hashtbl.t = Hashtbl.create 16 in
      let ps_tbl : (string, S.place_decl list) Hashtbl.t = Hashtbl.create 16 in
      List.iter
        (fun f ->
           if f.fi_space <> "" then
             List.iter
               (function
                 | S.TopTopos td -> Hashtbl.replace ts_tbl td.S.tp_name f.fi_space
                 | S.TopPlace pd ->
                     let prev = match Hashtbl.find_opt ps_tbl f.fi_space with
                       | Some xs -> xs | None -> [] in
                     Hashtbl.replace ps_tbl f.fi_space (prev @ [pd])
                 | _ -> ())
               f.fi_prog)
        l.files;
      let prog =
        Manifest.assign_topos_structure
          ~space_of_topos:(fun tn -> Hashtbl.find_opt ts_tbl tn)
          ~places_of_space:(fun sp -> match Hashtbl.find_opt ps_tbl sp with
                                      | Some xs -> xs | None -> [])
          ~world_of_space:(Manifest.world_of_space wm)
          prog in
      let world_of_place n =
        match Hashtbl.find_opt l.place_space n with
        | Some sp -> Manifest.world_of_space wm sp
        | None -> None in
      let prog =
        Manifest.assign_place_worlds
          ~world_of_space:(Manifest.world_of_space wm) world_of_place prog in
      Method_sugar.qualify_homes prog

(* Whole-program type errors as canonical diagnostics. Each carries the file its
 * location was stamped with, so a caller (the LSP) can attribute it to the file
 * that owns it. *)
let typecheck_diags (l : loaded) : Error_codes.t list =
  record_file_spaces l;
  let cr = Tycheck.check_program (prepare_for_typecheck l) in
  List.map
    (fun (e : Tycheck.type_error) ->
       Error_codes.make ~range:e.Tycheck.err_loc e.Tycheck.err_code
         e.Tycheck.err_msg)
    cr.Tycheck.cr_errors

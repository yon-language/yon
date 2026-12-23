// A site whose topology is not declared: refused by the verifier of the operation, before the pass.
module {
  topos.world @C {
    topos.place @P in @C attributes {with_effects} {
      topos.field @x : f64
    }
  }
  "topos.from_site"() ({
  ^bb0:
  }) {base_category = @C, sym_name = "Sh", topology = @J} : () -> ()
}

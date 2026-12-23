// hm-inference REJECT: the abstraction declares `tau` and its body never names it.
module {
  func.func @f() {
    %p = topos.pabs ["tau"] {
      %b = topos.heyt true : !topos.proposition
    } : f64
    return
  }
}

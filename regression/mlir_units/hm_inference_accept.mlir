// hm-inference ACCEPT: the body names the parameter it abstracts over.
module {
  func.func @f() {
    %p = topos.pabs ["tau"] {
      %b = topos.heyt true {of = "tau"} : !topos.proposition
    } : f64
    return
  }
}

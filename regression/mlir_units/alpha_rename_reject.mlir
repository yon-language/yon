// Two declarations with one name at the scope of the module: refused by the symbol table, before
// the pass.
module {
  func.func @f() { return }
  func.func @f() { return }
}

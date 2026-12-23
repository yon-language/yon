---
id: capabilities
title: "20. Capabilities"
sidebar_position: 20
---

# Capabilities

A **capability** is a token of authority: a program holds it or does not. The
model is the capability-security one, where **authority travels explicitly** and
is never ambient. Yon has the registry of the tokens, and nothing in the language
enforces them yet: no clause of a move names a capability, because a capability
that is not enforced is not written.

## What the reader can verify

The registry is real and observable. `Cap.check(h)` returns `0` before the
token is granted and `1` after:

<!-- yon-gate: exit 1 -->
```yon
fun main(): Number {
  before := Cap.check(169281588)   // 0, not yet granted
  _g := Cap.grant(169281588)
  after := Cap.check(169281588)    // 1, now present
  return before * 10 + after              // 1
}
```

Compile it with `yonc <dir> -o out && ./out; echo $?`: it returns `1`.
`Cap.grant`, `Cap.check`, and `Cap.revoke` each take the hash of a token and
return a number; the number `169281588` is the FNV-1a hash of `MoneyTransfer`.
The registry holds up to 256 distinct tokens.

## Status

A program that wants a capability to count reads it itself, with `Cap.check`.
The rule that would make it count for everyone (who calls an arrow that needs a
capability must hold it) is not in the checker (chapter 91).

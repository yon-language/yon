---
id: arrows
title: "7. Arrows"
sidebar_position: 7
---

import ProjectStructure from '@site/src/components/ProjectStructure';
import GeomorphAdjunction from '@site/src/components/GeomorphAdjunction';

# Arrows

A restaurant runs on things that happen at different levels. The price of a dish
is just a number. Reading an order's running total is an observation: you look,
you do not change it. Sending an order to the kitchen carries it across a
boundary, from the dining room to the line. Tallying the courses at the end
interprets a sequence of actions into one figure. These are not the same kind of
act, and in Yon they are not the same kind of arrow.

Everything that *maps* in Yon is an arrow with a categorical kind, and the kind
says which level it lives at. Arrows are first class: they bind, compose, and
apply, under a discipline the compiler enforces. You pick the lowest rung that
does the job, and the type checker holds you to it.

| Kind | Lives between | What it does | In the restaurant |
|---|---|---|---|
| `fun` | values | a plain morphism of values | compute a service charge |
| `fun` of a place | a place → values | observe a place, read-only | read an order's total |
| `move … from P to Q` | place → place | carry content across places (and Spaces) | send an order to the kitchen |
| `reduction … of P` | a place's operations → a value | interpret operations (a handler) | tally the courses |
| `geomorph … from P to Q` | site → site | an adjoint pair between two sites | link the dining room and the kitchen |
| `functor … from W to V` | world → world | translate a whole context | convert one bank's world into another's |
| `nat transform … from F to G` | functor → functor | relate two translations | the gap between two exchange rates |

## The restaurant on disk

A world is not a block you write inside a file. It is a declaration in
`yon.toml`, and the rest of the structure is the project's layout: a **space** is
a directory, a **place** is a file, and each arrow is a file that names a
morphism. Our restaurant has two spaces, the `sala` (the dining room) and the
`cucina` (the kitchen line). Here it is, exactly as it compiles.

<ProjectStructure />

The world, declared once, in `yon.toml`:

```toml
[world.Restaurant]
objects = ["Guest"]
spaces  = ["sala", "cucina"]
```

An order is a file, `sala/Order.yon`. Its fields are what a section stores; its
`operation`s are the things a guest can do to it, which is why it is declared
operations declared inline on the place:

<!-- yon-gate: fragment -->
```yon
place Order {
  table Number
  total Number
  operation add_item(price: Number): Number
}
```

Nothing here says which world `Order` belongs to. It does not need to: it lives
in `sala/`, and `sala` is a space of the `Restaurant` world by the `yon.toml`
above. The layout carries the binding, and the compiler reads it back. Every
code block from here on is a file of this one project, and the project compiles.

## `fun`: a plain computation

The humblest arrow claims nothing about places. A service charge is a morphism of
numbers, and that is all it is:

<!-- yon-gate: fragment
place Order {
  table Number
  total Number
}
place Ticket {
  total Number
}
-->
```yon
fun service(n: Number): Number { return n + n / 10 }
```

A `fun` is welcome everywhere precisely because it knows only what it is handed:
it cannot cross a boundary, cannot interpret an operation. It just computes. That
modesty is what lets the arrows above it *hire* it for one job, as a place and a
move are about to.

## A `fun` of a place: observe it, never change it

To read an order without touching it, you give the order a `fun` of its own, in
`sala/Order.yon`. It reads the fields it is handed, and may hire another `fun`:

<!-- yon-gate: fragment -->
```yon
place Order {
  table Number
  total Number
  fun service(n: Number): Number { return n + n / 10 }
  fun charged(o: Order): Number { return service(o.total) }
}
```

A `fun` of a place is an observation out of it, and it is read-only *by
construction*: a section is immutable, so there is no way to write a field of
one. It goes from the order to a number, and has nowhere to put a new value back.
The waiter reads the bill. The waiter does not rewrite it.

## `move`: the only way content crosses

When an order leaves the dining room for the kitchen, its content crosses a
boundary, from the `sala` space to the `cucina` space. That crossing is a
**move**, and it is the *only* way content travels between places.
`sala/ToKitchen.yon`:

<!-- yon-gate: fragment
place Order {
  table Number
  total Number
}
place Ticket {
  total Number
}
-->
```yon
fun identity(x: Number): Number { return x }
move ToKitchen from Order to Ticket {
  total to total by identity
}
```

A move's body is a list of clauses, all of one form, `field to field by f`: the
field of the target is `f` of the field of the source, and `identity` carries it
as it is. The `Ticket` place is the
kitchen's copy, and it lives in the other space, `cucina/Ticket.yon`:

<!-- yon-gate: fragment -->
```yon
place Ticket {
  total Number
}
```

A move is applied like a fun: `ToKitchen(order)`. A move can touch only the fields its clauses
name.

## `reduction`: what the operations mean

An order is not only fields; it is a sequence of `operation`s, each `add_item`. To
say what those operations *mean*, you write a **reduction**, an eliminator that
folds the place's operations into a value. `sala/Tally.yon`:

<!-- yon-gate: fragment
place Order {
  table Number
  total Number
  operation add_item(price: Number): Number
}
place Ticket {
  total Number
}
-->
```yon
reduction Tally of Order {
  on add_item(price: Number) { return price }
}
```

A reduction does not touch sections at all. It gives meaning to operations, which
is why it is an eliminator, one that consumes the order's operations rather than
being applied to a section. It is the algebra of the order: every
`add_item` is interpreted, and the interpretations fold into the tally.

Three arrows, three levels, and each one *cannot* do what the next one does. That
is the point. The `fun` cannot write what it reads; the move cannot look outside
its clauses; the reduction never sees a section. The kind is the contract, and
the compiler is the maître d'.

## Arrows are closed

An arrow travels. You bind it, `compose` it, and apply it elsewhere, possibly on
the far side of a Space boundary, in another process with its own memory. So an
arrow carries every value it needs with it. It may mention a local of the scope
it was written in, and that local is captured **by value**: the arrow takes the
number, not the place where the number lives.

<!-- yon-gate: fragment
place Order {
  qty Number
}
place Ticket {
  total Number
}
-->
```yon
base := 7
m := fun(s: Order) => Ticket ⟨ total base + s.qty ⟩
```

What an arrow cannot carry is a **cell**: a local declared `mut`. A cell lives as long as the block that declares it, at
most until its call returns, so an arrow that mentions one holds a place, not a value. It
can be applied inside that call, or passed down to a callee, but it cannot leave:
returning it, storing it in a cell, or sending it to another Space is a
compile-time error, which says the value "would outlive the call". The fix is to
read the cell into a plain `:=` binding first and capture that.

The reason is structural, and the restaurant makes it concrete. An instruction
carried out in the kitchen cannot say "the slate on the floor where I keep the
running count." It has to carry the number written on it, because by the time
it runs, the dining room is out of reach. The same holds for a `fun` value, the
lambda you hand to `fold`: it captures its enclosing locals freely, at any
depth, and while it stays in the room it may even hold a cell. The rule is not
about the kind of arrow but about what crosses: only what is *mobile* leaves.

## `geomorph`: an adjoint pair between two sites

A move sends one order across, one way. But the `sala` and the `cucina` are not
just two places with a courier between them; they are two *views of the same
service*, and what an order is on one side has a counterpart on the other. That
correspondence is a **geomorph**, a geometric morphism between the two sites. It
is not one arrow but a pair, `pull` and `push`, that carry each side to the
other. `cucina/Line.yon`:

<!-- yon-gate: fragment
place Order {
  table Number
  total Number
}
place Ticket {
  total Number
}
-->
```yon
geomorph Line from Order to Ticket {
  pull(t: Ticket): Order { o := t  return o }
  push(o: Order): Ticket { t := o  return t }
}
```

<GeomorphAdjunction />

`push` sends an order to its ticket; `pull` brings a ticket back to its order.
In a geometric morphism the inverse image (`pull`) is left adjoint to the direct
image (`push`), and that they preserve limits is something to prove, not a clause to write.
The geomorph declares that pair; the compiler does not yet check that the two
components are adjoint. Where a move is a courier, a geomorph is a translation
between two whole contexts.

## One level up: between worlds

The last two rungs relate whole **worlds**, and a restaurant has only one. They
are natural where there are two worlds to compare, so step next door, to a bank
that keeps its books in two currencies. Its `yon.toml` declares two worlds:

```toml
[world.EurBank]
objects = ["Money"]
spaces  = ["eur"]

[world.UsdBank]
objects = ["Dollar"]
spaces  = ["usd"]
```

A **functor** translates one world into the other, objects and operations
together. Converting the euro books into dollar books at a rate is exactly that,
a structure-preserving map of the entire accounting context. It is written beside
the topos, in `eur/Topos.yon`, with one clause for each object of `eur`:

<!-- yon-gate: fragment
// yon.toml
[package]
name = "bank"

[world.EurBank]
objects = ["Money"]
spaces  = ["eur"]

[world.UsdBank]
objects = ["Dollar"]
spaces  = ["usd"]

[runtime]
backend = "memory"
// eur/Money.yon
place Money { cents Int64 }
// usd/Dollar.yon
place Dollar { cents Int64
  fun later(d: Dollar): Dollar { return Dollar ⟨ cents d.cents * 2 ⟩ }
}
// usd/Topos.yon
topos where {
}
-->
```yon
// eur/Topos.yon
topos where {
}
functor Spot(m: Money): Dollar from eur to usd { return Dollar ⟨ cents m.cents * 110 ⟩ }
```

Its head is the head of a `fun`, followed by the two toposes it goes between, each
named by its package. For every `morphism` of `eur` the compiler looks for the one
with the same name in `usd` and certifies that converting and then adding gives
what adding and then converting gives. Where the names differ, a law of the
functor says which morphism answers: `law sum ∀a : Money ∀b : Money, Spot(add(a, b)) = join(Spot(a), Spot(b))`.

A **nat transform** relates two functors, one component per object of the source
world. Two rates give two functors, the spot rate and the forward rate, and the
adjustment from one to the other is a natural transformation, the same shift
applied coherently to every account:

<!-- yon-gate: fragment
// yon.toml
[package]
name = "bank"

[world.EurBank]
objects = ["Money"]
spaces  = ["eur"]

[world.UsdBank]
objects = ["Dollar"]
spaces  = ["usd"]

[runtime]
backend = "memory"
// eur/Money.yon
place Money { cents Int64 }
// usd/Dollar.yon
place Dollar { cents Int64
  fun later(d: Dollar): Dollar { return Dollar ⟨ cents d.cents * 2 ⟩ }
}
// usd/Topos.yon
topos where {
}
-->
```yon
// eur/Topos.yon
topos where {
}
functor Spot(m: Money): Dollar from eur to usd { return Dollar ⟨ cents m.cents * 110 ⟩ }
functor Fwd(m: Money): Dollar from eur to usd { return Dollar ⟨ cents m.cents * 220 ⟩ }
nat transform Adjust from Spot to Fwd { for each Money by later }
```

`Adjust` is not a number; it is the *family* of adjustments, one per object,
that turns the spot translation into the forward one, coherently across the whole
world. That is what "natural" means: not case by case, but the same move at every
object, and the checker holds the naturality square.

These higher arrows obey the same kind discipline as the lower ones: composing
two things of the wrong kind is rejected, because the levels would not line up.
You will not reach for a functor to send one order to the kitchen; a move does
that. You reach for it when you want to translate an *entire* world onto another
and have the compiler check that the translation respects the structure. Pick the
lowest rung that does the job. The whole chapter, in one line, is that the rung is
part of the type, and the type checker will not let you pretend otherwise.

Where content actually crosses between Spaces, and what a `move` looks like when its
target lives in another process, is [chapter 17](/book/how-spaces-talk).

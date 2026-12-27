---
title: "Classes"
slug: "classes"
order: 7
layout: default

---


A class is defined with `Class`, a constructor block, and field
assignments with the `/name` path syntax:

```grappa
Pair = Class (left, right): /left = left, /right = right.
Pair sum = (): /left + /right.
pair = Pair(7, 8)
pair sum
```

`Pair sum` defines a method on the class; `pair sum` sends it. Fields set
with `/left = left` in the constructor are readable with the path form
only: `pair /left` is `7`. The `at` and call forms read collections and
strings, not instances — `pair at "left"` is `nil`. Inheritance names the
parent before `Class`:

```grappa
Derived = Pair Class
Derived(7, 8) sum
```

Methods live on the class chain; `is` walks it, so a `Derived` instance
answers `is Pair` and `is Object`, and a class answers `is(Class)` and
`is(VTable)`.

Methods can also be installed on a *kind's* class — the metaclass — to
extend builtins:

<!-- book: many -->
```grappa
String details = (): (surname="Potion").
"Name" details("surname")
```

is `Potion`. The `meta` form installs with explicit metaclass intent:

<!-- book: many -->
```grappa
Color = Class
Color meta length = (): 7.
Color length
```

is `7`. User-defined classes opt into relational methods with
`extend relalg` ([§10](relational-algebra.html)); mixins like `systemCLI`
attach whole interfaces ([§15](running-commands.html)).


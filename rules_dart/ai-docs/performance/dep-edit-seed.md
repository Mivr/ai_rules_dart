# A kept module that recompiles from a seed when a dependency outline changes

Status: a measurement only. `--dep-edit-probe` (off by default) compiles the
seed in a throwaway front-end state beside the normal compile, compares the
kernels, and changes no output. Nothing here reaches the worker's default path.

## The problem

A kept module (`KEEP_MODULE_MIN_SOURCES`, the `DartKernelBig` pool) recompiles
a body edit in about 4.7 s (core_big, 20,000 sources). When a dependency's
outline changes, the module key changes, the kept state is dropped, and the
module starts over (about 26 to 28 s). `models_api` is still about 55 s
because `core_big` compiles fresh.

## Design D

The key splits in two: `ownKey` (arguments, sources, platform, packages: what
the module is) and the dependency outline digests. When only the second part
changed:

1. Load the module's previous kernels (the bytes of the last request's groups)
   as seed modules, beside the new dependency outlines, in a state of its own.
2. Decide which own libraries a changed dependency can affect (the affected
   set A, below), and invalidate them. The front end compiles A and everything
   that imports A (the importer closure) from source.
3. Write each strongly connected group of own libraries: a group the seed held
   is copied verbatim from the previous bytes (a kernel read and written again
   is not byte-identical); the rest is serialized.
4. Closure over 50% of the module's libraries: start over, logged
   (`seedclosure`, `seedskip`).

### The affected set (rule `used`)

An own library is in A when any of these holds:

* one of its sources changed in the same request;
* its kernel refers to a top-level declaration of a dependency whose printed
  form (with constant values) changed or went away;
* it has an identifier that is the name of a declaration that changed, went
  away or was **added**, or a name a dependency library exports that was added
  or removed. The added names are the negative lookup: a new top-level `print`
  shadows `dart:core`'s, a new extension `on int` wins over one `on num`, a name
  a barrel's `show` or `hide` now lets through. Such a library refers to
  nothing that changed;
* it exports a dependency library whose exported names changed (its own
  `additionalExports` change with them).

A folded constant (`const c = depK + 1`) keeps no reference to `depK`, so only
the identifier test finds it.

## The randomized series

`module_compiler_test.dart`, "a seeded compile writes the kernels of a compile
that starts over, over a randomized series of edits". A 25-library module over a
dependency; each step applies one or two of 13 edits, compiles from scratch and
in the worker, and compares every kernel group the seed wrote with the fresh
ones. On a difference it keeps the seed and the sequence and cuts the sequence
to a minimal reproducer. `RDF_SERIES_SEED`, `RDF_SERIES_STEPS`,
`RDF_SERIES_RULE` (`direct`, `used-no-negative`, `used`), `RDF_SERIES_SEQ` (an
explicit sequence, `a+b,c`).

Edits: add or drop an unused function; add a `print` that shadows `dart:core`'s
(reached through an own barrel with `export ... show print`, and directly);
add an extension `on int` beside an own one `on num`; change the inferred type
an own library takes (and the library that imports it); change a const another
library folds; add an enum value; change a base class getter's type;
add a name an own barrel hides; edit an own body; add or remove an own library
or part, flip a `-D` that flips a conditional import (these change `ownKey`:
no seed, compiled as before).

Results, 30 seeds of 20 steps each (reproduce with `RDF_SERIES_RULE`):

| rule | seeds passing | seeded steps | differences | minimal reproducers |
| --- | --- | --- | --- | --- |
| `used` | 30 of 30 | 364 | 0 | none |
| `used-no-negative` (no added names) | 0 of 30 | 300 | 64 | one `shadowPrint` or one `extInt` |
| `direct` (importers of a changed library) | 5 of 15 | 54 | 15 | one `constBump` |

`direct` does not find the shadowing: it invalidates every importer of the
changed barrel, which is over half of the module, so the closure threshold
starts over before the shadow edits are compared (118 of 300 steps skipped).
What it misses is a folded constant that reaches an own library through an own
barrel (`u_hide.dart`), because the library names nothing that changed.

## What helps the other 50 recompiles of `models_api`

L3 measured v2 `models_api` at 50 recompiles, 64.8 s: 56 importer modules
legitimately rerun, most of them small feature modules in the small pool,
where nothing is kept. Design D helps `core_big`, not those. What would:

* **Do not rerun them.** The name shards and library digests (P9) already skip
  a dependant whose used names did not change. The 50 rerun because each uses a
  name that did change; the rule above is finer than a shard (a name, a
  declaration), but a dependant is still the unit. Tightening the unused-input
  list to the declaration level is a different change with its own soundness
  bar.
* **A cheaper per-module dep-edit path for small modules.** Keep the last
  kernel bytes of small modules (about 0.1 to 1 MB each, not a front-end
  state, which is where the memory goes), plus the outline digest of each
  input; on a dependency-only change run the same seed compile: the shared
  per-target state already holds the dependency outlines, so the cost is the
  affected libraries and their importers, not the module. A module with 10
  libraries and one affected library compiles about a tenth of its sources,
  and still pays the fixed per-request costs (state, outline, digests,
  writes). Expect 1.3 s (64.8 s over 50) to fall to a fraction of that; it
  needs a measurement on gen v3 (#162), not a guess.
* **Keep small modules.** Not worth it: a front-end state per small module is
  the memory cost the pool split avoided.

## Open

* The integrated path behind an off-by-default worker flag, with
  `--verify-dep-edit` (also compiles fresh and fails on any byte difference).
* Carry the per-library `uses` by import URI, reuse verbatim outline pieces and
  per-library digests, and check `unused_inputs` equality (the probe compares
  kernel groups only).
* |A| and the importer closure on gen v3 (#162): the series' modules reach 17%
  closure on average (A about 2.7 of 25 libraries); the generated 61k tier is
  acyclic and a `models_api` edit affects 1 of 20,000 `core_big` libraries,
  the best case.

# A kept module that recompiles from a seed when a dependency outline changes

Status: integrated behind `--dep-edit-seed`, off by default (a worker flag; the
rules do not pass it). `--verify-dep-edit` also compiles the request from
scratch, in a worker that keeps nothing, and fails the action on any
difference in kernels, outline, library digests, `unused_inputs` or the
excluded list; the failure names the files, the seed (affected libraries,
changed dependency libraries) and the request.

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
4. The request then finishes on that state as on a kept module's: the
   libraries loaded from kernels are the ones the front end reuses, with the
   kernel bytes, library digests and scanned names the last request left,
   carried by import URI. The outline, `unused_inputs` and the digests of what
   was compiled again are written as always.

### Fail closed

Anything the seed cannot decide starts over, and the timing line says why
(`seedskip=<reason>`):

| reason | when |
| --- | --- |
| `own-key` | the module itself changed (sources list, arguments, defines, platform, packages): the seed is not of this module |
| `no-kernels` | the last compile kept no kernel bytes |
| `no-used-sets` | a library was never scanned for the names it looks up (the request has no library digests) |
| `closure: over N%` | the importer closure of the invalidated libraries passes `--dep-edit-closure-percent` (50) of the module |
| `errors` | the seed compile failed or lost a library: the request compiles from scratch and reports as it would without the seed |
| `failed: <type>` | the seed threw: the request starts over |

A library that declares a class that can be mixed in is always compiled again
(its outline keeps offsets, which a kernel read back does not). A module that
leaves a library out is not kept, so never seeded.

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

### Every way a dependency outline change reaches an importer's kernel

The first version of rule `used` keyed on names and on the text of top-level
declarations. Dart semantics flow through class interfaces, so the rule now
has a second level: for every class, mixin, enum and extension type of a
changed dependency library, an **interface** is compared between the old and
the new outline: its *header* (flags, type parameters and their bounds, the
superclass, mixed-in and implemented types, an extension type's
representation) and each *member* (by kind and name: signature, default
values, `static`, `late`, `final`, annotations, as the printer writes them).
Subtypes are followed through the supertype graph of the old and the new
dependency outlines (all of them, not only the changed libraries), so a class
whose supertype's interface changed is itself changed.

`T` is the set of libraries that can see a changed interface: the declaring
libraries and every library that imports or exports one of them, again and
again (a type reaches a library through the signatures of what it imports,
not only through its exports).

| channel | what carries it | what the rule does |
| --- | --- | --- |
| member added, removed or its signature changed | the member's name appears in the importer's source (`x.describe()`), possibly resolved to an extension before the edit | the member's name joins the negative-lookup `names`; every library of `T` that has the identifier is affected (member accesses are read too) |
| supertype, mixin or implements changed (LUB, overrides, `super` calls, `is` and `as`, promotion) | a type that reaches an importer without being named: `[makeLeaf1(), makeLeaf2()]` | header change: every library of `T` is affected (the closure threshold then decides) |
| a class added or removed below a `sealed` class | switch exhaustiveness over the sealed type | counts as a header change of the sealed ancestor |
| type parameter, bound, variance, default type argument | inference of every use of the class | header change |
| default value of an optional parameter | a constant in the member's text | the member's text changes: its name is a member change; the printed constant value is part of the text |
| typedef | the typedef's printed text | top-level declaration text (already done); a library that names it refers to it |
| const value | folded constants keep no reference | top-level text with constant values (done) |
| enum values | enum constants, `values`, switch exhaustiveness | the enum's text and header (done); an added name joins `names` |
| operators, `call`, `noSuchMethod`, `iterator`/`current`/`moveNext`, `toString`, `hashCode`, `==` | implicit use: `a + b`, `f()` of an object, `for (x in a)`, `'$a'`, no identifier in the source | such a member changed: every library of `T` is affected |
| getter and setter pairs | the pair is two members of different kind | each is a member of its own kind, compared and named |
| extension type representation or `implements` | erasure, subtyping | header change |
| `static` against instance, `late`, `final`, `abstract`, `external`, modifier flags | printed with the member / the class | member or header change |
| annotations (`@pragma`, `@deprecated`, ...) | the printer writes them; `@pragma` can change kernel output | a changed annotation is a changed text of that member or class |
| constructor added, removed or changed (`factory`, redirecting, `const`) | `Box.named()`, implicit default constructor | constructors are members: named by their name |
| a class the importer names | kernel reference to the class, its member or its constant instance | `changedDecls` holds the class key whenever its text, its header or a supertype's did |

What the rule cannot decide cheaply fails closed: when `T` is the whole module
the closure threshold starts over, and `--verify-dep-edit` compares the result
with a from-scratch compile.

## The randomized series

`module_compiler_test.dart`, "a seeded compile writes the kernels of a compile
that starts over, over a randomized series of edits". A 25-library module over a
dependency; each step applies one or two of 13 edits, compiles from scratch and
in the worker, and compares the kernels, the outline, the library digests,
`unused_inputs` and the excluded list. The default run (seed 1, 6 steps, rule
`used`) is a CI test of a few seconds; `RDF_SERIES_*` make it the long one. On a difference it keeps the seed and the sequence and cuts the sequence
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

Results of the probe that compared kernel groups only, 30 seeds of 20 steps
each (reproduce with `RDF_SERIES_RULE`):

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

Integrated path (`--dep-edit-seed`, all five outputs compared with a compile
from scratch), rule `used`, 30 seeds of 20 steps: 30 of 30 pass; 364 seeded
steps with all outputs byte-identical, 172 steps that start over because the
module itself changed (`own-key`), 94 that were no dependency edit. With
`used-no-negative` a seed fails on the shadowing edits again (minimal
reproducers `shadowPrint`, `extInt`), and `--verify-dep-edit` turns that into
a failed action (test "--verify-dep-edit fails a seeded compile ...").

After L4's review (two unsound cases: a dependency class gained an instance
member that an own extension call used to resolve to, and a dependency
supertype chain changed so an own list literal inferred another LUB), the
interface level was added (the channel table above) and the series gained
`boxMember`, `lubAdd`, `boundAdd`, `opSig`, `dfltBump` and `typedefBump`.
Rule `used`, 30 seeds of 8 steps: 30 of 30 pass; 158 seeded steps, all
outputs byte-identical to a compile from scratch (the other 112 started over
for `own-key` or were no dependency edit). The two L4 sequences
(`boxMember`, `lubAdd`, and both in one step) pass too: `boxMember` is
decided as 6 libraries affected, `lubAdd` as a header change that affects every
importer of the declaring library, so the closure threshold decides.

## Measured on the 61k tier (2026-12-06, .244)

`//probe2:probe2` of the generated 61k workspace (`pkgs/core_big`, 18,182
libraries; `pkgs/api_models`; 16 feature modules; the workspace the earlier
#166 rounds used, so 42 `DartKernel` actions on a dependency edit, not the 56
of L3's v2 generator), `-c dbg`, `--jobs=10`, a 16G scope on CPUs 0-45, one
variant at a time on its own output base (shut down and `ps`-checked after
each), `consumer_big_module.bazelrc` imported (one `DartKernelBig` worker,
1,536 MB, 40 KB per source). Medians of 3 rounds; the host load average at the
runs was 5-13 for (a) and 14-17 for (b) and (c) (other lanes were running), so
a difference of 2 s on the body edit is load, not the seed (no seed is
involved in a body edit).

| flow | (a) seed off | (b) `--dep-edit-seed` | (c) seed + `--verify-dep-edit` (not a perf number) |
| --- | --- | --- | --- |
| `core_big` body edit | 9.2 s | 11.3 s (load) | 11.1 s |
| `models_api` (member added to a model) | 46.8 s | 54.9 s; 53.9 s after the cheaper decision | 58.2 s |
| `models_name` (name added to the barrel) | 41.5 s | 31.5 s (31.4 s) | 61.7 s |

Per action (`core_big`): body edit 6.1 s in (a) and about 7.5 s in (b), the
kept path in both; `models_api` 27.7 s in (a), 33-35 s in (b) (the compile that
starts over plus what the seed spent deciding); `models_name` 28.1 s in (a),
16.6 s in (b). The feature modules take about 2.8 s each in every variant
(about 7 s together for the three the profile names `features/`), the link
0.4 s. Worker memory: the largest process peaked at 3.2 GB in (a), 2.6 GB in
(b), 3.0 GB in (c); all workers together 10.5-10.9 GB.

What the seed did, per `core_big` request (3 rounds each):

* `models_name`: seeded, all three. A = 0, closure 0 of 18,182. 14.1-15.1 s
  against 24-26 s for a compile that starts over. The seed loads 18,182 kernels
  in 6.2-8.2 s (the first compute), decides in 3.5-5.5 s (the new outlines, the
  declarations of the changed libraries, a walk of every library's references
  at 0.8 s), and writes 4.6-5.5 s (kernels and digests are carried, the outline
  is serialized again: about 2.7 s above the 1.9 s of a kept body edit; a
  compile that starts over writes in 8.3-8.8 s).
* `models_api`: `seedskip=closure: over 50%`, all three. A = 1 library (the one
  that imports `api_models`), and the closure is 18,182 of 18,182: every other
  library of the generated package imports it, directly or not. The seed gave
  up at once and the module started over; the decision cost 6.5 s before this
  change was made first (before loading the seeds) and 3 s after. The
  generated graph is a hub; gen v3 (#162) has the realistic fan-out.
* `--verify-dep-edit` compiled the three seeded requests from scratch beside
  them and found no difference in kernels, outline, library digests or
  `unused_inputs` at 18,182 libraries (the action succeeded, the request took
  about twice as long and the worker 3.0 GB).

Reference: L5's v1 60.7 s and L3's v2 64.8 s were taken under load 15-43. (a)
here is the baseline of the same tree: 46.8 s.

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

* The 61k measurement of `models_api` with `--dep-edit-seed`, with and
  without `--verify-dep-edit`, against 60.7 s (v1) and 64.8 s (v2): when the
  host is free.
* Reuse verbatim outline pieces (the outline is serialized again from the
  libraries; byte-identical in the series, but a cost at 20,000 libraries).
* |A| and the importer closure on gen v3 (#162): the series' modules reach 17%
  closure on average (A about 2.7 of 25 libraries); the generated 61k tier is
  acyclic and a `models_api` edit affects 1 of 20,000 `core_big` libraries,
  the best case.

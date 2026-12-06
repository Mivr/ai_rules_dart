# GEN-v3: cycles and imports in the 61k generator

The generator's first shape (v1) is a tree: file `m` imports `m ~/ 2` and `(7m + 3) % m`. Every library is its own
SCC, at most two imports per file, depth about `log2(n)`. Real packages are not like that, so every 61k number
measured on v1 is a best case for the costs that depend on cycles (kernel groups and SCC sizes, invalidation spread,
link). `--structure=real` adds the shape below; `--structure=flat` (the default) writes the same bytes as before.

## The figures to reproduce

Source of every figure: `harness/split/dirgraph.py` (PR #160) on ten packages: the Dart SDK 3.13.5 `pkg/` `front_end`,
`kernel`, `analyzer`, `dev_compiler`, `vm`; Flutter 3.38.0 `packages/flutter`, `flutter_tools`; pub.dev sources of
`_fe_analyzer_shared`, `dartdoc`, `drift_dev`. It counts every alternate of a conditional import, joins a part file to its
library, and counts libraries (not files) unless it says so.

| figure                                   | the ten packages                                     | v3 default | v1        |
| ---------------------------------------- | ---------------------------------------------------- | ---------- | --------- |
| biggest SCC, share of libraries          | 5, 12, 12, 39, 42, 43, 45, 66, 66, 71 (median 42)    | 0.42 big   | 0         |
| the same, packages under 150 files       | median 25                                            | 0.25 small | 0         |
| libraries alone in their SCC             | median 40 percent of files                           | about 50   | 100       |
| SCCs of 2 to 4 / 5 to 20 libraries       | medians 4 / 3 percent                                | 4 / 3      | 0         |
| distinct imports and exports per library | mean 2.05 to 9.1, median 3.8; median p90 9           | 3.8, p90 9 | 1.7, p90 2 |
| libraries that export something          | median 3.4 percent                                   | 3.4        | 0         |
| part files                               | median 2.4 percent of the files                      | 2.5        | 9         |
| depth (longest chain of SCCs)            | 5 to 43, median 9.5                                  | 8 layers   | about log2(n) |

## How the generator makes them

All edges beyond v1 are decided per package from the profile seed and a stable hash of the package name
(`lib/src/structure.dart`, `PkgShape.plan`), so a workspace is the same on every run and another for another seed.

- The biggest SCC is exactly the first `k = share * n` libraries: v1 imports point to earlier files only, so each of
  them reaches file 0; one extra import from an earlier library (a back edge) per library makes file 0 reach each of
  them. Nothing outside the prefix is imported by it. Extra random back edges inside it (`--back-edges`) thicken it.
- Small cycles are rings of consecutive libraries after the prefix, with sizes 2 to 4 and 5 to 20.
- Fan-out: more imports of earlier libraries, 70 percent nearby and the rest spread, a hub tail (5 to 14 imports) for the
  p90. A library outside the prefix imports only lower layers (`--layers`), which sets the depth.
- Extra imports are used by a function that takes the imported class (`int u3_1(C1 o) => o.v;`), not a call, so no
  runtime chain grows. About 3.4 percent of the libraries re-export one of their tree imports. A part file every
  `--part-every` (40) libraries.

## Check

`lib/src/library_graph.dart` is a Dart port of `dirgraph.py`'s graph and Tarjan; `test/structure_test.dart` writes a
6,100-file profile and measures it on the files: the biggest SCC of `core_big` and `api_models` is 42 percent (plus or
minus 1) of libraries and of files, small packages 25, with small and medium rings, mean fan-out 3.3 to 4.6, p90 6 to
12, 1.5 to 6 percent exporters, 2.4 percent parts. A golden checksum of the tiny and the 6,100-file v1 profiles proves
v1 did not change. Calibration run on the 6,100-file profile: `core_big` 42.0 percent in one SCC, mean fan-out 4.0,
p90 7, depth 9; `api_models` 42.0 percent, mean 4.8, depth 9; small packages 25 percent, mean 3.8 to 4.2, depth 5 to 6.

## Open

The p90 and the singleton share come out a little low in the biggest packages (hubs are rare there); `--hub-share` and
`--mean-imports` move them. A 61k run was not made (no 61k builds yet).

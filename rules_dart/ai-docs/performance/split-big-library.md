# PERF-61k-G: can the rules split a huge `dart_library` into several modules?

**Status (2026-12-07): built as an opt-in** (`# gazelle:dart_split_limit N`), per section 3: see
`gazelle/dart/split.go` and `split_graph.go`, the README's "Splitting a big package", the golden cases
`dev/testdata/dart_split_*` and `e2e/gazelle/split_pkg`. Not yet measured on the 61k tree; the plan is in the PR.
Below is the design note as it was written, before the build: "nothing is built" is no longer true.

Design note on paper. Measurements are import-graph counts on real packages and on the generated
`core_big` shape (script: `harness/split/dirgraph.py`); times are the worker numbers of PERF-61k and of
`restart-persist.md`, and every time derived from them is marked inferred.

## Answer

- **A split that needs no reading of imports cannot be correct.** Starlark sees `srcs` paths only. A split into
  per-directory targets needs the dependency edges between them, and Bazel needs those edges to form a DAG.
- **On real code, directories do not form a DAG.** In all ten real packages measured (40 to 680 files) the
  directories are in one cyclic group that holds 62 to 100 percent of the files (34 percent for one); only the generated
  `core_big` shape, which imports earlier files only, splits cleanly (400 modules of 50 files). Dart allows cycles
  between files and between directories, and real code uses it.
- **Even the best cut cannot break a cycle.** A cycle of libraries has to be one module. In the same packages 5 to 71
  percent of the libraries (5 to 71 percent of the files) are in one cycle (the library-level SCC); a module cannot be smaller than that.
  So the benefit on real code is bounded by the share of the biggest cycle, not by the file count.
- **The split has to be committed.** Bazel cannot create actions from the output of another action, and a repository
  rule that reads 20,000 files reruns on each edit. The only workable form is a generator that writes the targets into BUILD
  files the user commits, as the Gazelle plugin does today (one target per directory, no cycle handling).
- **Recommendation: first measure the owner's 20k package** with the report in `harness/split` (a minute of CPU). If its
  biggest library cycle is more than about half of the files, drop the idea: the split cannot help `core_big`. If it is
  under about 15 percent, build the Gazelle option of section 3. Do not build a Starlark-only or directory-only split.

## 1. What Starlark can and cannot do (Q1)

A `dart_library` is one Bazel action for one module: the front end compiles every source in one call and writes one kernel
per library SCC. Bazel creates actions at analysis time from declared `srcs` and `deps`.

- **A `glob` split is possible.** A macro can turn `glob(["lib/src/*/**"])` into one target per top-level directory, with
  no reading of file contents.
- **But the `deps` among the pieces are unknown.** The pieces must be wired in dependency order. Wire all to all and
  Bazel reports a cycle; wire none and the compiler's layering check fails on the first import across pieces.
  `dart/private/tools/lib/layering_message.dart` reports this clearly, so a wrong split fails loudly, but it fails.
- **Reading imports at analysis time is not available.** `ctx.read` does not exist for sources of the main repository.
  A repository rule can read files but then reruns on every change of a watched file: 20,000 watches, a refetch per edit,
  worse than the problem.
- **A split computed by an action is not available either.** Bazel has no dynamic actions: the action that scans imports
  cannot decide how many compile actions follow, so each module could not be cached on its own.
- **Splitting one package over several targets is already supported.** `ARCHITECTURE.md`: "a package deliberately split
  across `dart_library` targets" is normal, and `dart_package_metadata` states `package_name` and `language_version`
  once for all of them. The multi-package `members` form goes the other way (it merges a pub cycle of packages into one
  target). Nothing needs to change in the compile for a package in several targets.
- **Part files travel with their library.** A `part` must be in the module of its library, so the generator groups them.

## 2. How often do directories and libraries form cycles? (Q1)

`dirgraph.py` reads the imports, exports and parts of a package, joins each part to its library, and reports:

- the library-level SCCs (the smallest possible modules; a library cycle cannot be split);
- directories at depth 1, 2 and 3 below `lib/src` with their cycles merged, which is the best a directory split can do;
- a cut that fills modules in dependency order up to a size limit ("topological chunks"), which is acyclic by
  construction. The limit is 10 percent of the package, the same ratio as 2,000 files in 20,000.

| package (files)                  | biggest cycle, libraries | biggest cycle, files | biggest directory module after merging cycles (depth 1 / 2) | topological chunks, 10% limit: files a cold body edit recompiles | same, API edit |
| -------------------------------- | ------------------------ | -------------------- | ----------------------------------------------------------- | ---------------------------------------------------------------- | -------------- |
| front_end (304)                  | 66%                      | 70%                  | 98% / 98%                                                   | 52%                                                              | 63%            |
| analyzer, SDK 3.13.5 (447)       | 66%                      | 67%                  | 91% / 89%                                                   | 47%                                                              | 60%            |
| kernel (85)                      | 39%                      | 51%                  | 88% / 88%                                                   | 31%                                                              | 45%            |
| vm (78)                          | 5%                       | 5%                   | 62% / 62%                                                   | 13%                                                              | 22%            |
| dev_compiler (43)                | 12%                      | 12%                  | 77% / 77%                                                   | 21%                                                              | 42%            |
| Flutter `packages/flutter` (681) | 42%                      | 41%                  | 94% / 94%                                                   | 23%                                                              | 27%            |
| flutter_tools (364)              | 45%                      | 46%                  | 99% / 99%                                                   | 26%                                                              | 40%            |
| drift_dev (119)                  | 43%                      | 45%                  | 99% / 73%                                                   | 25%                                                              | 34%            |
| `_fe_analyzer_shared` (140)      | 12%                      | 11%                  | 34% / 34%                                                   | 9%                                                               | 16%            |
| dartdoc (90)                     | 71%                      | 71%                  | 100% / 100%                                                 | 53%                                                              | 71%            |
| generated `core_big` (20,000)    | 0%                       | 0%                   | 0.25% (400 modules of 50) / same                            | 10% at limit 2,000; 5% at 1,000                                  | 13% / 6%       |

- **Directory cycles are the rule.** Every real package has a cyclic directory group, and at depth 1 it holds 62 to 100 percent of the
  files (34 percent in one package). Depth 2 and 3 barely help (drift_dev: 99 to 73 percent). "One module per top-level directory under
  `lib/src`" is therefore wrong on real code: after merging the cycles it is one module.
- **A cycle-aware cut does better, but not by much.** With a 10 percent limit the expected files a cold body edit
  recompiles drop to 9 to 52 percent of the package. The biggest cycle sets the floor (front_end and analyzer: about half).
- **The generated tree is the best case.** It imports earlier files only, so the graph has no cycle at all, and
  any cut works. It says what the split costs mechanically (section 4), not what real code gives.
- **Limits of this data.** The packages are 40 to 680 files, not 20,000. The share of a package that sits in one cycle
  shows no trend with size in these samples (kernel 39 percent, vm 5, front_end 66, analyzer 66, flutter 41); an application's `core`
  package, which the owner calls core_big, may be more layered than framework code. Only a run on that package tells.
  Conditional imports and exports are read with every alternate URI (`if (dart.library.io) 'io.dart'`), so the cycle
  shares are not lower bounds on that account. The scan is textual, so a directive inside a comment or a string that
  starts a line would be counted.
- **Merging cyclic groups needs source reading**, as the question asks: the plugin has to parse directives, and it
  already does (`gazelle/dart/parser.go`, `ParseDartDir`).

## 3. Repository rule, or a generated BUILD step? (Q2)

| option                                          | verdict                                                                               |
| ----------------------------------------------- | ------------------------------------------------------------------------------------- |
| Starlark macro over `glob`                      | cannot know `deps`; fine only for a package the user knows is layered; no check       |
| repository rule reading sources                 | reruns on any edit (each file read is watched): 20,000 watches and a refetch per edit |
| action that scans imports, then compile actions | Bazel has no dynamic actions                                                          |
| Gazelle option, output committed                | works; the same kind of tool as today's plugin; the one choice                        |
| the worker splits inside one action             | no Bazel-level caching per module, so none of the file and byte savings in section 4  |

What the plugin does today: `GenerateRules` writes one `dart_library` per directory that holds Dart files, from
`ParseDartDir` and `collectImports`, resolves the imports to labels, and has no cycle handling. A cycle between
directories gives a Bazel cycle error in analysis. A split option would replace "one target per directory" with
"one target per module":

1. parse every file of the package once (the directives it already reads, plus part and export edges);
2. compute library SCCs; a module is a union of SCCs;
3. fill modules in dependency order up to `# gazelle:dart_split_limit N` (default 2,000), keeping files of a directory
   together when the cut allows it, and sorting by directory inside a level so the result is readable;
4. write one `dart_library` per module with an explicit `srcs` list and the `deps` of the modules it imports, plus one
   `dart_package_metadata` so every module states the package once;
5. be sticky: read the existing targets first (the plugin merges into BUILD files already, `MergeableAttrs`) and leave a
   library in its module unless that breaks the DAG, so adding an import or a file moves few libraries. Every move
   changes two modules' keys and so recompiles them.

Gaps the generator leaves: a stale split fails loudly (the layering check names the missing dep, a changed cycle is a Bazel
cycle error), and CI can run Gazelle in diff mode to catch it before. A change that merges two modules (a new import that
closes a cycle) is a BUILD edit the user commits; it is not silent.

## 4. What it buys (Q3)

**Cost model.** From `restart-persist.md` and L1: a fresh compile runs at about 1,300 libraries a second on an idle host
(15 s for 20,000), the module write at about 12 s for 20,000 (inferred as linear in size), so a module of S files costs
about S/1,300 s to compile and S/1,700 s to write: a 2,000-file module 1.5 s plus 1.2 s (the "1 to 3 s" of the card).
Where cycles make the biggest module p of the package, it is p times the 20,000-file figures.

| body edit after a server restart (`cold_body`, 65 s, 24 s over warm) | extra over warm | cold_body  |
| -------------------------------------------------------------------- | --------------- | ---------- |
| today, one 20,000-file module                                        | 24 s            | 65 s       |
| acyclic split into 2,000-file modules (generated shape)              | about 3 s       | about 44 s |
| biggest cycle is 40 percent (8,000-file module)                      | about 11 s      | about 52 s |
| biggest cycle is 66 percent (13,000-file module)                     | about 17 s      | about 59 s |

All rows after the first are inferred (linear scaling of the 27 s compile and write, 3 s of it still spent warm).
Persisting the worker's state (parked) would give about 43 s at any cycle share; the split gives it only if there are no
big cycles.

**Warm edits.** A kept module recompiles one library in 0.24 to 0.34 s on frontend_server at 20,000 files (`restart-persist.md`)
and 0.3 to 0.7 s in the real worker (the body of #155), so compile does not pay. What does pay at 61k, per L1's `perf/kernel-bundle`, is bytes and files per edit: Bazel deletes the module's
directory before the request and hashes it after, the worker rewrites it, and `kernel_link` reads 15,000 kernels (3 to 15 s
of prepare and hashing, 2 to 21 s of link read, 1 to 5 s of worker, for 18,182 kernels). A split makes those costs
proportional to the module that changed, not to the package: about a tenth for an acyclic 2,000-file cut (inferred),
p for a cut with a biggest cycle of share p. Bundling cuts the number of files by 64 and leaves the bytes.

**API edits.** The compile already reruns a dependant only when the libraries it used changed their digests. After a
split a dependant is a module, so an API edit reruns the changed module and the modules with a direct importer: 6 to 13
percent of `core_big` for the generated shape, 16 to 63 percent on the real packages (table above, "API edit"). A
warm worker would recompile those incrementally, so the table counts files a worker without state compiles.

**What it does not buy.** Analysis and action-cache validation are per action and per declared input (9 s at 61k, no change
expected: a few more targets), and a restart still pays them. A package with one big cycle is not helped.

**Costs.** More targets (10 to 20 for `core_big`: negligible next to the 23,000 configured targets of `cold-edit.md`); a
committed, generated BUILD list that Gazelle must keep in step; moves of libraries between modules on refactors; a
barrel file (`pkg.dart` exporting everything) belongs to the last module and makes all importers depend on all modules
(`decisions.md` already notes barrels limit modular wins).

## 5. Composition with L1's worker work (Q4)

Read from the branches `perf/kernel-bundle` (kernels written in bundles of 64 when a module has 512 or more) and
`perf/bigpkg-edit` (a kept module is priced at 40 KB per source against a 1,536 MB budget). Nothing here was run with them.

| L1 change                | with a split                                                                                                                                                                                                                                                                                                                            |
| ------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| bundling (512 kernels)   | composes: a 2,000-file module has about 1,800 kernels, so it is bundled (about 30 files; the generated shape has 18,182 kernels per 20,000 files); the files of the unchanged modules do not change, and `kernel_link` already caches a file by digest. Bundling removes the file count, the split removes the bytes rewritten per edit |
| the 1,536 MB budget      | helps the split: a 20,000-file module is priced at 800 MB (20,000 x 40 KB), so one big module fits, or a 20,000-file and a 10,000-file one together (1,200 MB); ten 2,000-file modules cost 80 MB each, so the whole package stays kept and a restart recompiles one of them                                                            |
| eviction fix and restart | the split is the Bazel-level form of the same cure: with the eviction fixed the restart cost is one module's fresh compile, and the split makes that module small                                                                                                                                                                       |
| persisting the state     | parked; the split replaces it where the graph is layered, and where it is not (a big cycle) only persistence helps; they do not conflict                                                                                                                                                                                                |

Questions for L1, which the branches do not answer: (1) after bundling, what is left of the 3 to 15 s prepare and 2 to 21
s link read on the 61k app (this is the number the split would shrink)? (2) does a bundle ever span two modules (no, if
bundling is per module output; confirm)? (3) is `--module-kb-per-source` independent of how a package is split, or does
the 40 KB figure change with module size?

## 6. Recommendation

1. **Run the report on the owner's 20k package now** (`python3 -I harness/split/dirgraph.py <dir holding lib/> <package
name>`; it reads files as text only and prints the table of section 2 for that package). The decision hinges on its
   biggest library cycle, as a share of the files (the script prints the share of libraries and of files; use the
   files): over about 50 percent, stop (best case cold_body 65 s to about 59 s); under 15
   percent, go on.
2. **If it goes on, build the Gazelle option** (section 3), with the measure in the plugin as `dart_split=report` so the
   check is repeatable. Targets: one `dart_library` per module, committed; sticky membership; a CI diff check; a test
   with a generated package that has one cycle across three directories.
3. **Do not build** a Starlark-only or per-directory split, a repository rule, or an in-action split.
4. **Compose with L1 as in section 5**, and re-measure `cold_body`, `big_body` and the API flow on `app61k` with
   `dart_split_limit` 2,000, after the bundling and the eviction fix land.

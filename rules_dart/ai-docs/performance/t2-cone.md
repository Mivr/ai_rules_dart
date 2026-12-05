# T2 warm edit: the dependents cone, and the fix

Why a one-line edit of a leaf library costs 5.9 s at 10,000 libraries (T2) although the real compile takes
25-36 ms, what was measured, and which fix to build. Experiments DEV-15a (probes a, b) and DEV-15b (probe S1, API edits,
T1). Bazel 9.3.0, Dart SDK 3.13.5, one Xeon (56 threads, 62 GB), flags `--jobs=12 --local_resources=cpu=12
--local_resources=memory=32000`, no remote cache. Raw logs and patches: see "Reproduce".

**Answer in one paragraph.** A body edit of the leaf rewrites the leaf's `.koutline` tree artifact with the same bytes.
Bazel does not treat the rewritten tree as unchanged, so every dependent that declares it, which with the whole
outline closure declared is every one of the 501 chained dependents (and 9,900 action-cache checks in all), is
re-evaluated: 501 serial checks over about 5,000 declared outline directories each. Publishing the outline through a
cheap copy action (`.koutline.stable`), which the action cache skips when the bytes are equal, cuts the change off at
the first dependent. That is hermetic (the closure stays declared in full), byte-identical, and measured at 2.36 s
against 6.0 s for a body edit at T2. It does nothing for an API edit (5.8 s becomes 6.1 s), whose cost is the same
sweep over the dependents, now because the change is real.

## Measurements

T2 = `bench generate --libraries=10000 --shape=deep --lines=2000000` (500 layers x 20, fan-in 3, 10,020 files), target
`//bin:kernel` (a `dart_binary(compile_mode = "kernel")` over the 20 top libraries; `bench generate` has no flag for
`bin/`, so it is written by hand). Edits at leaf `l0/p0_0/lib/x.dart`: body = a new local after `int f(int x) {`; API = a
public function appended. Every arm has its own output base and server, arm and baseline alternate on one workspace
(order flipped each round), one edit stream. Wall = client wall of `bazel build` (warm server). `load1` is
`/proc/loadavg` at the run; the host is shared, so absolute values carry noise, pairs are compared.

| arm                                      | body edit (steady runs)                      | API edit (steady runs)                                             | clean `//bin:kernel` | what it is                                           |
| ---------------------------------------- | -------------------------------------------- | ------------------------------------------------------------------ | -------------------- | ---------------------------------------------------- |
| baseline                                 | 5.7-7.4 s, median 6.0 (n=9, load 18-44)      | 5.6-7.5 s, median 5.9 (n=14, load 17-30)                           | 1113 s (load 9-28)   | `main`                                               |
| (a) no `.unused_inputs` for dependents   | 13.3-15.7 s (DEV-15a)                        | **1000 s** (one run; 9,901 recompiles)                             | 1018 s               | dependents declare the closure, list nothing unused  |
| (b) closure not declared                 | 2.0-2.3 s, median 2.1 (n=5, load 18-21)      | 2.1-2.5 s, median 2.4 (n=5)                                        | 1751 s               | direct deps only; NOT hermetic, floor only           |
| **S1 stable outline copy**               | **2.1-2.5 s, median 2.36 (n=5, load 30-40)** | 5.9-7.0 s, medians 6.1 (n=7, load 24-30) and 6.7 (n=3, load 16-23) | 1085 s (load 27-23)  | closure declared in full, through `.koutline.stable` |
| (d) `closure_excluded`/digests to direct | no effect, by construction                   |                                                                    |                      | not an input of any compile                          |

Same-run baseline for each row is in `DEV-15b-artifacts/alt_*.log` (every run has its load). The first one or two runs
after a server starts are warm-up outliers (12-21 s) and are left out of the ranges; they are in the logs.

- Body edit: S1 2.36 s against 5.9-6.1 s, in alternation, every pair. (b) 2.1 s is the floor of the approach; S1 is
  0.25 s above it.
- API edit: S1 +0.3 s (second set, n=7) to +0.65 s (first set) over baseline, 5-11%. Unchanged: 9,897 action-cache
  hits and 5 worker compiles in both; S1 adds one `DartOutlineStable` spawn (7 ms) and 501 serial copy-action nodes
  on the chain. (b) reaches 2.4 s, but it is not sound (below).
- Clean build: S1 1085 s against 1113 s although it runs 10,000 more (local, no-sandbox) actions, so no clean-build
  cost is visible at this noise (loads differ, one run each). (b) is slower clean (1751 s here, 1613 s in DEV-15a)
  because the worker finds undeclared files and hashes each of them itself on every request; (a) is 1018 s, no
  gain.
- T1 (2,000 libraries, 100 layers, fan-in 3), alternating, 6 rounds, load 20-22: body 0.77 -> 0.60 s, API 0.80 ->
  0.89 s; clean 87 s -> 80 s.
- Same source, base vs S1: `kernel.dill` and the `koutline` and `kmod` of three modules (leaf, middle, top) have the same sha256.
- Bazel server RSS after identical histories: 2.25 GB base, 2.60 GB S1 (+15%).

### Where the baseline time goes (profile, body edit, same build)

|          | Skyframe evaluation | `Compiling Dart kernel` nodes on the critical path | link   |
| -------- | ------------------- | -------------------------------------------------- | ------ |
| baseline | 4.40 s              | 501 nodes, 2.26 s                                  | 0.90 s |
| S1       | 0.90 s              | 2 nodes, 0.05 s                                    | 0.55 s |

In the baseline the 501 chained dependents are re-evaluated and answer from the action cache (9,900 action-cache
hits, one worker compile). With S1 the build shows 4 action-cache hits and one worker compile, and the rest of
the graph is not re-evaluated. The remaining 2.3 s is the link (0.55 s), `handleDiffs`, the one compile, and Bazel's
command overhead.

### Facts established

- **Skyframe, not the worker or the unused list.** The compile is 25-36 ms. Removing `.unused_inputs` from dependents
  makes the edit 9 s slower, and the API edit a full recompile (probe (a)): the list is what keeps the action-cache
  check small and what keeps an API edit to 5 compiles, so it must stay.
- **The changed value is the rewritten tree, not its content.** The leaf's `.koutline` is byte-identical after a body edit
  (S1's copy action is an action-cache hit, 4 hits in the build), yet without the copy all 501 dependents are
  re-evaluated; with direct-only inputs (b) only the leaf's direct dependents are. This is an inference from the
  A/B, not read from Bazel's source: a re-executed action recreates its output tree (Bazel deletes outputs before
  running), and the new tree does not compare equal to the old one in Skyframe. Header-jar style cutoff works for
  regular files; I did not test a single-file outline. Before filing anything upstream, reproduce with a two-target
  Starlark rule where the producer rewrites identical bytes into a `declare_directory` output.
- **(d) is empty.** `aquery` of one T2 `DartKernel` action: 4,980 inputs = 4,919 `.koutline` + 57 `.klib` files of the
  direct dependencies + sources. No `.vm_excluded.txt`, no `.kmod`: `closure_excluded` is a report no compile reads, and
  `dep_library_digests` is already direct.
- **Outlines are two files** (`index.json`, `outline.dill`, 2.2 KB at a middle library). Merging them into one file
  would not cut the edges.

## Why not the direct-only inputs (probe b)

It takes the cone to 2.1-2.4 s for both edits, but it is unsound and cannot be made hermetic by a variant of itself.
A dependent's compile reads the outlines of libraries it reaches through types in its direct dependencies' signatures
(a supertype, a return type); those files are not declared, so (1) a transitive API change that matters does not
rerun it, and (2) a sandboxed or remote run does not have them. A digest of the closure instead of the files (a
Merkle "seal" per library as an input) is sound for the action key but invalidates every dependent on any
transitive outline change, so an API edit recompiles about 9,900 modules (probe (a) shows what that costs: 1000 s),
because the per-outline pruning of `.unused_inputs` is lost.

## Candidates

| #   | Candidate                                                                                                                             | Hermetic | Body edit   | API edit              | Cost / risk                                                                                     | Verdict            |
| --- | ------------------------------------------------------------------------------------------------------------------------------------- | -------- | ----------- | --------------------- | ----------------------------------------------------------------------------------------------- | ------------------ |
| 1   | `.unused_inputs` for entry modules only                                                                                               | yes      | 15 s        | recompile             | measured (a)                                                                                    | refuted            |
| 2   | direct-only declared inputs                                                                                                           | no       | 2.1 s       | 2.4 s                 | unsound, remote exec breaks, clean +57%                                                         | floor only         |
| 3   | closure digest seal as the declared input                                                                                             | key only | ~2 s        | recompile of the cone | loses per-outline pruning                                                                       | rejected           |
| 4   | **stable outline copy (S1)**                                                                                                          | yes      | 2.36 s      | +0.3-0.65 s           | one extra action and tree per library; RSS +15%                                                 | **build**          |
| 5   | per-package / coarser modules                                                                                                         | yes      | fewer edges | fewer edges           | changes module granularity; T2 has one library per package so cannot be measured on it          | not now            |
| 6   | pack the closure in few big artifacts                                                                                                 | yes      |             |                       | needs the closure copied or linked per library: O(N x closure) files on a clean build           | rejected           |
| 7   | closed (ABI-closure) outlines: a library's outline carries what its signatures expose, so dependents declare direct dependencies only | yes      | 2 s         | about 2.4 s           | worker and outline format change; Go-style export data; the only sound way to cut the API sweep | follow-up research |
| 8   | worker-served copy (the compiler worker publishes the stable copy, no process spawn)                                                  | yes      | as S1       | as S1                 | removes 10,000 spawns; clean showed none to remove                                              | optional           |
| 9   | hardlink instead of copy (`cp -al`)                                                                                                   | yes      | as S1       | as S1                 | matters for multi-MB outlines                                                                   | try in 15c         |
| 10  | upstream Bazel: equal tree contents must cut off                                                                                      |          |             |                       | needs the repro above                                                                           | file after 15c     |

## The pick: S1 (stable outline copy)

A library compile writes its outline to a private directory; a second action copies it to the directory dependents
declare. Dependents' compile actions declare, and pass as `--input-kmod`, the published copies exactly as they do today
the raw outlines.

### What changes (DEV-15c, `dart_kernel.bzl` side)

The prototype (diff in the appendix, 13 changed lines) is the starting point. For 15c:

- `rules_dart/dart/private/dart_kernel.bzl:library_kernel_info` (around line 1934): declare `<name>.koutline` (the
  published copy; keeps the name tests, docs and `library_digests.koutline` use) and `<name>.koutline.raw` (the worker's
  `--output-outline`); register one `ctx.actions.run_shell` action raw -> published (`cp -R "$1"/. "$2"/`, or `cp -al`
  with a fallback to `cp`; `no-sandbox`; `no-remote-exec`, not `no-remote`, so the remote cache still serves it);
  `kernel_module_outputs(koutline = raw)`; `DartKernelInfo(koutline = published, transitive_koutlines = published + closure)`.
  The prototype did it the other way (raw keeps `.koutline`, the copy is `.koutline.stable`), which also works and
  changes fewer lines but renames what every consumer sees.
- `kernel_params.bzl:kernel_module_outputs`: the outline output is now the raw directory (docstring); a new small helper
  for the publish action belongs in `dart_kernel.bzl` next to `declare_library_digests`.
- `library_digests.koutline` and the `--input-library-digests` pairing must name the published directory, because the
  worker pairs a digest root with the `--input-kmod` entry of the same path (prototype: `declare_library_digests(ctx,
name, stable, srcs)`).
- `kernel_library_state.bzl:lib_kernel_facade` and `lib_kernel_closures`: no change (they only forward
  `transitive_koutlines`); check the facade case (no sources) still passes the closure through.
- `dart/providers.bzl`: the `transitive_koutlines` and `koutline` docs.
- The aspect fallback (`_dart_kernel_module_aspect_impl`) shares `library_kernel_info`: the declared outputs must be the
  same for every evaluation, as the existing comment on library digests says. Gate: `e2e/kernel_dep_shape` and
  `e2e/codegen`.
- Tests: `dart/tests/kernel_test.bzl` (`--output-outline` path, the digest-pairing assertion near line 1051, a new
  assertion that a dependent declares the published copy and not the raw one, and that the publish action's only input is
  the raw outline), `closure_facts_test.bzl` if it names outline paths, the corpus golden (new mnemonic), and a
  Starlark test that no dependent action lists a `.koutline.raw`.
- **No change in `module_compiler.dart`.** The worker's request and unused-list writer are untouched: unused-list entries
  are paths of declared inputs, which are the published copies. DEV-15d as written (unused-list writer) has nothing to
  do for this fix; candidate 8 (a worker publish mode) is its only possible content and has no measured reason.

### Expected numbers (T2, same host, alternation, load 20-40)

|               | before        | after S1                   | basis                           |
| ------------- | ------------- | -------------------------- | ------------------------------- |
| body edit     | 5.9-6.0 s     | 2.3-2.4 s                  | measured 2.36 s median, 5 pairs |
| API edit      | 5.8-6.0 s     | 6.1-6.7 s (+5-11%)         | measured, 7 and 5 pairs         |
| clean         | 1113 s        | no visible change (1085 s) | one run each, loads differ      |
| T1 body / API | 0.77 / 0.80 s | 0.60 / 0.89 s              | 6 pairs                         |
| server RSS    | 2.25 GB       | 2.60 GB                    | one pair                        |

The card's target (5.7 -> 2-3 s) is met for the body edit; the API edit is not improved. The 15c acceptance should say
that: body edit <= 3 s at T2, API edit within +15% of baseline, clean within +5%, T1 within noise, `kmod`/`koutline`
byte-identical.

### Risks

1. The unproven part is the Bazel behaviour the fix leans on (an action-cache hit of the copy keeps the published tree
   equal). The body-edit cutoff held in all 5 T2 and all 6 T1 body edits measured, but it is an inference; if a Bazel upgrade changes it the
   symptom is the old 6 s, not wrong output. Add a bench row (T2 body edit) so it shows.
2. API-edit regression of 5-11%: one more serial node per chain element. Mitigations to try in 15c: hardlink copy;
   registering the copy as a worker request.
3. Large outlines: a copy doubles the outline bytes on disk (2 KB at T2, MBs for a Flutter framework outline). Use
   hardlinks where the filesystem allows, with a fallback.
4. The copy is a local, unsandboxed spawn per library: 10,000 on a clean T2 build, not visible in wall time here, but
   count it for remote execution setups (`no-remote-exec` keeps them local; a remote cache serves them).
5. Anything that globs or matches `.koutline` by suffix: `kernel_link.dart` expands tree inputs by exact path and was
   unaffected; check any other consumer (`rules_flutter`) with `grep koutline`.

### What DEV-33 (Flutter mirror) needs

`rules_flutter/flutter/private/flutter_kernel_module.bzl` has the same declared closure and the same sites:

- `_compile_main_kmod` (line ~781): declares `koutline`, passes it to `declare_library_digests` and the module action;
  `shared.koutline` and `shared.library_digests.koutline` in `part` (lines ~827-832) repeat it for the per-flavour fix-up.
- `_compile_target_kernels` (~954, ~973-976): the twin's `koutline` and `transitive_koutlines = depset(direct = [koutline],
transitive = [job.dep_outline_closure])`.
- `_flavour_fixup` (~1425-1455) declares a `koutline` per flavour, and `flavour_module_kernels` (~1488-1503) builds
  `transitive_koutlines = depset(direct = [plain.koutline], ...)`: the fix-up copies the plain module, so it should publish
  once per flavour module or reuse the plain module's published copy; decide with the byte-identity tests on
  hosted macOS (flavours).
- `_header_only_module_info` (~713) forwards the closure: no change.
- `_add_fixup_args`/`_fixup_dep_args` take `--fixup-of <kmod> <outline> ...`: the outline there is the one the worker
  writes (raw), not the published one.
- Tests: `flutter/tests/unused_inputs_test.bzl`, `action_inputs_test.bzl`, `modular_api_test.bzl`,
  `tests/rules_testing/header_only_kernel_info_test.bzl`.
- Measure at the Flutter T1 shape (`deep-2000-m38-flutter`), body edit before/after; DEV-33 depends on 15c being released
  (the rule consumes `rules_dart`'s `declare_library_digests` / `kernel_module_outputs`).

## What stays open

- **API edits at T2 stay at about 6 s.** The cost is the sweep: every dependent declares the changed outline, and each
  is re-evaluated (9,900 action-cache hits, 501 serial). Only fewer declared inputs per dependent cut it, and the only
  sound way is candidate 7 (closed outlines) or coarser modules (5). Neither is cheap; 7 is research with a worker and
  an outline-format change and should start with a measurement of how many libraries a typical outline's signatures
  reach.
- The Bazel-side cause is inferred (above). A minimal repro and, if confirmed, an upstream issue is the cheaper long-term
  fix and would remove the copy action.
- `(a)` and `(b)` were measured once for clean; `S1` once. The cold-server edit (22 s per the plan) is DEV-18's.

## Reproduce

Artifacts (the experiment lane's scratch, `reports/DEV-15a-artifacts/` and `reports/DEV-15b-artifacts/`, not in this repo): `probe-s1.patch` (appendix); DEV-15a's `probe-a.patch` and
`probe-b.patch`; `mkbin.sh` (writes `bin/`), `clean.sh` (clean build of one arm with its own output base), `alt.sh ARM
body|api N` (arm and baseline alternate on one workspace, prints wall, Elapsed, critical path, load per run),
`same.sh` (byte comparison), `summ.py`, and every log (`alt_*.log`, `clean_*.log`, `t1_*.log`). Arms are applied as a copy of
`rules_dart/` selected with `--override_module=ai_rules_dart=<copy>/rules_dart`. Typical command:
`bazel --bazelrc=~/aird-L5/bazelrc --output_base=<own> build //bin:kernel --override_module=ai_rules_dart=<copy>/rules_dart`.

## Appendix: probe S1 (prototype, not for merge)

```diff
diff --git a/rules_dart/dart/private/dart_kernel.bzl b/rules_dart/dart/private/dart_kernel.bzl
index 3455f194..add60041 100644
--- a/rules_dart/dart/private/dart_kernel.bzl
+++ b/rules_dart/dart/private/dart_kernel.bzl
@@ -1932,12 +1932,13 @@ def library_kernel_info(ctx, library, compile, options):

     kmod = ctx.actions.declare_directory(ctx.label.name + ".kmod")
     koutline = ctx.actions.declare_directory(ctx.label.name + ".koutline")
+    stable = ctx.actions.declare_directory(ctx.label.name + ".koutline.stable")  # DEV-15b probe S1
     sources = _lib_kernel_sources(library.package_name, library.lib_root, library.own_srcs, own_records, graph.pkgs)

     # Only the rule's own module, which writes an unused-inputs list, writes
     # and reads library digests: the aspect's fallback compile is registered
     # by several evaluations, which must declare the same outputs.
-    library_digests = declare_library_digests(ctx, ctx.label.name, koutline, library.own_srcs) if options.unused_inputs else None
+    library_digests = declare_library_digests(ctx, ctx.label.name, stable, library.own_srcs) if options.unused_inputs else None
     excluded = kernel_module_action(
         ctx,
         tools,
@@ -1966,6 +1967,14 @@ def library_kernel_info(ctx, library, compile, options):
         ),
         compile,
     )
+    ctx.actions.run_shell(  # DEV-15b probe S1: a copy whose Skyframe value stays equal when the outline bytes do
+        inputs = [koutline],
+        outputs = [stable],
+        command = 'cp -R "$1"/. "$2"/',
+        arguments = [koutline.path, stable.path],
+        mnemonic = "DartOutlineStable",
+        execution_requirements = {"no-sandbox": "1", "no-remote": "1"},
+    )
     seeded = _lib_kernel_seed_base(ctx, graph.dep_closure, kmod, library.package_name, own_records, compile.target)
     if seeded != None:
         bases = seeded
@@ -1974,7 +1983,7 @@ def library_kernel_info(ctx, library, compile, options):
         koutline = koutline,
         library_digests = library_digests,
         transitive_kmods = depset(order = "postorder", direct = [kmod], transitive = [graph.dep_closure]),
-        transitive_koutlines = depset(order = "postorder", direct = [koutline], transitive = [graph.dep_outline_closure]),
+        transitive_koutlines = depset(order = "postorder", direct = [stable], transitive = [graph.dep_outline_closure]),
         modular = True,
         closure_excluded = depset(direct = [excluded], transitive = [graph.upstream_excluded]),
         cross_pkg_srcs = cross_pkg_srcs,
```

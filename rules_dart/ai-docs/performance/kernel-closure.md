# Kernel module actions: declaring less than the whole outline closure

DEV-36. Whether a module compile can stop declaring the whole outline closure of its dependencies, which DEV-18a found
is 15.5 s of the 26.3 s cold-server edit at T2 and up to 3.9 s of the 6.3 s API edit. Bazel 9.3.0, Dart SDK 3.13.5, the
Xeon `10.42.0.244` (56 threads, shared with CI runners and other lanes), flags `--jobs=12 --local_resources=cpu=12
--local_resources=memory=20000`, no remote cache. Code: `--@rules_dart//dart:closed_outlines` (off by default).

> **Experimental.** The flag is off by default and is not recommended for general use. After #128 a 2,000-library Flutter
> graph measured cold edit 15.3 s off and 118 s on, clean build about 175 s and 755 s, output 1.0 GB and 30 GB: each
> outline embeds copies of the modules it carries, which grows with depth. The numbers below predate #128 and are being
> re-measured. See `docs/fast-edit-loops.md` section 5.

## Summary

Sound closed outlines (opt-in, off by default) take the T2 API edit from 6.45 s to 3.0 s (-53%, six pairs, load 24-28)
and the cold-server edit from about 25 s to about 17 s (-30 to -34%), with the body edit unchanged and the final
kernels byte-identical. Their cost is carrying copies: a shape where signatures chain through the whole cone pays +38%
on a clean build and a 100x larger outline directory (measured on a 100-deep signature chain). It is a clear win above
roughly 5,000 libraries where outlines name few dependencies; it is not measured at Flutter shapes. The manager decides
whether it becomes the default.

## Answers

1. **`unused_inputs_list` on the module actions: already there, and it does not help.** `DartKernel` module actions have
   written an unused-inputs list since the library-digest work: each dependency outline, library digest and name shard
   the compile did not need or look up. Bazel stores the pruned set: `bazel dump --action_cache` on an `app_lib` module
   shows `discoveredInputPaths` with the source, the one direct outline, the tools and the platform, not the declared
   closure. What the list cannot do is stop Bazel from first requesting and flattening the declared set: the action
   cannot be looked up in the cache before its declared inputs are built, and the flatten into the action's input map is
   the `NestedSet.walk` of DEV-18a. So the list prunes the digest check and the rerun decision (that is what keeps the
   API edit to a few compiles), not the cost of the declared closure. Nothing to build on the worker side for this; the
   per-library `_unusedOfModule` logic is the DEV-13b design and is unchanged.
2. **Declaring less, soundly: closed outlines.** Built and measured below. Rejected shapes are listed after it.
3. **Gates:** byte identity, an edit that must rebuild a dependent, the deletion of a used symbol, and an empty or unknown
   list meaning "all inputs used" are covered (see "Checked").

## What a module compile reads

The front end loads, from a dependency outline, the libraries that the declarations it compiles reach by reference, and
it binds the target of every `import` of each library it loads. The T2 generator imports its dependencies but names none
of their types in a signature, so no outline reaches another and the whole closure it declares is read by nobody.

## Closed outlines

With the flag on, a module compile (`--write-closure`) writes beside `outline.dill`:

- `closure/<id>/outline.dill` and `index.json`: a copy of each module its outline reaches, `<id>` the SHA-256 of that
  outline;
- in `index.json`: `id`, `refs` (the import URI of each library of another module that its declarations, constants and
  re-exports name; not its imports) and `closure` (the ids it carries).

A module is reached when the outline names a library of it, and then the modules that one names (its `refs`, so the
graph is walked from the dependencies' own records). A dependent declares and passes `--input-kmod` for its direct
dependencies' outlines only (`DartKernelInfo.outline_inputs`, a facade forwards its dependencies'); the worker reads the
modules those outlines carry as further inputs, once each, declared directories first, so a module reached through two
carriers is read from the first. The outline's own imports are dropped from the written `outline.dill` (a dependent
never reads what its dependency imports, and the front end would bind each import to a library no module carries; a
first prototype without this failed with "Reference to package:p0_4/x.dart is not bound to an AST node").

### Soundness

- **What is declared covers what is read.** The compile reads its sources, its direct dependencies' outlines (declared)
  and the modules they carry (inside the declared directory, so part of its digest). Everything the front end can load
  from a dependency outline is reachable from the references in that outline: a load follows a reference, and each
  reference is to a library the outline's declarations, constants or re-exports name, which `refs` covers. A library that
  a body of the dependency used and no signature names is not loaded by a dependent, and imports of the dependency are
  not read (stripped).
- **A change that matters reaches the dependent.** If a library that `mid`'s outline names changes its outline, the
  copy under `mid`'s closure changes, so `mid`'s directory changes, so every dependent that declares it is rerun (unless
  its unused list names it, and it names it only when none of the modules the directory carries were needed: see
  `carriesNeeded`). `e2e/closed_outlines` checks it with a const super-class constructor edited two modules down.
- **Unknown means everything.** If a reference is bound to no node, a module's index records no `refs` (a module that
  was not written with the flag, or by `rules_flutter`), or a named library belongs to no input module, the compile
  carries every module it was given. Such a dependency is also declared with its full closure, because `outline_inputs`
  is `None` for it.
- **An empty or unknown unused list means all inputs used** (unchanged from DEV-13b): the worker names a carried module's
  directory as unused only when neither it nor anything it carries was read.
- **What changes for the user.** A library that imports a package its target does not depend on directly (resolved
  today by the transitive outline when layering is off or in an external repository) is not found, and is left out of its
  module as any import "no dependency module defines". That is why it is a flag.

## Measurements

Arms: **base** is main at 5cb40b2e; **closed** is the same plus this change with `--@rules_dart//dart:closed_outlines`.
Each arm has its own output base and server; the two alternate, one edit per build, on one workspace, and each build is
timed from the client (`alt.sh`). T2 is `bench generate --libraries=10000 --shape=deep` (500 layers x 20, fan-in 3),
`//bin:kernel`; T1 is its first 100 layers (2,000 libraries); the edits are DEV-15b's: a new local in a body of the leaf
(body), a new public function (API); cold is `bazel shutdown`, the edit, the build. **The host was far more loaded than
in DEV-18a** (CI runners and other lanes: load1 17-105 against 13-26), so absolute seconds are not comparable to
`cold-edit.md`; the A/B pairs are. Seconds, wall of one build, in the order run; `load1` is `/proc/loadavg` at the start.

### T2

| edit                   | base                        | closed                    | median base -> closed                                | load1   |
| ---------------------- | --------------------------- | ------------------------- | ---------------------------------------------------- | ------- |
| API, pass b (6 pairs)  | 7.0 6.9 6.5 6.4 6.4 6.3     | 3.7 4.1 3.0 3.0 2.4 2.5   | 6.45 -> 3.0 (-53%)                                   | 24-28   |
| API, pass a (6 pairs)  | 65.4 37.9 21.5 25.3 7.7 7.8 | 3.4 2.6 3.7 3.0 2.7 3.0   | 31 -> 3.0                                            | 79-34   |
| body, pass b (6 pairs) | 3.2 2.4 2.4 2.3 2.2 2.4     | 2.9 2.7 2.3 2.5 2.4 2.5   | 2.4 -> 2.5 (+4%, noise)                              | 17-23   |
| body, pass a (6 pairs) | 3.5 7.0 6.5 5.9 5.5 6.1     | 6.5 5.5 5.5 6.5 6.5 6.0   | 6.0 -> 6.2 (load 100+)                               | 100-105 |
| cold, pass a (5 pairs) | 46.8 28.8 25.2 25.1 23.8    | 34.8 19.6 18.1 15.2 15.0  | 25.2 -> 18.1 (-28%); rounds 2-5: 25.2 -> 16.7 (-34%) | 25-37   |
| cold, pass b (5 pairs) | 235 45.3 26.6 60.3 25.9     | 134.5 16.8 76.5 38.3 19.4 | disturbed (outliers on both arms); 26.6 -> 38.3      | 25-35   |
| cold, all 10 pairs     |                             |                           | 27.7 -> 19.5 (-30%)                                  |         |

- **API edit**: the base build re-evaluates every dependent (9,900 action-cache hits in the build's summary line, each
  checked against its 5,000-outline closure); the closed build reports 9 action-cache hits. Only the leaf's direct
  dependents declare the changed outline now. This is the sweep `t2-cone.md` listed under "what stays open", gone for a
  shape whose signatures name no dependency. 15b's floor for the idea (arm (b), direct only, unsound) was 2.4 s; the
  sound version measures 2.4-4.1 s.
- **Body edit**: unchanged (DEV-15c already cuts it off at the first dependent). No regression.
- **Cold edit**: the 15.5 s of validation falls by about 8 s (the pair medians: 25.2 s -> 16.7 s on the quiet rounds, 27.7
  s -> 19.5 s over all ten); the rest is server start, loading and analysis, and the link, as in `cold-edit.md`.
  DEV-18a predicted up to 11 s. The first pair of each pass (a cold file cache after a long pause) is slower in both arms.
- **Clean build**: the first T2 build of each arm, one run each: base 1,340 s (load 39-48), closed 558 s (load 24). They are
  not comparable runs (different loads, one run each), so this is only a sign that clean builds do not get slower where
  no signature names a dependency: the params file of each action then lists 3 outlines instead of about 5,000.
- **Bytes**: after both arms built the same sources, the 20,003 files that both output bases hold (every `.kmod`
  directory file and every `.dill` outside the outlines, among them the binary's kernel) have equal SHA-256. The base
  output base also holds 15 files of DEV-18a's scaling targets (`sx/`), which the closed one never built.

### T1 (2,000 libraries, 6 pairs; cold 4)

| edit              | base                    | closed                  | median base -> closed |
| ----------------- | ----------------------- | ----------------------- | --------------------- |
| body              | 2.8 1.1 0.9 0.9 0.8 0.8 | 1.1 0.8 1.0 0.8 0.9 0.8 | 0.85 -> 0.83          |
| API               | 3.2 1.7 1.1 2.0 1.9 1.3 | 2.3 1.1 1.0 1.5 1.5 1.0 | 1.70 -> 1.11 (-35%)   |
| cold (rounds 3-4) | 10.2 10.6               | 10.4 10.8               | no change             |
| clean build       | 136 s                   | 102 s                   | one run each          |

At 2,000 libraries the quadratic term of the cold edit is small (about 0.4 s by DEV-18a's fit), so the cold edit does
not change; the gain is a large-monorepo one.

### Signature chain (T1 with a signature that names the first dependency's class in every library)

The worst case for closed outlines among the shapes measured: each library's outline names one dependency, so the reach
of a module is a chain of up to 99 modules (`mksig.py`). Same sources, 6 pairs.

| measure                                | base          | closed                           |
| -------------------------------------- | ------------- | -------------------------------- |
| clean build (one run each, load 35/38) | 111 s         | 153 s (+38%)                     |
| `p99_0.koutline` directory             | 12 KB         | 1.2 MB, 99 carried modules       |
| body edit, median                      | 0.98 s        | 1.32 s (two 6-7 s outliers in 6) |
| API edit, median                       | 1.02 s        | 1.15 s (+13%)                    |
| kernels and kmods (4,003 files)        | equal SHA-256 | equal SHA-256                    |

That is the cost of carrying: every module copies the outlines it reaches (O(reach) bytes and files per module, and the
worker parses a module again for each carrier path). A shape where signatures chain through the whole cone pays it in
full; T2's generator, with no signature naming a dependency, pays nothing.

### Checked

- `bazel test //dart/tests/... //dart/private/...` (852 tests, host): all pass. New: `module_closure_test` (6),
  `module_compiler_test` closed-outline group (6: what an outline carries and records; a dependent compiles to the bytes
  the whole closure gives; a dependent builds on a carried module and its unused list keeps the carrier; a dependent
  that does not read it leaves it unused; an outline that records no refs carries every module it was given; a module
  whose imports are not carried), `kernel_test_closed_outline_test` and `_open_outline_test` (the declared inputs).
- `e2e/closed_outlines` (run by hand on the host, as `e2e.yaml` lists): a body edit, an edit to a const super-class
  constructor two modules down (the dependent prints 43), an edit nothing uses, and the deletion of a used symbol (the
  build fails naming `describe`). Output of `bazel run //app` and the kernels equal with the flag on and off.
- Byte identity: e2e chain (55 files), T1 (4,003 files), signature chain (4,003), T2 (20,003).
- An empty or unknown unused list means all inputs used: the worker names a module's directory unused only when neither
  it nor any module it carries was read, and a module with no `refs` is carried whole (tests above).

## External modules exist once (DEV-36e)

Carrying copies was priced twice after DEV-36: a 100-deep signature chain pays +38% on a clean build, and the 2,000-library
Flutter graph paid 755 s against 175 s and 30 GB against 1 GB. For the Flutter graph the cause was proven from the
output: `p17_2.flutter.koutline` held 3 KB of its own outline and six carried modules of 7.7 MB, the `flutter` outline
alone 7.2 MB, in each of 2,000 outlines. The copies were of _external_ modules, which never change in an edit loop.

Now a library of an external repository (`ctx.label.workspace_name` not empty) compiles with `--static-outline`: its index
says `static`, it compiles as without the flag (its own full outline closure is declared), and no outline carries it.
`DartKernelInfo.static_outlines` is that module and its closure; a workspace module forwards the union of its
dependencies' and declares it in full next to its direct dependencies' outlines, so what is read is declared. A workspace
outline records the name in `refs` and carries nothing for it (`module_closure.dart`); its imports of a static module stay,
as every dependent declares the target. "Unknown means carry everything" is unchanged for a module with no marker.

Measured (paired, alternating, one output base per arm): Dart T1 clean 119-129 s default against 54-63 s closed, output
445 MB against 261 MB, API edit 1.01 s against 0.72 s, cold edit 8.3 s against 8.0 s; Flutter T1 (draft #124 wiring)
clean 172-180 s against 175 s, output 1006 MB against 733 MB, API edit 1.39 s against 1.21 s, cold edit 11.1 s against 10.8 s (7 pairs). `app.dill` and every
`.kmod` file hash the same flag on and off on both. A library of a sibling module (`local_path_override`, `git_override`) is external too: declared in full, carried by
nothing, so edits to it get no narrower rebuild (all 2,000 libraries in a sibling module: clean +19%, API edit equal).
Workspace modules that name each other in signatures still carry
copies: storing those once needs a different mechanism (Bazel cannot declare files an action's output names).

## Rejected shapes

- **Direct deps plus a per-module transitive outline digest.** Unsound or an API-edit rebuild of the cone: the digest
  of the closure as the only declared stand-in changes for every transitive dependent on every API edit (arm (a) of
  `t2-cone.md`, 9,901 recompiles, 1,000 s clean); without the closure files the worker reads undeclared files (arm (b)).
- **Direct deps only (arm (b))**: unsound; the floor of the idea, not an option.
- **A coarser or reordered depset.** The cost is per action, the size of the closure, not the shape of the nested set:
  Bazel flattens each action's declared set whatever its structure, and 10,000 distinct tops each have 5,000 elements.
- **A dynamic choice of outlines in Starlark.** The reach is known only after a compile; Starlark cannot declare files
  from an action's output.

## Limits and what is next

- The carried copies live at a path of their carrier, so a worker that sees one module through two carriers parses it
  twice and evicts the older copy (`_keepOneOutlinePerLibrary`). A worker-owned content-addressed copy would give each
  module one path; not done.
- Disk and clean-build cost grow with the length of the signature-reach chain (below). It is zero where no signature
  names a dependency.
- Flutter (`rules_flutter`) does not write or read closed outlines; a Flutter dependency is declared in full.

## Default on? The survey (DEV-36b)

`bazel build //... --keep_going` per workspace on the Xeon, flag off and then on (`--@rules_dart//dart:closed_outlines`),
one build at a time in a 22 GB scope, each arm in a fresh output base. A workspace passes when both arms end the same
way (same rc and the same `ERROR:` lines). Script: `tools/closed_outlines_survey.sh`.

The first pass (the flag as merged in #117) found three workspaces that failed with the flag on and passed with it
off. After #128 (DEV-36d) the same workspaces were rerun and match.

| set                            | workspaces | same off and on | notes                                                                           |
| ------------------------------ | ---------- | --------------- | ------------------------------------------------------------------------------- |
| rules_dart e2e                 | 35         | 35              | `build_runner`, `gazelle`, `ext_exemplar` failed before #128 and match after it |
| rules_flutter e2e              | 14         | 14              | `build_runner` failed before #128 and matches after it                          |
| bench T1 (100 layers, `//...`) | 1          | 1               | 6,064 actions; 2,001 module kernels byte-identical to flag-off main             |

`kernel_dep_shape` and `layering_check` (expected failures) and rules_flutter `plugin_example` (a C++ compile of the
Linux runner) fail the same way in both arms. Not surveyed: the pub lock-failure workspaces, Android and Apple
workspaces (no SDK or no macOS here), and T2 (not asked for; the T1 and e2e results leave nothing unclear).

### Strict deps is not the break

An import of a package the library does not depend on directly does not build a broken program with the flag on:

- With the layering check on (the default for a target in the main repository) the module action already refuses it,
  with or without the flag, and names the library, the package and the line to add:
  `//top: top/lib/top.dart imports 'package:mid/mid.dart', but package 'mid' is not a direct dependency of //top, only of
something it depends on. Add the target that provides package 'mid' to //top's deps.` The worker test
  "a closed outline names the missing dependency ..." pins that text with the flag on.
- With the check off (`-dart_layering_check`) the module leaves the import out and exits 0; the program's own compile
  resolves it. `e2e/closed_outlines` (`//loose`) builds and runs that shape with the flag on.
- Pub packages declare their dependencies in the pubspec, so they never import an undeclared package.

So no new error and no fallback is needed for the strict-deps change; the existing check and message are enough.
The cost of the check-off case is that the module is not built (the library is compiled with its binary).

### What did fail: the closure writer

Two shapes crashed the front end with `No class info for X` (a class a signature reaches, whose library was never
loaded): a library only another library of the same module imports (`file`, `path`, `async` in `hello_world` and
`library_deps`), and a class a dependency re-exports (`dart_style` over `analyzer`'s `CommentToken`; `native_toolchain_c`
over `file`). Both are fixed on main (#128). They were bugs of the writer, not user errors.

### Recommendation

The correctness survey is clean: 50 workspaces and T1 match with the flag on. Flipping the default is a breaking
change only for the check-off layering case above and for the clean-build and
disk cost of long signature-reach chains (+38% clean build on the 100-deep signature chain, see Limits). Flip it in the
release the owner picks, with the migration note below; keep the flag so a user can go back. T2 was not rerun with
the fixed writer; run it before the flip if the owner wants the API-edit and cold-edit numbers on the released code.

### Migration note (for the release that flips it)

- Set `--@rules_dart//dart:closed_outlines=false` to go back. Outputs are byte-identical; a clean build costs more where
  a signature names a dependency (see Limits).
- A target built with `-dart_layering_check` that imports an undeclared package: add the package's target to `deps`
  (the layering check names it).
- Flutter libraries are declared in full; a Flutter graph gains nothing from the flag until DEV-36c.

## Reproduce

Scripts and logs are under `~/aird-L3/dev36/` on the Xeon, and in the manager scratchpad `reports/DEV-36-artifacts/`.
`tools/closed_outlines_survey.sh ROOT LOG ws...` (flag off then on per workspace), `meas.sh`, `alt.sh` (base and closed arms alternate, one server each), `mksig.py` (adds a signature reference to each
T1 library), `cmp.sh` (hashes the kernels), `e2e.sh`, `ident.sh`.

# PERF-61k-E: what a Bazel server restart costs at 61k, and whether the module worker can persist its state

Design note. Nothing is built; the recommendation needs approval. Numbers: the split of the 61k restart is the
coordinator's (L1/L3), quoted not re-measured; the experiments below are small and on one Xeon (.244, cpuset 32-35,
host load 25-100 while they ran, so the absolute seconds are about 1.5-2x slower than on an idle host; the ratios are
what to read).

## 1. What a restart costs (61k tier, `app61k.cold_body.rules`)

|                                                       | seconds       | source   |
| ----------------------------------------------------- | ------------- | -------- |
| warm body edit in the 20k-file `core_big`             | 41            | PERF-61k |
| the same edit after a server restart                  | 65            | PERF-61k |
| difference                                            | 24            |          |
| after L1's fix (the worker keeps the state): analysis | 9             | L3       |
| full `core_big` compile in a fresh worker             | about 15      | L1       |
| writing the module (kernels, outline, digests)        | about 12      | L1       |
| worker start                                          | not split out |          |

A restart is the DartKernel worker starting with no state, so the first edit of a big module compiles every library
and writes every output; the Bazel action cache on disk survives a restart, so modules nobody edited cost analysis and
validation only (`ai-docs/performance/cold-edit.md`: nothing compiles on a cold server with no edit). Persisted worker
state could remove the compile plus write of the module that was edited, 27 s (15 + 12); a warm edit still spends
about 3 s on the same module, which is why the table's difference is 24 s and not 27 s. Analysis (9 s) and server
start stay.

## 2. Q4 first: does a disk cache hit make the restart cheap?

No for the module that was edited, yes for everything else, and the "everything else" is already cheap.

- `--disk_cache` and the remote cache key an action by its inputs. The edit changes the module's source, so the key is
  new, whatever the cache holds; a hit needs someone to have built that exact text before (a revert, a teammate, CI).
- For the unedited modules the on-disk action cache already makes a restart cheap (above). A disk cache adds nothing there.
- So the restart case needs incremental state for exactly one thing: the first edit of a big module. The cache does
  not help.

## 3. What the front end offers (Dart SDK 3.13.5, read from `pkg/front_end` and `pkg/frontend_server`)

- `frontend_server --initialize-from-dill=X --incremental-serialization` starts the incremental compiler from a
  previous full dill (`_InitializationFromUri`, `IncrementalCompiler._initializeFromDill`): it reads the whole dill
  without lazy loading, checks package URIs and language versions, and recompiles only the libraries that changed
  (`invalidateIfInitializingFromDill` compares the source bytes stored in the dill with the files on disk; the worker
  would pass Bazel's digests instead, it already has `sourceDigests` per kept module). `--incremental-serialization`
  reuses the bytes of the unchanged libraries when writing.
- The module worker does not use that entry. It calls `initializeIncrementalCompiler`
  (`api_unstable/modular_incremental_compilation.dart`), which builds `IncrementalCompiler.fromComponent(context,
sdkComponent)`: only the SDK platform is an initial component; dependency outlines come through
  `workerInputCache`, and the module's own libraries are always compiled from source. There is no way to say "these
  are my own libraries as the last compile left them" in that entry.
- So persisted state means one of: (a) a small patch to the front end (an initial component that carries user
  libraries, as `_InitializationFromUri` does, together with the outline cache); the compiler is built from the SDK tag's
  sources (`module_compiler_repo.bzl`), so a patch is possible but is carried by us at each SDK bump;
  (b) the worker's own record: its kept module (`_ModuleState`: libraries, `needed`, `usesOf`, metadata, `written`,
  environment reads) serialised next to the kernels and loaded back into the same objects. (b) needs (a)'s entry anyway to
  make the front end treat loaded libraries as "compiled by me".

## 4. Experiments (frontend_server mechanics; one package of N generated files, one server, 4 CPUs)

Reproduce with `ai-docs/performance/harness/restart/` (`gen_package.py N`, `restore_experiment.py`). Package: N
libraries of about 12 lines each, each importing one or two earlier ones, one barrel; `frontend_server_aot` of the
pinned SDK 3.13.5. "Restart" is a new process started with `--initialize-from-dill` on the dill of the previous
compile; the edit is a body edit of the last library, made while the server was down.

| N                               | fresh compile  | restart, nothing changed | restart, one body edit | edit in a warm server | dill                  | server RSS max |
| ------------------------------- | -------------- | ------------------------ | ---------------------- | --------------------- | --------------------- | -------------- |
| 1,500                           | 0.6-1.2 s      | 0.4 s                    | 0.5-1.2 s              | 0.0 s                 | 6 MB                  | 0.2 GB         |
| 5,000                           | 2.8 s          | 1.1 s                    | 1.6 s                  | 0.06 s                | 21 MB                 | 0.5 GB         |
| 20,000 (the size of `core_big`) | 29.5 s, 38.8 s | 4.3 s, 4.2 s             | 7.9 s, 7.8 s           | 0.24-0.34 s           | 87 MB (83 MB on disk) | 1.7 GB         |

- A fresh compile of 20,000 files: 29-39 s on this loaded host; L1 measured about 15 s on an idle one, so scale
  by about 0.5. The restart paths scale the same way: about 2 s (nothing changed) and 4 s (one edit) on an idle host
  (inferred by that scaling, not measured).
- Restoring and compiling after one edit is 3.7-5x faster than a fresh compile at 20k (1.75x at 5k, 2.8 s against 1.6 s). With
  nothing changed it is 7-9x at 20k and 2.5x at 5k (2.8 s against 1.1 s). The first request after the restore includes frontend_server reading and comparing the 20,000 source
  files; the worker gets digests from Bazel and skips that, so its restore is closer to the "nothing changed" column.
- **Byte identity.** In every run the dill of the restored-and-edited server is byte-for-byte equal to the dill of a fresh
  compile of the edited tree (1,500: 6,353,744 B both; 5,000: 21,462,552 B both; 20,000: 86,944,248 B and 86,944,384
  B both, two runs). Without `--incremental-serialization` the 1,500-file output differed by 112 bytes from the
  fresh one, so the flag matters and the comparison has to be run, not assumed.
- On disk the state is about 4.3 KB per library: 87 MB for `core_big`; for 61k files about 260 MB if every module is
  kept, plus the worker's side data (digests, `usesOf`) which is small next to it.

## 5. What is not proven by these numbers

1. The worker's modular entry (outlines of dependency modules as inputs, `trackNeededDillLibraries`, the unused-inputs
   list) is not frontend_server's. Mechanics (read a dill, invalidate, recompile one library, serialise with reuse)
   are the same code, but the combination "initial user libraries + dependency outlines from `workerInputCache`" has
   never run; the canonical-name root of the restored component has to be the one the outlines are loaded into.
2. The worker's outputs are more than the kernel: `usesOf`, `needed` and the environment reads decide what Bazel
   treats as unused inputs. They come out of the compile of the whole module; a restore that does not bring
   them back exactly makes later requests report too few used inputs, and Bazel then skips reruns it needed. That is
   the unsound direction, so those records must be persisted with the state and covered by the identity test.
3. The 20k test is a flat, uniform package; `core_big` has parts, generated companions and a different import shape.

## 6. Design (if approved)

**State and key.** After a full or incremental compile of a kept module, the worker writes, off the request's critical
path (after the response, in the idle time of the worker), a state record under its own cache directory
(`$XDG_CACHE_HOME/rules_dart/module_state/<module id>/`, outside the output tree, so Bazel's output deletion does not
reach it): the module's kernels (hard links to the output files, which are already per-library incremental), the
per-library written bytes, `sourceDigests`, `needed`, `usesOf`, environment reads and metadata. Its key is the existing
module key (what `_reuseModule` already relies on: platform digest, option set, every dependency outline digest, target)
plus the worker's format version and the SDK version. A record is used only when the key matches exactly.

**Restore.** The first request for a module the worker does not hold: if a record with the same key exists, load it
into the incremental compiler as the previous state, invalidate the sources whose digest differs from the record's,
compile as the kept-module path does today. Any difference of key, any read error, any version change: compile from scratch
(and say why in the timing line, as `_droppedModules` does).

**Soundness gate.**

1. A byte-identity harness (extend `ai-docs/performance/harness/restart`): for a module and a series of edits (body,
   outline, deleted file, new file, part file, conditional import), the files and the unused-inputs list of
   "restart, restore, compile" must equal "fresh compile". It runs in CI on T1 and on the generated 2-5k-file package.
2. A verify mode, `--verify-restore` (on in CI and in the nightly 61k flow, off for users): after a restore the worker
   also compiles from scratch in a second state and compares the outputs byte for byte, failing the action on a
   difference and deleting the record.
3. The record is written to a temporary name and renamed, so a killed worker never leaves a half record; a record
   whose files do not match its manifest digests is deleted at load.

**Cost.** Disk: about 4.3 KB per library (260 MB at 61k); one record per module, replaced on each compile, deleted
by least-recent use above a cap. Time: the write is hard links plus a small manifest, so it should be well under a
second for a module whose outputs were already written incrementally; the expensive part is a first full write after a
fresh compile, which exists today anyway. Restore: reading about 87 MB for `core_big`, about 2 s idle by the table, plus the one changed library.

**Expected gain at 61k.** `cold_body` 65 s: replace the 27 s of compile and write by about 4-6 s, so about 43 s
(inferred: 65 - 27 + 5), close to the warm 41 s. Analysis (9 s) and worker start stay. Every other restart gains nothing and loses nothing.

## 7. Alternatives, and the recommendation

|                                                                                            | what it does                                                                  | gain on `cold_body`                                  | risk                                                                              |
| ------------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------- | ---------------------------------------------------- | --------------------------------------------------------------------------------- |
| A. Persist the worker state (section 6)                                                    | restore the big module after a restart                                        | about 22 s of the 24 (inferred)                      | a front-end patch carried per SDK; the unused-inputs records                      |
| B. Disk cache                                                                              | nothing for the edited module (section 2)                                     | none                                                 | none                                                                              |
| C. Split a huge `dart_library` into several modules by directory (the rules, not the user) | a 20k-file edit recompiles one chunk, warm and cold alike                     | cold about 24 s to a few s, and a warm body edit too | changes target granularity and what dependants declare; the biggest design change |
| D. Fewer restarts                                                                          | keep the server alive (idle timeout, `--max_idle_secs`, option set stability) | depends on the user                                  | a flag the user owns                                                              |

Recommendation: do not start with A. Run one cheap spike first: in a branch of the module compiler, make the modular
entry accept an initial component that contains the module's own libraries (the patch of section 3(a)) and measure one
restart on the generated 20k package through the real worker, with the identity check of section 6. If the restored kernels
and the unused-inputs list are byte-identical on that package, build A behind a flag default off, gated by the
verify mode and the harness. If the spike cannot make the combination work without the front-end owning more of
`computeDelta`, stop and take C, which also speeds the warm edit and does not depend on front-end internals. D is a
documentation line either way.

L1's fix (stop the eviction) is a precondition for A: until a module stays in memory between edits, a persisted state
would be restored on every request.

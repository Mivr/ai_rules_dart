# Fast edit loops

How to make "edit a file, rebuild, run" fast with rules_dart and rules_flutter.
Each setting below says what it does, what it cost or saved when measured, and
where the measurement is. Nothing here changes what a build produces, except
where it says so.

**How to read the numbers.** They come from the performance harness
(`rules_dart/tools/perf`, `bench run`), on a Xeon (56 threads) with Bazel 9.3.0,
Dart 3.13.5, `--jobs=12 --local_resources=cpu=12 --local_resources=memory=20000`,
and a warm Bazel server unless a line says otherwise. Two sizes of generated
workspace:

- **T1**: 2,000 libraries, 500,000 lines.
- **T2**: 10,000 libraries.

The host was shared with other jobs in most runs, so treat a figure as a
measurement of that day, not a promise; each PR linked below lists the host
load. Your workspace will differ: the largest gains here are on large
workspaces.

## The short version

Put this in your own `.bazelrc` (not on CI):

```
# .bazelrc
import %workspace%/third_party/rules_dart/dart/consumer.bazelrc
import %workspace%/third_party/rules_dart/dart/dev.bazelrc

# .bazelrc.user (yours, not checked in)
startup --max_idle_secs=43200
build --config=dev
```

For a Flutter Android app, edit, then run one command:
`bazel run //:app_install`.

## 1. `--config=dev`

`dart/dev.bazelrc` is an opt-in preset for the edit loop. It holds one setting,
`--watchfs`: Bazel asks the operating system which files changed instead of
stat-ing every source file at the start of each command. It needs enough
inotify watches on Linux (`cat /proc/sys/fs/inotify/max_user_watches`; raise it
with `sudo sysctl fs.inotify.max_user_watches=1048576` when a large workspace
runs out). macOS was not measured. Settings in the file are admitted only with
a paired measurement against the same command without them.

Measured on T1, paired against the same command without `--watchfs` (a ratio
under 1 is faster; two identical commands paired against each other ranged
0.96-1.04): ([#88](https://github.com/Mivr/ai_rules_dart/pull/88))

| Edit, then command            | with `--watchfs` / without  |
| ----------------------------- | --------------------------- |
| leaf body edit, kernel binary | 0.77 (0.563 s from 0.733 s) |
| leaf API edit, kernel binary  | 0.79 (0.588 s from 0.748 s) |
| leaf body edit, library build | 0.79-0.87                   |
| leaf API edit, library build  | 0.82-0.84                   |
| leaf body edit, analyze check | 0.84                        |
| leaf body edit, one test      | 0.94-0.97                   |
| leaf edit, native `exe`       | 0.94-1.01 (no clear change) |

So `--watchfs` saves 13-23% on kernel, library and analyze edits (about 0.15 s
on a 0.75 s edit), 3-6% on one test, and nothing clear on a command that spends
its time compiling. The
nightly scale workflow repeats the pairing on T1 every night
([#109](https://github.com/Mivr/ai_rules_dart/pull/109)); a manual run of its
flows agrees (kernel body 0.80, one test 0.90, analyze body 0.77).

Do not use the preset on CI: a fresh checkout has no edit loop to speed up.
The README's [Recommended Bazel settings](../README.md#recommended-bazel-settings)
lists the flags that were measured and left out (`--noexperimental_check_output_files`,
`--worker_max_instances`, `--noexperimental_shrink_worker_pool`), so you do not
have to repeat those runs.

## 2. Keep the server alive

Bazel stops an idle server after 3 hours by default. The next command then
starts a server and rebuilds its in-memory graph, and every action is checked
against the on-disk cache again. A cold-server edit at T2 took 26.3 s, the
same edit on a warm server 2.7 s; the cold part is 15.5 s of action-cache
checks, 7.1 s of loading and analysis and 2.2 s of server start (on T1 the
cold edit is about 9 s, 12.9 s at 4,000 libraries and 17.7 s at 6,000).
([DEV-18a report](../ai-docs/performance/cold-edit.md))

You pay it at the first build of the morning, after a long lunch, after a
reboot, and whenever a startup option changes (`bazel --host_jvm_args`, another
output base, another Bazel version through bazelisk). A `--config` cannot set a
startup option, but your `.bazelrc` can:

```
startup --max_idle_secs=43200   # 12 hours
```

The price is a resident server: 5.2 GB of RSS in the T2 measurement. This was
not measured as a paired run (no flow idles a server), so it is a
recommendation backed by the report's attribution, not a benchmark-admitted
setting. For the same reason `dev.bazelrc` does not hold it.

Changing build flags between commands (`-c opt` after `-c fastbuild`) is not a
cold start but a re-analysis on a warm JVM, 3.2-4.6 s at T2; if you alternate
configurations, you pay it at every switch.

## 3. Binaries

### Linked modules are the default (0.42.0)

Since 0.42.0, `exe` and `aot-snapshot` binaries link per-library kernel modules
by default (`link_modules = True`). A leaf body edit recompiles one module,
links, and runs the whole-program steps over the linked kernel. On T1,
`dart.bin_auto.body.rules`, 7 paired runs: **14.1 s to 7.55 s** (0.534x,
0.516-0.553). ([#101](https://github.com/Mivr/ai_rules_dart/pull/101))

The build fails, naming the files, when the closure uses `dart:mirrors` or the
`dart.library.mirrors` key: a module compiles against the JIT platform and
answers that key differently from an AOT build, and analysis cannot fall back
to sources. The message says how to opt out:

- per target: `link_modules = False`;
- for every binary: `build --@rules_dart//dart:link_modules=false` in
  `.bazelrc`.

An opted-out binary compiles from sources as before (14.1 s on the same edit).

### Fastbuild inlining is off

In `fastbuild`, `exe` and `aot-snapshot` run `gen_snapshot` without inlining
(`--inlining_depth_threshold=0`). On top of linked modules, on T1,
`dart.bin_exe_link.body.rules`: 7.82 s to 6.88 s and 8.94 s to 7.17 s (two
rounds, 12-20% faster; the host was loaded). The executable is bigger (7.9 MB
to 8.5 MB) and has no cross-call inlining, so do not time the dev executable's
run speed. `-c opt` and `-c dbg` are unchanged. A target that wants inlining
back adds `--extra-gen-snapshot-options=--inlining_depth_threshold=<n>` to
`dart_compile_flags`. ([#96](https://github.com/Mivr/ai_rules_dart/pull/96),
[flag map](ARCHITECTURE.md#flag-mapping))

### A kernel binary for the loop

A native executable still compiles the whole program in `gen_snapshot` after
each edit. For the loop, a linked kernel needs no native compile: on T1, a leaf
body edit built in 0.85 s (0.76-0.94) against 14.5 s for the `exe` (measured
before linked modules; the linked `exe` is 7.55 s), at a cost of about 0.95 s
of VM start on each `bazel run`. Declare the binary once with
`compile_mode = "auto"`: it is a linked kernel in `fastbuild` and `dbg` by
default (`--@rules_dart//dart:auto_binary_mode`, default `kernel`) and an `exe`
in `-c opt`; `--@rules_dart//dart:auto_binary_mode=exe` keeps the `exe` everywhere. See the [dev loop for
binaries](dev-loop.md).

## 4. Tests

`bazel test //app:one_test` after a leaf body edit takes about 1.7 s on T1
(1.72 s in [#88](https://github.com/Mivr/ai_rules_dart/pull/88), 1.69 s measured
with the nightly's flows in [#109](https://github.com/Mivr/ai_rules_dart/pull/109)), 1.62 s
with `--watchfs`. Run one test, not the directory: the benchmark's `dart.test1`
flow is one test of the closure.

Keep the analyze and format aspects out of the loop. With
`--aspects=@rules_dart//dart:analyze.bzl%dart_analyze` and the two
`--output_groups` lines on every `bazel test`, the same edit took 1.03-1.17
times as long in three paired runs (1.72 s against 1.93 s in the quietest).
`--config` cannot remove a flag, so give those lines their own config
(`test:lint ...`) and run `bazel test //app/... --config=lint` before you push
and on CI; the README shows the three lines.

## 5. Experimental: closed outlines for large workspaces

**Experimental. Do not use it in general.** `--@rules_dart//dart:closed_outlines` is off by default and stays off until
the issues below are closed. Known issues:

- **Deep graphs paid heavily; external modules no longer do.** Each outline embedded copies of the modules it carried,
  so output and build time grew with the depth of the graph. On a 2,000-library Flutter graph after
  [#128](https://github.com/Mivr/ai_rules_dart/pull/128): cold edit 15.3 s off, 118 s on; clean build about 175 s off,
  755 s on; output 1.0 GB off, 30 GB on; on a 100-deep signature chain a clean build is +38% (111 to 153 s,
  [#131](https://github.com/Mivr/ai_rules_dart/pull/131)). Since [#135](https://github.com/Mivr/ai_rules_dart/pull/135)
  external modules (pub packages, other repositories) exist once, and that graph measures at parity (tables below, still
  experimental);
  workspace modules that name each other in signatures still carry copies, so the 100-deep chain still pays.
- **"External" means another repository, not "never edited".** A sibling Bazel module under `local_path_override` or
  `git_override` (a monorepo's other modules) is an external repository, so its libraries are static: declared in full
  by every dependent and carried by no outline, exactly as without the flag. Editing such a module gets no narrower
  rebuild from the flag. Measured on a 2,000-library Dart graph held entirely in a sibling module (paired,
  alternating): clean 134 s default, 159 s closed (+19%, one run each), output 588 MB on both, leaf API edit 1.2 s
  default, 1.05 s closed (6 pairs): no fan-out penalty beyond the clean build, and no gain. Keep the code you edit in
  the root module's repository.
- **Failures.** Before #128, `e2e/build_runner`, `e2e/gazelle` and `e2e/ext_exemplar` failed with the flag on
  (`No class info`, for example `FileSystemEntity` in package `file`). They pass on main after #128 in the survey of
  [#131](https://github.com/Mivr/ai_rules_dart/pull/131); the survey did not cover every shape.
- **The T2 numbers below predate #128 and #135**, which changed what an outline carries and what it copies; they have
  not been re-measured at T2 (the T1 rows below have).
- **Flutter only with draft #124.** A released `rules_flutter` neither writes nor reads closed outlines; a Flutter
  dependency is declared in full. The Flutter graph numbers in this section were measured with #124's wiring.

What it does: every module compile normally declares the whole outline closure of its dependencies (about 5,000 outline
directories on average at T2), and Bazel flattens and checks that set per action. With the flag a module compile writes
beside its outline a copy of the outlines its declarations name, and a dependent declares its direct dependencies'
outlines only. On T2 before #128, alternating arms, one server each
([#117](https://github.com/Mivr/ai_rules_dart/pull/117), [report](../ai-docs/performance/kernel-closure.md)):

| T2 edit                              | default | `closed_outlines` |
| ------------------------------------ | ------- | ----------------- |
| API edit (6 pairs, load 24-28)       | 6.45 s  | 3.0 s (-53%)      |
| cold-server edit (all 10 pairs)      | 27.7 s  | 19.5 s            |
| cold-server edit (quiet rounds only) | 25.2 s  | 16.7 s            |
| body edit                            | 2.4 s   | 2.5 s (no change) |

The built kernels are byte-identical. A library that imports a package its target does not depend on directly is left
out of its module when the layering check is off; with the check on, the module action names the dependency to add.

External modules (pub packages and any
other repository) are the exception to carrying: no outline copies them, every
dependent declares them in full (`DartKernelInfo.static_outlines`), so a large
package such as `flutter` exists once. Before that rule an outline carried a
copy of every module it named, and two measurements priced the copies:

| carried copies, before the rule                       | default      | `closed_outlines` |
| ----------------------------------------------------- | ------------ | ----------------- |
| Dart T1 100-deep signature chain, clean build (#131)  | 111 s        | 153 s (+38%)      |
| same chain, `p99_0.koutline` directory                | 12 KB        | 1.2 MB            |
| Flutter T1 2,000 libraries (draft #124 wiring), clean | 172-180 s    | 755 s             |
| same graph, output size, cold edit                    | 1.0 GB, 15 s | 30 GB, 118 s      |

Each of the 2,000 Flutter outlines carried 7.7 MB of external modules (the
`flutter` outline alone is 7.2 MB) next to 3 KB of its own. With the rule the
same graphs measure (paired, alternating, this change):

| T1, 2,000 libraries                     | default   | `closed_outlines` |
| --------------------------------------- | --------- | ----------------- |
| Dart clean build (2 pairs)              | 119-129 s | 54-63 s           |
| Dart output size                        | 445 MB    | 261 MB            |
| Dart API edit (7 pairs)                 | 1.01 s    | 0.72 s            |
| Dart cold edit (5 pairs)                | 8.3 s     | 8.0 s             |
| Flutter clean build (draft #124 wiring) | 172-180 s | 175 s             |
| Flutter output size                     | 1006 MB   | 733 MB            |
| Flutter API edit (6 pairs)              | 1.39 s    | 1.21 s            |
| Flutter cold edit (7 pairs)             | 11.1 s    | 10.8 s            |

A module that names another workspace module in a signature still carries a
copy of it, so the 100-deep signature chain still pays for its chain; only
external modules exist once.

The Flutter numbers above were measured with draft PR #124's wiring (the
`rules_flutter` module aspect reading and writing closed outlines), not with a
released `rules_flutter`; without it a Flutter dependency is declared in full
and the flag does nothing there.

## 6. Flutter Android

`bazel run //:app_install` (`<name>_install` of a `flutter_android_app`) builds
the debug splits and installs the ones that changed, then starts the app. The
splits are the target's `data`, so nothing runs before it: no `bazel build`.
On the T1-sized bench app with an emulator on the host, a Dart body edit to
first frame took **8.6 s (7.1-9.5) before and 5.5 s (5.5-7.1) after**, 5 runs
per arm, interleaved. The install itself went from 2.29 s to 1.57 s, and a
no-op install from 0.79 s to 0.13 s: the installer now remembers the digest of
each split instead of hashing the 128 MB base each time, and makes fewer `adb`
calls. ([#113](https://github.com/Mivr/ai_rules_dart/pull/113); [Installing to a
device](../../rules_flutter/docs/android-model.md#installing-to-a-device))

Under that, the debug build is split so that a Dart edit rebuilds one split.
The kernel is built once for all ABIs and the `dart` split is packed without
copying the assets twice: `android.dart_split.rules` (leaf body edit, then
`bazel build -c dbg //:android`) went from **5.38 s to 2.36 s** (median of 15
runs, 3 alternating rounds, T1-sized bench app).
([#95](https://github.com/Mivr/ai_rules_dart/pull/95))

**Hot reload instead.** `app_install` restarts the app: you reach first frame
in 5.5 s, with the app's state reset. When you tweak UI and want to keep the
screen you are on, run the app under the stock tool and hot reload, which
re-sends the changed libraries to the running VM and keeps state:

```
bazel run @rules_flutter//tools/flutter_dev -- run --bazel-target=//:my_app_android -d emulator-5554
```

See [The dev loop](../../rules_flutter/README.md#the-dev-loop).
There is no measured hot-reload time here: use it for state, `app_install`
for a clean start. Neither is measured with `--config=dev`; the preset's
numbers are Dart edits. The settings of sections 1 and 2 still apply.

## 7. What not to do

- **`--nowatchfs` next to `--config=dev`.** A later flag wins, so it turns the
  preset's one setting off again and gives back the 13-23% of section 1 on a
  small edit.
- **A second Bazel server on the workspace.** Another output base, another
  Bazel version, or a startup option that differs between commands starts a
  server that begins cold and pays the cold edit of section 2 on its first
  build, and every server stays resident (5.2 GB of RSS at T2). Keep one
  server per workspace and let it live.
- **`--config=dev` on CI.** A fresh checkout has no edit loop to speed up.
- **The analyze aspects on every `bazel test`.** See section 4.
- **Tuning workers.** `--worker_max_instances=DartKernel=2` and `=8` were
  1.1-1.25x slower, and `--noexperimental_shrink_worker_pool` was no faster and
  keeps idle workers' memory ([#88](https://github.com/Mivr/ai_rules_dart/pull/88)).
- **Timing the dev executable's speed.** The fastbuild `exe` has no inlining
  (section 3); time `-c opt`.
- **Dropping the output-file checks** (`--noexperimental_check_output_files`):
  a 0.05 s gain, and Bazel stops noticing a changed file in `bazel-out`.

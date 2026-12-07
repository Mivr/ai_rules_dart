# The dev edit loop for binaries

A `dart_binary` that compiles to a native `exe` recompiles the whole program
after any edit: about 6.8 s on a 2,000-library closure (14.5 s before
linked modules), whatever the size of the edit. The same program as a linked kernel (`compile_mode = "kernel"`)
recompiles only the edited library's module and relinks: under 1 s. A
production build still wants the `exe`.

`compile_mode = "auto"` lets one BUILD file serve both, and takes the kernel
in `fastbuild` and `dbg` by default.

## Recipe

1. Declare the binary once, with `auto`. A repo with a binary macro puts it
   there:

   ```starlark
   dart_binary(
       name = "app",
       main = "bin/app.dart",
       compile_mode = "auto",
   )
   ```

2. Nothing else is needed: the setting `--@rules_dart//dart:auto_binary_mode`
   defaults to `kernel`.

3. `bazel build //:app` and `bazel run //:app` use the kernel, except
   under `-c opt`, which keeps the `exe`. `bazel build -c opt //:app` is the
   release build whatever `.bazelrc` says. A repo or a developer that wants
   the native executable in every mode puts
   `build --@rules_dart//dart:auto_binary_mode=exe` in `.bazelrc` (or
   `.bazelrc.user`); one target sets `compile_mode = "exe"`.

The edit-loop flags (`--watchfs`, test aspects) are a separate preset, owned by
the `dart/dev.bazelrc` work (DEV-06); use it next to this setting.

## What changes and what does not

- The output is `app` (a symlink to the native launcher, with `app.dill` and
  `app.kernel_launcher.json` beside it) in a kernel build and the native `app`
  in an `exe` one; the resolved mode is also `DartCompileInfo.compile_mode`.
  `launcher = True` is implied for an `auto` binary that resolves to `kernel`:
  without it `bazel run` would try to execute the `.dill`.
- The kernel mode's refusals apply to a kernel-resolved binary: it fails at
  analysis, naming the reason, for a shape the modules cannot take
  (see ADR 0005). `split_debug_info` and `link_modules` apply to the
  exe-resolved one only.
- A run starts the VM on the kernel: it adds about 0.1 s of VM start for a
  small program and about 1 s for a 2,000-library one to every run (measured
  below).

## Migrating to the kernel default

The `auto_binary_mode` setting now defaults to `kernel`. Only a binary that
says `compile_mode = "auto"` changes; a `dart_binary` without it is an `exe`
as before, `dart_test` is a kernel as before, and a tool in the exec
configuration (`genrule` `tools`, `cfg = "exec"`) stays an `exe` because the
setting does not reach it. In `-c opt` an `auto` binary is the same `exe`, byte
for byte, as before.

To keep the native executable everywhere, put
`build --@rules_dart//dart:auto_binary_mode=exe` in `.bazelrc`; to keep it for
one target, set `compile_mode = "exe"` on it.

What a program or a build sees in a fastbuild or dbg `auto` binary, kernel
against `exe` (checked with `e2e/hello_world`: `audit.dart`, `audit_wrap_test`
and the commands of its `e2e.yaml`):

| Area                                                                                                          | `exe`                             | kernel (new default)                                                                                            |
| ------------------------------------------------------------------------------------------------------------- | --------------------------------- | --------------------------------------------------------------------------------------------------------------- |
| `bazel run`, arguments (with spaces), stdin, stdout, stderr                                                   | as run                            | same                                                                                                            |
| Exit code                                                                                                     | the program's                     | same; a launcher killed by a signal exits 128+N                                                                 |
| Working directory, `data` in runfiles, `rlocation`                                                            | the runfiles tree                 | same; also with manifest-only runfiles (Windows)                                                                |
| `Platform.executable`, `Platform.resolvedExecutable`                                                          | the binary                        | the `dart` VM                                                                                                   |
| `Platform.script`                                                                                             | `app`                             | `app.dill`                                                                                                      |
| Re-running itself with `Platform.resolvedExecutable` or `Platform.executable` and the program's own arguments | runs the program again            | runs `dart` with those arguments: `dart --child` exits 64                                                       |
| Re-running itself with `Platform.resolvedExecutable` and `Platform.script`                                    | works                             | works                                                                                                           |
| Stack traces                                                                                                  | `file:line`                       | `file:line:column`; same frames                                                                                 |
| `RUNFILES_DIR` in the environment                                                                             | not set by the launcher           | set by the launcher                                                                                             |
| `dart:ffi`, `HOME`, no `RULES_DART_*` leak                                                                    | as run                            | same                                                                                                            |
| `assert`s, `dart.vm.product`                                                                                  | off, true                         | off, true                                                                                                       |
| A terminal: `stdin.hasTerminal`, echo, line input, escape sequences, partial lines                            | as run                            | same (under a pty)                                                                                              |
| Ctrl-C                                                                                                        | the program's                     | reaches the launcher and the VM; the launcher waits for the VM and returns its status (#139)                    |
| SIGTERM, SIGHUP to the launcher                                                                               | the program's                     | forwarded to the VM; no orphan (#139). Windows: a kill-on-close Job Object ends the VM with the launcher (#164) |
| CPU-bound run, 1.8 s mix of loops, sort, maps, recursion (T1 host)                                            | 1.85 s wall, 62 MB peak           | 1.70-1.86 s wall, 89 MB peak (loops and sort faster, recursion warm-up slower)                                  |
| Startup, hello                                                                                                | 4 ms                              | 112 ms (the VM's own start; the launcher adds about 4 ms)                                                       |
| Startup, 2,000-library program                                                                                | 8 ms                              | 1.03 s                                                                                                          |
| `dart:mirrors`                                                                                                | the build is refused (link check) | builds and runs                                                                                                 |
| `split_debug_info = True`, a `dart_compile_flags` entry other than `-D`                                       | builds                            | analysis fails; use `compile_mode = "exe"`                                                                      |
| `launcher = False` on an `auto` binary                                                                        | n/a                               | ignored: the launcher is always there (tested)                                                                  |
| `DefaultInfo.files`                                                                                           | the executable                    | the launcher only                                                                                               |
| Copying the output out of `bazel-bin` (`pkg_tar`, an image, `dist/`)                                          | self-contained                    | not self-contained: needs the `.dill`, its JSON and the SDK; run alone, the launcher says so and names the file |
| `platform_data` cross-compile                                                                                 | an executable for the target      | a launcher for the target (ELF header checked) next to the `.dill`                                              |
| `genrule` tools, `cfg = "exec"`                                                                               | `exe`                             | `exe` (unchanged)                                                                                               |
| `-c opt`                                                                                                      | `exe`                             | `exe`, identical                                                                                                |

Package or ship from `-c opt`, or from a target with `compile_mode = "exe"`; a
fastbuild kernel is for running in the workspace.

## Measured

Generated 2,000-library tier (500k lines), `bench run
--flows=dart.bin_auto_kernel.body.rules` with paired arms, a leaf body edit and a warm
server:

```
bench run --flows=dart.bin_auto_kernel.body.rules --runs=7 --scratch=DIR \
  --arm=kernel: --arm=exe:--@rules_dart//dart:auto_binary_mode=exe
```

| Arm                            | Median of 7 edits | Range       |
| ------------------------------ | ----------------- | ----------- |
| `exe` (`auto_binary_mode=exe`) | 6.80 s            | 6.27-7.44 s |
| `kernel` (the default)         | 0.66 s            | 0.56-0.78 s |

The paired ratio (geometric mean over 7 pairs, order alternating) is 0.094x
(0.08-0.11): 6.8 s to 0.66 s. Xeon, Bazel 9.3.0, Dart 3.14.2,
`--jobs=12`, 22 GB cap; the host load ran 10-14 during the runs.

Running the program: the native `exe` starts in 8 ms; the 2,000-library
`.dill` takes 1.03 s under `dart` to load, which is the VM-start cost named
above. A small program (hello) starts in 4 ms as an `exe` and 112 ms through
the kernel launcher.

Edit and run together, on the same program: the `exe` is 6.80 s to build plus
8 ms to start, 6.81 s; the kernel is 0.66 s to build plus 1.03 s to load, 1.69 s.
For a program that runs once per edit the kernel is four times faster end to
end; for one that runs many times per edit, the load is paid each time.

The nightly flow for the `auto` binary is `dart.bin_auto_kernel.body.rules`
(the old `dart.bin_auto.body.rules` series, an `exe`, ends at the flip);
`dart.bin_exe_link.body.rules` keeps the `exe` series going.

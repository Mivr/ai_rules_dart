# The dev edit loop for binaries

A `dart_binary` that compiles to a native `exe` recompiles the whole program
after any edit: about 14.5 s on a 2,000-library closure, whatever the size of
the edit. The same program as a linked kernel (`compile_mode = "kernel"`)
recompiles only the edited library's module and relinks: under 1 s. A
production build still wants the `exe`.

`compile_mode = "auto"` lets one BUILD file serve both.

## Recipe

1. Declare the binary once, with `auto`. A repo with a binary macro puts it
   there:

   ```starlark
   dart_binary(
       name = "app",
       main = "bin/app.dart",
       compile_mode = "auto",
       launcher = True,  # a kernel-resolved binary stays `bazel run`-able
   )
   ```

2. Each developer opts in, in `.bazelrc.user` (not checked in):

   ```
   build --@rules_dart//dart:auto_binary_mode=kernel
   ```

   The setting defaults to `exe`, so CI and anyone without the line get the
   native executable.

3. `bazel build //:app` and `bazel run //:app` now use the kernel, except
   under `-c opt`, which keeps the `exe`. `bazel build -c opt //:app` is the
   release build whatever `.bazelrc.user` says.

The edit-loop flags (`--watchfs`, test aspects) are a separate preset, owned by
the `dart/dev.bazelrc` work (DEV-06); use it next to this setting.

## What changes and what does not

- The output is `app.dill` behind the launcher (kernel) or `app` (exe); the
  resolved mode is also `DartCompileInfo.compile_mode`. Do not use `auto` for a
  binary another rule runs by its `.dill` or native name.
- The kernel mode's refusals apply to a kernel-resolved binary: it fails at
  analysis, naming the reason, for a shape the modules cannot take
  (see ADR 0005). `split_debug_info` and `link_modules` apply to the
  exe-resolved one only.
- A run starts the VM on the kernel: it adds about 0.95 s of VM start and
  kernel load to every `bazel run` (measured below).

## Measured

Generated 2,000-library tier (500k lines), `bench run
--flows=dart.bin_auto.body.rules` with paired arms, a leaf body edit and a warm
server (see the PR for host, load and the table):

```
bench run --flows=dart.bin_auto.body.rules --runs=5 --scratch=DIR \
  --arm=exe: --arm=kernel:--@rules_dart//dart:auto_binary_mode=kernel
```

| Arm                                  | Median of 5 edits | Range         |
| ------------------------------------ | ----------------- | ------------- |
| `exe` (default)                      | 14.5 s            | 13.9-15.0 s   |
| `kernel` (`auto_binary_mode=kernel`) | 0.854 s           | 0.756-0.937 s |

The paired ratio (geometric mean over 5 pairs, order alternating) is 0.058x
(0.052-0.063): 14.5 s to 0.85 s. Xeon rbe-0fa1de, Bazel 9.3.0, Dart 3.13.5,
`--jobs=12 --local_resources=cpu=12 --local_resources=memory=20000`; the host
load ran 10-22 during the runs, with other users' Bazel servers present.

Running the program: the native `exe` starts in 8 ms; the 2,000-library `.dill`
takes 0.92-0.94 s under `dart` (five runs) to load, which is the VM-start cost
named above.

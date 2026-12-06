---
status: accepted
unenforceable: "No registered gate metric checks which compile modes exist or that kernel builds are modular; the dart_binary and kernel unit tests pin them"
---

# 0005. Compilation modes, modular kernels and the reproducible two-step VM compile

Source: `docs/ARCHITECTURE.md`, Design Decision 3 and Dart Compilation Model;
`ai-docs/performance/decisions.md` ("Modular at library granularity",
"Reproducibility is a hard requirement").

## Context

Dart compiles one program several ways: a native executable, an AOT or app-JIT
snapshot, a kernel, JavaScript and WebAssembly. A test or kernel-mode binary
recompiling its whole closure on every edit is slow, and a compiled program
embeds library URIs, so compiling from a sandbox path makes the output depend
on where it was built.

## Decision

- `dart_binary` compiles with `dart compile exe` by default, or as
  `aot-snapshot`, `kernel` or `jit-snapshot`; `dart_js_binary` and
  `dart_wasm_binary` compile for the web.
- `dart_test` and `dart_binary(compile_mode = "kernel")` compile as modules:
  each library's `.kmod`/`.koutline` is built once and only the reachable
  modules are linked. There is no fallback: defines, `-D` compile flags and
  code assets ride the modules, and a shape they cannot take fails at
  analysis (amended by T27; `dart_binary.modular_kernel = False` remains for
  the rule set's own tools, and `//dart:modular_kernel` is gone). Modules are compiled against the JIT platform, so
  `exe` and `aot-snapshot` use them unless a target sets `link_modules =
False` (default `True`, changed from `False` by DEV-11b, which cut a linked exe edit from
  14.5 s to 7.5 s) or the build sets `--@rules_dart//dart:link_modules=false`;
  then they take the source path whatever `modular_kernel` says. At SDK 3.13.5 a module compile has no AOT target, so
  conditional imports and `dart.library.*` constants keep the JIT answers.
  Probed at that SDK, over every `dart.library.*` key: only
  `dart.library.mirrors` differs (true on the JIT VM, false in AOT), and
  `dart.vm.product` differs only for a module compiled with it false, which
  only `dart_test` does. A linking target is linked when eligible (and
  `dart.vm.product` is true, not `dbg`), and runs one validation action that
  refuses a closure importing `dart:mirrors` or naming `dart.library.mirrors`
  as an `if` key or a `bool.fromEnvironment` name, with `path:line`. The
  default stays the source path. Revisit at the next SDK pin.
- `dart_binary(compile_mode = "auto")` picks the mode from the build: `kernel`
  when `--@rules_dart//dart:auto_binary_mode` is `kernel` and the Bazel
  compilation mode is not `opt`, `exe` otherwise. The setting defaulted to
  `exe` until the flip to `kernel` (DEV-41b), so only an `auto` binary changed;
  a binary that does not say `auto` is untouched (see `docs/dev-loop.md`).
  The kernel path is the same linked per-library kernel as above, so a body
  edit recompiles one module; the native `exe` stays for `-c opt`. The
  resolved mode names the output and decides which refusals apply, and
  `launcher = True` gives a kernel-resolved binary a native entry for
  `bazel run`.
- The other VM modes compile in two actions: the front end (`gen_kernel`)
  produces a kernel, and `dart compile` turns it into the requested output.
  The front end reads sources through a file system rooted at
  `ctx.bin_dir.path` and the exec root (`--filesystem-scheme
org-dartlang-root`), so no output names the sandbox or output base.

## Alternatives ruled out

- Whole-program compilation for every test, which recompiles the closure on
  every edit.
- Modules at package granularity with drop-and-retry of failing files,
  measured slower and larger in `ai-docs/performance/decisions.md`.
- Passing `dart compile` a source path, which names the entrypoint by its
  absolute `file:///` path and makes the output depend on the build directory.

## Consequences

- A front-end define or flag must reach the front-end action, not the
  `dart compile` step that consumes its kernel.
- The front end passes what `dart compile` would: the product or JIT platform
  dill and the matching `dart.vm.product` (`true` for `kernel`, `exe` and
  `aot-snapshot`; `false` for `jit-snapshot` and for `dart_test`, which runs on
  the non-product VM as `dart test` does).
- Builds must stay reproducible across sandboxes and output bases; a change
  that lets a path leak into compiled output breaks that requirement.

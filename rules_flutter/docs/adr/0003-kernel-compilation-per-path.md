---
status: accepted
unenforceable: "No registered metric measures which kernel path a target takes."
---

# 0003. Modular test closures with fallback; apps gate modular compiles

## Decision

A `flutter_test` closure compiles each `DartInfo` dependency once, into a
`<name>.flutter.kmod` module, and links the modules. The aspect is
`flutter_kernel_module_aspect`
(`flutter/private/flutter_kernel_module.bzl:1-14`). When the closure is not
eligible, the test falls back to one whole-program compile
(`flutter/private/flutter_test.bzl:209-240`). Eligibility needs an enabled mode,
modular dependencies, consistent packages, no code assets, no
duplicate source and the same SDK (the test's own defines are the configuration
of its `deps`, so they do not count)
(`flutter/private/flutter_kernel_module.bzl:1135-1147`).

An application compiles its kernel through `flutter_compile_kernel`
(`flutter/private/common.bzl:979`). The standalone `flutter_kernel_target` and
`flutter_aot_target` call the same function. The modular path is taken only for
a non-AOT, non-profile compile with no native-assets manifest, recorded uses or
extra frontend flags (`_use_modular_kernel` in `flutter/private/common.bzl`);
defines, the flavor and `dart_defines` are the configuration of the `deps`, so
they keep the modular path. A registrant or staged agent is allowed only
for a debug `flutter_kernel_target` (no asset bundle) whose closure holds the
registrant twin of the SDK `flutter` module: the entry module then compiles the
agent, the native agent and the registrant under their constant URIs, and the
link swaps the twin in for the plain module (`swap_flutter_registrant_twin`).
The entry module also compiles a generated `registrant_lookup.dart` that imports
`package:flutter/src/dart_plugin_registrant.dart`, the library the engine reads
the registrant's URI from before `main()`. Nothing else imports it, and the link
keeps only the kernels the entry's imports reach, so without that import the
engine finds no registrant and the app runs with no plugins and no debug agent.
Every other compile is whole-program, among them any define (attribute or
global), AOT, profile, web, a closure with no twin, and `flutter_application`
that is not a plain debug build (see below).

A debug application compiles modular by default. The private flag
`//flutter/private:debug_modular_app` (default on, outside the documented
surface) controls it; the opt-out is
`--@rules_flutter//flutter/private:debug_modular_app=false`, which keeps the
whole-program compile exactly. #421 had turned the default off because the
linked kernel of a modular debug app failed to load in the VM
(`Invalid kernel binary: Contains at least two source entries that do not
agree`, `org-dartlang-sdk:///flutter/third_party/dart/sdk/lib/core/map.dart`):
the module strip emptied the text of the SDK source entries while the link kept
the platform dill's copies. rules_dart fixed the strip in #422, and the default
is back. `e2e/linux_example` runs a linked modular debug kernel through the SDK
`dart` VM so a regression fails on Linux CI. With the flag on, the warm
frontend_server worker route (`//flutter:incremental_kernel`) is not used. The
owner had chosen edit-time speed over clean-build cost on 2026-11-14: in the
iOS A/B an app-file edit ran at 0.39x and a body edit at 0.94x of the
whole-program wall time, a clean build at 1.81x. With the flag on, a
debug non-AOT `flutter_application` with no define of any kind
(attribute, global, define file, flavor), no native asset, no recorded use and
no widget-creation tracking links per-package modules like the debug
`flutter_kernel_target`: the module aspect on its `deps` registers nothing
unless the flag is on in a debug build, so every other application keeps its
single `FlutterKernelCompile`. The application's aspect names its outputs with
an `.app_debug` stem, so a library an application and a `flutter_test` (or
`flutter_kernel_target`) both reach in one debug configuration gets two module
sets with distinct paths instead of conflicting actions. The native-asset
condition reads the resolved asset list, not the always-present manifest file.
The aspect lives in `flutter/private/flutter_kernel_module.bzl` and the
selection in `flutter/private/common.bzl`.

A custom kernel built from `flutter_modular_test_kernel` or
`flutter_modular_app_kernel` has no fallback and fails instead
(`flutter/private/flutter_kernel_module.bzl:1302-1333`).

## Alternatives ruled out

- **Whole-program compiles for every test.** Each test binary recompiles every
  dependency. The `.flutter.kmod` split exists to avoid that.
- **Modular compiles for applications in every mode.** AOT, profile, registrant,
  native assets, defines and recorded uses need the whole-program inputs. The
  gate in `flutter/private/common.bzl:892-900` keeps them out of the modular
  path.
- **A silent fallback in custom kernels.** A user who wrote a custom kernel
  would get a different compile without being told. Failing is the chosen
  behaviour.

## Consequence

A new kernel input such as a define, a registrant or a native asset must be
added to the eligibility conditions in both
`flutter/private/flutter_kernel_module.bzl` and `flutter/private/common.bzl`. An
input that is missing from them takes the modular path without the input.

## Amendment (T27): one debug path

A debug kernel is always modules and a link, for `flutter_test`, debug
`flutter_application`, `flutter_kernel_target` and debug
`flutter_aot_target` alike. The private flag
`//flutter/private:debug_modular_app`, `//flutter:incremental_kernel`, its
`incr_fkc_worker` and `//flutter:dev_incremental_serialization` are deleted.
The native-assets manifest rides the entry module, `--track-widget-creation`
is a module configuration, and a shape that cannot be modular (another
front-end flag, a registrant whose closure has no twin, a dependency without
a module, a Flutter toolchain whose Dart SDK has no module compiler) fails at
analysis, naming the target and the reason. A program whose closure holds no
`flutter` package stages no debug agent, which imports `flutter`. AOT,
profile and release keep the whole-program compile.

## Amendment: app and test modules stay apart

A debug `flutter_application` and a `flutter_test` compile separate kernel
modules for the same library. That is by design (decided in #198). The
application names its outputs with the `.app_debug` stem
(`name + ".app_debug"`, plus `.tracked` when widget-creation tracking is on);
the test aspect uses `name + ".flutter"`. The modules cannot be shared, for
three reasons:

- With `track_widget_creation = True`, the default, the application passes
  `--track-widget-creation` and the test aspect does not, so the compiler flags
  differ.
- Under default flags the tests build in `fastbuild` and the application in
  `dbg`. The configurations differ, so every output path differs. Running the
  tests with `-c dbg` removes this difference only; the other two remain.
- The application compiles with `record_env = True`, which adds
  `--output-env-record` and the `.env` and `.unused_inputs` outputs. The test
  aspect records nothing.

Rejected: share the stem when `track_widget_creation = False`. Every
`flutter_test` compile would gain the env outputs and the flag, all test action
keys would change, and the action-conflict guard that the distinct stems
provide would be weaker. The cost of the isolation is that a library compiles
once for the application and once for the tests.

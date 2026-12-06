"""Public utility functions for Dart rules.

Re-exports commonly needed helpers for package resolution, source collection,
library root derivation, `package_config.json` generation, and source
co-location. These are used by both rules_dart and rules_flutter.
"""

load(
    "//dart:providers.bzl",
    _DartKernelInfo = "DartKernelInfo",
)
load(
    "//dart/private:build_hooks.bzl",
    _APPLE_HOOK_OSES = "APPLE_HOOK_OSES",
    _BUILD_HOOK_ATTRS = "BUILD_HOOK_ATTRS",
    _BUILD_HOOK_FRAGMENTS = "BUILD_HOOK_FRAGMENTS",
    _HOOK_TARGET_ATTRS = "HOOK_TARGET_ATTRS",
    _NATIVE_ASSETS_APP_ATTRS = "NATIVE_ASSETS_APP_ATTRS",
    _declare_hooks = "declare_hooks",
    _hook_target = "hook_target",
    _native_assets_manifest = "native_assets_manifest",
    _register_hook_actions = "register_hook_actions",
)
load(
    "//dart/private:build_settings.bzl",
    _DartDefinesInfo = "DartDefinesInfo",
    _EXECUTABLE_DEFINES_ATTRS = "EXECUTABLE_DEFINES_ATTRS",
    _EXECUTABLE_DEFINES_FILE_SETTING = "EXECUTABLE_DEFINES_FILE_SETTING",
    _EXECUTABLE_DEFINES_SETTING = "EXECUTABLE_DEFINES_SETTING",
    _canonical_dart_defines = "canonical_dart_defines",
    _executable_dart_defines = "executable_dart_defines",
    _executable_defines_settings = "executable_defines_settings",
    _executable_defines_transition = "executable_defines_transition",
    _native_defines_reset = "native_defines_reset",
)
load(
    "//dart/private:common.bzl",
    _KERNEL_FILESYSTEM_SCHEME = "KERNEL_FILESYSTEM_SCHEME",
    _STABLE_SCHEME = "STABLE_SCHEME",
    _collect_native_assets = "collect_native_assets",
    _collect_packages = "collect_packages",
    _collect_transitive_resources = "collect_transitive_resources",
    _collect_transitive_srcs = "collect_transitive_srcs",
    _generate_package_config = "generate_package_config",
    _generate_package_config_content = "generate_package_config_content",
    _generate_stable_package_config = "generate_stable_package_config",
    _hook_errors = "hook_errors",
    _kernel_uri = "kernel_uri",
    _owned_package_records = "owned_package_records",
    _runfiles_path = "runfiles_path",
    _stable_entry_path = "stable_entry_path",
    _stable_path = "stable_path",
)
load(
    "//dart/private:dart_info.bzl",
    _dart_analyzable_info = "dart_analyzable_info",
    _dart_analyzable_info_with_package = "dart_analyzable_info_with_package",
    _dart_info = "dart_info",
    _dart_info_multi = "dart_info_multi",
    _dart_info_no_package = "dart_info_no_package",
)
load(
    "//dart/private:dart_info_params.bzl",
    _dart_package_identity = "dart_package_identity",
)
load(
    "//dart/private:dart_kernel.bzl",
    _BIG_MODULE_MIN_SOURCES = "BIG_MODULE_MIN_SOURCES",
    _KEEP_MODULE_MIN_SOURCES = "KEEP_MODULE_MIN_SOURCES",
    _KERNEL_MODULE_ATTRS = "KERNEL_MODULE_ATTRS",
    _MODULAR_KERNEL_ATTRS = "MODULAR_KERNEL_ATTRS",
    _MODULAR_KERNEL_TOOLCHAINS = "MODULAR_KERNEL_TOOLCHAINS",
    _add_library_digest_args = "add_library_digest_args",
    _add_module_source_args = "add_module_source_args",
    _dart_kernel_module_aspect = "dart_kernel_module_aspect",
    _declare_library_digests = "declare_library_digests",
    _dep_kernels_or_none = "dep_kernels_or_none",
    _dep_library_digests = "dep_library_digests",
    _duplicated_source = "duplicated_source",
    _duplicated_source_message = "duplicated_source_message",
    _duplicated_source_owners = "duplicated_source_owners",
    _entry_source_uri = "entry_source_uri",
    _entry_sources = "entry_sources",
    _find_kernel_module_tools = "find_kernel_module_tools",
    _first_per_package = "first_per_package",
    _global_dart_defines = "global_dart_defines",
    _has_cross_pkg_cycle = "has_cross_pkg_cycle",
    _kernel_keep_args = "kernel_keep_args",
    _kernel_link_action = "kernel_link_action",
    _kernel_mnemonic = "kernel_mnemonic",
    _kernel_module_action = "kernel_module_action",
    _kernel_package_config = "kernel_package_config",
    _kernel_packages_consistent = "kernel_packages_consistent",
    _kernel_tools_for = "kernel_tools_for",
    _library_kernel_info = "library_kernel_info",
    _library_module_source = "library_module_source",
    _library_source_uri = "library_source_uri",
    _modular_executable_kernel = "modular_executable_kernel",
    _modular_executable_tools = "modular_executable_tools",
    _multi_root_uri = "multi_root_uri",
    _no_kernel_module = "no_kernel_module",
    _package_of_source = "package_of_source",
    _shared_source_scan_needed = "shared_source_scan_needed",
)
load(
    "//dart/private:dart_library.bzl",
    _derive_lib_root = "derive_lib_root",
    _derive_package_name = "derive_package_name",
)
load(
    "//dart/private:dart_link_hook.bzl",
    _dart_link_hook_actions = "dart_link_hook_actions",
    _link_hook_runner_attr = "link_hook_runner_attr",
    _parse_data_asset_ids = "parse_data_asset_ids",
)
load(
    "//dart/private:dart_test.bzl",
    _dart_test_kernel = "dart_test_kernel",
)
load(
    "//dart/private:dart_test_runner.bzl",
    _dart_test_package = "dart_test_package",
    _dart_test_runner_main = "dart_test_runner_main",
    _dart_test_runner_snapshot = "dart_test_runner_snapshot",
)
load(
    "//dart/private:download.bzl",
    _pinned_download = "pinned_download",
    _pinned_download_and_extract = "pinned_download_and_extract",
)
load(
    "//dart/private:entry_point.bzl",
    _entry_point_library = "entry_point_library",
    _entry_sources_from_library = "entry_sources_from_library",
)
load(
    "//dart/private:kernel_library_state.bzl",
    _add_package_records = "add_package_records",
)
load(
    "//dart/private:kernel_params.bzl",
    _kernel_compile_settings = "kernel_compile_settings",
    _kernel_module_inputs = "kernel_module_inputs",
    _kernel_module_options = "kernel_module_options",
    _kernel_module_outputs = "kernel_module_outputs",
    _library_kernel_options = "library_kernel_options",
    _library_kernel_sources = "library_kernel_sources",
)
load(
    "//dart/private:source_set.bzl",
    _COPY_TO_DIRECTORY_TOOLCHAINS = "COPY_TO_DIRECTORY_TOOLCHAINS",
    _colocate_entrypoint = "colocate_entrypoint",
    _colocate_packages = "colocate_packages",
)

visibility("public")

# Build a `DartInfo` from what a target contributes itself, merging every
# dependency's closure internally. Any rule set that wraps Dart libraries should
# construct through this rather than calling `DartInfo(...)`: a field added to
# the provider is then a change here and nowhere else, and no caller can silence
# a missing field by declaring it empty and dropping its dependencies' values.
# Reading stays direct — `DartInfo` is indexed off targets as before.
dart_info = _dart_info

# The multi-package sibling of `dart_info()`, for one `dart_library` that owns
# several packages at once (a library merged over a pub dependency cycle).
# Takes the members' records rather than the facts they were built from.
dart_info_multi = _dart_info_multi

# The package a target contributes, shared by `dart_info()` and
# `dart_analyzable_info_with_package()` so the two cannot disagree about what
# a package is.
dart_package_identity = _dart_package_identity

# The other constructor, for a target that ships no Dart package at all and
# provides `DartInfo` only to satisfy a `deps` attribute that requires one (a
# font-only target, a facade grouping other libraries). Takes `deps` and nothing
# else: with no package there is no `package_name`, no `lib_root`, no sources,
# and no code assets to declare, and the signature says so.
dart_info_no_package = _dart_info_no_package

# For an executable rule — a binary, a test — whose entrypoint belongs to no
# package's `lib/` and so can appear in no `DartInfo`. Returns the wrapper
# the `dart_analyze` aspect and `dart_fix` read, nesting a `dart_info_no_package()`
# closure beside those sources. Deliberately not what an executable returns for
# `deps` to see: `deps` requires `DartInfo`, and a binary is not a dependency.
dart_analyzable_info = _dart_analyzable_info

# The same wrapper for an executable that *also* contributes a package — a
# downstream test rule whose `srcs` are its package's `lib/` files plus an
# entrypoint outside them. Routes the package through [dart_info], so the
# target's own `package:<self>/…` imports resolve under the `dart_analyze`
# aspect rather than reporting `uri_does_not_exist`. The source split is the
# thing to get right: `srcs` stays the package-less entrypoint, `package_srcs`
# the package's own files.
dart_analyzable_info_with_package = _dart_analyzable_info_with_package

collect_packages = _collect_packages

# Every `DartPackageInfo` record the target itself contributes: one for most
# targets, one per member for a merged multi-package target, none for a facade.
# Prefer this over matching `package_name`/`lib_root` by hand, so producers
# that predate the field keep working.
owned_package_records = _owned_package_records

# Returns a depset[File]; pass it to action inputs / runfiles directly and
# flatten (once) only where per-file paths are inspected.
collect_transitive_srcs = _collect_transitive_srcs

# The sibling of [collect_transitive_srcs], for the non-Dart files a package
# ships in `lib/`. For consumers that stage a package whole — a bundler reading
# a dependency's files — rather than for producers, which get the same merge
# from [dart_info] without having to know the field exists.
collect_transitive_resources = _collect_transitive_resources

# The exec-root-relative package_config generator: resolves each package's
# actual exec-root location from its source Files and computes `rootUri` as a
# path relative to the config file. (Distinct from `generate_package_config_content`,
# which is the simpler prefix-based variant for static staging-directory layouts.)
generate_package_config = _generate_package_config

generate_package_config_content = _generate_package_config_content
runfiles_path = _runfiles_path
derive_lib_root = _derive_lib_root
derive_package_name = _derive_package_name

# Stable multi-root URI helpers (`<scheme>:///<short_path>`).
STABLE_SCHEME = _STABLE_SCHEME
KERNEL_FILESYSTEM_SCHEME = _KERNEL_FILESYSTEM_SCHEME
kernel_uri = _kernel_uri
stable_path = _stable_path
stable_entry_path = _stable_entry_path
generate_stable_package_config = _generate_stable_package_config

# Modular kernel compilation and linking (`dart/private/dart_kernel.bzl`,
# with parameter objects from `dart/private/kernel_params.bzl`).
DartKernelInfo = _DartKernelInfo
KERNEL_MODULE_ATTRS = _KERNEL_MODULE_ATTRS
MODULAR_KERNEL_ATTRS = _MODULAR_KERNEL_ATTRS
MODULAR_KERNEL_TOOLCHAINS = _MODULAR_KERNEL_TOOLCHAINS
kernel_compile_settings = _kernel_compile_settings
kernel_module_inputs = _kernel_module_inputs
kernel_module_options = _kernel_module_options
kernel_module_outputs = _kernel_module_outputs
library_kernel_sources = _library_kernel_sources
library_kernel_options = _library_kernel_options
dart_kernel_module_aspect = _dart_kernel_module_aspect
find_kernel_module_tools = _find_kernel_module_tools
kernel_tools_for = _kernel_tools_for
dep_kernels_or_none = _dep_kernels_or_none
no_kernel_module = _no_kernel_module
kernel_module_action = _kernel_module_action
kernel_link_action = _kernel_link_action
library_kernel_info = _library_kernel_info
modular_executable_kernel = _modular_executable_kernel
modular_executable_tools = _modular_executable_tools
multi_root_uri = _multi_root_uri
entry_source_uri = _entry_source_uri
library_source_uri = _library_source_uri
library_module_source = _library_module_source
add_module_source_args = _add_module_source_args
BIG_MODULE_MIN_SOURCES = _BIG_MODULE_MIN_SOURCES
KEEP_MODULE_MIN_SOURCES = _KEEP_MODULE_MIN_SOURCES
kernel_keep_args = _kernel_keep_args
kernel_mnemonic = _kernel_mnemonic
entry_sources = _entry_sources
kernel_package_config = _kernel_package_config
kernel_packages_consistent = _kernel_packages_consistent

# Adds a module's `(own_records, transitive)` package records to a module
# compiler request as `--record name|lib_root|language_version` arguments,
# expanded when the action runs. The compiler writes the module's
# `package_config.json` from them, keeping the first record of each name, so
# analysis neither flattens the closure nor formats its config.
add_package_records = _add_package_records
first_per_package = _first_per_package
duplicated_source = _duplicated_source
duplicated_source_message = _duplicated_source_message
duplicated_source_owners = _duplicated_source_owners

# Whether a program has to run `duplicated_source_owners` over its expanded
# closure: False when the closure facts of its dependencies show that no
# source can have two owners, which spares a program with a clean closure the
# walk.
shared_source_scan_needed = _shared_source_scan_needed

# Per-library outline digests (`DartKernelInfo.library_digests`): a module
# declares and writes one per source, and a dependant that writes an
# unused-inputs list takes its direct dependencies' digests as inputs and
# names the digest of each library it did not use, so an edit to the outline
# of one library reruns only the dependants that use it.
declare_library_digests = _declare_library_digests
dep_library_digests = _dep_library_digests
add_library_digest_args = _add_library_digest_args

# The `main` an executable takes from a library in its `deps` (see `entry_point.bzl`).
entry_point_library = _entry_point_library
entry_sources_from_library = _entry_sources_from_library
has_cross_pkg_cycle = _has_cross_pkg_cycle
package_of_source = _package_of_source
global_dart_defines = _global_dart_defines

# An executable's own environment as configuration: the private settings its
# `deps` edge writes, the provider of a defines file, the reset for edges that
# leave Dart for native code, and the helpers that read and write them.
DartDefinesInfo = _DartDefinesInfo
EXECUTABLE_DEFINES_ATTRS = _EXECUTABLE_DEFINES_ATTRS
EXECUTABLE_DEFINES_SETTING = _EXECUTABLE_DEFINES_SETTING
EXECUTABLE_DEFINES_FILE_SETTING = _EXECUTABLE_DEFINES_FILE_SETTING
canonical_dart_defines = _canonical_dart_defines
executable_dart_defines = _executable_dart_defines
executable_defines_settings = _executable_defines_settings
executable_defines_transition = _executable_defines_transition
native_defines_reset = _native_defines_reset

# Directory assembly: copy a package whose hand-written and generated files
# straddle the source tree and `bazel-out` into one tree-artifact directory, for
# a rule that needs one real `rootUri` per package. rules_dart's own executables
# no longer copy (their multi-root compile resolves such a package in place), so
# this is a copy per call. Any rule calling `colocate_packages`/
# `colocate_entrypoint` must declare `COPY_TO_DIRECTORY_TOOLCHAINS` in its
# `toolchains`.
colocate_packages = _colocate_packages
colocate_entrypoint = _colocate_entrypoint
COPY_TO_DIRECTORY_TOOLCHAINS = _COPY_TO_DIRECTORY_TOOLCHAINS

# Run link hooks from inside another rule, for one that compiles its own kernel
# and so cannot depend on a `dart_link_hook` target without a cycle. The rule
# declares the `//dart:exec_tools_toolchain_type` toolchain and merges
# `link_hook_runner_attr()` into its `attrs`.
dart_link_hook_actions = _dart_link_hook_actions
link_hook_runner_attr = _link_hook_runner_attr
parse_data_asset_ids = _parse_data_asset_ids

# Test-runner rules and pinned-download helpers that generated pub spoke
# repositories and other module's repository rules load from here.
dart_test_kernel = _dart_test_kernel
dart_test_package = _dart_test_package
dart_test_runner_main = _dart_test_runner_main
dart_test_runner_snapshot = _dart_test_runner_snapshot
pinned_download = _pinned_download
pinned_download_and_extract = _pinned_download_and_extract

# Build hooks of a library a rule set builds itself, as `dart_library` runs
# them: merge `BUILD_HOOK_ATTRS` into the rule's `attrs`,
# `//dart:exec_tools_toolchain_type` into its `toolchains` and
# `BUILD_HOOK_FRAGMENTS` into its `fragments`; call `declare_hooks` before
# `dart_info(hooks = ...)` and `register_hook_actions` after it.
BUILD_HOOK_ATTRS = _BUILD_HOOK_ATTRS
BUILD_HOOK_FRAGMENTS = _BUILD_HOOK_FRAGMENTS
declare_hooks = _declare_hooks
register_hook_actions = _register_hook_actions

# The native-assets manifest of an app: `native_assets_manifest` over
# `DartInfo.transitive_native_assets`, in a rule with `NATIVE_ASSETS_APP_ATTRS`
# and the exec tools toolchain. `hook_target` names the target a rule with
# `HOOK_TARGET_ATTRS` builds for.
HOOK_TARGET_ATTRS = _HOOK_TARGET_ATTRS

# The `hook_target` OSes build hooks do not run for yet (their actions fail,
# naming the package); goes when build hooks are proven on macOS CI.
APPLE_HOOK_OSES = _APPLE_HOOK_OSES
NATIVE_ASSETS_APP_ATTRS = _NATIVE_ASSETS_APP_ATTRS
hook_target = _hook_target
native_assets_manifest = _native_assets_manifest

# The closure's native-asset files (`DartInfo.transitive_native_assets` of
# `deps`), and the error for a closure reaching a package whose build hook
# cannot run (a member of a merged pub dependency cycle), or None.
collect_native_assets = _collect_native_assets
hook_errors = _hook_errors

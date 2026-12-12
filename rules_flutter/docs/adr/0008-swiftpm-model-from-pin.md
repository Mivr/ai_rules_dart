---
status: accepted
unenforceable: "Which tool supplies each model field, and how an overlap is detected, are checked by the slices' tests, not by a metric."
---

# 0008. The SwiftPM graph comes from a pin step and a checked-in model

## Decision

1. **Graph source: B.** A pin step (`bazel run //:swiftpm_pin`) has SwiftPM itself evaluate the
   manifests once (`swift package resolve`, `dump-package`, `describe --type json`,
   `show-dependencies --format json`) and writes `swiftpm_model.json`, checked in. A build reads the
   file; it runs no `swift` and no manifest. This is ADR 0007's rule (read the plugin's own manifest,
   pin the fetch) with the evaluation done by the tool that defines the language. Both `dump-package`
   and `describe` are needed: `dump-package` has the settings, the dependency conditions, binary
   `url`/`checksum` and no source list; `describe` has the source list and the module type and no
   settings and no conditions (measured: [swiftpm-model.md](../swiftpm-model.md)).
2. **Two model files.** `swiftpm_model.json` beside the unchanged `apple_model.json`. Both on one hub
   is stock mixed mode and is not an error.
3. **Split as stock.** A plugin with a `Package.swift` for the platform goes to SwiftPM, also when it has
   a podspec; every other plugin with a podspec goes to pods. Flutter 3.44.8, 3.47.7 and 3.50.1 all set
   `useCocoapods = swiftPackageCount < totalCount` in SwiftPM mode.
4. **The same library through both models** is detected by source identity, not by name: each entry is
   reduced to a normalised repository URL (lower-case host, no scheme, no `.git`, no trailing `/`); a
   pod's from `source.git` in `apple_model.json`, a package's from its `source.url`. Equal keys are one
   SDK and an error that names both entries, their model files, the key and the fix. A pod without a git
   source (an `http` archive), or any case where a key cannot be computed, is linked by an explicit
   `sdk_aliases` map in `swiftpm_model.json` (`{"<package identity>": ["<pod>", ...]}`), empty by
   default and filled by the pin from a small table in the repository, each row verified by a
   fixture. Where neither works the build does not fail: the pin warns and the model records
   `overlap_unchecked` (pods that could not be compared). A model that holds a plugin stock would give
   to the other model is an error naming the plugin, the model and the fix.
5. **Staleness on Linux.** `--check` hashes each manifest, `Package.resolved` and the declared host
   inputs, compares them with the model's `inputs`, and evaluates nothing; no Swift toolchain needed.
6. **Binary targets and resources are in the first usable version.** The first slice that builds
   `firebase_core` in an app is slice 6 and needs resources (5), not binary targets (4).
7. **`swift_package_*` stays.** The model path is opt-in through model labels; no deprecation now.
8. **Proof** is a comparison against stock `flutter build ios` of the `e2e/ios_spm` app (#230), not
   only the matrix.

## What the measurements decided

The Starlark parser (`flutter/private/swiftpm_*.bzl`) accepts **4 of the 20** package manifests the
matrix's plugins reach (strict entry point), so A is not first; the model is. 13 of the 16 refusals are
one missing translation (`resources` 11, `defaultLocalization` 2) and are not a reason for B by
themselves. The reason is three manifests that cannot be read without evaluating them, one of which
(`firebase-ios-sdk`, package traits through a variable) is what `firebase_core` needs, and
`permission_handler_apple`, whose manifest reads the host app. Section "Slices" of the design page
orders the work by the counts. If the parser had accepted most manifests, the model would have been the
escape hatch behind parser changes; it did not.

## Alternatives ruled out

- **A: extend the Starlark parser.** Even with `resources` and `defaultLocalization` it accepts at
  most 17 of 20, not `firebase-ios-sdk`, `sentry-cocoa` or `app-check`, and it picks no
  `Package@swift-*.swift` (SwiftPM chose `Package@swift-6.2.swift` for `sentry-cocoa`). It stays for
  plain manifests.
- **C: rules_swift_package_manager.** Its own model, repository layout and generated BUILD files
  would need a departure from ADR 0002 (facade over private layers) and from ADR 0007 (the plugin's own
  manifest, pinned), and from the two-tier pattern of a macro over composable rules.
- **One model file.** Two shapes in one schema, and `apple_model.json` is frozen.
- **An error when both models are set.** Stock mixed mode builds; the error breaks correct apps.
- **Name-based duplicate detection.** Pod and package names differ (`Firebase/*` and `firebase-ios-sdk`).
- **Failing when an overlap cannot be checked.** It breaks apps that are correct (policy 3.2).

## Why (policy section 3)

3.1: no silent wrong result: an overlap found is an error, one that cannot be found is recorded and
stated. 3.2: opt-in; mixed mode kept. 3.3: ADR 0007's pin-then-read and the two-tier API. 3.4: one
alias map, empty by default. 3.5: names follow `apple_pin` and `apple_model`.

## Limits

- Linux against macOS for writing the model was measured by slice 0b: 19 of the 20 packages give equal
  output, `firebase-ios-sdk` differs (`canImport(FoundationModels)`), so `swiftpm_pin` writes the model on
  macOS only (design page, "Linux against macOS for writing the model").
- A manifest that reads the host without a declared input (see the design page) is not detected.
- Performance against stock is not measured here: it is slice 11.

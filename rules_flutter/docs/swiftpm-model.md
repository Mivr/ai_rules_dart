# The SwiftPM model: a graph SwiftPM evaluated, checked in

Status: design, with the measurements it rests on. Decision record:
[ADR 0008](adr/0008-swiftpm-model-from-pin.md). Raw data and how it was made:
[`swiftpm-model-data/`](swiftpm-model-data/README.md).

## Problem

An app in stock Flutter's default SwiftPM mode cannot build most real iOS plugins with the Starlark
`Package.swift` reader (`flutter/private/swiftpm_*.bzl`, 5,209 lines). The reader is fail-closed. It
needs a sha256 per pin written by hand (`flutter.pub(swift_package_sha256 = ...)`). CocoaPods trunk is
closing, so the pods path (`apple_model.json`, [apple-model.md](apple-model.md)) can only age.
`e2e/ios_plugin_matrix/expected.json` records 8 of 14 real plugins as `refused` in SwiftPM mode.

## Measurements

All numbers are from [`swiftpm-model-data/`](swiftpm-model-data/README.md): Apple Swift 6.4.2 on
macOS/arm64, the 14 plugins of `e2e/ios_plugin_matrix` at their pinned versions.

### Which plugins have a manifest

11 of 14 plugins have a `Package.swift` for iOS (`firebase_core`, `firebase_auth`, `cloud_firestore`,
`firebase_messaging`, `google_sign_in_ios`, `sentry_flutter`, `image_picker_ios`,
`webview_flutter_wkwebview`, `url_launcher_ios`, `permission_handler_apple`, `stripe_ios`). Three have
none and are pods-only to stock: `google_maps_flutter_ios` (GoogleMaps reaches it by pod),
`flutter_inappwebview_ios`, `google_mlkit_commons`. So **GoogleMaps is not a SwiftPM package in this
matrix**; it is the mixed-mode case below.

The 11 manifests reach **20 package checkouts** (21 directories: `app-check` and `gtm-session-fetcher`
are reached at two revisions): `firebase-ios-sdk` and its dependencies (`abseil-cpp-binary`,
`app-check`, `google-ads-on-device-conversion-ios-sdk`, `GoogleAppMeasurement`, `GoogleDataTransport`,
`GoogleUtilities`, `grpc-binary`, `gtm-session-fetcher`, `interop-ios-for-google-sdks`, `leveldb`,
`nanopb`, `promises`), `GoogleSignIn-iOS` (with `AppAuth-iOS`, `GTMAppAuth`), `sentry-cocoa`,
`stripe-ios-spm`.

### The Starlark parser on every reached manifest

| Entry point | Accepts | First refusals |
|---|---|---|
| strict (`parse_swiftpm_package`, used for package spokes) on the 20 package `Package.swift` | **4 of 20**: `GoogleAppMeasurement`, `app-check@b7c7`, `google-ads-on-device-conversion-ios-sdk`, `interop-ios-for-google-sdks` | `resources` has no translation: 13 (`AppAuth-iOS`, `GTMAppAuth`, `GoogleDataTransport`, `GoogleUtilities`, `abseil-cpp-binary`, `grpc-binary`, both `gtm-session-fetcher`, `leveldb`, `nanopb`, `promises`; `defaultLocalization` unknown: `GoogleSignIn-iOS`, `stripe-ios-spm`). Not translatable by a parser: `#if` (`app-check@97f7`), a constant not declared before use (`firebase-ios-sdk`: `packageTraits`; `sentry-cocoa`: `String(...)` in the manifest) |
| lenient (`parse_swiftpm_plugin_package`) on the 11 plugin manifests | **10 of 11** | `permission_handler_apple`: a raw string `#"..."#` in the manifest's Swift helper code (unterminated string literal at line 155; the manifest is ~160 lines of computation) |
| strict on the 11 plugin manifests | 1 of 11 (`sentry_flutter`) | `resources` for the other 10 |

**Reading.** The parser accepts *few* package manifests (4 of 20), so the order of ADR 0008 stands: the
model first. But the refusals split in two. 13 of 16 are one missing translation (`resources`, or the
`defaultLocalization` argument): a gap of a parser feature, not of the approach. Three package manifests
cannot be read without evaluating them: `firebase-ios-sdk` (package traits, selected by a variable),
`sentry-cocoa` (computed strings, and `Package@swift-6.1.swift`/`-6.2.swift` beside it), `app-check@97f7`
(`#if`). `firebase-ios-sdk` is the package `firebase_core` needs. Whatever else is done, **the Firebase
family is only reachable through evaluation**, which is the case for Direction A being given up for
the packages that matter. `Package@swift-*.swift`: SwiftPM under Swift 6.4.2 chose `Package@swift-6.2.swift`
for `sentry-cocoa` (`describe` reports `tools_version` 6.2) and `Package.swift` for
`GoogleSignIn-iOS` (tools 6.0, although `Package@swift-5.5.swift` exists). The Starlark parser
refuses a `Package@swift-*.swift` beside the manifest (`swiftpm_package.bzl:122`). **Which manifest is
used is SwiftPM's choice for the evaluating toolchain** (observed here, with 6.4.2; the rule is not
derived), so the pin records the toolchain version and the file chosen.

### Target kinds, settings, resources, binary targets

Over the 20 package manifests (227 targets; `dump-package`) and the 11 plugin manifests (15 targets).
`describe` agrees with `dump-package` on kinds: 115 Clang, 96 Swift, 16 binary targets in packages.

| | Packages (20) | Plugins (11) |
|---|---|---|
| `regular` / `test` / `binary` targets | 128 / 83 / 16 | 15 / 0 / 0 |
| targets with `resources` | 63 | 9 |
| resource rules | `process` 67, `copy` 12 | `process` 9 |
| Clang / Swift targets (`describe`) | 115 / 96 | 3 / 4 (of the 5 plugins `describe` ran for) |
| Source files (`describe`; all ext.) | `.swift` 3,545, `.m` 1,361, `.c` 76, `.cc` 38, `.mm` 23, `.cpp` 7 | `.swift` 60, `.m` 7 |
| `unsafeFlags` | 3, all in `sentry-cocoa` **test** targets (`SentryTestUtilsObjC`, `SentryProfilerTestsObjC`): none in a reachable library | 0 |
| `define` (C / C++ / Swift) | 183 / 86 / 78 | 28 (C) |
| `headerSearchPath` | 83 | 11 |
| `linkedFramework` / `linkedLibrary` | 41 / 26 | 0 |
| `enableUpcomingFeature`, `swiftLanguageMode` | 30, 25 | 0 |

Binary targets (16, all `url`+`checksum`, none `path`): `GoogleAppMeasurement`,
`GoogleAppMeasurementIdentitySupport`, `absl`, `FirebaseAnalytics`, `FirebaseFirestoreInternal`,
`GoogleAdsOnDeviceConversion`, `grpc`, `grpcpp`, `openssl_grpc`, and seven of `sentry-cocoa`
(`Sentry`, `Sentry-Dynamic`, `Sentry-Dynamic-WithARM64e`, `Sentry-WithoutUIKitOrAppKit`,
`Sentry-WithoutUIKitOrAppKit-WithARM64e`, `SentryObjC-Dynamic`, `SentryObjC-Static`).
**`firebase_core` itself reaches none** (its closure in `firebase-ios-sdk` is `Firebase`, `FirebaseCore`,
`FirebaseCoreInternal`, `FirebaseInstallations`, plus `GoogleUtilities` and `promises`; `nanopb` and
`GoogleDataTransport` are package dependencies of `firebase-ios-sdk` that no target of that closure
names (found when slice 1 built the fixture) - all source), but `cloud_firestore` reaches `FirebaseFirestoreInternal`, `grpc`,
`abseil` and `leveldb`, and `sentry_flutter` reaches `sentry-cocoa`, whose products are the `Sentry` xcframeworks, and
the closure of `firebase_messaging` inside `firebase-ios-sdk` (5 targets) holds none. Binary
targets are therefore first needed by `cloud_firestore` and `sentry_flutter`, not by `firebase_core`.
Resources: 63 of the 227 package targets and 9 of the 15 plugin targets carry them, `firebase_core`'s
own target and `FirebaseCore` among them.

What this orders by: **resources** (every plugin; privacy manifests `PrivacyInfo.xcprivacy` are
resources), **Clang targets with `headerSearchPath`/`define`** (the common case), **binary targets**
(`url`+`checksum` only, so a download and no `path` form), **package traits** (`firebase-ios-sdk`).
`unsafeFlags` can be refused by the model reader without losing a reachable library.

### What each tool supplies

Fields below are measured from the saved JSON, not from the documentation.

| Needed by a build | `dump-package` | `describe --type json` | `show-dependencies` | Else |
|---|---|---|---|---|
| package name, tools version | `name`; `toolsVersion` | `name`, `tools_version` (**the version of the manifest actually chosen**, e.g. 6.2 for a `Package@swift-6.2.swift`) | name, version, url | |
| platforms (min versions) | `platforms` | `platforms` | | |
| products and their targets | `products` | `products` (+ per target `product_memberships`) | | |
| targets, kind | `type` (`regular`/`test`/`binary`/...) | `type`, `module_type` (`ClangTarget`/`SwiftTarget`/`BinaryTarget`), `c99name` | | |
| **source files** | **no**: `path`, `sources`, `exclude` as written | **`sources`** (names relative to `path`) | | |
| **resources** with rule | `resources[]` (`path`, `rule`: `process`/`copy`/`embedInCode`), as written | `resources[]` with the rule and the **absolute** path | | the real files (localizations) are in the package |
| **build settings** | **`settings[]`**: `c`/`cxx`/`swift`/`linker` × `define`, `headerSearchPath`, `unsafeFlags`, `linkedFramework`, `linkedLibrary`, `enableUpcomingFeature`, `swiftLanguageMode`, each with its **condition** | **none** | | |
| **dependency conditions** (`.when(platforms:)`) | yes (`platformNames`: 268 in `sentry-cocoa`) | **none** (0 in all 20) | | |
| target deps (names) | `dependencies[]` `byName`/`target`/`product` with condition | `target_dependencies`, `product_dependencies` (names; no condition) | | |
| `publicHeadersPath`, `packageAccess` | yes | `path` only | | |
| binary target `url`, `checksum` | **yes** | no (`path: remote/archive/<name>.zip`, `sources: []`) | | |
| package dependencies (url, requirement) | `dependencies` | `dependencies` (`identity`, `requirement`, `url`; a path dependency has an absolute `path`) | resolved version, **traits** per package | `Package.resolved` for `revision` |
| package traits | `traits` | | `traits` (`Firestore` for `firebase-ios-sdk`) | |
| which manifest was used | | `tools_version` | | `Package@swift-*.swift` list |

So: `dump-package` has settings, conditions, binary `url`/`checksum`, and resource rules as written, and
no source list; `describe` has the source list, `c99name`, `module_type`, and the resources with
absolute paths, and no settings and no conditions. **Neither alone is enough.** The model needs both
(per target: `sources` and `module_type` from `describe`, `settings`, `dependencies` with conditions,
`exclude`, `publicHeadersPath`, `url`, `checksum` from `dump-package`), and `resolve`
(`Package.resolved`: identity, location, revision, version) for the pins.

**What a build needs that none of the three gives.**

1. The **sha256 of the archive Bazel fetches**: `Package.resolved` has a git `revision`, not a digest.
   The pin computes it (it already does for `apple_pin`'s archives).
2. For a Clang target: the **public headers** (the files under `publicHeadersPath`, default `include`),
   the **module map** (generated from them when absent), and whether an umbrella header exists. These
   are on disk, not in any tool's output; the pin lists them and the build reads the list.
3. For a binary target: the **slices inside the xcframework** (`Info.plist` of the archive), which
   exist only after the download. A checked-in digest (`checksum` of the manifest, SwiftPM's own
   sha256 of the zip) covers the bytes; the layout is read when the framework is built.
4. **Localizations** (`.lproj` directories and `defaultLocalization`): the file list.
5. Which of several `Package@swift-*.swift` was chosen, for the recorded toolchain (above).
6. The **resolved trait set** per package (`show-dependencies` only, and only for the root's choice).

### `swift package` evaluation: cost and reproducibility

`resolve` needs the network (it checked out 13 repositories for `firebase_core`). Wall time on a 4-CPU
Linux runner, `swift:6.4.2` container, one run, summed over the 20 package checkouts (`linux/RESULTS.md`
has each): `resolve` 167.9 s cold (empty cache, no checkouts; 46 s for `firebase-ios-sdk` and
`sentry-cocoa`, 34 s for `grpc-binary`) and 2.8 s warm; `dump-package` 20.7 s cold and 2.6 s warm;
`describe` 21.8 s cold (it resolves too) and 3.7 s warm. So 0.13 to 0.5 s per package once checkouts exist; the cold cost is
the network. macOS was not timed. The outputs of
`describe` and `show-dependencies` carry absolute paths of the checkout (701 values in the 20
packages), so a model **must be built from named roots** as `apple_model.json` is, and no absolute
path may be written.

### A manifest that reads the host

`permission_handler_apple`'s manifest (about 160 lines of Swift: `ProcessInfo` environment, `FileManager`,
a walk to find the app's `Info.plist`, a regular expression over the Xcode project) computes its
compile definitions from files **outside the package**. Evaluating it gives a result that depends on
the app. Consequences the design takes: the model records, per manifest, the environment names the pin
set and the host files named by a `host_inputs` list in the pin target's attributes (the pin cannot
discover what a manifest read); `--check` hashes those files too; and a manifest that reads the host
without a declared input is a limit stated here, not detected. Stock evaluates the same manifest under
Xcode per build; the model fixes the result at pin time (a documented difference, to be listed by
slice 10).

## Decision, as the measurements read it

See the ADR. In short: B (pin step, checked-in model) built from `dump-package` and `describe`
(and `resolve`/`show-dependencies`); two model files; the order of the slices below.

## The model

`swiftpm_model.json`, checked in beside `apple_model.json`, written by `bazel run //:swiftpm_pin`:

```json
{
  "schema": 1,
  "toolchain": {"swift": "6.4.2", "manifest_choice": {"sentry-cocoa": "Package@swift-6.2.swift"}},
  "inputs": {
    "Package.resolved": "sha256:...",
    "manifests": {"<root>/<path>/Package.swift": "sha256:..."}
  },
  "roots": {"flutter_pub:firebase_core": "ios/firebase_core"},
  "packages": {
    "firebase-ios-sdk": {
      "source": {"url": "https://github.com/firebase/firebase-ios-sdk", "version": "13.1.1",
                 "revision": "dc6dfd442b1f...", "archive": "https://.../archive/<rev>.tar.gz",
                 "sha256": "..."},
      "traits": ["Firestore"],
      "targets": {
        "FirebaseCore": {
          "kind": "clang",
          "path": "FirebaseCore/Sources",
          "sources": ["FIRApp.m", "..."],
          "public_headers": "Public",
          "settings": [{"tool": "c", "kind": "define", "name": "...", "value": "..."}],
          "deps": [{"target": "FirebaseCoreInternal"},
                   {"product": "GULEnvironment", "package": "GoogleUtilities"}],
          "resources": [{"path": "Resources/PrivacyInfo.xcprivacy", "rule": "process"}]
        },
        "FirebaseAnalytics": {"kind": "binary", "url": "https://dl.google.com/...zip", "checksum": "..."}
      },
      "products": {"FirebaseCore": ["FirebaseCore"]}
    }
  },
  "plugins": {"firebase_core": {"products": [{"package": "firebase-ios-sdk", "name": "FirebaseCore"}]}},
  "sdk_aliases": {},
  "overlap_unchecked": []
}
```

Rules: every path is relative to a named root (the package's archive root, or a plugin root named in
`roots`); no value starts with `/`. `--check` compares the `inputs` hashes with the files, and nothing
else. Keys are sorted; the output is canonical JSON, so equal inputs give equal bytes.

### Field shapes

The example above is not exhaustive. Slice 1 settled the rest (validated by
`flutter/private/swiftpm_model/validate.bzl`, with the checked-in fixture
`tests/swiftpm_model/firebase_core_model.bzl` as a worked example):

- **Required at the top level:** `schema`, `toolchain` (`swift`, `manifest_choice`), `inputs`, `roots`,
  `packages`, `plugins`, `sdk_aliases`, `overlap_unchecked`. `inputs` holds `Package.resolved`,
  `manifests` and `host_inputs`.
- **`inputs.host_inputs`:** `{"env": ["<environment variable>", ...], "files": {"<root>:<path>": "sha256:..."}}`,
  both empty for a manifest that reads nothing outside its package. `--check` hashes the files.
- **Package:** `source` (`url`, `version`, `revision`, `archive`, `sha256`, all strings), `traits` (the
  resolved set), `targets`, `products` (product to target names).
- **Target, all kinds:** `kind` (`clang`, `swift` or `binary`). A `binary` target has `url` and
  `checksum` and nothing else. A `clang` or `swift` target has `c99name`, `path` (relative to the
  package root), `sources` (relative to `path`), `settings`, `deps`, `resources`.
- **`clang` only:** `public_headers` (the directory, relative to `path`) and `public_header_files` (the
  files under it, listed by the pin), and optionally `module_map`: `{"path": "<file>"}` for a module
  map the package has, or `{"umbrella": "<header>"}` for the umbrella header one is generated for. Left
  out, it is generated from the public headers.
- **`settings[]`:** `tool` (`c`, `cxx`, `swift`, `linker`), `kind`, and the value under a key the kind
  fixes: `define` (`name`, optional `value`), `header_search_path` (`path`), `unsafe_flags` (`flags`, a
  list), `linked_framework`, `linked_library`, `enable_upcoming_feature`, `swift_language_mode` (`name`).
- **Conditions** (`settings[]` and `deps[]`): an optional `when`, `{"platforms": [...], "traits": [...]}`,
  each a non-empty list; absent means always.
- **`deps[]`:** `{"target": "<name in this package>"}` or `{"product": "<name>", "package": "<identity>"}`.
- **`resources[]`:** `path` (relative to the target `path`) and `rule` (`process`, `copy` or `embed_in_code`).
- **Package, optional:** `name` (the manifest's `name:`, the bundle prefix; the identity when left out) and
  `default_localization` (the manifest's `defaultLocalization`).
- **Package keys** are SwiftPM identities (lower case): `googleutilities`, not `GoogleUtilities`.

Checks beyond shape: a `deps` target, a product's target, a plugin's product and an `sdk_aliases` key
must exist in the model. A problem names the file, the key and the fix.

### What the reader (slice 3) takes from the model, and what it adds

`flutter_pub_apple_swiftpm.bzl` builds the translator's structures from the entry's fields. Three things
did not fit and are decided there:

- **Tools version.** The model has no manifest tools version, which sets the default Swift language mode.
  The reader uses Swift 5 unless a `swift_language_mode` setting names one.
- **Private headers.** `public_header_files` lists the public headers only. The repository rule lists the
  other headers under the target's own directory (a bounded walk of that directory) and the headers the target
  reaches by its includes outside it (slice 6) so they are inputs.
- **Conditions.** A `when` with `traits` holds when the package's resolved `traits` hold one of them; a
  `platforms` list is cut to `ios` and `macos`. `unsafe_flags`, a `binary` target that no plugin reaches and resources that cannot be bundled (below) become a
  rule that fails at analysis, so only a build that reaches the target fails.

`module_map.path` and `public_header_files` are read relative to the target `path` and to `public_headers`.

### Binary targets (slice 4)

`flutter/private/swiftpm_binary*.bzl`. Each binary target a plugin reaches is its own repository,
`swift_binary_<identity>_<target>_<checksum>`, fetched by `url` with the manifest `checksum` as the sha256
(SwiftPM's checksum is the sha256 of the zip), so the repository cache serves it. The repository rule finds the
`.xcframework` in the zip, reads whether a slice's binary is a static archive or a dynamic library from its first
bytes (`ar` magic or the Mach-O file type, through a universal header; no Xcode tool, so it works under xtool too)
and writes one `flutter_apple_xcframework_import` named like the target. The package repository aliases
`<target>_lib` to it, the name the translator's product blocks and edges use for a source target. A binary target no
plugin reaches keeps a `swiftpm_unsupported` rule. A package whose reached targets are all binary gets
`source_unused`: its repository downloads no source archive and holds the aliases, and the products made of binary
targets only. A fetch that fails (including a wrong `checksum`) fails with a message naming the package, the target,
the URL and the checksum. Only the slice the platform needs reaches an action: `rules_apple`'s xcframework imports
select it, and `e2e/swiftpm_model_reader` checks it with `aquery` for a dynamic and a static framework.

### Resources (slice 5)

`swiftpm_resources.bzl`. A target with resources gets `<Package>_<Target>.bundle` (`<Package>` is the
package `name`), built by `swiftpm_resource_bundle`: one symlink per file and an `Info.plist` (with
`CFBundleDevelopmentRegion` when `default_localization` is set). `process` puts a file at the bundle root,
and keeps its `<lang>.lproj` directory; `copy` keeps the directory name. `PrivacyInfo.xcprivacy` is a
`process`ed file. The repository rule lists the files of a resource directory (like the private headers).
The bundle reaches an app through `data` on the library (`apple_bundle_import`), which no compile action
reads: a resource that changes runs no `SwiftCompile`/`ObjcCompile`, and a source that changes copies no
resource. The accessor (`Bundle.module`; for a Clang target `SWIFTPM_MODULE_BUNDLE` through a header
included with `-include`, and an `.m`) is written by the repository rule from names only, and is a source
of the library. `embed_in_code` files are not in the bundle: a `genrule` writes them as a source
(`PackageResources`), so a change to one recompiles, by design.

Refused (the target fails at analysis, naming the file): a `process`ed `.xcassets`, `.storyboard`,
`.xib`, Core Data models, `.metal` and similar, which stock SwiftPM compiles and this does not do yet;
a resource that does not exist; two resources that go to the same place. SwiftPM's automatic resources
(files it finds without a `resources:` entry) are not read: the model lists the declared ones.

### The pin step (slice 2)

`flutter_swiftpm_pin` (`@rules_flutter//flutter:ios.bzl`, tool `tools/swiftpm_pin`) is the writer.
What it does, in order: reads the plugins of `.flutter-plugins-dependencies`; those with a
`Package.swift` under `ios/<name>` or `darwin/<name>` are the model's plugins (the others are pods).
It resolves Flutter's generated aggregate package
(`ios/Flutter/ephemeral/Packages/FlutterGeneratedPluginSwiftPackage`) with the app's `Package.resolved`
(`ios/Runner.xcworkspace/xcshareddata/swiftpm/`, or `resolved =`), reads the graph with
`show-dependencies`, then runs `dump-package` and `describe --type json` once per remote package, in
parallel (`--jobs`, default 4), and `dump-package` for each plugin. The two outputs are merged as the
table above says; targets, products and packages the plugins do not reach are left out; the sha256 of
`<url>/archive/<revision>.tar.gz` is computed by the pin (`curl`).

- **Cache.** An evaluated package is cached by the toolchain version, identity, revision, resolved
  traits and the bytes of its manifests (`--cache-dir`, `SWIFTPM_PIN_CACHE_DIR`). Pinning again
  evaluates and downloads nothing; after one package changed, only that package. `resolve` and
  `show-dependencies` still run each time (a no-op when the checkouts are there).
- **Roots.** `app` is the app's directory, `flutter_pub:<plugin>` a plugin's. `inputs.manifests` keys
  are `<root>/<path>`; `host_inputs.files` keys are `<root>:<path>` (`app:ios/x`,
  `flutter_pub:<plugin>:<path>`), declared with `host_inputs =` and hashed by the pin and `--check`.
- **`module_map`** (`path` or `umbrella`) is relative to the target's `path`.
- **Refused, not guessed:** a build-configuration condition (`.when(configuration:)`), a setting kind or
  target kind schema 1 cannot hold when a plugin reaches it, a package pinned from a local path, an
  absolute path or the checkout/cache/plugin directory anywhere in the output.
- **Limits.** The plugins' own targets are not in the model (only the products they ask of packages);
  `describe` of a checkout can resolve that package's own dependencies once, on a cold cache.

### Staleness check on Linux

`swiftpm_pin -- --check` evaluates nothing and needs no Swift toolchain, as `apple_pin -- --check` needs
no CocoaPods: it hashes each `Package.swift` (and `Package@swift-*.swift`) named in `inputs.manifests`
and the app's `Package.resolved`, and fails naming the first file whose hash differs, or the model if
the `schema` is unknown. It runs wherever `bazel test` runs. **Not covered**: a change to the Swift
toolchain that would pick a different `Package@swift-*.swift`: the check reports the toolchain it
cannot evaluate; the writer does.

### Linux against macOS for writing the model

**Measured** (slice 0b, 2026-12-12; `swiftpm-model-data/linux/`, results in `RESULTS.md`,
reproduced by `reproduce.sh`): the official `swift:6.4.2` image (Swift 6.4.2, the macOS data's
version) on a 4-CPU Linux x86_64 runner, the 20 package checkouts at the macOS commits,
`dump-package`, `describe --type json` and `show-dependencies --format json` normalised the same way
(paths to `<root>`, `sources` to `sources_count`) and compared as parsed JSON with the saved macOS files.

- **58 of 60 files are equal**, among them `app-check@97f7` (its `#if` on the Swift version) and
  `sentry-cocoa` (6.4.2 picks the same `Package@swift-6.2.swift` on both).
- **`firebase-ios-sdk@dc6dfd442b1f` differs** in `dump` and `describe`: its `Package.swift` has
  `#if compiler(>=6.4) && canImport(FoundationModels)`, and `FoundationModels` is an Apple framework.
  Linux has 85 targets, macOS 91: `GeminiAPIClient`, `GeminiAPIClientTests`, `GeminiAPIDataModels`,
  `GeminiLanguageModel`, `GeminiLanguageModelTests` and `GeminiTestUtilities` are missing, and so is the
  `GeminiLanguageModel` dependency of `FirebaseAILogic`. This corrects the earlier statement that only
  `app-check@97f7` among the 20 has an `#if`: it is the only one on the Swift version, and
  `firebase-ios-sdk` has one on the platform.

**Consequence: `swiftpm_pin` writes the model on macOS only.** A manifest can branch on what the host
can import, and the one that does is a package that a real plugin (`firebase_core`) reaches; a model
written on Linux would silently lack targets that an iOS build has. Linux keeps `--check`, which needs
no toolchain (above). The macOS-only rule rests on this measured difference, not on a guess.

**Still unmeasured**: the 11 plugin manifests were not run on Linux, so `permission_handler_apple`
(reads the Xcode project and `PERMISSION_HANDLER_VERBOSE`; "A manifest that reads the host") has no
Linux result, and neither has any Swift version other than 6.4.2.

## Mixed mode: both models in one app

Stock does not forbid it. In SwiftPM mode, `darwin_dependency_management.dart`
(`setUp`) sets `useCocoapods = swiftPackageCount < totalCount`, where `swiftPackageCount` counts the
plugins that have a `Package.swift` for the platform and `totalCount` counts those with a `Package.swift`
or a podspec. The same lines are in Flutter 3.44.8 (line 90), 3.47.7 (line 90) and 3.50.1 (line 85),
checked against `packages/flutter_tools/lib/src/macos/darwin_dependency_management.dart` of each tag.
`podhelper.rb` (3.47.7, lines 327-334) skips a plugin that has a `Package.swift` when SwiftPM is
enabled, and also when it has no podspec. So an app with one pods-only plugin is an ordinary stock app,
and so it is here:

- **Split:** a plugin with a `Package.swift` for the platform goes to `swiftpm_model.json`, also when
  it has a podspec; every other plugin with a podspec goes to `apple_model.json`. A unit test of slice 1
  compares this rule with each pinned Flutter line.
- **Both files on one hub is allowed.**
- **One native library through both** (a pod and a package for the same SDK): see the ADR (detection by
  source identity; `sdk_aliases`; `overlap_unchecked`; an error naming both).
- **A plugin in the wrong model** (its `Package.swift` exists but `apple_model.json` holds it, or the
  reverse): an error naming the plugin, the model file that holds it, the model that should and the fix
  (`bazel run //:swiftpm_pin` or `//:apple_pin`).

## Performance, point by point

| Requirement | How it is met | Slice that measures |
|---|---|---|
| A build reaching no Apple target fetches no package and evaluates no manifest | repositories are lazy (one per package, created from the model); only an Apple target's analysis reads the model; the pin is a `bazel run`, not a build step | 3 (loading) |
| Adding one plugin fetches only what it adds | one repository per package source, keyed by sha256 | 3 |
| Fetching: reuse across workspaces; no source for a binary-only product | repository name carries sha256 and fetches with the digest (the repository cache serves it); the model marks `source` unused when only binary targets of the package are reached | 3, 4 |
| Editing one Swift file of a workspace plugin recompiles that module and importers, no third-party package | each model target is one Swift/Clang module action set; third-party packages are inputs by label | 8 |
| Changing a package's version rebuilds that package and dependents only | the version is part of the repository name and the model entry | 8 |
| Only the products the app reaches are built | the app depends on products named by the plugins' entries; `firebase_core` reaches 4 targets of `firebase-ios-sdk`, `firebase_core`+`firebase_messaging` 5 of its 55 non-test targets (measured with `describe`; the *action count* is the first measurement of slice 8, no number is invented here) | 8 |
| Remote cache: no absolute path or host name in an action | named roots; the model has no leading `/`; `describe`'s absolute paths are rewritten by the pin | 2 (model), 8 (command lines) |
| Against stock `flutter build ios` | clean, no-op and one-file-edit wall times of the #230 reference app | 11 |

Wall times against stock **cannot be measured in this PR**: the #230 reference app does not exist yet
and nothing builds from the model. They are slice 11; this PR records no number for them.

## Slices

Each slice is one PR a single agent run can finish. Slices are not filed from this issue. "Owns" lists
files only that slice edits.

| # | Slice | Acceptance (fails first) | macOS | Owns | Waits for |
|---|---|---|---|---|---|
| 0 | this PR | doc lint, changelog check, prek | yes (measured) | `docs/adr/0008-*`, `docs/swiftpm-model.md`, `docs/swiftpm-model-data/` | |
| 0b (done) | **Linux against macOS measurement**: official `swift` image, same 20 packages | a report of `dump-package`/`describe` equality after path normalisation, saved under `docs/swiftpm-model-data/linux/` | no (container) | `docs/swiftpm-model-data/linux/*`, a section of this page | 0 |
| 1 | schema, validator, split rule, conflict errors, `sdk_aliases` | analysis tests: 4 overlap fixtures, split rule per pinned line, unknown schema | no | `flutter/private/swiftpm_model/*`, `tests/swiftpm_model/*` | 0 |
| 2 | pin tool `swiftpm_pin` and `--check` | `--check` passes on a clean model and names the stale file on a changed `Package.swift`, on Linux without Swift; write test against `describe` of a fixture; no value in the model starts with `/` | write: yes; check: no | `flutter/private/swiftpm_pin*`, `tests/swiftpm_pin/*` | 1 |
| 3 | model reader in the spoke, lazy per package, extension tag | the Loading and Fetching assertions (below) | no | `flutter/private/flutter_pub_apple_swiftpm*`, `extensions.bzl` tag | 1 |
| 4 | binary targets (xcframework by `url`+`checksum`) | analysis test: a binary target yields an `apple_framework` import and no source fetch; a checksum mismatch names the target | no | `flutter/private/swiftpm_binary*` | 2, 3 |
| 5 | resources (`process`/`copy`, privacy manifests, `defaultLocalization`) | analysis test: bundle contents and `PrivacyInfo.xcprivacy` land in the right output group | no | `flutter/private/swiftpm_resources*` | 2, 3 (parallel with 4) |
| 6 | **`firebase_core` builds in an app** (first slice that does) | `//e2e/ios_spm_model:app` builds; the `.app` holds the linked `FirebaseCore` symbols and `FirebaseCore_Privacy.bundle` (`nm`, `otool`) | yes | `e2e/ios_spm_model/*` | 5 (and #230; **4 is not needed**: `firebase_core` reaches no binary target; 4 is needed from `cloud_firestore` and `sentry_flutter` on) |
| 7 | matrix hub on the model; `expected.json` flipped | `ios_plugin_matrix` tests; each remaining `refused` names an unsupported feature | yes | `e2e/ios_plugin_matrix/*`, `extensions.bzl` hub attribute | 4, 6 |
| 8 | incrementality, shape, remote-cache action tests | the assertions below | yes | `tests/swiftpm_actions/*` | 6 (parallel with 7, 9) |
| 9 | mixed-mode e2e (one pods-only plugin and SwiftPM plugins) | builds; an overlap fixture fails with the error of the ADR | yes | `e2e/ios_mixed/*` | 6 |
| 10 | proof against stock `flutter build ios` on `e2e/ios_spm`: frameworks, bundles, privacy manifests | a script lists both outputs' sets and fails on a difference; each is fixed or listed in `docs/` | yes | `e2e/ios_spm/compare/*` | #230, 7 |
| 11 | performance against stock under `ai-docs/performance/` | clean, no-op and one-file-edit wall times for both tools on one machine | yes | `ai-docs/performance/*` | #230, 7, 8, 9 |

**The slice that first builds `firebase_core` in an app is 6.** It waits for resources (5), because
`firebase_core` has a resource target (`firebase_core` with `Resources`, and `PrivacyInfo.xcprivacy`
in `FirebaseCore`), and not for binary targets (4), which the measurements show it does not reach (within `firebase-ios-sdk`).
This moves 6 earlier than the first decision's order (4, 5, then 6), and runs it in parallel with 4.

**What slice 6 found (`e2e/ios_spm_model`).** The pin and the model of `firebase_core` + `firebase_messaging`
(5 packages; 16 targets of them are built, 5 of the 55 non-test targets of `firebase-ios-sdk` are named by the
plugins) build an app that starts on the simulator. Found by building it, and fixed in that slice:

- A plugin that depends on another plugin's package by path (`firebase_messaging` on `firebase_core`) made
  the pin fail; a public header that is a symlink (`nanopb`'s `spm_headers/nanopb/pb.h`) was not listed.
- The reader refused `.headerSearchPath("../..")` (every Firebase target uses one: it may leave the target's
  directory and stay in the package); `SWIFT_PACKAGE` was not defined; `module_map.umbrella` was taken
  relative to the public headers, the model writes it relative to the target.
- **Module maps of dependencies.** An Objective-C source that `@import`s a module of another package or of a
  Swift target (`@import FirebaseCore;`) did not find it: clang loads the `module.modulemap` of an `-I`
  directory only when a header of that directory is included, and nothing passed `-fmodule-map-file`.
  `flutter/private/swiftpm_module_maps.bzl` is the one rule that does it for every library: it reads the
  module maps of the modules its `deps` reach from `SwiftInfo` (the pod model's
  `flutter_apple_framework_modulemap.bzl` does the same for one framework), writes one
  `-fmodule-map-file=<path>` per map to a response file, and the library takes the file and the maps as
  inputs (`implementation_deps` carries them, `copts` names the file with `$(execpath)`). Paths are
  relative to the execution root. Swift model targets generate `<Module>-Swift.h` and their map, as SwiftPM
  does, and C-family targets turn autolink back on (`-fautolink`: Apple's toolchain passes `-fno-autolink`,
  SwiftPM's modules link what a source imports, `sqlite3` for `FirebaseMessaging`).
- **Header walk.** A search path of `../..` made every header of the package an input of every compile (7,552
  lines of BUILD file for five targets). The repository rule now lists what a target reaches: it reads the
  `#include`/`#import`/`__has_include` of the target's sources and headers (`swiftpm_header_reach.bzl`) and
  lists the files they resolve to in the target's directory, its public headers and each search path (620
  lines). The compile reads only those: the choice was to list, not to stage a tree and read it through
  the `.d` file, which Bazel's sandbox does not allow (a file that is not an input is not there). `#if` is not
  evaluated, so the list is a superset of what one compile reads; a header chosen by a macro is not found
  and fails the compile with a missing header.
- **Plugin libraries.** The siblings of a plugin's primary target (`firebase_core_objc`) get the SwiftPM
  products the primary links (the reader resolves products for the primary target only), and the plugin's
  Objective-C libraries get the module maps of those packages (`dep_modules`). The `cSettings` defines of the
  primary target are not read: `e2e/ios_spm_model` gives them as `ios_plugin_defines` until the hub reads
  the model (slice 7).
- **Resource bundles did not reach the app.** The plugin aggregator hands the runner `CcInfo` and `SwiftInfo`,
  and the plugin libraries are not its `deps`, so rules_apple's resource aspect never saw the
  `<package>_<target>.bundle` of a library's `data`. `flutter_plugin` now runs the aspect over its
  `apple_libs`/`macos_libs`/`ios_libs` and the aggregator returns the merged `AppleResourceInfo`; the app holds
  the 14 bundles of the targets with resources. This applies to every Apple plugin library, not only the
  model's. For a plugin with SwiftPM dependencies it adds one `FileWrite` (the response file) to the build;
  `e2e/integration_ios` `//:plugin_spm_test` has 1,696 actions where `main` has 1,695.

Parser-first alternative, not taken: if the Starlark parser were extended with `resources` and
`defaultLocalization` it would accept at most 17 of the 20 package manifests (the first refusal of the other 3 is not translatable), but not `firebase-ios-sdk`,
`sentry-cocoa` or `app-check@97f7`: `firebase_core` would still not build. It is a fallback only for
packages whose manifest is plain.

### Exact assertions per slice (performance)

- **Loading** (3): on a non-Apple target (`android_app`, a web target, `dart_test`) `bazel query
  'deps(<target>)' --output=label | grep -c '@swift_'` is 0; `bazel fetch --nobuild` leaves no
  `swift_*` repository; the build runs under a `PATH` without `swift`. Adding a plugin to the model
  changes the set of `@swift_*` repositories by exactly the packages it adds.
- **Fetching** (3, 4): each repository name contains its sha256; two workspaces sharing
  `--repository_cache` fetch once; a package whose reached targets are all binary downloads no source archive (its repository
  rule is created with `source_unused`; `e2e/swiftpm_model_reader` points its source archive at an unserved URL and builds).
- **Incremental** (8): the content of a source file is not part of Bazel's action key (a digest of
  the command line, environment and requirements), so `aquery` cannot show an edit; the tests read the
  execution log of the build after the edit (`actions_check edit`, `package`). Editing one Swift file of
  a plugin (`firebase_core`, by `--override_repository` to an edited copy) ran 1 action (the plugin's
  `SwiftCompile`) for an edit that does not change the module's interface, because the compile produces
  the same module and nothing after it runs (the toolchain can do it); an edit of its public interface
  ran 8: the plugin's and `firebase_messaging`'s `SwiftCompile`, the runner's, the plugin archive, the link,
  the bundle and signing. No action of an `@swift_*` label ran in either. New sources and header of one
  package (`promises`) ran that package and, of the others, `firebase-ios-sdk` and `googledatatransport`,
  which depend on it in the model; `googleutilities` and `nanopb` did not. A second build ran 0 actions.
- **Shape** (8): `aquery` of the `firebase_core`+`firebase_messaging` app counts actions per mnemonic;
  the first measurement is the budget (`tests/swiftpm_actions/lib/shape_budget.dart`, 691 actions of the
  app's configuration, 147 `ObjcCompile`, 4 `SwiftCompile`, 9 `CppCompile`, 21 `CppArchive`); a count
  more than 5 % from it, up or down, fails. `e2e/ios_spm_model/actions_budget.txt` is the looser upper
  bound on seven mnemonics.
- **Remote cache** (8): the same workspace built from two directories has equal action keys, and the
  checkout path, home directory and host name occur in no command line or environment (`actions_check
  cache`, on `aquery` from two copies with their own output bases). The one exception is Bazel's own
  `SymlinkTree` and `SourceSymlinkManifest` of `//:app`, which link the runfiles to the checkout's
  files: they run on no executor and are never cached, and their key holds the checkout's path. No compile
  of an `@swift_*` package has `no-cache`, `local` or `no-remote` (`actions_check requirements`); no
  mnemonic has a reason written down, because none needs one. An app without `swiftpm_model.json`
  (`e2e/ios_path_plugin`) has the same action count, 495, as at `origin/main` (`actions_check no-model`).

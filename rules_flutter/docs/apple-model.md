# The Apple model: what CocoaPods computed, checked in

An iOS app in CocoaPods mode (its `pubspec.yaml` has `flutter: config: enable-swift-package-manager:
false`) gets its plugins' native side from a description that stock CocoaPods writes once, the *model*
(`apple_model.json`). CocoaPods resolves the app's `ios/Podfile`, downloads every pod, generates its Pods
project and runs the Podfile's hooks, exactly as `pod install` does; the pin step then writes down what
CocoaPods computed. Bazel builds from that file: no podspec, Podfile or `Podfile.lock` is read by the
rules, and nothing of CocoaPods runs in a build.

This page is about writing the model (the pin step) and about the file itself. The targets built from it
are the `apple_model` extension's: [ios-pods-from-model.md](ios-pods-from-model.md) says how an app declares
the model and what the build makes of it.

## What you run and what you check in

1. The app has its stock iOS project (`ios/`, as `flutter create --platforms=ios .` writes it), and
   `flutter pub get` has run: the Podfile reads the Flutter SDK's path and the plugin list it writes.
2. `bazel run //:apple_pin` lets CocoaPods install `ios/Podfile` and writes `apple_model.json` beside
   `pubspec.yaml`. An app without a Podfile gets Flutter's own template first, and its
   `Flutter/Debug.xcconfig` and `Release.xcconfig` include CocoaPods' files, as the first `flutter build
   ios` does.
3. Check in `apple_model.json`, `ios/Podfile`, `ios/Podfile.lock` and the Xcode project as CocoaPods
   leaves it (`Runner.xcodeproj`, `Runner.xcworkspace`, the two xcconfig files). `ios/Pods/` and
   `ios/.symlinks/` stay ignored, as `flutter create` ignores them.

`BUILD.bazel`, beside `pubspec.yaml`:

```starlark
load("@rules_flutter//flutter:ios.bzl", "flutter_apple_pin")

flutter_apple_pin(name = "apple_pin")  # bazel run //:apple_pin
```

`out` names another file than `apple_model.json`. The tool's own options come after `--`:

| Option | What it does |
|---|---|
| `--check` | Fails when the committed model is stale, and names what changed. Runs no CocoaPods and needs no Docker or Ruby, only `flutter pub get` done. For CI |
| `--reproduce` | Pins again and fails unless the model and the `Podfile.lock` CocoaPods generated are the committed bytes; it names the sections and pods that differ and the first line that does, and keeps the new file in the temporary directory for a look. For CI where Docker or Ruby is there |
| `--docker`, `--local` | Where CocoaPods runs (below); without either, the container when Docker answers, else the local Ruby |
| `--cache-dir=<dir>` | One host directory for CocoaPods' home and downloads, the gems of `--local`, and the archive hashes; `APPLE_PIN_CACHE_DIR` in the environment does the same |
| `--verbose` | CocoaPods' own output |

Every pin prints, before CocoaPods installs, which gems run it and what its caches held, and after,
the sha256 of the two files it wrote into its own empty scratch directory; `--reproduce` then names the
files it compared. A log alone shows a cold run from a warm one, and a comparison of this run's bytes
from a committed file read back:

```
apple_pin: CocoaPods 1.16.2 and json 3.2.0 as the pin's Gemfile.lock locks them (<gems>/cocoapods-1.16.2), Ruby 3.4.13, Bundler 2.6.9
apple_pin: before the install: CocoaPods' download cache <cache>/cocoapods-cache holds 0 pods, its spec repos (<cache>/cocoapods/repos) are none, ios/Pods does not exist, and the pin cache <cache>/pin remembers 0 archive hashes
apple_pin: 6 pod targets, 112556 bytes; CocoaPods 6.7 s, archives 1.2 s (hashed from CocoaPods' download 1, downloaded 1, the rest remembered), total 8.0 s
apple_pin: this run wrote <tmp>/apple_pin.<pid>/apple_model.json (sha256 1934a21c…) and <tmp>/apple_pin.<pid>/Podfile.lock, the Podfile.lock CocoaPods generated (sha256 8da28ca5…)
apple_pin: compared <tmp>/apple_pin.<pid>/apple_model.json, written by this run (sha256 1934a21c…), with the committed apple_model.json (sha256 1934a21c…); and …
apple_pin: the pin gives apple_model.json byte for byte, and the same ios/Podfile.lock
```

`ios/Podfile.lock` is the text CocoaPods generated in that run. (`pod install` itself leaves a lock that
means the same untouched, whatever its bytes; the pin writes the generated text over it.)

Pin again when the Podfile changes, or a plugin with an iOS side is added, removed or moved to another
version, or a pod's version in `Podfile.lock` changes (`pod update`). `--check` then says, for example:

```
apple_pin: apple_model.json is stale:
  ios/Podfile has changed (its SHA-1 is 53a6aebc…, the model was pinned from 3ba3a73b…)
  plugin url_launcher_ios is 6.4.1 in pubspec.lock (the model has 6.4.2)
  pod GoogleMaps is 9.5.0 in ios/Podfile.lock (the model has 9.4.0)
Pin again and commit the result:
  bazel run //:apple_pin
```

## Who writes it, and why the bytes do not depend on the host

The pin runs CocoaPods with the gems of its own `Gemfile.lock` (`tools/apple_pin/`: CocoaPods 1.16.2,
`json` 3.2.0 and every gem under them, with their sha256), in one of two places:

- **The container** (`--docker`, the default when `docker version` reaches a server): the image of
  `tools/apple_pin/Dockerfile`, the official Ruby image by digest with the locked gems installed. It is
  built once per content of the three files and tagged `rules_flutter_apple_pin:<hash>`. The app is
  mounted at its own path, the pub cache and Flutter's `podhelper.rb` read only. Where the Flutter SDK
  has no iOS artifacts (Linux), the two engine directories `podhelper.rb` lists
  (`bin/cache/artifacts/engine/ios` and `ios-release`) are stood in for by empty slices of the names the
  SDK ships (`ios-arm64`, `ios-arm64_x86_64-simulator`). CocoaPods' home, its download cache and the
  hashes live in the Docker volume `rules_flutter_apple_pin`, or in `--cache-dir`.
- **The local Ruby** (`--local`, the default when there is no Docker, as on a Mac without it): Bundler
  installs the locked gems once (into Bundler's own place, or `<cache-dir>/gems`) and runs the pin under
  them. CocoaPods keeps its own home and cache (`~/.cocoapods`, `~/Library/Caches/CocoaPods`) unless
  `--cache-dir` is given. It needs the SDK's iOS artifacts (`flutter precache --ios`).

It never runs the `pod` on `PATH`, and `pin.rb` refuses to run unless Bundler runs it with a lock of
the same bytes as its own `Gemfile.lock` and the loaded gems are the locked versions: `ruby pin.rb`
alone, or an image built from another lock, stops with `pin.rb runs only under Bundler with …`. A pin
depends on its gems, not on its host: for a pod that comes from
a path (every Flutter plugin) CocoaPods writes the podspec again as JSON and puts the SHA-1 of that text
into `Podfile.lock`, and the `json` gem changed how it writes an empty array between 2.7.2 and 3.2.0. With
the same gems, Linux and macOS write the same model and the same `Podfile.lock`; with the runner's own
CocoaPods 1.17.0 and `json` they do not. Paths in the model are written against named roots, so the
places of the app, the pub cache and the SDK do not matter either.

If neither Docker nor `bundle` is there, the pin says so and stops.

The image's Debian packages (`git`, `curl`, `ca-certificates`, `unzip`, `xz-utils`, `bzip2`, `rsync`,
`file`, `build-essential`) are what Debian 12's archive serves when the image is built, not pinned one
by one: the archive keeps only the newest build of each package, so a pinned version would stop the image
from building at Debian's next point release. They do not decide the model's bytes. `curl` and `git`
fetch what the model records by its sha256 or commit, whoever fetched it; `build-essential` compiles the
gems' C parts, whose output their locked source decides; `rsync` and `file` copy and identify files
CocoaPods already chose. Only an unpacker (`unzip`, or `tar` with `xz` and `bzip2`) could reach the
model, by unpacking an archive into another tree, and the macOS leg unpacks with macOS's own `unzip` and
`bsdtar` and writes the same bytes; an image that unpacked differently would fail the e2e app's
`--reproduce`.

## Staleness

Two checks see a stale model, and they see different things:

| What changed | `bazel run //:apple_pin -- --check` | a build (the `apple_model` extension, at analysis) |
|---|---|---|
| A plugin with an iOS side added | yes | yes: every iOS plugin of the app's Dart graph must be one the model holds |
| A plugin with an iOS side removed | yes | no |
| A plugin's version | yes | no |
| `ios/Podfile` | yes | no |
| A pod's version in `ios/Podfile.lock` (`pod update`) | yes | no |
| The `json` gem of whoever ran `pod install` (pods' checksums) | no, by design | no |
| A source file added to or removed from a plugin of the workspace (below) | no | yes: refused, with the pin command |

A build sees only the app's plugin names and refuses what it cannot build, a plugin the model does not
hold; versions, the Podfile and the pods are `--check`'s, which CI runs.

`--check` compares the committed model with the app as it is, and only in what does not depend on whose
gems ran CocoaPods:

| Compared | Now | In the model |
|---|---|---|
| The Podfile | SHA-1 of `ios/Podfile` (what CocoaPods calls its checksum) | `podfile.checksum` |
| The plugins with an iOS side | names from `.flutter-plugins-dependencies` (`plugins.ios`), versions from `pubspec.lock` | `pub_packages.<name>.version` |
| The pods | root names and versions under `PODS` in `ios/Podfile.lock` | `pods.<target>.specs` (first spec's root) and `version` |

It never compares `podfile.lock_sha256` or a pod's `checksum`: a developer's own `pod install` with
another `json` gem rewrites both without any change to the app, and the model stays right. A package of
`pubspec.lock` that has no iOS side can change without a new pin.

## Schema

The file is JSON written by Ruby's `JSON.pretty_generate`: keys sorted at every level, two-space indent,
a newline at the end. `schema` is its number, now **1**.

- Within a number, fields are only **added**. A field added after a reader was written is optional for
  it: a reader ignores keys it does not know and treats a missing one as absent.
- A field is renamed, removed or changes its meaning only with a new number.
- A reader that meets a number it does not know stops, names both numbers and says to pin again; it
  never guesses. `--check` says `apple_model.json has schema 2 and this tool reads schema 1. Pin again
  and commit the result: bazel run //:apple_pin`; the `apple_model` extension is to say the same in its
  words, as the Android model's does (`//:android_model.json has schema 1 and these rules read schema
  4. Pin again: ...`).

Conventions every field follows:

- **Named roots.** A path is `<root>:<relative path>`: `pods:` (the app's `ios/Pods`), `app:` (the
  directory of `pubspec.yaml`), `pub:` (the pub cache), `flutter:` (the Flutter SDK). Inside a setting's
  value the same roots are written `${RDF_ROOT:<root>}/`. `abs:` marks a path under none of them, a
  machine's own path; a reader refuses it. A path inside a pod (sources, headers, resources) is relative
  to the pod's root.
- **Directories** end in `/` (a bundle, an asset catalog, an `.lproj`).
- **Settings per configuration** are `{"*": <what every configuration shares>, "<Debug|Profile|Release>":
  <what differs>}`, or only `"*"` when they agree.
- **Booleans** are `true` or `false`. A model written before 2026-11-28 by the pin's prototype wrote
  `false` as `null` in maps it built (`build.static_framework`, `build.uses_swift` of a pod without Swift,
  `features.deprecated`, the `installation_options`). A reader treats an absent or `null` boolean as
  `false`.

### Top level

| Field | Written from | Read by |
|---|---|---|
| `schema` | the pin | every reader, first |
| `tools.cocoapods` | `Pod::VERSION` | diagnostics |
| `podfile.checksum` | `PODFILE CHECKSUM` of the lock CocoaPods wrote: the SHA-1 of `ios/Podfile` | `--check` |
| `podfile.lock_sha256` | sha256 of that `Podfile.lock` | diagnostics only; it moves with the `json` gem (see "Staleness") |
| `podfile.installation_options` | the Podfile's `install!` options, as CocoaPods evaluated them | diagnostics |
| `podfile.spec_repos` | `SPEC REPOS` of the lock: which pods come from which spec repository | diagnostics |
| `pub_packages.<plugin>` | `.flutter-plugins-dependencies` (`plugins.ios`) and `pubspec.lock`: `version`, `source`, `dir` (the plugin's directory, `pub:`), and for a hosted package `sha256` and `archive` (its pub.dev URL) | the targets (a plugin's pod is fetched as its pub archive); `--check` (`version`) |
| `pods.<pod target>` | one entry per `Pod::PodTarget` CocoaPods installs (below) | the targets; `--check` (`specs`, `version`) |
| `aggregate_targets.<name>` | one entry per `Pod::AggregateTarget` (`Pods-Runner`, below) | the targets |
| `pods_project.build_settings` | what the Pods project sets for every target in it, per configuration (`POD_CONFIGURATION_DEBUG=1`, the default C and C++ standards); Xcode adds these to each pod's own settings | the targets |

### A pod target

| Field | Written from |
|---|---|
| `version` | the pod's version |
| `checksum` | the pod's checksum in `Podfile.lock` (for a path pod, the SHA-1 of its podspec JSON: gem-dependent) |
| `source` | where its files come from: `{path}` for a local pod (a plugin, `Flutter`); `{http, type, flatten, sha256, size, spec_sha256?, spec_sha1?}` for an archive; `{git, tag?, branch?, commit, archive, strip_prefix, sha256, size}` for a GitHub repository, fetched as GitHub's archive of the commit; `{git, tag?, commit, submodules: true}` for a repository with submodules, fetched with git; `{unsupported: [keys]}` otherwise. `sha256` and `size` of an archive are of the file CocoaPods' downloader fetched; only an archive CocoaPods did not fetch in that run (its cache had the pod, or a git source) is downloaded by the pin to hash it |
| `specs` | the active specs, the root and its subspecs (`GoogleMaps`, `GoogleMaps/Maps`) |
| `subspecs` | `all` library subspecs of the pod and its `default` ones |
| `platform` | `name` and `deployment_target` CocoaPods gave the target |
| `build` | `should_build`, `linkage` (`static`, `dynamic`), `packaging` (`framework`, `library`), `static_framework`, `uses_swift`, `swift_version` (what CocoaPods computed; Xcode's language mode is the reader's to derive), `swift_versions` (the podspec's), `module_name`, `product_name`, `defines_module` |
| `sources`, `non_arc_sources` | the files CocoaPods' file accessors matched, the compile phase of its Pods project checked against them |
| `compiler_flags_by_file` | per-file flags of the compile phase, by flag words |
| `compiler_flags` | the podspec's `compiler_flags`, as words |
| `headers` | `all`; `public` and `mapped`, include path to file (`header_dir`, `header_mappings_dir` and subspecs applied by CocoaPods); `private`; `project` |
| `header_dir`, `header_mappings_dir` | the podspec's |
| `module_map` | the pod's own module map, if it ships one |
| `generated_module_map`, `generated_umbrella_header`, `generated_prefix_header` | the texts CocoaPods generated under `Target Support Files` |
| `generated_info_plist` | The `Info.plist` text CocoaPods generated for the pod's framework, with Xcode's variables as CocoaPods wrote them (`${PRODUCT_BUNDLE_IDENTIFIER}`, `${EXECUTABLE_NAME}`, `${CURRENT_PROJECT_VERSION}`, `${PODS_DEVELOPMENT_LANGUAGE}`, `${PRODUCT_NAME}`; `CFBundleShortVersionString` is the pod's version, `CFBundlePackageType` `FMWK`). Present only when CocoaPods built the pod as a framework and wrote one. Recorded, not read yet: the rules write the same keys and values from `version` (see ios-pods-from-model.md) |
| `prefix_header_contents`, `prefix_header_file` | the podspec's |
| `resources` | loose resources |
| `resource_bundles.<bundle>` | `files` as the bundle's target in the Pods project copies them (CocoaPods has dropped what lies inside an asset catalog or `.lproj` it lists whole), `settings` of that target per configuration, and `generated_info_plist` (the bundle's `Info.plist` as CocoaPods wrote it, `CFBundlePackageType` `BNDL`, `CFBundleVersion` `1`; recorded, not read yet) |
| `privacy_manifests` | every `.xcprivacy` among resources and bundles |
| `vendored` | `xcframeworks` (`path`, and per slice `identifier`, `platform`, `variant`, `archs`, `path`, `binary`, `package`, `linkage` from CocoaPods' reading of the Mach-O), `static_frameworks`, `dynamic_frameworks`, `static_libraries`, `dynamic_libraries` |
| `frameworks`, `weak_frameworks`, `libraries` | system frameworks and libraries the podspec names |
| `requires_arc` | the podspec's value, `patterns` when it lists files |
| `pod_target_xcconfig`, `user_target_xcconfig` | the author's settings as written |
| `flags` | the same split into words: `pod`, `user`, and `target` (what the Pods project sets on the pod's target, where a Podfile's `post_install` writes) |
| `xcconfig` | CocoaPods' xcconfig of the target per configuration |
| `build_settings` | the target's build settings in the Pods project, per configuration |
| `dependencies` | the pod targets it depends on |
| `features` | what the targets may not build, so that a reader can refuse by name: `prepare_command` (its script), `script_phases`, `on_demand_resources`, `test_specs`, `app_specs`, `info_plist` (the podspec sets `info_plist`), `deprecated`, `subspec_count` |

### An aggregate target

| Field | Written from |
|---|---|
| `user_targets` | the app's targets it serves (`Runner`) |
| `platform` | `name`, `deployment_target` |
| `linkage`, `packaging` | how CocoaPods builds it |
| `pods` | its pod targets, per configuration |
| `xcconfig` | its xcconfig per configuration (what the app target gets) |
| `embed_frameworks` | the frameworks CocoaPods embeds into the app, per configuration |
| `copy_resources` | the resources CocoaPods copies into the app, per configuration |
| `build_settings` | its target's settings in the Pods project |

## A plugin of the workspace (`path:`)

A plugin the app takes by `path:` from a directory of its own workspace is built from the model like a
hosted one, with the same flags, module map, `Info.plist` and linkage, but in a package of the main
repository: an edit of its Swift or Objective-C file is an ordinary build, and only that file's compile
and what depends on it run again.

What it needs:

- The plugin lives under the app's directory (the directory of `pubspec.yaml`), for example
  `plugins/my_plugin` with `path: plugins/my_plugin` in `pubspec.yaml`. The pin mounts only the app's
  directory and the pub cache, and writes the plugin's directory as `app:plugins/my_plugin`.
- The plugin's directory has a `BUILD.bazel` that declares its pod:

  ```starlark
  load("@apple_model//:defs.bzl", "flutter_ios_plugin_pods")

  flutter_ios_plugin_pods()
  ```

  The pod's targets are then in that package (`//plugins/my_plugin:my_plugin`, its `.framework`), and
  `@apple_model//:my_plugin` points at them, so the app depends on it as on any pod.
- After a source file of the plugin is added, removed or renamed, pin again. The model holds the plugin's
  file list as CocoaPods matched it; stock builds a new file only after `pod install`, and these rules
  only after a new pin.

What the refusals mean. Each names the plugin or pod and stops the build at analysis; a pin that holds a
plugin it cannot build still loads, so `bazel run //:apple_pin` runs to write it again.

| The message says | Why | What to do |
|---|---|---|
| the plugin comes from `<dir>`, outside the workspace | Bazel builds only files inside the workspace | move the plugin under the app's directory, `flutter pub get`, pin again; or take it from a pub server |
| the plugin comes from `<dir>`, outside the app's directory, and the pin wrote it as a path of this machine (`abs:`) | the pin sees only the app's directory | move it under the app's directory and pin again |
| the plugin is a git dependency of the app | a plugin from git is not built from the model yet | take it from a pub server, or by `path:` from a checkout under the app's directory, and pin again |
| the plugin is a `<kind>` dependency of the app | only hosted and `path:` plugins are built from the model | the same |
| the pod is of the plugin in `<dir>`, ... and is built in that package, which has no BUILD file | its targets are declared in its own package | write the `BUILD.bazel` above |
| `//<dir>` calls `flutter_ios_plugin_pods()`, and the pin has no pod of this directory | the directory is not a plugin of the app the model holds, or has no podspec | pin again, or take the call out |
| the model lists files of it that are not on disk | a source was removed or renamed after the pin | pin again |
| files beside its sources are not in the model, so they would not be built | a Swift, Objective-C, C or C++ file or header was added after the pin | pin again |
| its podspec has a `prepare_command` | CocoaPods runs it in the plugin's directory at every `pod install`; the rules do not run a script in the workspace | do what it does in the plugin's files, take it out of the podspec, pin again |
| its podspec adds entries to the `Info.plist` of its framework (`info_plist`) | the rules write the framework's `Info.plist` from the model and would leave those entries out; this holds for every pod, hosted or not | take the pod out of the Podfile, or build the app with stock tooling |

## Hosts and limits

- Linux needs Docker (or Ruby with Bundler and the iOS artifacts); macOS needs Ruby with Bundler, or
  Docker. Neither needs Xcode. The network is needed for what CocoaPods has not cached.
- The model does not follow the Flutter line while the plugins stay: `e2e/apple_pin`'s one model serves
  3.47.7 and 3.50.1, whose `flutter pub get` moves only the packages the SDK pins
  (`line_3_50/pubspec.lock`).
- The pin costs what `pod install` costs and a little: for an app of 27 pods, 2.3 to 2.6 s when nothing
  changed. From empty caches CocoaPods' own downloads take nearly all the time.
- CocoaPods writes what `pod install` writes: `ios/Pods/`, `ios/.symlinks/`, `ios/Podfile.lock` (the
  generated text, above),
  `ios/Flutter/Flutter.podspec`, and on the first run its build phases into `Runner.xcodeproj`.
- Not tried: CocoaPods plugins named in a Podfile (`plugin 'cocoapods-…'`), private spec repositories
  (they need credentials in the container), `use_modular_headers!`, macOS desktop (`macos/Podfile`).

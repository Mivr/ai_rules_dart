# iOS: CocoaPods plugins from the pinned model

An iOS app in CocoaPods mode can build its plugins from a description that CocoaPods writes once, the
*model* (`apple_model.json`): the pin step (`bazel run //:apple_pin`) runs CocoaPods' own installer and
writes down what it computed (each pod's files, header layout, settings, linkage, resources). Bazel
builds from the result, one library per pod. No podspec, Podfile or `Podfile.lock` is read by the rules, and nothing
of CocoaPods runs in a build.

This is opt-in. An app that declares no model builds its plugins' Apple code as before, from their
`flutter.pub` packages.

This page is the build side. How the model is written (the pin step, a `flutter_apple_pin` target
beside the app), checked and what it holds is in [apple-model.md](apple-model.md).

## Declaring the model

```python
# MODULE.bazel
apple_model = use_extension("@rules_flutter//flutter:ios.bzl", "apple_model")
apple_model.pin(model = "//:apple_model.json")
use_repo(apple_model, "apple_model")
```

`apple_model.pin` takes:

| Attribute | |
|---|---|
| `model` | The model, checked in. |
| `lock` | The app's `pubspec.lock`; the one beside the model unless given. The pin is compared with it (see "Errors"). |
| `name` | The hub repository's name, `apple_model` unless given. An app with two Podfiles pins twice under two names. |
| `pin_target` | The name of the pin target in the model's package, `apple_pin` unless given; error messages name it. |

```python
# BUILD.bazel, beside pubspec.yaml and ios/
load("@apple_model//:defs.bzl", "flutter_ios_app")
load("@rules_flutter//flutter:defs.bzl", "flutter_application")

flutter_application(name = "my_app", main = "lib/main.dart", deps = [...])

flutter_ios_app(
    name = "app",
    application = ":my_app",
    bundle_id = "com.example.myapp",
)
```

`flutter_ios_app` of the pin's repository is the macro of `@rules_flutter//flutter:ios.bzl` with one
argument set: `apple_model`, the pin. Every other argument is that macro's. Two differ in their
default, and one is there only with a model:

| Argument | With a model |
|---|---|
| `aggregate` | The aggregate target of the Podfile the app links. `Pods-Runner`, the one of the `Runner` target of a stock project, unless given. |
| `minimum_os_version` | The deployment target of the Podfile (`platform :ios, '15.0'`), which the pods are built for. Another value is an analysis error. |
| `pod_linkage` | Only with a model. Unset, debug builds link the pods as CocoaPods links them and profile and release builds link every pod into the app binary; `"static"` links every pod into the app binary in debug too (for tests, see "Release and profile builds"). |

## What the build does

- **One repository per source of the pin**: an archive by its sha256, a git commit, a hosted plugin
  by the hash pub recorded. A repository is told the labels of the pods its own pods depend on and of
  no other, so adding a plugin fetches what it adds.
- **One library per pod**, named as the pod, in the hub: `@apple_model//:FirebaseCore`. Swift,
  Objective-C and both in one module; resource bundles with their privacy manifests; binary
  frameworks by the linkage CocoaPods read from them. The engine is the pod `Flutter`.
- **CocoaPods' own linkage in debug.** A pod CocoaPods links dynamically is a framework in the
  app's `Frameworks/` (`@apple_model//:AppAuth.framework`); a pod that declares `static_framework`
  (most plugins) is in the app binary. Profile and release link every pod into the app binary (see
  "Release and profile builds").
- **The flags Xcode passes**: the pod author's settings, the settings of the pod's target in the Pods
  project (a Podfile's `post_install` writes there) and the Pods project's own, per configuration:
  `-c dbg` and `fastbuild` are CocoaPods' Debug, `-c opt` its Release, and with
  `--@rules_flutter//flutter:profile` its Profile.
- **The app's Dart packages bring no Apple code of their own.** `flutter_ios_app` builds the app's
  Dart side in a configuration where a plugin package contributes neither its Apple library nor its
  privacy manifest: the pods are the plugins' native side. The registrant is generated from the
  plugins of the Dart graph, as without a model.

`@apple_model//:defs.bzl` also has `PODS` (every pod of the pin) and `FRAMEWORK_PODS` (the ones linked
as dynamic frameworks), for a `build_test` over every pod.

## Release and profile builds

`-c opt` is a release build and `-c opt --@rules_flutter//flutter:profile` a profile build, for a
device with `--ios_multi_cpus=arm64`:

```sh
bazel build -c opt --ios_multi_cpus=arm64 //:app_device
bazel build -c opt --ios_multi_cpus=arm64 --@rules_flutter//flutter:profile //:app_device
```

What is linked how:

| | Debug | Profile and release |
|---|---|---|
| A pod CocoaPods links dynamically | its own framework in `Frameworks/` | in the app binary |
| A pod that declares `static_framework` | in the app binary | in the app binary |
| A vendored dynamic framework or XCFramework | embedded | embedded (it cannot be linked statically) |
| A vendored static framework (`GoogleMaps`) | in the binary of whoever depends on it | in the app binary |
| A pod's resource bundles and their privacy manifests | inside the pod's framework, or at the app root for a pod in the app binary | at the app root, where code in the app binary finds them, as CocoaPods places them with `use_frameworks! :linkage => :static` |
| The engine | `Flutter.framework`, the JIT engine (simulator) | `Flutter.framework`, the profile or release AOT engine (device) |
| The app's Dart code | `App.framework` with the kernel | `App.framework` with the app's AOT snapshot |

The static shape is the S9 decision for release: one image to load at start, and nothing of a pod
twice. Every pod's library is `alwayslink`, so the link force-loads all of its objects; with
`-dead_strip` what the plugins register at load time stays, because the registrant names each
plugin class and the Objective-C runtime's class lists are kept.

The pods get the per-configuration settings of the model: `POD_CONFIGURATION_RELEASE=1` or
`POD_CONFIGURATION_PROFILE=1`, the Pods project's definitions of that configuration, and Swift with
whole-module optimization. No bitcode flag is passed (Xcode has not built bitcode since Xcode 14).

`NDEBUG` differs from stock. Bazel's `-c opt` defines it for every C, C++ and Objective-C file, so
a pod's C `assert()` is compiled out. Xcode's Release and Profile define no `NDEBUG` for the Pods
project or the runner, so there a failed `assert()` stops the app. `NS_BLOCK_ASSERTIONS=1` (no
`NSAssert`) is the same on both sides. `--copt=-UNDEBUG` gives stock's behaviour back for every
file of the app; it leaves the build's tools alone. `--objccopt=-UNDEBUG` would miss a pod's
plain C files, such as nanopb's. The optimization level differs too: Xcode compiles pods with
`-Os`, Bazel with `-O2`. Here that made the app binary 0.09% larger, so the rules keep Bazel's
level.

**Signing.** rules_apple builds no device bundle without a provisioning profile and signs with the
one it is given, which is the released path of `flutter_ios_app`: `provisioning_profile = ...` (see
the README's "Running on an iOS device"). The bundle `flutter build ios --release
--no-codesign` gives, not signed at all, is rules_apple's `features = ["disable_legacy_signing"]`; a
profile is still required, and rules_apple embeds it as `embedded.mobileprovision`. The rules leave
that file as rules_apple writes it; a bundle signed later needs the real profile in its place. `e2e/ios_pods` builds
`//:app_device` that way with an empty stand-in for the profile, and analyses `//:app_device_signed`,
the same app signed from the profile.

Debug apps keep CocoaPods' own linkage. `pod_linkage = "static"` on the pin's `flutter_ios_app`
gives a debug build the static shape too; it is there for tests (`//:app_static` of
`e2e/ios_pods`): Flutter has no release mode on a simulator, so this is how the release shape
launches there.

Proven in CI (Xcode 26.6, Flutter 3.47.7): `//:app_device` builds and links in release and in
profile. Its bundle embeds no pod framework, and each pod's code is in exactly one image. The
classes the registrant names are in the app binary. Every Mach-O is arm64. Against stock's
`--no-codesign` bundle, the bundle has the same privacy manifests and is 5 to 6% smaller.
`//:app_static` launches on the simulator and its plugins answer as stock's do. Besides the pod
frameworks and the bundles moved to the app root, the bundle differs from stock's in these ways:
- The executable is named after the target.
- `Flutter.framework` has no `Headers` or `Modules`.
- `App.framework` is not signed.
- The `embedded.mobileprovision` stand-in is present.
- The resource bundles' `Info.plist` files have no build keys.
- The app's `Info.plist` has the macro's defaults for the versions and `UIDeviceFamily`. Like
  stock's, it has `UIRequiredDeviceCapabilities = [arm64]` unless the app's own `Info.plist`
  declares the key.

Not proven: signing with a real identity, a launch on a device, App Store validation (`altool`,
Transporter) of the bundle.

## Errors

A model that does not match the app stops the build of the app, not the loading of its package (so
the pin step can still run there). A plugin that `pubspec.lock` has at another version than the pin
was written for, or no longer has:

```
apple_model: //:apple_model.json is stale: //:pubspec.lock has other versions of the app's iOS
plugins than it was written for:
  url_launcher_ios 6.4.2 (pubspec.lock has 6.4.3)
Pin again: `bazel run //:apple_pin`.
```

A plugin of the app that the pin does not know (added after the pin):

```
flutter_ios_app: //:app: the pinned model //:apple_model.json is stale: the app's iOS plugin
url_launcher_ios is not in it. The model is written from the app's pubspec.lock and Podfile.
Pin again: `bazel run //:apple_pin`.
```

Of the three things the pin step's `--check` compares (the plugin list, the Podfile's checksum, the
pods' names and versions), a build sees the first: the plugins' versions where the hub is made, and
their names where the app's Dart graph is analysed. It does not see the Podfile or `Podfile.lock`:
an edited Podfile and a pod at another version are `--check`'s to find.

A plugin that ships no podspec has no pod: CocoaPods skips it and a stock build registers none of
its classes. The build names it and asks for it in `exclude_plugins`.

What the model holds and the rules cannot build stops the pod's library, naming the pod and the
setting:

```
apple_model: pod Foo of //:apple_model.json cannot be built by these rules:
  - the setting OTHER_LDFLAGS of its podspec (pod_target_xcconfig) is not one these rules map
```

`bazel query 'attr(tags, "rdf-unsupported", @apple_model//...)'` lists such pods without building;
a tag `rdf-differs=...` marks a flag known to differ from Xcode's without stopping the build.

## Limits

- Hosted plugins only. A plugin from a path or from git, and a pod inside the app's own directory,
  stop the extension with a message.
- The `rules_apple` backend only.
- Debug builds are proven on the simulator. For profile and release device builds, what is
  proven and what is not is at the end of "Release and profile builds".
- Configurations other than Debug, Profile and Release (flavors) are mapped only when the Podfile
  gives every configuration the same pods.
- Podspec script phases, on-demand resources, a prefix header file, vendored dynamic libraries and
  compiler flags that differ per file are not built; a pod with one of them is refused by name.
- The `Info.plist` of a pod's framework and of each resource bundle is written from the pod's
  `version` with CocoaPods' fixed keys; the text the pin records (`generated_info_plist`) is not read
  yet. For every pod of the e2e apps the two give the same keys and values, and on a Mac the 18
  framework plists of `e2e/ios_pods` have the keys and values of Xcode's. What the recorded text could
  add is a podspec's own `info_plist` entries, which CocoaPods merges into the framework's plist; such
  a pod (`features.info_plist`) builds without them.

## Linux

Nothing Apple runs on Linux, but the whole graph is analysed there: an execution platform for macOS
and a declared Xcode version are enough (`e2e/ios_pods/.bazelrc`, `--config=linux_analysis`).
`bazel build --nobuild` and `bazel aquery` then see every compile and link of the app.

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
default:

| Argument | With a model |
|---|---|
| `aggregate` | The aggregate target of the Podfile the app links. `Pods-Runner`, the one of the `Runner` target of a stock project, unless given. |
| `minimum_os_version` | The deployment target of the Podfile (`platform :ios, '15.0'`), which the pods are built for. Another value is an analysis error. |

## What the build does

- **One repository per source of the pin**: an archive by its sha256, a git commit, a hosted plugin
  by the hash pub recorded. A repository is told the labels of the pods its own pods depend on and of
  no other, so adding a plugin fetches what it adds.
- **One library per pod**, named as the pod, in the hub: `@apple_model//:FirebaseCore`. Swift,
  Objective-C and both in one module; resource bundles with their privacy manifests; binary
  frameworks by the linkage CocoaPods read from them. The engine is the pod `Flutter`.
- **CocoaPods' own linkage.** A pod CocoaPods links dynamically is a framework in the app's
  `Frameworks/` (`@apple_model//:AppAuth.framework`); a pod that declares `static_framework` (most
  plugins) is in the app binary.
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
- Proven for debug builds on the simulator. A release build takes the same link shape for now.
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

# ios_spm

A reference for how **stock** Flutter builds an iOS app in its default Swift Package Manager (SwiftPM)
mode. `../ios_pods` records the CocoaPods mode only (its pubspec turns SwiftPM off). This workspace
has no Bazel rule and no Bazel build of plugin native code (no `MODULE.bazel`): it is the stock
project, the description of the app stock builds from it, and a nightly check that a fresh stock
build still matches that description.

## What is here

| Path | What it is |
| --- | --- |
| `ios/` | The project `flutter create --platforms=ios .` writes on Flutter 3.47.7, with the plugins' SwiftPM packages resolved in `ios/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved`. |
| `pubspec.yaml`, `pubspec.lock` | The plugins below, at the versions of `../ios_plugin_matrix`. No `enable-swift-package-manager: false`. |
| `describe_app.sh` | Writes the normalised description of a built `.app`. |
| `expected_description.txt` | The description of the stock simulator debug build on Flutter 3.47.7. |
| `check_description.sh` | Compares a new description with the checked-in one; prints a diff and exits 1 when they differ. |
| `check_test.sh` | Tests the check over fixtures (a plugin, a bundle, a framework or a privacy manifest removed). Runs anywhere. |

`../../tools/ios_bundle/listing.sh` holds `listing` (a line per file, Mach-O files by architectures and
links) and `plist_keys`; leg E of `ios_pods` in `flutter-full.yaml` and `describe_app.sh` both source it.

## What each plugin covers

| Plugin (version) | Class the registrant registers | What the description shows for it |
| --- | --- | --- |
| `url_launcher_ios` 6.4.2 | `URLLauncherPlugin` (Swift) | its class, `url_launcher_ios_url_launcher_ios.bundle` and its privacy manifest |
| `image_picker_ios` 0.8.13+14 | `ImagePickerPlugin` (Swift) | its class, `image_picker_ios_image_picker_ios.bundle` and its privacy manifest |
| `sentry_flutter` 10.2.0 | `SentryFlutterPlugin` (Swift) | its class, and `Frameworks/Sentry.framework` (a dynamic framework SwiftPM embeds) with its privacy manifest |
| `firebase_core` 5.1.0 | `FLTFirebaseCorePlugin` (Objective-C) | its class and the `Firebase_*`, `GoogleUtilities_*`, `GoogleDataTransport_*`, `Promises_*` and `nanopb_*` resource bundles with their privacy manifests |
| `firebase_messaging` 17.0.1 | `FLTFirebaseMessagingPlugin` (Objective-C) | its class, `firebase_messaging_firebase_messaging.bundle` and `Firebase_FirebaseMessaging.bundle` |
| `package_info_plus` (a dependency of `sentry_flutter`) | `FPPPackageInfoPlusPlugin` | its class and bundle |

### A plugin left out: `google_sign_in_ios`

`google_sign_in_ios` 6.3.8 is not in this app. With `firebase_messaging` 17.0.1 stock cannot resolve the
SwiftPM packages: `firebase_messaging` needs `firebase-ios-sdk` 13.1.1, which needs `gtm-session-fetcher`
4.0.0 to below 6.0.0, and `google_sign_in_ios` needs `googlesignin-ios` 9.0.0 to below 10.0.0, whose
versions all need `gtm-session-fetcher` below 4.0.0. `flutter build ios` stops with
`Xcode failed to resolve Swift Package Manager dependencies`. (Found building this workspace on Flutter
3.47.7 with Xcode 27.2.)

## The description

`describe_app.sh <Runner.app> <GeneratedPluginRegistrant.m>` writes sections:

1. the Mach-O files under `Frameworks/` (architectures and the @rpath/@executable_path libraries they link);
2. the other Mach-O files (`Runner`, `Runner.debug.dylib`, `__preview.dylib`);
3. the image that defines each class `GeneratedPluginRegistrant.m` registers (a debug build links
   every plugin into `Runner.debug.dylib`);
4. the resource bundles (`*.bundle`);
5. the privacy manifests, with their paths and sha256;
6. every other file's path;
7. `Info.plist` through `plutil -p`.

Nothing that differs between two builds is in it: code signatures (`_CodeSignature`) are left out, hashes
are only of the privacy manifests (copied verbatim from the packages), and the `Info.plist` keys of the
build machine and Xcode (`BuildMachineOSBuild`, `DT*`) are removed. Two stock builds in a row, with
`flutter clean` between them, give byte-identical descriptions. An image's own install name (`otool -D`, every architecture) is not a link (a hosted Xcode gives some
frameworks a temporary path for it). Of the libraries a Mach-O file links, only
the `@rpath` and `@executable_path` ones are kept: system libraries (`/usr/lib`, `/System`) come from the
SDK of the Xcode that built it, and any other absolute path (`otool -L` of a framework can print the
build machine's temporary directory as a name) is the machine's. So the description is the same on
another Xcode.

## Check a build

```sh
cd rules_flutter/e2e/ios_spm
flutter precache --ios && flutter pub get
flutter build ios --simulator --debug
./describe_app.sh build/ios/iphonesimulator/Runner.app ios/Runner/GeneratedPluginRegistrant.m > /tmp/description.txt
./check_description.sh /tmp/description.txt
./check_test.sh          # the check itself, on fixtures
```

## Regenerate

When stock Flutter, a plugin version or the Xcode line changes on purpose, on a Mac with Xcode and
Flutter 3.47.7:

```sh
cd rules_flutter/e2e/ios_spm
flutter clean && flutter pub get
flutter build ios --simulator --debug
./describe_app.sh build/ios/iphonesimulator/Runner.app ios/Runner/GeneratedPluginRegistrant.m > expected_description.txt
git diff expected_description.txt ios/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved pubspec.lock
```

A plugin bump also changes `pubspec.lock` and `Package.resolved`; check all three in together.

## In CI

The leg `ios_spm, Flutter 3.47.7` of `.github/workflows/flutter-full.yaml` is nightly only (it has no
core row): it builds this project with stock, runs `check_test.sh`, checks the description, and then
shows the check failing on a copy of the app without a resource bundle and without a plugin's class.

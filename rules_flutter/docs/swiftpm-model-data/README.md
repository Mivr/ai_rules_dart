# Raw data for the SwiftPM model design

Measured on 2026-12-12 on macOS 27.2.1 / arm64 with Apple Swift 6.4.2
(`swift --version`), for [`../swiftpm-model.md`](../swiftpm-model.md). The paths of the measuring
machine are replaced by `<root>`.

| Path | What |
|---|---|
| `plugins/<plugin>__<dir>__<plugin>.dump.json` | `swift package dump-package` of each `ios/` or `darwin/` plugin manifest of `e2e/ios_plugin_matrix` that has one (11 of 14 plugins; `google_maps_flutter_ios`, `flutter_inappwebview_ios` and `google_mlkit_commons` have none) |
| `plugins/*.describe.json` | `swift package describe --type json`, for `firebase_core`, `firebase_auth`, `google_sign_in_ios`, `sentry_flutter`, `stripe_ios` |
| `packages/<name>@<rev>.{dump,describe,deps}.json` | `dump-package`, `describe --type json` and `show-dependencies --format json` of each of the 20 package checkouts those plugins reach (`<rev>` is the first 12 hex digits of the checked-out commit) |
| `parser_plugins.json`, `parser_packages.json` | the result of `parse_swiftpm_package` (strict, the entry point package spokes use) and `parse_swiftpm_plugin_package` (lenient, the plugin spoke's) for each manifest |
| `tally.json` | counts over the files above |
| `linux/` | the same 20 packages run with the `swift:6.4.2` image on Linux, compared with the files above, with wall times (`linux/RESULTS.md`, `linux/reproduce.sh`) |

## How it was made

1. Download each plugin from pub.dev at the version in `e2e/ios_plugin_matrix/pubspec.yaml`
   (`https://pub.dev/api/archives/<name>-<version>.tar.gz`), each in its own empty directory.
2. Stock Flutter generates the `FlutterFramework` package that every plugin manifest names with
   `path: "../FlutterFramework"`. A stand-in was written next to each plugin: a package named
   `FlutterFramework` with one empty Swift target and the product `FlutterFramework`. `firebase_auth`,
   `cloud_firestore` and `firebase_messaging` also name `../firebase_core`, so a copy of the plugin
   was put beside each.
3. In each plugin directory: `swift package dump-package`, `swift package describe --type json` and
   `swift package resolve`. The packages `resolve` checked out under `.build/checkouts/` were copied
   to separate directories, and `dump-package`, `describe --type json` and
   `show-dependencies --format json` were run in each.
4. The parser results come from a throw-away Bazel package under `flutter/` that loaded
   `flutter/private/swiftpm_manifest.bzl` and printed `parse_swiftpm_package` and
   `parse_swiftpm_plugin_package` for each manifest text (not committed). The first refusal is
   `error`.

In the committed `describe.json` files each target's `sources` list is replaced by `sources_count`
(the lists are 5,000 file names, and the counts in `tally.json` were taken before the replacement).

Downloaded manifests are data: they were only read, and the tools' output was only read as JSON.
`describe` and `show-dependencies` report absolute paths; the model must never carry them (design
page, "Remote cache").

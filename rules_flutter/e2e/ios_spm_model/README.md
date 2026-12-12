# ios_spm_model

An iOS app with `firebase_core` 5.1.0 and `firebase_messaging` 17.0.1, built through
`flutter_ios_app` with the plugins' SwiftPM packages taken from `swiftpm_model.json`
(slice 6 of `../../docs/swiftpm-model.md`).

- `swiftpm_model.json` is what `bazel run //:swiftpm_pin` writes (needs `flutter pub get` and a
  Swift toolchain). `bazel run //:swiftpm_pin -- --check` needs `flutter pub get` (it reads the
  gitignored `.flutter-plugins-dependencies`) but no Swift toolchain.
- `MODULE.bazel` declares `flutter.swiftpm_model(...)` and maps each product the plugins ask of
  `firebase-ios-sdk` to a target of the model's repositories (`swift_package_product_deps`), until
  the hub reads the model itself (slice 7). It also gives `firebase_messaging` the two `cSettings`
  defines of its own target (`ios_plugin_defines`): the reader of a plugin's manifest reads them for the
  plugin's other targets, not for the primary one.

## What `e2e.yaml` shows

`bazel build //:app -c dbg --ios_multi_cpus=sim_arm64`, then, on a Mac:

| Command | Shows |
|---|---|
| `check_app.sh symbols` | `FirebaseCore`'s symbols are in the binary, both plugins' `register` are, the runner's registrant names both |
| `check_app.sh bundles` | the app holds `<package>_<target>.bundle` for each target of the model with resources (14) |
| `check_app.sh start` | the app boots on the simulator, is still running 10 seconds later, and FirebaseCore logs |
| `check_app.sh closure` | every compile, archive and link action of the packages belongs to a target the plugins reach (16 targets of 5 packages) |
| `check_app.sh actions` | the action count of each mnemonic is within `actions_budget.txt` |
| the last command | a build from an empty output base, then the same build again: 1 action |

The commands after `check_app.sh actions` in `e2e.yaml` run `//tests/swiftpm_actions:actions_check`
(slice 8): a second build runs no action, an edit of a plugin's Swift file and new sources of one package
rerun only what depends on them, the action count of each mnemonic is within 5 % of its first measurement,
the app from two directories has equal action keys and no host text, no package compile is kept from the
remote cache, and an app without a model has the action count it had on `main`.

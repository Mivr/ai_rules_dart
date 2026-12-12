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
| `check_app.sh bundles` | the app holds the bundles of stock's app (`../ios_spm/expected_description.txt`) for the packages both have, `<package name>_<target>.bundle`, and the same privacy manifest in each (14) |
| `check_app.sh start` | the app boots on the simulator, is still running 10 seconds later, and FirebaseCore logs |
| `check_app.sh closure` | every compile, archive and link action of the packages belongs to a target the plugins reach (16 targets of 5 packages) |
| `check_app.sh actions` | the action count of each mnemonic is within `actions_budget.txt` |
| the last command | the same build again: 1 action (the first build of the spec ran in an empty output base) |

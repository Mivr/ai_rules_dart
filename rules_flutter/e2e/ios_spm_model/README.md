# ios_spm_model

An iOS app with `firebase_core` 5.1.0 and `firebase_messaging` 17.0.1, built through
`flutter_ios_app` with the plugins' SwiftPM packages taken from `swiftpm_model.json`
(slice 6 of `../../docs/swiftpm-model.md`).

- `swiftpm_model.json` is what `bazel run //:swiftpm_pin` writes (needs `flutter pub get` and a
  Swift toolchain). `bazel run //:swiftpm_pin -- --check` needs neither.
- `MODULE.bazel` declares `flutter.swiftpm_model(...)` and maps each product the plugins ask of
  `firebase-ios-sdk` to a target of the model's repositories (`swift_package_product_deps`), until
  the hub reads the model itself (slice 7).

## Status

The model is written and the packages analyse (5 packages, 5 of the 55 non-test targets of
`firebase-ios-sdk`). `//:app` does **not** build yet: see the pull request for the open defects of
the model reader (`@import` of a module of another package or of a Swift target from Objective-C).

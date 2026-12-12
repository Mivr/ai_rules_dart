# Linux against macOS: results

Measured 2026-12-12 by `reproduce.sh` in `swift:6.4.2` (Swift 6.4.2, the version of the macOS data) on a
hosted Linux runner: 4 CPUs, `x86_64-unknown-linux-gnu`, kernel `Linux 7.0.0-1020-azure`, Docker 29.4.2
(`machine.txt`, `swift-version.txt`). Each package was cloned at the macOS data's commit and run in a
fresh container. Raw normalised outputs: `packages/`. Paths are `<root>`; `sources` is `sources_count` in
`describe` files, as in the macOS data. Comparison is of parsed JSON, so formatting does not count.

## Equality with the macOS files

58 of 60 files (20 packages x `dump`, `describe`, `deps`) are equal. Two differ, both in `firebase-ios-sdk@dc6dfd442b1f`:

- `firebase-ios-sdk@dc6dfd442b1f.describe.json`: first difference `$.targets[12].c99name: macOS "GeminiTestUtilities" vs Linux "FunctionsCombineUnit"`
- `firebase-ios-sdk@dc6dfd442b1f.dump.json`: first difference `$.targets[1].dependencies[5]: only on macOS`

Cause (`Package.swift` lines 1364, 1708, 1715): `#if compiler(>=6.4) && canImport(FoundationModels)`.
`FoundationModels` is an Apple framework, so on Linux the six targets `GeminiAPIClient`,
`GeminiAPIClientTests`, `GeminiAPIDataModels`, `GeminiLanguageModel`, `GeminiLanguageModelTests` and
`GeminiTestUtilities` (91 targets on macOS, 85 on Linux) and the `GeminiLanguageModel` dependency of
`FirebaseAILogic` are missing. The first `describe` difference is the target order that follows from it.

| file | result |
|---|---|
| `AppAuth-iOS@a7caeda164dc.dump.json` | equal |
| `AppAuth-iOS@a7caeda164dc.describe.json` | equal |
| `AppAuth-iOS@a7caeda164dc.deps.json` | equal |
| `GTMAppAuth@56e0ccf09a6d.dump.json` | equal |
| `GTMAppAuth@56e0ccf09a6d.describe.json` | equal |
| `GTMAppAuth@56e0ccf09a6d.deps.json` | equal |
| `GoogleAppMeasurement@1a3546fb9189.dump.json` | equal |
| `GoogleAppMeasurement@1a3546fb9189.describe.json` | equal |
| `GoogleAppMeasurement@1a3546fb9189.deps.json` | equal |
| `GoogleDataTransport@ba3358d3c3db.dump.json` | equal |
| `GoogleDataTransport@ba3358d3c3db.describe.json` | equal |
| `GoogleDataTransport@ba3358d3c3db.deps.json` | equal |
| `GoogleSignIn-iOS@08d8dcecafb5.dump.json` | equal |
| `GoogleSignIn-iOS@08d8dcecafb5.describe.json` | equal |
| `GoogleSignIn-iOS@08d8dcecafb5.deps.json` | equal |
| `GoogleUtilities@99383563de98.dump.json` | equal |
| `GoogleUtilities@99383563de98.describe.json` | equal |
| `GoogleUtilities@99383563de98.deps.json` | equal |
| `abseil-cpp-binary@26509120768c.dump.json` | equal |
| `abseil-cpp-binary@26509120768c.describe.json` | equal |
| `abseil-cpp-binary@26509120768c.deps.json` | equal |
| `app-check@97f7d74dd0e8.dump.json` | equal |
| `app-check@97f7d74dd0e8.describe.json` | equal |
| `app-check@97f7d74dd0e8.deps.json` | equal |
| `app-check@b7c71458b702.dump.json` | equal |
| `app-check@b7c71458b702.describe.json` | equal |
| `app-check@b7c71458b702.deps.json` | equal |
| `firebase-ios-sdk@dc6dfd442b1f.dump.json` | differs (see above) |
| `firebase-ios-sdk@dc6dfd442b1f.describe.json` | differs (see above) |
| `firebase-ios-sdk@dc6dfd442b1f.deps.json` | equal |
| `google-ads-on-device-conversion-ios-sdk@0208e2681ec8.dump.json` | equal |
| `google-ads-on-device-conversion-ios-sdk@0208e2681ec8.describe.json` | equal |
| `google-ads-on-device-conversion-ios-sdk@0208e2681ec8.deps.json` | equal |
| `grpc-binary@9d5e9f05670c.dump.json` | equal |
| `grpc-binary@9d5e9f05670c.describe.json` | equal |
| `grpc-binary@9d5e9f05670c.deps.json` | equal |
| `gtm-session-fetcher@724a52eea632.dump.json` | equal |
| `gtm-session-fetcher@724a52eea632.describe.json` | equal |
| `gtm-session-fetcher@724a52eea632.deps.json` | equal |
| `gtm-session-fetcher@a2ab612cb980.dump.json` | equal |
| `gtm-session-fetcher@a2ab612cb980.describe.json` | equal |
| `gtm-session-fetcher@a2ab612cb980.deps.json` | equal |
| `interop-ios-for-google-sdks@040d087ac226.dump.json` | equal |
| `interop-ios-for-google-sdks@040d087ac226.describe.json` | equal |
| `interop-ios-for-google-sdks@040d087ac226.deps.json` | equal |
| `leveldb@a0bc79961d7b.dump.json` | equal |
| `leveldb@a0bc79961d7b.describe.json` | equal |
| `leveldb@a0bc79961d7b.deps.json` | equal |
| `nanopb@3851d94a4189.dump.json` | equal |
| `nanopb@3851d94a4189.describe.json` | equal |
| `nanopb@3851d94a4189.deps.json` | equal |
| `promises@f4a19a3c313d.dump.json` | equal |
| `promises@f4a19a3c313d.describe.json` | equal |
| `promises@f4a19a3c313d.deps.json` | equal |
| `sentry-cocoa@2f64c77f7751.dump.json` | equal |
| `sentry-cocoa@2f64c77f7751.describe.json` | equal |
| `sentry-cocoa@2f64c77f7751.deps.json` | equal |
| `stripe-ios-spm@938bad5c435c.dump.json` | equal |
| `stripe-ios-spm@938bad5c435c.describe.json` | equal |
| `stripe-ios-spm@938bad5c435c.deps.json` | equal |

## Wall time (seconds, one run)

`resolve` = `swift package resolve`; `dump` = `dump-package`; `describe` = `describe --type json`. Each
command: **cold** = `.build`, `~/.cache`, `~/.swiftpm` removed first (so `describe` cold includes its own
dependency resolution); **warm** = run again straight after. All exit codes were 0 (`timings.tsv`).
Git cloning of the package itself is not in the numbers.

| package | resolve cold | resolve warm | dump cold | dump warm | describe cold | describe warm |
|---|---|---|---|---|---|---|
| AppAuth-iOS@a7caeda164dc | 1.42 | 0.13 | 1.40 | 0.13 | 1.42 | 0.15 |
| GTMAppAuth@56e0ccf09a6d | 3.32 | 0.13 | 1.42 | 0.13 | 1.44 | 0.14 |
| GoogleAppMeasurement@1a3546fb9189 | 5.55 | 0.14 | 0.35 | 0.14 | 0.35 | 0.13 |
| GoogleDataTransport@ba3358d3c3db | 2.75 | 0.14 | 0.34 | 0.13 | 0.35 | 0.14 |
| GoogleSignIn-iOS@08d8dcecafb5 | 6.62 | 0.15 | 0.35 | 0.14 | 0.37 | 0.16 |
| GoogleUtilities@99383563de98 | 0.36 | 0.13 | 0.35 | 0.13 | 0.37 | 0.15 |
| abseil-cpp-binary@26509120768c | 4.06 | 0.13 | 1.40 | 0.13 | 1.42 | 0.13 |
| app-check@97f7d74dd0e8 | 2.92 | 0.14 | 1.41 | 0.13 | 1.44 | 0.15 |
| app-check@b7c71458b702 | 2.60 | 0.14 | 0.34 | 0.14 | 0.35 | 0.15 |
| firebase-ios-sdk@dc6dfd442b1f | 45.82 | 0.19 | 0.85 | 0.14 | 1.05 | 0.36 |
| google-ads-on-device-conversion-ios-sdk@0208e2681ec8 | 3.89 | 0.14 | 1.42 | 0.13 | 1.41 | 0.13 |
| grpc-binary@9d5e9f05670c | 34.09 | 0.14 | 1.44 | 0.13 | 1.42 | 0.13 |
| gtm-session-fetcher@724a52eea632 | 0.33 | 0.13 | 0.33 | 0.13 | 0.34 | 0.14 |
| gtm-session-fetcher@a2ab612cb980 | 1.45 | 0.13 | 1.43 | 0.13 | 1.45 | 0.14 |
| interop-ios-for-google-sdks@040d087ac226 | 1.43 | 0.13 | 1.41 | 0.13 | 1.44 | 0.13 |
| leveldb@a0bc79961d7b | 1.43 | 0.13 | 1.43 | 0.13 | 1.43 | 0.14 |
| nanopb@3851d94a4189 | 1.43 | 0.13 | 1.43 | 0.13 | 1.46 | 0.17 |
| promises@f4a19a3c313d | 1.43 | 0.13 | 1.41 | 0.13 | 1.42 | 0.14 |
| sentry-cocoa@2f64c77f7751 | 45.50 | 0.15 | 0.75 | 0.14 | 1.05 | 0.43 |
| stripe-ios-spm@938bad5c435c | 1.47 | 0.13 | 1.46 | 0.13 | 1.78 | 0.46 |
| **sum of 20** | 167.9 | 2.8 | 20.7 | 2.6 | 21.8 | 3.7 |

One run each, no repetition: differences of about 1 s between otherwise alike packages (0.35 s
against 1.4 s for a first manifest evaluation) are noise or cache effects of the container, not a
property of a package. Not measured: macOS wall times (the macOS run did not time them), and runs on a
cold network path other than this runner's.

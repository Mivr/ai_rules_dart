DEV-31b: `bazel run //:app_install` hashes less, makes fewer adb calls, and is documented as the one command of the edit loop. Only the installer, its test and the docs change; the APKs are untouched.

## Install.java
- **Before:** every run sha256'd all splits (the 128 MB base included, about 0.65 s of a no-op run) and made five or six adb calls.
- **Now:**
  - **Remembered digests.** A second device file, `rdf-install-<pkg>.fp`, keeps each split's digest with the file's real path, size, mtime, ctime, inode and device. A digest is reused only when all of them match and the file had been quiet for 2 s when it was looked at. A split that changed is hashed and sent: a rewrite moves ctime whatever mtime it is given, and a file moved over it changes the inode. The state file keeps its old form, so an older tool still reads it.
  - **Parallel hashing.** Hashing of all splits starts at once, while the first adb call runs; a split the cache answers has its hash dropped.
  - **Fewer adb calls.** One `adb shell` reads the package state and both files; one writes what changed and starts the app.
- **Hash when unsure:** a platform without ctime or file keys, an unparsable line, a path of another checkout, a file written within 2 s of the stat.

## One Bazel call
`bazel run //:app_install` already builds the splits (they are its `data`). The second pass was `bazel build //:app` before it. README and `docs/android-model.md` now say the run is the whole loop and explain the extra 0.6 s.

## Measured
Xeon .72, load 24-28, emulator on the host (kvm group), 2,000-library bench app, Dart body edit, 5 runs per arm, interleaved, medians:

| | before | after |
|---|---|---|
| edit to first frame: old tool, `bazel build` + `bazel run` / new tool, one `bazel run` | 8.6 s (7.1-9.5) | 5.5 s (5.5-7.1) |
| install step, `bazel run //:app_install` after the build | 2.29 s (2.04-2.93) | 1.57 s (1.50-2.20) |
| install script alone, after a Dart edit | 1.22 s | 0.79 s |
| no-op install script | 0.79 s | 0.13 s |

New tool, two Bazel calls: 7.1 s (6.2-9.6). The one-call loop saves the rest.

## Checked
- `bazel test //flutter/private/android_model/testing:install_test` (on the Xeon): PASSED. The test runs the tool against a fake adb: first install, no-op without hashing, same size and new mtime, same mtime and new bytes, a file moved over a split, a touched split with the same bytes, a foreign path in the remembered lines, a changed base, a lost app, a file written a moment ago. Loosening the stat comparison to size and path made 7 checks fail.
- The measurements above, on a real emulator.

## Not checked here
- The JVM start (about 0.1 s of the no-op script) was not tuned; no flag was measured to help.
- Windows: the stat falls back to hashing; the test skips there.

Changelog: android_install skips re-hashing unchanged splits; one bazel run builds and installs

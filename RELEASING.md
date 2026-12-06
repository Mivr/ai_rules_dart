# Releasing

How a release of `rules_dart` and `rules_flutter` is cut from this repository. Each module has its own tag line,
its own release and its own registry entry. `rules_dart` goes first; then the floor of `rules_flutter` on it is set
by a commit; then `rules_flutter` goes.

| | `rules_dart` | `rules_flutter` |
|---|---|---|
| Tag | `rules_dart-v0.29.0` | `rules_flutter-v0.30.3` |
| Continues | `v0.28.3` | `v0.30.2` (a release of the old `Mivr/ai_rules_flutter`) |
| Release files | `rules_dart-v0.29.0.tar.gz`, `.docs.tar.gz`, one `.intoto.jsonl` attestation each | the same, `rules_flutter-v…` |
| Archive holds | `rules_dart/` only, under `rules_dart-0.29.0/`, `MODULE.bazel` at its top | `rules_flutter/` only |
| Workflows | `dart-tag.yaml` → `dart-release.yaml`; `dart-publish.yaml` by hand | `flutter-…` the same four |
| Registry templates | `.bcr/rules_dart/` | `.bcr/rules_flutter/` |

The version numbers are not in this file: the owner chooses them for each release. The first tag of a module must
be newer than its baseline in `.github/release.json` (`v0.28.3`, `v0.30.2`), which stands for the releases made
before the modules moved here; after that the module's own tags count. A tag whose release the gate refused stays
used: `rules_dart-v0.29.1` is the next number, never `v0.29.0` again.

## Off until the owner turns it on

Every job that tags, releases or publishes runs only when the repository variable `RELEASES_ENABLED` is `true`
(Settings > Secrets and variables > Actions > Variables; `gh variable set RELEASES_ENABLED --body true`). Unset,
every run of these workflows shows its jobs skipped. Two more switches stay separate:

- `AUTO_RELEASE_ENABLED` (with `RELEASES_ENABLED`) lets `dart-auto-release.yaml` and `flutter-auto-release.yaml` tag
  a commit by themselves after CI and Full pass. Leave it off for the first releases: `rules_flutter` must not be
  released before its floor commit.
- Publishing to the Bazel Central Registry is never called by a release. It is dispatched by hand (below), and needs
  the secret `BCR_PUBLISH_TOKEN` (a classic personal access token, name only here). Publishing `dart/runfiles` to
  pub.dev was removed from the release workflow on 2026-10-15 and is not part of this.

## Where CI runs

Two repository variables, unset by default (hosted runners), send a few Linux jobs to the self-hosted Xeon runners
(`ops/ci-runner/README.md` lists the jobs): `CI_LINUX_RUNNER=xeon` for the Full workflows' `coverage` and
`flake-sweep-nightly`, which a release's gate reads, and `CI_PR_RUNNER=xeon` for two Dart jobs (`test` shard 1 and
`e2e-floor` shard 3) and the two Flutter Android legs (`integration_android`, `gradle models 1`) of same-repository
pull requests. Fork pull requests never run there. If the Xeons are down, release runs queue: `gh variable set
CI_LINUX_RUNNER --body hosted` (or `gh variable delete CI_LINUX_RUNNER`) and re-run the queued jobs.

The Dart `flake-sweep` (two runs of every test) runs on pushes to main, not on pull requests: in two weeks of pull
request runs it never failed while the test shards were green, and it was the longest job. A new flake shows within
hours of the merge, and the nightly and tag `flake-sweep-nightly` (ten runs) is the one a release's gate reads. A
push run of a sha contains the sweep, so a flaky failure turns that sha's Dart CI run red and the release gate
refuses that sha until the sweep job is re-run; a green re-run heals it (no sha is released on a red sweep). To
sweep a branch before merging: `gh workflow run dart-ci.yaml --ref <branch> -f flake_sweep=true` (this runs the whole
Dart CI on the branch, hosted runners, not just the sweep).

## Before the first tag

The owner decides: the merge of the pull request to `main`; the version of each release; whether the registry pull
requests are opened; whether `dart/runfiles` goes to pub.dev. A tag is made on `main`, on a commit that is
already on it.

Check, for the commit `S` to tag (`gh run list --workflow dart-ci.yaml --commit S --json event,conclusion,url`):

- `Dart CI` and `Dart Full matrix` each have a run on `S` that is a push to `main`, a nightly, or a dispatch, with
  conclusion `success`. The gate (`rules_dart/.github/workflows/release_gate.sh`) takes exactly that; when one is
  missing it dispatches it on the tag and waits (up to 350 minutes), so a missing run costs time, not a mistake.
- The macOS legs run on GitHub-hosted runners (at most 5 macOS jobs at once for the account), in tiers. On a push to
  `main` and on a dispatch on the tag, `Dart Full` runs `test-macos` and `Flutter Full` runs its five `core` legs of
  `e2e-macos` (newest Flutter line, simulator stages): that is the release proof. The nightly adds eight `nightly` legs
  (the older Flutter line with every stage, lock refusals, FFI, the macOS apps, add-to-app, Android on a Mac host); they are not a gate,
  but a red nightly is read as one. A dispatch with `-f macos_legs=nightly` or `-f macos_legs=all` runs them on any
  commit (`all` adds the `extra` leg). `mac-smoke` of `Dart CI` runs only on the nightly and on a dispatch. `macOS Apple
  bundles` and `macOS toolchain resolution` of `Flutter CI` run only on a dispatch
  (`gh workflow run flutter-ci.yaml --ref main -f full=macos`; `-f macos_legs=all` for the nightly legs too). Read each
  run's `conclusion` job: it lists what must be green.
- **Delta proof (Full only).** When `S` has no usable Full run (superseded and cancelled by a later push, or never
  run), the gate does not dispatch at once. It walks the first-parent history of `S` (at most 50 commits) to the
  nearest commit `S0` with a passing nightly or main-push Full run, and accepts that run when
  `.github/macos_relevance.sh S0 S --module dart|flutter` exits 0: every path changed between them is listed as inert in
  `.github/macos_inert_paths.txt` (docs and Markdown, the other module, e2e workspaces no core macOS leg runs, and a
  floor commit of the exact shape `floor set` writes). The list is default-deny and derived from a Bazel query of what the
  macOS legs load: Android-only changes under `flutter/private/android_model` are NOT inert, because the rules load them.
  The log and the job summary name both commits ("macOS proof: S0"), the gate writes them to its step output
  `macos-proof` (`<S0> <run url>`), and `release_prep.sh` prints a "macOS proof: S0 (url)" line in the release notes when
  it finds them in `.macos_proof` (or `RELEASE_MACOS_PROOF_FILE`). The gate never uses it when a run on `S` itself
  failed, when the checkout is shallow, or for CI (Linux and Windows CI stay exact per commit). What this moves: a macOS
  regression hidden in a commit the list calls inert is found by the nightly (which never skips), at most a day later. The
  consequence for `rules_flutter` after a `rules_dart` release: the floor commit only needs its own CI green, not a new
  Full run. Edit the inert list only with a query that shows the path is not an input of the legs.
- **Inert pushes skip macOS (Dart and Flutter Full).** The same classifier runs in `dart-full.yaml`'s `dedupe` job
  (`.github/workflows/macos_skip.sh`): on a push to `main` it skips `test-macos` when the newest first-parent ancestor
  `S0` whose push run passed `test-macos` differs from the pushed commit only by inert paths, and writes `proof-of: S0` to
  the job summary. `flutter-full.yaml`'s `dedupe` job runs the same script with `--module flutter`: an inert push gets an
  empty core macOS matrix (the Linux jobs still run) and, on the nightly, the core legs run on any commit no push run
  passed them on. The nightly skips its macOS job only behind a push run whose macOS job really passed, so it never
  rests on a skipped one. Dispatches and calls always run macOS. A gate that reuses such a push run therefore proves the
  Linux legs on the sha and macOS through `S0`; a macOS regression hidden in an inert path is found by the nightly.
- **Per-leg runs (Flutter Full).** A relevant push does not run all five `core` legs. The `dedupe` job judges each leg on its
  own (`macos_skip.sh` in per-leg mode with `.github/macos_relevance_legs.sh`): the classifier first drops what no core
  leg can see, then `.github/macos_relevance_legs.txt` names which leg a remaining path feeds (a workspace's own tree
  `rules_flutter/e2e/<workspace>/**`; `rules_flutter/tools/apple_pin/**` for the four legs that reach it). A path that file
  does not name, which includes all shared code (`rules_flutter/flutter/**`, `rules_dart/dart/**`), the runner, the module
  root files and the workflow itself, runs every leg. A leg the diff does not touch is skipped only when the nearest
  first-parent ancestor (at most 50) whose push run passed THAT leg's own job differs from the commit by paths inert for it;
  a leg an ancestor skipped is not passed there, so the walk goes on to an older run where the job really ran. The job
  summary lists `proof-of: <sha>` per skipped leg. The nightly runs every core leg no push run on the commit passed, so a
  partial push run never lets it skip a leg. Edit `macos_relevance_legs.txt` only with the `bazel query` that shows the
  workspace's graph does not reach the path (the header names the query).
- **The gate and a partial push run.** `release_gate.sh` reuses any successful push run on the tagged commit and judges it
  as a whole, as it already does for a run whose matrix `macos_skip.sh` emptied. That stays correct with per-leg runs:
  every leg a push run skipped rests on an ancestor run where that leg's job passed and whose diff to the commit is inert
  for the leg, chained through earlier partial runs (inertness composes along the chain, and a leg no run ever executed has
  no proof, so it runs). What it adds to the delta-proof risk is only the finer list: a leg-specific regression hidden in a
  path `macos_relevance_legs.txt` assigns to other legs is found by the nightly. Step d (the ancestor proof) is unchanged:
  it accepts a partial ancestor run because the diff from it to the tag is inert for every leg. If you do not want the gate
  to rest on a partial run, dispatch Flutter Full on the tag (it always runs every leg).
- **Verification dispatches pass `legs` (Flutter Full).** `gh workflow run flutter-full.yaml --ref <branch> -f legs=toolchains`
  (comma separated core leg ids: `ios_pods`, `hello_world`, `ios_path_plugin`, `plugin_example`, `toolchains`) runs only
  those legs and no Linux job, so a check of one change does not take five of the account's macOS slots. A name that is no
  core leg fails the first job (`full_legs.sh`) before any Mac is asked for. **A partial run is never a proof.** Its run is
  titled `Flutter Full (partial: <legs>)`, the `Conclusion` job writes a PARTIAL RUN line to the summary and sets its
  `partial` output, and `macos_skip.sh` (the nearest passing ancestor, and the nightly's skip), `release_gate.sh` and
  `flutter-auto-release.yaml` leave every run with that title out, whatever its conclusion. A release still needs a whole
  run on the tagged commit: the gate dispatches one when it finds none. `legs=macos` (what Flutter CI's `full` call passes)
  is partial too.
- **The notes name the proof.** `dart-release.yaml` and `flutter-release.yaml` pass the gate's `macos-proof` output
  (`<S0> <run url>`, empty when the gate used the commit's own run) to the reusable release workflow's
  `bazel_test_command`, which writes it to `.macos_proof` in the checkout root before `release_prep.sh` runs.
- While the gate waits for a run it prints the run's job states (done, running, queued, and the queued job names), so a
  deadline hit (350 minutes) shows whether the run was stuck for a macOS runner; a timeout also writes a job summary line.
- **Infrastructure failures.** When a required run fails, the gate reads the annotations of each failed job (the
  fan-in job `Conclusion`/`conclusion`, which fails whenever another job does, is set aside by name) and decides:
  - "The hosted runner lost communication with the server": the runner was lost, so the gate runs
    `gh run rerun <id> --failed` and keeps polling, at most twice per workflow (`RELEASE_GATE_MAX_RETRIES`). "The runner
    has received a shutdown signal" counts the same, except in a run that is `cancelled` as a whole: a person's cancel of
    a self-hosted run leaves that annotation too, and the gate does not rerun a cancel;
  - "has exceeded the maximum execution time" (a job's `timeout-minutes`; the run may then end `cancelled`, as run
    47615025930 did): logged as "timeout, retrying once", rerun at most once per workflow; a second time limit is a real
    failure;
  - a job `cancelled` with none of those annotations while the run itself is not cancelled: infrastructure, rerun;
  - everything else is a real failure and fails the gate at once: a failing test, a step-level "The operation was
    canceled." without a runner-lost or shutdown annotation, a run a person cancelled, a run whose only failed job is the
    fan-in.
  Every failed job must be infrastructure for a rerun. No rerun starts with fewer than 30 minutes
  (`RELEASE_GATE_RETRY_MIN_MINUTES`) left before the 350-minute deadline. A failed push or nightly run on the tagged
  commit gets the same treatment before the gate dispatches a second run. Every decision is in the gate's log. To see the
  decision without acting: `GH_TOKEN=... REPO=Mivr/ai_rules_dart bash rules_<module>/.github/workflows/release_gate.sh
  --dry-run <tag> <sha>` makes the read calls and says which job ids it would rerun.
- **Manual recovery** for what the retry does not cover (the retries ran out, the deadline was too close, the gate
  failed in seconds because the latest run on the commit is red): rerun the failed jobs of the red run
  (`gh run list --workflow <module>-ci.yaml --commit S --json databaseId,event,conclusion,url`, then
  `gh run rerun <id> --failed`; do the same for `<module>-full.yaml` if it is red), wait until it is green, then rerun
  the gate (`gh run rerun <release run id> --failed`, or push no new tag). Read each failed job's annotation first: a real
  test failure is fixed on `main` and the release is cut from a new commit.
- The tag job and the gate do not look at macOS or Windows: reading those jobs is a person's step.

## Rehearse (no tag is created anywhere that matters)

A release can be rehearsed end to end in a scratch clone with no remote: clone, tag, and run the script the release
workflow runs.

```sh
git clone --no-hardlinks <this checkout> /tmp/rehearsal && cd /tmp/rehearsal
git remote remove origin && git remote add origin . && git config remote.origin.pushurl DISABLED
git tag -a rules_dart-v0.29.0 -m scratch
mkdir -p /tmp/out
RELEASE_OUT=/tmp/out .github/workflows/release_prep.sh rules_dart-v0.29.0 > /tmp/out/notes.txt
```

The script reads the public GitHub releases of the repository and, for `rules_flutter`, downloads the `rules_dart`
release its floor names: for a `rules_flutter` rehearsal before that release exists, put a `curl` on `PATH` that
serves a fixture. What to look at: `tar tzf` of the archive (`MODULE.bazel` under the prefix, no `e2e/` but
`e2e/smoke`, no `dev/`, no test-only directories; about 1.5 MB for `rules_dart`, 1.8 MB for `rules_flutter`); the
same bytes on a second run; `bazel build --nobuild //...` and the presubmit's `bazel test //...` in `e2e/smoke` of
the unpacked archive; a consumer workspace on `archive_override` blocks pasted from the notes; its
`MODULE.bazel.lock` regenerated byte for byte. The first rehearsal is recorded in the T23c report.

## Release `rules_dart`

1. **Choose the version.** `cd rules_dart/tools && bazel run //release:release -- latest --module=rules_dart` prints
   the latest (`v0.28.3` until the first tag). With the list of published tags
   (`gh api --paginate repos/Mivr/ai_rules_dart/releases --jq '.[] | select(.draft|not) | .tag_name' > published`),
   `bazel run //release:release -- next --module=rules_dart --to=S --published=$PWD/published` prints the version the
   commits suggest (`feat` or `!` bumps the minor). Preview the notes:
   `bazel run //changelog:changelog -- --tag rules_dart-v0.29.0`. A commit that touches both modules is in both notes.
2. **Turn the switch on:** `gh variable set RELEASES_ENABLED --body true`.
3. **Tag:** `gh workflow run dart-tag.yaml --ref main -f version=v0.29.0`. Do not push a tag by hand: that skips the
   checks of the tag job (on `main`, newer than the latest, not existing).
4. **Automatic after the dispatch:** the tag job creates the annotated tag `rules_dart-v0.29.0` on the commit it
   ran on and calls `dart-release.yaml`; its `gate` job waits for the proofs above; its `release` job (bazel-contrib's
   reusable workflow) loads `rules_dart/` (`bazel build --nobuild //...`), runs `release_prep.sh`, uploads the
   files, attests them and creates the GitHub release with the notes.
5. **A person checks the release:** it lists both archives and their attestations, and the notes start with an
   `archive_override` block. Paste that block into a fresh consumer (the README says how) and build.
6. **Registry (the owner's decision).** `gh workflow run dart-publish.yaml -f tag_name=rules_dart-v0.29.0` opens a
   draft pull request against `bazelbuild/bazel-central-registry` from the fork `Mivr/bazel-central-registry`, with
   the entry for `rules_dart/` only (`module_roots: rules_dart`, `tag_prefix: rules_dart-v`, templates in
   `.bcr/rules_dart/`). Mark it ready for review, wait for the registry's presubmit, and for the registry to serve
   the version (a merged pull request is not a served module: resolve it from a clean consumer).

## Prebuilt tools

A release ships each module's own tools prebuilt, so a consumer's first build compiles none of them
(`rules_dart/dart/private/prebuilt_tools.bzl` says how the rules use them; `rules_flutter/flutter/private/prebuilt_tools.bzl`
for Flutter's):

| Module | Set (`prebuilt_set`) | Keyed by |
|---|---|---|
| `rules_dart` | the module compiler of the default Dart SDK, `compile_wrapper`, `import_check`, `kernel_link` (AOT snapshots), `test_runner`, `kernel_launcher` (`exe`); the pub archive scanner (its snapshot and that SDK's `dartaotruntime`, an archive of its own) | Dart version (the scanner: platform) |
| `rules_flutter` | the module compiler of the bundled Dart SDK, `compile_wrapper`, `import_check`, `kernel_link` built by it, the asset tool (AOT snapshots), `android_bundle` (`exe`) | Flutter version |

- The `tools` job of `dart-release.yaml` (and `flutter-release.yaml`) runs on each host platform the SDK tables list
  (`linux-x64`, `linux-arm64`, `macos-arm64`, `macos-x64`, `windows-x64`), on that platform's runner:
  `bazel run //release:release -- tools build --module=<module> --platform=<p> --out=<dir>` builds the set twice
  from the tag, in two consumer workspaces of the checkout with separate output bases and no cache, and writes
  `tools-<p>.tar.gz` (and, for rules_dart, `pub_scanner-<p>.tar.gz`) only when the two builds agree byte for byte,
  with a sidecar `tools-<p>.json`. When they
  differ it writes only the sidecar, listing the files that differed, and that platform ships nothing: it builds
  its tools from source. A build that fails fails the job, and `release` needs every `tools` job.
  The `tools` jobs start with the tag, in parallel with the gate (they need nothing from it and publish nothing),
  so the tail after the gate is the archive build only; if the gate fails the tools run is wasted, and `release`
  still needs both.
- `release_prep.sh` runs `release tools table`: it checks each archive against its sidecar, copies it to the release
  files as `<tag>-tools-<version>-<p>.tar.gz` and `<tag>-pub_scanner-<p>.tar.gz` (attested like the archive), writes
  the table (`dart/private/prebuilt_tools.json`, `flutter/private/prebuilt_tools.json`: version → platform → url,
  sha256; rules_dart's also `pub_scanner` → platform → url, sha256) into
  the module's archive in place of the checkout's empty one, and adds a line to the notes saying which platforms
  ship tools and which build from source.
- The table in the repository is empty: the repository, and a consumer on a path override, builds every tool from
  source. `--repo_env=RULES_DART_TOOLS=source` does the same for a consumer of a release, in both modules.
- An SDK bump needs nothing here: the release builds the tools of whatever SDK the tag pins.
- The set is one per module, for its default line (rules_dart: Dart 3.14.2, the newest listed patch; rules_flutter:
  Flutter 3.47.7, the customers' line, not the newest listed one). A workspace that selects another line (Dart 3.13.5,
  Flutter 3.50.1) builds its module compiler,
  snapshot tools and asset tool from source, about 16 s more on a first build, and takes the pub scanner, which carries
  its own runtime, prebuilt. CI runs `e2e/other_sdk` and `e2e/other_line` on every change, so the release gate's proof
  runs include that line.
- Nothing about the table is done by hand: the jobs build the archives and `release_prep.sh` writes the table; a
  release only has to keep `release` needing every `tools` job.

### macOS archives (first shipped by `rules_dart` 0.44.0)

Until #129 the two builds of the macOS `kernel_launcher` and `test_runner` (the `dart compile exe` tools) always
differed: `dart compile exe` leaves the random names of its scratch directories in the snapshot it appends, and the
signatures follow. All 30 releases so far say "Built from source: macos-arm64, macos-x64 (two builds of the tools
differed there)". Since #129 `tools build` replaces those names (macOS platforms only, the tool set's own
executables only; a user's `dart_binary` is untouched), writes the page hashes of the snapshot image again and
signs each executable again with `codesign` (`rules_dart/tools/release/lib/macho.dart`). 0.43.0 is dispatched
before #129 merges, so 0.44.0 is the first release that runs it.

What 0.44.0 should do, step by step:

1. `tools (macos-arm64)` (`macos-latest`) and `tools (macos-x64)` (`macos-15-intel`) build the set twice and print
   `prebuilt tools: rules_dart macos-<p>: byte-equal; tools archive N bytes; scanner archive M bytes`; the sidecar has
   `"problems": []`. All seven files of the set (module compiler, three AOT snapshots, two executables, the
   scanner's archive) ship, as on Linux.
2. `release_prep.sh` (`release tools table`) checks each archive against its sidecar, copies
   `rules_dart-v0.44.0-tools-3.14.2-macos-{arm64,x64}.tar.gz` and
   `rules_dart-v0.44.0-pub_scanner-macos-{arm64,x64}.tar.gz` to the release files (matched by `release_files:
   rules_dart-v*.tar.gz`, attested with the archive) and writes `macos-arm64` and `macos-x64` into
   `dart/private/prebuilt_tools.json` under `3.14.2`.
3. The notes' line reads "Prebuilt tools: ..., macos-arm64 (3.14.2), macos-x64 (3.14.2), ..." and no longer lists
   the two macOS platforms as built from source.

Which gate fails the release:

- A reproducibility failure is **not** a gate: if the two builds still differ, the platform uploads only its
  sidecar, is absent from the table, and the notes say "(two builds of the tools differed there)"; the release goes
  on and macOS builds from source, as today.
- A **job failure** is a gate: `release` needs every `tools` job. #129 makes these loud on purpose: a macOS
  executable that holds the scratch path but no signed snapshot image (a layout the code does not know: another Dart
  SDK, another `dart compile exe`), a code signature with special slots or another hash, or a failing `codesign`
  stops `tools build` with the file named, so the `tools` job fails and `release` is skipped (re-run the failed
  jobs after a fix; the tag stays). A file without the path is left alone.
- Nothing checks macOS reproducibility beyond the byte comparison of the two builds. `release_prep.sh` only checks
  archive against sidecar; the table's sha256 is what consumers pin.

Consumer side (`dart/private/prebuilt_tools.bzl`): the extension reads the table of the released module, declares one
archive repository per version and platform with the table's url and sha256 (`pinned_download_and_extract` fails
on a missing or different checksum) and a hub whose `exe` tools select the default version's archive by the exec
platform; the SDK repository of that version carries the AOT snapshots. A macOS user on the default SDK (3.14.2)
then compiles none of the five tools nor the module compiler; on another SDK line the snapshots are still built
from source (the executables and the scanner are prebuilt). `--repo_env=RULES_DART_TOOLS=source` turns it off. The
gain is on a cold build (a new checkout or output base, a cache-less CI, every `rules_dart` bump): the whole set
takes 50 to 58 s wall on a hosted runner (`bazel build` of `prebuilt_set`: 54 s arm64, 59 s x64; critical path 38 s
and 41 s; the module compiler alone about 12 s of it). Edits after the first build are unaffected: the tools are
built once per output base.

Verify after 0.44.0:

- The two `tools (macos-*)` jobs: the `byte-equal` line, and the job summary row.
- The release notes' prebuilt line and the table (`tar xzOf rules_dart-v0.44.0.tar.gz rules_dart-0.44.0/dart/private/prebuilt_tools.json`):
  `macos-arm64` and `macos-x64` under `3.14.2`, urls that resolve, `sha256` equal to `shasum -a 256` of the
  downloaded assets.
- On a Mac (each architecture) with a consumer of the release: `bazel build` of a `dart_binary` and `bazel test` of a
  `dart_test` show no `Compiling Dart exe .../kernel_launcher` or `.../test_runner` and no `Compiling the Dart
  3.14.2 module compiler` action, and `codesign --verify --strict` passes on the files under the external
  `rules_dart_tools_3_14_2_macos_*` repository; the test passes and a failing test still fails.
- The next release's two builds are equal again (reproducibility on the runner image of that day is not a promise).

Gaps found, for a decision (nothing here is changed):

- #129's proof ran with Dart 3.13.5, the default when it was written; the default is now 3.14.2, and its
  `dart compile exe` has not been run through `normalizeScratchPath`. Run the rehearsal
  (`dart-ci.yaml`, `prebuilt_tools`) on a branch with #129 on main before the tag, about 9 macOS runner minutes.
- A layout the code does not know fails the `tools` job and so the release, instead of making the platform absent
  ("a platform may be absent, never wrong"). Catching the `FormatException` in `tools build` and writing a sidecar
  whose `problems` names the file would keep the release going; it is a change to the release path.

To rehearse it, run `tools build` in the scratch clone before `release_prep.sh`, with `--out` naming
`<dir>/prebuilt-tools-<module>-<p>/`, and pass `RELEASE_TOOLS=<dir>`; a consumer then fetches the archive from the
URL in the table: `RELEASE_DOWNLOAD=file://<out>` makes the table and the notes name the files in `<out>`, which
must then hold `<tag>/<file>`.

## The floor of `rules_flutter`

7. **Automatic: the floor pull request.** The last job of `dart-release.yaml` (`floor-pr`, which calls
   `dart-floor-pr.yaml`) runs once the `release` job has published `rules_dart-v0.29.0`. It runs
   `.github/workflows/floor_pr.sh 0.29.0`: `floor set 0.29.0` on `main`, a commit `chore(flutter): require
   ai_rules_dart 0.29.0` with the trailer `Changelog: Requires `ai_rules_dart` 0.29.0 or newer`, a check by
   `floor verify` that the commit is exactly that change, the branch `release/floor-0.29.0`, the pull request, and a
   dispatch of `flutter-ci.yaml` on the branch. **A person merges the pull request; the workflow never does.**
   - `floor verify --base=REF --head=REF X.Y.Z` writes the floor on a copy of `rules_flutter/` as REF has it and
     demands that the head changes exactly those files, as ordinary modified files, with exactly those bytes. A stray
     line or file fails it, the job refuses before it pushes anything, and nothing is opened.
   - It uses the workflow's `GITHUB_TOKEN` (job permissions `contents`, `pull-requests`, `actions`: `write`); there is
     no personal access token. A pull request opened with that token starts no `pull_request` workflow, and neither
     does its branch's push, so the job dispatches Flutter CI on the branch itself; the run shows on the pull request.
     Flutter Full is not dispatched: the merge commit's push to `main` runs it, and a floor commit is macOS-inert
     (`.github/macos_inert_paths.txt`, shape `floor`), so the release gate takes the ancestor's Full proof. The
     repository setting Settings > Actions > General > "Allow GitHub Actions to create and approve pull requests" must be on.
     If it is off, the job pushes the branch, dispatches CI and fails with a compare link: open the pull request there.
   - A rerun does nothing and says so when `main` already has that floor (or a newer one) or the pull request is open;
     a branch left without a pull request is checked again and reused.
   - A failed `floor-pr` job turns the run of a good release red; read the job, the release is not affected.
   - Retry or preview: Actions > "Dart Floor PR" > Run workflow on `main` with the version (`dry_run` verifies and
     pushes nothing). Only while `RELEASES_ENABLED` is `true`.

   **By hand (the fallback).** On `main`, in `rules_dart/tools`: `bazel run //release:release -- floor set 0.29.0`. It
   writes the version in `rules_flutter/MODULE.bazel` (`bazel_dep` on `ai_rules_dart`), the floor table
   (`flutter/tests/dependency_floors.json`), `docs/dependencies.md`, `docs/ARCHITECTURE.md`, the README and every
   e2e workspace that names a floor; `bazel run //release:release -- floor check` fails, listing the places, when they
   differ. Inside the repository the number is inert (`local_path_override`), and a rehearsal showed the lockfiles
   identical before and after (`bazel run //refresh_locks -- --check rules_flutter` confirms). Commit it as
   `chore(flutter): require ai_rules_dart 0.29.0` with the trailer `Changelog: Requires `ai_rules_dart` 0.29.0 or
   newer`, check it with `floor verify --base=origin/main --head=HEAD 0.29.0`, and get `Flutter CI` green on the
   branch (`gh workflow run flutter-ci.yaml --ref <branch>`). After the merge, `Flutter CI` and `Flutter Full` run on the
   merge commit `S` of the next tag.

## Release `rules_flutter`

8. As steps 1 to 6 with the `flutter-` workflows, `--module=rules_flutter` and `rules_flutter-v…`. `flutter-tag.yaml`
   refuses the tag while the floor names a `rules_dart` that has no published (non-draft) release
   `rules_dart-v<floor>`, and `release_prep.sh` downloads that archive, checks its sha256 against the digest GitHub
   recorded for the release asset, and puts both `archive_override` blocks in the notes. The registry entry of
   `rules_flutter` needs `ai_rules_dart` at the floor on the registry first.

## Stop or undo

| Where it is | How to stop | How to undo |
|---|---|---|
| Before the tag | leave `RELEASES_ENABLED` unset, or `gh variable delete RELEASES_ENABLED` | nothing was done |
| Tag job ran, gate waiting | `gh run cancel <run>`; set the variable to `false` | `git push origin :refs/tags/<tag>`. The tag has no release; its number stays used |
| Gate refused (a CI or Full run failed) | nothing runs after it | the tag stays without a release: fix on `main` and release the next number |
| `release` job refused by GitHub's API rate limit (`release_prep.sh` asks anonymously: the reusable workflow passes it no token) | none needed: it waits for a reset at most an hour away (GitHub's limit window) (its log says `waiting <n> s for its reset`) and fails at once on a later one; `gh run cancel <run>` stops a wait | nothing was published: after the reset epoch its log names, `gh run rerun <run> --failed` |
| GitHub release created | — | `gh release delete <tag> --cleanup-tag --yes` (the attestation entries stay in the public log). A consumer that already pinned the archive keeps working; release the next number |
| Registry pull request open | close it | a merged one is undone by yanking the version in the registry's `metadata.json`, not by deleting it |
| Floor commit | `git revert` it before the `rules_flutter` tag | after the tag, release the next `rules_flutter` number |

## What a rehearsal cannot show

Nothing here has run in GitHub Actions: the tag job, the gate with the new names, the reusable workflow at this
layout, the attestations, the upload, the `publish-to-bcr` action with `module_roots`, the registry's presubmit on
Windows and macOS and with Bazel 9.0.0 and `rolling`, and whether the actions' token may create a tag of this
shape under the repository's rules. The first real tag is the first proof of those; watch it. For the prebuilt
tools, only a real release shows: the `tools` job on the macOS, Windows and Linux arm64 runners (and whether each
platform's builds are reproducible there), the upload of the job artifacts into the reusable workflow's build job,
and a consumer on each of those platforms that builds no tool.

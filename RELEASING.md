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
`flake-sweep-nightly`, which a release's gate reads, and `CI_PR_RUNNER=xeon` for three long jobs of same-repository
pull requests. Fork pull requests never run there. If the Xeons are down, release runs queue: `gh variable set
CI_LINUX_RUNNER --body hosted` (or `gh variable delete CI_LINUX_RUNNER`) and re-run the queued jobs.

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
- **The notes name the proof.** `dart-release.yaml` and `flutter-release.yaml` pass the gate's `macos-proof` output
  (`<S0> <run url>`, empty when the gate used the commit's own run) to the reusable release workflow's
  `bazel_test_command`, which writes it to `.macos_proof` in the checkout root before `release_prep.sh` runs.
- While the gate waits for a run it prints the run's job states (done, running, queued, and the queued job names), so a
  deadline hit (350 minutes) shows whether the run was stuck for a macOS runner; a timeout also writes a job summary line.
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

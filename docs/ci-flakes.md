# CI flakes: survey of 2026-12-03 to 2026-12-06 (CI-FLAKE)

Scope: Dart CI, Flutter CI, Dart Full matrix and Flutter Full, runs created from 2026-12-03T13:36Z, PRs and main.
Source: `gh api` run, job and annotation lists plus the logs of 104 failed jobs (about 20 logs had expired, those are
classified from the annotation). 576 runs, 292 with a failure, a cancel or a rerun, 1,489 failed or cancelled job rows.
Runner minutes are per job, rounded up per job, summed over the rows; they are an order of magnitude, not a bill.

## What the minutes are

| Class | Job rows | Runner min | Meaning |
|---|---:|---:|---|
| CANCELLED | 1,209 | 9,381 | Superseded by a newer push (concurrency cancel) or by a failed fan-in. Not a flake, not fixed here. |
| FAIL | 256 | 1,097 | A step failed. Mostly REAL (a PR's own bug, fixed by a later commit); the FLAKE subset is below. |
| INFRA | 14 | 710 | "The hosted runner lost communication with the server" (all Android E2E or `test` shard jobs). |
| TIMEOUT | 10 | 338 | "The job has exceeded the maximum execution time of 30m0s", all Android E2E. |

Fan-in `conclusion` jobs (74 Flutter, 73 Dart, 74 min each) only repeat a failed needed job: not counted below.

## Flakes and infra, ranked

Rank is runner minutes of the failed attempts (a flake that passed on rerun wasted exactly those minutes), then how
often it held a PR or main. "rerun ok" is the count that passed on a rerun at the same sha.

| # | Class | Signature | Where | Jobs | Min | Rerun ok | Status |
|---:|---|---|---|---:|---:|---:|---|
| 1 | INFRA | `The hosted runner lost communication with the server` | Flutter CI `E2E Linux Android (gradle models 1)` (5, 277 min), `(integration_android)` (5, 269 min), `E2E Linux app` (1), Dart CI `test (windows, shard 4)` (1); two more on the self-hosted runner (`e2e-floor (shard 3)`, `flake-sweep`, 57 min, both rerun ok) are INFRA too | 12 | 653 | 8 of 12 | Open: not fixable in the repo. #132, #136 and #142 address the Android memory and release-gate parts. Only a retry of the job helps and a blanket rerun is refused. |
| 2 | TIMEOUT | `The job has exceeded the maximum execution time of 30m0s` | Flutter CI Android E2E (`integration_android` 6 jobs, 204 min; `gradle models 1` 4 jobs, 134 min) | 10 | 338 | 5 of 10 | Open. Half of them passed on rerun at the same sha, which points at a stuck emulator or Gradle daemon, not at the budget; a longer timeout would pay the wait again. Needs an in-job watchdog (an owner decision); not contained. |
| 3 | FLAKE (network) | `Error downloading [...]: Connect timed out` / `Network is unreachable` / `Failed to fetch registry file ... Connect timed out` / `fetch_repo: ... TLS handshake timeout` | `e2e-floor (shard 3)` (3 jobs, 35 min), `test (ubuntu, shard 2)` (1, 7 min), `test (windows, shard 4)` (1, 8 min), `E2E Linux app` (1, 10 min); counted from the 104 cached logs, the minutes are inside the `FAIL` class above | 6 | 60 | 3 of 6 | Fixed here for `e2e-floor` (the `E2E Linux app` job has no retry yet: see Not done); the `test` shards already retried since CI-WIN1 and the new signatures cover them too. |
| 4 | FLAKE (Windows) | `no such package '@@ai_rules_dart++pub+ext_pub_deps__logging//': D:\_bazel-repobuild\contents\<sha>\<uuid>.recorded_inputs (The process cannot access the file because it is being used by another process)` | Dart CI `test (windows-latest, shard 5)`, #157 job 146145969948 (reported by the coordinator; newer than the cached survey) | 1 | n/a | rerun requested | Fixed here: exact-signature retry. Cause (an inference from this one sample, not measured): the shard's concurrent Bazel servers share one repository contents cache. If it recurs, the structural fix is one contents cache per folder or serializing the folders. |
| 5 | FLAKE | `Compiling Dart kernel @@ai_rules_dart+//dart/private/tools:kernel_link [for tool] failed: (Profiling timer expired)` (SIGPROF) | `e2e-floor (shard 4)`, run 47647065089 job 146074671958 | 1 | 12 | 1 of 1 | Seen once. Open: no fix without a second sample; watch for it. |
| 6 | FLAKE | `ERROR: bazel test exited 4: no test ran` and `flake-sweep` exit 3 | Dart CI `flake-sweep` (3 jobs in 58 min, 2 rerun ok) | 4 | 62 | 3 of 4 | Open: no log kept for the exit 3 jobs; the exit code is the sweep's own, not a test failure. |
| 7 | FLAKE (macOS) | `the simulator '$udid' did not boot` | Flutter Full `macOS core (ios_pods ...)` on main | 1 | 32 | 0 of 1 | Open, once. |

Not flakes (REAL, fixed by a later commit): `test (ubuntu-latest, shard 1)` 15 jobs / 166 min, `e2e-floor (shard 3)`
`failed under $FLOOR_VERSION` 10 jobs / 150 min (3 of them network, row 3), `flake-sweep` 12 jobs / 126 min,
Windows `E2E (hello_world)` `CreateProcessW` and `Analyzing Dart sources of //:app_lib` (PR code), `pre-commit` /
`prek exited with code 1` (18 and 8 jobs, formatting, always fixed by the PR).

## Blocking

Rows 1 and 2 recurred most (12 and 10 jobs). Of the failed attempts, 8 of 12 and 5 of 10 passed on rerun at the same sha, so each cost a manual rerun. Rows 4 to 7 are single samples. The Flutter Full macOS failure (row 7) was on main. I did not map rows to release gates; `release_gate.sh` already classifies rows 1 and 2 as infra.

## Fixes in this change (`ci/flake-win-contents-cache`)

`.github/scripts/ci_retry_on_fetch_failure.sh` runs the folder once more, only when the failed attempt printed a fetch
line with one of these signatures and no test result:

- added: `.recorded_inputs (The process cannot access the file because it is being used by another process)` on a
  `no such package` line (row 4); `Network is unreachable`; `Error accessing registry ... Connect timed out`.
- unchanged: TLS handshake timeout, reset, refused, i/o timeout, read or connect timeout, HTTP 5xx.

`dart-ci.yaml` `e2e-floor` now runs each folder through `retry_on_fetch_failure` (it had no retry). The `test` job
already did. Tests: `.github/ci_retry_on_fetch_failure_test.sh` (real log lines of rows 3 and 4, and a negative case:
the same sharing words on another file are not retried).

## Not done

- Rows 1, 2: infra; the owner may want a watchdog step that kills a stuck emulator after 12 minutes.
- Flutter CI's E2E loops (`E2E Linux app`, `integration`) have no retry either; they were left alone because their
  steps are not one folder command like `test` and `e2e-floor`.

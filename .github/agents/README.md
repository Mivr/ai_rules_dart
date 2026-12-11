# The agent pipeline

This repository is developed by AI agents only. No person labels, designs, reviews, merges or
releases. People test the releases and watch the pipeline; the one control they use is the
`AGENTS_ENABLED` repository variable (set it to anything but `true` and nothing new starts).

## Roles

Each role is one Claude Code run in GitHub Actions (`anthropics/claude-code-action`), started by
the dispatcher with a `workflow_dispatch` event. Its instructions are the file of the same name in
this directory plus [`policy.md`](policy.md), which every role reads first.

| Role            | Started by                                                      | Does                                                                                        | Workflow           |
| --------------- | --------------------------------------------------------------- | ------------------------------------------------------------------------------------------- | ------------------ |
| `triage`        | an issue is opened or reopened; its author answers a question   | reproduces, restates the issue as a spec comment, labels it                                 | `agent-run.yaml`   |
| `design`        | label `agent:design`                                            | decides an open design question by the policy, writes the decision                          | `agent-run.yaml`   |
| `design-review` | label `agent:design-review`                                     | checks the decision with fresh context; accepts it (`agent:ready`) or sends it back         | `agent-run.yaml`   |
| `implement`     | label `agent:ready`, when a slot is free                        | fixes the issue from the spec on `claude/issue-N`, opens the PR                             | `agent-run.yaml`   |
| `fix`           | CI or the review fails on an agent PR                           | reads the failure, pushes a fix (at most `AGENT_MAX_FIXES` times, then `agent:stuck`)       | `agent-run.yaml`   |
| `review`        | every push to a PR from this repository, and the sweep          | reviews the diff with fresh context, always with main's workflow and instructions; approval sets the required status `Agent review` on the head commit, then it turns on auto-merge | `agent-review.yaml` |
| `supervisor`    | every 6 hours                                                   | unsticks, files issues for flaky legs and regressions, updates the status issue            | `agent-run.yaml`   |

Merging is GitHub auto-merge: the reviewer turns it on, and GitHub merges once the required
checks pass (`Dart CI conclusion`, `Flutter CI conclusion`, `PR commit messages`, `Agent review`).
Releasing is the existing auto-release (`*-auto-release.yaml`, behind `AUTO_RELEASE_ENABLED`),
and the rules_dart floor PR it opens is reviewed and merged like any other PR.

## Labels (the state of an issue)

`agent:triage` → `agent:ready` | `agent:design` | `agent:needs-info` | `agent:wontfix` →
`agent:working` → PR → merged (the issue closes from `Fixes #N`). `agent:design` →
`agent:design-review` → `agent:ready`. `agent:stuck` means the supervisor owns it. `agent:macos`
makes the issue's runs take a macOS runner (this repository's Mac mini when it is online, else
hosted `macos-26`). `agent:untrusted` marks an issue whose author is not in
`AGENT_TRUSTED_AUTHORS`; see the policy.

## Repository settings the pipeline needs

- Secrets: `CLAUDE_CODE_OAUTH_TOKEN` (from `claude setup-token`; runs use that subscription).
- The Claude GitHub App installed on the repository (agents push, label and merge as it, so
  their pushes start CI and their merges start the push workflows).
- Variables: `AGENTS_ENABLED=true`, `AGENT_TRUSTED_AUTHORS` (comma separated logins),
  `AGENT_MAX_PARALLEL` (heavy runs at once, default 2), `AGENT_MAX_FIXES` (default 5),
  `MAC_RUNNER_HEARTBEAT` (written by the Mac mini, see `ops/mac-runner/`).
- Settings: auto-merge allowed; the `main` ruleset (PRs only, the four required checks, no
  force push, no deletion) and the `rules_*-v*` tag ruleset (only the release workflows).

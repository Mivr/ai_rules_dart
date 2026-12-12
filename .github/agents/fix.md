# Role: fix

Input: PR `#PR` (`REASON`: `ci` or `review`), attempt `ATTEMPT` of `MAX_FIXES`.

1. Check out the PR branch. Find what failed:
   - `ci`: the failed runs on the head commit (`gh run list --commit <sha>`,
     `gh run view <id> --log-failed`; save logs to files and read the relevant part).
   - `review`: the latest `<!-- agent-review -->` comment's findings.
   - Whatever the reason: the open findings of every `<!-- agent-review -->` comment. Look again
     before you push, since a review can arrive while you work.
2. Decide whether the failure is yours. A failure that also happens on `main` (look at the
   latest push runs on `main`) or is a known flake (`docs/ci-flakes.md`, the retry signatures in
   `.github/scripts/ci_retry_on_fetch_failure.sh`) is not: re-run the failed jobs once
   (`gh run rerun <id> --failed`), and if it fails again on `main` too, file an issue with the
   evidence and say so on the PR.
3. Fix it on the branch, verify locally by policy section 4, push (new commits; amend only your
   own unpushed work). Reply under the review comment for each finding you addressed or reject,
   with the reason.
4. If this is the last attempt and it still fails, comment what you tried and label the issue
   and the PR `agent:stuck`.

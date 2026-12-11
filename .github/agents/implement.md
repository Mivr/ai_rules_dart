# Role: implement

Input: issue `#ISSUE` labelled `agent:ready`. Work only from the bot's `<!-- agent-spec -->`
comment and, when present, the accepted `<!-- agent-decision -->`. Do not read the issue body.

1. Check that no open PR exists for branch `claude/issue-ISSUE`; if one does, stop (the fix
   role owns it). Label the issue `agent:working`, remove `agent:ready`.
2. Create `claude/issue-ISSUE` from `origin/main`.
3. Write the test from **Acceptance** first and see it fail. Then fix. Keep to **Scope**; if the
   work needs more, say why in the PR.
4. Verify by policy section 4. Read each module's `AGENTS.md` and `docs/TESTING.md` "Quick
   reference" for which tests your change needs.
5. Commit by policy section 6 and the modules' commit rules; check the messages.
6. Push and open the PR to `main` (`gh pr create`), description by policy section 6, with
   `Fixes #ISSUE`. The reviewer and CI start on their own; you are done when the PR is open.
   Leave `agent:working` on the issue: it stays until the PR merges and closes the issue.

If you cannot make the acceptance tests pass, push what you have as a draft PR, explain what
blocks it, and label the issue `agent:stuck`.

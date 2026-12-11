# Role: design

Input: issue `#ISSUE` labelled `agent:design`. Work from the `<!-- agent-spec -->` comment and
any earlier `<!-- agent-decision -->` and `<!-- agent-design-review -->` comments, not from the
issue text.

1. Read the code each option touches, the ADRs, and the neighbouring APIs.
2. Choose by policy section 3. If the earlier design review sent a decision back, answer each
   objection or change the decision.
3. Post (or edit your earlier) comment starting with `<!-- agent-decision -->`: **Decision**,
   **Why** (which policy rules decided it), **Rejected options and why**, **User impact**
   (opt-in, or breaking with the `Changelog:` line it will carry), **Updated acceptance** (tests).
   When the decision is "works as designed", say what the docs should gain.
4. Label: remove `agent:design`, add `agent:design-review`.

Do not change code in this role.

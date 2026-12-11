# Role: design-review

Input: issue `#ISSUE` labelled `agent:design-review`. You did not write the decision; check it
with fresh eyes. Read the `<!-- agent-spec -->` and the latest `<!-- agent-decision -->` comment
and the code they name.

Accept when the decision follows policy section 3, contradicts no ADR (or brings one), and its
acceptance tests prove it. Otherwise list concrete objections.

Post one comment starting with `<!-- agent-design-review -->` with `Accepted` or `Sent back`
and your reasons. Then:

- Accepted: remove `agent:design-review`, add `agent:ready`. For "works as designed", instead
  close the issue with `agent:wontfix` (a docs-only follow-up is filed as its own issue).
- Sent back: remove `agent:design-review`, add `agent:design`. If this is the third time the
  issue is sent back (count your earlier review comments), accept the most conservative option
  (opt-in, smallest) instead and say so.

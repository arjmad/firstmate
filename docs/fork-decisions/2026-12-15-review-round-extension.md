2026-12-15: Arjun approved one extra review round for one capped pull request ("Approve one extra round for PR 159. Keep all checks and hold deployment until they pass."), and the review tool had no way to accept that approval.
Decision: a recorded captain decision can grant one named pull request one review round past the round cap of the [bounded review](2026-12-12-bounded-review.md); without one, the cap is unchanged and a capped pull request with blockers stays parked.
Why: each approval otherwise needed a hand workaround, such as pinning exact revisions in the planner.

## Granting a round

Run `bin/fm-code-review.sh extend <pr-url> --decision <row-id>` from any firstmate home on the Fleet Tasks backend.
The command reads the row with `show --any-home`, so a secondmate's home can use a decision the main home holds; a markdown backlog keeps no stored answer, so a home on one grants nothing.
It prints the recorded answer, then posts one comment on the pull request that names the pull request and the row.
Read the printed answer: any condition after its first sentence binds whoever runs the round, so pass it on to them, because the tool does not enforce it and its comment does not repeat it.

The row grants a round only when all of these hold, and anything else is refused:

- It is a row of kind `captain`, closed, not held, and its newest record is an answer in the owner's own words, not an evidence close or a release.
- Its title, question, note or answer holds the pull request's full URL, and no URL of another pull request with the same number.
- The answer itself says yes, opening with a sentence such as `Approve one extra round for PR 159.` or `One extra round for 159 only`.
  On a button answer the picked choice is what counts.
  `Keep 159 held`, a general rule, a yes to a whole batch and a first sentence that names several pull requests are refused.

So ask on a new row of its own, never by holding the ship's own row, whose answer is a release.
`bin/fm-captain-hold.sh hold <new-row-id> --title "<title>" --kind arjun-only --reason "<why, with the pull request's full URL>" --options 'One extra round for <number> only|Keep <number> held' --recommend 'One extra round for <number> only'` files it as a `captain` row with those choices.
Whoever records a typed answer puts the approval sentence first, with no name, date or other text before it.

## What a grant changes

`bin/fm_review_loop.py` allows the capped rounds plus one for each different decision whose comment names this pull request, so repeated grants of one decision, from one host or two, count once.
A grant counts only when the pull request had used every capped round before its comment, so one spent under the earlier three-round cap adds nothing to the present one, and `extend` refuses below the cap.
The row is the decision, so a second extra round needs a second answered row, and answering the first row again adds nothing.
Plan, review, record, status, publish and merge all use that planner, and they read the comment, never the row, so every host reaches the same verdict.
A host still running an older firstmate has a lower limit and refuses a round past it, so update every host that reviews or merges first.
After a host takes a higher cap, plan again each pull request parked at the old one, because its worker does not notice the change on its own.
Tell the worker to resume only when that plan is not `escalate`; any other escalation it shows still goes to the owner.
Use `--resolve-key` for that message only while the worker's own status log still holds the `needs-decision`; once the question moved to a captain row, send it without the flag, because a keyed reply there is recorded as the captain's answer.
That captain row is moot by then, and the `captain-hold-lifecycle` skill owns how a moot call closes.
The comment is trusted as the other review markers are, from owners, members and collaborators.
Nothing else is waived: every reviewer the tier needs, every check, every earlier finding and a reason for each open blocker are still required.
A tier change at the cap gets its full review from the granted round.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| Grant one pull request one more review round on a recorded captain decision | `bin/fm-code-review.sh` (`code_review_extend`, `code_review_extensions`), `bin/fm_review_loop.py` (`approval`, `extensions`, `plan`), `tests/fm-code-review.test.sh` (`test_review_round_extension`), `tests/test_review_loop.py` | none | carried | ed7ea46a |
| Say when an approved extension applies and how to grant it | `docs/task-lifecycle.md`, `docs/scripts.md`, `docs/fork-decisions/2026-12-12-bounded-review.md`, `.agents/skills/crewmate-delivery-protocol/SKILL.md` | `docs/scripts.md` | carried | ed7ea46a |

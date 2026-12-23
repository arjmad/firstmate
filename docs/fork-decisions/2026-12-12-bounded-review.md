2026-12-12: bound the cross-family review to a fixed number of rounds per pull request, three at first and ten since 2026-12-16.
The owner chose a limit in the December 10 review redesign to keep checking fixes without restarting the same review.
The owner raised it to ten on 2026-12-16 ("Keep going, stop at 10"), because the three-round limit stopped reviews that were still finding defects: of 111 pull requests reviewed under it, 62 reached round three and 8 of those were clean there.
Fixing and reviewing again up to the limit needs no approval, and a pull request that is still blocked after round ten goes to the owner.
Every other `escalate` below still stops at any round.
From round three, a plan with open blockers carries `step_back`, which tells the author to fix the shared cause, simplify the change or split the pull request before the next push.
A review's own plan predates its findings, so the author plans again after each review and before any fix.
This updates [the cross-family gate](2026-12-11-cross-family-gate.md) and the record checks in [review tiers](2026-12-11-review-tiers.md).
A clean review can finish after one round.
Both high-tier reviewers count as one round.
A model failure before publication consumes no round.
A recorded owner decision can add one round for one pull request, as the [extension record](2026-12-15-review-round-extension.md) says; every limit below counts it.

## Direct use

Set `author` to the actual author family (`codex`, `claude` or `gemini`) and keep it the same across rounds.
Run `bin/fm-code-review.sh plan "$url" --author "$author"` for a read-only preview in a temporary clone.
If the branch and task metadata cannot establish the author, supply it explicitly.
The preview does not call models or post to the pull request.

- `checks` — Follow the existing exemption and checks procedure.
- `full` — Run `bin/fm-code-review.sh review "$url" --author "$author"` on the first revision, and again on the whole change after its tier changes to standard or high, or after an update from the base branch that no delta can separate.
- `delta` — Use the same command to check fixes, affected callers and new failures since the last reviewed head.
- `covered` — Answer open findings and record the reviewed patch once.
- `escalate` — Stop for an owner decision. A limit or an unsafe comparison cannot approve a change.

Standard review requires one other family.
High review runs Claude and Codex concurrently, validating both replies before it posts findings.
A reviewer from the author's own family is supplemental.
Gemini is supported as an author only.

Automated skill captures use `--author capture` because several models may have edited a checkout.
They require both reviewers even at standard risk, including when the caller selects legacy mode.
Capture landing requires capture authorship in status, record and the merge wrapper.
A generic review, including a legacy one, cannot stand in for the capture pair.
If recording was interrupted, a retry can reuse a complete capture review with no blocking finding, whatever notes it holds.
Before posting findings the launcher posts a publication marker.
A missing run report after that marker requires an owner decision.

Each blocker carries an ID made from the run, reviewer and ordinal.
The next prompt includes the open IDs with up to 1,000 characters of evidence per finding.
To fit a single comment the launcher shortens all excerpts together, falling back to IDs and the original threads if needed.
Both complete report bodies must fit before the first finding posts.
Fix or answer each one in its thread, then run `bin/fm-code-review.sh record "$url" --expected-head "$current_head"` with one `--answer ID 'reason and verification'` per open blocker.
Add the existing `--gate` statement for a gate edit.
A clean follow-up or blanket note cannot discharge prior blockers.
A trusted operator attests to the answers and still judges their substance.

## Compatibility

The record must reference the latest complete run for the current tier, author, target branch and patch fingerprint.
A bounded record requires the exact current head, since identical patch IDs can affect different locations.
After a rebase onto a newer base, plan again: the whole change gets a fresh full review.
History rewritten at an unchanged tier and merge base escalates when the previous head is no longer an ancestor.
A capture is the exception: it force-pushes one fresh commit on each run, so its rewrite gets a fresh full review that consumes a round and leaves earlier blockers open (firstmate, 2026-12-20).
Oversized patches fall back to the head commit. All bounded coverage still requires the same merge base.
Before posting success, recheck the target branch, merge base, diff and head.
A refused merge can retry only on the same branch and head after checking review coverage again.
A changed patch requires a descendant of the reviewed head at the same merge base for incremental review.
A merge-style base update also needs a new review, even if the patch ID stays unchanged.
A delta is safe when the only parents are the previous head and the new merge base, their unique common base is the previous merge base, the patch ID is unchanged, and the head's tree is the one git makes by merging those parents itself.
The reviewer examines everything added since the previous head. This consumes a round.
When the clone finds several best merge bases, verify GitHub’s selected base against those candidates and its PR diff. This applies to every review tier.
Also check the PR diff when the planner selects a full review because the merge base changed.
Compare hunk positions and content. Blob ID abbreviations and optional hunk headings may differ. The selected base and patch must still match before publication. Bounded reports for these comparisons also bind the served patch through record and merge.
An optional `fm-patch` line follows the original proof so older readers can still use the report. Concurrent reviews of the same revision count once. The reviewers in each run must agree. Use the newest verified fingerprint in that round and require it to match the live patch. All earlier findings still need answers. A confirmed mismatch makes the revision unreviewed, so publishing replaces an existing success with pending.
A failed comparison or an empty response stops the run for a retry. An explicit size refusal still allows whole-clone review when the clone found just one base.
A change to the standard or high tier below the round limit needs one fresh full review by every reviewer the new tier requires, in place of a delta, because a delta cannot answer for reviewers who never saw the whole change (the owner, 2026-12-15).
That review consumes a round and leaves earlier blockers open.
A moved head with a new merge base gets the same full review when it is not the safe base update above, such as a fix pushed together with a merge of the base, a conflict resolved in that merge, or a rebase (the owner, 2026-12-16: "Yes, review it all again").
A change to the low tier needs no review, but an open blocker still requires owner attention.
Unproven ancestry at an unchanged tier and merge base outside a capture, a changed author or target branch, incomplete published runs and exhausted rounds require owner attention.
Status, publish and merge recognize bounded evidence without the original environment.
For ordinary PRs a plain record retry can republish an existing legacy review.
If the only missing item is the gate statement, add it before planning.
The final read verifies the head and target together. GitHub pins only the head on merge, so a retarget after that read remains possible.
The compatibility setting `FM_REVIEW_LOOP=off` cannot carry or replace bounded evidence.
Only legacy workflows accept `--family` overrides or `--carry`.

Review and record share a per-PR lock for callers using the same local cache.
The launcher rechecks history and revision before posting findings.
Both legacy and bounded writers acquire the lock before detecting the review mode.
Two hosts can still race and spend quota, so keep one writer per PR.
Consecutive complete reports for the same revision count as one round and retain all open blockers.
Two complete pairs may post interleaved reports for that revision.
Partial pairs cannot be combined across runs.
As before, the gate trusts comments from owners, members and collaborators.
It cannot authenticate a provider call or verify thread closure independently.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| Bound review, carry open blockers and verify the recorded run on the merge path | `bin/fm-code-review.sh`, `bin/fm_review_loop.py`, `tests/fm-code-review.test.sh`, `tests/test_review_loop.py`, `tests/fm-pr-merge.test.sh`, `tests/pr-merge-helpers.sh` | `tests/fm-pr-merge.test.sh`, `tests/pr-merge-helpers.sh` | carried | ed7ea46a |
| Apply the real comment filters to legacy records in the GitHub Enterprise and captain hold fixtures | `tests/fm-pr-check-security.test.sh`, `tests/captain-hold-helpers.sh`, `tests/fm-captain-hold-teardown.test.sh` | same files | carried | ed7ea46a |
| Align merge refusal and capture routing | `bin/fm-pr-merge.sh`, `bin/fm-capture-land.sh`, `tests/fm-capture-land.test.sh` | `bin/fm-pr-merge.sh` | carried | ed7ea46a |
| Explain and test planning, individual answers and escalation | `docs/scripts.md`, `docs/task-lifecycle.md`, `.agents/skills/crewmate-delivery-protocol/SKILL.md`, `tests/fm-dod-lib.test.sh` | same files | carried | ed7ea46a |

2026-12-07: a capture land gives an unreviewed capture pull request its code review before the merge, as part of the one-merge-path rule of [2026-12-06-one-merge-path.md](2026-12-06-one-merge-path.md) that every merge path posts a `review` status first.
That decision ended the Markdown path exemption, so a capture pull request, which changes only skill files, now reads unreviewed, and `bin/fm-pr-merge.sh` refused every capture `bin/fm-capture-land.sh` and `bin/fm-capture-autoland.sh` tried to land.
Decision: `bin/fm-capture-land.sh` runs `bin/fm-code-review.sh review`, then `record`, which publishes the `review` status, before its merge, and pins that merge to the head it checked.
It records only a review that posted no finding at a head that did not move, and deletes its own record again when the record covers another diff than the one the review saw, so a re-run never trusts it.
A finding, a failed review, or a moved head stops the land before the merge with the task in flight, and its reason leads the last output line, so the findings reach firstmate through the capture note's wake.
`review` takes `--model` as an option now, defaulting to the home's pinned review model, so every unattended caller (this one, the business receipts roll-up, the skills capture) runs the pin without a second copy of it.
Why: the capture command runs unattended, so it cannot fix or answer a finding, and a record over an open finding would claim a review that did not settle.
No upstream proposal: the capture land command and the review script are this fork's own.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The capture land's code review step: status, a headless review, a record only after a review with no finding at an unmoved head, a mismatched record deleted, and a merge pinned to the checked head | `bin/fm-capture-land.sh` (header step 4, `review_capture`, `review_cli`, `review_why`, `review_head_unmoved`, `not_landed`), `tests/fm-capture-land.test.sh` (`test_unreviewed_capture_is_reviewed_and_recorded_before_merge`, `test_reviewed_capture_merges_without_a_new_review`, `test_review_that_does_not_pass_keeps_the_record_and_merges_nothing`), `bin/fm-capture-autoland.sh` (header), `docs/scripts.md`, `docs/configuration.md` | none (fork files) | carried | ac3e1a56 |
| `review` without `--model` runs on the home's pinned review model | `bin/fm-code-review.sh` (header, `review`), `tests/fm-code-review.test.sh` (`review-default-model`) | none (fork files) | carried | ac3e1a56 |

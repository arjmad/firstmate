2026-12-21: a merge-gate review finding blocks a pull request only when it matters in real use, and every other finding is a note.
Arjun approved it in T3 on 2026-12-21 ("yes, raise the bar and skip review for workspace reports"), after a study of the 333 reviewed pull requests merged from 11 to 21 December.
A finding is blocking when it shows in normal use, when it could lose money, reach a customer, leak private data or destroy data that has no other copy, or when the failure has already happened in real work.
Why: the prompt called a hang, a race and a dead process "ordinary triggers", against his 2026-12-17 ruling that a failure nobody has seen in real work does not hold a change (the fleet's `docs/risk-tiers.md`).
Those pull requests took 890 rounds, one review took 2 to 3 minutes, and the repeat rounds took about 127 hours; about 58% of the 3,315 blocking findings were below the new bar, by a model's labels that matched a hand sort on 86 of 100.
A replay of the same rounds under the bar gave 625 rounds and 69 hours, and missed 81 findings that show in normal use, 8 of them about money, customers or data; a three-round cap saved about as much and missed 175 and 21.
The prompt also names the invented starts reviewers used, such as an altered total or a restored old copy, because the first wording left them blocking.
Replaying the old and new prompts at the first-reviewed commit of eight past pull requests, with posting blocked, cut blocking findings from 45 to 22 and kept the real catches checked by hand: payroll names dropped, a receipt counted twice and a deadline read a day early.
Four more pull requests not used to tune the wording fell from 40 to 21.
The severity value stays `nit`, which the bounded review already does not count as a blocker, and a finding with no severity blocks.
A note goes in the reviewer's run comment, opens no thread and needs no answer.
The `posted:` line counts blocking findings only, so a review that holds only notes lets an unattended skill capture land, at once or when an interrupted landing resumes.
The ten-round limit, both families on the high tier and every check are unchanged.
This amends [the 2026-11-10 focus](2026-11-10-code-review-focus.md) and [the 2026-11-13 posting](2026-11-13-code-review-posts-findings.md) records.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The review prompt carries the bar, and only blocking findings post as threads and count in the `posted:` line | `bin/fm-code-review.sh` (`code_review_focus`, `code_review_prompt`, `code_review_post_findings`, `code_review_run`, `code_review_notes`, `code_review_render_run`, `code_review_record`, header), `bin/fm_review_loop.py` (`plan`), `tests/fm-code-review.test.sh`, `tests/test_review_loop.py` | none (fork-only script) | carried | ed7ea46a |
| The worker's steps, the merge refusal and the capture recovery ask for answers to blocking findings only | `.agents/skills/crewmate-delivery-protocol/SKILL.md`, `docs/task-lifecycle.md` (Code review before merge), `bin/fm-pr-merge.sh` (unreviewed refusal message), `bin/fm-capture-land.sh` (`review_capture`) | `bin/fm-pr-merge.sh`, `docs/task-lifecycle.md` | carried | ed7ea46a |

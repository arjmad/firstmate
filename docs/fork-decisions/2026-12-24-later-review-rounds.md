2026-12-24: later review rounds block less and cost less, by three changes Arjun approved in T3 ("build one through four"), after a study of the 187 pull requests first reviewed from 22 to 24 December and merged by then (456 rounds).
From round two, a finding whose defect is in a Markdown file blocks only when it could lose money, reach a customer, leak private data or destroy data that has no other copy, or when the failure has already happened in real work.
Showing in normal use alone makes it a note, and a finding in any other file keeps the whole [real-use bar](2026-12-21-review-real-use-bar.md).
Business keeps the whole bar for its documents in every round, because they are the steps its orders and shipments follow.
Why: 153 of the 304 blocking findings after round one were in Markdown files, and one fleet pull request (https://github.com/arjmad/fleet/pull/1730) was held in rounds five to seven by one runbook step.
A replay of the rounds outside business saved 55 of the 456 rounds and 9.6 hours of waiting; with business included, one blocker outside a document would have been missed.
On a Claude-written high-tier pull request, Codex alone reviews once both families have finished two rounds at that tier.
Why: Claude raised 14 blockers with no Codex blocker within 15 lines, all in rounds one and two.
Only rounds by both families since the pull request last became high tier are counted, so one raised to that tier late, or back to it, still gets both on the whole change.
A Codex-written pull request keeps both families, and so does a capture.
A review that blocks puts a ready pull request to `main` back to draft where `main`'s workflows skip a draft, so its fix pushes run no full suite; its author marks it ready again after a clean, recorded review.
A capture is left as it is, because it lands unattended.
The ten-round limit, the checks, the answers a record needs and round one are unchanged.
This amends [review tiers](2026-12-11-review-tiers.md) and [the bounded review](2026-12-12-bounded-review.md).
A host whose firstmate predates this reads a round by Codex alone as incomplete evidence and escalates, so update every host that reviews or merges.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The follow-up rule for documents, and a blocked pull request back to draft | `bin/fm-code-review.sh` (`code_review_followup_rule`, `code_review_back_to_draft`, `code_review_prompt`, `code_review_run`, header), `tests/fm-code-review.test.sh` (`test_review_later_rounds`) | none (fork-only script) | carried | ed7ea46a |
| Codex alone after two rounds by both families | `bin/fm_review_loop.py` (`solo`, `complete`, `history`, `plan`), `tests/test_review_loop.py` | none (fork-only script) | carried | ed7ea46a |
| The worker's steps say both | `.agents/skills/crewmate-delivery-protocol/SKILL.md`, `docs/task-lifecycle.md` | `docs/task-lifecycle.md` | carried | ed7ea46a |

2026-12-14: In T3, the owner approved one extra independent review for each of two fixed revisions, keeping every release check.
This is a narrow exception to the [three-round limit](2026-12-12-bounded-review.md).
The planner compares two SHA-256 digests to keep the private repository and commit identifiers out of this public fork.
Each covers the lowercased canonical GitHub URL, author family, tier, target branch, merge base, ordered first three heads and final head, encoded as a compact JSON array.
Only the usual incremental review can run, and only a complete matching review can support a record.
A different head needs a new decision.
For these two revisions only, export `GH_HOST=github.com` before planning and keep it set for review, recording, status, publication and merge.
If the host is missing or different for a pinned target, the planner reports a configuration error and publication stops without replacing an existing status.
Retry with the explicit host in the current shell.
The host setting alone grants no extra rounds.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| Bind the two one-time reviews to their exact histories and targets | `bin/fm-code-review.sh`, `bin/fm_review_loop.py`, `tests/test_review_loop.py`, `docs/task-lifecycle.md`, `.agents/skills/crewmate-delivery-protocol/SKILL.md` | none (fork-only) | carried | 35a1b8e6 |

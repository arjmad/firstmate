2026-12-04: The main firstmate dispatched `noticed-mate-pr-merged-by-main-forward-stays-open`, the gap the covering-ship record of the same day left open.
The main home adopted and merged a secondmate's sites PR for the handed-off row `audit-1201-sites-1`, and the secondmate tore its task down in the same second, before its merge poll ran.
Teardown read the PR as merged and then removed the poll, so no merged line reached the parent channel, and the mate's own `done [key=<id>]` line carries the PR URL, which `close-handed-off` reads as a ready report; the main home's forwarding row stayed open.
Decision: teardown publishes the merge its delivery-PR gate proved, through `fm_merge_outcome_report` with a new `teardown` origin, right after its post-reap safety check and before it removes the poll or closes the backlog row.
A secondmate home reports upward as for a merge it made itself, with the authority the poll would have read; a main home records nothing, because its own teardown closes the task; the outcome's merge marker absorbs a merge the poll or `bin/fm-pr-merge.sh` already reported; a failed publication refuses the teardown while the copy is intact, so a rerun retries it.
Rejected: having `close-handed-off` read the forge for a mate's done line that carries a URL, because the main home would then query the forge on every watcher poll for a line the mate's own home can publish once.
Not covered: a teardown run with `--force`, or with no recorded PR and none found for the branch, proves no merge and publishes nothing.
No upstream proposal: the forwarding row and the parent channel's `close-handed-off` reader are this fleet's.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| Teardown publishes the merge of a PR no poll reported before removing the poll | `bin/fm-teardown.sh` (sources, `delivery_pr_landed`, `teardown_publish_merge`), `bin/fm-merge-outcome-lib.sh` (header, `fm_merge_outcome_report` origin `teardown`), `tests/fm-teardown.test.sh` (`test_secondmate_teardown_publishes_a_merge_no_poll_reported`), `tests/fm-backlog-handoff.test.sh` (`test_forwarding_row_closes_with_a_merge_its_teardown_published`) | `bin/fm-teardown.sh`, `bin/fm-merge-outcome-lib.sh`, `tests/fm-teardown.test.sh`, `tests/fm-backlog-handoff.test.sh` | carried | 01ad11c8 |

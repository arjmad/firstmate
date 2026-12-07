2026-12-04: The main firstmate dispatched `noticed-secondmate-forwarded-rows-not-closed` from the 2026-12-03 backlog sweep, which found 14 of its 37 settled rows were forwarding rows the secondmate's outcome never closed.
The secondmate worked most handed-off rows under a ship of its own: a noticed row on the ship's `Covers:` line, an idea row refiled as a new ship row, so its merged line named only the ship and `close-handed-off` in the main home matched nothing.
Decision: a secondmate's merged line ends in `covers=<id>[,<id>...]`, read from the ship's own `Covers:` lines, and the main home's `close-handed-off` closes a forwarding row from a merged line whose `covers=` names its id exactly, with that PR.
A covered row the mate's landing rewrote to a remaining step still reads done in the main home, its rest tracked in the mate home; that is the cost of closing from the ship's merge, the one fact the main home can see.
The `Covers:` reader now ends a line's ids at the first token that ends a sentence, because real lines carry prose after the ids ("Covers: a. method=poteto-mode. Part of b.") that it read as row ids.
Not covered: an idea row the mate refiled as a new ship row and removed, which keeps no `Covers:` link, and a same-id row whose PR another home merged before the mate's poll published a merged line.
No upstream proposal: `Covers:` and the forwarding row are this fleet's.
Superseded on 2026-12-07 by [2026-12-07-handoff-closes-from-the-mate-row.md](2026-12-07-handoff-closes-from-the-mate-row.md): the mate's own close of the covered row reports it, and the merged line carries no `covers=`.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| A secondmate's merged line names the rows its task's `Covers:` line carries | `bin/fm-merge-outcome-lib.sh` (header, sources, `fm_merge_outcome_report`), `bin/fm-backlog-row-lib.sh` (header, `fm_backlog_row_covers`), `tests/fm-pr-merge.test.sh` (`test_secondmate_merge_line_names_the_rows_the_ship_covers`) | `bin/fm-merge-outcome-lib.sh`, `tests/fm-pr-merge.test.sh` | superseded by #PRNUM | 01ad11c8 |
| `close-handed-off` closes a forwarding row from a covering ship's merged line | `bin/fm-inbox.sh` (`handed_off_outcome`, `cmd_close_handed_off` header), `docs/secondmate-parent-channel.md`, `tests/fm-backlog-handoff.test.sh` (`test_forwarding_row_closes_with_a_covering_ships_merge`) | `bin/fm-inbox.sh`, `docs/secondmate-parent-channel.md`, `tests/fm-backlog-handoff.test.sh` | superseded by #PRNUM | 01ad11c8 |
| The `Covers:` reader stops at the end of a sentence | `bin/fm-backlog-row-lib.sh` (`fm_backlog_row_covers_of_body`) | none | carried | 01ad11c8 |

2026-12-21: Arjun approved making landing work from any agent, without firstmate running (Fleet Tasks ft-8003d013).
A session that ran the sync command a GitHub direct merge prints still had to prove by hand that each live checkout held the merge.
Decision: the printed command carries the merge commit in `FM_FLEET_SYNC_EXPECT`, and the sync given it ends with one `live check:` line per live checkout of that project.
The merge still runs nothing, as [2026-12-07-direct-merge-lands.md](2026-12-07-direct-merge-lands.md) decided.
A version that started the sync from the merge (arjmad/firstmate PR 475) drew 18 blocking review findings in seven rounds, on declining deploy commands, waiting, overlapping runs and lost logs; none of that exists when the session runs the one command itself.
The check only reads, runs after the sync, and changes no sync step or exit status.
No upstream proposal: the direct form is this fork's own patch.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| `FM_FLEET_SYNC_EXPECT` ends a single-project sync with `live check:` lines, and the command printed after a direct merge sets it | `bin/fm-fleet-sync.sh` (`report_live_expect`), `bin/fm-pr-merge.sh` (`direct_print_live`), `docs/configuration.md`, `tests/fm-fleet-sync.test.sh` (`test_expected_commit_ends_with_live_checks`), `tests/fm-pr-merge.test.sh` | same files | carried | ed7ea46a |

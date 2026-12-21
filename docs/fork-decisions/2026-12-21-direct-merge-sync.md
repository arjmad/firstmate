2026-12-21: Arjun approved making landing work from any agent, one repository first (Fleet Tasks ft-8003d013).
[2026-12-07-direct-merge-lands.md](2026-12-07-direct-merge-lands.md) had a direct merge only print the sync command, so a change stayed off until a session ran it or firstmate's watcher did, and the watcher was down for 26 hours on 2026-12-17 to 12-19.
Decision: for a project `config/direct-merge-sync` names, a GitHub direct merge runs `bin/fm-fleet-sync.sh` for that clone at once.
The merge script still judges nothing itself, which is where the first 2026-12-07 version failed: the sync owns every guard and also prints whether each live checkout holds the merge commit.
Only a project whose live-checkouts entries are each just a project and a path is synced: post-update commands and captures have receipts, detached runs and overlapping runs that need their own proof, which is a later step.
Every project the file does not name keeps the 2026-12-07 behavior, and the task form is unchanged.
No upstream proposal: the direct form is this fork's own patch.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| A GitHub direct merge syncs the projects `config/direct-merge-sync` names | `bin/fm-pr-merge.sh` (`direct_sync_enabled`, `direct_sync_project`, `direct_print_live`), `docs/configuration.md`, `tests/fm-pr-merge.test.sh` (`make_direct_sync_case`, `test_direct_merge_syncs_a_named_project`) | same files | carried | ed7ea46a |
| `FM_FLEET_SYNC_EXPECT` ends the single-project sync with a `live check:` line per live checkout | `bin/fm-fleet-sync.sh` (`report_live_expect`, `pin_plain_live_entries`, `sync_live_checkouts`) | `bin/fm-fleet-sync.sh` | carried | ed7ea46a |

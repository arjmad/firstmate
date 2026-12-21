2026-11-28: Arjun chose "All six (Recommended)" at the helm for the six helm context savings, after the helm session of 11-27/28 compacted 34 times in 32 hours.
Item 6 is quieter tool output: one compact status command, shorter wake-drain lines, and no gh hint block.
`bin/fm-fleet-view.sh --compact` answers a quick status question in one line per live worker, secondmate child and live captain call, with counts for the rest, so the helm no longer reads the full view or loads the bearings skill for it.
Its captain calls use the snapshot's own live classification, so they match Bearings' Captain's Call.
The secondmate home summary's endpoints rows gain each child's repo, PR URL and status age, which the compact view prints; older summaries without them read as unknown.
The wake drain's queued-signal annotations and UNREAD STATUS section cut each status line to the shared 220-character status-line cap and name the full status log, because those lines are shown once.
This reverses upstream's full-line annotation from https://github.com/kunchenguid/firstmate/pull/2331 (`tests/fm-wake-queue.test.sh` pinned it): every unread line still prints, cut on a character boundary, with its log named.
The gh hint block comes from gh 2.106 itself when it detects an agent, so its fix is a gh wrapper in the `~/nix` repository, not this fork.
No upstream proposal: the compact view and the cap serve this fleet's helm load.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| Compact fleet status read | `bin/fm-fleet-view.sh` (`--compact`, shared `VIEW_DEFS`), `.agents/skills/bearings/SKILL.md` (description), `docs/scripts.md`, `docs/architecture.md` | same files | conflicted | ed7ea46a |
| Home summary endpoints carry repo, PR URL and status age | `bin/fm-fleet-snapshot.sh` (`secondmate_home_summary_json` endpoints, header contract) | same file | carried | ed7ea46a |
| Wake drain caps annotation and UNREAD STATUS lines with the full log path | `bin/fm-line-cap-lib.sh` (`fm_cap_status_line_var`), `bin/fm-wake-lib.sh` (`fm_wake_print_annotations`, `_fm_wake_cap_event`), `bin/fm-wake-drain.sh` (`print_unread_status_section`), `docs/architecture.md` | same files | conflicted | ed7ea46a |
| Tests for both | `tests/fm-bearings-snapshot.test.sh` (`test_compact_fleet_view_matches_bearings_calls`), `tests/fm-wake-drain-unread-status.test.sh` (`test_long_status_line_is_capped_with_its_full_log_path`, `test_long_multibyte_status_line_is_cut_on_a_character`), `tests/fm-wake-queue.test.sh` (`test_enrichment_preserves_all_unread_lines_and_status_file_failures`) | same files | carried | ed7ea46a |

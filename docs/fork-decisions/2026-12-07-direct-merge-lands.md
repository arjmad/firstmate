2026-12-07: Arjun ruled that operator sessions outside a firstmate task (a T3 Code thread, a plain Claude Code or Codex session, the Hermes agent Cade) land work end to end as firstmate's peers (fleet `docs/t3code.md`, arjmad/fleet PR 1464; fleet `docs/fleet-manifest.md` Agents, arjmad/fleet PR 1465).
The direct form of [2026-12-06-one-merge-path.md](2026-12-06-one-merge-path.md) ran every merge gate, and Codex and the helm found it left a session unable to finish.
A session that died after the forge accepted the merge, or a queued merge that returned success before it landed, could not be retried: the next run refused the merged pull request as not open.
A merge command that failed after GitHub had merged or queued the pull request ended with the command's error, and a direct merge said nothing about how the change goes live, so the helm saw "merged, not activated" and chased it.
Decision: on GitHub, the direct form reports what the forge reads back and says how the change goes live, and it activates nothing itself.
A pull request GitHub already reads as merged is reported as merged with its head and merge commit, exit 0, and refused only when `--expected-head` names another head.
After `gh pr merge` returns, with any exit status, the read-back decides: merged, queued (never printed as merged), the existing failure, or an unknown outcome with the command that reads it again.
The run ends with one `live:` line per project in this home cloned from the repository, naming the next scheduled sync and the command that syncs it now.
Why the merge script does not activate: `bin/fm-fleet-sync.sh` already owns that, as the scheduled sync the watcher starts so a merge firstmate did not make still goes live, and as `fm-fleet-sync.sh <project>`, the guarded command for one project now.
A first version of this change had the merge script record the merge, sync the project, and judge whether it was live; two reviews found fourteen bugs in that, and a third found six in the fixes, all in code that copied what the sync already guards.
The task form is unchanged, and so are GitLab and Forgejo direct runs.
A direct session that wants the change live at once runs the printed command; the 2026-12-06 record's "syncs no live checkout" still stands.
`bin/fm-pr-merge.sh`'s header owns the line forms and exit statuses.
No upstream proposal: the direct form is this fork's own patch.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| A GitHub direct run reports an already-merged pull request instead of refusing it, takes the forge's read-back over the merge command's exit status, and never prints a queued merge as merged | `bin/fm-pr-merge.sh` (header, `direct_read_pr`, `direct_already_merged`, `direct_finish_read_back_merged`, `direct_print_merged`, `direct_print_queued`, `direct_print_unknown`, `direct_rerun_command`, the GitHub forge branch, outcome tail) | `bin/fm-pr-merge.sh` | carried | ac3e1a56 |
| The `live:` lines after a confirmed GitHub direct merge: clone roots under `projects/` whose resolved origin is the repository, the scheduled interval, and the sync command, with nothing run | `bin/fm-pr-merge.sh` (header, `direct_origin_repo`, `direct_print_live`) | `bin/fm-pr-merge.sh` | carried | ac3e1a56 |
| Tests: an already-merged pull request, another expected head, a failed merge command that reads back merged or queued, a queued and an armed merge, an unread outcome, the live lines, and the other forms unchanged | `tests/fm-pr-merge.test.sh` (`test_direct_already_merged_pr_reports_what_landed`, `test_direct_merge_reports_the_forge_read_back`, `test_direct_merge_says_how_the_change_goes_live`, `test_direct_landing_leaves_the_other_forms_alone`, `test_direct_session_merges_through_every_gate`), `tests/pr-merge-helpers.sh` (the gh mock's `pr-merged`, `merge-commit` and `landed-head` files and its commit parents) | same files | carried | ac3e1a56 |

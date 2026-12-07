2026-12-01: Arjun approved audit finding a1-72 in the 12-01 helm audit walk.
The supervision host merged and tore down routine ships, but the attended branch cannot spawn, so a freed lane stayed empty until main took a turn for another reason.
Its scripted merged line on a second mate's parent channel also carried no `corr=` token, so the second mate answered the main home's request by hand after every host merge.
Decision: a branch teardown of a ship or scout queues one `check: lane freed:` wake for main while ready lane work waits and the lane cap is not full, and a merged line carries every `corr=` token the mate's earlier lines keyed to that task hold.
No upstream proposal yet: the second mate's routed-work answers are this fleet's practice.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| A branch-actor teardown queues one `check: lane freed:` wake, keyed by task, for main when ready ship, scout or unkinded rows wait and `fm-capacity.sh` does not report the lane cap full | `bin/fm-teardown.sh` (`teardown_lane_freed_wake`), `tests/fm-teardown.test.sh`, `docs/task-lifecycle.md`, `docs/supervision-host.md` | same files | carried | ac3e1a56 |
| The merged line on the parent channel carries the task's recorded `corr=` tokens | `bin/fm-parent-channel-lib.sh` (`fm_parent_channel_task_corrs`), `bin/fm-merge-outcome-lib.sh` (`fm_merge_outcome_report`), `tests/fm-pr-merge.test.sh`, `docs/secondmate-parent-channel.md` | same files | carried | ac3e1a56 |
| The lane-capacity integration fixture writes its own idle `/proc/pressure` files instead of linking the host's, so a busy runner's real io stall cannot hold verdicts the cases pin on injected memory | `tests/fm-lane-capacity-integration.test.sh` (case builder) | same file | carried | ac3e1a56 |

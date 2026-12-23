2026-12-23: the board sweep reads every live row's handover lines from one `list --json` call, never one `show --full` per row.
The main firstmate routed it from noticed row ft-310f404c, under Arjun's standing opt-in to poteto-mode for something slow.
Why: one adopted Lavish board made the hourly reconcile look up each backlog row on its own, over 1,000 lookups on Heimdall; on 2026-12-21 that held the watcher past its 300-second heartbeat and delayed a queued event by almost two minutes.
Every tasks-axi at the bootstrap floor (`FM_TASKS_AXI_MIN` 0.2.7, which only the fleet-tasks-v10 release carries) returns each matched task's whole body from `list --json`, on the markdown and the fleet-tasks backend alike.
The read still fails whole, so no board retires on partial evidence: a failed call, JSON that is cut, a count that differs from the tasks returned, and a task with no id, state or body field each fail it, and there is no fallback to a lookup per row.
The match now covers the row's body only, where `board-link` writes the line; the old read matched anywhere in the `show` output, so a title or hold reason that quoted the line counted too.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The board sweep reads the live backlog's handover lines in one bulk call | `bin/fm-procevent.sh` (`board_backlog_handovers`), `tests/fm-procevent-board-retire.test.sh` (`test_handover_read_costs_the_same_at_any_backlog_size`, `test_handover_read_matches_a_row_by_row_read`, `test_a_partial_bulk_read_retires_nothing`) | none (the board sweep is fork-only) | carried | ed7ea46a |

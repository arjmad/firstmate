| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| A bounded lint root on Linux x86_64 measures its peak RSS with perl's `getrusage` when the host has no `/usr/bin/time` | `bin/fm-lint.sh` (`--internal-root`) | `bin/fm-lint.sh` | carried | 5091e530 |
| The dated overdue-pause and reused-task-id cases feed a crew state the classifier counts as working, so the dated case fails when the overdue early return is gone | `tests/fm-watch-triage-pause.test.sh` (`test_pause_ceiling_dated_overdue_pause_opens_one_decision`, `test_reused_task_id_does_not_inherit_overdue_pause`) | `tests/fm-watch-triage-pause.test.sh` | carried | 5091e530 |

2026-12-10: Arjun asked to push the Launchpad Fleet Tasks cutover now, and firstmate briefed its step 4.
Decision: once the backend switch (`fm_tasks_axi_backend_resolve`) selects fleet-tasks, a home's `data/backlog.md` is the read-only copy the cutover leaves, so a write that still names the markdown backend is refused with a message naming the switch, and a read of the file still runs.
On the default markdown setting nothing changes.
Why: the step 2 writers already reach Fleet Tasks on a fleet-tasks home, but a command passing `--backend markdown` still rewrote the file, which would fork the backlog after the cutover's final import.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| One read-only test and refusal beside the switch, failing closed on an unreadable backend configuration | `bin/fm-tasks-axi-lib.sh` (`fm_tasks_axi_markdown_frozen`, `fm_tasks_axi_markdown_frozen_reason`) | `bin/fm-tasks-axi-lib.sh` | carried | ac3e1a56 |
| The wrapper refuses a write naming the markdown backend on a fleet-tasks home and keeps its reads | `bin/fm-tasks-axi.sh` (`guard_frozen_markdown`), `tests/fm-tasks-axi.test.sh` (`test_wrapper_frozen_markdown_backlog`) | `bin/fm-tasks-axi.sh`, `tests/fm-tasks-axi.test.sh` | carried | ac3e1a56 |

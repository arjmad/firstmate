2026-12-13: Arjun approved publishing and installing `fleet-tasks-v8` after the server deployment in T3.
This replaces the [v7 install source](2026-12-12-fleet-tasks-evidence-closes.md) and keeps its existing capability checks.
Version 8 files a scoped task with its blockers in one request and keeps the server receipt after a transfer.
The server must support `POST /api/tasks/blocked` before installing this client.
The release archive has SHA-256 `6277923bd08aab03fb1e20d87f59aa410fa58b889c52d222c3a59ab4aff03a5c`.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| Pin the v8 release for new installs and upgrade instructions | `FM_TASKS_AXI_PACKAGE` and `TASKS_AXI_INSTALL` | `bin/fm-tasks-axi-lib.sh`, `tests/fm-bootstrap.test.sh` | carried | ed7ea46a |

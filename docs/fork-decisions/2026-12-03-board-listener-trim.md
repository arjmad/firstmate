2026-12-03: Firstmate chose, on the Fafnir secondmate's board-listener cleanup task (row 4 of the 2026-11-15 ecosystem cleanup), to trim each armed board's listener instead of sharing one listener across a home's boards.
Each board waited with 8 processes; the runner's owner guard started a `sleep` child every half check interval, and the Lavish poll wrapper ran its interruption filter through a bash subshell.
A shared listener would save about 98 processes but only about 180 MB at 14 boards, because each board's `lavish-axi poll` node process is about 35 MB of its 48 MB and `lavish-axi poll` waits on one board per process, and it would change what a claim's pid means on the path board answers take.
The rest of the saving needs a multi-board poll in lavish-axi, which firstmate takes to the captain separately.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The runner's owner guard waits between checks with `read -t` on a private unlinked FIFO instead of a `sleep` child, falling back to `sleep` when that cannot be set up | `bin/fm-procevent.sh` (`owner_guard_wait_open`, `owner_guard_wait`, `cmd_owner_watchdog`) | `bin/fm-procevent.sh` | carried | 01ad11c8 |
| The Lavish poll wrapper runs its interruption filter as a direct perl child of the poll pipeline instead of a shell function | `bin/fm-procevent-lavish.sh` (`POLL_RESPONSE_FILTER`, `cmd_poll`) | `bin/fm-procevent-lavish.sh` | conflicted | 01ad11c8 |
| The regression pins each waiting board's processes and that several boards answer and retire side by side | `tests/fm-procevent-board-listener.test.sh`, `bin/fm-test-run.sh` (procevent suite map), `docs/verification/process-event-sources.md` (per-board listener processes) | `bin/fm-test-run.sh`, `docs/verification/process-event-sources.md` | carried | 01ad11c8 |
| The decimal-interval guard regression observes the half interval through the guard's `sleep` fallback, forced by a mkfifo that refuses only the guard's wait FIFO | `tests/fm-procevent.test.sh` (zero-prefixed interval case) | `tests/fm-procevent.test.sh` | carried | 01ad11c8 |

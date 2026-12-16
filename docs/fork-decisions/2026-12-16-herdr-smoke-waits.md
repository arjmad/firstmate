2026-12-16: the real-Herdr smoke test waits for what it expects instead of a fixed half second.
Why: right after the test restarts its Herdr server, a busy CI runner had drawn only the shell prompt when the test captured the pane, so `Behavior tests (Herdr)` failed four times in two days on changes that touch no Herdr code, and each failure blocked a merge.
The test now types only after the restarted shell shows a prompt, then captures until the expected text appears, for at most ten seconds.
A line that never runs still fails with the same message.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| Wait for the prompt, the echoed line and the new directory in the real-Herdr smoke test | `tests/fm-backend-herdr-smoke.test.sh` (`wait_capture`) | `tests/fm-backend-herdr-smoke.test.sh` | carried | 35a1b8e6 |

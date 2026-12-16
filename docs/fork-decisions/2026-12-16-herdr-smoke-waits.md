2026-12-16: the real-Herdr smoke test proves that a restarted pane runs commands before it tests a send, and waits for output instead of a fixed half second.
Why: right after the test restarts its Herdr server, Herdr 0.7.4 can show a prompt and still drop a line typed at once; the line was lost, not late, in 9 of 20 runs on Linux, so `Behavior tests (Herdr)` failed four times in two days on changes that touch no Herdr code, and each failure blocked a merge.
The test now repeats a harmless probe until its output comes back, then sends each line under test once and waits up to ten seconds for its output.
A line under test that never runs still fails with the same message.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| Probe the restarted shell, then wait for each line's output and the new directory in the real-Herdr smoke test | `tests/fm-backend-herdr-smoke.test.sh` (`wait_capture`) | `tests/fm-backend-herdr-smoke.test.sh` | carried | 35a1b8e6 |

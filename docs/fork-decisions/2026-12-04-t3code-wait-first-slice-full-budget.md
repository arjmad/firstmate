The T3 helper's `waitRun` gives its first `t3_thread_wait` slice the whole requested budget.
Upstream sizes that slice from a second clock read after setting the deadline, so a clock tick between the two reads cut a 500 ms wait to 499 ms and flaked the fractional-poll event-wait test on a slow runner.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The first T3 wait slice takes the whole budget, never one cut by a clock tick | `bin/fm-t3-mcp.mjs` (`waitRun`) | `bin/fm-t3-mcp.mjs` | carried | 5091e530 |
| Run the fractional-poll event-wait test under a clock that ticks 1 ms per read | `tests/fm-backend-t3code.test.sh` (`test_fractional_poll_event_wait`) | `tests/fm-backend-t3code.test.sh` | carried | 5091e530 |

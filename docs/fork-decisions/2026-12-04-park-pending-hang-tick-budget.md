| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The pending-hang case runs its hung tick at `FM_PARK_TICK_SECS=4`, so the parked half-tick, which ends on a whole second, leaves at least 1 s to reach the first lane | `tests/fm-park.test.sh` (`test_hung_pending_check_ends_within_the_tick`) | `tests/fm-park.test.sh` | carried | ac3e1a56 |

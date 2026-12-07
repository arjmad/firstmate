| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The park tick visits lanes in byte order of their ids and splits them at its saved lane with a byte compare, so a tick resumes at the lane it saved whatever order the glob lists their record files in | `bin/fm-park.sh` (`visit_lanes`) | `bin/fm-park.sh` | carried | ac3e1a56 |
| The regression hangs one lane's agent check every tick and needs the lane beside it settled within two ticks | `tests/fm-park.test.sh` (`test_hung_lane_cannot_starve_the_lane_beside_it`) | `tests/fm-park.test.sh` | carried | ac3e1a56 |

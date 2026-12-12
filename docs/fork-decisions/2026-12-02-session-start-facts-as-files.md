| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The ready and held listings read their row facts and listed ids as awk input files, because Linux caps one environment string at 128 KiB and a larger backlog failed the exec and dropped both listings | `bin/fm-session-start.sh` (`print_ready_queued_bounded`, `print_held_counted`), `tests/fm-session-start.test.sh` (`test_backlog_listing_survives_facts_past_the_environment_limit`) | `bin/fm-session-start.sh`, `tests/fm-session-start.test.sh` | carried | 5091e530 |

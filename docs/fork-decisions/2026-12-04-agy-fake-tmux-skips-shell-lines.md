| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The agy fake tmux skips a pre-launch shell line, told apart by its standalone `;` as in `fm_test_fake_tmux_spawn`, and the launch test proves a chained line never reaches the launch log | `tests/fm-agy-harness.test.sh` (fake `tmux` `send-keys`, `test_agy_launch_carries_the_brief_with_model_effort_and_autonomy`) | `tests/fm-agy-harness.test.sh` | carried | 5091e530 |

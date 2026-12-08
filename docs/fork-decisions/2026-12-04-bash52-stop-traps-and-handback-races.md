The stop traps the table lists, whose handlers always exit, now end with `FM_TRAP_SUBST_CLOSE`, so bash 5.2 cannot drop a stop signal that lands inside one of their command substitutions; the [2026-12-07 stop-trap record](2026-12-07-stop-traps-survive-bash52.md) covers every other `bin/` stop trap and where the constant lives.
The host's USR1 trap returns, so it cannot carry that line, and the question keeper repeats its hand-over request until the host exits instead.
The hand-back owner replaces an arm that delivered a real wake before its watcher was seen healthy, up to three in a row, as it replaces any later closed arm, rather than reporting the hand-back unverified.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The bash 5.2 trap close line is one shared constant | `bin/fm-wake-lib.sh` (`FM_TRAP_SUBST_CLOSE`) | `bin/fm-wake-lib.sh` | superseded by #419 | ac3e1a56 |
| The bash 5.2 trap close line is one shared constant | `bin/fm-supervision-host.sh` (top-level `trap` lines) | `bin/fm-supervision-host.sh` | carried | ac3e1a56 |
| Stop traps whose handlers always exit end with the close line | `bin/fm-watch-arm.sh` (`handle_attached_signal` and `handle_arm_signal` traps) | `bin/fm-watch-arm.sh` | carried | ac3e1a56 |
| Stop traps whose handlers always exit end with the close line | `bin/fm-claude-stop-autoarm.sh` (`handle_autoarm_signal` traps) | `bin/fm-claude-stop-autoarm.sh` | carried | ac3e1a56 |
| Stop traps whose handlers always exit end with the close line | `bin/fm-watch.sh` (`watcher_stop_signals`) | `bin/fm-watch.sh` | carried | ac3e1a56 |
| A TERM sent inside an attached arm's command substitution must stop it | `tests/fm-watcher-lock.test.sh` (`test_attached_arm_term_inside_a_command_substitution_still_stops_it`) | `tests/fm-watcher-lock.test.sh` | carried | ac3e1a56 |
| The question keeper repeats its hand-over request until the host exits | `bin/fm-question-keeper.sh` (the hand-over after the question closes) | `bin/fm-question-keeper.sh` | carried | ac3e1a56 |
| The question keeper repeats its hand-over request until the host exits | `tests/fm-supervision-host.test.sh` (`test_keeper_repeats_a_hand_over_its_host_missed`) | `tests/fm-supervision-host.test.sh` | carried | ac3e1a56 |
| A hand-over signal that lands as an engine turn exits no longer records the turn as failed | `bin/fm-supervision-host.sh` (the engine-turn wait) | `bin/fm-supervision-host.sh` | carried | ac3e1a56 |
| The hand-back owner replaces an arm that closed before its first readiness poll | `bin/fm-supervision-handoff.sh` (the readiness wait) | `bin/fm-supervision-handoff.sh` | conflicted | ac3e1a56 |
| Stop traps whose handlers always exit end with the close line | `bin/fm-supervision-handoff.sh` (top-level `trap` lines) | `bin/fm-supervision-handoff.sh` | carried | ac3e1a56 |
| The hand-back owner replaces an arm that closed before its first readiness poll | `tests/fm-supervision-host-hook.test.sh` (`assert_acknowledged_handoff_at_the_turn`) | `tests/fm-supervision-host-hook.test.sh` | carried | ac3e1a56 |
| The at-turn main-only host case asserts its successor was left, not that it is still up | `tests/supervision-host-helpers.sh` (`successor_left`), `tests/fm-supervision-host.test.sh` (`test_attended_close_that_turns_main_only_before_its_turn_passes_to_main`) | `tests/fm-supervision-host.test.sh` | carried | ac3e1a56 |

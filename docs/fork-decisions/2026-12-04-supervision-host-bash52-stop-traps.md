The supervision host's HUP, TERM and INT traps end with a line that closes an open `$(`, so bash 5.2 cannot drop a stop signal.
Bash 5.2 runs a pending trap while it parses a command substitution and parses the trap's text as that substitution's body, so a plain `exit 143` failed to parse and the host stayed parked after a TERM on the ubuntu-24.04 CI runner.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| Stop traps close the open `$(` bash 5.2 parses them inside | `bin/fm-supervision-host.sh` (top-level `trap` lines) | `bin/fm-supervision-host.sh` | carried | 01ad11c8 |
| A TERM sent inside a host command substitution must stop the host | `tests/fm-supervision-host.test.sh` (`test_term_during_a_command_substitution_still_stops_the_host`) | `tests/fm-supervision-host.test.sh` | carried | 01ad11c8 |
| The at-turn main-only hook case uses the quiet fixture, so its successor has no decision line to close on before the live-watcher check | `tests/fm-supervision-host-hook.test.sh` (`test_claude_stop_hook_delivers_a_close_that_turns_main_only_at_its_turn`) | `tests/fm-supervision-host-hook.test.sh` | carried | 01ad11c8 |

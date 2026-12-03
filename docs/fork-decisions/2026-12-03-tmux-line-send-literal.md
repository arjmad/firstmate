| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The tmux line send types its text with `-l` through `fm_tmux_keys_args` and presses Enter in the same tmux call, so a text that is a tmux key name is typed, not pressed | `bin/backends/tmux.sh` (`fm_backend_tmux_send_text_line`) | `bin/backends/tmux.sh` | carried | f6e4915f |
| The spawn fakes read the new line-send argv | `tests/fixtures.sh` (`fm_test_fake_tmux_spawn`), `tests/fm-tangle-guard.test.sh`, `tests/fm-spawn-pool-base-freshen.test.sh` | `tests/fixtures.sh`, `tests/fm-tangle-guard.test.sh`, `tests/fm-spawn-pool-base-freshen.test.sh` | carried | f6e4915f |
| The verification record measures key names in a line send | `docs/verification/runtime-backends.md` (Key name in a tmux line send) | `docs/verification/runtime-backends.md` | carried | f6e4915f |
| The home-layout index lists the helm refresh's state files | `.agents/skills/operational-home-layout/SKILL.md` | `.agents/skills/operational-home-layout/SKILL.md` | carried | f6e4915f |

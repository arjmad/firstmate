| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| Every literal tmux send escapes a final `;`, which tmux otherwise reads as a command separator and drops | `bin/fm-tmux-lib.sh` (`fm_tmux_keys_arg`, `fm_tmux_type_text`), `bin/backends/tmux.sh` (`fm_backend_tmux_send_literal`, `fm_backend_tmux_send_text_line`), `bin/fm-live-lab.sh` (`say_text`) | `bin/fm-tmux-lib.sh`, `bin/backends/tmux.sh`, `bin/fm-live-lab.sh` | carried | f6e4915f |
| The regressions type text with `;` at its end, inside, or alone through each send | `tests/fm-tmux-type-text.test.sh`, `tests/fm-live-lab.test.sh` | `tests/fm-live-lab.test.sh` | carried | f6e4915f |
| The docs describe the escape | `docs/tmux-backend.md`, `docs/verification/runtime-backends.md` (Trailing `;` in a tmux literal send) | `docs/tmux-backend.md`, `docs/verification/runtime-backends.md` | carried | f6e4915f |

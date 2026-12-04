2026-12-03: firstmate shipped the noticed row noticed-tmux-extended-keys-glues-steer-lines, run from the main firstmate's standing request to run ready rows.
Decision: a tmux submit into a Claude pane sends text with a line break as one bracketed paste, and its payload proof then requires each line to fill whole composer rows, so lines that arrive glued are refused.
Why: under `extended-keys on`, Claude asks tmux for extended keys and tmux then drops every newline `send-keys -l` types, so a multi-line steer went out with its lines glued and was reported delivered.
The measurements are in `docs/verification/runtime-backends.md` "Claude multi-line send on tmux".
If this goes, a multi-line steer to a Claude pane on a tmux server with `extended-keys on` is again glued silently; Herdr is unaffected either way, because it calls the proof without `kept`.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| A Claude pane's multi-line text is pasted, not typed, and the tmux proof reads the composer one row per line | `bin/fm-tmux-lib.sh` (`fm_tmux_type_text`, `fm_tmux_composer_rows`, `fm_tmux_submit_core`, `fm_tmux_submit_enter_core`), `tests/fm-tmux-type-text.test.sh` | `bin/fm-tmux-lib.sh` | carried | 01ad11c8 |
| The payload proof's `kept` newline mode and the row-per-line read | `bin/fm-composer-lib.sh` (`fm_composer_extract_selected_content` `rowbreaks=1`, `fm_composer_payload_shown`, `_fm_composer_payload_rows_shown`, `_fm_composer_letters_var`, `fm_composer_await_payload`, `fm_composer_claude_after_enter`), `tests/fm-composer-lib.test.sh` (`test_payload_proof_with_kept_newlines_refuses_glued_lines`) | `bin/fm-composer-lib.sh`, `tests/fm-composer-lib.test.sh` | conflicted | 01ad11c8 |
| The live guard types through the paste and runs Claude with extended keys off and on | `tests/fm-composer-matrix-live-e2e.test.sh` (`with_extended_keys`, the `claude-extkeys` leg, `check_claude_payload_shapes`) | `tests/fm-composer-matrix-live-e2e.test.sh` | carried | 01ad11c8 |
| The docs describe the paste | `docs/tmux-backend.md`, `docs/verification/runtime-backends.md` (Claude multi-line send on tmux), `.agents/skills/afk/SKILL.md` (Submit model) | `docs/tmux-backend.md`, `docs/verification/runtime-backends.md`, `.agents/skills/afk/SKILL.md` | carried | 01ad11c8 |

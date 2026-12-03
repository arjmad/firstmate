#!/usr/bin/env bash
# tests/fm-tmux-type-text.test.sh - real tmux regression for fm_tmux_type_text
# (bin/fm-tmux-lib.sh), the send a tmux submit types its text with.
#
# Claude Code asks tmux for extended keys, and under `extended-keys on` tmux
# drops every newline a `send-keys -l` types, so a multi-line steer reached a
# Claude pane with its lines glued together. The pane here is a byte recorder
# that asks for extended keys and bracketed paste the way Claude does, so the
# bytes tmux delivers are read exactly, with no harness. The bundled live guard
# (tests/fm-composer-matrix-live-e2e.test.sh) proves the same send against the
# real Claude composer.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v tmux >/dev/null 2>&1 || { echo "skip: tmux not found"; exit 0; }
REAL_TMUX=$(command -v tmux)
SOCKET="fm-type-text-$$"
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-type-text.XXXXXX")

cleanup() {
  "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

# Every bare `tmux` the library runs goes to the private server.
mkdir -p "$TMP_ROOT/shim"
cat > "$TMP_ROOT/shim/tmux" <<SH
#!/usr/bin/env bash
exec "$REAL_TMUX" -f /dev/null -L "$SOCKET" "\$@"
SH
chmod +x "$TMP_ROOT/shim/tmux"
PATH="$TMP_ROOT/shim:$PATH"
export PATH

# shellcheck source=/dev/null
. "$ROOT/bin/fm-tmux-lib.sh"

# The recorder turns on bracketed paste and modifyOtherKeys 2, says it is
# ready, then keeps every byte up to the first `@` (no payload here has one).
cat > "$TMP_ROOT/recorder.sh" <<'SH'
#!/usr/bin/env bash
out=$1
stty raw -echo
printf '\033[?2004h\033[>4;2m'
: > "$out.ready"
IFS= read -r -d '@' -t 10 bytes
printf '%s' "$bytes" > "$out"
SH

tmux new-session -d -s lab -x 120 -y 20 || fail "real tmux: new-session failed"
TMUX_VERSION=$(tmux -V)

# record <ext> <name> <command...>: start a recorder window on a server with
# extended-keys <ext>, run the send, close it with `@`, and print the bytes.
record() {  # <on|off> <name> <send-command...>
  local ext=$1 name=$2 out i=0
  shift 2
  out="$TMP_ROOT/$name.$ext"
  tmux set -s extended-keys "$ext" || fail "$TMUX_VERSION: cannot set extended-keys $ext"
  tmux new-window -d -t lab: -n "$name" -- bash "$TMP_ROOT/recorder.sh" "$out"
  while [ ! -e "$out.ready" ]; do
    i=$((i + 1))
    [ "$i" -lt 100 ] || fail "$TMUX_VERSION: the recorder in $name never started"
    sleep 0.05
  done
  "$@" "lab:$name" || fail "$TMUX_VERSION: the send into $name failed"
  tmux send-keys -t "lab:$name" -l '@'
  i=0
  while [ ! -s "$out" ] && [ "$i" -lt 100 ]; do
    i=$((i + 1))
    sleep 0.05
  done
  tmux kill-window -t "lab:$name" 2>/dev/null || true
  cat "$out" 2>/dev/null
}

TEXT=$'line 01 some words\nline 02 run this;\nline 03 end'

claude_send() { fm_tmux_type_text "$1" "$TEXT" 1; }
plain_send() { fm_tmux_type_text "$1" "$TEXT"; }
raw_send() { tmux send-keys -t "$1" -l "$TEXT"; }

test_claude_multiline_send_keeps_every_newline() {
  local ext got
  for ext in on off; do
    got=$(record "$ext" "claude-$ext" claude_send)
    [ "$got" = $'\033[200~'"$TEXT"$'\033[201~' ] \
      || fail "$TMUX_VERSION extended-keys $ext: a Claude multi-line send must arrive as one bracketed paste of the exact text, got $(printf '%q' "$got")"
  done
  pass "fm_tmux_type_text: a Claude multi-line send keeps every newline under extended-keys on and off"
}

# The divergence the fix rests on: the same text through `send-keys -l` loses
# its newlines when the pane asked for extended keys. A tmux that keeps them
# is reported, not passed over, so the case above cannot go quietly vacuous.
test_raw_literal_send_loses_newlines_under_extended_keys() {
  local got
  got=$(record on raw-on raw_send)
  case "$got" in
    *$'\n'*)
      printf '# %s keeps newlines through send-keys -l with extended keys; the divergence is not shown here\n' "$TMUX_VERSION"
      ;;
    *)
      [ "$got" = "${TEXT//$'\n'/}" ] || fail "$TMUX_VERSION: send-keys -l under extended keys sent $(printf '%q' "$got")"
      pass "send-keys -l under extended keys drops every newline ($TMUX_VERSION), which is why Claude text is pasted"
      ;;
  esac
}

# Any other pane keeps the literal send, and with extended keys off its bytes
# are the text itself.
test_other_panes_keep_the_literal_send() {
  local got
  got=$(record off plain-off plain_send)
  [ "$got" = "$TEXT" ] \
    || fail "$TMUX_VERSION: a non-Claude send must stay send-keys -l, got $(printf '%q' "$got")"
  pass "fm_tmux_type_text: a non-Claude pane keeps the literal send"
}

# The paste goes through a buffer the send owns: none is left behind after a
# good send or a failed one, and a failed one replays tmux's error.
test_paste_leaves_no_buffer_and_reports_a_failure() {
  local err rc
  record off buffers claude_send >/dev/null
  [ -z "$(tmux list-buffers 2>/dev/null)" ] || fail "a good paste left a buffer: $(tmux list-buffers)"
  err=$(fm_tmux_type_text lab:no-such-window "$TEXT" 1 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a paste into a missing pane must fail"
  [ -n "$err" ] || fail "a failed paste must replay tmux's error"
  [ -z "$(tmux list-buffers 2>/dev/null)" ] || fail "a failed paste left a buffer: $(tmux list-buffers)"
  pass "fm_tmux_type_text: a paste leaves no buffer behind, and a failed one reports tmux's error"
}

test_claude_multiline_send_keeps_every_newline
test_raw_literal_send_loses_newlines_under_extended_keys
test_other_panes_keep_the_literal_send
test_paste_leaves_no_buffer_and_reports_a_failure

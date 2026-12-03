#!/usr/bin/env bash
# tests/fm-tmux-type-text.test.sh - real tmux regression for every send that
# types literal text through tmux: fm_tmux_type_text (bin/fm-tmux-lib.sh), the
# send a tmux submit types its text with, and the tmux adapter's
# fm_backend_tmux_send_literal and fm_backend_tmux_send_text_line
# (bin/backends/tmux.sh), which type fm-spawn's launch command and shell lines.
# tests/fm-live-lab.test.sh covers the last such send, fm-live-lab.sh say.
#
# Claude Code asks tmux for extended keys, and under `extended-keys on` tmux
# drops every newline a `send-keys -l` types, so a multi-line steer reached a
# Claude pane with its lines glued together. tmux also reads an argument that
# ends in `;` as a command separator, so `do x;` arrived as `do x`. The pane
# here is a byte recorder that asks for extended keys and bracketed paste the
# way Claude does, so the bytes tmux delivers are read exactly, with no harness.
# The bundled live guard (tests/fm-composer-matrix-live-e2e.test.sh) proves the
# same send against the real Claude composer.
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
. "$ROOT/bin/fm-backend.sh"
fm_backend_source tmux || fail "fm_backend_source tmux failed"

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

# Text that ends in `;`, holds one elsewhere, or is only `;` must arrive
# exactly, through every send that types literal text; the last case holds no
# `;` and pins that other text is typed as before.
# shellcheck disable=SC1003 # the backslashes are literal case text
SEMI_CASES=('do x;' 'a; b' ';' 'a;;' 'a\;' 'tail \' 'no semicolon here')
# Text that starts with `-` reads as send-keys flags: a markdown bullet fails
# with "invalid flag", `--` or a flag tmux knows types nothing, and an unknown
# flag fails. Each must arrive exactly, a trailing `;` included.
DASH_CASES=('- run this' '-' '--' '-l' '-t x' '--foo' '- run this;' '-;' '-- a;')
# A whole text that is a tmux key name presses that key unless the send is
# literal, so `Enter` would submit an empty line instead of typing the word.
KEY_CASES=('Enter' 'Escape' 'C-c' 'Up' 'Space' 'BSpace' 'F1' 'M-x' '^C')
# The fixed lines fm-spawn sends with send_text_line, in their real shapes.
SPAWN_CASES=("cd -- '/tmp/fm wt/firstmate'" 'treehouse get'
  "treehouse --root '/tmp/fm-root' get" 'export GOTMPDIR=/tmp/fm-x/gotmp'
  'export COMPACT_ADVISER_DISABLE=1' "export LAVISH_AXI_HOST='127.0.0.1'"
  'export FM_TASK_ID=task-1203' 'export TRACEPARENT=00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01')
SEMI=
CASE_N=0

type_plain() { fm_tmux_type_text "$1" "$SEMI"; }
type_claude() { fm_tmux_type_text "$1" "$SEMI" 1; }
send_literal() { fm_backend_tmux_send_literal "$1" "$SEMI"; }
send_text_line() { fm_backend_tmux_send_text_line "$1" "$SEMI"; }
raw_semi_send() { tmux send-keys -t "$1" -l "$SEMI"; }

# typed_exactly <case>...: every literal send must type each case exactly.
typed_exactly() {
  local send got
  for send in type_plain type_claude send_literal send_text_line; do
    for SEMI in "$@"; do
      CASE_N=$((CASE_N + 1))
      # The trailing x keeps the Enter byte that $(...) would strip.
      got=$(record off "case-$CASE_N" "$send"; printf x)
      got=${got%x}
      # send_text_line also presses Enter, which reaches the pane as CR or LF.
      [ "$send" != send_text_line ] || case "$got" in
        "$SEMI"$'\r' | "$SEMI"$'\n') got=${got%?} ;;
        *) fail "$TMUX_VERSION: send_text_line must type $(printf '%q' "$SEMI") and Enter, got $(printf '%q' "$got")" ;;
      esac
      [ "$got" = "$SEMI" ] \
        || fail "$TMUX_VERSION: $send must type $(printf '%q' "$SEMI") exactly, got $(printf '%q' "$got")"
    done
  done
}

test_semicolon_text_arrives_exactly() {
  local got
  typed_exactly "${SEMI_CASES[@]}"
  SEMI=$'first line\nrun this;'
  got=$(record on semi-paste type_claude)
  [ "$got" = $'\033[200~'"$SEMI"$'\033[201~' ] \
    || fail "$TMUX_VERSION: a Claude multi-line send ending in ; must paste the exact text, got $(printf '%q' "$got")"
  pass "every tmux literal send types text with ; at its end, inside, or alone exactly"
}

# The divergence the semicolon fix rests on: a raw `send-keys -l` loses a
# trailing `;`. A tmux that keeps it is reported, not passed over.
test_raw_literal_send_loses_a_trailing_semicolon() {
  local got
  SEMI='do x;'
  got=$(record off raw-semi raw_semi_send)
  if [ "$got" = "$SEMI" ]; then
    printf '# %s keeps a trailing ; through send-keys -l; the divergence is not shown here\n' "$TMUX_VERSION"
  else
    [ "$got" = 'do x' ] || fail "$TMUX_VERSION: send-keys -l of 'do x;' sent $(printf '%q' "$got")"
    pass "send-keys -l drops a trailing ; ($TMUX_VERSION), which is why the sends escape it"
  fi
}

test_dash_text_arrives_exactly() {
  local got
  typed_exactly "${DASH_CASES[@]}"
  SEMI=$'- first bullet\n- second bullet'
  got=$(record on dash-paste type_claude)
  [ "$got" = $'\033[200~'"$SEMI"$'\033[201~' ] \
    || fail "$TMUX_VERSION: a Claude multi-line send opening with - must paste the exact text, got $(printf '%q' "$got")"
  pass "every tmux literal send types text that starts with - exactly"
}

# The divergence the dash fix rests on: a raw `send-keys -l` reads text that
# starts with `-` as its own flags, so a bullet fails and `--` types nothing.
# A tmux that types them is reported, not passed over.
test_raw_literal_send_reads_a_leading_dash_as_flags() {
  local got err
  err=$(tmux send-keys -t lab: -l '- run this' 2>&1) && err=
  SEMI='--'
  got=$(record off raw-dash raw_semi_send)
  if [ -z "$err" ] && [ "$got" = '--' ]; then
    printf '# %s types a leading - through send-keys -l; the divergence is not shown here\n' "$TMUX_VERSION"
  else
    case "$err" in
      *'invalid flag'*) ;;
      *) fail "$TMUX_VERSION: send-keys -l '- run this' gave $(printf '%q' "$err")" ;;
    esac
    [ -z "$got" ] || fail "$TMUX_VERSION: send-keys -l '--' sent $(printf '%q' "$got")"
    pass "send-keys -l reads a leading - as flags ($TMUX_VERSION), which is why the sends end their options first"
  fi
}

test_key_name_text_arrives_exactly() {
  typed_exactly "${KEY_CASES[@]}"
  pass "every tmux literal send types text that is a tmux key name exactly"
}

# The divergence the key-name fix rests on: a send-keys without -l presses a
# key-name argument as that key. A tmux that types the word is reported, not
# passed over.
raw_key_send() { tmux send-keys -t "$1" "$SEMI"; }

test_raw_key_send_presses_a_key_name() {
  local got
  SEMI='Enter'
  got=$(record off raw-key raw_key_send; printf x)
  got=${got%x}
  if [ "$got" = 'Enter' ]; then
    printf '# %s types the word Enter through send-keys without -l; the divergence is not shown here\n' "$TMUX_VERSION"
  else
    case "$got" in
      $'\r' | $'\n') ;;
      *) fail "$TMUX_VERSION: send-keys 'Enter' sent $(printf '%q' "$got")" ;;
    esac
    pass "send-keys without -l presses a key-name text as that key ($TMUX_VERSION), which is why the line send is literal"
  fi
}

test_spawn_lines_arrive_exactly() {
  typed_exactly "${SPAWN_CASES[@]}"
  pass "every tmux literal send types fm-spawn's shell lines exactly"
}

test_claude_multiline_send_keeps_every_newline
test_raw_literal_send_loses_newlines_under_extended_keys
test_spawn_lines_arrive_exactly
test_raw_key_send_presses_a_key_name
test_key_name_text_arrives_exactly
test_semicolon_text_arrives_exactly
test_raw_literal_send_loses_a_trailing_semicolon
test_dash_text_arrives_exactly
test_raw_literal_send_reads_a_leading_dash_as_flags
test_other_panes_keep_the_literal_send
test_paste_leaves_no_buffer_and_reports_a_failure

#!/usr/bin/env bash
# tests/fm-composer-matrix-live-e2e.test.sh - the live composer-matrix guard
# (live-harness-optin family; task fm-composer-thin-adapter-refactor-r1).
#
# The shared composer classifier's shape catalogue (bin/fm-composer-lib.sh) is
# built entirely from vendor-rendered signals, so per
# .agents/skills/firstmate-coding-guidelines it must be proven against the
# REAL harnesses: a stub can only confirm the assumption already written into
# the stub. This guard launches every INSTALLED verified harness idle in an
# isolated tmux server and requires the real fm_tmux_composer_state to reach
# `empty`, failing loudly with the harness name and version. It also proves:
#   - the strict blank-row posture live: a plain shell pane with a blank
#     cursor row must classify unknown and defer injection;
#   - the zellij false-positive regression live (when zellij is installed): a
#     pane whose content changes for reasons unrelated to submission must NOT
#     report a delivered send, and a real claude-in-zellij `dump-screen
#     --ansi` capture must classify empty through the zellij thin adapter;
#   - the CURSORLESS read of the same real idle pane, which is the read every
#     non-tmux backend performs and the one a vendor's own footer rows can
#     break: a harness that renders a statusLine or mode hint below its
#     composer must never make an idle composer read `pending`, because that
#     verdict is what skips a steer's doorbell fleet-wide.
#
# Run explicitly with FM_COMPOSER_MATRIX_LIVE=1. No prompt is ever submitted
# to any harness, so no model tokens are spent. An absent harness is reported
# explicitly and skipped; a run that verified nothing fails rather than
# passing vacuously. Refresh docs/verification/runtime-backends.md ("Composer
# classification matrix") from this guard's output after any harness upgrade.
#
# Folder trust: harnesses are launched with the repo root as cwd, which the
# operator's machine has normally already trusted; a trust dialog is a real
# unreadable-composer state and correctly fails that harness's check.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fm_live_gate opt-in FM_COMPOSER_MATRIX_LIVE tmux

SOCKET="fm-cmx-live-$$"
SESSION="cmxlive"
ZELLIJ_SESSION="fm-cmx-live-zj-$$"
CHECKED=0
FAILED=0

fail() { printf 'not ok - %s\n' "$1" >&2; cleanup; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }
note() { printf '# %s\n' "$1"; }

cleanup() {
  tmux -L "$SOCKET" kill-server 2>/dev/null || true
  [ -z "${ZJ_BG:-}" ] || kill "$ZJ_BG" 2>/dev/null || true
  if command -v zellij >/dev/null 2>&1; then
    zellij delete-session --force "$ZELLIJ_SESSION" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

# The library under test, driven against the private socket through a PATH
# shim so its bare `tmux` calls stay isolated from any live fleet.
SHIM_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-cmx-live.XXXXXX")
REAL_TMUX=$(command -v tmux)
cat > "$SHIM_DIR/tmux" <<SH
#!/usr/bin/env bash
exec "$REAL_TMUX" -L "$SOCKET" "\$@"
SH
chmod +x "$SHIM_DIR/tmux"
PATH="$SHIM_DIR:$PATH"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-tmux-lib.sh"

tmux -L "$SOCKET" new-session -d -s "$SESSION" -x 220 -y 50 -c "$ROOT"

harness_version() {  # <binary>
  "$1" --version 2>/dev/null | head -1 || printf 'version-unknown'
}

check_harness_idle_empty() {  # <name> <launch-cmd...>
  local name=$1 win="hx-$1" verdict='' i=0 budget=${FM_COMPOSER_MATRIX_LIVE_POLLS:-45} version dismissed=0 startup_screen
  shift
  version=$(harness_version "$1")
  tmux -L "$SOCKET" new-window -d -t "$SESSION:" -n "$win" -c "$ROOT" -- "$@" \
    || fail "$name ($version): could not launch in the isolated tmux server"
  while [ "$i" -lt "$budget" ]; do
    verdict=$(fm_tmux_composer_state "$SESSION:$win")
    [ "$verdict" = empty ] && break
    i=$((i + 1))
    # A fresh harness may park on a vendor update-available modal (observed
    # live: codex 0.146.0 and opencode 1.14.46), which the strict classifier
    # correctly refuses to call a composer. Dismiss it once, mid-budget, with
    # a single Escape - the one key that submits nothing anywhere and is how
    # the audit declined the same prompts. Never Enter: on codex's dialog
    # Enter would RUN the upgrade.
    if [ "$dismissed" -eq 0 ] && [ "$i" -ge $((budget / 3)) ]; then
      # Trust prompts also accept Escape, but there it exits the harness and
      # erases the actionable failure surface. Preserve those prompts; only
      # dismiss a non-trust startup modal.
      startup_screen=$(tmux -L "$SOCKET" capture-pane -p -t "$SESSION:$win" 2>/dev/null || true)
      if ! printf '%s\n' "$startup_screen" | grep -qi 'trust'; then
        tmux -L "$SOCKET" send-keys -t "$SESSION:$win" Escape 2>/dev/null || true
      fi
      dismissed=1
    fi
    sleep 1
  done
  if [ "$verdict" != empty ]; then
    printf '# %s pane tail at failure:\n' "$name" >&2
    tmux -L "$SOCKET" capture-pane -p -t "$SESSION:$win" 2>/dev/null \
      | grep '[^[:space:]]' | tail -8 | sed 's/^/#   /' >&2
    FAILED=1
    printf 'not ok - %s (%s): idle composer never classified empty (last verdict: %s)\n' \
      "$name" "$version" "${verdict:-unreadable}" >&2
  else
    CHECKED=$((CHECKED + 1))
    pass "$name ($version): real idle composer classifies empty"
    check_harness_idle_cursorless "$name" "$version" "$SESSION:$win"
    if [ "$name" = claude-extkeys ]; then
      case "$(tmux -L "$SOCKET" display-message -p -t "$SESSION:$win" '#{pane_key_mode}' 2>/dev/null)" in
        Ext*) ;;
        *)
          FAILED=1
          printf 'not ok - claude (%s) on %s: the pane never asked for extended keys, so this leg proves nothing\n' \
            "$version" "$(tmux -V)" >&2
          ;;
      esac
    fi
    if [ "$name" = claude ] || [ "$name" = claude-extkeys ]; then
      check_claude_leftover_refused "$version" "$SESSION:$win"
      check_claude_payload_shapes "$version" "$SESSION:$win"
    fi
  fi
  tmux -L "$SOCKET" kill-window -t "$SESSION:$win" 2>/dev/null || true
}

# The Claude payload proof on tmux, with no prompt submitted: the pane is
# identified as Claude, a leftover draft is read back through the proof's
# composer read, the submit core refuses to type onto it (a leftover once went
# out joined to the steer), and the shared clear empties it.
check_claude_leftover_refused() {  # <version> <target>
  local version=$1 target=$2 draft='half typed draft' content='' verdict i=0
  fm_tmux_pane_is_claude "$target" || {
    FAILED=1
    printf 'not ok - claude (%s): the pane was not identified as Claude, so the payload proof is off\n' "$version" >&2
    return 0
  }
  tmux send-keys -t "$target" -l "$draft"
  while [ "$i" -lt 20 ]; do
    content=$(fm_tmux_composer_content "$target") && [ "${content//[[:space:]]/}" = "${draft//[[:space:]]/}" ] && break
    i=$((i + 1))
    sleep 0.25
  done
  if [ "${content//[[:space:]]/}" != "${draft//[[:space:]]/}" ]; then
    FAILED=1
    printf "not ok - claude (%s): the composer read did not return the typed draft, got '%s'\n" "$version" "$content" >&2
    return 0
  fi
  verdict=$(fm_tmux_submit_core "$target" 'Reply with exactly PONG' 3 0.4 0.3)
  content=$(fm_tmux_composer_content "$target") || content=
  if [ "$verdict" != send-failed ] || [ "${content//[[:space:]]/}" != "${draft//[[:space:]]/}" ]; then
    FAILED=1
    printf "not ok - claude (%s): a leftover draft must be refused untouched, got verdict '%s' and composer '%s'\n" \
      "$version" "$verdict" "$content" >&2
    return 0
  fi
  if ! fm_composer_clear fm_tmux_send_key fm_tmux_composer_content "$target" "$draft"; then
    FAILED=1
    printf 'not ok - claude (%s): the shared clear did not empty the leftover draft\n' "$version" >&2
    return 0
  fi
  pass "claude ($version): the tmux submit refuses a leftover draft untouched and the shared clear empties it"
}

# The wrap and paste shapes the payload proof is narrowed to, typed for real
# through the submit's own send and never submitted: a vendor change to either
# would refuse every steer of that shape, so it must fail here first. Under
# extended keys it also types three lines the old way, with `send-keys -l`,
# and requires the proof to refuse the glued lines that leaves.
check_claude_payload_shapes() {  # <version> <target>
  local version=$1 target=$2 name text content key_mode
  key_mode=$(tmux display-message -p -t "$target" '#{pane_key_mode}' 2>/dev/null) || key_mode=
  for name in soft-wrap hard-wrap long-line few-lines many-lines semicolon bullet; do
    case "$name" in
      soft-wrap) text=$(printf '%0.sword ' $(seq 1 60))end ;;
      hard-wrap) text="read $(printf '%0.sa' $(seq 1 300)) end" ;;
      long-line) text=$(printf '%0.sm' $(seq 1 801)) ;;
      few-lines) text=$'line 01 some words\nline 02 run this;\nline 03 end' ;;
      many-lines) text=$(printf 'steer line %02d with enough words to be a real instruction\n' $(seq 1 42)) ;;
      semicolon) text='run this;' ;;  # tmux reads a trailing ; as a separator
      bullet) text='- run this;' ;;  # tmux reads a leading - as a send-keys flag
    esac
    fm_tmux_type_text "$target" "$text" 1
    if ! fm_composer_await_payload fm_tmux_composer_rows "$target" "$text" kept; then
      content=$(fm_tmux_composer_content "$target") || content='(unreadable)'
      FAILED=1
      printf "not ok - claude (%s): a typed %s payload was not proven, composer '%s'\n" "$version" "$name" "$content" >&2
      return 0
    fi
    content=$(fm_tmux_composer_content "$target") || content='(unreadable)'
    case "$name" in
      long-line) [[ $content == '[Pasted text #'*']' ]] ;;
      many-lines) [[ $content == '[Pasted text #'*' +41 lines]' ]] ;;
      few-lines) [ "$(fm_tmux_composer_rows "$target")" = "$text" ] ;;
      semicolon | bullet) [ "$content" = "$text" ] ;;
      hard-wrap) [[ $content == *'a a'* ]] ;;
      *) [[ $content == *' end' ]] ;;
    esac || {
      FAILED=1
      printf "not ok - claude (%s): a typed %s payload did not render its shape, composer '%s'\n" "$version" "$name" "$content" >&2
      return 0
    }
    # A composer that lost its first space, a placeholder for a short text, or
    # the lines read as one row.
    case "$name" in
      *-wrap) ! fm_composer_payload_shown "$text" "${content/ /}" ;;
      few-lines) ! fm_composer_payload_shown "$text" "$content" kept ;;  # the rows on one row
      semicolon) ! fm_composer_payload_shown "$text" "${content%;}" ;;  # the ; lost
      bullet) ! fm_composer_payload_shown "$text" "${content#- }" ;;  # the bullet lost
      *) ! fm_composer_payload_shown 'git checkout topic' "$content" ;;
    esac || {
      FAILED=1
      printf "not ok - claude (%s): a %s composer proved another payload, '%s'\n" "$version" "$name" "$content" >&2
      return 0
    }
    if ! fm_composer_clear fm_tmux_send_key fm_tmux_composer_content "$target" "$text"; then
      FAILED=1
      printf 'not ok - claude (%s): the shared clear did not empty a %s payload\n' "$version" "$name" >&2
      return 0
    fi
  done
  case "$key_mode" in
    Ext*)
      text=$'line 01 some words\nline 02 more words\nline 03 end'
      tmux send-keys -t "$target" -l "$text"
      sleep 1
      content=$(fm_tmux_composer_rows "$target") || content='(unreadable)'
      if [ "$content" != "$text" ] \
        && { [ "$content" != "${text//$'\n'/}" ] || fm_composer_payload_shown "$text" "$content" kept; }; then
        FAILED=1
        printf "not ok - claude (%s, %s): send-keys -l must glue the lines and the proof must refuse them, composer '%s'\n" \
          "$version" "$key_mode" "$content" >&2
        return 0
      fi
      fm_composer_clear fm_tmux_send_key fm_tmux_composer_content "$target" "$text" || {
        FAILED=1
        printf 'not ok - claude (%s): the shared clear did not empty the typed lines\n' "$version" >&2
        return 0
      }
      if [ "$content" = "$text" ]; then
        note "claude ($version, $key_mode): $(tmux -V) kept the newlines send-keys -l typed; the glued read is not shown here"
      else
        pass "claude ($version, $key_mode): send-keys -l glues typed lines and the proof refuses them"
      fi
      ;;
  esac
  pass "claude ($version, key mode ${key_mode:-unknown}): soft-wrapped, hard-wrapped, multi-line and pasted payloads are proven, and prove no other"
}

# The same proven-idle pane read the way every cursorless backend reads it
# (herdr, zellij, cmux, orca): no #{cursor_y} to anchor the shape, so the
# bottom-most shape on the screen wins. A vendor footer drawn BELOW the
# composer - a statusLine, a permission-mode hint - lives exactly where that
# rule looks, and a footer row opening with an agent prompt glyph used to be
# selected as a composer holding typed text, skipping every doorbell to that
# worker (live regression, claude 2.x on herdr 0.8.0, 2026-09-20).
# `pending` is the one verdict that blocks a steer, so that is what this
# refuses; `unknown` stays legitimate for a shape only identity can prove,
# unless CMX_REQUIRE_CURSORLESS_EMPTY=1 names a shape that must prove itself.
check_harness_idle_cursorless() {  # <name> <version> <target>
  local name=$1 version=$2 target=$3 pane caps verdict identity
  pane=$(fm_tmux_composer_capture "$target") || {
    FAILED=1
    printf 'not ok - %s (%s): cursorless re-read could not capture the proven-idle pane\n' \
      "$name" "$version" >&2
    return 0
  }
  caps=$(printf 'styled=1\ncursor=0\nidentity=1\nrows=0')
  verdict=$(fm_composer_classify_screen "$caps" "$pane")
  if [ "$verdict" = need-identity ]; then
    if ! identity=$(fm_tmux_composer_identity "$target") || [ -z "$identity" ]; then
      identity='probe-absent'
    fi
    verdict=$(fm_composer_classify_screen "$caps" "$pane" '' "$identity")
    [ "$verdict" != need-identity ] || verdict=unknown
  fi
  if [ "$verdict" = pending ]; then
    printf '# %s cursorless pane tail:\n' "$name" >&2
    tmux -L "$SOCKET" capture-pane -p -t "$target" 2>/dev/null \
      | grep '[^[:space:]]' | tail -8 | sed 's/^/#   /' >&2
    FAILED=1
    printf 'not ok - %s (%s): a proven-idle composer read cursorless as pending; every steer to this harness would skip its doorbell\n' \
      "$name" "$version" >&2
  elif [ "${CMX_REQUIRE_CURSORLESS_EMPTY:-0}" = 1 ] && [ "$verdict" != empty ]; then
    printf '# %s cursorless pane tail:\n' "$name" >&2
    tmux -L "$SOCKET" capture-pane -p -t "$target" 2>/dev/null \
      | grep '[^[:space:]]' | tail -8 | sed 's/^/#   /' >&2
    FAILED=1
    printf 'not ok - %s (%s): a proven-idle composer read cursorless as %s, expected empty; away-mode delivery to this pane would defer forever\n' \
      "$name" "$version" "${verdict:-unreadable}" >&2
  else
    CHECKED=$((CHECKED + 1))
    pass "$name ($version): the same idle pane read cursorless is not pending (verdict: $verdict)"
  fi
}

# with_extended_keys: run <command> with the private server's extended-keys
# set to <on|off>, then put the previous value back. Claude asks tmux for
# extended keys only when the server has them on, and a typed newline is then
# dropped, so each Claude leg names its mode rather than inheriting the host's
# tmux config.
with_extended_keys() {  # <on|off> <command...>
  local mode=$1 before
  shift
  before=$(tmux -L "$SOCKET" show -sv extended-keys 2>/dev/null) || before=off
  tmux -L "$SOCKET" set -s extended-keys "$mode"
  tmux -L "$SOCKET" set -s extended-keys-format csi-u 2>/dev/null || true
  "$@"
  tmux -L "$SOCKET" set -s extended-keys "$before"
}

# --- 1. Every installed verified harness must reach a proven-empty composer --
for h in claude codex opencode pi grok kimi muse; do
  if [ "$h" = claude ] && command -v claude >/dev/null 2>&1; then
    with_extended_keys off check_harness_idle_empty claude claude
  elif command -v "$h" >/dev/null 2>&1; then
    check_harness_idle_empty "$h" "$h"
  else
    note "harness absent, not verified here: $h"
  fi
done
# A named claude session (`claude -n <name>`) right-aligns that name in the
# rule above its composer; the cursorless read must still prove it empty, or
# away-mode delivery to a named primary on a cursorless backend defers forever.
if command -v claude >/dev/null 2>&1; then
  CMX_REQUIRE_CURSORLESS_EMPTY=1 check_harness_idle_empty claude-named claude -n fm-cmx-named
else
  note "harness absent, not verified here: claude-named"
fi
# The Claude checks again with extended keys on, which the pane must report,
# so the leg cannot pass without them.
if command -v claude >/dev/null 2>&1; then
  with_extended_keys on check_harness_idle_empty claude-extkeys claude
else
  note "harness absent, not verified here: claude-extkeys"
fi

# --- 2. The strict blank-row posture, live ----------------------------------
# A plain shell pane parked on a blank line between two rules (the audit's
# sleep-pane counterexample): the permissive rule read this empty; strict must
# defer.
tmux -L "$SOCKET" new-window -d -t "$SESSION:" -n strictblank -c "$ROOT" \
  -- bash -c 'printf "────────────────────────\n\n"; printf "\033[A"; exec sleep 300'
sleep 1
verdict=$(fm_tmux_composer_state "$SESSION:strictblank")
if [ "$verdict" = unknown ]; then
  if fm_pane_input_pending "$SESSION:strictblank"; then
    CHECKED=$((CHECKED + 1))
    pass "strict posture live: a blank shell row classifies unknown and injection defers"
  else
    FAILED=1
    printf 'not ok - strict posture live: pane_input_pending did not defer on an unknown verdict\n' >&2
  fi
else
  FAILED=1
  printf 'not ok - strict posture live: blank shell row classified %s, expected unknown\n' "${verdict:-unreadable}" >&2
fi
tmux -L "$SOCKET" kill-window -t "$SESSION:strictblank" 2>/dev/null || true

# --- 3. zellij: real classifier + the false-positive regression -------------
if command -v zellij >/dev/null 2>&1; then
  zj_version=$(zellij --version 2>/dev/null | head -1)
  [ -n "$zj_version" ] || zj_version='version-unknown'
  export FM_ROOT_OVERRIDE="$ROOT"
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-backend.sh"
  fm_backend_source zellij 2>/dev/null \
    || fail "zellij ($zj_version): adapter source failed"

  zellij delete-session --force "$ZELLIJ_SESSION" >/dev/null 2>&1 || true
  zellij --session "$ZELLIJ_SESSION" options --default-shell bash >/dev/null 2>&1 &
  ZJ_BG=$!
  i=0
  while [ "$i" -lt 10 ] && ! fm_backend_zellij_session_exists "$ZELLIJ_SESSION"; do
    i=$((i + 1))
    sleep 0.5
  done
  fm_backend_zellij_session_exists "$ZELLIJ_SESSION" \
    || fail "zellij ($zj_version): probe session setup failed"
  panes=$(fm_backend_zellij_cli "$ZELLIJ_SESSION" action list-panes --json 2>/dev/null) \
    || fail "zellij ($zj_version): pane discovery command failed"
  pane_id=$(printf '%s' "$panes" | jq -r '.[]? | select(.is_plugin == false) | .id' 2>/dev/null | head -1)
  case "$pane_id" in
    ''|*[!0-9]*) fail "zellij ($zj_version): pane discovery returned no terminal pane" ;;
  esac
  target="$ZELLIJ_SESSION:$pane_id"

  fm_backend_zellij_send_literal "$target" 'while sleep 1; do date; done' \
    || fail "zellij ($zj_version): clock probe setup write failed"
  fm_backend_zellij_send_key "$target" Enter \
    || fail "zellij ($zj_version): clock probe setup submit failed"
  sleep 2
  probe='# audit-probe-never-submitted'
  fm_backend_zellij_send_literal "$target" "$probe" \
    || fail "zellij ($zj_version): false-positive probe write failed"
  sleep 0.5
  probe_capture=$(fm_backend_zellij_capture "$target" 40 2>/dev/null) \
    || fail "zellij ($zj_version): false-positive probe capture failed"
  case "$probe_capture" in
    *"$probe"*) ;;
    *) fail "zellij ($zj_version): false-positive probe text was not visible after typing" ;;
  esac
  verdict=$(fm_composer_submit_retry_core fm_backend_zellij_send_key fm_backend_zellij_composer_state \
    "$target" 2 0.5 2>/dev/null)
  case "$verdict" in
    pending|unknown)
      CHECKED=$((CHECKED + 1))
      pass "zellij ($zj_version): unrelated pane change never confirms delivery (verdict: $verdict)"
      ;;
    send-failed)
      FAILED=1
      printf 'not ok - zellij (%s): false-positive probe text was not typed (send-failed)\n' "$zj_version" >&2
      ;;
    *)
      FAILED=1
      printf 'not ok - zellij (%s): false-positive probe returned unexpected verdict %s (expected pending or unknown)\n' \
        "$zj_version" "${verdict:-none}" >&2
      ;;
  esac
  kill "$ZJ_BG" 2>/dev/null || true
  ZJ_BG=
  zellij delete-session --force "$ZELLIJ_SESSION" >/dev/null 2>&1 || true
else
  note "harness absent, not verified here: zellij (false-positive regression not exercised)"
fi

# --- refuse a vacuous pass ---------------------------------------------------
[ "$FAILED" -eq 0 ] || fail "live composer-matrix guard observed failures above"
[ "$CHECKED" -gt 0 ] || fail "live composer-matrix guard verified nothing (no harness installed?); refusing a vacuous pass"
pass "live composer-matrix guard verified $CHECKED live surface(s)"

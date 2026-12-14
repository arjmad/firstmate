#!/usr/bin/env bash
# fm-helm-refresh.sh - clear a Claude primary to a fresh context after a
# reset-safe /stow, instead of letting it compact: after a /stow the captain
# typed, on his word, or once a day after the stow guard's daily full pass.
#
# Usage:
#   fm-helm-refresh.sh request      the helm runs this, as its last step, only
#                                   when the receipt of a /stow the captain
#                                   typed says the session is reset-safe and
#                                   he then picked "Start fresh now" (the stow
#                                   skill owns that question)
#   fm-helm-refresh.sh daily        the helm runs this, as its last step, only
#                                   when the receipt of the stow guard's daily
#                                   /stow says the session is reset-safe; it
#                                   asks the captain nothing
#   fm-helm-refresh.sh drain        the fresh session runs this on its doorbell:
#                                   bin/fm-wake-drain.sh, then the record that
#                                   proves this session drained
#   fm-helm-refresh.sh status       print the pending request and the newest log lines
#   fm-helm-refresh.sh run <token>  the detached owner `request` or `daily` starts; not for hand use
#
# Why /clear and not a relaunch: Claude Code's /clear starts a new session in
# the same process, so the lock pid, the parked supervision host and its
# watcher, the Remote Control bridge session and the session name all stay as
# they are, while the context drops back to the fresh-start set (the system
# prompt, memory files and the SessionStart re-emit; no compaction summary and
# no re-injected skill bodies). bin/fm-lock.sh already re-keys a /clear under
# the same pid, and bin/fm-session-start.sh re-emits the digest for it.
# docs/verification/supervision.md "Helm refresh by /clear" holds the evidence.
#
# request refuses, exits 1 and changes nothing unless all of these hold:
#   - config/stow-guard holds restart=1 (docs/configuration.md "Stow guard");
#   - this process belongs to the session that holds state/.lock;
#   - state/.stow-guard.json holds an offer for exactly that session id (the
#     id in state/.lock-session), made within FM_HELM_REFRESH_OFFER_TTL seconds
#     (default 7200) by bin/fm-stow-guard.sh's prompt hook when the captain
#     typed /stow (not /stow quick), so a quick save, a /stow the stow guard
#     asked for, or one an agent or the fleet started, never restarts the helm;
#   - this process runs in a tmux or Herdr pane bin/fm-primary-pane-lib.sh
#     can prove;
#   - state/.afk and state/.afk-contract are absent;
#   - state/.helm-refresh.log records no typed /clear within FM_HELM_REFRESH_COOLDOWN
#     seconds (default 3600), so a fresh context that is already over the
#     guard's line is never cleared again and again;
#   - no other request is pending with a live owner.
# It then writes state/.helm-refresh-pending and starts `run` detached, in its
# own process group, so the owner outlives the tool call that started it and is
# never one of Claude's background tasks.
#
# daily is the same request with the daily checks in place of the typed offer.
# It refuses, exits 1 and changes nothing unless all of these hold:
#   - config/stow-guard holds daily=1 (restart=1 is not needed and not enough);
#   - the lock, session id, pane, quiet-mode and cooldown checks above;
#   - state/.stow-guard.json holds a daily record for exactly that session id,
#     made within FM_HELM_REFRESH_OFFER_TTL seconds by bin/fm-stow-guard.sh's
#     daily age ask, so only the stow guard's daily pass starts it;
#   - state/.question-open is absent, so no captain question is open;
#   - state/.helm-refresh-last-captain, which the stow guard's prompt hook
#     writes with daily=1, shows no captain prompt to this session at or after
#     the daily ask (it may be unanswered) or within FM_HELM_REFRESH_DAILY_QUIET
#     seconds (default 1800);
#   - state/.helm-refresh.log records no daily /clear within
#     FM_HELM_REFRESH_DAILY_COOLDOWN seconds (default 72000), so it runs at
#     most once a day.
# The stow skill runs daily only after a receipt that says reset-safe, which
# it never says while the pass left an exception; that receipt is the one
# check here that rests on the helm's own word.
#
# run waits, up to FM_HELM_REFRESH_WAIT seconds (default 1800), for the turn to
# end: two proofs in a row, FM_HELM_REFRESH_POLL seconds apart (default 3),
# that the pane is idle with an empty composer (fm_primary_pane_idle_proven),
# with state/.question-open absent at each. It gives up, with no change, when
# the request is replaced or removed, the lock moves to another pid or process,
# the session id in state/.lock-session changes, quiet mode starts, restart=1
# leaves config/stow-guard, the captain submits a prompt after the request,
# a fleet turn since the request ended with a message for the captain, the
# pane leaves idle after a first proof for anything but a fleet wake (a
# draft, a question, or a turn with no fleet prompt record), or the wait runs
# out. A fleet wake after a proof is routine: when
# state/.helm-refresh-last-prompt, which bin/fm-stow-guard.sh's prompt hook
# writes while the request is pending, names a fleet prompt for this session
# since that proof, run logs `retry`, drops its proofs and waits for that turn
# to end too, inside the same deadline. The same script's Stop hook then marks
# how that turn ended: fleet-quiet for a no-op reply, and fleet-said for any
# other final message, which may be an ask the captain sees only in chat, so
# run gives up on it. It never types /clear while a fleet turn since the
# request has no such mark (still running, or its Stop record never came): it
# drops its proofs and waits inside the same deadline. Then it types /clear through the backend's submit primitive, logs
# `typed`, waits up to FM_HELM_REFRESH_CLEAR_WAIT seconds (default 60) for
# state/.lock-session to name a new session under the same lock pid, and then,
# once the pane proves idle twice again (up to FM_HELM_REFRESH_KICK_WAIT, default 120),
# rings one record-backed watcher doorbell so the fresh session reads its
# digest and runs `drain`. It then waits up to FM_HELM_REFRESH_DRAIN_WAIT
# seconds (default 900) for state/.helm-refresh-drained to name the new
# session, written only by a `drain` run inside the session that holds the
# lock whose wake drain was not skipped on a busy queue lock. A
# daily run never types /clear while the durable wake queue holds a row for
# the main actor (fm_wake_actor_pending_count): it drops its idle proofs and
# waits inside the same deadline, since the watcher delivers that wake as a
# fleet turn, and it holds the wake queue lock (state/.wake-queue.lock, at
# most 10 seconds to take) from its last count through the /clear submit, so
# no wake is appended ahead of the clear. A daily run also gives up when the
# stow guard stamps a captain prompt to the session after the daily ask. A
# /clear submit that reads send-failed pressed no Enter, so it gives up as
# before /clear when the pane still proves idle with an empty composer, and
# otherwise counts as a failure after /clear. Every outcome is one line in
# state/.helm-refresh.log. Any stop before /clear leaves the session exactly
# as it was, so Claude's own compaction stays the fallback.
#
# Because /clear runs inside the same process, the helm never exits: a stale
# login or a fresh session that never drains leaves the same process in its
# pane, never no helm. Every failure after /clear is typed (no re-key, an
# unconfirmed doorbell, no drain record in time, the lock moving, or a signal
# stopping the owner) sends the
# captain one alert through config/stow-guard's notify_command=<command> line,
# which takes the message as its last argument (the same contract as
# docs/configuration.md "Account drain"); with no such line the log says so.
# A give-up before /clear sends nothing.
#
# Exit status: request and daily 0 requested (or already pending), 1 refused,
# 2 usage; drain the wake drain's own; status 0; run 0 cleared and drained,
# 1 gave up or failed.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
PENDING="$STATE/.helm-refresh-pending"
OWNER="$STATE/.helm-refresh-owner"
LOG="$STATE/.helm-refresh.log"
GUARD_STATE="$STATE/.stow-guard.json"

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"
}

posint() {  # <value> <default>
  case "${1:-}" in
    ''|0*|*[!0-9]*) printf '%s' "$2" ;;
    *) printf '%s' "$1" ;;
  esac
}

OFFER_TTL=$(posint "${FM_HELM_REFRESH_OFFER_TTL:-}" 7200)
WAIT=$(posint "${FM_HELM_REFRESH_WAIT:-}" 1800)
POLL=$(posint "${FM_HELM_REFRESH_POLL:-}" 3)
CLEAR_WAIT=$(posint "${FM_HELM_REFRESH_CLEAR_WAIT:-}" 60)
KICK_WAIT=$(posint "${FM_HELM_REFRESH_KICK_WAIT:-}" 120)
COOLDOWN=$(posint "${FM_HELM_REFRESH_COOLDOWN:-}" 3600)
DAILY_COOLDOWN=$(posint "${FM_HELM_REFRESH_DAILY_COOLDOWN:-}" 72000)
DAILY_QUIET=$(posint "${FM_HELM_REFRESH_DAILY_QUIET:-}" 1800)
DRAIN_WAIT=$(posint "${FM_HELM_REFRESH_DRAIN_WAIT:-}" 900)
DRAINED="$STATE/.helm-refresh-drained"
LAST_CAPTAIN="$STATE/.helm-refresh-last-captain"

log() {  # <event> <detail>
  local tmp
  mkdir -p "$STATE" 2>/dev/null || return 0
  printf '%s\t%s\t%s\n' "$(date +%s)" "$1" "$2" >> "$LOG" 2>/dev/null || return 0
  if [ "$(wc -l < "$LOG")" -gt 200 ]; then
    tmp=$(mktemp "$LOG.XXXXXX") || return 0
    tail -100 "$LOG" > "$tmp" && mv -f "$tmp" "$LOG"
  fi
}

refuse() {  # <reason>
  echo "fm-helm-refresh: not requested: $1. The session keeps its context, and compaction stays the fallback." >&2
  exit 1
}

opted_in() {  # [typed|daily]
  case "${1:-typed}" in
    daily) grep -Eq '^daily=1[[:space:]]*$' "$CONFIG/stow-guard" 2>/dev/null ;;
    *) grep -Eq '^restart=1[[:space:]]*$' "$CONFIG/stow-guard" 2>/dev/null ;;
  esac
}

# opt_line <mode>: the config line that mode needs.
opt_line() {
  case "$1" in daily) echo daily=1 ;; *) echo restart=1 ;; esac
}

# Queued wake rows the main actor has not acknowledged; an unreadable queue
# counts as one.
wakes_waiting() {
  [ "$(fm_wake_actor_pending_count main)" != 0 ]
}

# Quiet mode starts with state/.afk-contract before state/.afk is written.
quiet_mode_on() {
  [ -e "$STATE/.afk" ] || [ -e "$STATE/.afk-contract" ]
}

pending_field() {  # <field>
  jq -r --arg f "$1" '.[$f] // empty' "$PENDING" 2>/dev/null
}

owner_alive() {
  local pid identity
  [ -f "$OWNER" ] || return 1
  IFS=$'\t' read -r pid identity < "$OWNER" || return 1
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  fm_pid_alive "$pid" && [ "$(fm_pid_identity "$pid" 2>/dev/null)" = "$identity" ]
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  request|daily|drain|status) [ "$#" -eq 1 ] || { usage >&2; exit 2; } ;;
  run) [ "$#" -eq 2 ] || { usage >&2; exit 2; } ;;
  *) usage >&2; exit 2 ;;
esac

command -v jq >/dev/null 2>&1 || { echo "fm-helm-refresh: jq is required" >&2; exit 1; }
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-primary-pane-lib.sh
. "$SCRIPT_DIR/fm-primary-pane-lib.sh"

if [ "$1" = status ]; then
  if [ -f "$PENDING" ]; then
    printf 'pending: %s\n' "$(jq -c . "$PENDING" 2>/dev/null || echo unreadable)"
    if owner_alive; then echo "owner: running"; else echo "owner: not running"; fi
  else
    echo "pending: none"
  fi
  if [ -f "$LOG" ]; then
    echo "log:"
    tail -5 "$LOG"
  fi
  exit 0
fi

if [ "$1" = drain ]; then
  rc=0
  # FM_HELM_REFRESH_WAKE_DRAIN is a test seam that stands in for the wake drain.
  out=$("${FM_HELM_REFRESH_WAKE_DRAIN:-$SCRIPT_DIR/fm-wake-drain.sh}") || rc=$?
  printf '%s\n' "$out"
  # A drain the lock holder ran proves the fresh session is working, even one
  # whose exit reports a later section's error (its output says so); one
  # skipped on a busy queue lock did not drain.
  if ! grep -q '^WAKE DRAIN SKIPPED' <<<"$out" \
    && fm_session_lock_owned_by_self "$STATE"; then
    sid=$(cat "$STATE/.lock-session" 2>/dev/null) || sid=
    if [ -n "$sid" ] && tmp=$(mktemp "$DRAINED.XXXXXX" 2>/dev/null); then
      if ! printf '%s\t%s\n' "$(date +%s)" "$sid" > "$tmp" || ! mv -f "$tmp" "$DRAINED"; then
        rm -f "$tmp"
      fi
    fi
  fi
  exit "$rc"
fi

if [ "$1" = request ] || [ "$1" = daily ]; then
  mode=typed
  [ "$1" = request ] || mode=daily
  opted_in "$mode" || refuse "config/stow-guard does not hold $(opt_line "$mode")"
  fm_session_lock_owned_by_self "$STATE" \
    || refuse "this process is not in the session that holds the firstmate session lock"
  lock_pid=$(head -n 1 "$STATE/.lock" 2>/dev/null)
  lock_identity=$(fm_pid_identity "$lock_pid" 2>/dev/null) || lock_identity=
  [ -n "$lock_identity" ] || refuse "the session lock's process identity cannot be read"
  sid=$(cat "$STATE/.lock-session" 2>/dev/null) || sid=
  [ -n "$sid" ] || refuse "no trusted Claude session id is recorded beside the lock"
  if [ "$mode" = typed ]; then
    offer_sid=$(jq -r '.offer.sid // empty' "$GUARD_STATE" 2>/dev/null) || offer_sid=
    offer_at=$(jq -r '.offer.at // empty' "$GUARD_STATE" 2>/dev/null) || offer_at=
    [ -n "$offer_sid" ] && [ "$offer_sid" = "$sid" ] \
      || refuse "no /stow the captain typed made a restart offer to this session"
    case "$offer_at" in ''|*[!0-9]*) refuse "the typed /stow's restart offer has no readable time" ;; esac
    [ $(( $(date +%s) - offer_at )) -le "$OFFER_TTL" ] \
      || refuse "the typed /stow's restart offer is older than ${OFFER_TTL}s"
  else
    offer_sid=$(jq -r '.daily.sid // empty' "$GUARD_STATE" 2>/dev/null) || offer_sid=
    offer_at=$(jq -r '.daily.at // empty' "$GUARD_STATE" 2>/dev/null) || offer_at=
    [ -n "$offer_sid" ] && [ "$offer_sid" = "$sid" ] \
      || refuse "the stow guard made no daily /stow ask to this session"
    case "$offer_at" in ''|*[!0-9]*) refuse "the daily /stow ask has no readable time" ;; esac
    [ $(( $(date +%s) - offer_at )) -le "$OFFER_TTL" ] \
      || refuse "the daily /stow ask is older than ${OFFER_TTL}s"
  fi
  # The default Herdr session puts no HERDR_SESSION in its panes, and the
  # Heimdall helm runs there.
  fm_primary_pane_transport --default-session \
    || refuse "this session runs in no tmux or Herdr pane a restart can prove"
  ! quiet_mode_on || refuse "quiet mode is on"
  # Every /clear logs `typed` before its re-key wait, so a clear whose re-key
  # came late still counts.
  last_cleared=$(awk -F '\t' '$2 == "typed" || $2 == "cleared" { t = $1 } END { print t }' "$LOG" 2>/dev/null)
  case "$last_cleared" in ''|*[!0-9]*) last_cleared=0 ;; esac
  [ $(( $(date +%s) - last_cleared )) -ge "$COOLDOWN" ] \
    || refuse "this home cleared a session less than ${COOLDOWN}s ago, so a fresh context is already near the stow line"
  if [ "$mode" = daily ]; then
    [ ! -e "$STATE/.question-open" ] || refuse "a captain question is open"
    captain_at=
    captain_sid=
    IFS=$'\t' read -r captain_at captain_sid 2>/dev/null < "$LAST_CAPTAIN" || captain_at=
    case "$captain_at" in ''|*[!0-9]*) captain_at= ;; esac
    if [ -n "$captain_at" ] && [ "$captain_sid" = "$sid" ]; then
      [ "$captain_at" -lt "$offer_at" ] \
        || refuse "the captain sent a prompt after the daily /stow began, so it may be unanswered"
      [ $(( $(date +%s) - captain_at )) -ge "$DAILY_QUIET" ] \
        || refuse "the captain sent a prompt less than ${DAILY_QUIET}s ago"
    fi
    last_daily=$(awk -F '\t' '$2 == "typed" && $3 ~ /(^| )mode=daily( |$)/ { t = $1 } END { print t }' "$LOG" 2>/dev/null)
    case "$last_daily" in ''|*[!0-9]*) last_daily=0 ;; esac
    [ $(( $(date +%s) - last_daily )) -ge "$DAILY_COOLDOWN" ] \
      || refuse "the daily refresh already cleared a session less than ${DAILY_COOLDOWN}s ago"
  fi
  if [ -f "$PENDING" ] && owner_alive; then
    echo "fm-helm-refresh: already requested; the session clears once this turn ends."
    exit 0
  fi
  token="$(date +%s)-$$"
  tmp=$(mktemp "$PENDING.XXXXXX") || refuse "state/.helm-refresh-pending cannot be written"
  if ! jq -n --arg token "$token" --arg sid "$sid" --arg lock_pid "$lock_pid" \
    --arg lock_identity "$lock_identity" --arg transport "$FM_PRIMARY_PANE_TRANSPORT" \
    --arg target "$FM_PRIMARY_PANE_TARGET" --argjson at "$(date +%s)" --arg mode "$mode" \
    --arg offer_at "$offer_at" \
    '{token:$token, sid:$sid, lock_pid:$lock_pid, lock_identity:$lock_identity,
      transport:$transport, target:$target, at:$at, mode:$mode, offer_at:$offer_at}' > "$tmp" \
    || ! mv -f "$tmp" "$PENDING"; then
    rm -f "$tmp"
    refuse "state/.helm-refresh-pending cannot be written"
  fi
  # Its own process group, stdio off the tool call, and no hangup: the owner
  # must outlive this command and must not be one of Claude's background tasks.
  set -m
  FM_HOME="$FM_HOME" nohup "$SCRIPT_DIR/fm-helm-refresh.sh" run "$token" \
    </dev/null >/dev/null 2>&1 &
  owner_pid=$!
  set +m
  log requested "token=$token sid=$sid mode=$mode transport=$FM_PRIMARY_PANE_TRANSPORT owner=$owner_pid"
  echo "fm-helm-refresh: requested; end the turn now. Once the pane is idle the session clears to a fresh context, and a doorbell starts its first turn."
  exit 0
fi

# --- run --------------------------------------------------------------------

TOKEN=$2

# Every end of this owner is one log line, and it removes only its own records.
QUEUE_LOCKED=0
finish() {  # <status> <event> <detail>
  [ "$QUEUE_LOCKED" = 0 ] || { fm_lock_release "$FM_WAKE_QUEUE_LOCK"; QUEUE_LOCKED=0; }
  log "$2" "token=$TOKEN $3"
  [ "$(pending_field token)" != "$TOKEN" ] \
    || rm -f "$PENDING" "$STATE/.helm-refresh-last-prompt" "$STATE/.helm-refresh-last-reply"
  [ "$(cut -f1 "$OWNER" 2>/dev/null)" != "$$" ] || rm -f "$OWNER"
  exit "$1"
}
trap 'finish 1 gave-up "stopped by a signal before it finished"'"$FM_TRAP_SUBST_CLOSE" TERM INT HUP

[ "$(pending_field token)" = "$TOKEN" ] || finish 1 gave-up "the request was replaced or removed before the owner started"
SID=$(pending_field sid)
LOCK_PID=$(pending_field lock_pid)
LOCK_IDENTITY=$(pending_field lock_identity)
TRANSPORT=$(pending_field transport)
TARGET=$(pending_field target)
MODE=$(pending_field mode)
[ "$MODE" = daily ] || MODE=typed
OFFER_AT=$(pending_field offer_at)
case "$OFFER_AT" in ''|*[!0-9]*) OFFER_AT=0 ;; esac
if [ -z "$SID" ] || [ -z "$LOCK_PID" ] || [ -z "$LOCK_IDENTITY" ] || [ -z "$TARGET" ]; then
  finish 1 gave-up "the pending request is incomplete"
fi
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-operational-input.sh
. "$SCRIPT_DIR/fm-operational-input.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
fm_backend_source tmux || finish 1 gave-up "the tmux adapter would not load"
case "$TRANSPORT" in
  tmux) ;;
  herdr) fm_backend_source herdr || finish 1 gave-up "the herdr adapter would not load" ;;
  *) finish 1 gave-up "unknown transport '$TRANSPORT'" ;;
esac

identity=$(fm_pid_identity "$$") || identity=
[ -n "$identity" ] || finish 1 gave-up "the owner's own process identity cannot be read"
tmp=$(mktemp "$OWNER.XXXXXX") || finish 1 gave-up "state/.helm-refresh-owner cannot be written"
if ! printf '%s\t%s\n' "$$" "$identity" > "$tmp" || ! mv -f "$tmp" "$OWNER"; then
  rm -f "$tmp"
  finish 1 gave-up "state/.helm-refresh-owner cannot be written"
fi

lock_held() {
  [ "$(head -n 1 "$STATE/.lock" 2>/dev/null)" = "$LOCK_PID" ] \
    && fm_pid_alive "$LOCK_PID" \
    && [ "$(fm_pid_identity "$LOCK_PID" 2>/dev/null)" = "$LOCK_IDENTITY" ]
}

# A reason to stop before /clear, or nothing when the request still stands.
stop_reason() {
  [ "$(pending_field token)" = "$TOKEN" ] || { echo "the request was replaced or removed"; return; }
  lock_held || { echo "the session lock moved to another process"; return; }
  [ "$(cat "$STATE/.lock-session" 2>/dev/null)" = "$SID" ] \
    || { echo "the session changed before the clear"; return; }
  ! quiet_mode_on || { echo "quiet mode turned on"; return; }
  opted_in "$MODE" || { echo "config/stow-guard no longer holds $(opt_line "$MODE")"; return; }
  case "$(prompt_record_since "$REQUESTED_AT")" in
    *' captain') echo "the captain sent a new prompt after the request"; return ;;
    *' fleet-said') echo "a fleet wake's turn ended with a message for the captain"; return ;;
  esac
  # A captain prompt the stow guard stamped after the daily ask, including one
  # that landed before this request was recorded, may be unanswered.
  if [ "$MODE" = daily ]; then
    local at='' who=''
    IFS=$'\t' read -r at who 2>/dev/null < "$LAST_CAPTAIN" || at=
    case "$at" in ''|*[!0-9]*) at= ;; esac
    if [ -n "$at" ] && [ "$who" = "$SID" ] && [ "$at" -ge "$OFFER_AT" ]; then
      echo "the captain sent a prompt after the daily /stow began"
      return
    fi
  fi
}

# alert <message>: send the captain one line through config/stow-guard's
# notify_command, and log what happened. Called once, on a failure after
# /clear was typed.
alert() {
  local value
  local -a words
  value=$(sed -n 's/^notify_command=//p' "$CONFIG/stow-guard" 2>/dev/null | tail -n 1)
  read -r -a words <<<"$value"
  if [ "${#words[@]}" -eq 0 ]; then
    log alert "token=$TOKEN no notify_command is configured, so no alert was sent"
    return 0
  fi
  # shellcheck disable=SC2088 # a literal ~/ prefix is what this expands
  case "${words[0]}" in '~/'*) words[0]="$HOME/${words[0]#\~/}" ;; esac
  if fm_run_timed 30 "${words[@]}" "$1" >/dev/null 2>&1; then
    log alerted "token=$TOKEN"
  else
    log alert "token=$TOKEN the notify_command failed, so no alert was sent"
  fi
}

# fail_after_clear <detail>: a failure once /clear was typed; one alert.
fail_after_clear() {
  alert "Firstmate helm refresh ($MODE) in $FM_HOME: $1. The helm process is still in its pane; look at it."
  finish 1 failed "$1"
}

pane_ready() {
  [ ! -e "$STATE/.question-open" ] || return 1
  # Tests swap the pane proof for a command; nothing in production sets it.
  if [ -n "${FM_HELM_REFRESH_PANE_PROBE:-}" ]; then
    "$FM_HELM_REFRESH_PANE_PROBE" "$TRANSPORT" "$TARGET" "$LOCK_PID"
    return
  fi
  fm_primary_pane_idle_proven "$TRANSPORT" "$TARGET" "$LOCK_PID"
}

# send_submit <text>: type and submit text into the pane; prints the verdict.
send_submit() {
  # Tests swap the send for a command; nothing in production sets it.
  if [ -n "${FM_HELM_REFRESH_SEND:-}" ]; then
    "$FM_HELM_REFRESH_SEND" "$TRANSPORT" "$TARGET" "$1"
    return
  fi
  fm_backend_send_text_submit "$TRANSPORT" "$TARGET" "$1" 2 0.2 0.2
}

# The prompt record bin/fm-stow-guard.sh writes for this session at or after
# <epoch>, as "<at> <kind>", or nothing. Its Stop hook rewrites a fleet
# record's kind to fleet-quiet or fleet-said once that turn ends.
prompt_record_since() {  # <epoch>
  local at kind sid
  IFS=$'\t' read -r at kind sid 2>/dev/null < "$STATE/.helm-refresh-last-prompt" || return 0
  case "$at" in ''|*[!0-9]*) return 0 ;; esac
  [ "$sid" = "$SID" ] && [ "$at" -ge "$1" ] || return 0
  printf '%s %s\n' "$at" "$kind"
}

# The same record when it names a turn no retry has waited through yet.
prompt_since() {  # <epoch>
  local record
  record=$(prompt_record_since "$1")
  [ -n "$record" ] && [ "${record%% *}" != "${RETRIED_AT:-}" ] || return 0
  printf '%s\n' "$record"
}

REQUESTED_AT=$(pending_field at)
case "$REQUESTED_AT" in ''|*[!0-9]*) REQUESTED_AT=$(date +%s) ;; esac
deadline=$((SECONDS + WAIT))
proofs=0
proof_at=0
# The pane read busy, or a fleet record appeared, after a proof. The stow's
# turn had ended, so a fleet wake (a doorbell, a from-firstmate message or a
# rewake) that started a turn since that proof is routine: drop the proofs
# and wait for that turn to end too. Anything else, such as a draft or a
# question, is new work the reset-safe receipt does not cover, and so is a
# fleet turn that ended with a message for the captain. Returns 0 on a retry;
# exits otherwise.
retry_or_give_up() {  # <give-up detail>
  local record
  record=$(prompt_since "$proof_at")
  case "$record" in
    *' fleet'|*' fleet-quiet')
      RETRIED_AT=${record%% *}
      log retry "token=$TOKEN sid=$SID a fleet wake started a turn after the idle proof; waiting for it to end"
      proofs=0
      return 0
      ;;
    *' fleet-said') finish 1 gave-up "a fleet wake's turn ended with a message for the captain; nothing was typed" ;;
    *' captain') finish 1 gave-up "the captain sent a new prompt after the request; nothing was typed" ;;
  esac
  finish 1 gave-up "$1; nothing was typed"
}
while :; do
  why=$(stop_reason)
  [ -z "$why" ] || finish 1 gave-up "$why; nothing was typed"
  [ "$SECONDS" -lt "$deadline" ] || finish 1 gave-up "the turn did not end within ${WAIT}s; nothing was typed"
  # Stamped before the probe, one second early: a prompt recorded while the
  # proof ran still counts as after it, and an extra retry costs one poll.
  probe_at=$(( $(date +%s) - 1 ))
  # A daily refresh never clears over a queued wake: the watcher delivers it
  # as a fleet turn, so drop the proofs and wait for that turn to end.
  if [ "$MODE" = daily ] && wakes_waiting; then
    proofs=0
    sleep "$POLL"
    continue
  fi
  if pane_ready; then
    # A fleet turn that started and ended between two polls leaves the pane
    # idle, so a fleet record since the proof also starts the proofs over.
    if [ "$proofs" -gt 0 ] && [ -n "$(prompt_since "$proof_at")" ]; then
      retry_or_give_up "the pane left idle after the stow's turn ended"
    fi
    proofs=$((proofs + 1))
    [ "$proofs" -gt 1 ] || proof_at=$probe_at
    if [ "$proofs" -ge 2 ]; then
      # A daily clear takes the wake queue lock first and holds it through
      # the /clear submit, so no wake can be appended ahead of the clear and
      # every check below sees the state at the moment of typing.
      if [ "$MODE" = daily ]; then
        fm_lock_acquire_wait_max "$FM_WAKE_QUEUE_LOCK" 10 \
          || finish 1 gave-up "the wake queue lock stayed busy; nothing was typed"
        QUEUE_LOCKED=1
      fi
      # One last check at the moment of typing, so a draft or question that
      # arrived after the second proof, or a deadline it crossed, still types
      # nothing, while a fleet wake there waits as above.
      why=$(stop_reason)
      [ -z "$why" ] || finish 1 gave-up "$why; nothing was typed"
      if pane_ready && [ -z "$(prompt_since "$proof_at")" ]; then
        [ "$SECONDS" -lt "$deadline" ] || finish 1 gave-up "the turn did not end within ${WAIT}s; nothing was typed"
        # One read of the record after the last probe, so a verdict written
        # during it counts even on a retried turn: a fleet turn the stow guard
        # has not judged yet waits like a queued wake.
        unjudged=0
        case "$(prompt_record_since "$REQUESTED_AT")" in
          *' fleet-said') finish 1 gave-up "a fleet wake's turn ended with a message for the captain; nothing was typed" ;;
          *' captain') finish 1 gave-up "the captain sent a new prompt after the request; nothing was typed" ;;
          *' fleet') unjudged=1 ;;
        esac
        if { [ "$MODE" != daily ] || ! wakes_waiting; } && [ "$unjudged" = 0 ]; then
          break
        fi
        [ "$QUEUE_LOCKED" = 0 ] || { fm_lock_release "$FM_WAKE_QUEUE_LOCK"; QUEUE_LOCKED=0; }
        proofs=0
        sleep "$POLL"
        continue
      fi
      [ "$QUEUE_LOCKED" = 0 ] || { fm_lock_release "$FM_WAKE_QUEUE_LOCK"; QUEUE_LOCKED=0; }
      retry_or_give_up "the pane stopped reading idle and empty just before /clear"
    fi
  elif [ "$proofs" -gt 0 ]; then
    retry_or_give_up "the pane left idle after the stow's turn ended"
  fi
  sleep "$POLL"
done
verdict=$(send_submit "/clear" 2>/dev/null) || verdict=unconfirmed
[ "$QUEUE_LOCKED" = 0 ] || { fm_lock_release "$FM_WAKE_QUEUE_LOCK"; QUEUE_LOCKED=0; }
# send-failed means the backend pressed no Enter. With the pane still idle and
# its composer empty nothing was submitted; otherwise /clear may sit in the
# composer, which is a failure after typing.
if [ "$verdict" = send-failed ]; then
  pane_ready && finish 1 gave-up "the /clear submit read send-failed and the composer is empty; nothing was submitted"
  fail_after_clear "the /clear submit read send-failed and the composer is not proven empty; /clear may still sit in the helm's composer"
fi
log typed "token=$TOKEN sid=$SID mode=$MODE submit=$verdict"
# From here a signal is a failure after /clear, too.
trap 'fail_after_clear "the refresh owner was stopped by a signal after /clear was typed"'"$FM_TRAP_SUBST_CLOSE" TERM INT HUP

# The re-key below is the proof that /clear ran, so an ambiguous submit
# verdict still waits for it rather than giving up on a session that cleared.
new_sid=
clear_deadline=$((SECONDS + CLEAR_WAIT))
while [ "$SECONDS" -lt "$clear_deadline" ]; do
  new_sid=$(cat "$STATE/.lock-session" 2>/dev/null) || new_sid=
  if [ -n "$new_sid" ] && [ "$new_sid" != "$SID" ] && lock_held; then
    break
  fi
  new_sid=
  sleep 1
done
[ -n "$new_sid" ] || fail_after_clear "/clear submit read '$verdict', and no new session took the lock within ${CLEAR_WAIT}s"
log cleared "token=$TOKEN sid=$SID new_sid=$new_sid lock_pid=$LOCK_PID submit=$verdict"
cleared_at=$(date +%s)

kick_deadline=$((SECONDS + KICK_WAIT))
kicked=deferred
message=  # fm_operational_record_write sets it to the doorbell text.
proofs=0
while [ "$SECONDS" -lt "$kick_deadline" ]; do
  lock_held || break
  [ "$(cat "$STATE/.lock-session" 2>/dev/null)" = "$new_sid" ] || break
  if pane_ready; then
    proofs=$((proofs + 1))
  else
    proofs=0
  fi
  # Two proofs apart, as before the clear: the lock re-keys at the start of
  # the SessionStart hook, before the digest is in the new context.
  if [ "$proofs" -ge 2 ]; then
    if fm_operational_record_write "$STATE" watcher \
      'check: helm-refresh - this session was cleared to a fresh context after a reset-safe /stow, in place of compaction. Read the startup digest, run bin/fm-helm-refresh.sh drain (it runs bin/fm-wake-drain.sh and records that this fresh session drained) and handle its queued work, then go on supervising. This is automatic supervision, not a captain return.' message; then
      kicked=$(send_submit "$message" 2>/dev/null) || kicked=unconfirmed
    fi
    break
  fi
  sleep "$POLL"
done
# The session cleared either way; a doorbell that did not read empty is
# reported as unconfirmed.
[ "$kicked" = empty ] || fail_after_clear "new_sid=$new_sid doorbell=$kicked; the session cleared, but its doorbell was not confirmed"
log doorbell "token=$TOKEN new_sid=$new_sid doorbell=$kicked"

# The fresh session proves it works by draining once under the same lock.
drain_deadline=$((SECONDS + DRAIN_WAIT))
drained_sid=
while [ "$SECONDS" -lt "$drain_deadline" ]; do
  lock_held || fail_after_clear "new_sid=$new_sid; the session lock moved to another process before the fresh session drained"
  IFS=$'\t' read -r drained_at drained_sid 2>/dev/null < "$DRAINED" || drained_at=
  case "${drained_at:-}" in ''|*[!0-9]*) drained_at= ;; esac
  if [ -n "$drained_at" ] && [ "$drained_sid" = "$new_sid" ] && [ "$drained_at" -ge "$cleared_at" ]; then
    finish 0 finished "new_sid=$new_sid doorbell=$kicked drained=$drained_at"
  fi
  sleep "$POLL"
done
fail_after_clear "new_sid=$new_sid; the fresh session did not drain within ${DRAIN_WAIT}s (a stale login is one cause)"

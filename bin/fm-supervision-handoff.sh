#!/usr/bin/env bash
# fm-supervision-handoff.sh <token|--sweep> <predecessor-arm-pid>
# Private Claude host hand-back owner, enabled by config/supervision-handoff-ack.
# --sweep, enabled by config/supervision-midturn-sweep, is the same arm
# replacement with no pending token and no delivery: the host starts it at a
# main-only pass-through so check sweeps keep running while main's turn lasts,
# their results stay in the durable wake queue, and the next host stops it and
# takes over its recorded arm exactly as below.
# The host queues check: supervision-handoff:<token> and starts this detached
# child before returning its close. Only main's sequence-bound wake-drain ack
# removes .supervision-handoff-pending. Until then this owner replaces each
# closed one-shot arm, including one that delivered a real wake before this
# owner saw its watcher healthy, and retries a record-backed watcher doorbell every 300s
# (FM_SUPERVISION_HANDOFF_RETRY_SECONDS). A retry never consumes queued work.
# .supervision-handoff-owner records this process's pid and identity. The next
# host stops it before taking over the arm recorded in .supervision-host-left.
# Ack and TERM both leave that verified arm for the next park, not a second arm.
#
# Automatic delivery is restricted to the inherited pane on Claude, proven
# for the pinned session-lock pid by bin/fm-primary-pane-lib.sh, which owns
# the transport and every fact of that proof. All other endpoints retain the
# queued wake and keep watching but need a normal turn or human message to resume main. No terminal
# text proves acknowledgement. Busy, unknown, or pending input is never
# overwritten. The existing backend submit primitive owns Enter retries.
# Removing the opt-in, losing the pinned session, or entering daemon-backed
# quiet mode stops retries and leaves the current arm for its next owner.
set -u

case "${1:-}" in
  -h|--help) printf 'Usage: fm-supervision-handoff.sh (see below)\n\n'; awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"; exit 0 ;;
esac
umask 077
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:?}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-operational-input.sh
. "$SCRIPT_DIR/fm-operational-input.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-primary-pane-lib.sh
. "$SCRIPT_DIR/fm-primary-pane-lib.sh"
# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$SCRIPT_DIR/fm-supervision-engine-lib.sh"
fm_backend_source tmux || exit 1
TRANSPORT=
TARGET=
if fm_primary_pane_transport; then
  TRANSPORT=$FM_PRIMARY_PANE_TRANSPORT
  TARGET=$FM_PRIMARY_PANE_TARGET
  [ "$TRANSPORT" != herdr ] || fm_backend_source herdr || exit 1
fi
TOKEN=${1:-}
PREDECESSOR=${2:-}
FLAG=supervision-handoff-ack
SWEEP=0
if [ "$TOKEN" = --sweep ]; then
  FLAG=supervision-midturn-sweep
  SWEEP=1
fi
case "$TOKEN" in ''|*[!A-Za-z0-9._-]*) exit 2 ;; esac
case "$PREDECESSOR" in ''|*[!0-9]*) exit 2 ;; esac
PENDING="$STATE/.supervision-handoff-pending"
OWNER="$STATE/.supervision-handoff-owner"
LEFT="$STATE/.supervision-host-left"
LOG="$STATE/.supervision-handoff.log"
GRACE=${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}
RETRY=${FM_SUPERVISION_HANDOFF_RETRY_SECONDS:-300}
case "$RETRY" in ''|0*|*[!0-9]*) RETRY=300 ;; esac
fm_session_lock_owned_by_self "$STATE" || exit 1
[ "$SWEEP" -eq 1 ] || [ "$(cat "$PENDING" 2>/dev/null)" = "$TOKEN" ] || exit 1
SESSION=$(cat "$STATE/.lock" 2>/dev/null) || exit 1
SESSION_ID=$(fm_pid_identity "$SESSION") || exit 1
[ -n "$SESSION_ID" ] || exit 1
ARM=
OUT=
ARM_RECORDED=0
READY_PRINTED=0
IDENTITY=$(fm_pid_identity "$$") || exit 1
tmp=$(mktemp "$OWNER.XXXXXX") || exit 1
printf '%s\t%s\n' "$$" "$IDENTITY" > "$tmp" && mv -f "$tmp" "$OWNER" || exit 1

# shellcheck disable=SC2329 # EXIT trap.
cleanup() {
  if [ -n "$ARM" ]; then
    if [ "$ARM_RECORDED" -eq 1 ]; then
      disown "$ARM" 2>/dev/null || true
    else
      kill -TERM "$ARM" 2>/dev/null || true
      wait "$ARM" 2>/dev/null || true
    fi
  fi
  [ -z "$OUT" ] || rm -f "$OUT"
  [ "$(cut -f1 "$OWNER" 2>/dev/null)" != "$$" ] || rm -f "$OWNER"
}
trap cleanup EXIT
# FM_TRAP_SUBST_CLOSE (bin/fm-trap-lib.sh) keeps bash 5.2 from losing a stop.
# shellcheck disable=SC2064 # Expanded at install on purpose: the text is fixed.
trap "exit 0$FM_TRAP_SUBST_CLOSE" TERM INT

session_owned() {
  [ "$(cat "$STATE/.lock" 2>/dev/null)" = "$SESSION" ] \
    && fm_pid_alive "$SESSION" \
    && [ "$(fm_pid_identity "$SESSION" 2>/dev/null)" = "$SESSION_ID" ]
}

retry_delivery() {
  local message verdict=deferred tmp
  # No fallback target: a guessed pane can belong to another home.
  if [ -n "$TRANSPORT" ] && session_owned \
    && fm_primary_pane_idle_proven "$TRANSPORT" "$TARGET" "$SESSION" \
    && session_owned && [ "$(cat "$PENDING" 2>/dev/null)" = "$TOKEN" ]; then
    if fm_operational_record_write "$STATE" watcher \
      'check: supervision-handoff - the host hand-back is still unacknowledged. Run bin/fm-wake-drain.sh, handle its queued work, and run its exact WAKE_ACK_REQUIRED command. This is automatic supervision, not a captain return.' message; then
      verdict=$(fm_backend_send_text_submit "$TRANSPORT" "$TARGET" "$message" 2 0.2 0.2 2>/dev/null) || verdict=unconfirmed
    fi
  fi
  printf '%s\tretry\t%s\t%s\n' "$(date +%s)" "$TOKEN" "$verdict" >> "$LOG"
  if [ "$(wc -l < "$LOG")" -gt 200 ]; then
    tmp=$(mktemp "$LOG.XXXXXX") || return 0
    tail -100 "$LOG" > "$tmp" && mv -f "$tmp" "$LOG"
  fi
}

keep_owning() {
  session_owned && [ -e "$CONFIG/$FLAG" ] && [ ! -e "$STATE/.afk" ] \
    && { [ "$SWEEP" -eq 0 ] || fm_supervision_host_enabled "$CONFIG" claude; }
}

NEXT_RETRY=$((SECONDS + RETRY))
# Arms in a row that delivered a wake before their watcher was seen healthy.
# A few are a real wake racing the readiness poll; an arm that does so every
# time would restart without end, so that run fails as any failed start does.
EARLY_CLOSES=0
while keep_owning; do
  OUT=$(mktemp "$STATE/.supervision-handoff-arm.XXXXXX") || exit 1
  # The arm must survive both this owner and the original hook's process group.
  set -m
  FM_WATCH_PREDECESSOR_ARM_PID="$PREDECESSOR" nohup "$SCRIPT_DIR/fm-watch-arm.sh" > "$OUT" 2>&1 </dev/null &
  ARM=$!
  ARM_RECORDED=0
  set +m
  deadline=$((SECONDS + ${FM_SUPERVISION_HOST_READY_TIMEOUT:-25}))
  closed_unseen=0
  while ! fm_watcher_healthy "$STATE" "$SCRIPT_DIR/fm-watch.sh" "$GRACE" "$FM_HOME" \
    || ! grep -Eq '^watcher: (started|attached) pid=[0-9]+' "$OUT"; do
    if ! fm_pid_alive "$ARM"; then
      # A watcher can close on a real wake before this poll sees it healthy,
      # even before the arm confirms it. A plain arm exits 0 only once it
      # delivered a wake, which it queued for main exactly as a later close
      # does, so it is replaced the same way; any other exit is a failure.
      rc=0
      wait "$ARM" 2>/dev/null || rc=$?
      if [ "$rc" -eq 0 ] && [ "$EARLY_CLOSES" -lt 3 ]; then
        closed_unseen=1
        break
      fi
      ARM=
      exit 1
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      kill -TERM "$ARM" 2>/dev/null || true
      wait "$ARM" 2>/dev/null || true
      exit 1
    fi
    sleep 0.2
  done
  if [ "$closed_unseen" -eq 1 ]; then
    EARLY_CLOSES=$((EARLY_CLOSES + 1))
    # A mid-turn sweep owner holds no hand-back token, as in the wait below.
    [ "$SWEEP" -eq 1 ] || [ "$(cat "$PENDING" 2>/dev/null)" = "$TOKEN" ] || exit 0
    PREDECESSOR=$ARM
    ARM=
    rm -f "$OUT"
    OUT=
    continue
  fi
  identity=$(fm_pid_identity "$ARM") || exit 1
  tmp=$(mktemp "$LEFT.XXXXXX") || exit 1
  printf '%s\t%s\n' "$ARM" "$identity" > "$tmp" && mv -f "$tmp" "$LEFT" || exit 1
  [ -f "$LEFT" ] && [ ! -L "$LEFT" ] \
    && [ "$(cat "$LEFT")" = "$ARM"$'\t'"$identity" ] || exit 1
  ARM_RECORDED=1
  EARLY_CLOSES=0
  if [ "$READY_PRINTED" -eq 0 ]; then
    grep -E -m1 '^watcher: (started|attached) pid=[0-9]+' "$OUT"
    READY_PRINTED=1
  fi
  while fm_pid_alive "$ARM"; do
    # Hand-back checks its token only here, so an acknowledgement that lands
    # between arms still leaves the verified replacement running.
    [ "$SWEEP" -eq 1 ] || [ "$(cat "$PENDING" 2>/dev/null)" = "$TOKEN" ] || exit 0
    keep_owning || exit 0
    if [ "$SWEEP" -eq 0 ] && [ "$SECONDS" -ge "$NEXT_RETRY" ]; then
      retry_delivery
      NEXT_RETRY=$((SECONDS + RETRY))
    fi
    sleep 1
  done
  wait "$ARM" 2>/dev/null || true
  PREDECESSOR=$ARM
  ARM=
  rm -f "$OUT"
  OUT=
done

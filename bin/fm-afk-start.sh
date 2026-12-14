#!/usr/bin/env bash
# Enter quiet mode and run the sub-supervisor daemon in a harness-tracked
# foreground process when one is not already alive.
#
# Usage: fm-afk-start.sh
#   Sets state/.afk (mode preserved on refresh, see fm_afk_flag_write) unless
#   FM_AFK_STATE_PREPARED=1, checks state/.supervise-daemon.lock, and:
#     - prints "afk: daemon already running pid=<pid>" then exits 0 when that
#       lock is held by a live daemon (a REFRESH: no stale-artifact clear);
#     - otherwise clears prior-session delivery caches and per-task markers
#       (fm_afk_clear_stale_artifacts) for a direct, non-prepared start, then
#       execs bin/fm-supervise-daemon.sh in the foreground. A prepared start was
#       already cleared transactionally by bin/fm-afk-launch.sh.
#
# This file is sourceable: its BASH_SOURCE guard keeps main from running, while
# exposing the daemon-lock helpers and fm_afk_clear_stale_artifacts. Sourcing it
# enables nounset and errexit; callers that need different shell options must
# restore them explicitly.
#
# This is the COMMON daemon entry for every backend. HOW it becomes a tracked
# background process differs by harness/backend and is owned elsewhere:
#   - Harnesses with a native in-pane tracked-background tool (e.g. claude, grok)
#     run this directly via that tool, so the daemon inherits the captain pane's
#     env and auto-discovers it.
#   - Harnesses with NO native background mechanism (e.g. pi) run this THROUGH
#     bin/fm-afk-launch.sh, which creates a non-visible tracked terminal per
#     backend (herdr tab/workspace, tmux detached session) and passes the
#     captain pane in as FM_SUPERVISOR_TARGET so injection targets it, not the
#     daemon's own new pane.
# Do not wrap this in `nohup ... &`: Codex/herdr can reap fire-and-forget shell
# children after the tool call returns, while a tracked background terminal stays
# attached and has a real lifecycle.
set -eu

fm_afk_start_usage() {
  sed -n '2,14p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in
    -h|--help) fm_afk_start_usage; exit 0 ;;
  esac
fi

FM_AFK_START_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$FM_AFK_START_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
FM_AFK_STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
FM_AFK_LOCK="$FM_AFK_STATE/.supervise-daemon.lock"
FM_AFK_DAEMON="$FM_AFK_START_DIR/fm-supervise-daemon.sh"

# shellcheck source=bin/fm-wake-lib.sh
. "$FM_AFK_START_DIR/fm-wake-lib.sh"

# The first event after a frozen submission has its own clock. Otherwise
# only the last append time is known. Never age the new batch from the
# published prefix, or from the time a later retry happens to run.
fm_afk_remainder_since() {  # <original buffer> <published digest>
  local buf=$1 digest=$2 tmp since=''
  if [ -s "$buf.next-since" ] && [ -f "$buf.frozen" ] && tail -n +3 "$buf.frozen" | cmp -s - "$digest"; then
    since=$(cat "$buf.next-since") || return 1
  fi
  [[ "$since" =~ ^[1-9][0-9]{0,14}$ ]] || since=$(fm_path_mtime "$buf") || return 1
  tmp=$(mktemp "$buf.since.XXXXXX") || return 1
  if ! printf '%s\n' "$since" > "$tmp" || ! _fm_atomic_replace "$tmp" "$buf.since"; then
    rm -f "$tmp"
    return 1
  fi
}

# Stop and restart both consume the same publication receipt before any new
# events can arrive. The caller holds the wake lock, as does wake acknowledgement.
fm_afk_retire_published_locked() {  # <state-dir>
  local buf="$1/.subsuper-escalations" dir="$1/.subsuper-digests" name digest bytes rest
  local source="$buf.handoff.source"
  [ ! -L "$buf" ] && [ ! -L "$source" ] || return 1
  if [ ! -s "$buf" ]; then
    rm -f "$buf.handoff" "$buf.handoff.published" || return 1
    rm -f "$source" "$buf.since" "$buf.frozen" "$buf.frozen-msg" "$buf.next-since"
    return
  fi
  fm_wake_note_quiet_publication_locked || return 1
  if [ -f "$buf.handoff.published" ]; then
    name=$(cat "$buf.handoff.published") || return 1
    [[ "$name" =~ ^quiet\.[a-zA-Z0-9]{6}$ ]] || return 1
    digest="$dir/$name"
    # An older receipt may predate the link. Pin the original file before
    # changing it. After the atomic replacement even an identical first line
    # belongs to the next batch, regardless of when the receipt is removed.
    [ -e "$source" ] || ln "$buf" "$source" || return 1
    bytes=$(wc -c < "$digest") || return 1
    if [ "$buf" -ef "$source" ] && head -c "$bytes" "$buf" | cmp -s - "$digest"; then
      rest=$(mktemp "$buf.remaining.XXXXXX") || return 1
      if ! tail -c "+$((bytes + 1))" "$buf" > "$rest" \
        || { [ -s "$rest" ] && ! fm_afk_remainder_since "$buf" "$digest"; } \
        || ! _fm_atomic_replace "$rest" "$buf"; then
        rm -f "$rest"
        return 1
      fi
      printf 'Check the session for prior delivery. Already handed off pending quiet updates at %s\n' "$digest" >&2
    fi
    if [ ! "$buf" -ef "$source" ]; then
      rm -f "$buf.frozen" "$buf.frozen-msg" "$buf.next-since" || return 1
      [ -s "$buf" ] || rm -f "$buf.since" || return 1
    fi
    rm -f "$buf.handoff.published" || return 1
  fi
  rm -f "$source"
}

# Call only before a fresh daemon can produce state, never on a live refresh:
# timing is what proves these caches and episode clocks belong to a prior session.
# Durable wake-queue rows and classification positions must remain intact for
# replay and catch-all reconciliation by bin/fm-supervise-daemon.sh.
fm_afk_clear_stale_artifacts() (  # <state-dir>
  local state=$1
  # A crashed daemon may have acknowledged the original wakes already.
  # Keep undelivered events and any unconfirmed T3 request together for retry.
  local buf="$state/.subsuper-escalations"
  if [ -e "$buf.handoff" ] || [ -e "$buf.handoff.published" ] || [ -e "$buf.handoff.source" ]; then
    fm_lock_acquire_wait_bounded "$FM_WAKE_QUEUE_LOCK" 2 || return 1
    trap 'fm_lock_release "$FM_WAKE_QUEUE_LOCK"' EXIT
    fm_afk_retire_published_locked "$state" || return 1
  fi
  if [ ! -s "$buf" ]; then
    rm -f "$buf" "$buf.since" "$buf.frozen" "$buf.frozen-msg" "$buf.next-since" || return 1
  fi
  rm -f "$state/.subsuper-inject-wedged" \
        "$state/.subsuper-unknown-acked" \
        "$state"/.subsuper-stale-* \
        "$state"/.subsuper-reported-stale-* \
        "$state"/.subsuper-dialog-* \
        "$state"/.subsuper-paused-* \
        "$state"/.subsuper-pause-until-due-* 2>/dev/null
)

daemon_lock_owner() {
  local owner
  if [ -L "$FM_AFK_LOCK" ]; then
    owner=$(readlink "$FM_AFK_LOCK" 2>/dev/null) || return 1
    [ -n "$owner" ] || return 1
    case "$owner" in
      /*) printf '%s\n' "$owner" ;;
      *) printf '%s/%s\n' "$(dirname "$FM_AFK_LOCK")" "$owner" ;;
    esac
    return 0
  fi
  [ -d "$FM_AFK_LOCK" ] || return 1
  printf '%s\n' "$FM_AFK_LOCK"
}

daemon_pid_matches() {
  local pid=$1 owner=$2 identity current command
  identity=$(cat "$owner/pid-identity" 2>/dev/null || true)
  if [ -n "$identity" ]; then
    current=$(fm_pid_identity "$pid") || return 1
    [ "$current" = "$identity" ]
    return
  fi
  command=$(ps -p "$pid" -o command= 2>/dev/null || true)
  case "$command" in
    *"$FM_AFK_DAEMON"*|*"fm-supervise-daemon.sh"*) return 0 ;;
  esac
  return 1
}

daemon_lock_pid() {
  local owner
  owner=$(daemon_lock_owner) || return 1
  cat "$owner/pid" 2>/dev/null || true
}

daemon_lock_held_by_live_daemon() {
  local owner pid
  owner=$(daemon_lock_owner) || return 1
  pid=$(cat "$owner/pid" 2>/dev/null || true)
  fm_pid_alive "$pid" || return 1
  daemon_pid_matches "$pid" "$owner"
}

fm_afk_flag_write() {  # <state-dir> [mode]
  local state=$1 requested_mode=${2:-} lock="$1/.cursor-park-owner.lock" \
    pending attempt=0 status=1 mode
  mkdir -p "$state" || return 1
  [ ! -d "$state/.afk" ] || return 1
  case "$requested_mode" in
    quiet|'') mode=quiet ;;
    *) return 1 ;;
  esac
  pending=$(mktemp "$state/.afk.pending.XXXXXX") || return 1
  { printf '%s\n' "$mode"; date '+%s'; } > "$pending" || { rm -f "$pending"; return 1; }
  while [ "$attempt" -lt 50 ]; do
    attempt=$((attempt + 1))
    if fm_lock_try_acquire "$lock"; then
      mv "$pending" "$state/.afk" && status=0
      fm_lock_release "$lock"
      rm -f "$pending" 2>/dev/null || true
      return "$status"
    fi
    [ "$attempt" -lt 50 ] && sleep 0.1
  done
  rm -f "$pending" 2>/dev/null || true
  return 1
}

fm_afk_start_main() {
  case "${1:-}" in
    '' ) ;;
    -h|--help) fm_afk_start_usage; return 0 ;;
    * ) echo "usage: $(basename "${BASH_SOURCE[1]:-fm-afk-start.sh}")" >&2; return 2 ;;
  esac

  mkdir -p "$FM_AFK_STATE"
  if [ "${FM_AFK_STATE_PREPARED:-0}" = 1 ]; then
    [ -f "$FM_AFK_STATE/.afk" ] || { echo "afk: launcher-prepared state is missing" >&2; return 1; }
  else
    fm_afk_flag_write "$FM_AFK_STATE" || { echo "afk: failed to write quiet-mode flag" >&2; return 1; }
  fi

  local pid
  pid=$(daemon_lock_pid 2>/dev/null || true)
  if daemon_lock_held_by_live_daemon; then
    echo "afk: daemon already running pid=$pid"
    return 0
  fi

  if fm_pid_alive "$pid" && [ -n "$pid" ]; then
    fm_lock_remove_path "$FM_AFK_LOCK" 2>/dev/null || true
  fi

  # Clear prior-session state before the new daemon can observe or produce it.
  if [ "${FM_AFK_STATE_PREPARED:-0}" != 1 ]; then
    fm_afk_clear_stale_artifacts "$FM_AFK_STATE"
  fi

  echo "afk: starting supervise daemon in foreground; keep this command as a tracked background session"
  exec "$FM_AFK_DAEMON"
}

# Run only when executed, not when sourced (tests source fm_afk_clear_stale_artifacts
# and the lock helpers directly).
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  fm_afk_start_main "$@"
fi

#!/usr/bin/env bash
# fm-backlog-overdue.sh - wake firstmate, weekly while it lasts, for dated backlog work its gate left stalled.
#
# Usage:
#   fm-backlog-overdue.sh scan
#
# A backlog item held with `tasks-axi hold --until <date>` (directly, through
# bin/fm-tasks-axi.sh, or as a captain deferral through bin/fm-captain-hold.sh)
# carries a date gate that tasks-axi lifts on that date. Nothing else notices
# when the gate opens, so an approved, dated item can sit queued for days.
# `scan` is the watcher's hourly backstop for that: a still-open queued row is
# overdue when tasks-axi reports its dated hold inactive, its gate opened at
# least the grace period ago, it has no unresolved blocker, and no task record
# (state/<id>.meta) shows it dispatched. The gate opens at local midnight of
# the hold-until date, as tasks-axi lifts it; the grace is 12 hours
# (FM_BACKLOG_OVERDUE_GRACE_SECS, in seconds), which leaves firstmate's own
# heartbeat re-evaluation of queued work half the gate's first day before this
# fires.
#
# Each overdue row gets one durable `check:` wake keyed
# `backlog-overdue:<id>`, whose payload names the task id, its gate date, and
# how many hours it is overdue. The marker state/backlog-overdue/<id> records
# the gate date it fired for and when, as `<date> <epoch>`, so the row stays
# quiet until the re-fire interval passes (7 days,
# FM_BACKLOG_OVERDUE_REFIRE_SECS, in seconds); a row still overdue then wakes
# again, and so on weekly, so an acknowledged wake whose row was never
# re-dated, dispatched or closed cannot rot silently. A marker written with a
# wake reads `<date> <epoch> queued`; the first scan that finds that wake
# handled restarts the marker's time there and drops the flag, so the interval
# runs from when the wake was handled, even after a watcher outage.
# FM_BACKLOG_OVERDUE_REFIRE_SECS=0 or off keeps the old once-per-gate wake. A
# marker holding only a date, written before the re-fire existed, wakes again
# on its next scan, unless its earlier wake is still queued: then the interval
# starts when that wake is handled.
# Dispatching the row, answering or lifting its hold, closing it, or giving it
# an unresolved blocker takes it off the overdue set, and the next scan removes
# its marker; a later gate that again lapses therefore wakes once more, as does
# a re-held row with a new date. Every marker read that decides a re-fire, the
# marker writes, and the append share the wake-queue lock, and a key still
# queued gets no second row.
#
# Prints one `overdue <id>` line per wake it queued, so bin/fm-watch.sh
# can wake once for the batch. A home with no readable tasks-axi backlog (a
# manual backend, a missing backlog, or tasks-axi absent) prints nothing and
# exits 0; an unresolvable backend, or a backlog read that fails or cannot be
# parsed, exits 1 and leaves
# every marker in place, so a failed read never re-fires or clears anything.
# FM_BACKLOG_OVERDUE_NOW (epoch seconds) overrides the clock for tests.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
# shellcheck source=bin/fm-tasks-axi-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"

MARKERS="$STATE/backlog-overdue"
GRACE=${FM_BACKLOG_OVERDUE_GRACE_SECS:-43200}
case "$GRACE" in ''|*[!0-9]*) GRACE=43200 ;; esac
REFIRE=${FM_BACKLOG_OVERDUE_REFIRE_SECS:-604800}
case "$REFIRE" in off) REFIRE=0 ;; ""|*[!0-9]*) REFIRE=604800 ;; *) REFIRE=$((10#$REFIRE)) ;; esac
# The repeat wake names its own cadence, so an overridden interval reads true.
if [ "$REFIRE" = 604800 ]; then REFIRE_WORDS=weekly
elif [ "$REFIRE" = 86400 ]; then REFIRE_WORDS=daily
elif [ $((REFIRE % 86400)) -eq 0 ]; then REFIRE_WORDS="every $((REFIRE / 86400)) days"
elif [ $((REFIRE % 3600)) -eq 0 ]; then REFIRE_WORDS="every $((REFIRE / 3600))h"
else REFIRE_WORDS="every ${REFIRE}s"
fi

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}

die() {
  printf 'fm-backlog-overdue: %s\n' "$1" >&2
  exit 1
}

# Every queued row with an inactive dated hold, as `<id>\t<hold-until>\t<title>`.
# Only the trailing requested fields are split off the listing - hold_until,
# held, and blocked are slugs that follow the title - so a title holding commas
# or quotes cannot shift them.
gate_passed_rows() {  # <listing>
  printf '%s\n' "$1" | awk '
    /^  [A-Za-z0-9._-]+,/ {
      n = split($0, f, ",")
      if (n < 8) next
      id = f[1]; sub(/^ +/, "", id)
      if (f[2] != "queued" || f[n - 1] != "no" || f[n] != "no") next
      until = f[n - 2]
      if (until !~ /^[0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]$/) next
      title = f[5]
      for (i = 6; i <= n - 3; i++) title = title "," f[i]
      if (title ~ /^".*"$/) { title = substr(title, 2, length(title) - 2); gsub(/\\"/, "\"", title) }
      printf "%s\t%s\t%s\n", id, until, title
    }
  '
}

# Epoch of local midnight on <YYYY-MM-DD>, the moment tasks-axi lifts that gate.
# Where a daylight-saving jump skips midnight, the day starts at 01:00.
local_midnight_epoch() {  # <date>
  local at
  for at in 00:00:00 01:00:00; do
    date -j -f '%Y-%m-%d %H:%M:%S' "$1 $at" +%s 2>/dev/null && return 0
    date -d "$1 $at" +%s 2>/dev/null && return 0
  done
  return 1
}

load_wake_lib() {
  # shellcheck source=bin/fm-wake-lib.sh disable=SC1091
  FM_ROOT_OVERRIDE="$FM_ROOT" FM_HOME="$FM_HOME" STATE="$STATE" . "$SCRIPT_DIR/fm-wake-lib.sh"
}

cmd_scan() {
  local now listing rows id until title opened age hours marker queued candidates='' payload
  local fired_until fired_at fired_queued again refire=0
  [ "$#" -eq 0 ] || die "usage: fm-backlog-overdue.sh scan"
  now=${FM_BACKLOG_OVERDUE_NOW:-$(date +%s)}
  case "$now" in ''|*[!0-9]*) die "FM_BACKLOG_OVERDUE_NOW must be epoch seconds" ;; esac
  command -v tasks-axi >/dev/null 2>&1 || return 0
  ! fm_backlog_backend_manual "$CONFIG" || return 0
  fm_backlog_tasks_axi_addressing "$DATA"
  case $? in
    0) ;;
    2 | 124) die "backlog backend unresolved: ${FM_BACKLOG_TRANSITION_ERROR:-unknown}" ;;
    *) return 0 ;;
  esac
  [ -z "$FM_BACKLOG_AXI_FILE" ] || [ -f "$FM_BACKLOG_AXI_FILE" ] || return 0
  listing=$(FM_TASKS_AXI_TIMEOUT=${FM_TASKS_AXI_TIMEOUT:-15} \
    fm_backlog_row_list "$DATA" --state queued --limit 1000000 --fields hold_until,held,blocked 2>&1) \
    || die "backlog read failed: $(printf '%s\n' "$listing" | sed -n '1p')"
  printf '%s\n' "$listing" | grep -q '^count: [0-9]' \
    || die "backlog listing could not be parsed: $(printf '%s\n' "$listing" | sed -n '1p')"
  rows=$(gate_passed_rows "$listing")

  while IFS=$'\t' read -r id until title; do
    [ -n "$id" ] || continue
    [ ! -e "$STATE/$id.meta" ] || continue
    candidates="$candidates$id"$'\n'
    opened=$(local_midnight_epoch "$until") || continue
    age=$((now - opened))
    [ "$age" -ge "$GRACE" ] || continue
    marker="$MARKERS/$id"
    again=''
    fired_until=''
    [ ! -f "$marker" ] || read -r fired_until _ < "$marker" 2>/dev/null || true
    if [ "$fired_until" = "$until" ]; then
      # Fired for this gate: quiet until the re-fire interval has passed since
      # the wake was handled, decided against the queue and marker as they
      # stand under the wake-queue lock.
      command -v fm_wake_append_locked >/dev/null 2>&1 || load_wake_lib \
        || die "cannot load the wake library to read the queued wakes"
      fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || die "cannot take the wake-queue lock"
      fired_until='' fired_at='' fired_queued='' refire=0
      read -r fired_until fired_at fired_queued < "$marker" 2>/dev/null || true
      if [ "$fired_until" != "$until" ]; then
        :
      elif fm_wake_queued_keys_locked check | grep -Fxq "backlog-overdue:$id"; then
        [ "$fired_queued" = queued ] || printf '%s %s queued\n' "$until" "${fired_at:-$now}" > "$marker" 2>/dev/null || true
      elif [ "$fired_queued" = queued ]; then
        printf '%s %s\n' "$until" "$now" > "$marker" 2>/dev/null || true
      elif [ "$REFIRE" -gt 0 ]; then
        case "$fired_at" in ''|*[!0-9]*) fired_at=0 ;; esac
        [ $((now - fired_at)) -lt "$REFIRE" ] || refire=1
      fi
      fm_lock_release "$FM_WAKE_QUEUE_LOCK"
      [ "$refire" = 1 ] || continue
      again="; woken again, $REFIRE_WORDS until it is dispatched, re-dated, answered or closed"
    fi
    hours=$((age / 3600))
    payload="check: backlog $id overdue: its date gate $until opened ${hours}h ago and it is still queued, not dispatched or answered$again - ${title:0:120}"
    command -v fm_wake_append_locked >/dev/null 2>&1 || load_wake_lib \
      || die "cannot load the wake library to report $id"
    (umask 077; mkdir -p "$MARKERS") || die "cannot create $MARKERS"
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || die "cannot take the wake-queue lock"
    queued=$(fm_wake_queued_keys_locked check)
    if printf '%s\n' "$queued" | grep -Fxq "backlog-overdue:$id"; then
      printf '%s %s queued\n' "$until" "$now" > "$marker" 2>/dev/null || true
    elif fm_wake_append_locked check "backlog-overdue:$id" "$payload"; then
      printf '%s %s queued\n' "$until" "$now" > "$marker" 2>/dev/null \
        || printf 'fm-backlog-overdue: woke for %s but could not record it under %s\n' "$id" "$MARKERS" >&2
      printf 'overdue %s\n' "$id"
    fi
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  done <<EOF
$rows
EOF

  # A row that left the gate-passed set was dispatched, answered, re-dated,
  # blocked, or closed: clear its marker so a later lapse wakes again.
  [ -d "$MARKERS" ] || return 0
  for marker in "$MARKERS"/*; do
    [ -f "$marker" ] || continue
    id=${marker##*/}
    case $'\n'"$candidates" in
      *$'\n'"$id"$'\n'*) ;;
      *) rm -f -- "$marker" ;;
    esac
  done
}

case "${1:-}" in
  scan) shift; cmd_scan "$@" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac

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
# Missed place days. After that test, `scan` moves the errands of a place day
# that has passed to his next day there, as Arjun's 2026-11-10 rule says (fork
# patch, docs/fork-decisions/2026-12-17-missed-place-days.md). The row is an
# open captain call tagged `Batch: place:<name>` (on a Fleet Tasks home the
# store's batch_tag column names the tag first), and only a row whose own day is
# before today moves, so a day that is today, a later day he chose for another
# row of the place, and a call that never had a day all stay. The next day is
# the first weekday config/place-days declares for the place, one `<name>
# <weekday>...` line each (sun to sat, or full names; `#` starts a comment);
# while today is itself such a day nothing moves, because the list is already
# in front of him. The move is bin/fm-captain-hold.sh defer-batch with the rule
# as its decision text, so a second scan finds a row dated ahead and does
# nothing.
#
# Fleet Tasks clears a row's date when its day arrives, so every scan notes the
# day of each place row in state/place-days/days (`<id> <date>`, or `-` for a
# row brought back before its day); a row not noted yet is read from its last
# `Captain deferral:` line. A markdown row keeps its date, so only the row
# itself is read there. A day that came and went while no scan ran, on a row
# with no deferral line, cannot be told from a call with no day, and stays.
# A row about to move gets no overdue wake, unless an earlier move of it failed.
# The moves come last and have no time limit, so a stall holds back no overdue
# wake and no move is cut off before its record. They hold
# state/.place-days.lock, and a scan that finds another one in them exits 1,
# with a `place-day:stuck` wake once that has lasted 50 minutes. The step needs
# jq. Three cases are left alone and told to firstmate once, through a `check:`
# wake keyed `place-day:<case>` that state/place-days/told remembers until the
# case is gone: a place with no declared day, a row whose `Due:` date is before
# the next place day, and a move that failed, which the next scan tries again.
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
# shellcheck source=bin/fm-backlog-row-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-backlog-row-lib.sh"

MARKERS="$STATE/backlog-overdue"
PLACE_DAYS="$STATE/place-days"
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

# What the place-day step must do, one tab-separated line each: `day <id>
# <date|->` for the day record, then `move <tag> <missed> <next> <ids>`,
# `undeclared <name> <missed> <ids>` and `deadline <id> <tag> <due> <next>`.
# shellcheck disable=SC2016  # jq source: jq expands it, not the shell.
PLACE_DAY_PLAN='
def field($re): [(.body // "") | split("\n")[] | match($re) | .captures[0].string] | last | select(. != "-");
def weekday: ascii_downcase as $w
  | ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
  | map(. == $w or .[0:3] == $w) | index(true);
($days | split("\n") | map(sub("#.*"; "") | [splits("[[:space:]]+") | select(. != "")] | select(length > 1))
  | map({key: .[0], value: (.[1:] | map(weekday))} | select(.value | all(. != null))) | from_entries) as $table
| ($seen | split("\n") | map(split("\t") | select(length == 2) | {key: .[0], value: .[1]}) | from_entries) as $noted
| ($today | strptime("%Y-%m-%d") | mktime) as $now
| [.tasks[] | select(.state == "queued" and .hold.kind == "captain")
    | {id, until: .hold.until, dateless: (.meta.lane != null),
       tag: ((.meta.batch_tag // field($batch)) // ""),
       due: ((.meta.due_at // field($due)) // "" | .[0:10]),
       last: ([(.body // "") | split("\n")[]
         | match("^Captain deferral: until ([0-9]{4}-[0-9]{2}-[0-9]{2}) [|]") | .captures[0].string] | last)}
    | select(.tag | test("^place:[a-z0-9][a-z0-9-]{0,39}$"))
    | .day = (.until // (if .dateless then ($noted[.id] // .last) // "" else "" end | if . > $today then "-" else . end))
    | select(.day != "")] as $rows
| ($rows[] | ["day", .id, .day]),
  ([$rows[] | select(.day != "-" and .day < $today)] | group_by([.tag, .day])[]
    | .[0].tag as $tag | .[0].day as $day | ($tag | sub("^place:"; "")) as $name
    | if $table[$name] == null then ["undeclared", $name, $day, (map(.id) | join(" "))]
      else first(range(0; 8) as $i | $now + $i * 86400
          | select((gmtime | .[6]) as $w | $table[$name] | index($w) != null) | strftime("%Y-%m-%d")) as $next
        | (.[] | select(.due != "" and .due < $next) | ["deadline", .id, $tag, .due, $next]),
          (map(select(.due == "" or .due >= $next) | .id) | select(length > 0 and $next != $today)
            | ["move", $tag, $day, $next, join(" ")])
      end)
| @tsv
'

# Queue one place-day wake, unless <case> was told by an earlier scan and is
# still open. A case is told only once its wake is queued.
place_day_tell() {  # <case> <payload>
  local status=0
  if ! grep -Fxq -- "$1" "$PLACE_DAYS/told" 2>/dev/null; then
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
    fm_wake_queued_keys_locked check | grep -Fxq -- "place-day:$1" \
      || fm_wake_append_locked check "place-day:$1" "check: $2" || status=1
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    [ "$status" = 0 ] || return 1
    printf 'overdue place-day:%s\n' "$1"
  fi
  PLACE_DAYS_TOLD="$PLACE_DAYS_TOLD$1"$'\n'
}

# Replace a place-day state file whole, so a killed scan leaves the old one.
place_day_record() {  # <name> <text>
  printf '%s' "$2" > "$PLACE_DAYS/$1.tmp" && mv -f "$PLACE_DAYS/$1.tmp" "$PLACE_DAYS/$1"
}

# Print PLACE_DAY_PLAN's lines for the backlog as it stands, changing nothing.
place_day_plan() {  # <today>
  local listing
  if ! command -v jq >/dev/null 2>&1; then
    [ -e "$CONFIG/place-days" ] || return 0
    printf 'fm-backlog-overdue: config/place-days needs jq, which is not installed\n' >&2
    return 1
  fi
  listing=$(FM_TASKS_AXI_TIMEOUT=${FM_TASKS_AXI_TIMEOUT:-15} \
    fm_backlog_row_list "$DATA" --state queued --limit 1000000 --json) || return 1
  printf '%s\n' "$listing" | jq -r --arg today "$1" \
    --arg days "$(cat "$CONFIG/place-days" 2>/dev/null)" --arg seen "$(cat "$PLACE_DAYS/days" 2>/dev/null)" \
    --arg batch "$(fm_backlog_row_field_pattern batch)" --arg due "$(fm_backlog_row_field_pattern due)" \
    "$PLACE_DAY_PLAN"
}

# The ids a plan on stdin moves, one a line, less those of a move that failed
# before: that one is still worth an overdue wake.
place_day_moving() {
  local verb tag day ids
  while IFS=$'\t' read -r verb tag day _ ids; do
    [ "$verb" = move ] || continue
    grep -Fxq -- "failed:$tag:$day" "$PLACE_DAYS/told" 2>/dev/null || printf '%s\n' "$ids" | tr ' ' '\n'
  done
}

# Move the errands of every missed place day (see the header), one scan at a
# time. Returns 1 when the step could not read or finish what it had to do.
move_missed_place_days() {  # <today>
  local lock="$STATE/.place-days.lock" status=0
  command -v fm_wake_append_locked >/dev/null 2>&1 || load_wake_lib || return 1
  if ! fm_lock_try_acquire "$lock"; then
    [ -z "$(find "$lock" -maxdepth 0 -mmin +50 2>/dev/null)" ] \
      || place_day_tell stuck "place day missed: an earlier scan (pid ${FM_LOCK_HELD_PID:-unknown}) has been moving a missed place day for over 50 minutes, so no list moves until it ends; find what it waits on (bin/fm-backlog-overdue.sh)"
    return 1
  fi
  place_days_step "$1" || status=1
  fm_lock_release "$lock"
  return "$status"
}

PLACE_DAYS_TOLD=''
place_days_step() {  # <today>
  local today=$1 plan verb a b c d noted words out id ask status=0
  local -a only=()
  # Read again under the lock, after any scan that just held it.
  plan=$(place_day_plan "$today") || return 1
  [ -n "$plan" ] || [ -d "$PLACE_DAYS" ] || return 0
  (umask 077; mkdir -p "$PLACE_DAYS") || return 1
  noted=$(printf '%s\n' "$plan" | awk -F '\t' '$1 == "day" { print $2 "\t" $3 }')
  place_day_record days "${noted:+$noted$'\n'}" || return 1
  while IFS=$'\t' read -r verb a b c d; do
    case "$verb" in
      undeclared)
        place_day_tell "undeclared:$a" "place day missed: his day $b at $a passed, but config/place-days declares no day for $a, so nothing moved ($c). Ask him which weekday he is there, add the line \"$a <weekday>\", and the next hourly scan moves them (bin/fm-backlog-overdue.sh)" \
          || status=1
        ;;
      deadline)
        ask="ask him for a day no later than $c"
        [[ ! "$c" < "$today" ]] || ask="ask him what to do now that $c has passed"
        place_day_tell "deadline:$a:$c" "place day missed: $a ($b) is due $c, before his next day there, $d, so it was not moved. Read the row first; while it still has that tag and due date, clear its tag with bin/fm-tasks-axi.sh batch $a - so it is its own call, and $ask" \
          || status=1
        ;;
      move)
        only=()
        for id in $d; do only+=(--only "$id"); done
        words=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-place-day.XXXXXX") || return 1
        printf '%s\n' \
          "Standing rule, Arjun 2026-11-10 (errands by place): a missed day moves the whole list to his next day there with defer-batch and no question." \
          "Moved by firstmate under that rule, not by a new answer: the $a day $b passed, and his next day there is $c." > "$words"
        if ! out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
          FM_CONFIG_OVERRIDE="$CONFIG" "$SCRIPT_DIR/fm-captain-hold.sh" defer-batch "$a" \
          --until "$c" --decision-file "$words" --missed-by "$today" "${only[@]}" 2>&1); then
          place_day_tell "failed:$a:$b" "place day missed: moving $a from $b to $c failed and is tried again each hour: $(printf '%s' "$out" | tr '\n\t' '  ' | cut -c1-300)" \
            || status=1
        fi
        rm -f -- "$words"
        ;;
    esac
  done <<EOF
$plan
EOF
  place_day_record told "$PLACE_DAYS_TOLD" || status=1
  return "$status"
}

cmd_scan() {
  local now listing rows id until title opened age hours marker queued candidates='' payload today plan='' moving='' place_status=0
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
  today=$(date -d "@$now" +%Y-%m-%d 2>/dev/null || date -r "$now" +%Y-%m-%d) || die "cannot read the date of $now"
  plan=$(place_day_plan "$today") || place_status=1
  moving=$(printf '%s\n' "$plan" | place_day_moving)
  listing=$(FM_TASKS_AXI_TIMEOUT=${FM_TASKS_AXI_TIMEOUT:-15} \
    fm_backlog_row_list "$DATA" --state queued --limit 1000000 --fields hold_until,held,blocked 2>&1) \
    || die "backlog read failed: $(printf '%s\n' "$listing" | sed -n '1p')"
  printf '%s\n' "$listing" | grep -q '^count: [0-9]' \
    || die "backlog listing could not be parsed: $(printf '%s\n' "$listing" | sed -n '1p')"
  rows=$(gate_passed_rows "$listing")

  while IFS=$'\t' read -r id until title; do
    [ -n "$id" ] || continue
    [ ! -e "$STATE/$id.meta" ] || continue
    ! printf '%s\n' "$moving" | grep -Fxq -- "$id" || continue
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
  for marker in "$MARKERS"/*; do
    [ -f "$marker" ] || continue
    id=${marker##*/}
    case $'\n'"$candidates" in
      *$'\n'"$id"$'\n'*) ;;
      *) rm -f -- "$marker" ;;
    esac
  done

  if [ "$place_status" = 0 ] && { [ -n "$plan" ] || [ -d "$PLACE_DAYS" ]; }; then
    move_missed_place_days "$today" || place_status=1
  fi
  [ "$place_status" = 0 ] \
    || printf 'fm-backlog-overdue: the missed place days were not all handled; the next scan tries again\n' >&2
  return "$place_status"
}

case "${1:-}" in
  scan) shift; cmd_scan "$@" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac

#!/usr/bin/env bash
# fm-worker-pause.sh - a worker that waits on a captain call holds no worker
# slot, and takes one back only when a slot is free.
#
# Usage:
#   fm-worker-pause.sh pause <worker-id> --on <call-id> [--if-waiting]
#   fm-worker-pause.sh resume <worker-id>
#   fm-worker-pause.sh sweep [--wake]
#   fm-worker-pause.sh active-workers
#   fm-worker-pause.sh list
#
# A worker that asked the captain something stays warm: its endpoint, worktree
# and task record all remain, and it does nothing until he answers. This home's
# worker cap (config/intake-spill `workers`, bin/fm-intake-spill.sh) counts the
# workers that are working, so such a worker is recorded as paused and is not
# counted, and the cap admits another worker in its place.
#
# This file is the single owner of the pause record, state/<worker-id>.paused-on:
# line 1 is the id of the captain call the worker waits on, and line 2 is
# `resume=queued` once that call is settled while every slot is taken. A record
# counts only beside a state/<worker-id>.meta that is not a secondmate.
#
# `pause` writes the record. bin/fm-captain-hold.sh `hold --origin <worker-id>`
# runs it with --if-waiting for an undated call, which pauses only a worker
# whose status log holds an open decision (bin/fm-classify-lib.sh
# status_open_decisions): a worker that goes on working, or one that already
# reported done, keeps its slot. It prints `paused: ...`, or `kept: ...` and
# changes nothing when the worker is not waiting or has no worker record. A
# pause frees a slot, so it ends by resuming the workers already queued for
# one (`sweep --queued-only`, which reads no call).
#
# `resume` gives the worker its slot back, under state/.worker-pause.lock so
# two resumes cannot both take the last slot. It counts the active workers
# through bin/fm-intake-spill.sh, the owner of the cap. Below the cap, or with
# no cap declared, it removes the record and prints `resumed: ...`. At the cap
# it marks the record `resume=queued`, prints `queued: ...` and exits 75: the
# worker stays warm and paused, and must not be steered on, until a slot frees.
# A cap that cannot be read queues too, since the count it would be checked
# against is unknown. A worker with no record prints `resumed: ...` and exits 0.
#
# `sweep` settles every record: one whose task record is gone is removed; one
# whose call is no longer an open captain call (bin/fm-captain-hold.sh `open`
# exits 1), or that is already queued, is resumed as above, oldest record
# first. A call that cannot be read keeps its record. It prints one
# `WORKER_PAUSE: <worker-id>: ...` line per worker that took its slot back or
# was newly queued, and nothing otherwise. bin/fm-captain-hold.sh runs it after
# every close or release of a call, bin/fm-teardown.sh after it removed a
# worker's record, and bin/fm-watch.sh at every heartbeat with --wake, which
# also queues one `check: worker resumed:` wake per worker that took its slot
# back, since nobody reads the heartbeat's output.
#
# `active-workers` prints this home's ordinary worker records
# (bin/fm-afk-contract.sh live-workers) less the paused ones. `list` prints
# `<worker-id> <call-id> <paused|queued>` per record.
#
# FLEET TASKS. On a fleet-tasks home whose worker holds a claim
# (state/<id>.ft-claim, bin/fm-backlog-transition-lib.sh), `pause` and a
# successful `resume` also tell the store through `tasks-axi pause` and
# `tasks-axi resume`, so the claim reads as paused there. The lease is not
# touched: bin/fm-ft-lease-renew.sh keeps renewing a paused claim, and one
# whose home died still lapses. The store takes its own mark off when the call
# is answered. The local record alone decides the slot, so a store that
# refuses or cannot be reached, a tasks-axi without the `pause` command, and a
# markdown home each leave the slot rule working; the first two say so on
# stderr. The claim generation is never printed.
#
# Exit: 0; 75 when `resume` queued; 2 usage.
set -u

usage() { awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; }
# Help is answered before any library is sourced, so it touches no home.
case "${1:-}" in
  -h | --help | help) usage; exit 0 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
# shellcheck source=bin/fm-wake-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# The ordinary-worker count and, through it, the status fold.
# shellcheck source=bin/fm-afk-contract.sh disable=SC1091
. "$SCRIPT_DIR/fm-afk-contract.sh"

QUEUED_EXIT=75
LOCK="$STATE/.worker-pause.lock"
LOCK_HELD=0
# A store call is bounded, so a hung store never holds up a hold or a teardown.
export FM_TASKS_AXI_TIMEOUT="${FM_TASKS_AXI_TIMEOUT:-10}"

# shellcheck disable=SC2329 # EXIT trap owns cleanup.
pause_cleanup() {
  [ "$LOCK_HELD" = 0 ] || fm_lock_release "$LOCK" || true
}
trap pause_cleanup EXIT

valid_id() {
  case "$1" in
    '' | -* | *[!A-Za-z0-9._-]*) return 1 ;;
  esac
}

record_path() { printf '%s/%s.paused-on\n' "$STATE" "$1"; }

# The call a worker is paused on, or nothing when it has no usable record.
record_call() {  # <worker-id>
  local record call=''
  record=$(record_path "$1")
  [ -f "$record" ] && [ ! -L "$record" ] || return 0
  IFS= read -r call < "$record" || [ -n "$call" ] || return 0
  valid_id "$call" || return 0
  printf '%s\n' "$call"
}

record_queued() {  # <worker-id>
  [ "$(sed -n 2p "$(record_path "$1")" 2>/dev/null)" = "resume=queued" ]
}

write_record() {  # <worker-id> <call-id> [queued]
  local record tmp
  record=$(record_path "$1")
  tmp=$(mktemp "$record.tmp.XXXXXX" 2>/dev/null) || return 1
  if ! { printf '%s\n' "$2"; [ "${3:-}" != queued ] || printf 'resume=queued\n'; } > "$tmp" \
    || ! mv -f -- "$tmp" "$record"; then
    rm -f -- "$tmp"
    return 1
  fi
}

# A worker record: a task record in this home that is not a secondmate.
worker_record() {  # <worker-id>
  local meta="$STATE/$1.meta"
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  [ "$(grep '^kind=' "$meta" 2>/dev/null | tail -1 | cut -d= -f2-)" != secondmate ]
}

paused_ids() {
  local record id
  for record in "$STATE"/*.paused-on; do
    [ -f "$record" ] && [ ! -L "$record" ] || continue
    id=${record##*/}
    id=${id%.paused-on}
    [ -n "$(record_call "$id")" ] || continue
    printf '%s\n' "$id"
  done
}

active_workers() {
  local live paused=0 id
  live=$(fm_afk_contract_live_ordinary_workers "$STATE")
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    ! worker_record "$id" || paused=$((paused + 1))
  done <<EOF
$(paused_ids)
EOF
  printf '%s\n' "$((live - paused))"
}

# Tell the store, when this home's worker holds a Fleet Tasks claim. Never
# fails its caller: the local record already decided the slot.
store_mirror() {  # <pause|resume> <worker-id> [<call-id>]
  local verb=$1 id=$2 call=${3:-} root generation
  root=$(fm_backlog_root "$DATA" 2>/dev/null) || return 0
  [ "$(fm_tasks_axi_backend "$root" 2>/dev/null)" = fleet-tasks ] || return 0
  generation=$(fm_backlog_ft_claim_read "$STATE" "$id")
  [ -n "$generation" ] || return 0
  if ! fm_tasks_axi_has_command "$verb"; then
    [ "$verb" != pause ] \
      || printf 'fm-worker-pause: this tasks-axi has no pause command, so Fleet Tasks still shows %s as running; its slot here is free all the same\n' "$id" >&2
    return 0
  fi
  if [ "$verb" = pause ]; then
    TASKS_AXI_FLEET_TASKS_CLAIM=$generation fm_backlog_mutate "$DATA" pause "$id" --on "$call" && return 0
  else
    TASKS_AXI_FLEET_TASKS_CLAIM=$generation fm_backlog_mutate "$DATA" resume "$id" && return 0
  fi
  printf 'fm-worker-pause: Fleet Tasks did not take the %s of %s (%s); its slot here is decided all the same\n' \
    "$verb" "$id" "$FM_BACKLOG_TRANSITION_ERROR" >&2
  return 0
}

lock_take() {
  [ "$LOCK_HELD" = 1 ] && return 0
  mkdir -p "$STATE" 2>/dev/null || return 1
  fm_lock_acquire_wait_max "$LOCK" 30 || return 1
  LOCK_HELD=1
}

lock_drop() {
  [ "$LOCK_HELD" = 0 ] || fm_lock_release "$LOCK" || true
  LOCK_HELD=0
}

# Whether one more active worker fits under this home's cap. Sets ADMIT_WHY
# when it does not. No declared cap admits.
ADMIT_WHY=
admits_one_more() {
  local out line now cap
  ADMIT_WHY=
  [ -e "$CONFIG/intake-spill" ] || [ -L "$CONFIG/intake-spill" ] || return 0
  if ! out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" FM_DATA_OVERRIDE="$DATA" \
    "$SCRIPT_DIR/fm-intake-spill.sh" </dev/null 2>/dev/null); then
    ADMIT_WHY="this home's worker cap cannot be read (fix config/intake-spill)"
    return 1
  fi
  line=$(printf '%s\n' "$out" | sed -n 's/^workers: \([0-9][0-9]*\) (at \([0-9][0-9]*\) spills)$/\1 \2/p' | tail -1)
  [ -n "$line" ] || return 0
  read -r now cap <<EOF
$line
EOF
  [ "$now" -lt "$cap" ] && return 0
  ADMIT_WHY="$now active workers reach this home's cap of $cap (config/intake-spill workers)"
  return 1
}

# Give one paused worker its slot back, or queue it. Prints nothing; sets
# RESUME_RESULT to resumed, queued (newly) or waiting (already queued).
RESUME_RESULT=
resume_one() {  # <worker-id>
  local id=$1 call
  RESUME_RESULT=
  lock_take || { ADMIT_WHY="the pause lock $LOCK is busy"; RESUME_RESULT=waiting; return 1; }
  call=$(record_call "$id")
  if [ -z "$call" ]; then
    lock_drop
    RESUME_RESULT=resumed
    return 0
  fi
  if admits_one_more; then
    rm -f -- "$(record_path "$id")"
    lock_drop
    store_mirror resume "$id"
    RESUME_RESULT=resumed
    return 0
  fi
  if record_queued "$id"; then
    RESUME_RESULT=waiting
  else
    write_record "$id" "$call" queued || true
    RESUME_RESULT=queued
  fi
  lock_drop
  return 1
}

command_sweep() {  # [--wake | --queued-only]
  local wake=0 queued_only=0 id call rc line
  case "${1:-}" in
    '') ;;
    --wake) wake=1 ;;
    --queued-only) queued_only=1 ;;
    *) usage >&2; exit 2 ;;
  esac
  [ -d "$STATE" ] || return 0
  # Oldest record first, so the worker that has waited longest resumes first.
  # shellcheck disable=SC2012 # ids are slugs, so ls -tr is a safe ordering.
  while IFS= read -r id; do
    id=${id##*/}
    id=${id%.paused-on}
    call=$(record_call "$id")
    [ -n "$call" ] || continue
    if ! worker_record "$id"; then
      rm -f -- "$(record_path "$id")"
      continue
    fi
    if ! record_queued "$id"; then
      [ "$queued_only" = 0 ] || continue
      rc=0
      FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
        "$SCRIPT_DIR/fm-captain-hold.sh" open "$call" </dev/null >/dev/null 2>&1 || rc=$?
      [ "$rc" = 1 ] || continue
    fi
    resume_one "$id" || true
    line=
    case "$RESUME_RESULT" in
      resumed) line="$id: its call $call is settled and it holds a worker slot again; steer it on" ;;
      queued) line="$id: its call $call is settled, but $ADMIT_WHY, so it stays paused and warm; do not steer it on until a line here says it holds a slot again" ;;
    esac
    [ -n "$line" ] || continue
    printf 'WORKER_PAUSE: %s\n' "$line"
    if [ "$wake" = 1 ] && [ "$RESUME_RESULT" = resumed ]; then
      fm_wake_append check "worker-resumed-$id" "check: worker resumed: $line" \
        || printf 'fm-worker-pause: could not queue the wake for %s; steer it on yourself\n' "$id" >&2
    fi
  done <<EOF
$(ls -tr "$STATE"/*.paused-on 2>/dev/null)
EOF
}

command_pause() {
  local id=${1:-} call='' if_waiting=0
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --on) shift; call=${1:-} ;;
      --if-waiting) if_waiting=1 ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  if ! valid_id "$id" || ! valid_id "$call" || [ "$id" = "$call" ]; then
    usage >&2
    exit 2
  fi
  if ! worker_record "$id"; then
    printf 'kept: %s has no worker record in this home, so nothing is paused\n' "$id"
    return 0
  fi
  if [ "$if_waiting" = 1 ] && [ -z "$(status_open_decisions "$STATE/$id.status")" ]; then
    printf 'kept: %s has no open decision in its status log, so it keeps its worker slot\n' "$id"
    return 0
  fi
  lock_take || { printf 'fm-worker-pause: the pause lock %s is busy; %s keeps its worker slot\n' "$LOCK" "$id" >&2; return 0; }
  if ! write_record "$id" "$call"; then
    lock_drop
    printf 'fm-worker-pause: could not write the pause record for %s; it keeps its worker slot\n' "$id" >&2
    return 0
  fi
  lock_drop
  store_mirror pause "$id" "$call"
  printf 'paused: %s waits on %s and holds no worker slot\n' "$id" "$call"
  # The freed slot may be the one a queued worker waits for.
  command_sweep --queued-only
}

command_resume() {
  local id=${1:-}
  if [ "$#" -ne 1 ] || ! valid_id "$id"; then
    usage >&2
    exit 2
  fi
  if resume_one "$id"; then
    printf 'resumed: %s holds a worker slot\n' "$id"
    return 0
  fi
  printf 'queued: %s stays paused: %s; it takes its slot back when one frees\n' "$id" "$ADMIT_WHY"
  exit "$QUEUED_EXIT"
}

command_list() {
  local id
  [ "$#" -eq 0 ] || { usage >&2; exit 2; }
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    worker_record "$id" || continue
    if record_queued "$id"; then
      printf '%s %s queued\n' "$id" "$(record_call "$id")"
    else
      printf '%s %s paused\n' "$id" "$(record_call "$id")"
    fi
  done <<EOF
$(paused_ids)
EOF
}

case "${1:-}" in
  pause) shift; command_pause "$@" ;;
  resume) shift; command_resume "$@" ;;
  sweep) shift; command_sweep "$@" ;;
  active-workers) [ "$#" -eq 1 ] || { usage >&2; exit 2; }; active_workers ;;
  list) shift; command_list "$@" ;;
  *) usage >&2; exit 2 ;;
esac

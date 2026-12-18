#!/usr/bin/env bash
# fm-worker-pause.sh - a worker that waits on a captain call holds no worker
# slot, and takes one back only when a slot is free.
#
# Usage:
#   fm-worker-pause.sh pause <worker-id> --on <call-id>
#   fm-worker-pause.sh resume <worker-id> [--force]
#   fm-worker-pause.sh active-workers
#   fm-worker-pause.sh list
#
# A worker that asked the captain something and can do nothing until he
# answers stays warm: its endpoint, worktree and task record all remain. This
# home's worker cap (config/intake-spill `workers`, bin/fm-intake-spill.sh)
# counts the workers that are working, so firstmate records such a worker as
# paused, the count leaves it out, and the cap admits another worker in its
# place. Whether a worker is idle is firstmate's judgment, never inferred
# here: bin/fm-captain-hold.sh `hold --origin <worker-id> --pause-origin` is
# how it says so.
#
# This file is the single owner of the pause record, state/<worker-id>.paused-on:
# one line per captain call the worker waits on. A record counts only beside a
# state/<worker-id>.meta that is not a secondmate. Every change to a record,
# its Fleet Tasks mirror included, is made under state/.worker-pause.lock.
#
# `pause` adds the call to the worker's record and prints `paused: ...`. A
# worker with no worker record in this home is refused with exit 1.
#
# A paused worker is not steered: bin/fm-send.sh refuses a text send to one,
# so the only way back to work is `resume`, run before the steer. Under the
# lock it drops each recorded call that is no longer an open captain call
# (bin/fm-captain-hold.sh `open` exits 1) and then:
#   - while a recorded call is still open, or cannot be read, it keeps the
#     record, names those calls and exits 1; --force resumes all the same, for
#     a worker that goes on without those answers;
#   - at the cap it keeps the record, prints `queued: ...` and exits 75: the
#     worker stays paused and warm, and firstmate runs `resume` again when a
#     slot frees (a teardown, another pause);
#   - otherwise it removes the record and prints `resumed: ...`.
# The cap is read through bin/fm-intake-spill.sh, its owner; a home that
# declares none always admits, and a declaration that cannot be read queues,
# since the count the resume would be checked against is unknown. A worker
# with no record prints `resumed: ...` and exits 0. The cap is the placement
# threshold bin/fm-intake-spill.sh reports, which bin/fm-spawn.sh does not
# enforce on a fresh spawn, so only a resume is held to it here.
#
# bin/fm-teardown.sh removes a torn-down worker's record, and
# bin/fm-spawn.sh --relaunch removes a relaunched one's, because a relaunched
# worker works on its brief.
#
# `active-workers` prints this home's ordinary worker records (every
# state/*.meta that is not a secondmate, as bin/fm-afk-contract.sh
# live-workers counts them) that have no pause record. `list` prints
# `<worker-id> <call-id>[,<call-id>...]` per paused worker.
#
# FLEET TASKS. On a fleet-tasks home whose worker holds a claim
# (state/<id>.ft-claim, bin/fm-backlog-transition-lib.sh), `pause` and a
# `resume` that removed the record also tell the store through `tasks-axi
# pause` and `tasks-axi resume`, so the claim reads as paused there. The lease
# is not touched: bin/fm-ft-lease-renew.sh keeps renewing a paused claim, and
# one whose home died still lapses. The store takes its own mark off when the
# call is answered. The local record alone decides the slot, so a store that
# refuses or cannot be reached, a tasks-axi without the `pause` command, and a
# markdown home each leave the slot rule working; the first two say so on
# stderr. The claim generation is never printed.
#
# Exit: 0; 1 a refused pause or resume; 75 when `resume` is queued; 2 usage.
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

QUEUED_EXIT=75
LOCK="$STATE/.worker-pause.lock"
LOCK_HELD=0
# A store call is bounded, so a hung store never holds the lock for long.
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

# The calls a worker is paused on, one per line; nothing without a usable record.
record_calls() {  # <worker-id>
  local record call
  record=$(record_path "$1")
  [ -f "$record" ] && [ ! -L "$record" ] || return 0
  while IFS= read -r call || [ -n "$call" ]; do
    ! valid_id "$call" || printf '%s\n' "$call"
  done < "$record"
}

write_record() {  # <worker-id> <calls, one per line>
  local record tmp
  record=$(record_path "$1")
  tmp=$(mktemp "$record.tmp.XXXXXX" 2>/dev/null) || return 1
  if ! printf '%s\n' "$2" > "$tmp" || ! mv -f -- "$tmp" "$record"; then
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

# One pass over the task records, so a record removed meanwhile is either
# counted or not, never half of each.
active_workers() {
  local meta id active=0
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    [ "$(grep '^kind=' "$meta" 2>/dev/null | tail -1 | cut -d= -f2-)" != secondmate ] || continue
    id=${meta##*/}
    id=${id%.meta}
    [ -z "$(record_calls "$id")" ] || continue
    active=$((active + 1))
  done
  printf '%s\n' "$active"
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
  mkdir -p "$STATE" 2>/dev/null || return 1
  fm_lock_acquire_wait_max "$LOCK" 60 || return 1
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

command_pause() {
  local id=${1:-} call='' calls
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --on) shift; call=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  if ! valid_id "$id" || ! valid_id "$call" || [ "$id" = "$call" ]; then
    usage >&2
    exit 2
  fi
  if ! worker_record "$id"; then
    printf 'fm-worker-pause: %s has no worker record in this home, so nothing is paused\n' "$id" >&2
    exit 1
  fi
  lock_take || { printf 'fm-worker-pause: the pause lock %s is busy; %s keeps its worker slot\n' "$LOCK" "$id" >&2; exit 1; }
  calls=$(record_calls "$id")
  if ! printf '%s\n' "$calls" | grep -qxF -- "$call"; then
    calls="${calls:+$calls
}$call"
    if ! write_record "$id" "$calls"; then
      lock_drop
      printf 'fm-worker-pause: could not write the pause record for %s; it keeps its worker slot\n' "$id" >&2
      exit 1
    fi
  fi
  store_mirror pause "$id" "$call"
  lock_drop
  printf 'paused: %s waits on %s and holds no worker slot; run fm-worker-pause.sh resume %s before steering it on\n' "$id" "$call" "$id"
}

command_resume() {
  local id=${1:-} force=0 call rc open=''
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  case "${1:-}" in
    '') ;;
    --force) force=1; shift ;;
  esac
  if [ "$#" -ne 0 ] || ! valid_id "$id"; then
    usage >&2
    exit 2
  fi
  lock_take || { printf 'fm-worker-pause: the pause lock %s is busy; %s stays paused\n' "$LOCK" "$id" >&2; exit 1; }
  if [ -z "$(record_calls "$id")" ]; then
    lock_drop
    printf 'resumed: %s holds a worker slot (it was not paused)\n' "$id"
    return 0
  fi
  while IFS= read -r call; do
    [ -n "$call" ] || continue
    rc=0
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
      "$SCRIPT_DIR/fm-captain-hold.sh" open "$call" </dev/null >/dev/null 2>&1 || rc=$?
    # Only a call that reads as settled is dropped; one that cannot be read stays.
    [ "$rc" = 1 ] || open="${open:+$open
}$call"
  done <<EOF
$(record_calls "$id")
EOF
  if [ -n "$open" ] && [ "$force" = 0 ]; then
    write_record "$id" "$open" || true
    lock_drop
    printf 'fm-worker-pause: %s still waits on %s; it stays paused (--force resumes a worker that goes on without those answers)\n' \
      "$id" "$(printf '%s' "$open" | tr '\n' ' ')" >&2
    exit 1
  fi
  if ! admits_one_more; then
    [ -z "$open" ] || write_record "$id" "$open" || true
    lock_drop
    printf 'queued: %s stays paused: %s; run this again when a slot frees, and do not steer it on before\n' "$id" "$ADMIT_WHY"
    exit "$QUEUED_EXIT"
  fi
  rm -f -- "$(record_path "$id")"
  store_mirror resume "$id"
  lock_drop
  printf 'resumed: %s holds a worker slot; steer it on\n' "$id"
}

command_list() {
  local record id calls
  [ "$#" -eq 0 ] || { usage >&2; exit 2; }
  for record in "$STATE"/*.paused-on; do
    [ -f "$record" ] || continue
    id=${record##*/}
    id=${id%.paused-on}
    worker_record "$id" || continue
    calls=$(record_calls "$id" | tr '\n' ',')
    [ -n "$calls" ] || continue
    printf '%s %s\n' "$id" "${calls%,}"
  done
}

case "${1:-}" in
  pause) shift; command_pause "$@" ;;
  resume) shift; command_resume "$@" ;;
  active-workers) [ "$#" -eq 1 ] || { usage >&2; exit 2; }; active_workers ;;
  list) shift; command_list "$@" ;;
  *) usage >&2; exit 2 ;;
esac

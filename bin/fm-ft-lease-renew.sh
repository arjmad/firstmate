#!/usr/bin/env bash
# fm-ft-lease-renew.sh - keep this home's Fleet Tasks claims from lapsing.
#
# Usage: fm-ft-lease-renew.sh
#
# On a home whose tasks-axi backend resolves to fleet-tasks, renews every claim
# whose generation is kept in a state/<id>.ft-claim record, through
# `tasks-axi renew`, to a fresh lease of TASKS_AXI_FLEET_TASKS_LEASE_MINUTES
# from now. bin/fm-backlog-transition-lib.sh ("FLEET TASKS CLAIMS") owns the
# record, the lease length and why a lapsed lease matters: it reads as queued,
# so the row could be dispatched a second time. bin/fm-watch.sh runs this at
# every heartbeat, which comes at least every FM_HEARTBEAT_MAX seconds, well
# inside a one-day lease. The renewal runs without the task's meta lock, so a
# slow store never holds up a steer or a teardown waiting on it; the lock is
# taken, without waiting, only to retire a record, and only a record that
# still holds the generation the renewal used is retired, so a claim written
# or closed meanwhile is left as it is.
#
# A claim the store refuses as gone (lease_expired, not_claimed: released or
# reaped, or claim_generation_mismatch: claimed again under another
# generation) can never act again, so its record is retired and the task is
# reported: its row may read queued while its worker still runs. Any other
# failure (the store unreachable, a timeout, a refusal that may mean the wrong
# store or actor) keeps the record, since the close still needs it, and is
# reported for the next heartbeat. A markdown home, or one with no records, does nothing.
#
# Output: one `FT_LEASE: <id>: ...` line per claim that did not renew, and
# nothing when every claim renewed. The generation is never printed.
# Exit: 0, also when a claim did not renew; 2 usage.
set -u

case "${1:-}" in
  -h | --help | help) awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; exit 0 ;;
  '') ;;
  *) echo "fm-ft-lease-renew: unknown argument: $1 (see --help)" >&2; exit 2 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
# shellcheck source=bin/fm-wake-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"

[ -d "$STATE" ] || exit 0
root=$(fm_backlog_root "$DATA" 2>/dev/null) || exit 0
[ "$(fm_tasks_axi_backend "$root" 2>/dev/null)" = fleet-tasks ] || exit 0

# Each renewal is bounded on its own: a hung call is stopped after about twice
# this many seconds (the bound, then an equal kill grace), so a hung store costs
# the pass a couple of records inside the watcher's 60-second bound, and the
# records it did not reach are tried at the next heartbeat.
export FM_TASKS_AXI_TIMEOUT="${FM_TASKS_AXI_TIMEOUT:-10}"

LOCK=
LOCK_HELD=0
# shellcheck disable=SC2329 # EXIT trap owns cleanup.
renew_cleanup() {
  [ "$LOCK_HELD" = 0 ] || fm_lock_release "$LOCK" || true
}
trap renew_cleanup EXIT

for record in "$STATE"/*.ft-claim; do
  [ -f "$record" ] && [ ! -L "$record" ] || continue
  id=${record##*/}
  id=${id%.ft-claim}
  LOCK=$(fm_meta_lock_path "$STATE/$id.meta") || continue
  generation=$(fm_backlog_ft_claim_read "$STATE" "$id")
  if [ -z "$generation" ]; then
    :
  elif TASKS_AXI_FLEET_TASKS_CLAIM=$generation fm_backlog_mutate "$DATA" renew "$id"; then
    :
  else
    # Only a refusal that proves this claim gone retires it: a 404 counts only
    # as the store's own missing row, never a missing route or a proxy's 404.
    case "$FM_BACKLOG_TRANSITION_ERROR" in
      *"(409 lease_expired:"* | *"(409 not_claimed:"* | *"(409 claim_generation_mismatch:"* | *"(404 not_found: task not found"*)
        if fm_lock_try_acquire "$LOCK"; then
          LOCK_HELD=1
          fm_backlog_ft_claim_retire "$STATE" "$id" "$generation"
          fm_lock_release "$LOCK" || true
          LOCK_HELD=0
          printf 'FT_LEASE: %s: its Fleet Tasks claim is gone (%s); the record is retired, and its row may read queued while its worker runs\n' \
            "$id" "$FM_BACKLOG_TRANSITION_ERROR"
        fi
        ;;
      *)
        printf 'FT_LEASE: %s: the claim was not renewed (%s); the next heartbeat retries\n' \
          "$id" "$FM_BACKLOG_TRANSITION_ERROR"
        ;;
    esac
  fi
done
exit 0

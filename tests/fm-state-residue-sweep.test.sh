#!/usr/bin/env bash
# tests/fm-state-residue-sweep.test.sh - the locked-session-start retirement of
# the watcher's per-endpoint bookkeeping owned by bin/fm-state-residue-sweep.sh,
# and its seat among bin/fm-bootstrap.sh's MUTATING sweeps.
#
# The gap under test (evidence 2026-09-17): bin/fm-watch.sh keeps a family of
# marker files per supervised endpoint (.hash-<key>, .count-<key>, ...), the
# watcher only polls endpoints a current state/<id>.meta names, and nothing
# ever removed the markers of a pane that died without a teardown, so one home
# had accumulated 1,935 dotfiles for panes dead since 2026-08-25.
#
# The guarantees under test:
#   - An endpoint the backend positively reports missing has every one of its
#     marker files removed, and only those.
#   - A live endpoint's markers are kept even without a task record.
#   - An ambiguous or unreadable backend answer keeps the markers.
#   - Markers keyed by any current state/<id>.meta target are never queried.
#   - A home with no unprotected key on disk makes no backend call at all.
#   - A key that no candidate backend/session fits is kept untouched.
#   - The lossy key derivation cannot delete a live window's markers: a live
#     `fm-a.b` window covers the key `fm-a_b` shares with it.
#   - The scratch files of the Claude Stop auto-arm, the wake drain, and the
#     home-summary refresh rotate only once older than the documented age, and
#     never while fresh.
#   - The task-keyed records of a task nothing live references are retired;
#     a meta, status log, turn-ended file, inbox holding an unhandled steer, or
#     queued wake keeps them.
#   - A steer that only points at a handled process-event result is residue.
#   - A retired task's steering inbox and hooks directory are swept, and its
#     Herdr presentation journal once the workspace it names is proven gone.
#   - A watch-arm capture rotates by age only while no live watcher holds the
#     lock.
#   - A lock owner is retired only when old, unlinked, and its pid is dead,
#     including one that holds only stray links to its own lock's owners.
#   - The read-only session path (FM_BOOTSTRAP_DETECT_ONLY=1) runs no sweep.
#   - --dry-run reports the same verdicts and removes nothing.
#   - Silence when nothing was removed; one BOOTSTRAP_INFO line otherwise.
#   - One run asks at most the documented question budget and reports the
#     remainder as deferred, which the next run then finishes.
#   - The Herdr candidate: a pane_not_found pane and a positively stopped
#     server retire markers; a live pane and an unparseable snapshot keep them.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
fm_git_identity fmtest fmtest@example.com

TMP_ROOT=$(fm_test_tmproot fm-state-residue-sweep)
SWEEP="$ROOT/bin/fm-state-residue-sweep.sh"

# The twelve per-endpoint marker prefixes the watcher writes, as the sweep
# must know them. Kept here as the test's own expectation of the on-disk
# family, exercised through the script rather than read from it.
PREFIXES='.hash- .count- .stale- .stale-since- .wedge-escalations- .churn-since- .paused- .paused-rechecked- .paused-resurfaced- .writing-since- .writing-resurfaced- .waiting-resurfaced-'

# make_tmux <dir>: a tmux stub whose session inventory and per-window
# foreground process are driven by the fixture file FM_TEST_TMUX_WORLD:
#   windows=<space-separated names>   the `firstmate` session's live windows
#   inventory=ok|fail                 whether list-windows can be read at all
#   fg=<command>                      #{pane_current_command} of every window
make_tmux() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
world=${FM_TEST_TMUX_WORLD:?}
val() { sed -n "s/^$1=//p" "$world" | tail -1; }
printf '%s\n' "$*" >> "${FM_TEST_TMUX_CALLS:?}"
case "${1:-}" in
  list-windows)
    [ "$(val inventory)" = ok ] || { printf '%s\n' "permission denied" >&2; exit 1; }
    for w in $(val windows); do printf '%s\n' "$w"; done
    exit 0
    ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *pane_current_command*) printf '%s\n' "$(val fg)"; exit 0 ;;
        *pane_pid*) printf '%s\n' 4242; exit 0 ;;
      esac
    done
    printf '%s\n' firstmate
    exit 0
    ;;
  list-panes) printf '%s\n' "$(val fg)"; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  printf '%s\n' "$fakebin"
}

# new_home <name>: a scratch home whose config pins the tmux backend so the
# sweep's ambient candidate is deterministic wherever the suite runs.
new_home() {
  local name=$1 h
  h="$TMP_ROOT/$name/home"
  mkdir -p "$h/state" "$h/config"
  printf 'tmux\n' > "$h/config/backend"
  printf '%s\n' "$h"
}

seed_markers() {  # <home> <key>
  local home=$1 key=$2 p
  for p in $PREFIXES; do
    printf 'x' > "$home/state/$p$key"
  done
}

count_markers() {  # <home> <key>
  local home=$1 key=$2 p n=0
  for p in $PREFIXES; do
    [ -e "$home/state/$p$key" ] && n=$((n + 1))
  done
  printf '%s' "$n"
}

world() {  # <home> <windows> <inventory> <fg>
  local home=$1
  {
    printf 'windows=%s\n' "$2"
    printf 'inventory=%s\n' "$3"
    printf 'fg=%s\n' "$4"
  } > "$home/world"
}

run_sweep() {  # <fakebin> <home> [args...]
  local fb=$1 home=$2
  shift 2
  PATH="$fb:$BASE_PATH" TMUX='' HERDR_ENV='' FM_HOME="$home" \
    FM_PROCEVENT_CLAIM_ROOT="$home/claims" \
    FM_TEST_TMUX_WORLD="$home/world" FM_TEST_TMUX_CALLS="$home/calls" \
    "$SWEEP" "$@" 2>&1
}

test_gone_endpoint_swept_and_live_kept() {
  local home fb out
  home=$(new_home gone-live); fb=$(make_tmux "$TMP_ROOT/gone-live")
  seed_markers "$home" firstmate_fm-gone
  seed_markers "$home" firstmate_fm-live
  world "$home" "fm-live" ok claude

  out=$(run_sweep "$fb" "$home")

  [ "$(count_markers "$home" firstmate_fm-gone)" -eq 0 ] \
    || fail "a positively missing window should lose every marker: $(ls -a "$home/state")"
  [ "$(count_markers "$home" firstmate_fm-live)" -eq 12 ] \
    || fail "a live window must keep every marker: $(ls -a "$home/state")"
  assert_contains "$out" "BOOTSTRAP_INFO: state residue sweep: removed 12 watcher record(s) for 1 gone endpoint(s)" \
    "the summary line should count what was removed"
  assert_contains "$out" "1 probed and still running" "the summary line should count the live endpoint that was kept"
  assert_contains "$out" "not fleet liveness; bin/fm-fleet-view.sh shows which panes are live" \
    "the summary line must not read as a fleet liveness count"
  pass "sweep: a gone endpoint's markers are removed while a live endpoint's are kept"
}

test_live_without_record_never_queried_past_inventory() {
  local home fb out
  home=$(new_home live-only); fb=$(make_tmux "$TMP_ROOT/live-only")
  seed_markers "$home" firstmate_fm-live
  world "$home" "fm-live" ok claude

  out=$(run_sweep "$fb" "$home")

  [ -z "$out" ] || fail "nothing removed must print nothing, got: $out"
  [ "$(count_markers "$home" firstmate_fm-live)" -eq 12 ] || fail "a live endpoint lost markers"
  assert_not_contains "$(cat "$home/calls" 2>/dev/null)" "pane_current_command" \
    "an endpoint present in the live inventory is settled by that inventory, not a per-window probe"
  pass "sweep: a live endpoint is kept from the inventory alone and the run stays silent"
}

test_ambiguous_and_unreadable_kept() {
  local home fb out
  home=$(new_home ambiguous); fb=$(make_tmux "$TMP_ROOT/ambiguous")
  seed_markers "$home" firstmate_fm-node
  # The window exists and its foreground is a node process the classifier
  # cannot attribute: ambiguous, never gone.
  world "$home" "fm-node" ok node
  out=$(run_sweep "$fb" "$home")
  [ -z "$out" ] || fail "an ambiguous endpoint must not be reported as removed: $out"
  [ "$(count_markers "$home" firstmate_fm-node)" -eq 12 ] || fail "an ambiguous endpoint lost markers"

  home=$(new_home unreadable); fb=$(make_tmux "$TMP_ROOT/unreadable")
  seed_markers "$home" firstmate_fm-gone
  world "$home" "" fail zsh
  out=$(run_sweep "$fb" "$home")
  [ -z "$out" ] || fail "an unreadable inventory must remove nothing: $out"
  [ "$(count_markers "$home" firstmate_fm-gone)" -eq 12 ] \
    || fail "an unreadable inventory must keep every marker: $(ls -a "$home/state")"
  pass "sweep: ambiguous and unreadable backend answers keep the markers"
}

test_meta_referenced_endpoint_never_touched() {
  local home fb out
  home=$(new_home meta); fb=$(make_tmux "$TMP_ROOT/meta")
  seed_markers "$home" firstmate_fm-held
  printf 'window=firstmate:fm-held\nkind=ship\nharness=claude\n' > "$home/state/held.meta"
  # The backend would call this window gone; the task record outranks it.
  world "$home" "" ok zsh

  out=$(run_sweep "$fb" "$home")

  [ -z "$out" ] || fail "a task-record endpoint must not be swept: $out"
  [ "$(count_markers "$home" firstmate_fm-held)" -eq 12 ] || fail "a task-record endpoint lost markers"
  assert_not_contains "$(cat "$home/calls" 2>/dev/null)" "pane_current_command" \
    "a task-record endpoint must never be probed"
  pass "sweep: an endpoint named in a current task record is never queried or touched"
}

test_no_unprotected_key_means_no_backend_call() {
  local home fb out
  # Nothing on disk: the backend must not be asked for an inventory, let alone
  # a window (tests/fm-secondmate-sync.test.sh drives bootstrap in a home like
  # this and asserts its scripted tmux was never invoked).
  home=$(new_home quiet); fb=$(make_tmux "$TMP_ROOT/quiet")
  world "$home" "" ok zsh
  out=$(run_sweep "$fb" "$home")
  [ -z "$out" ] || fail "an empty home must print nothing: $out"
  [ ! -e "$home/calls" ] || fail "an empty home must make no backend call: $(cat "$home/calls")"

  # Only task-record-protected markers on disk: still no backend call.
  home=$(new_home quiet-meta); fb=$(make_tmux "$TMP_ROOT/quiet-meta")
  seed_markers "$home" firstmate_fm-held
  printf 'window=firstmate:fm-held\nkind=ship\nharness=claude\n' > "$home/state/held.meta"
  world "$home" "" ok zsh
  out=$(run_sweep "$fb" "$home")
  [ -z "$out" ] || fail "a home with only protected markers must print nothing: $out"
  [ ! -e "$home/calls" ] || fail "protected-only markers must make no backend call: $(cat "$home/calls")"
  [ "$(count_markers "$home" firstmate_fm-held)" -eq 12 ] || fail "protected markers lost"
  pass "sweep: no backend is touched unless an unprotected key is on disk"
}

test_unmatched_key_kept() {
  local home fb out
  home=$(new_home unmatched); fb=$(make_tmux "$TMP_ROOT/unmatched")
  seed_markers "$home" default_wGJ_p2
  seed_markers "$home" remote_sm1
  seed_markers "$home" other_fm-x
  world "$home" "" ok zsh

  out=$(run_sweep "$fb" "$home")

  [ -z "$out" ] || fail "keys no candidate fits must remove nothing: $out"
  [ "$(count_markers "$home" default_wGJ_p2)" -eq 12 ] || fail "a herdr-shaped key lost markers in a tmux-only home"
  [ "$(count_markers "$home" remote_sm1)" -eq 12 ] || fail "a remote route key lost markers"
  [ "$(count_markers "$home" other_fm-x)" -eq 12 ] || fail "a key for an unknown session lost markers"
  pass "sweep: keys matching no candidate backend or session are left alone"
}

test_lossy_key_covered_by_live_window() {
  local home fb out
  home=$(new_home lossy); fb=$(make_tmux "$TMP_ROOT/lossy")
  # The live window fm-a.b and the key fm-a_b share one marker key; the
  # reconstructed target firstmate:fm-a_b is absent from the inventory, so a
  # sweep that trusted reconstruction alone would delete a live window's markers.
  seed_markers "$home" firstmate_fm-a_b
  world "$home" "fm-a.b" ok claude

  out=$(run_sweep "$fb" "$home")

  [ -z "$out" ] || fail "a key shared with a live window must not be swept: $out"
  [ "$(count_markers "$home" firstmate_fm-a_b)" -eq 12 ] || fail "the live window's shared key lost markers"
  pass "sweep: the lossy key derivation cannot retire a live window's markers"
}

test_scratch_rotation_by_age() {
  local home fb out now
  home=$(new_home scratch); fb=$(make_tmux "$TMP_ROOT/scratch")
  world "$home" "" ok zsh
  now=$(date +%s)
  printf 'old\n' > "$home/state/.claude-autoarm-output.OLD001"
  printf 'old\n' > "$home/state/.wake-rows.consume.OLD002"
  printf 'fresh\n' > "$home/state/.claude-autoarm-output.NEW001"
  printf 'fresh\n' > "$home/state/.wake-rows.consume.NEW002"
  printf 'edge\n' > "$home/state/.claude-autoarm-output.EDGE01"
  fm_touch_epoch $((now - 8 * 86400)) "$home/state/.claude-autoarm-output.OLD001" "$home/state/.wake-rows.consume.OLD002"
  fm_touch_epoch $((now - 6 * 86400)) "$home/state/.claude-autoarm-output.EDGE01"

  out=$(run_sweep "$fb" "$home")

  [ ! -e "$home/state/.claude-autoarm-output.OLD001" ] || fail "an 8-day-old auto-arm capture should rotate"
  [ ! -e "$home/state/.wake-rows.consume.OLD002" ] || fail "an 8-day-old drain staging file should rotate"
  [ -e "$home/state/.claude-autoarm-output.NEW001" ] || fail "a fresh auto-arm capture must survive"
  [ -e "$home/state/.wake-rows.consume.NEW002" ] || fail "a fresh drain staging file must survive"
  [ -e "$home/state/.claude-autoarm-output.EDGE01" ] || fail "a 6-day-old capture is inside the 7-day window and must survive"
  assert_contains "$out" "0 gone endpoint(s) and 2 stale scratch file(s)" \
    "the summary line should count the rotated scratch files"
  pass "sweep: scratch files rotate only past the documented age"
}

test_dry_run_reports_and_removes_nothing() {
  local home fb out now
  home=$(new_home dry); fb=$(make_tmux "$TMP_ROOT/dry")
  seed_markers "$home" firstmate_fm-gone
  world "$home" "" ok zsh
  now=$(date +%s)
  printf 'old\n' > "$home/state/.claude-autoarm-output.OLD001"
  fm_touch_epoch $((now - 30 * 86400)) "$home/state/.claude-autoarm-output.OLD001"

  out=$(run_sweep "$fb" "$home" --dry-run)

  assert_contains "$out" "would retire 12 record(s) for tmux endpoint firstmate:fm-gone (missing)" \
    "dry run should name the endpoint it would retire"
  assert_contains "$out" "would rotate .claude-autoarm-output.OLD001" "dry run should name the scratch file it would rotate"
  assert_contains "$out" "BOOTSTRAP_INFO: state residue sweep: would remove 12 watcher record(s) for 1 gone endpoint(s) and 1 stale scratch file(s)" \
    "dry run should print the would-remove summary"
  [ "$(count_markers "$home" firstmate_fm-gone)" -eq 12 ] || fail "dry run removed markers"
  [ -e "$home/state/.claude-autoarm-output.OLD001" ] || fail "dry run removed a scratch file"

  out=$(run_sweep "$fb" "$home" --bogus)
  assert_contains "$out" "usage: fm-state-residue-sweep.sh [--dry-run | --heartbeat]" "an unknown flag should print usage"
  pass "sweep: --dry-run reports every verdict and removes nothing"
}

test_only_marker_family_files_are_touched() {
  local home fb out
  home=$(new_home family); fb=$(make_tmux "$TMP_ROOT/family")
  seed_markers "$home" firstmate_fm-gone
  # Task-keyed records whose task still has a status log, and unrelated
  # dotfiles that share a key-looking suffix, stay.
  printf 'x' > "$home/state/.seen-firstmate_fm-gone"
  printf 'x' > "$home/state/.hb-surfaced-firstmate_fm-gone"
  printf 'x' > "$home/state/firstmate_fm-gone.status"
  printf 'x' > "$home/state/.subsuper-stale-firstmate_fm-gone"
  printf 'x' > "$home/state/.last-watcher-beat"
  printf 'x' > "$home/state/gone.status"
  world "$home" "" ok zsh

  out=$(run_sweep "$fb" "$home")

  assert_contains "$out" "removed 12 watcher record(s) for 1 gone endpoint(s)" "the endpoint should be swept"
  for f in .seen-firstmate_fm-gone .hb-surfaced-firstmate_fm-gone .subsuper-stale-firstmate_fm-gone .last-watcher-beat gone.status; do
    [ -e "$home/state/$f" ] || fail "$f is outside the per-endpoint family and must survive"
  done
  pass "sweep: only the twelve per-endpoint marker files are ever removed"
}

test_query_budget_defers_the_remainder() {
  local home fb out i
  home=$(new_home budget); fb=$(make_tmux "$TMP_ROOT/budget")
  # 202 gone windows against the documented 200-question budget: only .hash-
  # markers, so the removed-record count equals the endpoint count.
  i=0
  while [ "$i" -lt 202 ]; do
    printf 'x' > "$home/state/.hash-firstmate_fm-gone$i"
    i=$((i + 1))
  done
  world "$home" "" ok zsh

  out=$(run_sweep "$fb" "$home")

  assert_contains "$out" "removed 200 watcher record(s) for 200 gone endpoint(s)" "the budget bounds one run's questions: $out"
  assert_contains "$out" "2 deferred to the next sweep" "the remainder should be reported as deferred: $out"
  [ "$(find "$home/state" -name '.hash-firstmate_fm-gone*' | wc -l | tr -d ' ')" -eq 2 ] \
    || fail "exactly the deferred keys should remain"

  out=$(run_sweep "$fb" "$home")
  assert_contains "$out" "removed 2 watcher record(s) for 2 gone endpoint(s)" "the next run should finish the remainder: $out"
  assert_not_contains "$out" "deferred" "nothing should be deferred once under budget"
  pass "sweep: the per-run question budget defers the remainder to the next run"
}

# --- herdr candidate ---------------------------------------------------------

# make_herdr <dir>: a herdr CLI stub driven by the fixture file
# FM_TEST_HERDR_WORLD:
#   server=running|stopped|garbled   `status --json` and whether `api snapshot` answers
#   panes=<space-separated pane ids>   live panes in the session
#   fg=<process name>        the foreground process of every live pane
# procevent_marker <home> <queue-key>: the watcher's surfaced marker for one
# process-event wake, named the way bin/fm-watch.sh names it.
procevent_marker() {
  printf '%s/state/.seen-procevent-%s' "$1" "$(printf '%s' "$2" | LC_ALL=C od -An -tx1 | tr -d ' \n')"
}

seed_task_records() {  # <home> <task-id>
  local state="$1/state" id=$2 folded
  folded=$(printf '%s' "$id" | tr '.:/' '___')
  printf '0:0\n' > "$state/.seen-${folded}_status"
  printf '0:0\n' > "$state/.seen-${folded}_turn-ended"
  printf '0\n' > "$state/.hb-surfaced-$folded"
  printf 'fm-branch-outcome-index-v1\t1\t0\t-\n' > "$state/.$id.branch-outcome-index"
}

count_task_records() {  # <home> <task-id>
  local state="$1/state" id=$2 folded f n=0
  folded=$(printf '%s' "$id" | tr '.:/' '___')
  for f in ".seen-${folded}_status" ".seen-${folded}_turn-ended" ".hb-surfaced-$folded" ".$id.branch-outcome-index"; do
    [ -e "$state/$f" ] && n=$((n + 1))
  done
  printf '%s' "$n"
}

test_retired_task_records_swept_and_referenced_kept() {
  local home fb out state now id
  home=$(new_home task-records); fb=$(make_tmux "$TMP_ROOT/task-records")
  state="$home/state"
  world "$home" "" ok zsh
  now=$(date +%s)
  for id in live.one held ending queued bare gone.task procevent-x; do seed_task_records "$home" "$id"; done
  printf 'window=firstmate:fm-live.one\nkind=ship\n' > "$state/live.one.meta"
  printf 'needs-decision [at=1]: pick one\n' > "$state/held.status"
  # A live task whose id starts like the watcher's process-event marker.
  printf 'working [at=1]: on it\n' > "$state/procevent-x.status"
  : > "$state/ending.turn-ended"
  printf '%s\t1\tsignal\t%s\tqueued status\n' "$now" "$state/queued.status" > "$state/.wake-queue"
  printf '%s\t3\tsignal\tbare\tqueued by bare id\n' "$now" >> "$state/.wake-queue"
  printf '%s\n' 1 > "$state/.branch-outcome-index-ready"
  # Process-event markers: one still queued, one whose source is registered, one
  # whose capture is unacknowledged, and one with nothing left behind it.
  printf '%s\t2\tcheck\tprocevent:lavish-q:1\tqueued result\n' "$now" >> "$state/.wake-queue"
  mkdir -p "$state/procevent" "$state/procevent-inbox"
  printf 'adapter=lavish\n' > "$state/procevent/lavish-r.source"
  printf 'x\n' > "$state/procevent-inbox/lavish-u.1.result"
  for id in q r u g; do : > "$(procevent_marker "$home" "procevent:lavish-$id:1")"; done

  out=$(run_sweep "$fb" "$home" --dry-run)
  [ "$(count_task_records "$home" gone.task)" -eq 4 ] || fail "--dry-run removed a retired task's records"
  assert_contains "$out" "would retire retired-task record .hb-surfaced-gone_task" \
    "--dry-run should list each retired-task record it would remove: $out"

  out=$(run_sweep "$fb" "$home")
  [ "$(count_task_records "$home" gone.task)" -eq 0 ] \
    || fail "a task nothing references should lose every task-keyed record: $(ls -a "$state")"
  for id in live.one held ending queued bare procevent-x; do
    [ "$(count_task_records "$home" "$id")" -eq 4 ] \
      || fail "task $id is still referenced and must keep its records: $(ls -a "$state")"
  done
  [ -e "$state/.branch-outcome-index-ready" ] || fail "the outcome ready marker is not a task record"
  for id in q r u; do
    [ -e "$(procevent_marker "$home" "procevent:lavish-$id:1")" ] \
      || fail "the process-event marker for lavish-$id is still referenced and must survive"
  done
  [ ! -e "$(procevent_marker "$home" "procevent:lavish-g:1")" ] \
    || fail "a process-event marker with nothing behind it should be retired"
  assert_contains "$out" "5 retired-task record(s)" "the summary line should count retired-task records: $out"
  pass "sweep: records of tasks nothing references are retired, referenced ones kept"
}

# hold_task_set_lock <home> <ready-file>: hold the home's task-set lock from a
# live background process, the way a spawn publishing a task does; prints its pid.
hold_task_set_lock() {
  local lock="$1/state/.task-set.lock" ready=$2 i=0
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    fm_lock_set_role "$lock" task-spawn || exit 1
    trap 'fm_lock_release "$lock"' EXIT
    : > "$ready"
    sleep 30
  ) >/dev/null 2>&1 &
  while [ ! -e "$ready" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$ready" ] || fail "the test could not take the task-set lock"
  printf '%s\n' "$!"
}

# A mid-session sweep must not retire the state of a task a spawn is still
# publishing, so the task-keyed pass waits its turn behind the task-set lock.
test_task_records_kept_while_the_task_set_is_locked() {
  local home fb out state holder now
  home=$(new_home task-set-locked); fb=$(make_tmux "$TMP_ROOT/task-set-locked")
  state="$home/state"
  world "$home" "" ok zsh
  now=$(date +%s)
  seed_task_records "$home" being.spawned
  seed_task_state "$home" being.spawned
  printf 'old\n' > "$state/.wake-rows.consume.OLD003"
  fm_touch_epoch $((now - 8 * 86400)) "$state/.wake-rows.consume.OLD003"
  holder=$(hold_task_set_lock "$home" "$TMP_ROOT/task-set-locked/ready")

  out=$(run_sweep "$fb" "$home")
  [ "$(count_task_records "$home" being.spawned)" -eq 4 ] && [ -d "$state/being.spawned.inbox" ] \
    || { kill "$holder" 2>/dev/null; fail "a sweep removed task state while a spawn held the task set: $(ls -a "$state")"; }
  [ ! -e "$state/.wake-rows.consume.OLD003" ] \
    || { kill "$holder" 2>/dev/null; fail "a held task set must not stop the rest of the sweep"; }
  assert_contains "$out" "task set is locked" "the sweep should say why it kept task-keyed records: $out"
  kill "$holder" 2>/dev/null
  wait "$holder" 2>/dev/null

  run_sweep "$fb" "$home" >/dev/null
  [ "$(count_task_records "$home" being.spawned)" -eq 0 ] && [ ! -e "$state/being.spawned.inbox" ] \
    || fail "the next sweep should retire the task state once the task set is free: $(ls -a "$state")"
  pass "sweep: task-keyed records wait behind a held task-set lock; everything else still sweeps"
}

# A spawn or forced teardown refuses another holder of the task set at once,
# but waits out the brief holds of the sweep and of the data retention run, so
# neither ever fails a spawn.
test_task_set_acquire_waits_out_only_the_background_runs() {
  local dir lock ready holder rc i role
  dir="$TMP_ROOT/task-set-acquire"; mkdir -p "$dir/state"
  lock="$dir/state/.task-set.lock"; ready="$dir/ready"
  for role in residue-sweep data-retention; do
    rm -f "$ready"
    (
      # shellcheck source=/dev/null
      . "$ROOT/bin/fm-wake-lib.sh"
      fm_lock_try_acquire "$lock" || exit 1
      : > "$ready"
      # A holder names itself just after it takes the lock.
      sleep 0.3
      fm_lock_set_role "$lock" "$role" || exit 1
      sleep 1
      fm_lock_release "$lock"
    ) >/dev/null 2>&1 &
    holder=$!
    i=0
    while [ ! -e "$ready" ] && [ "$i" -lt 100 ]; do
      sleep 0.1
      i=$((i + 1))
    done
    [ -e "$ready" ] || fail "the test could not hold the task-set lock as $role"
    rc=0
    bash -c '. "$1/bin/fm-wake-lib.sh"; fm_task_set_lock_try_acquire "$2" && fm_lock_release "$2"' _ "$ROOT" "$lock" || rc=$?
    wait "$holder" 2>/dev/null
    [ "$rc" -eq 0 ] || fail "a spawn's task-set acquire should wait out the $role hold"
  done

  # The sweep can release between a refused take and the read of its role,
  # which then finds no lock at all; this pins that interleaving.
  rm -f "$ready" "$dir/released"
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    fm_lock_set_role "$lock" residue-sweep || exit 1
    : > "$ready"
    i=0
    while [ ! -e "$dir/released" ] && [ "$i" -lt 200 ]; do
      sleep 0.05
      i=$((i + 1))
    done
    fm_lock_release "$lock"
  ) >/dev/null 2>&1 &
  holder=$!
  i=0
  while [ ! -e "$ready" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$ready" ] || fail "the test could not hold the task-set lock as the residue sweep"
  rc=0
  bash -c '. "$1/bin/fm-wake-lib.sh"
    lock=$2 released=$3
    eval "fm_test_real_$(declare -f fm_lock_try_acquire)"
    fm_lock_try_acquire() {
      fm_test_real_fm_lock_try_acquire "$@" && return 0
      if [ ! -e "$released" ]; then
        : > "$released"
        while [ -L "$lock" ] || [ -e "$lock" ]; do sleep 0.01; done
      fi
      return 1
    }
    fm_task_set_lock_try_acquire "$lock" && fm_lock_release "$lock"' _ "$ROOT" "$lock" "$dir/released" || rc=$?
  wait "$holder" 2>/dev/null
  [ "$rc" -eq 0 ] || fail "a spawn's task-set acquire must take the lock the residue sweep released after a refused take"

  # A take that fails with no holder, as in a state directory a teardown
  # removed, refuses at once rather than waiting out the minute.
  rc=0
  SECONDS=0
  bash -c '. "$1/bin/fm-wake-lib.sh"; fm_task_set_lock_try_acquire "$2"' _ "$ROOT" "$dir/removed-state/.task-set.lock" || rc=$?
  [ "$rc" -ne 0 ] || fail "a spawn's task-set acquire must refuse a lock it cannot create"
  [ "$SECONDS" -lt 5 ] || fail "a spawn's task-set acquire must refuse a lock it cannot create without waiting"

  rm -f "$ready"
  holder=$(hold_task_set_lock "$dir" "$ready")
  rc=0
  SECONDS=0
  bash -c '. "$1/bin/fm-wake-lib.sh"; fm_task_set_lock_try_acquire "$2"' _ "$ROOT" "$lock" || rc=$?
  kill "$holder" 2>/dev/null
  wait "$holder" 2>/dev/null
  [ "$rc" -ne 0 ] || fail "a spawn's task-set acquire must refuse another spawn's hold"
  [ "$SECONDS" -lt 5 ] || fail "a spawn's task-set acquire must refuse another spawn's hold without waiting"

  # A spawn that takes the lock during the wait is refused as soon as its role
  # says so, not after the full wait.
  rm -f "$ready"
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    fm_lock_set_role "$lock" residue-sweep || exit 1
    : > "$ready"
    sleep 1
    fm_lock_set_role "$lock" task-spawn || exit 1
    sleep 20
    fm_lock_release "$lock"
  ) >/dev/null 2>&1 &
  holder=$!
  i=0
  while [ ! -e "$ready" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$ready" ] || fail "the test could not hold the task-set lock as the residue sweep"
  rc=0
  SECONDS=0
  bash -c '. "$1/bin/fm-wake-lib.sh"; fm_task_set_lock_try_acquire "$2"' _ "$ROOT" "$lock" || rc=$?
  kill "$holder" 2>/dev/null
  wait "$holder" 2>/dev/null
  [ "$rc" -ne 0 ] || fail "a spawn's task-set acquire must refuse a spawn that took the lock during its wait"
  [ "$SECONDS" -lt 10 ] || fail "a spawn's task-set acquire must refuse as soon as the holder is a spawn, not after its full wait"
  pass "task-set lock: a spawn waits out the residue sweep's and data retention's holds and refuses any other"
}

# The watcher's heartbeat asks for a sweep often, so --heartbeat runs at most
# once an hour, counting the session-start sweep.
test_heartbeat_mode_runs_at_most_hourly() {
  local home fb out state now
  home=$(new_home heartbeat-mode); fb=$(make_tmux "$TMP_ROOT/heartbeat-mode")
  state="$home/state"
  world "$home" "" ok zsh
  now=$(date +%s)
  seed_task_records "$home" first.gone

  out=$(run_sweep "$fb" "$home" --heartbeat)
  [ "$(count_task_records "$home" first.gone)" -eq 0 ] \
    || fail "a heartbeat with no earlier sweep on record should sweep: $out"

  seed_task_records "$home" second.gone
  out=$(run_sweep "$fb" "$home" --heartbeat)
  [ "$(count_task_records "$home" second.gone)" -eq 4 ] \
    || fail "a heartbeat inside the hour after a sweep should do nothing: $out"
  [ -z "$out" ] || fail "a throttled heartbeat sweep should be silent: $out"

  fm_touch_epoch $((now - 3601)) "$state/.residue-sweep-last"
  run_sweep "$fb" "$home" --heartbeat >/dev/null
  [ "$(count_task_records "$home" second.gone)" -eq 0 ] \
    || fail "a heartbeat over an hour after the last sweep should sweep again"

  seed_task_records "$home" third.gone
  run_sweep "$fb" "$home" >/dev/null
  [ "$(count_task_records "$home" third.gone)" -eq 0 ] || fail "the session-start sweep is never throttled"
  seed_task_records "$home" fourth.gone
  run_sweep "$fb" "$home" --heartbeat >/dev/null
  [ "$(count_task_records "$home" fourth.gone)" -eq 4 ] \
    || fail "a session-start sweep should count toward the hourly heartbeat throttle"
  pass "sweep: --heartbeat runs at most once an hour after any sweep"
}

# A sweep that cannot name every live task's records removes none of them.
test_task_records_kept_when_live_names_are_unknown() {
  local home fb out state
  home=$(new_home task-records-closed); fb=$(make_tmux "$TMP_ROOT/task-records-closed")
  state="$home/state"
  world "$home" "" ok zsh
  seed_task_records "$home" gone.task
  # A wake queue the sweep cannot read may name any task.
  printf 'x\n' > "$state/.wake-queue"
  chmod 000 "$state/.wake-queue"
  out=$(run_sweep "$fb" "$home")
  chmod 600 "$state/.wake-queue"
  [ "$(count_task_records "$home" gone.task)" -eq 4 ] \
    || fail "an incomplete live set still let the sweep remove task-keyed records: $(ls -a "$state")"
  assert_contains "$out" "kept all task-keyed records" "the sweep should say why it removed nothing: $out"
  pass "sweep: an incomplete live set keeps every task-keyed record"
}

test_dead_lock_owners_swept_and_live_kept() {
  local home fb out state old dead
  home=$(new_home lock-owners); fb=$(make_tmux "$TMP_ROOT/lock-owners")
  state="$home/state"
  world "$home" "" ok zsh
  old=$(( $(date +%s) - 2 * 3600 ))
  sleep 0 & dead=$!; wait "$dead"
  for o in .gone.lock.owner.AAAAAA .held.lock.owner.BBBBBB .young.lock.owner.CCCCCC \
    .alive.lock.owner.DDDDDD .odd.lock.owner.EEEEEE .stolen.lock.owner.FFFFFF; do
    mkdir "$state/$o"
    printf '%s\n' "$dead" > "$state/$o/pid"
  done
  printf '%s\n' "$$" > "$state/.alive.lock.owner.DDDDDD/pid"
  printf '%s\n' "$$" > "$state/.held.lock.owner.BBBBBB/pid"
  printf 'x\n' > "$state/.odd.lock.owner.EEEEEE/unknown"
  ln -s "$state/.held.lock.owner.BBBBBB" "$state/.held.lock"
  ln -s "$state/.stolen.lock.owner.FFFFFF" "$state/.stolen.lock.steal"
  for o in .gone.lock.owner.AAAAAA .held.lock.owner.BBBBBB .alive.lock.owner.DDDDDD \
    .odd.lock.owner.EEEEEE .stolen.lock.owner.FFFFFF; do
    fm_touch_epoch "$old" "$state/$o"
  done

  out=$(run_sweep "$fb" "$home" --dry-run)
  assert_contains "$out" "would retire dead lock owner .gone.lock.owner.AAAAAA" \
    "--dry-run should list the owner it would retire: $out"
  assert_not_contains "$out" "would retire dead lock owner .odd.lock.owner.EEEEEE" \
    "--dry-run must not promise to retire an owner the real run keeps: $out"
  assert_contains "$out" "kept lock owner .odd.lock.owner.EEEEEE" \
    "--dry-run should report the owner it keeps: $out"
  [ -d "$state/.gone.lock.owner.AAAAAA" ] || fail "--dry-run removed a lock owner"

  out=$(run_sweep "$fb" "$home")

  [ ! -e "$state/.gone.lock.owner.AAAAAA" ] || fail "an old unlinked owner of a dead pid should be retired"
  [ -d "$state/.held.lock.owner.BBBBBB" ] || fail "the owner a lock points at must survive"
  [ -d "$state/.young.lock.owner.CCCCCC" ] || fail "a young owner may be mid-acquire and must survive"
  [ -d "$state/.alive.lock.owner.DDDDDD" ] || fail "an owner whose pid runs must survive"
  [ -e "$state/.odd.lock.owner.EEEEEE/unknown" ] || fail "an owner holding foreign files must survive intact"
  [ -d "$state/.stolen.lock.owner.FFFFFF" ] || fail "the owner a steal record points at must survive"
  assert_contains "$out" "1 dead lock owner(s)" "the summary line should count retired lock owners: $out"
  pass "sweep: only old, unlinked lock owners of dead processes are retired"
}

test_stray_owner_links_retired_and_live_kept() {
  # A contender's link creation once followed the lock link into the winner's
  # owner directory and left a link to its own owner there, so the winner's
  # release emptied the directory of its own files but could not remove it.
  local home fb out state old o
  home=$(new_home stray-links); fb=$(make_tmux "$TMP_ROOT/stray-links")
  state="$home/state"
  world "$home" "" ok zsh
  old=$(( $(date +%s) - 2 * 3600 ))
  for o in .race.lock.owner.AAAAAA .race.lock.owner.BBBBBB .live.lock.owner.CCCCCC \
    .other.lock.owner.DDDDDD; do
    mkdir "$state/$o"
  done
  ln -s "$state/.race.lock.owner.XXXXX1" "$state/.race.lock.owner.AAAAAA/.race.lock.owner.XXXXX1"
  ln -s "$state/.race.lock.owner.XXXXX2" "$state/.race.lock.owner.BBBBBB/.race.lock.owner.XXXXX2"
  ln -s "$state/.race.lock.owner.XXXXX3" "$state/.race.lock.owner.BBBBBB/.race.lock.owner.XXXXX3"
  ln -s "$state/.live.lock.owner.XXXXX4" "$state/.live.lock.owner.CCCCCC/.live.lock.owner.XXXXX4"
  ln -s "$state/.live.lock.owner.CCCCCC" "$state/.live.lock"
  ln -s /etc "$state/.other.lock.owner.DDDDDD/.other.lock.owner.XXXXX5"
  for o in .race.lock.owner.AAAAAA .race.lock.owner.BBBBBB .live.lock.owner.CCCCCC \
    .other.lock.owner.DDDDDD; do
    fm_touch_epoch "$old" "$state/$o"
  done

  out=$(run_sweep "$fb" "$home" --dry-run)
  assert_contains "$out" "would retire dead lock owner .race.lock.owner.AAAAAA" \
    "--dry-run should list an owner whose only entry is a stray owner link: $out"
  assert_contains "$out" "would retire dead lock owner .race.lock.owner.BBBBBB" \
    "--dry-run should list an owner holding several stray owner links: $out"
  [ -L "$state/.race.lock.owner.AAAAAA/.race.lock.owner.XXXXX1" ] || fail "--dry-run removed a stray owner link"

  out=$(run_sweep "$fb" "$home")

  [ ! -e "$state/.race.lock.owner.AAAAAA" ] || fail "an owner holding only a stray owner link should be retired"
  [ ! -e "$state/.race.lock.owner.BBBBBB" ] || fail "an owner holding only stray owner links should be retired"
  [ -L "$state/.live.lock.owner.CCCCCC/.live.lock.owner.XXXXX4" ] \
    || fail "the owner a lock points at must keep its entries"
  [ -L "$state/.other.lock.owner.DDDDDD/.other.lock.owner.XXXXX5" ] \
    || fail "a link that does not name its own owner directory is not a stray owner link"
  assert_contains "$out" "kept lock owner .other.lock.owner.DDDDDD" \
    "the sweep should report the owner it keeps: $out"
  assert_contains "$out" "2 dead lock owner(s)" "the summary line should count retired lock owners: $out"
  pass "sweep: an owner holding only stray owner links is retired and a live one is kept"
}

test_home_summary_scratch_rotates_by_age() {
  local home fb now
  home=$(new_home summary-scratch); fb=$(make_tmux "$TMP_ROOT/summary-scratch")
  world "$home" "" ok zsh
  now=$(date +%s)
  printf '{}\n' > "$home/state/.home-summary.json.OLD001"
  printf 'err\n' > "$home/state/.home-summary-error.OLD002"
  printf '{}\n' > "$home/state/.home-summary.json.NEW001"
  printf '{}\n' > "$home/state/home-summary.json"
  printf 'log\n' > "$home/state/.home-summary-refresh.log"
  fm_touch_epoch $((now - 8 * 86400)) "$home/state/.home-summary.json.OLD001" \
    "$home/state/.home-summary-error.OLD002" "$home/state/home-summary.json" "$home/state/.home-summary-refresh.log"

  run_sweep "$fb" "$home" >/dev/null

  [ ! -e "$home/state/.home-summary.json.OLD001" ] || fail "an orphaned summary staging file should rotate"
  [ ! -e "$home/state/.home-summary-error.OLD002" ] || fail "an orphaned summary diagnostic file should rotate"
  [ -e "$home/state/.home-summary.json.NEW001" ] || fail "a fresh summary staging file must survive"
  [ -e "$home/state/home-summary.json" ] || fail "the published ledger is not scratch"
  [ -e "$home/state/.home-summary-refresh.log" ] || fail "the refresh failure log is not scratch"
  pass "sweep: orphaned home-summary scratch rotates by age, the ledger and log stay"
}

test_watch_arm_scratch_rotates_unless_a_watcher_runs() {
  local home fb now live
  home=$(new_home watch-arm-scratch); fb=$(make_tmux "$TMP_ROOT/watch-arm-scratch")
  world "$home" "" ok zsh
  now=$(date +%s)
  : > "$home/state/.watch-arm-output.OLD001"
  : > "$home/state/.watch-arm-output.NEW001"
  fm_touch_epoch $((now - 8 * 86400)) "$home/state/.watch-arm-output.OLD001"

  sleep 300 &
  live=$!
  mkdir "$home/state/.watch.lock"
  printf '%s\n' "$live" > "$home/state/.watch.lock/pid"
  run_sweep "$fb" "$home" >/dev/null
  kill "$live" 2>/dev/null; wait "$live" 2>/dev/null
  [ -e "$home/state/.watch-arm-output.OLD001" ] \
    || fail "an old arm capture must survive while a live watcher holds the lock: it may be that watcher's stdout"

  run_sweep "$fb" "$home" >/dev/null
  [ ! -e "$home/state/.watch-arm-output.OLD001" ] \
    || fail "an 8-day-old arm capture should rotate once no live watcher holds the lock"
  [ -e "$home/state/.watch-arm-output.NEW001" ] || fail "a fresh arm capture must survive"
  pass "sweep: orphaned watch-arm captures rotate by age unless a live watcher holds the lock"
}

seed_task_state() {  # <home> <task-id>
  local state="$1/state" id=$2
  mkdir -p "$state/$id.inbox/handled" "$state/$id.git-hooks"
  printf 'schema=fm-task-inbox.v1\n--\nsteer\n' > "$state/$id.inbox/handled/001.msg"
  printf '#!/bin/sh\n' > "$state/$id.git-hooks/commit-msg"
  chmod 0555 "$state/$id.git-hooks"
}

seed_journal() {  # <home> <task-id> <token>
  printf 'version=1\ntask_id=%s\nprojection_id=%s\n' "$2" "$3" > "$1/state/$2.herdr-presentation"
}

seed_journal_v2() {  # <home> <task-id> <token> <session>
  {
    printf 'version=2\ntask_id=%s\nprojection_id=%s\nhome=%s\n' "$2" "$3" "$1"
    printf 'session=%s\nworkspace_id=w7\ntab_id=w7:t1\npane_id=w7:p1\n' "$4"
    printf 'parent_workspace_id=w1\nparent_label=firstmate\nworkspace_label=\342\224\224 %s \302\267 p:%s\ntask_label=fm-%s\n' "$2" "$3" "$2"
  } > "$1/state/$2.herdr-presentation"
}

test_retired_task_state_swept_and_live_kept() {
  command -v jq >/dev/null 2>&1 || { pass "sweep (task state): skipped - jq not installed"; return 0; }
  local home fb out state id gone_tok shown_tok live_tok
  home=$(new_home task-state); fb=$(make_herdr "$TMP_ROOT/task-state")
  state="$home/state"
  printf 'herdr\n' > "$home/config/backend"
  herdr_world "$home" running "" claude
  gone_tok=AAAAAAAAAAAAAAAAAAAAAA
  shown_tok=BBBBBBBBBBBBBBBBBBBBBB
  live_tok=CCCCCCCCCCCCCCCCCCCCCC
  printf 'workspaces=%s %s\n' "$shown_tok" "$live_tok" >> "$home/herdr-world"
  for id in done.task v2done shown live pending; do
    seed_task_state "$home" "$id"
    seed_task_records "$home" "$id"
  done
  seed_journal "$home" done.task "$gone_tok"
  seed_journal_v2 "$home" v2done "$gone_tok" other
  seed_journal "$home" shown "$shown_tok"
  seed_journal "$home" live "$live_tok"
  seed_journal "$home" pending "$gone_tok"
  printf 'window=default:w9:p1\nbackend=herdr\nkind=ship\n' > "$state/live.meta"
  printf 'schema=fm-task-inbox.v1\n--\nunread\n' > "$state/pending.inbox/002.msg"

  out=$(run_sweep_herdr "$fb" "$home" --dry-run)
  [ -d "$state/done.task.inbox" ] && [ -d "$state/done.task.git-hooks" ] && [ -f "$state/done.task.herdr-presentation" ] \
    || fail "--dry-run removed a retired task's state"
  assert_contains "$out" "would retire retired-task record done.task.git-hooks" \
    "--dry-run should list each retired-task state entry it would remove: $out"

  out=$(run_sweep_herdr "$fb" "$home")
  for id in done.task.inbox done.task.git-hooks done.task.herdr-presentation v2done.herdr-presentation shown.inbox shown.git-hooks; do
    [ ! -e "$state/$id" ] || fail "retired-task state $id should be swept: $(ls -a "$state")"
  done
  [ "$(count_task_records "$home" done.task)" -eq 0 ] \
    || fail "a task whose inbox holds only handled steers is not live; its records should go: $(ls -a "$state")"
  grep -q '^workspace list --session other$' "$home/herdr-calls" \
    || fail "a version 2 journal must be checked in the session it records: $(cat "$home/herdr-calls")"
  [ -f "$state/shown.herdr-presentation" ] \
    || fail "a journal whose projected workspace is still open must survive for the Herdr session cleanup"
  for id in live pending; do
    [ -d "$state/$id.inbox" ] && [ -d "$state/$id.git-hooks" ] && [ -f "$state/$id.herdr-presentation" ] \
      || fail "live task $id must keep its state: $(ls -a "$state")"
    [ "$(count_task_records "$home" "$id")" -eq 4 ] || fail "live task $id must keep its records"
  done
  [ -f "$state/pending.inbox/002.msg" ] || fail "an unhandled steer must never be swept"

  seed_journal "$home" unread.task "$gone_tok"
  herdr_world "$home" garbled "" claude
  run_sweep_herdr "$fb" "$home" >/dev/null
  [ -f "$state/unread.task.herdr-presentation" ] \
    || fail "a journal must survive when the workspace list cannot be read"
  herdr_world "$home" stopped "" claude
  run_sweep_herdr "$fb" "$home" >/dev/null
  [ -f "$state/unread.task.herdr-presentation" ] \
    || fail "a journal must survive a stopped server, which may restore its workspace"
  pass "sweep: a retired task's inbox, hooks, and closed-workspace journal are swept; live state kept"
}

make_herdr() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/herdr" <<'SH'
#!/usr/bin/env bash
set -u
world=${FM_TEST_HERDR_WORLD:?}
val() { sed -n "s/^$1=//p" "$world" | tail -1; }
printf '%s\n' "$*" >> "${FM_TEST_HERDR_CALLS:?}"
running=$(val server)
case "${1:-} ${2:-}" in
  "status --json")
    case "$running" in
      running) printf '%s\n' '{"server":{"running":true}}' ;;
      stopped) printf '%s\n' '{"server":{"running":false}}' ;;
      *) printf '%s\n' 'not json at all' ;;
    esac
    exit 0 ;;
  "api snapshot")
    case "$running" in
      running) ;;
      stopped) printf '%s\n' '{"error":{"code":"server_not_running"}}' >&2; exit 1 ;;
      *) printf '%s\n' 'garbled'; exit 0 ;;
    esac
    printf '{"result":{"snapshot":{"panes":['
    first=1
    for p in $(val panes); do
      [ "$first" -eq 1 ] || printf ','
      first=0
      printf '{"pane_id":"%s","tab_id":"%s:t1","workspace_id":"%s"}' "$p" "${p%%:*}" "${p%%:*}"
    done
    printf ']}}}\n'
    exit 0 ;;
  "pane get")
    [ "$running" = running ] || { printf '%s\n' '{"error":{"code":"server_not_running"}}' >&2; exit 1; }
    for p in $(val panes); do
      [ "$p" = "${3:-}" ] || continue
      printf '{"result":{"pane":{"pane_id":"%s","tab_id":"%s:t1","workspace_id":"%s"}}}\n' "$p" "${p%%:*}" "${p%%:*}"
      exit 0
    done
    printf '%s\n' '{"error":{"code":"pane_not_found"}}' >&2
    exit 1 ;;
  "workspace list")
    case "$running" in
      running) ;;
      stopped) printf '%s\n' '{"error":{"code":"server_not_running"}}' >&2; exit 1 ;;
      *) printf '%s\n' 'garbled'; exit 0 ;;
    esac
    printf '{"result":{"workspaces":['
    first=1
    for t in $(val workspaces); do
      [ "$first" -eq 1 ] || printf ','
      first=0
      printf '{"workspace_id":"w%s","label":"\\u2514 task \\u00b7 p:%s"}' "${t%"${t#?}"}" "$t"
    done
    printf ']}}\n'
    exit 0 ;;
  "agent get")
    printf '%s\n' '{"result":{"agent":{"agent_status":"idle"}}}'
    exit 0 ;;
  "pane process-info")
    printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":4242,"foreground_processes":[{"pid":4243,"name":"%s","argv0":"%s","argv":["%s"]}]}}}\n' \
      "${4:-}" "$(val fg)" "$(val fg)" "$(val fg)"
    exit 0 ;;
esac
exit 1
SH
  chmod +x "$fakebin/herdr"
  printf '%s\n' "$fakebin"
}

herdr_world() {  # <home> <server> <panes> <fg>
  local home=$1
  {
    printf 'server=%s\n' "$2"
    printf 'panes=%s\n' "$3"
    printf 'fg=%s\n' "$4"
  } > "$home/herdr-world"
}

run_sweep_herdr() {  # <fakebin> <home> [args...]
  local fb=$1 home=$2
  shift 2
  PATH="$fb:$BASE_PATH" TMUX='' HERDR_ENV='' HERDR_SESSION='' FM_HOME="$home" \
    FM_TEST_HERDR_WORLD="$home/herdr-world" FM_TEST_HERDR_CALLS="$home/herdr-calls" \
    FM_TEST_TMUX_WORLD="$home/world" FM_TEST_TMUX_CALLS="$home/calls" \
    "$SWEEP" "$@" 2>&1
}

test_herdr_gone_pane_swept_live_and_stopped_server_handled() {
  local home fb out
  command -v jq >/dev/null 2>&1 || { pass "sweep (herdr): skipped - jq not installed"; return 0; }
  home=$(new_home herdr); fb=$(make_herdr "$TMP_ROOT/herdr")
  printf 'herdr\n' > "$home/config/backend"
  seed_markers "$home" default_w1H_p2
  seed_markers "$home" default_wGJ_p2
  seed_markers "$home" default_wGJ_p9
  herdr_world "$home" running "wGJ:p2" claude

  out=$(run_sweep_herdr "$fb" "$home")

  [ "$(count_markers "$home" default_w1H_p2)" -eq 0 ] \
    || fail "a pane the server reports pane_not_found should lose its markers: $out"
  [ "$(count_markers "$home" default_wGJ_p9)" -eq 0 ] \
    || fail "a second gone pane in the same workspace should lose its markers: $out"
  [ "$(count_markers "$home" default_wGJ_p2)" -eq 12 ] || fail "a live herdr pane lost markers: $out"
  assert_contains "$out" "removed 24 watcher record(s) for 2 gone endpoint(s)" "the summary should count both gone panes: $out"
  assert_contains "$out" "1 probed and still running" "the live pane should be counted as kept"
  [ "$(grep -c '^pane get' "$home/herdr-calls")" -eq 2 ] \
    || fail "each unresolved pane should be asked exactly once; got: $(cat "$home/herdr-calls")"

  # A positively stopped server is authoritative absence for every pane.
  home=$(new_home herdr-stopped); fb=$(make_herdr "$TMP_ROOT/herdr-stopped")
  printf 'herdr\n' > "$home/config/backend"
  seed_markers "$home" default_w1H_p2
  herdr_world "$home" stopped "" claude
  out=$(run_sweep_herdr "$fb" "$home")
  [ "$(count_markers "$home" default_w1H_p2)" -eq 0 ] \
    || fail "a stopped session server should retire its panes' markers: $out"

  # A running server whose snapshot cannot be parsed certifies nothing.
  home=$(new_home herdr-unreadable); fb=$(make_herdr "$TMP_ROOT/herdr-unreadable")
  printf 'herdr\n' > "$home/config/backend"
  seed_markers "$home" default_w1H_p2
  herdr_world "$home" garbled "" claude
  out=$(run_sweep_herdr "$fb" "$home")
  [ -z "$out" ] || fail "an unreadable herdr inventory must remove nothing: $out"
  [ "$(count_markers "$home" default_w1H_p2)" -eq 12 ] || fail "an unreadable herdr inventory removed markers"
  pass "sweep (herdr): gone panes and a stopped server retire markers; live and unreadable keep them"
}

# --- bootstrap seat -----------------------------------------------------------

# make_toolchain <dir>: the stubs bin/fm-bootstrap.sh's read-only diagnostics
# need to stay quiet, minus tmux (the case adds its own controllable one).
make_toolchain() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  fm_fake_exit0 "$fakebin" node chrome-devtools-axi gh
  fm_fake_version_tool "$fakebin" lavish-axi FM_FAKE_LAVISH_AXI_VERSION 0.1.46
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --version ] && printf '%s\n' '0.1.29'
exit 0
SH
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = get ] && [ "${2:-}" = --help ]; then printf '%s\n' 'Usage: treehouse get [--lease]'; fi
if [ "${1:-}" = lease ] && [ "${2:-}" = --help ]; then printf '%s\n' 'Usage: treehouse lease <name> [--lease-holder <holder>]'; fi
exit 0
SH
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --version ] && printf '%s\n' 'no-mistakes version v1.46.0 (fake)'
exit 0
SH
  cat > "$fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "--version ") printf '%s\n' '0.2.4' ;;
  "update --help") printf '%s\n' 'usage: tasks-axi update <id> [flags]' '  --archive-body' ;;
  "mv --help") printf '%s\n' 'usage: tasks-axi mv <id> [<id>...] --to <path-or-dir>' ;;
esac
exit 0
SH
  cat > "$fakebin/quota-axi" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --version ] && printf '%s\n' '0.1.29'
exit 0
SH
  chmod +x "$fakebin/gh-axi" "$fakebin/treehouse" "$fakebin/no-mistakes" "$fakebin/tasks-axi" "$fakebin/quota-axi"
  printf '%s\n' "$fakebin"
}

# The deferred half of a split bootstrap, the one bin/fm-startup-network.sh runs
# for a locked session start, is where the sweep runs.
run_bootstrap() {  # <fakebin> <home> [extra env...]
  local fb=$1 home=$2
  shift 2
  PATH="$fb:$BASE_PATH" TMUX='' HERDR_ENV='' FM_HOME="$home" FM_BOOTSTRAP_NETWORK=only \
    FM_TEST_TMUX_WORLD="$home/world" FM_TEST_TMUX_CALLS="$home/calls" \
    env "$@" "$ROOT/bin/fm-bootstrap.sh" 2>&1
}

test_bootstrap_runs_sweep_only_when_locked() {
  local home fb tmuxfb out
  home=$(new_home boot); fb=$(make_toolchain "$TMP_ROOT/boot"); tmuxfb=$(make_tmux "$TMP_ROOT/boot")
  touch "$home/state/.last-watcher-beat"
  printf 'codex\n' > "$home/config/crew-harness"
  seed_markers "$home" firstmate_fm-gone
  world "$home" "" ok zsh

  out=$(run_bootstrap "$tmuxfb:$fb" "$home" FM_BOOTSTRAP_DETECT_ONLY=1)
  assert_not_contains "$out" "state residue sweep" "the read-only session path must not report a sweep"
  [ "$(count_markers "$home" firstmate_fm-gone)" -eq 12 ] \
    || fail "the read-only session path removed markers: $out"

  out=$(run_bootstrap "$tmuxfb:$fb" "$home")
  assert_contains "$out" "BOOTSTRAP_INFO: state residue sweep: removed 12 watcher record(s) for 1 gone endpoint(s)" \
    "the locked deferred pass should run the sweep and relay its summary: $out"
  [ "$(count_markers "$home" firstmate_fm-gone)" -eq 0 ] || fail "the locked deferred pass left markers behind"

  out=$(run_bootstrap "$tmuxfb:$fb" "$home")
  assert_not_contains "$out" "state residue sweep" "a converged home must stay silent on the next run: $out"
  pass "bootstrap: the sweep runs on the locked deferred pass only and converges silently"
}

# The deferred worker wakes firstmate for any report line that is not
# BOOTSTRAP_INFO, and the sweep now overlaps the helm's first turn, so a task set
# a spawn holds must surface as information, as the watcher logs it, not a wake.
test_bootstrap_reports_a_held_task_set_as_information() {
  local home fb tmuxfb out holder
  home=$(new_home boot-held); fb=$(make_toolchain "$TMP_ROOT/boot-held"); tmuxfb=$(make_tmux "$TMP_ROOT/boot-held")
  touch "$home/state/.last-watcher-beat"
  world "$home" "" ok zsh
  seed_task_records "$home" being.spawned
  holder=$(hold_task_set_lock "$home" "$TMP_ROOT/boot-held/ready")
  out=$(run_bootstrap "$tmuxfb:$fb" "$home")
  kill "$holder" 2>/dev/null
  wait "$holder" 2>/dev/null
  assert_contains "$out" "BOOTSTRAP_INFO: warning: state residue sweep: the task set is locked" \
    "the deferred pass should report the held task set as information: $out"
  if printf '%s\n' "$out" | grep -q '^warning: state residue sweep'; then
    fail "the deferred pass relayed a sweep warning as an actionable line: $out"
  fi
  pass "bootstrap: a task set held during the deferred sweep is reported as information"
}

# pointer_message <feedback|terminal> <task> <result>: the pointer text
# bin/fm-procevent.sh writes, built through the same library builders.
pointer_message() {
  # shellcheck disable=SC2016 # expanded by the child shell
  bash -c '
    . "$1/bin/fm-pr-lib.sh"; . "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-procevent-lib.sh"
    if [ "$2" = feedback ]; then
      fm_procevent_feedback_pointer_message "$3" "$4"
    else
      fm_procevent_terminal_pointer_message "$(fm_procevent_result_source_id "$4")" "$(fm_procevent_result_sequence "$4")" "$4"
    fi' _ "$ROOT" "$1" "$2" "$3"
}

write_steer() {  # <path> <body>
  printf 'schema=fm-task-inbox.v1\nat=2026-11-01T00:00:00Z\nbody-terminator=1\n--\n%s\n' "$2" > "$1"
}

test_handled_pointer_steer_is_residue() {
  local home fb out state pin
  home=$(new_home pointer-steer); fb=$(make_tmux "$TMP_ROOT/pointer-steer")
  state="$home/state"
  world "$home" "" ok zsh
  pin="$state/procevent-inbox"
  mkdir -p "$pin" "$state/procevent"
  for r in lavish-a.1 lavish-b.2 lavish-c.3 lavish-d.4; do printf 'x\n' > "$pin/$r.result"; done
  : > "$pin/lavish-a.1.handled"; : > "$pin/lavish-b.2.handled"; : > "$pin/lavish-d.4.handled"
  for id in fed.task term.task unread.task mixed.task meta.task; do
    seed_task_state "$home" "$id"
    seed_task_records "$home" "$id"
  done
  write_steer "$state/fed.task.inbox/002.msg" "$(pointer_message feedback fed.task "$pin/lavish-a.1.result")"
  write_steer "$state/term.task.inbox/002.msg" "$(pointer_message terminal term.task "$pin/lavish-b.2.result")"
  write_steer "$state/unread.task.inbox/002.msg" "$(pointer_message feedback unread.task "$pin/lavish-c.3.result")"
  write_steer "$state/mixed.task.inbox/002.msg" "$(pointer_message feedback mixed.task "$pin/lavish-a.1.result") and more"
  write_steer "$state/meta.task.inbox/002.msg" "$(pointer_message feedback meta.task "$pin/lavish-d.4.result")"
  printf 'window=firstmate:fm-meta.task\nbackend=tmux\nkind=ship\n' > "$state/meta.task.meta"

  out=$(run_sweep "$fb" "$home")
  for id in fed.task term.task; do
    [ ! -e "$state/$id.inbox" ] || fail "an inbox holding only a handled-result pointer is residue: $id: $out"
    [ "$(count_task_records "$home" "$id")" -eq 0 ] || fail "task $id has no live reference left; its records should go"
  done
  [ -f "$state/unread.task.inbox/002.msg" ] || fail "a pointer to an unhandled result must keep its task live"
  [ -f "$state/mixed.task.inbox/002.msg" ] || fail "a steer that is more than the pointer must keep its task live"
  [ -f "$state/meta.task.inbox/002.msg" ] || fail "a task with a meta keeps its inbox"
  [ "$(count_task_records "$home" unread.task)" -eq 4 ] || fail "a live task keeps its records"
  pass "sweep: a steer that only points at a handled process-event result is residue"
}

test_supervision_scratch_rotates_by_age() {
  local home fb out now p
  home=$(new_home scratch2); fb=$(make_tmux "$TMP_ROOT/scratch2")
  world "$home" "" ok zsh
  now=$(date +%s)
  for p in .status-presentation.prepared. .fm-pr-poll-check. .fm-pr-poll-registration. .fm-capture-output.; do
    printf 'old\n' > "$home/state/${p}OLD001"
    printf 'fresh\n' > "$home/state/${p}NEW001"
    fm_touch_epoch $((now - 8 * 86400)) "$home/state/${p}OLD001"
  done
  out=$(run_sweep "$fb" "$home")
  for p in .status-presentation.prepared. .fm-pr-poll-check. .fm-pr-poll-registration. .fm-capture-output.; do
    [ ! -e "$home/state/${p}OLD001" ] || fail "an 8-day-old ${p} scratch file should rotate"
    [ -e "$home/state/${p}NEW001" ] || fail "a fresh ${p} scratch file must survive"
  done
  assert_contains "$out" "4 stale scratch file(s)" "the summary line should count them: $out"
  pass "sweep: status-presentation, PR-poll and watcher-capture scratch rotate by age"
}

test_orphan_launch_stamps_retired() {
  local home fb out reg
  home=$(new_home stamps); fb=$(make_tmux "$TMP_ROOT/stamps")
  world "$home" "" ok zsh
  reg="$home/state/procevent"
  mkdir -p "$reg"
  : > "$reg/live.source"
  : > "$reg/live.10-20.last-launch"
  : > "$reg/live.11-21.last-launch"
  : > "$reg/gone.10-20.last-launch"
  : > "$reg/gone.last-launch"
  : > "$reg/live.x.5-6.last-launch"
  : > "$reg/legacy.1.source"
  : > "$reg/legacy.1.last-launch"

  out=$(run_sweep "$fb" "$home" --dry-run)
  assert_contains "$out" "would retire orphan launch stamp gone.10-20.last-launch" "--dry-run should list an orphan stamp: $out"
  [ -e "$reg/gone.10-20.last-launch" ] || fail "--dry-run removed a stamp"

  out=$(run_sweep "$fb" "$home")
  [ ! -e "$reg/gone.10-20.last-launch" ] && [ ! -e "$reg/gone.last-launch" ] \
    || fail "stamps of a source with no registration should go: $(ls "$reg")"
  [ ! -e "$reg/live.x.5-6.last-launch" ] || fail "a stamp of the unregistered source live.x is an orphan even though live is registered"
  [ -e "$reg/live.10-20.last-launch" ] && [ -e "$reg/live.11-21.last-launch" ] \
    || fail "a registered source keeps its stamps"
  [ -e "$reg/legacy.1.last-launch" ] || fail "a legacy bare-id stamp of a registered source is kept"
  assert_contains "$out" "3 orphan launch stamp(s)" "the summary should count removed stamps: $out"
  pass "sweep: launch-pacing stamps of unregistered sources are retired"
}

test_dead_locks_reclaimed_and_live_kept() {
  local home fb out state old dead start o
  home=$(new_home dead-locks); fb=$(make_tmux "$TMP_ROOT/dead-locks")
  state="$home/state"
  world "$home" "" ok zsh
  old=$(( $(date +%s) - 2 * 3600 ))
  sleep 0 & dead=$!; wait "$dead"
  # shellcheck disable=SC2016 # expanded by the child shell
  start=$(bash -c '. "$1/bin/fm-wake-lib.sh"; fm_pid_start_time "$2"' _ "$ROOT" "$$")
  # .dead: link to an owner whose pid is gone. .reused: the pid runs but its
  # start time differs from pid-start. .live: the pid runs with its own start
  # time. .young: dead but inside the age guard. .plain: a plain lock dir.
  for o in dead reused live young; do
    mkdir "$state/.$o.lock.owner.AAAAAA"
    ln -s "$state/.$o.lock.owner.AAAAAA" "$state/.$o.lock"
  done
  mkdir "$state/plain.lock"
  printf '%s\n' "$dead" > "$state/.dead.lock.owner.AAAAAA/pid"
  printf '%s\n' "$dead" > "$state/.young.lock.owner.AAAAAA/pid"
  printf '%s\n' "$dead" > "$state/plain.lock/pid"
  printf '%s\n' "$$" > "$state/.reused.lock.owner.AAAAAA/pid"
  printf 'not-%s\n' "$start" > "$state/.reused.lock.owner.AAAAAA/pid-start"
  printf '%s\n' "$$" > "$state/.live.lock.owner.AAAAAA/pid"
  printf '%s\n' "$start" > "$state/.live.lock.owner.AAAAAA/pid-start"
  for o in .dead .reused .live; do fm_touch_epoch "$old" "$state/$o.lock.owner.AAAAAA"; done
  fm_touch_epoch "$old" "$state/plain.lock"

  out=$(run_sweep "$fb" "$home" --dry-run)
  assert_contains "$out" "would retire dead lock .dead.lock" "--dry-run should list a dead lock: $out"
  assert_contains "$out" "would retire dead lock .reused.lock" "--dry-run should list a reused-pid lock: $out"
  [ -L "$state/.dead.lock" ] || fail "--dry-run removed a lock"

  out=$(run_sweep "$fb" "$home")
  [ ! -e "$state/.dead.lock" ] && [ ! -L "$state/.dead.lock" ] && [ ! -e "$state/.dead.lock.owner.AAAAAA" ] \
    || fail "a dead holder's lock and owner should be reclaimed: $(ls -a "$state")"
  [ ! -L "$state/.reused.lock" ] && [ ! -e "$state/.reused.lock.owner.AAAAAA" ] \
    || fail "a lock whose pid was reused by another process should be reclaimed"
  [ ! -e "$state/plain.lock" ] || fail "a plain dead lock directory should be reclaimed"
  [ -L "$state/.live.lock" ] && [ -d "$state/.live.lock.owner.AAAAAA" ] || fail "a live holder's lock must survive"
  [ -L "$state/.young.lock" ] || fail "a young lock may be mid-acquire and must survive"
  assert_contains "$out" "3 dead lock(s)" "the summary line should count reclaimed locks: $out"
  pass "sweep: dead and pid-reused locks are reclaimed; live and young ones kept"
}

test_gone_endpoint_swept_and_live_kept
test_handled_pointer_steer_is_residue
test_dead_locks_reclaimed_and_live_kept
test_orphan_launch_stamps_retired
test_supervision_scratch_rotates_by_age
test_live_without_record_never_queried_past_inventory
test_ambiguous_and_unreadable_kept
test_meta_referenced_endpoint_never_touched
test_no_unprotected_key_means_no_backend_call
test_unmatched_key_kept
test_lossy_key_covered_by_live_window
test_scratch_rotation_by_age
test_dry_run_reports_and_removes_nothing
test_only_marker_family_files_are_touched
test_query_budget_defers_the_remainder
test_retired_task_records_swept_and_referenced_kept
test_task_records_kept_while_the_task_set_is_locked
test_heartbeat_mode_runs_at_most_hourly
test_task_set_acquire_waits_out_only_the_background_runs
test_task_records_kept_when_live_names_are_unknown
test_dead_lock_owners_swept_and_live_kept
test_stray_owner_links_retired_and_live_kept
test_home_summary_scratch_rotates_by_age
test_watch_arm_scratch_rotates_unless_a_watcher_runs
test_retired_task_state_swept_and_live_kept
test_herdr_gone_pane_swept_live_and_stopped_server_handled
test_bootstrap_runs_sweep_only_when_locked
test_bootstrap_reports_a_held_task_set_as_information

#!/usr/bin/env bash
# Behavior tests for bin/fm-backlog-overdue.sh: a queued backlog item whose date
# gate opened more than the grace period ago without a dispatch or answer wakes
# firstmate once, with a reason naming it and how long it is overdue, again
# each week while it stays overdue, and a later dispatch or answer clears it.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SCAN="$ROOT/bin/fm-backlog-overdue.sh"
TMP_ROOT=$(fm_test_tmproot fm-backlog-overdue)
unset FM_ROOT_OVERRIDE FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE TASKS_AXI_FILE TASKS_AXI_BACKEND

command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

# Pin UTC so GATE_EPOCH is the local midnight tasks-axi opens the gate at;
# the time-zone case below overrides it.
export TZ=UTC
# 2026-10-24T00:00:00Z, the gate of the dated rows below.
GATE_EPOCH=1792800000
HOUR=3600

new_home() {  # <name> -> home path
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/data" "$home/state" "$home/config"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  printf '%s\n' "$home"
}

axi() {  # <home> <tasks-axi args...>
  local home=$1
  shift
  FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" "$@" >/dev/null 2>&1 \
    || fail "tasks-axi $* failed in $home"
}

add_dated() {  # <home> <id> <title> <until>
  axi "$1" add "$2" --title "$3"
  axi "$1" hold "$2" --reason "run on the day" --kind future --until "$4"
}

scan_at() {  # <home> <epoch>
  FM_HOME="$1" FM_BACKLOG_OVERDUE_NOW="$2" "$SCAN" scan
}

queued_rows() {  # <home> <id>
  grep -c "$(printf '\tcheck\tbacklog-overdue:%s\t' "$2")" "$1/state/.wake-queue" 2>/dev/null || true
}

# Drop every queued row, as firstmate's post-handling acknowledgement does.
ack_all() {  # <home>
  : > "$1/state/.wake-queue"
}

test_overdue_item_wakes_once_with_its_reason() {
  local home out row
  home=$(new_home once)
  add_dated "$home" price-ladder 'Run the price ladder, "Friday"' 2026-10-24
  out=$(scan_at "$home" $((GATE_EPOCH + 14 * HOUR))) || fail "scan failed: $out"
  assert_equals "$out" "overdue price-ladder" "scan did not report the overdue item"
  row=$(grep "$(printf '\tbacklog-overdue:price-ladder\t')" "$home/state/.wake-queue")
  assert_contains "$row" 'check: backlog price-ladder overdue: its date gate 2026-10-24 opened 14h ago' \
    "the wake reason did not name the item, its gate, and how long it is overdue"
  assert_contains "$row" 'Run the price ladder, "Friday"' "the wake reason lost the item title"

  ack_all "$home"
  out=$(scan_at "$home" $((GATE_EPOCH + 40 * HOUR))) || fail "second scan failed: $out"
  assert_equals "$out" "" "a second scan re-reported an item already woken for"
  assert_equals "$(queued_rows "$home" price-ladder)" 0 "a second scan queued another wake for the same gate"
  pass "an overdue item wakes firstmate once, naming it and how long it is overdue"
}

test_grace_period_bounds_the_wake() {
  local home out
  home=$(new_home grace)
  add_dated "$home" dated-job 'Dated job' 2026-10-24
  out=$(scan_at "$home" $((GATE_EPOCH + 11 * HOUR))) || fail "scan failed: $out"
  assert_equals "$out" "" "an item inside its 12-hour grace was reported"
  out=$(scan_at "$home" $((GATE_EPOCH + 12 * HOUR))) || fail "scan failed: $out"
  assert_equals "$out" "overdue dated-job" "an item at the end of its grace was not reported"
  pass "the wake fires once the 12-hour grace after the gate has passed, not before"
}

test_grace_runs_from_local_midnight() {
  local home out
  home=$(new_home local-zone)
  add_dated "$home" dated-job 'Dated job' 2026-10-24
  # New York opens the 2026-10-24 gate at 04:00Z, four hours after UTC midnight.
  out=$(TZ=America/New_York scan_at "$home" $((GATE_EPOCH + 15 * HOUR))) || fail "scan failed: $out"
  assert_equals "$out" "" "an item 11 hours past its local gate was reported"
  out=$(TZ=America/New_York scan_at "$home" $((GATE_EPOCH + 16 * HOUR))) || fail "scan failed: $out"
  assert_equals "$out" "overdue dated-job" "an item 12 hours past its local gate was not reported"
  assert_contains "$(cat "$home/state/.wake-queue")" "opened 12h ago" "the reason did not count from local midnight"
  pass "the grace runs from the local midnight tasks-axi opens the gate at"
}

test_waiting_or_dispatched_items_stay_quiet() {
  local home out
  home=$(new_home quiet)
  add_dated "$home" not-yet 'Still gated' 2099-01-01
  add_dated "$home" blocker 'Blocker' 2099-01-01
  add_dated "$home" blocked 'Blocked behind the blocker' 2026-10-24
  axi "$home" block blocked --by blocker
  add_dated "$home" dispatched 'Has a task record' 2026-10-24
  : > "$home/state/dispatched.meta"
  add_dated "$home" flying 'Already in flight' 2026-10-24
  axi "$home" start flying
  axi "$home" add undated --title 'No date gate'
  out=$(scan_at "$home" $((GATE_EPOCH + 100 * HOUR))) || fail "scan failed: $out"
  assert_equals "$out" "" "a gated, blocked, dispatched, in-flight, or undated item was reported"
  [ ! -s "$home/state/.wake-queue" ] || fail "quiet items queued a wake: $(cat "$home/state/.wake-queue")"
  pass "items still gated, blocked, dispatched, in flight, or undated never wake"
}

test_dispatch_or_answer_clears_and_a_new_lapse_wakes_again() {
  local home out
  home=$(new_home clear)
  add_dated "$home" answered 'Captain answered' 2026-10-24
  add_dated "$home" dispatched 'Later dispatched' 2026-10-24
  out=$(scan_at "$home" $((GATE_EPOCH + 13 * HOUR))) || fail "scan failed: $out"
  assert_equals "$(printf '%s\n' "$out" | LC_ALL=C sort | paste -sd ' ' -)" "overdue answered overdue dispatched" \
    "both items were not reported"
  ack_all "$home"

  axi "$home" unhold answered
  : > "$home/state/dispatched.meta"
  out=$(scan_at "$home" $((GATE_EPOCH + 14 * HOUR))) || fail "scan failed: $out"
  assert_equals "$out" "" "an answered or dispatched item was reported"
  assert_absent "$home/state/backlog-overdue/answered" "the answered item's overdue marker was not cleared"
  assert_absent "$home/state/backlog-overdue/dispatched" "the dispatched item's overdue marker was not cleared"

  axi "$home" hold answered --reason "run again" --kind future --until 2026-10-25
  rm -f "$home/state/dispatched.meta"
  out=$(scan_at "$home" $((GATE_EPOCH + 37 * HOUR))) || fail "scan failed: $out"
  assert_equals "$(printf '%s\n' "$out" | LC_ALL=C sort | paste -sd ' ' -)" "overdue answered overdue dispatched" \
    "a cleared item whose gate lapsed again did not wake again"
  assert_contains "$(cat "$home/state/.wake-queue")" "its date gate 2026-10-25 opened 13h ago" \
    "the re-held item's wake did not name its new gate"
  pass "a dispatch or answer clears the overdue mark, and a later lapse wakes once more"
}

# An overridden interval names its own cadence in the repeat wake.
test_overridden_interval_names_its_cadence() {
  local home out row
  home=$(new_home daily)
  add_dated "$home" stalled 'Stalled dated job' 2026-10-24
  out=$(FM_BACKLOG_OVERDUE_REFIRE_SECS=086400 scan_at "$home" $((GATE_EPOCH + 13 * HOUR))) || fail "scan failed: $out"
  assert_equals "$out" "overdue stalled" "the first lapse was not reported"
  ack_all "$home"
  out=$(FM_BACKLOG_OVERDUE_REFIRE_SECS=086400 scan_at "$home" $((GATE_EPOCH + 14 * HOUR))) || fail "scan failed: $out"
  out=$(FM_BACKLOG_OVERDUE_REFIRE_SECS=086400 scan_at "$home" $((GATE_EPOCH + 38 * HOUR))) || fail "scan failed: $out"
  assert_equals "$out" "overdue stalled" "a row still overdue a day after its handled wake did not wake again"
  row=$(grep "$(printf '\tbacklog-overdue:stalled\t')" "$home/state/.wake-queue")
  assert_contains "$row" "woken again, daily until it is dispatched" "the repeat wake did not name the overridden cadence"
  home=$(new_home refire-off)
  add_dated "$home" stalled 'Stalled dated job' 2026-10-24
  out=$(FM_BACKLOG_OVERDUE_REFIRE_SECS=off scan_at "$home" $((GATE_EPOCH + 13 * HOUR))) || fail "scan failed: $out"
  assert_equals "$out" "overdue stalled" "the first lapse was not reported with the re-fire off"
  ack_all "$home"
  out=$(FM_BACKLOG_OVERDUE_REFIRE_SECS=off scan_at "$home" $((GATE_EPOCH + 14 * HOUR))) || fail "scan failed: $out"
  out=$(FM_BACKLOG_OVERDUE_REFIRE_SECS=off scan_at "$home" $((GATE_EPOCH + 30 * 24 * HOUR))) || fail "scan failed: $out"
  assert_equals "$out" "" "a re-fire set off woke the row again"
  out=$(FM_BACKLOG_OVERDUE_REFIRE_SECS=0 scan_at "$home" $((GATE_EPOCH + 31 * 24 * HOUR))) || fail "scan failed: $out"
  assert_equals "$out" "" "a re-fire set to 0 woke the row again"
  pass "an overridden re-fire interval, even zero-padded, names its own cadence, and 0 or off keeps one wake per gate"
}

test_still_overdue_item_wakes_again_weekly() {
  local home out row day=$((24 * HOUR))
  home=$(new_home weekly)
  add_dated "$home" stalled 'Stalled dated job' 2026-10-24
  out=$(scan_at "$home" $((GATE_EPOCH + 13 * HOUR))) || fail "scan failed: $out"
  assert_equals "$out" "overdue stalled" "the first lapse was not reported"
  ack_all "$home"
  # The hourly scan after the wake was handled starts the week.
  out=$(scan_at "$home" $((GATE_EPOCH + 14 * HOUR))) || fail "scan failed: $out"
  assert_equals "$out" "" "the scan after a handled wake repeated it"

  out=$(scan_at "$home" $((GATE_EPOCH + 13 * HOUR + 7 * day))) || fail "scan failed: $out"
  assert_equals "$out" "" "an acknowledged wake re-fired before a week had passed"
  out=$(scan_at "$home" $((GATE_EPOCH + 14 * HOUR + 7 * day))) || fail "scan failed: $out"
  assert_equals "$out" "overdue stalled" "a row still overdue a week after its wake did not wake again"
  row=$(grep "$(printf '\tbacklog-overdue:stalled\t')" "$home/state/.wake-queue")
  assert_contains "$row" "opened 182h ago and it is still queued, not dispatched or answered; woken again, weekly" \
    "the repeat wake did not say it is a weekly repeat or how long the row is overdue"
  ack_all "$home"

  out=$(scan_at "$home" $((GATE_EPOCH + 15 * HOUR + 7 * day))) || fail "scan failed: $out"
  out=$(scan_at "$home" $((GATE_EPOCH + 14 * HOUR + 8 * day))) || fail "scan failed: $out"
  assert_equals "$out" "" "the repeat wake re-fired again before another week"
  out=$(scan_at "$home" $((GATE_EPOCH + 15 * HOUR + 14 * day))) || fail "scan failed: $out"
  assert_equals "$out" "overdue stalled" "a row still overdue after two weeks did not wake a third time"
  pass "a row still overdue after its wake wakes again each week until it is handled"
}

test_refire_clock_runs_from_the_handled_wake() {
  local home out day=$((24 * HOUR))
  home=$(new_home late-ack)
  add_dated "$home" late 'Wake handled late' 2026-10-24
  out=$(scan_at "$home" $((GATE_EPOCH + 13 * HOUR))) || fail "scan failed: $out"
  assert_equals "$out" "overdue late" "the first lapse was not reported"
  # The wake stays queued, unhandled, for 13 days of hourly scans.
  out=$(scan_at "$home" $((GATE_EPOCH + 13 * HOUR + 7 * day))) || fail "scan failed: $out"
  assert_equals "$out" "" "a still-queued wake was reported again"
  out=$(scan_at "$home" $((GATE_EPOCH + 13 * HOUR + 13 * day))) || fail "scan failed: $out"
  assert_equals "$(queued_rows "$home" late)" 1 "a still-queued wake was duplicated"
  ack_all "$home"
  # The hourly scan after the wake was handled starts the week.
  out=$(scan_at "$home" $((GATE_EPOCH + 14 * HOUR + 13 * day))) || fail "scan failed: $out"
  assert_equals "$out" "" "the scan right after a late-handled wake repeated it"
  out=$(scan_at "$home" $((GATE_EPOCH + 13 * HOUR + 14 * day))) || fail "scan failed: $out"
  assert_equals "$out" "" "the repeat fired a day after a late-handled wake"
  out=$(scan_at "$home" $((GATE_EPOCH + 14 * HOUR + 20 * day))) || fail "scan failed: $out"
  assert_equals "$out" "overdue late" "the repeat did not fire a week after the wake was handled"

  # A watcher outage: the repeat wake is still queued at the last scan before
  # it, and is handled before the first scan after it, 13 days on.
  out=$(scan_at "$home" $((GATE_EPOCH + 15 * HOUR + 20 * day))) || fail "scan failed: $out"
  ack_all "$home"
  out=$(scan_at "$home" $((GATE_EPOCH + 13 * HOUR + 33 * day))) || fail "scan failed: $out"
  assert_equals "$out" "" "the first scan after an outage repeated a wake handled moments before"
  out=$(scan_at "$home" $((GATE_EPOCH + 13 * HOUR + 40 * day))) || fail "scan failed: $out"
  assert_equals "$out" "overdue late" "the repeat did not fire a week after the post-outage scan"

  # An outage that starts before any scan sees that new wake still queued,
  # handled 10 days later before the first scan after it.
  ack_all "$home"
  out=$(scan_at "$home" $((GATE_EPOCH + 14 * HOUR + 50 * day))) || fail "scan failed: $out"
  assert_equals "$out" "" "a wake handled before any scan saw it queued repeated at once"
  out=$(scan_at "$home" $((GATE_EPOCH + 15 * HOUR + 57 * day))) || fail "scan failed: $out"
  assert_equals "$out" "overdue late" "the repeat did not fire a week after that wake was handled"
  pass "the weekly repeat counts from when the earlier wake was handled, not when it was queued"
}

test_date_only_marker_wakes_again_once() {
  local home out
  home=$(new_home legacy-marker)
  add_dated "$home" legacy 'Woken before re-fires existed' 2026-10-24
  mkdir -p "$home/state/backlog-overdue"
  printf '%s\n' 2026-10-24 > "$home/state/backlog-overdue/legacy"
  out=$(scan_at "$home" $((GATE_EPOCH + 3 * 24 * HOUR))) || fail "scan failed: $out"
  assert_equals "$out" "overdue legacy" "a row behind a date-only marker did not wake again"
  ack_all "$home"
  out=$(scan_at "$home" $((GATE_EPOCH + 4 * 24 * HOUR))) || fail "scan failed: $out"
  assert_equals "$out" "" "a rewritten marker re-fired before a week had passed"
  pass "a marker written before weekly re-fires wakes its row once more, then weekly"
}

test_still_queued_key_is_not_duplicated() {
  local home out
  home=$(new_home dedup)
  add_dated "$home" dated-job 'Dated job' 2026-10-24
  out=$(scan_at "$home" $((GATE_EPOCH + 13 * HOUR))) || fail "scan failed: $out"
  rm -rf "$home/state/backlog-overdue"
  out=$(scan_at "$home" $((GATE_EPOCH + 14 * HOUR))) || fail "scan failed: $out"
  assert_equals "$out" "" "a scan re-reported an item whose wake is still queued"
  assert_equals "$(queued_rows "$home" dated-job)" 1 "a still-queued wake was duplicated"
  assert_present "$home/state/backlog-overdue/dated-job" "the marker was not restored for the queued wake"
  pass "an item whose wake is still queued never gets a second row"
}

test_failed_backlog_read_changes_nothing() {
  local home fakebin out rc
  home=$(new_home failed-read)
  add_dated "$home" dated-job 'Dated job' 2026-10-24
  scan_at "$home" $((GATE_EPOCH + 13 * HOUR)) >/dev/null || fail "first scan failed"
  ack_all "$home"
  fakebin=$(fm_fakebin "$TMP_ROOT/failed-read-bin")
  cat > "$fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
echo "backend unavailable" >&2
exit 1
SH
  chmod +x "$fakebin/tasks-axi"
  out=$(PATH="$fakebin:$PATH" scan_at "$home" $((GATE_EPOCH + 14 * HOUR)) 2>&1)
  rc=$?
  [ "$rc" -eq 1 ] || fail "a failed backlog read exited $rc, want 1: $out"
  assert_contains "$out" "backlog read failed" "the failed read was not reported"
  assert_present "$home/state/backlog-overdue/dated-job" "a failed read cleared an overdue marker"
  [ ! -s "$home/state/.wake-queue" ] || fail "a failed read queued a wake"
  pass "a failed backlog read neither wakes nor clears anything"
}

# A fleet-tasks client that never answers the version or help probe is a failed
# scan, which the watcher logs, not an empty backlog.
test_hung_client_probe_fails_the_scan() {
  local home fakebin out
  home=$(new_home hung-probe)
  printf 'backend = "fleet-tasks"\n' > "$home/.tasks.toml"
  fakebin=$(fm_fakebin "$home")
  printf '#!/usr/bin/env bash\nexec sleep 60\n' > "$fakebin/tasks-axi"
  chmod +x "$fakebin/tasks-axi"
  out=$(PATH="$fakebin:$PATH" scan_at "$home" "$GATE_EPOCH" 2>&1) && fail "a scan whose client hung passed as empty: $out"
  assert_contains "$out" 'did not answer' "the failed scan did not say the client hung: $out"
  pass "a client that hangs on its probe fails the scan"
}

test_home_without_backlog_is_silent() {
  local home out
  home="$TMP_ROOT/no-backlog"
  mkdir -p "$home/state" "$home/config"
  out=$(FM_HOME="$home" "$SCAN" scan 2>&1) || fail "a home without a backlog failed: $out"
  assert_equals "$out" "" "a home without a backlog printed output"
  pass "a home without a tasks-axi backlog scans silently"
}

test_overdue_item_wakes_once_with_its_reason
test_grace_period_bounds_the_wake
test_grace_runs_from_local_midnight
test_waiting_or_dispatched_items_stay_quiet
test_dispatch_or_answer_clears_and_a_new_lapse_wakes_again
test_still_overdue_item_wakes_again_weekly
test_overridden_interval_names_its_cadence
test_refire_clock_runs_from_the_handled_wake
test_date_only_marker_wakes_again_once
test_still_queued_key_is_not_duplicated
test_failed_backlog_read_changes_nothing
test_hung_client_probe_fails_the_scan
test_home_without_backlog_is_silent

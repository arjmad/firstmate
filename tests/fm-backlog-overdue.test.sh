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
FT_STUB_PID=
trap '[ -z "$FT_STUB_PID" ] || kill "$FT_STUB_PID" 2>/dev/null; fm_test_cleanup' EXIT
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

# The missed place-day step (bin/fm-backlog-overdue.sh "Missed place days").
# 2026-10-24, the gate above, is a Saturday.
add_errand() {  # <home> <id> <place> [<until>]
  local at=()
  [ "$#" -lt 4 ] || at=(--until "$4")
  FM_HOME="$1" FM_CAPTAIN_HOLD_NOW=2026-10-20T12:00:00Z "$ROOT/bin/fm-captain-hold.sh" hold "$2" \
    --title "Errand $2" --reason "his hands" --repo sample --kind reversible --batch "place:$3" ${at[@]+"${at[@]}"} \
    >/dev/null 2>&1 || fail "could not hold errand $2"
}

place_scan() {  # <home> <YYYY-MM-DD>
  FM_HOME="$1" FM_BACKLOG_OVERDUE_NOW="$(jq -n --arg d "$2" '$d + "T05:00:00Z" | fromdate')" \
    FM_CAPTAIN_HOLD_NOW="$2T05:00:00Z" "$SCAN" scan
}

until_of() {  # <home> <id>
  FM_HOME="$1" "$ROOT/bin/fm-tasks-axi.sh" show "$2" --full | sed -n 's/^  hold_until: //p'
}

test_missed_place_day_moves_to_the_next_one() {
  local home out before body
  home=$(new_home place-move)
  printf '# his days\nha-weekend sat\noffice Monday thu  # two days\n' > "$home/config/place-days"
  add_errand "$home" ha-a ha-weekend 2026-10-24
  add_errand "$home" ha-b ha-weekend 2026-10-24
  add_errand "$home" ha-later ha-weekend 2026-11-21
  add_errand "$home" ha-undated ha-weekend
  add_errand "$home" office-a office 2026-10-22

  # On the day itself it has not passed.
  out=$(place_scan "$home" 2026-10-24) || fail "scan on the day failed: $out"
  assert_equals 2026-10-24 "$(until_of "$home" ha-a)" "a place day that is today was moved"
  assert_equals 2026-10-26 "$(until_of "$home" office-a)" "a missed office day did not move to the first of its two days"

  out=$(place_scan "$home" 2026-10-25) || fail "scan the day after failed: $out"
  assert_equals 2026-10-31 "$(until_of "$home" ha-a)" "a missed place day was not moved to the next one"
  assert_equals 2026-10-31 "$(until_of "$home" ha-b)" "the whole list did not move together"
  assert_equals 2026-11-21 "$(until_of "$home" ha-later)" "a row he dated later was pulled forward"
  assert_equals '"-"' "$(until_of "$home" ha-undated)" "a call that never had a day was given one"
  assert_not_contains "$out" "ha-" "a moved errand still woke firstmate"
  body=$(FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" show ha-a --full)
  assert_contains "$body" "Standing rule, Arjun 2026-11-10" "the row does not show the rule that moved it"
  assert_contains "$body" "not by a new answer: the place:ha-weekend day 2026-10-24 passed, and his next day there is 2026-10-31" \
    "the row does not show which day was missed"

  before=$(cat "$home/data/backlog.md")
  out=$(place_scan "$home" 2026-10-25) || fail "second scan failed: $out"
  assert_equals "$before" "$(cat "$home/data/backlog.md")" "a second scan on the same day changed the backlog"
  pass "a missed place day moves its list to the next day there once, and leaves today, later and undated rows alone"
}

test_place_without_a_day_is_reported_once() {
  local home out row
  home=$(new_home place-undeclared)
  printf 'office someday\n' > "$home/config/place-days"
  add_errand "$home" barn-a barn 2026-10-24
  add_errand "$home" office-a office 2026-10-24
  out=$(place_scan "$home" 2026-10-25) || fail "scan failed: $out"
  assert_contains "$out" "overdue place-day:undeclared:barn" "a place with no declared day was not reported"
  assert_contains "$out" "overdue place-day:undeclared:office" "a place with an unreadable day was not reported"
  assert_equals 2026-10-24 "$(until_of "$home" barn-a)" "a place with no declared day was moved"
  row=$(grep "$(printf '\tplace-day:undeclared:barn\t')" "$home/state/.wake-queue")
  assert_contains "$row" 'his day 2026-10-24 at barn passed, but config/place-days declares no day for barn, so nothing moved (barn-a)' \
    "the wake did not name the place, the day and the errand"
  ack_all "$home"
  out=$(place_scan "$home" 2026-10-25) || fail "second scan failed: $out"
  assert_not_contains "$out" "place-day:" "the missing day was reported twice"
  printf 'barn sun\n' > "$home/config/place-days"
  out=$(place_scan "$home" 2026-10-25) || fail "scan on the new day failed: $out"
  assert_equals 2026-10-24 "$(until_of "$home" barn-a)" "the list was moved away on his day there"
  out=$(place_scan "$home" 2026-10-26) || fail "scan after the new day failed: $out"
  assert_equals 2026-11-01 "$(until_of "$home" barn-a)" "the list did not move once its place had a day"
  pass "a place with no declared day is reported once and not moved"
}

test_place_row_keeps_its_own_deadline() {
  local home out
  home=$(new_home place-deadline)
  printf 'office sat\n' > "$home/config/place-days"
  add_errand "$home" due-soon office 2026-10-24
  add_errand "$home" due-then office 2026-10-24
  add_errand "$home" free office 2026-10-24
  axi "$home" due due-soon 2026-10-30
  axi "$home" due due-then 2026-10-31
  out=$(place_scan "$home" 2026-10-25) || fail "scan failed: $out"
  assert_equals 2026-10-24 "$(until_of "$home" due-soon)" "a row was pushed past its own deadline"
  assert_equals 2026-10-31 "$(until_of "$home" due-then)" "a row due on the next place day was not moved"
  assert_equals 2026-10-31 "$(until_of "$home" free)" "the row without a deadline was not moved"
  assert_contains "$out" "overdue place-day:deadline:due-soon:2026-10-30" "the row left behind was not reported"
  pass "a place row with an outside deadline is never moved past it, and firstmate is told"
}

test_place_move_never_undoes_a_newer_date() {
  local home out words
  home=$(new_home place-race)
  words="$home/words.txt"
  printf 'The rule.\n' > "$words"
  add_errand "$home" missed office 2026-10-24
  add_errand "$home" redated office 2026-11-21
  add_errand "$home" due-soon office 2026-10-24
  axi "$home" due due-soon 2026-10-30
  # What a scan would run when he re-dated one row and a deadline landed on another since it read them.
  out=$(FM_HOME="$home" FM_CAPTAIN_HOLD_NOW=2026-10-25T05:00:00Z "$ROOT/bin/fm-captain-hold.sh" defer-batch place:office \
    --until 2026-10-31 --decision-file "$words" --missed-by 2026-10-25 --only missed --only redated --only due-soon 2>&1) \
    || fail "defer-batch --missed-by failed: $out"
  assert_equals 2026-10-31 "$(until_of "$home" missed)" "the missed row did not move"
  assert_equals 2026-11-21 "$(until_of "$home" redated)" "a date he set since was overwritten"
  assert_equals 2026-10-24 "$(until_of "$home" due-soon)" "a deadline set since was crossed"
  assert_contains "$out" "left: redated (back on 2026-11-21)" "the re-dated row was not named"
  assert_contains "$out" "left: due-soon (due 2026-10-30)" "the row with a deadline was not named"
  pass "an automatic move leaves a date or deadline set since the scan read the row"
}

test_place_row_brought_back_early_stays() {
  local home out
  home=$(new_home place-early)
  printf 'office thu\n' > "$home/config/place-days"
  add_errand "$home" early office 2026-10-22
  out=$(place_scan "$home" 2026-10-20) || fail "scan failed: $out"
  add_errand "$home" early office
  out=$(place_scan "$home" 2026-10-23) || fail "scan after the old day failed: $out"
  assert_equals '"-"' "$(until_of "$home" early)" "a call he brought back early was hidden again"
  pass "a markdown call brought back before its place day is not moved from the old date"
}

test_place_deadline_on_a_place_day_and_a_failed_wake() {
  local home out
  home=$(new_home place-wake)
  printf 'office thu\n' > "$home/config/place-days"
  add_errand "$home" lapsed office 2026-10-20
  axi "$home" due lapsed 2026-10-21
  # 2026-10-22 is itself his office day, and the wake queue cannot be written.
  mkdir -p "$home/state/.wake-queue"
  out=$(place_scan "$home" 2026-10-22 2>&1) && fail "a scan whose wake was lost passed: $out"
  rm -rf "$home/state/.wake-queue"
  out=$(place_scan "$home" 2026-10-22) || fail "the retry failed: $out"
  assert_contains "$out" "overdue place-day:deadline:lapsed:2026-10-21" "a lost wake was remembered as told"
  assert_contains "$(cat "$home/state/.wake-queue")" "clear its tag with bin/fm-tasks-axi.sh batch lapsed -" \
    "the wake did not say how to make the row its own call"
  assert_contains "$(cat "$home/state/.wake-queue")" "what to do now that 2026-10-21 has passed" \
    "the wake asked for a day before a deadline that has passed"
  pass "a missed deadline is reported on a place day too, and a wake that could not be queued is tried again"
}

test_busy_place_row_holds_back_nothing_else() {
  local home out holder
  home=$(new_home place-lock)
  printf 'office thu\ndesk fri\n' > "$home/config/place-days"
  add_errand "$home" capped desk 2026-10-23
  axi "$home" due capped 2026-10-26
  add_errand "$home" missed office 2026-10-22
  axi "$home" add rollout "Roll it out" --kind ship --repo alpha
  axi "$home" hold rollout --reason "after the release" --kind future --until 2026-10-22
  sleep 300 &
  holder=$!
  mkdir -p "$home/state/.control-missed.lock"
  printf '%s\n' "$holder" > "$home/state/.control-missed.lock/pid"
  out=$(FM_CAPTAIN_HOLD_LOCK_WAIT=1 place_scan "$home" 2026-10-25) || fail "a scan beside a busy row failed: $out"
  assert_contains "$out" "overdue place-day:deadline:capped:2026-10-26" "a busy row held back another place's deadline"
  assert_contains "$out" "overdue place-day:failed:place:office:2026-10-22" "a move that gave up was not reported"
  assert_contains "$out" "overdue rollout" "a busy row held back an overdue wake"
  assert_contains "$(cat "$home/state/.wake-queue")" "stayed locked by another operation for 1s" "the wake did not say why"
  assert_equals 2026-10-22 "$(until_of "$home" missed)" "a busy row was written to"
  kill "$holder"
  wait "$holder" 2>/dev/null
  out=$(place_scan "$home" 2026-10-25) || fail "the scan after a dead holder failed: $out"
  assert_equals 2026-10-29 "$(until_of "$home" missed)" "the next scan did not move the row once it was free"
  pass "a place row another operation holds is reported, holds back no other wake, and moves once it is free"
}

test_overlapping_scans_move_a_place_row_once() {
  local home first second body
  home=$(new_home place-overlap)
  printf 'office thu\n' > "$home/config/place-days"
  add_errand "$home" missed office 2026-10-22
  place_scan "$home" 2026-10-25 > "$home/one" 2>&1 &
  first=$!
  place_scan "$home" 2026-10-25 > "$home/two" 2>&1 &
  second=$!
  wait "$first" || fail "the first scan failed: $(cat "$home/one")"
  wait "$second" || fail "the second scan failed: $(cat "$home/two")"
  assert_equals 2026-10-29 "$(until_of "$home" missed)" "two scans did not move the row"
  body=$(FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" show missed --full)
  assert_equals 1 "$(printf '%s' "$body" | grep -o 'Captain deferral: until' | wc -l | tr -d ' ')" "two scans recorded the move twice"
  pass "two scans at once move a place row once, with one record"
}

# The live shape: the tag only in the store's batch_tag column, and no date on
# the row from the day it wakes into his lane.
test_fleet_tasks_place_day_moves_after_the_row_wakes() {
  local home dir url i=0 day after next out
  if ! command -v python3 >/dev/null 2>&1 || ! tasks-axi show --help 2>&1 | grep -q -- --any-home; then
    echo "skip: the Fleet Tasks place-day test needs python3 and a home-scoped tasks-axi"
    return 0
  fi
  home=$(new_home place-ft)
  printf 'backend = "fleet-tasks"\n' > "$home/.tasks.toml"
  # tasks-axi reads the real clock, so his day is two days from now.
  day=$(jq -rn 'now + 2 * 86400 | strftime("%Y-%m-%d")')
  after=$(jq -rn 'now + 3 * 86400 | strftime("%Y-%m-%d")')
  next=$(jq -rn 'now + 9 * 86400 | strftime("%Y-%m-%d")')
  printf 'ha-weekend %s\n' "$(jq -rn 'now + 2 * 86400 | strftime("%A")')" > "$home/config/place-days"
  dir="$TMP_ROOT/place-ft-store"
  mkdir -p "$dir"
  jq -n --arg day "$day" --arg later "$next" '
    def row($id; $wake): {id: $id, legacy_id: null, title: "Errand \($id)", body: "Five items.", lane: "scheduled",
      kind: "task", repo: "fleet", domain: "fleet", priority: "p2", owner: "arjun", action_type: "hands",
      options_json: {note: "his hands"}, proof_json: null, created_by: "legacy-import",
      created_at: "2026-10-20T12:00:00.000Z", updated_at: "2026-10-20T12:00:00.000Z",
      wake_at: ($wake + "T00:00:00.000Z"), due_at: null, batch_tag: "place:ha-weekend", claim: null};
    {tasks: [row("ha-hardware"; $day), row("ha-later"; $later),
      (row("ha-woken"; $day) | .lane = "needs_you" | .wake_at = null
        | .body = "Captain deferral: until 2026-11-07 | decision digest: 0\nhis words")]}' > "$dir/tasks.json"
  : > "$dir/requests.log"
  python3 -I "$ROOT/tests/assets/fleet-tasks-stub.py" "$dir/tasks.json" "$dir/port" "$dir/requests.log" &
  FT_STUB_PID=$!
  while [ ! -s "$dir/port" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$dir/port" ] || fail "the Fleet Tasks stub did not start"
  url="http://127.0.0.1:$(cat "$dir/port")"
  ft_scan() {
    TASKS_AXI_FLEET_TASKS_URL="$url" FLEET_TASKS_TOKEN=test-operator-token \
      TASKS_AXI_FLEET_TASKS_SESSION=fm-place-day-test place_scan "$home" "$1" 2>&1
  }
  ft_row() { jq -r --arg id "$1" '.tasks[] | select(.id == $id) | "\(.lane) \(.wake_at // "-" | .[0:10])"' "$dir/tasks.json"; }
  out=$(ft_scan "$(jq -rn 'now | strftime("%Y-%m-%d")')") || fail "scan before the day failed: $out"
  assert_equals "scheduled $day" "$(ft_row ha-woken)" "a row that woke before the first scan was not read from its deferral line"
  # The store wakes the row on its day and drops the date.
  jq '(.tasks[] | select(.id == "ha-hardware")) |= (.lane = "needs_you" | .wake_at = null)' "$dir/tasks.json" > "$dir/woken" \
    && mv "$dir/woken" "$dir/tasks.json"
  out=$(ft_scan "$day") || fail "scan on the day failed: $out"
  assert_equals "needs_you -" "$(ft_row ha-hardware)" "the row was moved on its own day"
  out=$(ft_scan "$after") || fail "scan the day after failed: $out"
  assert_equals "scheduled $next" "$(ft_row ha-hardware)" "the missed day did not move on a Fleet Tasks home"
  assert_equals "scheduled $next" "$(ft_row ha-later)" "the row he dated later changed"
  assert_contains "$(jq -r '.tasks[] | select(.id == "ha-hardware") | .proof_json.captain_words' "$dir/tasks.json")" \
    "not by a new answer: the place:ha-weekend day $day passed" "the store does not show the rule that moved the row"
  assert_equals 0 "$(jq -r 'select(.method == "POST") | .path' "$dir/requests.log" | grep -c ha-later)" "the later row was written to"
  i=$(grep -c '"method": "POST"' "$dir/requests.log")
  out=$(ft_scan "$after") || fail "second scan failed: $out"
  assert_equals "$i" "$(grep -c '"method": "POST"' "$dir/requests.log")" "a second scan wrote to the store again"
  # He re-dated the row after a scan chose it: his date stands, and nothing is written.
  printf 'The rule.\n' > "$home/words.txt"
  out=$(TASKS_AXI_FLEET_TASKS_URL="$url" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_SESSION=fm-place-day-test \
    FM_HOME="$home" "$ROOT/bin/fm-captain-hold.sh" defer-batch place:ha-weekend --until "$(jq -rn 'now + 16 * 86400 | strftime("%Y-%m-%d")')" \
    --decision-file "$home/words.txt" --missed-by "$after" --only ha-later 2>&1) || fail "defer-batch on a re-dated row failed: $out"
  assert_contains "$out" "left: ha-later (back on $next)" "a re-dated store row was not left"
  assert_equals "scheduled $next" "$(ft_row ha-later)" "a date he set since was overwritten on a Fleet Tasks home"
  assert_equals "$i" "$(grep -c '"method": "POST"' "$dir/requests.log")" "a re-dated store row was written to"
  # Brought back before its day, the row has no day to miss.
  jq '(.tasks[] | select(.id == "ha-hardware")) |= (.lane = "needs_you" | .wake_at = null)' "$dir/tasks.json" > "$dir/woken" \
    && mv "$dir/woken" "$dir/tasks.json"
  out=$(ft_scan "$after") || fail "scan after an early return failed: $out"
  out=$(ft_scan "$(jq -rn 'now + 10 * 86400 | strftime("%Y-%m-%d")')") || fail "scan after the old day failed: $out"
  assert_equals "needs_you -" "$(ft_row ha-hardware)" "a row he brought back early was moved away"
  kill "$FT_STUB_PID" 2>/dev/null
  wait "$FT_STUB_PID" 2>/dev/null
  FT_STUB_PID=
  pass "on a Fleet Tasks home a missed place day moves although the store dropped its date and only its column names the place"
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
test_missed_place_day_moves_to_the_next_one
test_place_without_a_day_is_reported_once
test_place_row_keeps_its_own_deadline
test_place_move_never_undoes_a_newer_date
test_place_row_brought_back_early_stays
test_place_deadline_on_a_place_day_and_a_failed_wake
test_busy_place_row_holds_back_nothing_else
test_overlapping_scans_move_a_place_row_once
test_fleet_tasks_place_day_moves_after_the_row_wakes
test_hung_client_probe_fails_the_scan
test_home_without_backlog_is_silent

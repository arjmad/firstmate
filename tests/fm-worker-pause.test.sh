#!/usr/bin/env bash
# Behavior tests for bin/fm-worker-pause.sh and its callers: a worker that
# waits on a captain call holds no worker slot, and takes one back only when a
# slot is free.
#
# Every case drives the real scripts against a throwaway home with real
# state/*.meta worker records. The cap is the real config/intake-spill
# `workers` declaration read through bin/fm-intake-spill.sh, the captain calls
# are real backlog rows held and answered through bin/fm-captain-hold.sh, and
# the Fleet Tasks cases run the real tasks-axi against
# tests/assets/fleet-tasks-stub.py, so no case reaches a real store.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TOOL="$ROOT/bin/fm-worker-pause.sh"
SPILL="$ROOT/bin/fm-intake-spill.sh"
STUB="$ROOT/tests/assets/fleet-tasks-stub.py"
TMP_ROOT=$(fm_test_tmproot fm-worker-pause)
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found"; exit 0; }

unset FLEET_TASKS_TOKEN TASKS_AXI_FILE TASKS_AXI_BACKEND TASKS_AXI_FLEET_TASKS_URL \
  TASKS_AXI_FLEET_TASKS_TOKEN TASKS_AXI_FLEET_TASKS_ACTOR TASKS_AXI_FLEET_TASKS_SESSION \
  TASKS_AXI_FLEET_TASKS_HARNESS TASKS_AXI_FLEET_TASKS_HOST TASKS_AXI_FLEET_TASKS_CLAIM \
  CLAUDE_CODE_SESSION_ID FM_ROOT_OVERRIDE FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE

# shellcheck source=tests/captain-hold-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-helpers.sh"

STUB_PIDS=()
stop_stubs() {
  local pid
  for pid in "${STUB_PIDS[@]:-}"; do
    [ -n "$pid" ] && kill "$pid" 2>/dev/null
  done
  return 0
}
trap 'stop_stubs; fm_test_cleanup' EXIT

run_tool() {  # <home> <args...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$TOOL" "$@"
}

spill() {  # <home>
  PATH="$1/fakebin:$PATH" FM_HOME="$1" FM_INTAKE_SPILL_LOADAVG=1 "$SPILL"
}

# A home capped at six workers, with a local secondmate to take the spill.
capped_home() {  # <name>
  local home
  home=$(make_home "$1")
  printf '%s\n' "- nextdoor - Runs docs work on this machine. (home: $TMP_ROOT/nextdoor; scope: docs work; projects: firstmate; added 2026-11-04)" \
    > "$home/data/secondmates.md"
  printf '%s\n' 'to nextdoor' 'workers 6' > "$home/config/intake-spill"
  fm_write_secondmate_meta "$home/state/nextdoor.meta" "$TMP_ROOT/nextdoor"
  printf '%s\n' "$home"
}

ships() {  # <home> <prefix> <count>
  local i=1
  while [ "$i" -le "$3" ]; do
    fm_write_meta "$1/state/$2-$i.meta" "kind=ship" "project=$1/projects/alpha"
    i=$((i + 1))
  done
}

# A worker that told firstmate it waits on the captain.
waiting_ship() {  # <home> <id>
  fm_write_meta "$1/state/$2.meta" "kind=ship" "project=$1/projects/alpha"
  printf 'needs-decision [key=q1] [on=captain] [at=1797500000]: pick A or B; choices A|B; recommend A\n' \
    > "$1/state/$2.status"
}

hold_call() {  # <home> <call-id> <origin-id>
  run_captain "$1" hold "$2" --title "Choose for $3" --reason "A or B" --kind reversible \
    --options 'A|B' --recommend A --repo sample --origin "$3" 2>> "$1/hold.err" >/dev/null \
    || fail "could not hold $2: $(cat "$1/hold.err")"
}

answer_call() {  # <home> <call-id>
  printf 'Go with A.\n' > "$1/decision.txt"
  run_captain "$1" answer "$2" --decision-file "$1/decision.txt" 2> "$1/answer.err" >/dev/null \
    || fail "could not answer $2: $(cat "$1/answer.err")"
}

test_paused_workers_hold_no_slot() {
  local home out
  home=$(capped_home counts)
  ships "$home" ship 5
  waiting_ship "$home" wait-1
  waiting_ship "$home" wait-2
  out=$(spill "$home") || fail "the placement check failed"
  assert_contains "$out" "workers: 7 (at 6 spills)" "every worker record counts before any pause"
  assert_contains "$out" "spill: yes" "seven working workers pass the cap"

  hold_call "$home" call-1 wait-1
  hold_call "$home" call-2 wait-2
  assert_contains "$(cat "$home/hold.err")" "paused: wait-1 waits on call-1 and holds no worker slot" "the hold says it paused its origin"
  [ "$(cat "$home/state/wait-2.paused-on")" = call-2 ] || fail "the hold kept no pause record for its waiting origin"
  assert_equals 5 "$(run_tool "$home" active-workers)" "two paused workers leave five active"
  out=$(spill "$home")
  assert_contains "$out" "workers: 5 (at 6 spills)" "the cap counts the working workers only"
  assert_contains "$out" "spill: no" "five active and two paused admit a sixth active worker"

  ships "$home" late 1
  out=$(spill "$home")
  assert_contains "$out" "workers: 6 (at 6 spills)" "six active beside two paused is the cap"
  assert_contains "$out" "spill: yes" "a seventh active worker is refused a slot here"
  assert_contains "$out" "6 worker records reach the 6-worker threshold" "the refusal names the count"
  assert_equals "wait-1 call-1 paused
wait-2 call-2 paused" "$(run_tool "$home" list)" "the list names each paused worker and its call"

  # A record with no worker behind it lowers nothing.
  printf 'call-1\n' > "$home/state/gone.paused-on"
  printf 'call-1\n' > "$home/state/nextdoor.paused-on"
  assert_equals 6 "$(run_tool "$home" active-workers)" "a record without a worker, or a secondmate's, is not counted"
  pass "six active workers and two paused ones fit the cap of six, and a seventh active one does not"
}

test_only_a_waiting_origin_pauses() {
  local home
  home=$(capped_home origins)
  ships "$home" busy 1
  : > "$home/state/busy-1.status"
  printf 'working [at=1797500000]: building\n' > "$home/state/busy-1.status"
  hold_call "$home" call-busy busy-1
  [ ! -e "$home/state/busy-1.paused-on" ] || fail "a worker with no open decision was paused"
  assert_contains "$(cat "$home/hold.err")" "kept: busy-1 has no open decision" "the hold says why the worker keeps its slot"
  hold_call "$home" call-none no-such-worker
  [ ! -e "$home/state/no-such-worker.paused-on" ] || fail "an origin with no worker record was paused"
  waiting_ship "$home" wait-1
  run_captain "$home" hold call-later --title "Choose later" --reason "A or B" --kind reversible \
    --repo sample --origin wait-1 --until 2099-01-01 >/dev/null 2>&1 || fail "could not hold the dated call"
  [ ! -e "$home/state/wait-1.paused-on" ] || fail "a call deferred to a date paused its origin"
  pass "a hold pauses only an origin worker that waits, on a call that is live"
}

test_resume_queues_at_the_cap() {
  local home out rc
  home=$(capped_home resume)
  ships "$home" ship 6
  waiting_ship "$home" wait-1
  waiting_ship "$home" wait-2
  hold_call "$home" call-1 wait-1
  hold_call "$home" call-2 wait-2
  assert_equals 6 "$(run_tool "$home" active-workers)" "six active beside two paused"

  # His answer arrives while all six slots are taken: the worker stays paused.
  answer_call "$home" call-1
  assert_contains "$(cat "$home/answer.err")" \
    "WORKER_PAUSE: wait-1: its call call-1 is settled, but 6 active workers reach this home's cap of 6 (config/intake-spill workers), so it stays paused and warm" \
    "the answer says the worker is queued for a slot"
  assert_equals "call-1
resume=queued" "$(cat "$home/state/wait-1.paused-on")" "the queued worker keeps its record"
  assert_equals 6 "$(run_tool "$home" active-workers)" "a queued resume takes no seventh slot"
  rc=0
  out=$(run_tool "$home" resume wait-1) || rc=$?
  expect_code 75 "$rc" "a resume at the cap is deferred"
  assert_contains "$out" "queued: wait-1 stays paused" "the deferral names the worker"
  assert_equals "" "$(run_tool "$home" sweep)" "a sweep with every slot taken changes nothing and repeats nothing"
  assert_equals 6 "$(run_tool "$home" active-workers)" "a sweep at the cap takes no seventh slot"

  # A slot frees: the queued worker takes it, and the one still waiting does not.
  rm -f "$home/state/ship-1.meta"
  out=$(run_tool "$home" sweep)
  assert_equals "WORKER_PAUSE: wait-1: its call call-1 is settled and it holds a worker slot again; steer it on" "$out" \
    "the freed slot goes to the queued worker"
  [ ! -e "$home/state/wait-1.paused-on" ] || fail "the resumed worker kept its pause record"
  [ -f "$home/state/wait-2.paused-on" ] || fail "a worker whose call is still open was resumed"
  assert_equals 6 "$(run_tool "$home" active-workers)" "the resumed worker fills the cap again"

  # A worker that pauses frees a slot for one already queued.
  answer_call "$home" call-2
  record_queued=$(sed -n 2p "$home/state/wait-2.paused-on")
  assert_equals "resume=queued" "$record_queued" "the second answer also finds every slot taken"
  waiting_ship "$home" ship-2
  hold_call "$home" call-3 ship-2
  [ ! -e "$home/state/wait-2.paused-on" ] || fail "a pause did not hand its slot to the queued worker"
  [ "$(cat "$home/state/ship-2.paused-on")" = call-3 ] || fail "the pausing worker kept no record"
  assert_equals 6 "$(run_tool "$home" active-workers)" "six active workers at every step"

  # The watcher's sweep wakes firstmate for a worker it resumed.
  answer_call "$home" call-3
  rm -f "$home/state/ship-3.meta"
  out=$(run_tool "$home" sweep --wake)
  assert_contains "$out" "WORKER_PAUSE: ship-2: its call call-3 is settled and it holds a worker slot again" "the heartbeat sweep resumes it"
  grep -q 'check: worker resumed: ship-2' "$home/state/.wake-queue" 2>/dev/null \
    || fail "the heartbeat sweep queued no wake for the worker it resumed"

  # A torn-down worker's record goes with it.
  printf 'call-9\n' > "$home/state/ship-4.paused-on"
  rm -f "$home/state/ship-4.meta"
  run_tool "$home" sweep >/dev/null
  [ ! -e "$home/state/ship-4.paused-on" ] || fail "a pause record outlived its worker"
  pass "a worker whose call is answered while six are active stays paused until a slot frees, and the cap of six active holds"
}

test_no_cap_resumes_at_once() {
  local home
  home=$(make_home uncapped)
  waiting_ship "$home" wait-1
  hold_call "$home" call-1 wait-1
  [ -f "$home/state/wait-1.paused-on" ] || fail "an uncapped home did not record the pause"
  answer_call "$home" call-1
  assert_contains "$(cat "$home/answer.err")" "WORKER_PAUSE: wait-1: its call call-1 is settled and it holds a worker slot again" \
    "with no declared cap the answer resumes the worker"
  [ ! -e "$home/state/wait-1.paused-on" ] || fail "the answered worker stayed paused in an uncapped home"
  assert_equals "resumed: wait-1 holds a worker slot" "$(run_tool "$home" resume wait-1)" "resuming a worker that is not paused is a no-op"
  pass "a home with no declared worker cap resumes a paused worker as soon as its call is answered"
}

start_stub() {
  local i=0
  STUB_DIR=$(mktemp -d "$TMP_ROOT/stub.XXXXXX")
  printf '%s\n' "$1" > "$STUB_DIR/tasks.json"
  : > "$STUB_DIR/requests.log"
  python3 -I "$STUB" "$STUB_DIR/tasks.json" "$STUB_DIR/port" "$STUB_DIR/requests.log" &
  STUB_PIDS+=("$!")
  while [ ! -s "$STUB_DIR/port" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$STUB_DIR/port" ] || fail "the Fleet Tasks stub did not start"
  STUB_URL="http://127.0.0.1:$(cat "$STUB_DIR/port")"
}

row() {  # <id> <lane> <kind> [extra-json]
  jq -cn --arg id "$1" --arg lane "$2" --arg kind "$3" --argjson extra "${4:-{\}}" \
    '{id: $id, legacy_id: null, title: "Row \($id)", body: "",
      lane: $lane, kind: $kind, repo: "firstmate", domain: "fleet", priority: "p1", owner: "fleet",
      options_json: null, created_by: "operator", created_at: "2026-12-10T12:00:00.000Z",
      updated_at: "2026-12-10T12:00:00.000Z", wake_at: null, due_at: null, asked_person: null,
      batch_tag: null, claim: null} + $extra'
}

stub_row() {  # <id> <jq-filter>
  jq -c --arg id "$1" ".tasks[] | select(.id == \$id) | $2" "$STUB_DIR/tasks.json"
}

stub_posts() {  # <path-suffix>
  jq -c --arg s "$1" 'select(.method == "POST" and (.path | endswith($s))) | .body | fromjson' "$STUB_DIR/requests.log"
}

fleet_home() {  # <name>
  local home
  home=$(make_home "$1")
  printf 'backend = "fleet-tasks"\n' > "$home/.tasks.toml"
  printf '%s\n' "$home"
}

fleet_tool() {  # <home> <args...>
  local home=$1
  shift
  (cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token \
    TASKS_AXI_FLEET_TASKS_URL="$STUB_URL" "$TOOL" "$@")
}

# Claim <id> as this home's worker, keeping its generation as a start does.
fleet_claim() {  # <home> <id>
  (cd "$TMP_ROOT" && PATH="$1/fakebin:$PATH" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$STUB_URL" \
    bash -c '. "$1/bin/fm-tasks-axi-lib.sh" && . "$1/bin/fm-backlog-transition-lib.sh" \
      && fm_backlog_start "$2/data" "$3" "$2/state"' _ "$ROOT" "$1" "$2") >/dev/null 2>&1 \
    || fail "could not claim $2 in the stub"
  [ -s "$1/state/$2.ft-claim" ] || fail "the claim of $2 kept no generation"
}

test_fleet_tasks_claim_is_paused_and_resumed() {
  local home out err help
  help=$(tasks-axi --help 2>&1 || true)
  if ! printf '%s\n' "$help" | grep -q 'renew, pause, resume'; then
    pass "skipped: the installed tasks-axi has no pause command, so the store mirror cannot run here"
    return 0
  fi
  start_stub "{\"tasks\": [$(row ft-0101 ready ship), $(row ft-0102 needs_you captain '{"owner":"arjun"}')]}"
  home=$(fleet_home ft-pause)
  fm_write_meta "$home/state/ft-0101.meta" "kind=ship" "project=$home/projects/alpha"
  fleet_claim "$home" ft-0101
  err="$home/pause.err"
  out=$(fleet_tool "$home" pause ft-0101 --on ft-0102 2> "$err") || fail "the pause failed: $(cat "$err")"
  assert_contains "$out" "paused: ft-0101 waits on ft-0102 and holds no worker slot" "the pause is confirmed"
  assert_equals '"ft-0102"' "$(stub_row ft-0101 .claim.paused_on)" "the store's claim is paused on the call"
  assert_equals '{"paused_on":"ft-0102","generation":"gen1"}' "$(stub_posts /ft-0101/pause)" "the pause names the call and the kept generation"
  cat "$err" "$home/state/ft-0101.paused-on" | grep -q 'gen[0-9]' && fail "the pause printed or stored the generation"
  assert_equals 0 "$(fleet_tool "$home" active-workers)" "the paused worker holds no slot"

  # A paused claim is still renewed, so a crashed worker's lease still lapses.
  (cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token \
    TASKS_AXI_FLEET_TASKS_URL="$STUB_URL" "$ROOT/bin/fm-ft-lease-renew.sh") >/dev/null 2>&1 || fail "the renewal failed"
  assert_equals '{"generation":"gen1","lease_minutes":1440}' "$(stub_posts /ft-0101/heartbeat)" "a paused claim's lease is renewed"
  assert_equals '"ft-0102"' "$(stub_row ft-0101 .claim.paused_on)" "the renewal leaves the pause in place"

  out=$(fleet_tool "$home" resume ft-0101 2> "$err") || fail "the resume failed: $(cat "$err")"
  assert_contains "$out" "resumed: ft-0101 holds a worker slot" "the resume is confirmed"
  assert_equals null "$(stub_row ft-0101 .claim.paused_on)" "the store's claim is resumed"
  assert_equals '{"generation":"gen1"}' "$(stub_posts /ft-0101/resume)" "the resume names the kept generation"
  [ ! -e "$home/state/ft-0101.paused-on" ] || fail "the resume kept the pause record"

  # A store that refuses the target still leaves the slot rule working.
  out=$(fleet_tool "$home" pause ft-0101 --on ft-0101-missing 2> "$err") || fail "a refused mirror failed the pause"
  assert_contains "$(cat "$err")" "Fleet Tasks did not take the pause of ft-0101" "a refused mirror is reported"
  [ -f "$home/state/ft-0101.paused-on" ] || fail "a refused mirror dropped the local pause"
  pass "a paused worker's Fleet Tasks claim is paused on its call, still renewed, and resumed with the kept generation"
}

# A tasks-axi from before the pause command: its help lists none, and it
# refuses the verb as any unknown command.
test_tasks_axi_without_pause_changes_nothing_else() {
  local home out err help
  start_stub "{\"tasks\": [$(row ft-0201 ready ship), $(row ft-0202 needs_you captain '{"owner":"arjun"}')]}"
  home=$(fleet_home ft-old-axi)
  fm_write_meta "$home/state/ft-0201.meta" "kind=ship" "project=$home/projects/alpha"
  fleet_claim "$home" ft-0201
  cat > "$home/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  pause | resume) echo "error: unknown command \$1" >&2; exit 2 ;;
  --help | -h | '')
    "$TASKS_AXI_BIN" "\$@" | sed 's/ renew, pause, resume,/ renew,/'
    exit "\${PIPESTATUS[0]}"
    ;;
esac
exec "$TASKS_AXI_BIN" "\$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  help=$(PATH="$home/fakebin:$PATH" tasks-axi --help 2>&1 || true)
  ! printf '%s\n' "$help" | grep -q ' pause' || fail "the old tasks-axi stand-in still lists pause"
  err="$home/pause.err"
  out=$(fleet_tool "$home" pause ft-0201 --on ft-0202 2> "$err") || fail "a tasks-axi without pause failed the pause: $(cat "$err")"
  assert_contains "$out" "paused: ft-0201 waits on ft-0202 and holds no worker slot" "the local pause still lands"
  assert_contains "$(cat "$err")" "this tasks-axi has no pause command" "the missing command is named once"
  assert_equals 0 "$(fleet_tool "$home" active-workers)" "the slot is free without the store"
  assert_equals "" "$(stub_posts /pause)" "no pause was sent to the store"
  out=$(fleet_tool "$home" resume ft-0201 2> "$err") || fail "a tasks-axi without resume failed the resume: $(cat "$err")"
  assert_contains "$out" "resumed: ft-0201 holds a worker slot" "the local resume still lands"
  assert_equals "" "$(cat "$err")" "a resume the store cannot take is not an error"
  assert_equals "" "$(stub_posts /resume)" "no resume was sent to the store"
  # The claim itself is untouched: its lease is still renewed.
  (cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token \
    TASKS_AXI_FLEET_TASKS_URL="$STUB_URL" "$ROOT/bin/fm-ft-lease-renew.sh") >/dev/null 2>&1 || fail "the renewal failed"
  assert_equals '{"generation":"gen1","lease_minutes":1440}' "$(stub_posts /ft-0201/heartbeat)" "the claim is still renewed"
  pass "a tasks-axi without the pause command still frees and returns the slot, and sends the store nothing"
}

test_paused_workers_hold_no_slot
test_only_a_waiting_origin_pauses
test_resume_queues_at_the_cap
test_no_cap_resumes_at_once
test_fleet_tasks_claim_is_paused_and_resumed
test_tasks_axi_without_pause_changes_nothing_else
printf '# all fm-worker-pause tests passed\n'

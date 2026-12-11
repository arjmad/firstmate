#!/usr/bin/env bash
# Behavior tests for bin/fm-tasks-axi.sh home addressing and bootstrap's
# shadow-backlog check, over the split layout where the operational home lives
# outside the code root that carries the tracked .tasks.toml.
#
# The fork these guard against: .tasks.toml names data/backlog.md relative to
# the caller's working directory, and tasks-axi writes by renaming a temp file
# over its target, so a bare tasks-axi run from the code root turns a code-root
# symlink into the home's backlog into a private regular copy. The suite proves
# that every write through bin/fm-tasks-axi.sh lands in $FM_HOME/data from the
# code root (including archiving and relative --body-file arguments),
# that the command refuses addressing it cannot keep correct, and that bootstrap
# reports any code-root copy that is not this home's own file while staying
# silent for a link into the home, an absent copy, and the single-home layout.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WRAPPER="$ROOT/bin/fm-tasks-axi.sh"
BOOTSTRAP="$ROOT/bin/fm-bootstrap.sh"
TMP_ROOT=$(fm_test_tmproot fm-tasks-axi)
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}

# The developer shell may pin any of these; each case states its own layout.
unset TASKS_AXI_FILE TASKS_AXI_BACKEND FM_HOME FM_ROOT_OVERRIDE \
  FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
# A fleet-tasks case must never reach a real Fleet Tasks store.
unset FLEET_TASKS_TOKEN TASKS_AXI_FLEET_TASKS_TOKEN TASKS_AXI_FLEET_TASKS_URL

HAVE_TASKS_AXI=0
command -v tasks-axi >/dev/null 2>&1 && HAVE_TASKS_AXI=1

empty_backlog() {  # <path>
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$1"
}

# A code root carrying the tracked .tasks.toml and an operational home beside
# it, with the code-root backlog linked into the home the way an operator
# would try to keep the two in sync.
make_split() {  # <name>; prints the case directory
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/code/data" "$dir/home/data" "$dir/home/state" "$dir/home/config"
  fm_test_tasks_toml "$dir/code/.tasks.toml"
  empty_backlog "$dir/home/data/backlog.md"
  ln -s "$dir/home/data/backlog.md" "$dir/code/data/backlog.md"
  printf '%s\n' "$dir"
}

# Run the wrapper from the code root, as firstmate does.
wrapper_from_code() {  # <case-dir> <tasks-axi args...>
  local dir=$1
  shift
  (cd "$dir/code" && FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" "$WRAPPER" "$@")
}

# Only the shadow-backlog lines matter here; the rest of a detect-only local
# bootstrap pass reports this host's toolchain, which is not under test, so it
# runs on the bare base PATH where every tool probe is a fast miss.
bootstrap_backlog_lines() {  # <code-root> [<home>]
  local code=$1 home=${2:-}
  if [ -n "$home" ]; then
    PATH="$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$code" FM_BOOTSTRAP_DETECT_ONLY=1 \
      FM_BOOTSTRAP_NETWORK=skip "$BOOTSTRAP" 2>&1 | grep '^BACKLOG_RECONCILE: code-root' || true
  else
    PATH="$BASE_PATH" FM_ROOT_OVERRIDE="$code" FM_BOOTSTRAP_DETECT_ONLY=1 \
      FM_BOOTSTRAP_NETWORK=skip "$BOOTSTRAP" 2>&1 | grep '^BACKLOG_RECONCILE: code-root' || true
  fi
}

test_guard_reports_regular_code_root_backlog() {
  local dir out
  dir=$(make_split guard-regular)
  out=$(bootstrap_backlog_lines "$dir/code" "$dir/home")
  assert_equals "" "$out" "a code-root link into this home must stay silent"

  rm "$dir/code/data/backlog.md"
  out=$(bootstrap_backlog_lines "$dir/code" "$dir/home")
  assert_equals "" "$out" "an absent code-root backlog must stay silent"

  printf '## In flight\n\n## Queued\n\n- [ ] stray: written from the code root\n\n## Done\n' \
    > "$dir/code/data/backlog.md"
  out=$(bootstrap_backlog_lines "$dir/code" "$dir/home")
  assert_contains "$out" "BACKLOG_RECONCILE: code-root $dir/code/data/backlog.md is not this home's $dir/home/data/backlog.md" \
    "a regular code-root backlog beside a separate home was not reported"
  assert_not_contains "$out" "done-archive.md" "an absent code-root archive was reported"
  pass "bootstrap reports a regular code-root backlog and stays silent for a link into the home or no copy"
}

test_guard_reports_foreign_link_and_archive() {
  local dir out
  dir=$(make_split guard-foreign)
  empty_backlog "$dir/elsewhere.md"
  rm "$dir/code/data/backlog.md"
  ln -s "$dir/elsewhere.md" "$dir/code/data/backlog.md"
  printf '## Done\n' > "$dir/code/data/done-archive.md"
  out=$(bootstrap_backlog_lines "$dir/code" "$dir/home")
  assert_contains "$out" "code-root $dir/code/data/backlog.md is not this home's" \
    "a code-root backlog linked outside this home was not reported"
  assert_contains "$out" "code-root $dir/code/data/done-archive.md is not this home's $dir/home/data/done-archive.md" \
    "a regular code-root archive beside a separate home was not reported"
  pass "bootstrap reports a code-root backlog linked elsewhere and a forked archive"
}

test_guard_silent_for_single_home() {
  local dir out
  dir="$TMP_ROOT/single-guard"
  mkdir -p "$dir/data"
  fm_test_tasks_toml "$dir/.tasks.toml"
  empty_backlog "$dir/data/backlog.md"
  printf '## Done\n' > "$dir/data/done-archive.md"
  out=$(bootstrap_backlog_lines "$dir")
  assert_equals "" "$out" "the single-home layout's own backlog was reported as a fork"
  out=$(bootstrap_backlog_lines "$dir" "$dir")
  assert_equals "" "$out" "FM_HOME naming the code root was reported as a fork"
  pass "bootstrap stays silent when the code root is the home"
}

# The end-to-end fork: a bare tasks-axi write from the code root. Whatever the
# installed tasks-axi does to the link, bootstrap must agree with the result:
# a replaced link is reported, a written-through link is not.
test_bare_tasks_axi_fork_is_detected() {
  local dir out
  dir=$(make_split bare-fork)
  (cd "$dir/code" && tasks-axi add bare-1 "written from the code root" >/dev/null 2>&1) \
    || fail "bare tasks-axi add failed in the code root"
  out=$(bootstrap_backlog_lines "$dir/code" "$dir/home")
  if [ -L "$dir/code/data/backlog.md" ]; then
    assert_grep "bare-1" "$dir/home/data/backlog.md" "a written-through link lost the row"
    assert_equals "" "$out" "a written-through link was reported as a fork"
    pass "bare tasks-axi wrote through the code-root link and bootstrap stayed silent"
  else
    assert_no_grep "bare-1" "$dir/home/data/backlog.md" "the replaced link still reached the home"
    assert_contains "$out" "code-root $dir/code/data/backlog.md is not this home's" \
      "bootstrap missed the fork a bare tasks-axi write left behind"
    pass "bare tasks-axi replaced the code-root link and bootstrap reported the fork"
  fi
}

test_wrapper_writes_through_to_home() {
  local dir i
  dir=$(make_split wrapper-home)
  for i in 1 2; do
    wrapper_from_code "$dir" add "ship-$i" "ship $i" >/dev/null || fail "add ship-$i failed"
    wrapper_from_code "$dir" start "ship-$i" >/dev/null || fail "start ship-$i failed"
    wrapper_from_code "$dir" "done" "ship-$i" >/dev/null || fail "done ship-$i failed"
  done
  wrapper_from_code "$dir" add call-1 "captain call" >/dev/null || fail "add call-1 failed"
  wrapper_from_code "$dir" hold call-1 --reason "awaiting the captain" --kind captain --until 2030-01-01 >/dev/null \
    || fail "hold call-1 failed"
  printf 'RELATIVE-BODY-MARKER\n' > "$dir/code/body.md"
  wrapper_from_code "$dir" update call-1 --body-file body.md >/dev/null \
    || fail "update with a caller-relative --body-file failed"
  wrapper_from_code "$dir" prune --keep 1 >/dev/null || fail "prune failed"

  [ -L "$dir/code/data/backlog.md" ] || fail "a wrapper write replaced the code-root link"
  [ "$dir/code/data/backlog.md" -ef "$dir/home/data/backlog.md" ] \
    || fail "the code-root link no longer names the home's backlog"
  assert_grep "call-1" "$dir/home/data/backlog.md" "the held row did not land in the home"
  assert_grep "RELATIVE-BODY-MARKER" "$dir/home/data/backlog.md" \
    "a caller-relative --body-file was not read from the caller's directory"
  assert_present "$dir/home/data/done-archive.md" "archiving did not reach the home"
  assert_grep "ship-1" "$dir/home/data/done-archive.md" "the oldest closed row was not archived in the home"
  assert_absent "$dir/code/data/done-archive.md" "archiving wrote a code-root archive"
  assert_equals "" "$(bootstrap_backlog_lines "$dir/code" "$dir/home")" \
    "bootstrap reported a fork after only wrapper writes"
  pass "fm-tasks-axi.sh writes, holds, archives, and reads relative body files through to the home from the code root"
}

# The split layout with the code root carrying the REAL committed .tasks.toml
# (read from HEAD, so an operator's local edit cannot leak in) and no code-root
# backlog link, so anything written under the code root's data/ is a leak.
# Lifecycle transitions (what spawn and teardown call) and a direct write that
# names the home's backlog with --file from the code root as its working
# directory must leave that data/ empty: the tracked config used to pin the
# archive to a cwd-relative data/done-archive.md, which sent the archive of a
# foreign --file backlog into the code root.
test_transitions_never_write_code_root_data() {
  local dir home status
  dir="$TMP_ROOT/transition-leak"
  home="$dir/home"
  mkdir -p "$dir/code/data" "$home/data" "$home/state" "$home/config"
  git -C "$ROOT" show HEAD:.tasks.toml > "$dir/code/.tasks.toml" \
    || fail "could not read the committed .tasks.toml"
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\ndone_keep = 1\n' > "$home/.tasks.toml"
  empty_backlog "$home/data/backlog.md"
  wrapper_from_code "$dir" add tl-1 "first" >/dev/null || fail "add tl-1 failed"
  wrapper_from_code "$dir" add tl-2 "second" >/dev/null || fail "add tl-2 failed"
  status=$(cd "$dir/code" && FM_HOME="$home" FM_ROOT_OVERRIDE="$dir/code" bash -c '
    . "$1/bin/fm-tasks-axi-lib.sh"
    . "$1/bin/fm-backlog-transition-lib.sh"
    for id in tl-1 tl-2; do
      fm_backlog_start "$2/data" "$id" || { echo "start $id: $FM_BACKLOG_TRANSITION_ERROR"; exit 1; }
      fm_backlog_done "$2/data" "$id" --note "closed" || { echo "done $id: $FM_BACKLOG_TRANSITION_ERROR"; exit 1; }
    done
  ' _ "$ROOT" "$home" 2>&1) || fail "lifecycle transitions failed: $status"
  assert_grep "tl-1" "$home/data/done-archive.md" "the transition archive did not land beside the home's backlog"
  assert_equals "" "$(ls -A "$dir/code/data")" "a lifecycle transition wrote under the code root's data/"

  # A direct --file write whose working directory is the code root.
  wrapper_from_code "$dir" add tl-3 "third" >/dev/null || fail "add tl-3 failed"
  wrapper_from_code "$dir" add tl-4 "fourth" >/dev/null || fail "add tl-4 failed"
  (cd "$dir/code" && tasks-axi "done" tl-3 --file "$home/data/backlog.md" --keep 0 >/dev/null 2>&1 \
    && tasks-axi "done" tl-4 --file "$home/data/backlog.md" --keep 0 >/dev/null 2>&1) \
    || fail "direct done with --file failed"
  assert_grep "tl-3" "$home/data/done-archive.md" "the direct --file archive did not land beside the home's backlog"
  assert_equals "" "$(ls -A "$dir/code/data")" "a direct --file write wrote under the code root's data/"
  pass "lifecycle transitions and --file writes from the code root leave the code root's data/ empty"
}

test_wrapper_overrides_ambient_file() {
  local dir
  dir=$(make_split wrapper-ambient)
  empty_backlog "$dir/decoy.md"
  (cd "$dir/code" && TASKS_AXI_FILE="$dir/decoy.md" FM_HOME="$dir/home" "$WRAPPER" add amb-1 "ambient" >/dev/null) \
    || fail "add under an ambient TASKS_AXI_FILE failed"
  assert_grep "amb-1" "$dir/home/data/backlog.md" "an ambient TASKS_AXI_FILE diverted the write from the home"
  assert_no_grep "amb-1" "$dir/decoy.md" "an ambient TASKS_AXI_FILE received the write"
  wrapper_from_code "$dir" >/dev/null || fail "the no-command dashboard failed"
  pass "fm-tasks-axi.sh pins the home's backlog over an ambient TASKS_AXI_FILE and serves the dashboard"
}

test_wrapper_refusals() {
  local dir out rc before
  dir=$(make_split wrapper-refuse)
  before=$(cat "$dir/home/data/backlog.md")
  out=$(wrapper_from_code "$dir" add r-1 "explicit" --file "$dir/home/data/backlog.md" 2>&1)
  rc=$?
  expect_code 2 "$rc" "--file"
  assert_contains "$out" "drop --file" "--file refusal did not explain itself"
  out=$(wrapper_from_code "$dir" list --file="$dir/home/data/backlog.md" 2>&1)
  rc=$?
  expect_code 2 "$rc" "--file="

  mv "$dir/home/data/backlog.md" "$dir/home/real-backlog.md"
  ln -s "$dir/home/real-backlog.md" "$dir/home/data/backlog.md"
  out=$(wrapper_from_code "$dir" add r-2 "through a link" 2>&1)
  rc=$?
  expect_code 2 "$rc" "symlinked home backlog"
  assert_contains "$out" "is a symlink" "the symlinked home backlog refusal did not name the link"
  [ -L "$dir/home/data/backlog.md" ] || fail "a refused call still replaced the home link"
  assert_equals "$before" "$(cat "$dir/home/real-backlog.md")" "a refused call changed the backlog"

  out=$(cd "$dir/code" && FM_HOME="$dir/missing-home" "$WRAPPER" list 2>&1)
  rc=$?
  expect_code 2 "$rc" "missing data directory"
  pass "fm-tasks-axi.sh refuses caller --file, a symlinked home backlog, and an unresolvable home"
}

# Dispatch alone moves a row to In flight, because only bin/fm-spawn.sh
# creates the task record, status file, and inbox that go with it; a row
# hand-placed there through `add --start` would count as live work nobody runs.
test_wrapper_refuses_add_start() {
  local dir out rc before
  dir=$(make_split wrapper-add-start)
  before=$(cat "$dir/home/data/backlog.md")
  out=$(wrapper_from_code "$dir" add hs-1 "hand-started" --start 2>&1)
  rc=$?
  expect_code 2 "$rc" "add --start"
  assert_contains "$out" "bin/fm-spawn.sh" "the add --start refusal did not name the dispatch path"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "a refused add --start still wrote a row"
  out=$(wrapper_from_code "$dir" create hs-c "hand-started via alias" --start 2>&1)
  rc=$?
  expect_code 2 "$rc" "create --start"
  assert_contains "$out" "bin/fm-spawn.sh" "the create --start refusal did not name the dispatch path"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "a refused create --start still wrote a row"
  wrapper_from_code "$dir" add hs-2 "queued" >/dev/null || fail "plain add was refused"
  assert_grep "hs-2" "$dir/home/data/backlog.md" "plain add did not write its row"
  wrapper_from_code "$dir" start hs-2 >/dev/null || fail "start <id> was refused"
  pass "fm-tasks-axi.sh refuses add --start while plain add and start <id> pass through"
}

# Every row added names its owner (bin/fm-backlog-owner-lib.sh): the kind's
# default, fleet, unless --owner or the body's own Owner: line names one; a
# kind=captain row must name one. A body rewrite keeps the recorded owner, and
# `owner` reads and records it.
# A kind=captain row the captain owns is his own step, so filing it holds it
# for him (through bin/fm-captain-hold.sh), keeping it out of dispatch; an
# idempotent re-add holds one filed unheld earlier. A row the fleet owns, one
# already carrying a hold of any kind, and a closed row are left as they are.
test_wrapper_holds_captain_owned_captain_rows() {
  local dir show ready out
  dir=$(make_split wrapper-captain-hold)
  out=$(wrapper_from_code "$dir" add rk-printer "Repeated: printer toner" --kind captain --owner arjun 2>&1) \
    || fail "adding a captain-owned captain row failed: $out"
  assert_not_contains "$out" "tag it with --batch" "the filing hold told the filer to tag a call it did not file as a call"
  show=$(wrapper_from_code "$dir" show rk-printer --full)
  assert_contains "$show" "held: yes" "a captain-owned captain row was not held"
  assert_contains "$show" "hold_kind: captain" "the row was not held for the captain"
  assert_contains "$show" "[arjun-only] only you can take this step: Repeated: printer toner" "the hold reason does not name the step and its arjun-only kind"
  wrapper_from_code "$dir" add --kind captain --owner arjun rk-flags-first "Flags before the id" >/dev/null \
    || fail "adding with flags before the id failed"
  assert_contains "$(wrapper_from_code "$dir" show rk-flags-first)" "held: yes" "a row added with flags before its id was not held"
  # A row filed unheld before this rule, then re-added as the responder does each run.
  (cd "$dir/home" && tasks-axi add rk-consent "Repeated: re-consent" --kind captain --body "Owner: arjun" \
    --file "$dir/home/data/backlog.md" >/dev/null) || fail "could not add the legacy row"
  wrapper_from_code "$dir" add rk-consent "Repeated: re-consent" --kind captain --owner arjun >/dev/null \
    || fail "re-adding the legacy row failed"
  assert_contains "$(wrapper_from_code "$dir" show rk-consent)" "held: yes" "a re-added unheld captain row was not held"
  wrapper_from_code "$dir" add rk-fleet "Fleet does it, reports to him" --kind captain --owner fleet >/dev/null \
    || fail "adding a fleet-owned captain row failed"
  assert_contains "$(wrapper_from_code "$dir" show rk-fleet)" "held: no" "a fleet-owned captain row was held"
  wrapper_from_code "$dir" add rk-fleet "Fleet does it, reports to him" --kind captain --owner arjun >/dev/null \
    || fail "re-adding a fleet-owned captain row failed"
  assert_contains "$(wrapper_from_code "$dir" show rk-fleet)" "held: no" "re-adding a fleet-owned row naming arjun held it"
  assert_equals fleet "$(wrapper_from_code "$dir" owner rk-fleet)" "re-adding a fleet-owned row changed its owner"
  # Rows that would qualify, but already carry a park, or a hold with no kind.
  (cd "$dir/home" && tasks-axi add rk-parked "Parked his step" --kind captain --body "Owner: arjun" \
    --file "$dir/home/data/backlog.md" >/dev/null \
    && tasks-axi hold rk-parked --reason "later" --kind parked --until 2030-01-01 --file "$dir/home/data/backlog.md" >/dev/null \
    && tasks-axi add rk-kindless "Held with no kind" --kind captain --body "Owner: arjun" \
      --file "$dir/home/data/backlog.md" >/dev/null \
    && tasks-axi hold rk-kindless --reason "waits on the bank" --until 2020-01-01 --file "$dir/home/data/backlog.md" >/dev/null) \
    || fail "could not add the already-held rows"
  wrapper_from_code "$dir" add rk-parked "Parked his step" --kind captain --owner arjun >/dev/null \
    || fail "re-adding a parked row failed"
  assert_contains "$(wrapper_from_code "$dir" show rk-parked)" "hold_kind: parked" "a parked row was re-held"
  wrapper_from_code "$dir" add rk-kindless "Held with no kind" --kind captain --owner arjun >/dev/null \
    || fail "re-adding a kindless hold failed"
  assert_contains "$(wrapper_from_code "$dir" show rk-kindless --full)" "waits on the bank" "a kindless hold was replaced"
  wrapper_from_code "$dir" add rk-help "Help read" --kind captain --owner arjun --help >/dev/null 2>&1 \
    || fail "a help read of add failed"
  assert_not_contains "$(cat "$dir/home/data/backlog.md")" "rk-help" "a help read filed or held a row"
  # rk-printer is held for the captain, so only a script that owns his calls
  # closes it through the wrapper.
  FM_TASKS_AXI_CALLER=fm-captain-hold wrapper_from_code "$dir" "done" rk-printer >/dev/null || fail "could not close rk-printer"
  wrapper_from_code "$dir" add rk-printer "Repeated: printer toner" --kind captain --owner arjun >/dev/null \
    || fail "re-adding a closed row failed"
  assert_contains "$(wrapper_from_code "$dir" show rk-printer)" "state: done" "a closed row was reopened"
  # The helper re-checks under the row's lock, so a row answered meanwhile stays answered.
  wrapper_from_code "$dir" owner rk-fleet fleet >/dev/null || fail "could not keep rk-fleet with the fleet"
  out=$(cd "$dir/code" && FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" FM_CAPTAIN_HOLD_IF_UNHELD_CAPTAIN_ROW=1 \
    "$ROOT/bin/fm-captain-hold.sh" hold rk-fleet --reason "only you can take this step: x") || fail "the guarded hold failed: $out"
  assert_contains "$out" "skipped: rk-fleet" "the guarded hold did not skip a fleet-owned row"
  assert_contains "$(wrapper_from_code "$dir" show rk-fleet)" "held: no" "the guarded hold held a fleet-owned row"
  ready=$(wrapper_from_code "$dir" ready)
  assert_not_contains "$ready" "rk-consent" "a captain-owned captain row is still dispatchable"
  assert_contains "$ready" "rk-fleet" "a fleet-owned captain row left the dispatch queue"
  pass "filing a captain-owned kind=captain row holds it for the captain, and re-adding holds one filed unheld"
}

# The jobs responder files every row with `--json`, so the filing hold reads
# the row's id from the JSON result: a new row, one already present, one
# already held and a blocked one, with stdout still one JSON document.
test_wrapper_holds_captain_rows_added_with_json() {
  local dir out show body
  dir=$(make_split wrapper-captain-json)
  body=$(printf 'Repeated problem x.hands (responder).\nOwner: arjun')
  out=$(wrapper_from_code "$dir" add rk-json "Your hands json" --kind captain --body "$body" --json) \
    || fail "a --json add of a captain-owned captain row failed: $out"
  assert_equals rk-json "$(printf '%s' "$out" | jq -r '.task.id')" "a --json add's stdout is not its JSON result"
  show=$(wrapper_from_code "$dir" show rk-json --full)
  assert_contains "$show" "held: yes" "a captain row added with --json was not held"
  assert_contains "$show" "only you can take this step: Your hands json" "the --json filing hold does not name the step"
  # Already present and unheld: the responder's next run re-adds it.
  (cd "$dir/home" && tasks-axi add rk-json-legacy "Your hands legacy" --kind captain --body "Owner: arjun" \
    --file "$dir/home/data/backlog.md" >/dev/null) || fail "could not add the legacy row"
  out=$(wrapper_from_code "$dir" add rk-json-legacy "Your hands legacy" --kind captain --body "$body" --json) \
    || fail "a --json re-add of an unheld row failed: $out"
  assert_equals true "$(printf '%s' "$out" | jq -r '.already')" "the re-add did not report the row already present"
  assert_contains "$(wrapper_from_code "$dir" show rk-json-legacy)" "held: yes" "a --json re-add of an unheld row did not hold it"
  # Already held: its hold stands as it was.
  (cd "$dir/home" && tasks-axi add rk-json-held "Your hands held" --kind captain --body "Owner: arjun" \
    --file "$dir/home/data/backlog.md" >/dev/null \
    && tasks-axi hold rk-json-held --reason "his own words" --kind captain --until 2030-01-01 \
      --file "$dir/home/data/backlog.md" >/dev/null) || fail "could not add the held row"
  wrapper_from_code "$dir" add rk-json-held "Your hands held" --kind captain --body "$body" --json >/dev/null \
    || fail "a --json re-add of a held row failed"
  show=$(wrapper_from_code "$dir" show rk-json-held --full)
  assert_contains "$show" "his own words" "a --json re-add replaced the row's hold"
  assert_not_contains "$show" "only you can take this step" "a --json re-add re-held a held row"
  # Blocked by another row: still his step, so still held.
  out=$(wrapper_from_code "$dir" add rk-json-blocked "Your hands blocked" --kind captain --body "$body" \
    --blocked-by rk-json --json) || fail "a --json add of a blocked captain row failed: $out"
  assert_equals true "$(printf '%s' "$out" | jq -r '.task.blocked')" "the fixture row is not blocked"
  assert_contains "$(wrapper_from_code "$dir" show rk-json-blocked)" "held: yes" "a blocked captain row added with --json was not held"
  pass "a --json add holds a captain-owned captain row (new, already present, blocked) and leaves a held one alone"
}

# The responder closes a row after retention has archived it; the archive
# says it is done, so the close succeeds as already done, in either format.
test_wrapper_done_on_archived_row() {
  local dir out rc
  dir=$(make_split wrapper-done-archived)
  for id in ar-old ar-new; do
    wrapper_from_code "$dir" add "$id" "Row $id" >/dev/null || fail "could not add $id"
    wrapper_from_code "$dir" "done" "$id" >/dev/null || fail "could not close $id"
  done
  wrapper_from_code "$dir" prune --keep 1 >/dev/null || fail "prune failed"
  assert_grep '- [x] ar-old - ' "$dir/home/data/done-archive.md" "retention did not archive the oldest row"
  assert_no_grep 'ar-old' "$dir/home/data/backlog.md" "the archived row is still in the backlog"
  out=$(wrapper_from_code "$dir" "done" ar-old --note "clean for 3 runs" --json) \
    || fail "done --json on an archived row failed: $out"
  assert_equals "true true done ar-old" "$(printf '%s' "$out" | jq -r '"\(.already) \(.archived) \(.task.state) \(.task.id)"')" \
    "done --json on an archived row did not report it already done"
  out=$(wrapper_from_code "$dir" close ar-old)
  rc=$?
  expect_code 0 "$rc" "close on an archived row"
  assert_equals "ok: ar-old already done (archived)" "$out" "close on an archived row did not say it is already done"
  # An id that is a prefix of an archived one, or absent, stays a refusal.
  for id in ar ar-ol ar-none; do
    out=$(wrapper_from_code "$dir" "done" "$id" --json)
    rc=$?
    expect_code 1 "$rc" "done on the unknown row $id"
    assert_contains "$out" "code: NOT_FOUND" "done on the unknown row $id lost tasks-axi's refusal"
  done
  out=$(wrapper_from_code "$dir" rm ar-old 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "rm of an archived row reported success"
  out=$(wrapper_from_code "$dir" "done" ar-new --json) || fail "done --json of a live closed row failed: $out"
  assert_equals true "$(printf '%s' "$out" | jq -r '.already')" "a repeated done lost tasks-axi's own result"
  assert_equals null "$(printf '%s' "$out" | jq -r '.archived')" "a live closed row was reported archived"
  pass "done and close of a row retention archived succeed as already done; other refusals stand"
}

# `apply <file>` sets many rows' title, batch, hold and ask as fields, never
# as body notes, and refuses the whole file before any write when one field
# cannot be set. The fixture is the four 11-23 sweep corrections that the
# one-off script left as notes (audit a7-04).
test_wrapper_apply_sets_fields_from_one_list() {
  local dir out rc show before
  dir=$(make_split wrapper-apply)
  captain() { (cd "$dir/code" && FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" "$ROOT/bin/fm-captain-hold.sh" "$@"); }
  wrapper_from_code "$dir" add ha-hands "Your hands: Home Assistant" --kind captain --owner fleet >/dev/null \
    || fail "could not add ha-hands"
  captain hold fafnir-signin --title "Sign Kempf in on Fafnir" --reason "sign in" --kind arjun-only \
    --options "Done|Not yet" --recommend Done --ask "Signed in?" >/dev/null 2>&1 || fail "could not hold fafnir-signin"
  wrapper_from_code "$dir" add ha-weekend "Home Assistant hardware weekend" >/dev/null || fail "could not add ha-weekend"
  captain hold kempf-cogs --title "Pay Kempf COGS" --reason "COGS bills" --kind arjun-only \
    --ask "Have you paid the Q1-Q3 COGS bills" >/dev/null 2>&1 || fail "could not hold kempf-cogs"
  wrapper_from_code "$dir" add vendor "Call the vendor" >/dev/null || fail "could not add vendor"
  captain hold kindless --title "A call with no kind" --reason "old style" >/dev/null 2>&1 || fail "could not hold kindless"
  mkdir -p "$dir/lists"
  cat > "$dir/lists/sweep.json" <<'JSON'
[
  {"id": "ha-hands", "batch": "place:ha-weekend",
   "hold": {"kind": "captain", "until": "2026-12-04", "reason": "do it on the HA weekend", "call": "reversible"}},
  {"id": "fafnir-signin", "batch": "place:fafnir", "hold": {"kind": "captain", "until": "2026-12-02", "reason": "with the SMITE test"}},
  {"id": "ha-weekend", "title": "Home Assistant hardware weekend; reconnect the living-room Voice PE"},
  {"id": "kempf-cogs", "ask": "Have you paid the Q2 and Q3 COGS bills"},
  {"id": "vendor", "hold": {"kind": "external", "until": "2026-12-10", "reason": "waits on the vendor reply"}}
]
JSON
  before=$(cat "$dir/home/data/backlog.md")
  out=$(cd "$dir/lists" && FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" "$WRAPPER" apply sweep.json --check) \
    || fail "apply --check of a relative list failed: $out"
  assert_contains "$out" "plan: kempf-cogs ask: Have you paid the Q2 and Q3 COGS bills" "apply --check did not print the plan"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "apply --check wrote the backlog"
  out=$(cd "$dir/lists" && FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" "$WRAPPER" apply sweep.json) \
    || fail "apply failed: $out"
  assert_contains "$out" "apply: 5 rows, 7 changes, 0 failed" "apply miscounted its changes"
  show=$(wrapper_from_code "$dir" show ha-hands --full)
  assert_contains "$show" "hold_kind: captain" "apply did not hold ha-hands for the captain"
  assert_contains "$show" "hold_until: 2026-12-04" "apply did not date ha-hands's hold"
  assert_contains "$show" "[reversible] do it on the HA weekend" "apply did not record ha-hands's reason and kind"
  assert_equals place:ha-weekend "$(wrapper_from_code "$dir" batch ha-hands)" "apply did not tag ha-hands"
  show=$(wrapper_from_code "$dir" show fafnir-signin --full)
  assert_contains "$show" "[arjun-only; options: Done|Not yet; recommended: Done; ask: Signed in?] with the SMITE test" \
    "re-holding fafnir-signin dropped its kind, choices or question"
  assert_contains "$show" "hold_until: 2026-12-02" "apply did not date fafnir-signin"
  assert_equals place:fafnir "$(wrapper_from_code "$dir" batch fafnir-signin)" "apply did not tag fafnir-signin"
  assert_contains "$(wrapper_from_code "$dir" show ha-weekend)" "reconnect the living-room Voice PE" "apply did not retitle ha-weekend"
  assert_contains "$(wrapper_from_code "$dir" show kempf-cogs --full)" "ask: Have you paid the Q2 and Q3 COGS bills] COGS bills" \
    "apply did not replace kempf-cogs's question"
  assert_grep "(hold-kind: external) (hold-until: 2026-12-10)" "$dir/home/data/backlog.md" "apply did not record the external wait"
  assert_no_grep "corrected" "$dir/home/data/backlog.md" "apply wrote a body note"
  out=$(cd "$dir/lists" && FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" "$WRAPPER" apply sweep.json) \
    || fail "a rerun of the same list failed: $out"
  assert_contains "$(wrapper_from_code "$dir" show fafnir-signin --full)" "options: Done|Not yet" "a rerun dropped the choices"
  before=$(cat "$dir/home/data/backlog.md")
  # One field nothing can set refuses the whole file, naming each refusal.
  for bad in \
    '[{"id": "vendor", "batch": "office"}]|bare legacy slug' \
    '[{"id": "vendor", "note": "x"}]|unknown field note' \
    '[{"id": "vendor", "hold": {"kind": "future", "reason": "later"}}]|needs hold.until' \
    '[{"id": "vendor", "hold": {"kind": "future", "until": "2026-12-01", "reason": "later (maybe)"}}]|parentheses' \
    '[{"id": "vendor", "ask": "Call now?"}]|needs a captain hold' \
    '[{"id": "vendor", "title": "[2026-12-01] call"}]|not a date' \
    '[{"id": "missing-row", "title": "x"}]|no backlog row missing-row' \
    '[{"id": "vendor", "title": "x"}, {"id": "vendor", "batch": "-"}]|more than one row' \
    '[{"id": "vendor"}]|names no field' \
    '[{"id": "vendor", "title": "x", "hold": {"kind": "future", "until": "2026-12-01", "reason": "r", "bogus": "1"}}]|unknown hold field bogus' \
    '[{"id": "vendor", "title": "two\nlines"}]|spans more than one line' \
    '[{"id": "vendor", "title": "two lines"}]|spans more than one line' \
    '[{"id": "vendor", "title": "   "}]|tasks-axi refuses this title' \
    '[{"id": "vendor", "title": "Call the vendor (repo: sales)"}]|canonical task tags' \
    '[{"id": "vendor", "title": "Call the vendor (since 2026-12-01)"}]|canonical task tags' \
    '[{"id": "fafnir-signin", "hold": {"kind": "captain", "reason": "[arjun-only] x"}}]|kind prefix' \
    '[{"id": "kindless", "ask": "Go?"}]|does not record' \
    '[{"id": "vendor", "title": "x"}] [{"id": "ha-weekend", "title": "y"}]|one JSON array' \
    '|one JSON array' \
    '{"id": "vendor"}|JSON array'; do
    printf '%s\n' "${bad%|*}" > "$dir/lists/bad.json"
    out=$(wrapper_from_code "$dir" apply "$dir/lists/bad.json" 2>&1)
    rc=$?
    expect_code 2 "$rc" "apply of ${bad%|*}"
    assert_contains "$out" "${bad##*|}" "apply's refusal of ${bad%|*} did not say why"
  done
  printf '[{"id": "ha-weekend", "title": "Retitled"}, {"id": "vendor", "batch": "office"}]\n' > "$dir/lists/bad.json"
  wrapper_from_code "$dir" apply "$dir/lists/bad.json" >/dev/null 2>&1
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "a refused file still changed a row it could set"
  # A value that reads like a flag is still a value.
  printf '[{"id": "vendor", "title": "--help"}]\n' > "$dir/lists/flag.json"
  wrapper_from_code "$dir" apply "$dir/lists/flag.json" >/dev/null || fail "apply of a flag-like title failed"
  assert_contains "$(wrapper_from_code "$dir" show vendor)" 'title: "--help"' "a flag-like title was not written"
  # Prose in parentheses that tasks-axi takes is not refused.
  printf '[{"id": "vendor", "title": "Call the vendor (contact: Emma)"}]\n' > "$dir/lists/prose.json"
  wrapper_from_code "$dir" apply "$dir/lists/prose.json" >/dev/null || fail "apply refused a title tasks-axi takes"
  assert_contains "$(wrapper_from_code "$dir" show vendor)" "(contact: Emma)" "a title tasks-axi takes was not written"
  pass "apply sets title, batch, hold and ask from one list as fields, and refuses a file it cannot set whole"
}

# An `add` entry files a new row from the same reviewed list, checked as
# strictly as the fields that shape it, so a batch plan files and shapes all
# its rows from one `--check`-able file (audit-1201 batch plan's Idea).
test_wrapper_apply_adds_rows() {
  local dir out rc show before bad
  dir=$(make_split wrapper-apply-add)
  printf -- '- business [direct-PR] - Business (added 2026-08-25)\n- firstmate [direct-PR] - Firstmate (added 2026-08-25)\n' \
    > "$dir/home/data/projects.md"
  wrapper_from_code "$dir" add base "Base row" --kind task >/dev/null || fail "could not add base"
  wrapper_from_code "$dir" add old "Old row" --kind task >/dev/null || fail "could not add old"
  wrapper_from_code "$dir" "done" old >/dev/null 2>&1 || fail "could not close old"
  mkdir -p "$dir/lists/bodies"
  printf 'Lower the SP daily cap to the computed value.\n' > "$dir/lists/bodies/a.md"
  printf 'Batch: office\n' > "$dir/lists/bodies/legacy.md"
  # Body files resolve against the list's directory, not the caller's.
  cat > "$dir/lists/plan.json" <<'JSON'
[
  {"id": "plan-a", "add": {"kind": "ship", "repo": "business", "title": "Lower the SP cap", "body-file": "bodies/a.md"},
   "batch": "place:office"},
  {"id": "plan-b", "add": {"kind": "task", "repo": "firstmate", "title": "Fold the rows", "blocked-by": ["plan-a", "base", "old"]}},
  {"id": "plan-b", "hold": {"kind": "future", "until": "2026-12-03", "reason": "after plan-a lands"}},
  {"id": "plan-c", "add": {"kind": "task", "title": "Pick the vendor"},
   "hold": {"kind": "captain", "reason": "pick one", "call": "reversible"}, "ask": "Which vendor?"},
  {"id": "plan-d", "add": {"kind": "task", "title": "Sign the lease"},
   "hold": {"kind": "captain", "reason": "only you sign", "call": "arjun-only"}},
  {"id": "plan-d", "ask": "Signed?"},
  {"id": "base", "title": "Base row retitled"}
]
JSON
  before=$(cat "$dir/home/data/backlog.md")
  out=$(wrapper_from_code "$dir" apply "$dir/lists/plan.json" --check) || fail "apply --check of an add list failed: $out"
  assert_contains "$out" "plan: plan-a add: ship in business - Lower the SP cap" "apply --check did not plan the add"
  assert_contains "$out" "plan: plan-b add: task in firstmate - Fold the rows (blocked by plan-a,base,old)" \
    "apply --check did not plan the blockers"
  assert_contains "$out" "plan: plan-b hold: future until 2026-12-03" "apply --check did not plan shaping an added row"
  assert_contains "$out" "plan: plan-d ask: Signed?" "apply --check did not plan an ask on a row an earlier entry holds"
  assert_contains "$out" "apply: 7 rows, 11 changes checked" "apply --check miscounted the plan"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "apply --check wrote the backlog"
  out=$(wrapper_from_code "$dir" apply "$dir/lists/plan.json") || fail "apply of an add list failed: $out"
  assert_contains "$out" "ok: apply plan-a add" "apply did not report the add"
  assert_contains "$out" "apply: 7 rows, 10 changes, 0 failed" "apply miscounted its changes"
  show=$(wrapper_from_code "$dir" show plan-a --full)
  assert_contains "$show" "kind: ship" "the added row lost its kind"
  assert_contains "$show" "repo: business" "the added row lost its repo"
  assert_contains "$show" "Lower the SP daily cap to the computed value." "the added row lost its body"
  assert_contains "$show" "Owner: fleet" "the added row was not given its owner"
  assert_equals place:office "$(wrapper_from_code "$dir" batch plan-a)" "the add entry's batch was not set"
  show=$(wrapper_from_code "$dir" show plan-b --full)
  assert_contains "$show" "plan-a" "the added row was not blocked by a row the same file added"
  assert_contains "$show" "hold_until: 2026-12-03" "a later entry did not shape the added row"
  show=$(wrapper_from_code "$dir" show plan-c --full)
  assert_contains "$show" "[reversible; ask: Which vendor?] pick one" "the added row was not held for the captain"
  assert_contains "$(wrapper_from_code "$dir" show plan-d --full)" "[arjun-only; ask: Signed?] only you sign" \
    "a later entry's ask did not ride on the hold an earlier entry set"
  assert_contains "$(wrapper_from_code "$dir" show base)" "Base row retitled" "an existing row in the add list was not set"
  # A rerun refuses: the rows now exist.
  before=$(cat "$dir/home/data/backlog.md")
  out=$(wrapper_from_code "$dir" apply "$dir/lists/plan.json" 2>&1)
  expect_code 2 "$?" "a rerun of an add list"
  assert_contains "$out" "row plan-a already exists" "a rerun did not say the row exists"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "a refused rerun changed the backlog"
  # A captain re-hold with no call keeps the recorded one for a later ask.
  cat > "$dir/lists/rehold.json" <<'JSON'
[
  {"id": "plan-e", "add": {"kind": "task", "title": "Pick the paint"},
   "hold": {"kind": "captain", "reason": "pick", "call": "reversible"}},
  {"id": "plan-e", "hold": {"kind": "captain", "reason": "pick a colour"}},
  {"id": "plan-e", "ask": "Which colour?"}
]
JSON
  out=$(wrapper_from_code "$dir" apply "$dir/lists/rehold.json") || fail "apply of a captain re-hold then an ask failed: $out"
  assert_contains "$(wrapper_from_code "$dir" show plan-e --full)" "[reversible; ask: Which colour?] pick a colour" \
    "a later ask did not ride on the call a re-hold kept"
  before=$(cat "$dir/home/data/backlog.md")
  # One add nothing can file refuses the whole file, naming why.
  for bad in \
    '[{"id": "base", "add": {"kind": "task", "title": "x"}}]|row base already exists' \
    '[{"id": "n1", "add": {"kind": "bogus", "title": "x"}}]|add.kind must be one of: ship,scout,task,noticed,idea,ops' \
    '[{"id": "n1", "add": {"kind": "ship scout", "title": "x"}}]|not ship scout' \
    '[{"id": "n1", "add": {"kind": "ship\u0000", "title": "x"}}]|NUL byte' \
    '[{"id": "n1", "add": {"kind": "captain", "title": "x"}}]|files no captain call' \
    '[{"id": "n1", "add": {"kind": "public-followup", "title": "x"}}]|tasks-axi public-followup' \
    '[{"id": "n1", "add": {"kind": "task", "repo": "nope", "title": "x"}}]|not nope' \
    '[{"id": "n0", "add": {"kind": "task", "title": "ok"}}, {"id": "n1", "add": {"kind": "task", "repo": "", "title": "x"}}]|add.repo is empty' \
    '[{"id": "n1", "add": {"kind": "task", "title": "x", "body-file": ""}}]|add.body-file is empty' \
    '[{"id": "n1", "add": {"kind": "task", "title": "x", "body-file": "bodies/missing.md"}}]|cannot read add.body-file' \
    '[{"id": "n1", "add": {"kind": "task", "title": "x", "body-file": "bodies/legacy.md"}}]|the body'\''s Batch: line' \
    '[{"id": "n1", "add": {"kind": "task", "title": "x", "blocked-by": "nowhere"}}]|blocked-by nowhere is neither' \
    '[{"id": "n1", "add": {"kind": "task", "title": "x", "blocked-by": "n2"}}, {"id": "n2", "add": {"kind": "task", "title": "y"}}]|blocked-by n2 is neither' \
    '[{"id": "n1", "add": {"kind": "task", "title": "x", "blocked-by": []}}]|add.blocked-by must be' \
    '[{"id": "n1", "add": {"kind": "task", "title": "x", "blocked-by": ["base", "base"]}}]|names an id more than once' \
    '[{"id": "n1", "add": {"kind": "task"}}]|add needs title' \
    '[{"id": "n1", "add": {"title": "x"}}]|add needs kind' \
    '[{"id": "n1", "add": {"kind": "task", "title": "x", "owner": "arjun"}}]|unknown add field owner' \
    '[{"id": "n1", "add": {"kind": "task", "title": "x"}, "title": "y"}]|title as add.title' \
    '[{"id": "n1", "add": "x"}]|add must be a JSON object' \
    '[{"id": "n1", "batch": "-"}, {"id": "n1", "add": {"kind": "task", "title": "x"}}]|only its first row may add it' \
    '[{"id": "n1", "add": {"kind": "task", "title": "x"}}, {"id": "n1", "add": {"kind": "task", "title": "x"}}]|only its first row may add it' \
    '[{"id": "n1", "add": {"kind": "task", "title": "[2026-12-01] x"}}]|not a date' \
    '[{"id": "n1", "add": {"kind": "task", "title": "--help"}}]|must not begin with -' \
    '[{"id": "n1", "add": {"kind": "task", "title": "x (repo: y)"}}]|tasks-axi refuses this add' \
    '[{"id": "n1", "add": {"kind": "task", "title": "x"}, "ask": "Go?"}]|needs a captain hold' \
    '[{"id": "n1", "add": {"kind": "task", "title": "x"}}, {"id": "n1", "ask": "Go?"}]|needs a captain hold' \
    '[{"id": "n1", "add": {"kind": "task", "title": "x"}, "hold": {"kind": "future", "until": "2026-12-09", "reason": "later"}}, {"id": "n1", "ask": "Go?"}]|needs a captain hold' \
    '[{"id": "n1", "add": {"kind": "task", "title": "x"}, "hold": {"kind": "captain", "until": "2020-01-01", "reason": "r", "call": "reversible"}}, {"id": "n1", "ask": "Go?"}]|needs a captain hold'; do
    printf '%s\n' "${bad%|*}" > "$dir/lists/bad.json"
    out=$(wrapper_from_code "$dir" apply "$dir/lists/bad.json" 2>&1)
    rc=$?
    expect_code 2 "$rc" "apply of ${bad%|*}"
    assert_contains "$out" "${bad##*|}" "apply's refusal of ${bad%|*} did not say why"
    assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "a refused add list changed the backlog: ${bad%|*}"
  done
  pass "apply's add entry files new rows checked like every field, and later entries shape them"
}

test_wrapper_owner_at_filing() {
  local dir out rc before body
  dir=$(make_split wrapper-owner)
  wrapper_from_code "$dir" add ow-ship "fleet work" --kind ship >/dev/null || fail "plain add was refused"
  assert_equals fleet "$(wrapper_from_code "$dir" owner ow-ship)" "a ship row did not default to the fleet"
  before=$(cat "$dir/home/data/backlog.md")
  out=$(wrapper_from_code "$dir" add ow-cap "his call" --kind captain 2>&1)
  rc=$?
  expect_code 2 "$rc" "add --kind captain without --owner"
  assert_contains "$out" "must name its owner" "the captain-kind refusal did not say why"
  out=$(wrapper_from_code "$dir" add ow-bad "bad owner" --owner=captain 2>&1)
  rc=$?
  expect_code 2 "$rc" "add --owner captain"
  out=$(wrapper_from_code "$dir" add ow-none "no value" --owner 2>&1)
  rc=$?
  expect_code 2 "$rc" "add --owner with no value"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "a refused add still wrote a row"
  wrapper_from_code "$dir" create ow-cap "his call" --kind captain --owner arjun --body "keep or undo" >/dev/null \
    || fail "add --owner arjun was refused"
  assert_equals arjun "$(wrapper_from_code "$dir" owner ow-cap)" "--owner arjun was not recorded"
  printf 'first line\n\nOwner: arjun\n' > "$dir/body.md"
  (cd "$dir" && FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" "$WRAPPER" add ow-file "from a file" --kind captain --body-file body.md >/dev/null) \
    || fail "a body naming its owner was refused"
  assert_equals arjun "$(wrapper_from_code "$dir" owner ow-file)" "the body's own owner line was not honored"
  wrapper_from_code "$dir" update ow-cap --body "rewritten note" >/dev/null || fail "update --body failed"
  assert_equals arjun "$(wrapper_from_code "$dir" owner ow-cap)" "a body rewrite dropped the owner"
  printf 'piped note\n' | wrapper_from_code "$dir" update ow-file --body-file - >/dev/null || fail "update --body-file - failed"
  assert_equals arjun "$(wrapper_from_code "$dir" owner ow-file)" "a piped body rewrite dropped the owner"
  body=$(wrapper_from_code "$dir" show ow-file --full)
  assert_contains "$body" "piped note" "the piped body was not written"
  out=$(wrapper_from_code "$dir" owner ow-ship arjun)
  assert_contains "$out" "ow-ship -> arjun" "owner did not record the change"
  out=$(wrapper_from_code "$dir" owner ow-ship arjun)
  assert_contains "$out" "already arjun" "a repeated owner was not a no-op"
  [ "$(grep -c '^  Owner: ' "$dir/home/data/backlog.md")" = 3 ] \
    || fail "rows do not carry exactly one owner line each: $(cat "$dir/home/data/backlog.md")"
  out=$(wrapper_from_code "$dir" owner ow-missing 2>&1)
  rc=$?
  expect_code 2 "$rc" "owner on a missing row"
  out=$(wrapper_from_code "$dir" owner ow-ship boss 2>&1)
  rc=$?
  expect_code 2 "$rc" "owner with an unknown value"
  out=$(wrapper_from_code "$dir" update --body "id last" ow-cap 2>&1)
  rc=$?
  expect_code 2 "$rc" "update with the row id after the body"
  wrapper_from_code "$dir" hold ow-file --reason "his call" --kind captain --until 2030-01-01 >/dev/null || fail "could not hold ow-file"
  out=$(wrapper_from_code "$dir" owner ow-file fleet 2>&1)
  rc=$?
  expect_code 2 "$rc" "owner fleet on a captain-held row"
  assert_contains "$out" "held for the captain" "the captain-hold refusal did not say why"
  assert_equals arjun "$(wrapper_from_code "$dir" owner ow-file)" "a refused owner change still wrote"
  printf 'his words:\nOwner: fleet\n\nOwner: fleet\n' > "$dir/fleet-body.md"
  out=$(wrapper_from_code "$dir" update ow-file --body-file "$dir/fleet-body.md" 2>&1)
  rc=$?
  expect_code 2 "$rc" "an update body naming the fleet on a captain-held row"
  wrapper_from_code "$dir" hold ow-cap --reason "his old call" --kind captain --until 2020-01-01 >/dev/null \
    || fail "could not hold ow-cap with a past date"
  out=$(wrapper_from_code "$dir" owner ow-cap fleet 2>&1)
  rc=$?
  expect_code 2 "$rc" "owner fleet on a captain hold whose date has passed"
  wrapper_from_code "$dir" add ow-quote "quoted words" --kind ship \
    --body "$(printf 'Captain said:\nOwner: arjun\n\nOwner: fleet')" >/dev/null || fail "could not add ow-quote"
  wrapper_from_code "$dir" owner ow-quote arjun >/dev/null || fail "could not record arjun on ow-quote"
  body=$(wrapper_from_code "$dir" show ow-quote --full)
  assert_contains "$body" 'Captain said:\nOwner: arjun\n\nOwner: arjun' "an owner rewrite did not keep the quoted line and replace only its own"
  [ -z "$(find "$dir/home/state" -name '.control-*.lock' 2>/dev/null)" ] \
    || fail "an owner write left its control lock behind"
  pass "fm-tasks-axi.sh names every new row's owner, keeps it through body rewrites, and reads and records it"
}

test_wrapper_single_home() {
  local dir
  dir="$TMP_ROOT/single-wrapper"
  mkdir -p "$dir/data"
  fm_test_tasks_toml "$dir/.tasks.toml"
  empty_backlog "$dir/data/backlog.md"
  (cd "$dir" && FM_ROOT_OVERRIDE="$dir" "$WRAPPER" add solo-1 "single home" >/dev/null) \
    || fail "add in the single-home layout failed"
  assert_grep "solo-1" "$dir/data/backlog.md" "the single-home layout lost its own backlog write"
  pass "fm-tasks-axi.sh keeps the single-home layout addressing its own code-root backlog"
}

# The Fleet Tasks cutover's read-only backlog: once the switch selects
# fleet-tasks, a write naming the markdown backend is refused before it reaches
# data/backlog.md, and a read of that file still runs; on the default markdown
# setting the same write lands.
test_wrapper_frozen_markdown_backlog() {
  local dir before out status
  dir="$TMP_ROOT/frozen"
  mkdir -p "$dir/data"
  printf 'backend = "fleet-tasks"\n\n[markdown]\npath = "data/backlog.md"\n' > "$dir/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n- [ ] kept-1 - Kept from before the cutover (kind: task)\n\n## Done\n' > "$dir/data/backlog.md"
  before=$(cksum < "$dir/data/backlog.md")
  for args in 'add frozen-1 Written|--backend|markdown' 'update kept-1|--title=Retitled|--backend=markdown' 'render|--backend|markdown' 'task add frozen-2 Written|--backend|markdown'; do
    IFS='|' read -r -a parts <<< "$args"
    IFS=' ' read -r -a cmd <<< "${parts[0]}"
    status=0
    out=$(cd "$TMP_ROOT" && FM_ROOT_OVERRIDE="$dir" "$WRAPPER" "${cmd[@]}" "${parts[@]:1}" 2>&1) || status=$?
    assert_equals 2 "$status" "a ${cmd[*]} naming markdown on a fleet-tasks home was not refused"
    assert_contains "$out" "$dir/data/backlog.md is read-only: the tasks-axi backend switch" "the refusal of ${cmd[*]} did not name the file and the switch"
    assert_contains "$out" "selects fleet-tasks" "the refusal of ${cmd[*]} did not say what the switch selects"
  done
  assert_equals "$before" "$(cksum < "$dir/data/backlog.md")" "a refused write changed data/backlog.md"
  out=$(cd "$TMP_ROOT" && FM_ROOT_OVERRIDE="$dir" "$WRAPPER" list --backend markdown 2>&1) \
    || fail "a read of the read-only backlog failed: $out"
  assert_contains "$out" "kept-1" "a read of the read-only backlog lost its row"
  out=$(cd "$TMP_ROOT" && FM_ROOT_OVERRIDE="$dir" "$WRAPPER" show kept-1 --backend=markdown 2>&1) \
    || fail "a show of the read-only backlog failed: $out"
  assert_contains "$out" "Kept from before the cutover" "a show of the read-only backlog lost its row"

  (cd "$TMP_ROOT" && TASKS_AXI_BACKEND=markdown FM_ROOT_OVERRIDE="$dir" "$WRAPPER" add switched-1 "Switch set back" --backend markdown >/dev/null 2>&1) \
    || fail "a write with the switch set back to markdown was refused"
  assert_grep "switched-1" "$dir/data/backlog.md" "a write with the switch set back to markdown did not land"

  dir="$TMP_ROOT/frozen-default"
  mkdir -p "$dir/data"
  fm_test_tasks_toml "$dir/.tasks.toml"
  empty_backlog "$dir/data/backlog.md"
  (cd "$TMP_ROOT" && FM_ROOT_OVERRIDE="$dir" "$WRAPPER" add default-1 "Default setting" --backend markdown >/dev/null 2>&1) \
    || fail "a --backend markdown write on the default markdown setting was refused"
  (cd "$TMP_ROOT" && FM_ROOT_OVERRIDE="$dir" "$WRAPPER" add default-2 "Default setting, no flag" >/dev/null 2>&1) \
    || fail "a plain write on the default markdown setting was refused"
  assert_grep "default-1" "$dir/data/backlog.md" "a write on the default setting did not land"
  assert_grep "default-2" "$dir/data/backlog.md" "a plain write on the default setting did not land"
  pass "fm-tasks-axi.sh keeps data/backlog.md read-only once the switch selects fleet-tasks, and writable on markdown"
}

# The opt-in superseded-ruling guard: with config/captain-name present, a hold
# or park whose reason re-cites an older dated captain quote than the newest
# one in the task's row, brief, or handled steers is refused unless the caller
# passes --cite-older-quote; with the file absent nothing is checked.
test_wrapper_hold_quote_guard() {
  local dir out rc before
  dir=$(make_split hold-quote)
  mkdir -p "$dir/home/data/q-1" "$dir/home/state/q-1.inbox/handled"
  wrapper_from_code "$dir" add q-1 "proxmox host" >/dev/null || fail "add q-1 failed"
  printf 'Arjun 2026-10-05: keep the host running\n' > "$dir/home/state/q-1.inbox/handled/001.msg"
  printf '## Progress note (2026-12-01T10:00:00Z)\nArjunx 2026-12-02 is not the captain\n' \
    > "$dir/home/data/q-1/brief.md"

  wrapper_from_code "$dir" hold q-1 --kind parked --until 2030-01-01 --reason "Arjun 2026-09-30: park it" >/dev/null \
    || fail "a hold was refused with no config/captain-name"
  wrapper_from_code "$dir" unhold q-1 >/dev/null || fail "unhold q-1 failed"

  printf '# the captain\n\nArjun\n' > "$dir/home/config/captain-name"
  before=$(cat "$dir/home/data/backlog.md")
  out=$(wrapper_from_code "$dir" hold q-1 --kind parked --until 2030-01-01 --reason "Arjun 2026-09-30: park it" 2>&1)
  rc=$?
  expect_code 2 "$rc" "older quote than a handled steer"
  assert_contains "$out" "dated 2026-09-30" "the refusal did not name the cited date"
  assert_contains "$out" "is 2026-10-05 (in $dir/home/state/q-1.inbox/handled/001.msg)" \
    "the refusal did not name the newest quote and its source"
  assert_contains "$out" "--cite-older-quote" "the refusal did not name the override"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "a refused hold changed the backlog"
  out=$(wrapper_from_code "$dir" hold q-1 --kind parked --until 2030-01-01 "--reason=Arjun, 2026-09-30: park it" 2>&1)
  rc=$?
  expect_code 2 "$rc" "older quote through --reason="

  wrapper_from_code "$dir" hold q-1 --kind parked --until 2030-01-01 --reason "Arjun 2026-09-30: park it" --cite-older-quote >/dev/null \
    || fail "--cite-older-quote did not let the older quote stand"
  assert_grep "Arjun 2026-09-30: park it" "$dir/home/data/backlog.md" "the overridden hold was not recorded"
  wrapper_from_code "$dir" unhold q-1 >/dev/null || fail "unhold q-1 failed"
  wrapper_from_code "$dir" hold q-1 --kind parked --until 2030-01-01 --reason "Arjun 2026-10-05: wait for the window" >/dev/null \
    || fail "a hold citing the newest quote was refused"
  wrapper_from_code "$dir" unhold q-1 >/dev/null || fail "unhold q-1 failed"
  wrapper_from_code "$dir" hold q-1 --kind future --until 2030-01-01 --reason "waiting on a free slot" >/dev/null \
    || fail "a hold citing no captain quote was refused"
  wrapper_from_code "$dir" unhold q-1 >/dev/null || fail "unhold q-1 failed"

  printf 'Captain ruling, Arjun on 2026-10-07: retire it\n' >> "$dir/home/data/q-1/brief.md"
  out=$(wrapper_from_code "$dir" hold q-1 --kind parked --until 2030-01-01 --reason "Arjun 2026-10-05: wait for the window" 2>&1)
  rc=$?
  expect_code 2 "$rc" "older quote than the brief"
  assert_contains "$out" "is 2026-10-07 (in $dir/home/data/q-1/brief.md)" "the brief's quote was not found"

  printf 'Arjun 2026-10-08: decided in chat\n' > "$dir/body.md"
  wrapper_from_code "$dir" update q-1 --body-file "$dir/body.md" >/dev/null || fail "update q-1 failed"
  out=$(wrapper_from_code "$dir" hold q-1 --kind parked --until 2030-01-01 --reason "Arjun 2026-10-07: retire it" 2>&1)
  rc=$?
  expect_code 2 "$rc" "older quote than the row"
  assert_contains "$out" "is 2026-10-08 (in its backlog row)" "the row's quote was not found"
  pass "fm-tasks-axi.sh refuses a hold citing an older captain quote only when config/captain-name is set, unless overridden"
}

# Row shape (bin/fm-backlog-row-lib.sh): strict hold kinds with their dates,
# no dates in titles, and Due: and Batch: lines that survive a body rewrite.
test_wrapper_row_shape() {
  local dir out rc body
  dir=$(make_split row-shape)

  out=$(wrapper_from_code "$dir" add rs-dated "[2026-11-09] call the vendor" 2>&1)
  rc=$?
  expect_code 2 "$rc" "add with a dated title"
  assert_contains "$out" "not a date" "the dated-title refusal did not say why"
  assert_no_grep "rs-dated" "$dir/home/data/backlog.md" "a refused dated title was still added"

  out=$(wrapper_from_code "$dir" add rs-bare "Call the vendor" --batch office 2>&1)
  rc=$?
  expect_code 2 "$rc" "add with a bare --batch slug"
  assert_contains "$out" "place:<name>" "the bare-slug refusal did not name the place form"
  assert_no_grep "rs-bare" "$dir/home/data/backlog.md" "a refused bare --batch slug was still added"
  wrapper_from_code "$dir" add rs-1 "Call the vendor" --due 2026-11-20 --batch place:office --body "first note" >/dev/null \
    || fail "add with --due and --batch failed"
  assert_equals 2026-11-20 "$(wrapper_from_code "$dir" due rs-1)" "add --due was not recorded"
  assert_equals place:office "$(wrapper_from_code "$dir" batch rs-1)" "add --batch was not recorded"
  assert_equals fleet "$(wrapper_from_code "$dir" owner rs-1)" "the owner was not recorded beside the row fields"
  body=$(wrapper_from_code "$dir" show rs-1 --full)
  assert_contains "$body" 'first note\n\nDue: 2026-11-20\nBatch: place:office\n\nOwner: fleet' "the row fields are not one block above the owner"

  out=$(wrapper_from_code "$dir" update rs-1 --title "[2026-11-01] call the vendor" 2>&1)
  rc=$?
  expect_code 2 "$rc" "update with a dated title"

  wrapper_from_code "$dir" update rs-1 --body "second note" >/dev/null || fail "update --body failed"
  assert_equals 2026-11-20 "$(wrapper_from_code "$dir" due rs-1)" "a body rewrite dropped the due date"
  assert_equals place:office "$(wrapper_from_code "$dir" batch rs-1)" "a body rewrite dropped the batch tag"
  assert_equals fleet "$(wrapper_from_code "$dir" owner rs-1)" "a body rewrite dropped the owner"

  out=$(wrapper_from_code "$dir" due rs-1 2026-12-01) || fail "due could not change the date"
  assert_contains "$out" "rs-1 -> 2026-12-01" "due did not report the change"
  out=$(wrapper_from_code "$dir" due rs-1 2026-12-01)
  assert_contains "$out" "already 2026-12-01" "a repeated due was not a no-op"
  wrapper_from_code "$dir" batch rs-1 - >/dev/null || fail "batch could not clear the tag"
  assert_equals - "$(wrapper_from_code "$dir" batch rs-1)" "a cleared batch tag is still recorded"
  [ "$(grep -c '^  Due: ' "$dir/home/data/backlog.md")" = 1 ] \
    || fail "the row does not carry exactly one due line: $(cat "$dir/home/data/backlog.md")"
  out=$(wrapper_from_code "$dir" due rs-1 2026-02-30 2>&1)
  rc=$?
  expect_code 2 "$rc" "due with an impossible date"
  out=$(wrapper_from_code "$dir" batch rs-1 Office 2>&1)
  rc=$?
  expect_code 2 "$rc" "batch with an uppercase tag"
  # A group names itself by structured fields: a place list or a board.
  wrapper_from_code "$dir" batch rs-1 place:office >/dev/null || fail "batch refused a place tag"
  assert_equals place:office "$(wrapper_from_code "$dir" batch rs-1)" "a place tag was not recorded"
  wrapper_from_code "$dir" batch rs-1 board:pricing-review.1111 >/dev/null || fail "batch refused a board tag"
  assert_equals board:pricing-review.1111 "$(wrapper_from_code "$dir" batch rs-1)" "a board tag was not recorded"
  for bad in office place:Office shelf:office board: place:a.b; do
    out=$(wrapper_from_code "$dir" batch rs-1 "$bad" 2>&1)
    rc=$?
    expect_code 2 "$rc" "batch with the tag $bad"
  done
  wrapper_from_code "$dir" batch rs-1 - >/dev/null || fail "batch could not clear a board tag"
  # A legacy bare tag written before the prefixes still reads, survives a body
  # rewrite, and is retagged with a prefixed one.
  out=$(wrapper_from_code "$dir" add rs-body-bare "Bare in the body" --body "$(printf 'note\n\nBatch: office')" 2>&1)
  rc=$?
  expect_code 2 "$rc" "add whose body names a bare tag"
  assert_no_grep "rs-body-bare" "$dir/home/data/backlog.md" "a body naming a bare tag was still added"
  (cd "$dir/home" && tasks-axi add rs-legacy "Legacy errand" --body "$(printf 'old note\n\nBatch: office\n\nOwner: fleet')" \
    --file "$dir/home/data/backlog.md" >/dev/null) || fail "could not seed a row whose body carries a legacy bare tag"
  assert_equals office "$(wrapper_from_code "$dir" batch rs-legacy)" "a legacy bare tag no longer reads"
  wrapper_from_code "$dir" update rs-legacy --body "new note" >/dev/null || fail "update --body of a legacy-tagged row failed"
  assert_equals office "$(wrapper_from_code "$dir" batch rs-legacy)" "a body rewrite dropped a legacy bare tag"
  wrapper_from_code "$dir" update rs-legacy --body "$(printf 'newer note\n\nBatch: office')" >/dev/null \
    || fail "a body rewrite that keeps the row's own legacy tag was refused"
  out=$(wrapper_from_code "$dir" update rs-legacy --body "$(printf 'note\n\nBatch: shed')" 2>&1)
  rc=$?
  expect_code 2 "$rc" "update whose body names a new bare tag"
  assert_equals office "$(wrapper_from_code "$dir" batch rs-legacy)" "a refused body rewrite changed the tag"
  out=$(wrapper_from_code "$dir" batch rs-legacy office 2>&1)
  rc=$?
  expect_code 2 "$rc" "re-recording a legacy bare tag"
  wrapper_from_code "$dir" batch rs-legacy place:office >/dev/null || fail "a legacy bare tag could not be retagged"
  assert_equals place:office "$(wrapper_from_code "$dir" batch rs-legacy)" "the retag was not recorded"
  [ "$(wrapper_from_code "$dir" show rs-legacy --full | grep -c 'Batch: ')" = 1 ] \
    || fail "the retag left the legacy line beside the new one: $(wrapper_from_code "$dir" show rs-legacy --full)"
  out=$(wrapper_from_code "$dir" due rs-missing 2026-12-01 2>&1)
  rc=$?
  expect_code 2 "$rc" "due on a missing row"
  out=$(wrapper_from_code "$dir" add rs-bad "Bad due" --due 2026-13-01 2>&1)
  rc=$?
  expect_code 2 "$rc" "add with an invalid --due"

  wrapper_from_code "$dir" due rs-1 - >/dev/null || fail "due could not clear the date"
  out=$(wrapper_from_code "$dir" hold rs-1 --reason "waiting" --until 2026-12-01 2>&1)
  rc=$?
  expect_code 2 "$rc" "hold without a kind"
  out=$(wrapper_from_code "$dir" hold rs-1 --reason "waiting" --kind load --until 2026-12-01 2>&1)
  rc=$?
  expect_code 2 "$rc" "hold of a kind outside the four"
  for kind in future parked; do
    out=$(wrapper_from_code "$dir" hold rs-1 --reason "waiting" --kind "$kind" 2>&1)
    rc=$?
    expect_code 2 "$rc" "a $kind hold without a date"
    assert_contains "$out" "back-on date" "the undated $kind refusal did not ask for its back-on date"
  done
  out=$(wrapper_from_code "$dir" hold rs-1 --reason "vendor reply" --kind external 2>&1)
  rc=$?
  expect_code 2 "$rc" "an external wait without a date"
  assert_contains "$out" "recheck date" "the undated external refusal did not ask for a recheck date"
  out=$(wrapper_from_code "$dir" hold rs-1 --reason "vendor reply" --kind external --until 2026-11-31 2>&1)
  rc=$?
  expect_code 2 "$rc" "an external wait with an impossible date"
  assert_no_grep "hold-kind" "$dir/home/data/backlog.md" "a refused hold still wrote"
  wrapper_from_code "$dir" hold rs-1 --reason "vendor reply" --kind external --until 2026-11-12 >/dev/null \
    || fail "a dated external wait was refused"
  assert_grep "(hold-kind: external) (hold-until: 2026-11-12)" "$dir/home/data/backlog.md" \
    "the external wait did not record its recheck date"
  wrapper_from_code "$dir" add rs-due "File the return" --due 2026-12-15 >/dev/null || fail "could not add rs-due"
  out=$(wrapper_from_code "$dir" hold rs-due --reason "after the season" --kind future 2>&1)
  rc=$?
  expect_code 2 "$rc" "a future hold with only a due date, which nothing would lift"
  wrapper_from_code "$dir" hold rs-due --reason "his call" --kind captain >/dev/null \
    || fail "a captain hold on a row with a recorded due date was refused"
  out=$(wrapper_from_code "$dir" hold --help 2>&1) || fail "hold --help was refused: $out"
  assert_not_contains "$out" "a hold needs" "hold --help ran the hold refusals"
  out=$(wrapper_from_code "$dir" hold rs-1 --reason "his call" --kind captain 2>&1)
  rc=$?
  expect_code 2 "$rc" "an undated captain hold through the wrapper"
  assert_contains "$out" "fm-captain-hold.sh hold" "the undated captain refusal did not name the captain-hold path"
  pass "fm-tasks-axi.sh keeps dates out of titles, holds to the four kinds with their dates, and keeps Due: and Batch: lines"
}

# A handoff row's close answers its handoff note (request id handoff:<id>) when
# nobody replied by hand: done carries the close's links, rm carries --reason,
# a row with no handoff note is untouched, and a reply already written stands.
test_wrapper_close_writes_handoff_reply() {
  local dir out note1 note2 note3 note4 note5 receipts
  dir=$(make_split close-reply)
  fm_test_tasks_toml "$dir/home/.tasks.toml"
  inbox() { FM_HOME="$dir/home" "$ROOT/bin/fm-inbox.sh" "$@"; }
  note_of() { python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])'; }
  reply_of() {  # <note-id>
    inbox receipts --all-pending --all-handled --all-replies | python3 -c '
import json, sys
d = json.load(sys.stdin)
for n in d["pending"] + d["handled"]:
    if n["id"] == sys.argv[1]:
        print((n.get("reply") or {}).get("body") or "NO-REPLY")' "$1"
  }
  for id in hf-done hf-rm hf-plain hf-answered; do
    wrapper_from_code "$dir" add "$id" "Handoff $id" --kind task >/dev/null || fail "could not add $id"
  done
  note1=$(inbox note --request-id handoff:hf-done --json "[claude] handoff hf-done" | note_of)
  note2=$(inbox note --request-id handoff:hf-rm --json "[claude] handoff hf-rm" | note_of)
  note3=$(inbox note --request-id handoff:hf-answered --json "[claude] handoff hf-answered" | note_of)
  inbox drain --ack "$note1" >/dev/null
  inbox reply "$note3" "Answered by hand first" >/dev/null || fail "hand reply failed"

  out=$(wrapper_from_code "$dir" "done" hf-done --pr https://github.com/o/r/pull/7 --json 2>/dev/null) \
    || fail "done hf-done failed"
  printf '%s' "$out" | python3 -c 'import json,sys; json.load(sys.stdin)' \
    || fail "done --json stdout is no longer plain JSON: $out"
  receipts=$(reply_of "$note1")
  assert_contains "$receipts" "Done: firstmate closed backlog item hf-done" "done did not write the handoff reply"
  assert_contains "$receipts" "PR: https://github.com/o/r/pull/7" "the done reply lost the PR link"

  wrapper_from_code "$dir" rm hf-rm --reason "duplicate of hf-done" >/dev/null 2>&1 || fail "rm hf-rm failed"
  receipts=$(reply_of "$note2")
  assert_contains "$receipts" "Removed: firstmate took backlog item hf-rm off its backlog" "rm did not write the handoff reply"
  assert_contains "$receipts" "Reason: duplicate of hf-done" "the rm reply lost the reason"
  assert_no_grep "hf-rm" "$dir/home/data/backlog.md" "rm --reason did not remove the row"

  out=$(wrapper_from_code "$dir" "done" hf-plain 2>&1) || fail "done hf-plain failed: $out"
  assert_not_contains "$out" "replied" "a row with no handoff note got a reply"
  assert_not_contains "$out" "not written" "a row with no handoff note warned"

  wrapper_from_code "$dir" add hf-help "Handoff hf-help" --kind task >/dev/null || fail "could not add hf-help"
  inbox note --request-id handoff:hf-help --json "[claude] handoff hf-help" >/dev/null
  wrapper_from_code "$dir" "done" hf-help --help >/dev/null 2>&1 || fail "done --help failed"
  ! grep -qs '^Done: .*hf-help' "$dir/home/state/inbox/.replies"/* \
    || fail "a help read wrote the handoff reply while the row stays open"

  wrapper_from_code "$dir" add hf-pruned "Handoff hf-pruned" --kind task >/dev/null || fail "could not add hf-pruned"
  note4=$(inbox note --request-id handoff:hf-pruned --json "[claude] handoff hf-pruned" | note_of)
  FM_HANDOFF_CLOSE_REPLY=removed wrapper_from_code "$dir" "done" hf-pruned --note "dropped by the prune" \
    >/dev/null 2>&1 || fail "done hf-pruned failed"
  receipts=$(reply_of "$note4")
  assert_contains "$receipts" "Removed: firstmate took backlog item hf-pruned" "a prune drop read as done"
  assert_contains "$receipts" "Reason: dropped by the prune" "the prune's note is not the reason"
  wrapper_from_code "$dir" add hf-skip "Handoff hf-skip" --kind task >/dev/null || fail "could not add hf-skip"
  note5=$(inbox note --request-id handoff:hf-skip --json "[claude] handoff hf-skip" | note_of)
  FM_HANDOFF_CLOSE_REPLY=skip wrapper_from_code "$dir" "done" hf-skip >/dev/null 2>&1 \
    || fail "done hf-skip failed"
  assert_equals "NO-REPLY" "$(reply_of "$note5")" "a skipped close still wrote the reply"

  wrapper_from_code "$dir" "done" hf-answered >/dev/null 2>&1 || fail "done hf-answered failed"
  assert_equals "Answered by hand first" "$(reply_of "$note3")" "the close overwrote a reply written by hand"
  pass "fm-tasks-axi.sh done and rm answer a handoff note nobody answered, and leave others alone"
}

test_guard_reports_regular_code_root_backlog
test_guard_reports_foreign_link_and_archive
test_guard_silent_for_single_home
if [ "$HAVE_TASKS_AXI" = 1 ]; then
  test_bare_tasks_axi_fork_is_detected
  test_wrapper_writes_through_to_home
  test_transitions_never_write_code_root_data
  test_wrapper_overrides_ambient_file
  test_wrapper_refusals
  test_wrapper_refuses_add_start
  test_wrapper_owner_at_filing
  test_wrapper_holds_captain_owned_captain_rows
  test_wrapper_holds_captain_rows_added_with_json
  test_wrapper_done_on_archived_row
  test_wrapper_apply_sets_fields_from_one_list
  test_wrapper_apply_adds_rows
  test_wrapper_single_home
  test_wrapper_frozen_markdown_backlog
  test_wrapper_hold_quote_guard
  test_wrapper_row_shape
  test_wrapper_close_writes_handoff_reply
else
  echo "skip: tasks-axi not found; home-addressing cases not run"
fi

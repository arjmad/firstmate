#!/usr/bin/env bash
# tests/fm-backlog-handoff.test.sh - full item-block handoff (header + indented body).
#
# The happy single-line path and broad safety refusals live in the secondmate
# lifecycle and safety suites. This file owns focused delegated-handoff
# regressions: the multi-line body contract and registry home parsing edge cases.
set -u

# shellcheck source=tests/secondmate-helpers.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/secondmate-helpers.sh"

# The move is delegated to `tasks-axi mv`, so this suite exercises the real
# binary. Skip cleanly when it is absent (matching the backend smoke suites).
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found (required by the delegated handoff path)"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-backlog-handoff)
# The Fleet Tasks stand-in a store sender case starts, stopped at exit.
STORE_STUB_PID=
trap '[ -z "$STORE_STUB_PID" ] || kill "$STORE_STUB_PID" 2>/dev/null; fm_test_cleanup' EXIT
HANDOFF_FAKEBIN=$(make_fake_tmux "$TMP_ROOT/default-fake")
export PATH="$HANDOFF_FAKEBIN:$PATH"
export FM_FAKE_TMUX_WINDOW='firstmate:fm-design'
export FM_FAKE_TMUX_LOG="$TMP_ROOT/default-tmux.log"
export FM_FAKE_TMUX_CAPTURE="$TMP_ROOT/default-fake/pane.txt"
export FM_SEND_SETTLE=0 FM_SEND_SLEEP=0 FM_SEND_RETRIES=1

iso_utc_from_epoch() {  # <epoch>
  date -u -r "$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null \
    || date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ'
}

# Seeded public-commitment expiries are computed from the running clock, so no
# absolute date here can rot into a past expiry that makes the fixture unusable.
# The obligation's own expiry stays farther out than the thread window it is
# registered against, matching the real intake ordering.
PUBLIC_FOLLOWUP_EXPIRES_AT=$(iso_utc_from_epoch $(($(date -u +%s) + 30 * 24 * 60 * 60)))
PUBLIC_OBLIGATION_EXPIRES_AT=$(iso_utc_from_epoch $(($(date -u +%s) + 60 * 24 * 60 * 60)))

setup_homes() {
  local home=$1 subhome=$2 id=${3:-design}
  mkdir -p "$home/data" "$home/state"
  seed_secondmate_home_marker "$subhome" "$id"
  local sub_abs
  sub_abs=$(cd "$subhome" && pwd -P)
  printf -- '- %s - feature work (home: %s; scope: feature work; projects: alpha; added 2026-07-09)\n' \
    "$id" "$sub_abs" > "$home/data/secondmates.md"
  cat > "$home/state/$id.meta" <<EOF
window=firstmate:fm-$id
kind=secondmate
harness=claude
backend=tmux
home=$sub_abs
worktree=$sub_abs
EOF
}

inbox_body_stream() { # <state-dir> <task-id>
  local rec
  for rec in "$1/$2.inbox"/*.msg; do
    [ -f "$rec" ] || continue
    bash -c '. "$1"; fm_task_inbox_body "$2"' _ \
      "$ROOT/bin/fm-task-inbox-lib.sh" "$rec"
  done
}

inbox_record_count() { # <state-dir> <task-id>
  find "$1/$2.inbox" -maxdepth 1 -type f -name '*.msg' 2>/dev/null | wc -l | tr -d '[:space:]'
}

doorbell_count() { # <backend-log>
  grep -cF 'Firstmate instruction waiting:' "$1" 2>/dev/null || true
}

# A live local receiver gets the routed-work instruction through its durable
# inbox record while the endpoint receives only the constant doorbell.
test_handoff_wakes_live_local_receiver() {
  local home="$TMP_ROOT/live-wake-main" sub="$TMP_ROOT/live-wake-sub" fakebin out wake_count
  setup_homes "$home" "$sub"
  mkdir -p "$sub/state" "$sub/data"
  cat > "$home/state/design.meta" <<EOF
window=firstmate:fm-design
kind=secondmate
harness=claude
backend=tmux
home=$sub
worktree=$sub
EOF
  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] wake-item - routed to a live receiver (repo: alpha)

## Done
EOF
  printf '## Queued\n\n## Done\n' > "$sub/data/backlog.md"
  # The row came in as a fleet handoff, so the move records where it went.
  mkdir -p "$home/state/inbox/.requests"
  printf '1-x\n' > "$home/state/inbox/.requests/handoff:wake-item"
  fakebin=$(make_fake_tmux "$TMP_ROOT/live-wake-fake")
  out="$TMP_ROOT/live-wake.out"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" PATH="$fakebin:$PATH" \
    FM_FAKE_TMUX_WINDOW='firstmate:fm-design' \
    FM_FAKE_TMUX_LOG="$TMP_ROOT/live-wake-tmux.log" \
    FM_FAKE_TMUX_CAPTURE="$TMP_ROOT/live-wake-fake/pane.txt" \
    FM_SEND_SETTLE=0 FM_SEND_SLEEP=0 FM_SEND_RETRIES=1 \
    "$ROOT/bin/fm-backlog-handoff.sh" design wake-item > "$out" 2>&1 \
    || fail "handoff to a live receiver failed: $(cat "$out")"
  grep -F 'wake-item' "$sub/data/backlog.md" >/dev/null \
    || fail "live receiver did not receive the routed backlog item"
  [ "$(head -n 1 "$home/state/inbox/.handed-off/wake-item" 2>/dev/null)" = design ] \
    || fail "a moved handoff row was not recorded as handed off to its secondmate"
  case "$(sed -n 2p "$home/state/inbox/.handed-off/wake-item" 2>/dev/null)" in
    ''|*[!0-9]*) fail "a moved handoff row did not record the channel offset at the move" ;;
  esac
  grep -F 'send-keys' "$TMP_ROOT/live-wake-tmux.log" >/dev/null \
    || fail "handoff did not ring the live receiver endpoint"
  assert_contains "$(inbox_body_stream "$home/state" design)" \
    'New routed work is in your backlog.' \
    "receiver inbox did not carry the routed-work instruction"
  wake_count=$(inbox_record_count "$home/state" design)
  [ "$(doorbell_count "$TMP_ROOT/live-wake-tmux.log")" -eq 1 ] \
    || fail "handoff did not ring exactly one constant receiver doorbell"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" PATH="$fakebin:$PATH" \
    FM_FAKE_TMUX_WINDOW='firstmate:fm-design' \
    FM_FAKE_TMUX_LOG="$TMP_ROOT/live-wake-tmux.log" \
    FM_FAKE_TMUX_CAPTURE="$TMP_ROOT/live-wake-fake/pane.txt" \
    FM_SEND_SETTLE=0 FM_SEND_SLEEP=0 FM_SEND_RETRIES=1 \
    "$ROOT/bin/fm-backlog-handoff.sh" design wake-item > "$TMP_ROOT/live-wake-rerun.out" 2>&1 \
    || fail "idempotent successful handoff rerun failed: $(cat "$TMP_ROOT/live-wake-rerun.out")"
  [ "$(inbox_record_count "$home/state" design)" -eq "$wake_count" ] \
    || fail "idempotent successful handoff rerun duplicated the receiver inbox record"
  [ "$(doorbell_count "$TMP_ROOT/live-wake-tmux.log")" -eq 1 ] \
    || fail "idempotent successful handoff rerun duplicated the receiver doorbell"
  pass "a routed handoff wakes once and a successful rerun stays idempotent"
}

# Run this home's fm-inbox.sh against a fixture home.
run_home_inbox() { # <home> <args...>
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-inbox.sh" "$@"
}

# Run this checkout's fm-tasks-axi.sh against a fixture home.
run_home_tasks() { # <home> <args...>
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-tasks-axi.sh" "$@"
}

# Close <id> in <home> the way teardown does: the backlog close transition,
# with the close's own flags.
run_home_close_transition() { # <home> <id> [done flag...]
  local home=$1 id=$2
  shift 2
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" bash -c '
      . "$1/bin/fm-tasks-axi-lib.sh"
      . "$1/bin/fm-backlog-transition-lib.sh"
      home=$2 id=$3
      shift 3
      fm_backlog_atomic_transition close "" "$home/state/$id.backlog-close" "$home/data" "$id" "$home/state" "$@" \
        || { printf "%s\n" "$FM_BACKLOG_TRANSITION_ERROR" >&2; exit 1; }
    ' _ "$ROOT" "$home" "$id" "$@"
}

# Publish a merge from <home> the way its merge, poll and teardown do.
run_home_merge_outcome() { # <home> <task-id> <pr-url> <origin>
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_DATA_OVERRIDE="$1/data" FM_CONFIG_OVERRIDE="$1/config" \
    bash -c '. "$1/bin/fm-merge-outcome-lib.sh"; fm_merge_outcome_report "$2" "$2/state" "$3" "$4" "$5"' \
    _ "$ROOT" "$@"
}

# A local secondmate home bound to its parent, so its scripts publish on the
# parent channel (bin/fm-parent-channel-lib.sh).
bind_mate_to_parent() { # <mate-home> <parent-home>
  mkdir -p "$1/state" "$1/data" "$1/config"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$(cd "$2" && pwd -P)" \
    > "$1/.fm-secondmate-parent"
  fm_test_tasks_toml "$1/.tasks.toml"
}

# The contract (docs/fork-decisions/2026-12-07-handoff-closes-from-the-mate-row.md):
# a row handed to a secondmate closes in the main home from the mate's own
# close of its copy, whichever way the mate closes it. Two real homes, every
# close through the entry point the mate uses for it; only the main home's
# rows are asserted. Each route that leaves its main row open is named.
test_forwarding_row_closes_by_every_route_the_mate_closes_its_copy() {
  local home="$TMP_ROOT/routes-main" sub="$TMP_ROOT/routes-sub" out route open='' forced_nid
  setup_homes "$home" "$sub"
  bind_mate_to_parent "$sub" "$home"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$sub/data/backlog.md"
  {
    printf '## In flight\n\n## Queued\n'
    for route in merge cover teardown forced refile remove raw; do
      printf -- '- [ ] r-%s - the %s route (repo: alpha) (kind: noticed)\n  The detail.\n\n  Owner: fleet\n' "$route" "$route"
    done
    printf '\n## Done\n'
  } > "$home/data/backlog.md"
  # The forced route's row answers a handoff note, which its close must leave
  # to a person in the main home too.
  forced_nid=$(run_home_inbox "$home" note --request-id handoff:r-forced --json "[claude] handoff r-forced: the forced route" \
    | jq -r .id)
  run_home_inbox "$home" drain --ack "$forced_nid" >/dev/null
  out=$(FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design \
    r-merge r-cover r-teardown r-forced r-refile r-remove r-raw 2>&1) || fail "handoff failed: $out"
  for route in merge cover teardown forced refile remove raw; do
    assert_forwarding_row "$home/data/backlog.md" "r-$route" design "the handoff left no forwarding row for r-$route"
  done

  # merge: the mate dispatched the row under its own id, its PR merged, and
  # its teardown closed the row with the PR.
  run_home_merge_outcome "$sub" r-merge https://github.com/o/alpha/pull/101 self >/dev/null 2>&1 || true
  run_home_close_transition "$sub" r-merge --pr https://github.com/o/alpha/pull/101 >/dev/null 2>&1 || true
  # cover: a ship of the mate's own carried the row on its Covers: line; the
  # ship merged and the landing closed the covered row with its PR.
  run_home_tasks "$sub" add ship-cover 'carry the cover route' --kind ship --repo alpha \
    --body 'Covers: r-cover' >/dev/null 2>&1 || true
  run_home_merge_outcome "$sub" ship-cover https://github.com/o/alpha/pull/102 self >/dev/null 2>&1 || true
  run_home_close_transition "$sub" ship-cover --pr https://github.com/o/alpha/pull/102 >/dev/null 2>&1 || true
  run_home_tasks "$sub" "done" r-cover --pr https://github.com/o/alpha/pull/102 >/dev/null 2>&1 || true
  # teardown: another home merged the PR, and the mate's teardown proved the
  # merge before any poll saw it.
  run_home_merge_outcome "$sub" r-teardown https://github.com/o/alpha/pull/103 teardown >/dev/null 2>&1 || true
  run_home_close_transition "$sub" r-teardown --pr https://github.com/o/alpha/pull/103 >/dev/null 2>&1 || true
  # forced: a forced teardown closed the row, which writes no handoff reply.
  FM_HANDOFF_CLOSE_REPLY=skip run_home_close_transition "$sub" r-forced >/dev/null 2>&1 || true
  # refile: the mate refiled the row as a new ship row and removed it; the
  # new row's merge is the outcome.
  run_home_tasks "$sub" add ship-refile 'ship the refile route' --kind ship --repo alpha >/dev/null 2>&1 || true
  run_home_tasks "$sub" rm r-refile --superseded-by ship-refile >/dev/null 2>&1 || true
  run_home_close_transition "$sub" ship-refile --pr https://github.com/o/alpha/pull/104 >/dev/null 2>&1 || true
  # remove: the mate took the row off its backlog without doing it.
  run_home_tasks "$sub" rm r-remove --reason 'the API it needs is gone' >/dev/null 2>"$TMP_ROOT/routes-remove.err" || true
  grep -qF -- 'remove it with --superseded-by <new-id> instead' "$TMP_ROOT/routes-remove.err" \
    || fail "a plain removal of a handed-in row did not name the refile form: $(cat "$TMP_ROOT/routes-remove.err")"
  # raw: a close that runs neither hook (bare tasks-axi), reported by the
  # mate's own watcher poll on the second poll that finds it closed.
  tasks-axi "done" r-raw --pr https://github.com/o/alpha/pull/105 --file "$sub/data/backlog.md" --backend markdown >/dev/null 2>&1 || true
  run_home_inbox "$sub" close-handed-off >/dev/null 2>&1 || true
  run_home_inbox "$sub" close-handed-off >/dev/null 2>&1 || true

  out=$(run_home_inbox "$home" close-handed-off 2>&1) || fail "the main home's close-handed-off failed: $out"
  for route in merge:101 cover:102 teardown:103 refile:104 raw:105; do
    grep -Eq "^- \[x\] r-${route%%:*} - Handed off to secondmate design: .*https://github\.com/o/alpha/pull/${route#*:}.* \(merged [0-9-]+\)\$" \
      "$home/data/backlog.md" || open="$open ${route%%:*}"
  done
  # A forced close leaves the handoff reply to a person, so its row closes
  # unanswered and stops being watched.
  if ! grep -Eq '^- \[x\] r-forced - Handed off to secondmate design: .*\(done [0-9-]+\)$' "$home/data/backlog.md"; then
    open="$open forced"
  elif [ -e "$home/state/inbox/.replies/$forced_nid" ] || [ -e "$home/state/inbox/.handed-off/r-forced" ]; then
    open="$open forced(answered-or-watched)"
  fi
  if grep -Eq '^- \[x\] r-remove - Failed at secondmate design: ' "$home/data/backlog.md"; then
    assert_contains "$(run_home_tasks "$home" handoff-failed r-remove 2>/dev/null)" 'the API it needs is gone' \
      "the removed row lost the mate's reason"
  else
    open="$open remove"
  fi
  [ -z "$open" ] || fail "forwarding rows left open after the mate closed its copy, by route:$open
$(grep -E '^- \[.\] r-' "$home/data/backlog.md")"
  pass "a forwarding row closes however the secondmate closes its copy"
}

# A close whose report could not reach the parent channel is reported by the
# mate's next watcher poll, from the closed row itself.
test_a_report_the_close_could_not_write_is_retried_by_the_poll() {
  local home="$TMP_ROOT/retry-main" sub="$TMP_ROOT/retry-sub" out
  setup_homes "$home" "$sub"
  bind_mate_to_parent "$sub" "$home"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$sub/data/backlog.md"
  printf '## In flight\n\n## Queued\n- [ ] r-retry - the retry route (repo: alpha)\n\n## Done\n' > "$home/data/backlog.md"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design r-retry 2>&1) || fail "handoff failed: $out"
  printf 'working [at=1794600000]: started r-retry\n' >> "$home/state/design.status"
  mv "$home/state/design.status" "$home/state/design.status.kept"
  mkdir "$home/state/design.status"
  run_home_tasks "$sub" "done" r-retry --pr https://github.com/o/alpha/pull/106 >/dev/null 2>&1 \
    || fail "the mate's close failed when only its report could not be written"
  rmdir "$home/state/design.status"
  mv "$home/state/design.status.kept" "$home/state/design.status"
  run_home_inbox "$home" close-handed-off >/dev/null 2>&1 || fail "the main home's poll failed"
  grep -Eq '^- \[ \] r-retry - ' "$home/data/backlog.md" || fail "the row closed with no report written"
  run_home_inbox "$sub" close-handed-off >/dev/null 2>&1 || fail "the mate's poll failed"
  run_home_inbox "$home" close-handed-off >/dev/null 2>&1 || fail "the main home's second poll failed"
  # The first poll that finds the row closed leaves the report to the close
  # step that may still be running; the second one writes it.
  grep -Eq '^- \[ \] r-retry - ' "$home/data/backlog.md" || fail "the mate's first poll reported a close it saw once"
  run_home_inbox "$sub" close-handed-off >/dev/null 2>&1 || fail "the mate's second poll failed"
  run_home_inbox "$home" close-handed-off >/dev/null 2>&1 || fail "the main home's third poll failed"
  grep -Eq '^- \[x\] r-retry - Handed off to secondmate design: .*https://github\.com/o/alpha/pull/106.* \(merged [0-9-]+\)$' \
    "$home/data/backlog.md" || fail "the mate's poll did not report the close: $(grep -F r-retry "$home/data/backlog.md")"
  pass "a report the close could not write is retried by the mate's poll"
}

# A row handed off before the mate recorded handed-in rows is adopted by the
# parent's --resume-pending (run at bootstrap), so its close still reports back.
test_resume_pending_adopts_a_row_handed_off_before_the_record() {
  local home="$TMP_ROOT/adopt-main" sub="$TMP_ROOT/adopt-sub" out
  setup_homes "$home" "$sub"
  bind_mate_to_parent "$sub" "$home"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$sub/data/backlog.md"
  printf '## In flight\n\n## Queued\n- [ ] r-old - an older handoff (repo: alpha)\n\n## Done\n' > "$home/data/backlog.md"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design r-old 2>&1) || fail "handoff failed: $out"
  # The state an older handoff left: no handed-in record in the mate home,
  # and a two-line marker here.
  rm -rf "$sub/state/inbox/.handed-in"
  sed -n 1,2p "$home/state/inbox/.handed-off/r-old" > "$TMP_ROOT/adopt-marker" \
    && cat "$TMP_ROOT/adopt-marker" > "$home/state/inbox/.handed-off/r-old"
  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" --resume-pending >/dev/null 2>&1 || fail "--resume-pending failed"
  [ -f "$sub/state/inbox/.handed-in/r-old" ] || fail "--resume-pending did not record the older row in the mate home"
  [ "$(sed -n 3p "$home/state/inbox/.handed-off/r-old")" = handed-in ] \
    || fail "--resume-pending did not mark the row as recorded, so every run would record it again"
  run_home_tasks "$sub" rm r-old --reason 'done by hand elsewhere' >/dev/null 2>&1 || fail "the mate's removal failed"
  run_home_inbox "$home" close-handed-off >/dev/null 2>&1 || fail "the main home's poll failed"
  grep -Eq '^- \[x\] r-old - Failed at secondmate design: ' "$home/data/backlog.md" \
    || fail "an adopted row's close did not reach the main home: $(grep -F r-old "$home/data/backlog.md")"
  pass "--resume-pending adopts a row handed off before the handed-in record"
}

# A Jade row: she follows it by its `jade-request:` line, and her one reply was
# spent at filing, so no handoff:<key> note is owed. Handing it to a secondmate
# keeps a forwarding row she still finds, and the mate's close of its copy
# closes it with the PR, its header ending in the verdict her reader parses.
test_forwarding_row_closes_with_the_mates_pr() {
  local home="$TMP_ROOT/fwd-done-main" sub="$TMP_ROOT/fwd-done-sub" out show before
  setup_homes "$home" "$sub"
  fm_test_tasks_toml "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] jade-item - build the Jade ask (repo: business) (kind: ship) (since 2026-11-27)
  Spec detail for the mate.
  Spec filler one, long enough that the request line sits past a short read.
  Spec filler two, long enough that the request line sits past a short read.
  Spec filler three, long enough that the request line sits past a short read.
  Spec filler four, long enough that the request line sits past a short read.
  Spec filler five, long enough that the request line sits past a short read.
  Spec filler six, long enough that the request line sits past a short read.
  Spec filler seven, long enough that the request line sits past a short read.
  jade-request: handoff-R-1127-01
  Batch: place:office

  Owner: fleet

## Done
EOF
  out=$(FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design jade-item 2>&1) \
    || fail "handoff of a Jade row failed: $out"
  assert_forwarding_row "$home/data/backlog.md" jade-item design "the handoff left no forwarding row"
  show=$(tasks-axi show jade-item --file "$home/data/backlog.md" --backend markdown)
  assert_contains "$show" 'jade-request: handoff-R-1127-01' "the forwarding row lost the request id its follower reads"
  assert_contains "$show" 'Handed off to secondmate design: build the Jade ask' "the forwarding row's title does not name the secondmate"
  assert_not_contains "$show" 'Spec detail' "the forwarding row copied the work's body"
  assert_not_contains "$show" 'Batch:' "the forwarding row kept a field whose actions belong to the work"
  assert_grep 'Spec detail for the mate.' "$sub/data/backlog.md" "the work did not reach the secondmate"
  [ "$(head -n 1 "$home/state/inbox/.handed-off/jade-item" 2>/dev/null)" = design ] \
    || fail "the handoff did not record where the row went"
  assert_equals 'jade-item|-|ship|business|secondmate|handed off to secondmate design|-' \
    "$(cut -f2- "$home/state/placement.log" | tr '\t' '|')" "the handoff did not log its placement=secondmate line"
  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design jade-item >/dev/null 2>&1 || true
  assert_equals 1 "$(grep -c . "$home/state/placement.log")" "a repeated handoff logged its placement twice"

  printf 'working [at=1794600000]: started jade-item\n' >> "$home/state/design.status"
  before=$(cat "$home/data/backlog.md")
  run_home_inbox "$home" close-handed-off >/dev/null 2>&1 || fail "close-handed-off failed with no outcome yet"
  [ "$before" = "$(cat "$home/data/backlog.md")" ] || fail "a nonterminal line changed the forwarding row"

  printf 'done [key=jade-item] [at=1794600200]: handoff jade-item done pr=https://github.com/o/business/pull/1002\n' \
    >> "$home/state/design.status"
  out=$(run_home_inbox "$home" close-handed-off 2>&1) || fail "close-handed-off failed: $out"
  grep -Eq '^- \[x\] jade-item - Handed off to secondmate design: .*https://github\.com/o/business/pull/1002.* \(merged [0-9-]+\)$' \
    "$home/data/backlog.md" \
    || fail "the mate's close report did not close the forwarding row with its PR and a trailing verdict: $(grep -F jade-item "$home/data/backlog.md")"
  assert_contains "$(tasks-axi show jade-item --file "$home/data/backlog.md" --backend markdown)" \
    'secondmate design reported it done' "the closed row does not say who reported it"
  [ ! -e "$home/state/inbox/.handed-off/jade-item" ] || fail "a closed forwarding row kept its handed-off record"
  before=$(cat "$home/data/backlog.md")
  printf 'done [key=jade-item] [at=1794600300]: handoff jade-item done pr=https://github.com/o/business/pull/1002\n' \
    >> "$home/state/design.status"
  run_home_inbox "$home" close-handed-off >/dev/null 2>&1 || fail "a re-read failed"
  [ "$before" = "$(cat "$home/data/backlog.md")" ] || fail "a duplicate close report changed the closed row"
  pass "a forwarding row closes with the PR the secondmate's close of its copy reports"
}

# A removed outcome closes the forwarding row as failed, not as delivered work,
# and the owed handoff note still gets its one reply through the close. The
# mate's close is final, so the row is no longer watched.
test_forwarding_row_closes_as_failed() {
  local home="$TMP_ROOT/fwd-failed-main" sub="$TMP_ROOT/fwd-failed-sub" out nid receipts before
  setup_homes "$home" "$sub"
  fm_test_tasks_toml "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] fail-item - try the risky fix on the long-titled path that runs well past eighty characters of title text (repo: alpha) (kind: ship) (since 2026-11-27)
  The detail.

## Done
EOF
  nid=$(run_home_inbox "$home" note --request-id handoff:fail-item --json "[claude] handoff fail-item: try it" \
    | jq -r .id)
  run_home_inbox "$home" drain --ack "$nid" >/dev/null
  out=$(FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design fail-item 2>&1) \
    || fail "handoff failed: $out"
  assert_forwarding_row "$home/data/backlog.md" fail-item design "the handoff left no forwarding row"
  printf 'done [key=fail-item] [at=1794600200]: handoff fail-item removed: the API refused the token\n' >> "$home/state/design.status"
  out=$(run_home_inbox "$home" close-handed-off 2>&1) || fail "close-handed-off failed: $out"
  grep -Eq '^- \[x\] fail-item - Failed at secondmate design: try the risky fix on the long-titled path that runs well past eighty characters of title text .*\(done [0-9-]+\)$' \
    "$home/data/backlog.md" \
    || fail "the removed report did not close the row as failed: $(grep -F fail-item "$home/data/backlog.md")"
  receipts=$(run_home_inbox "$home" receipts --all-replies)
  assert_contains "$receipts" 'Reason: secondmate design removed it: the API refused the token' \
    "the owed handoff note was not answered as removed with the mate's reason"
  [ ! -e "$home/state/inbox/.handed-off/fail-item" ] || fail "a closed, answered handoff kept its record"
  before=$(cat "$home/data/backlog.md")
  printf 'done [key=fail-item] [at=1794600300]: handoff fail-item removed: the API refused the token\n' >> "$home/state/design.status"
  run_home_inbox "$home" close-handed-off >/dev/null 2>&1 || fail "a re-read of the removal failed"
  [ "$before" = "$(cat "$home/data/backlog.md")" ] || fail "a duplicate removed report changed the row"
  [ "$(run_home_inbox "$home" receipts --all-replies | grep -c 'Reason: secondmate design removed it')" -eq 1 ] \
    || fail "the note's one reply changed"
  pass "a removed outcome closes the row as failed and answers the note once"
}

# A row an operator beside the helm claimed (bin/fm-tasks-axi.sh claim) is
# that operator's work, so a handoff refuses it and moves nothing.
test_handoff_refuses_a_claimed_row() {
  local home="$TMP_ROOT/claimed-main" sub="$TMP_ROOT/claimed-sub" out
  setup_homes "$home" "$sub"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$sub/data/backlog.md"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] taken-item - an operator has it (repo: alpha) (kind: ship) (hold-kind: external) (hold: claimed by t3:th-1)
  Claimed-by: t3:th-1 2026-12-07T10:00:00Z c1796637600.0a1b2c3d

## Done
EOF
  out=$(FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design taken-item 2>&1) \
    && fail "a handoff moved a claimed row: $out"
  assert_contains "$out" "refusing to hand off taken-item: it is claimed by t3:th-1" "the handoff must name the claim"
  grep -q 'taken-item' "$home/data/backlog.md" || fail "the refused handoff moved the claimed row"
  ! grep -q 'taken-item' "$sub/data/backlog.md" || fail "the claimed row reached the secondmate"
  pass "a handoff refuses a row an operator claimed"
}

# A row whose control lock someone holds (a claim in progress takes it) is
# not moved out from under that writer: the handoff waits, then refuses.
test_handoff_waits_on_a_held_row_lock() {
  local home="$TMP_ROOT/rowlock-main" sub="$TMP_ROOT/rowlock-sub" out holder
  setup_homes "$home" "$sub"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$sub/data/backlog.md"
  printf '## In flight\n\n## Queued\n- [ ] busy-item - being claimed (repo: alpha) (kind: ship)\n\n## Done\n' \
    > "$home/data/backlog.md"
  sleep 60 &
  holder=$!
  mkdir -p "$home/state/.control-busy-item.lock"
  printf '%s\n' "$holder" > "$home/state/.control-busy-item.lock/pid"
  out=$(FM_HOME="$home" FM_HANDOFF_ROW_LOCK_SECS=1 "$ROOT/bin/fm-backlog-handoff.sh" design busy-item 2>&1) \
    && { kill "$holder" 2>/dev/null; fail "a handoff moved a row whose control lock was held: $out"; }
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  assert_contains "$out" "the control lock for busy-item was not freed" "the handoff must wait on the row's lock and say so"
  grep -q 'busy-item' "$home/data/backlog.md" || fail "the refused handoff moved the row"
  ! grep -q 'busy-item' "$sub/data/backlog.md" || fail "the row reached the secondmate"
  pass "a handoff waits on a row's control lock and moves nothing while another writer holds it"
}

# A requester that follows the forwarding row (Jade reads its request line)
# reads the failure and the mate's reason from the row itself, since every
# close reads as done in the header, and a body update keeps it.
test_failed_forwarding_row_carries_the_failure() {
  local home="$TMP_ROOT/fwd-fail-line-main" sub="$TMP_ROOT/fwd-fail-line-sub" out show
  setup_homes "$home" "$sub"
  fm_test_tasks_toml "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] jade-fail - build the Jade ask (repo: business) (kind: ship) (since 2026-11-27)
  Spec detail for the mate.
  jade-request: handoff-R-1201-02

  Owner: fleet

## Done
EOF
  out=$(FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design jade-fail 2>&1) || fail "handoff failed: $out"
  printf 'done [key=jade-fail] [at=1794600200]: handoff jade-fail removed: the API refused the token\n' >> "$home/state/design.status"
  out=$(run_home_inbox "$home" close-handed-off 2>&1) || fail "close-handed-off failed: $out"
  show=$(tasks-axi show jade-fail --full --file "$home/data/backlog.md" --backend markdown)
  assert_contains "$show" 'Handoff failed: the API refused the token' \
    "the failed row does not say it failed, with the mate's reason, where its follower reads it"
  assert_contains "$show" 'jade-request: handoff-R-1201-02' "the failed row lost its request line"
  printf 'Handed off to: design\njade-request: handoff-R-1201-02\n\nOwner: fleet\n' > "$TMP_ROOT/fwd-fail-line-body"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-tasks-axi.sh" update jade-fail --body-file "$TMP_ROOT/fwd-fail-line-body" 2>&1) \
    || fail "a body update of the failed row failed: $out"
  assert_contains "$(tasks-axi show jade-fail --full --file "$home/data/backlog.md" --backend markdown)" \
    'Handoff failed: the API refused the token' "a body update dropped the failure line"
  [ ! -e "$home/state/inbox/.handed-off/jade-fail" ] || fail "a removed outcome left its row watched"

  # A row an older version closed as failed and kept watched for a later merge
  # is repaired by the mate's later done report.
  printf 'design\n%s\n' "$(wc -c < "$home/state/design.status" | tr -d ' ')" > "$home/state/inbox/.handed-off/jade-fail"
  printf 'done [key=jade-fail] [at=1794600400]: handoff jade-fail done pr=https://github.com/o/business/pull/1003\n' \
    >> "$home/state/design.status"
  out=$(run_home_inbox "$home" close-handed-off 2>&1) || fail "close-handed-off failed on the later done report: $out"
  grep -Eq '^- \[x\] jade-fail - Handed off to secondmate design: build the Jade ask .*https://github\.com/o/business/pull/1003.* \(merged [0-9-]+\)$' \
    "$home/data/backlog.md" \
    || fail "a done report after an older failure did not leave the row merged with its PR: $(grep -F jade-fail "$home/data/backlog.md")"
  assert_not_contains "$(tasks-axi show jade-fail --full --file "$home/data/backlog.md" --backend markdown)" \
    'Handoff failed:' "a done report after an older failure left the row reading as failed"
  [ ! -e "$home/state/inbox/.handed-off/jade-fail" ] || fail "a repaired row kept its handed-off record"
  pass "a failed forwarding row carries the failure and the mate's reason, and an older watched one is repaired by a done report"
}

# A removed close interrupted after the failure line was written leaves the
# row open; the next poll finishes the close without stacking a second prefix.
test_interrupted_failed_close_finishes_on_the_next_poll() {
  local home="$TMP_ROOT/fwd-fail-cut-main" sub="$TMP_ROOT/fwd-fail-cut-sub" out stub show
  setup_homes "$home" "$sub"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n- [ ] cut-item - try the fix (repo: alpha) (kind: ship)\n\n## Done\n' \
    > "$home/data/backlog.md"
  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design cut-item >/dev/null 2>&1 || fail "handoff failed"
  printf 'done [key=cut-item] [at=1794600200]: handoff cut-item removed: the API refused the token\n' >> "$home/state/design.status"
  stub="$TMP_ROOT/fwd-fail-cut-stub"
  mkdir -p "$stub"
  # shellcheck disable=SC2016 # the stub's own shell expands these
  printf '#!/usr/bin/env bash\n[ "${1:-}" != done ] || exit 1\nexec %q "$@"\n' "$(command -v tasks-axi)" > "$stub/tasks-axi"
  chmod +x "$stub/tasks-axi"
  if PATH="$stub:$PATH" run_home_inbox "$home" close-handed-off >/dev/null 2>&1; then
    fail "an interrupted failed close was not reported"
  fi
  assert_grep 'Handoff failed: the API refused the token' "$home/data/backlog.md" \
    "the interrupted close did not write the failure before the close"
  assert_grep '- [ ] cut-item - ' "$home/data/backlog.md" "the interrupted close closed the row"
  [ -e "$home/state/inbox/.handed-off/cut-item" ] || fail "an interrupted close stopped the watch"

  out=$(run_home_inbox "$home" close-handed-off 2>&1) || fail "the next poll did not finish the close: $out"
  grep -Eq '^- \[x\] cut-item - Failed at secondmate design: try the fix .*\(done [0-9-]+\)$' "$home/data/backlog.md" \
    || fail "the next poll did not close the row as failed once: $(grep -F cut-item "$home/data/backlog.md")"
  show=$(tasks-axi show cut-item --full --file "$home/data/backlog.md" --backend markdown)
  assert_contains "$show" 'held: no' "the closed row kept its hold"
  [ ! -e "$home/state/inbox/.handed-off/cut-item" ] || fail "a closed forwarding row kept its handed-off record"
  pass "an interrupted failed close finishes on the next poll"
}

# A GitLab merge request is a URL tasks-axi will not link, so the mate's close
# report still closes the forwarding row, with the URL on its note.
test_forwarding_row_closes_with_a_gitlab_merge_request() {
  local home="$TMP_ROOT/fwd-gitlab-main" sub="$TMP_ROOT/fwd-gitlab-sub" out
  setup_homes "$home" "$sub"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n- [ ] lab-item - ship on GitLab (repo: alpha)\n\n## Done\n' \
    > "$home/data/backlog.md"
  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design lab-item >/dev/null 2>&1 || fail "handoff failed"
  printf 'done [key=lab-item] [at=1794600200]: handoff lab-item done pr=https://gitlab.com/o/r/-/merge_requests/3\n' \
    >> "$home/state/design.status"
  out=$(run_home_inbox "$home" close-handed-off 2>&1) || fail "close-handed-off failed: $out"
  grep -Eq '^- \[x\] lab-item - .*\(done [0-9-]+\)$' "$home/data/backlog.md" \
    || fail "a GitLab merge did not close the forwarding row: $(grep -F lab-item "$home/data/backlog.md")"
  assert_grep 'https://gitlab.com/o/r/-/merge_requests/3' "$home/data/backlog.md" \
    "the closed row lost the merge request URL"
  [ ! -e "$home/state/inbox/.handed-off/lab-item" ] || fail "a closed forwarding row kept its handed-off record"
  pass "a GitLab merge closes the forwarding row with the URL on its note"
}

# A later handoff of the same id stays idempotent: after the mate's copy has
# left its backlog, and after the forwarding row closed, a rerun changes
# nothing; another secondmate cannot take a forwarding row; and a forwarding
# row an interrupted run lost is rebuilt from the mate's copy.
test_rehandoff_of_a_forwarded_row_is_idempotent() {
  local home="$TMP_ROOT/fwd-again-main" sub="$TMP_ROOT/fwd-again-sub" other="$TMP_ROOT/fwd-again-other"
  local out rc before sub_before other_abs
  setup_homes "$home" "$sub"
  fm_test_tasks_toml "$home/.tasks.toml"
  seed_secondmate_home_marker "$other" ops
  other_abs=$(cd "$other" && pwd -P)
  printf -- '- ops - operations (home: %s; scope: ops; projects: beta; added 2026-07-09)\n' "$other_abs" \
    >> "$home/data/secondmates.md"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] again-item - handed once (repo: alpha)
  jade-request: R-again

## Done
EOF
  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design again-item >/dev/null 2>&1 || fail "first handoff failed"
  assert_forwarding_row "$home/data/backlog.md" again-item design "the first handoff left no forwarding row"

  tasks-axi rm again-item --file "$sub/data/backlog.md" --backend markdown >/dev/null \
    || fail "could not take the mate's copy out of its backlog"
  before=$(cat "$home/data/backlog.md")
  sub_before=$(cat "$sub/data/backlog.md")
  out=$(FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design again-item 2>&1) \
    || fail "a repeat handoff after the mate's copy left failed: $out"
  assert_contains "$out" 'already handed off to design' "a repeat handoff did not report the forwarding row"
  [ "$before" = "$(cat "$home/data/backlog.md")" ] || fail "a repeat handoff changed this home's backlog"
  [ "$sub_before" = "$(cat "$sub/data/backlog.md")" ] || fail "a repeat handoff moved the forwarding row to the mate"

  rc=0
  out=$(FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" ops again-item 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "another secondmate took a forwarding row: $out"
  assert_contains "$out" 'forwarding rows of another secondmate' "the refusal does not name the forwarding row"
  [ "$before" = "$(cat "$home/data/backlog.md")" ] || fail "a refused handoff changed this home's backlog"
  [ ! -f "$other/data/backlog.md" ] \
    || assert_no_grep 'again-item' "$other/data/backlog.md" "a refused handoff reached the other secondmate"

  printf 'done [key=again-item] [at=1794600200]: handoff again-item done: answered\n' >> "$home/state/design.status"
  run_home_inbox "$home" close-handed-off >/dev/null 2>&1 || fail "close-handed-off failed"
  grep -Eq '^- \[x\] again-item - ' "$home/data/backlog.md" || fail "the close report did not close the forwarding row"
  before=$(cat "$home/data/backlog.md")
  out=$(FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design again-item 2>&1) \
    || fail "a repeat handoff of a closed forwarding row failed: $out"
  [ "$before" = "$(cat "$home/data/backlog.md")" ] || fail "a repeat handoff reopened a closed forwarding row"
  [ ! -e "$home/state/inbox/.handed-off/again-item" ] || fail "a repeat handoff re-recorded a closed forwarding row"

  # An interrupted run: the work moved, but its forwarding row was never written.
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] lost-item - moved before a crash (repo: alpha)
  jade-request: R-lost

## Done
EOF
  # An older task with the same key left a record behind; the new row's record replaces it.
  mkdir -p "$home/state/inbox/.handed-off"
  printf 'ops\n0\n' > "$home/state/inbox/.handed-off/lost-item"
  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design lost-item >/dev/null 2>&1 || fail "handoff failed"
  [ "$(head -n 1 "$home/state/inbox/.handed-off/lost-item")" = design ] \
    || fail "a new forwarding row kept an older task's handed-off record"
  [ "$(sed -n 2p "$home/state/inbox/.handed-off/lost-item")" = "$(wc -c < "$home/state/design.status" | tr -d ' ')" ] \
    || fail "a new forwarding row kept an older task's channel offset"
  tasks-axi unhold lost-item --file "$home/data/backlog.md" --backend markdown >/dev/null || fail "could not unhold"
  tasks-axi rm lost-item --file "$home/data/backlog.md" --backend markdown >/dev/null || fail "could not drop the row"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design lost-item 2>&1) \
    || fail "a rerun after an interrupted handoff failed: $out"
  assert_forwarding_row "$home/data/backlog.md" lost-item design "a rerun did not rebuild the lost forwarding row"
  assert_grep '  jade-request: R-lost' "$home/data/backlog.md" "the rebuilt row lost its request id"
  pass "re-handing a forwarded row is idempotent and never moves the forwarding row"
}

test_failed_wake_retries_when_the_item_is_already_present() {
  local home="$TMP_ROOT/retry-wake-main" sub="$TMP_ROOT/retry-wake-sub" out corr rc=0
  setup_homes "$home" "$sub"
  rm -f "$home/state/design.meta"
  mkdir -p "$sub/data"
  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] retry-item - wake must be retried (repo: alpha)

## Done
EOF
  printf '## Queued\n\n## Done\n' > "$sub/data/backlog.md"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design retry-item 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "handoff without a receiver endpoint reported success"
  assert_contains "$out" "receiver was not woken" "missing receiver failure was not observable"
  assert_grep 'retry-item' "$sub/data/backlog.md" "failed wake lost the durably handed-off item"
  corr=$(cut -d: -f2- "$home/state/.backlog-handoff-design.wake-pending")
  assert_absent "$home/state/pending-replies/.delivery-confirmed-$corr" \
    "missing endpoint was recorded as an attempted delivery"

  cat > "$home/state/design.meta" <<EOF
window=firstmate:fm-design
kind=secondmate
harness=claude
backend=tmux
home=$sub
worktree=$sub
EOF
  : > "$TMP_ROOT/default-tmux.log"
  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design retry-item > "$TMP_ROOT/retry-wake.out" 2>&1 \
    || fail "an already-present handoff did not retry its receiver wake: $(cat "$TMP_ROOT/retry-wake.out")"
  assert_contains "$(inbox_body_stream "$home/state" design)" \
    'New routed work is in your backlog.' \
    "the recovery handoff did not enqueue the receiver instruction"
  [ "$(doorbell_count "$TMP_ROOT/default-tmux.log")" -eq 1 ] \
    || fail "the recovery handoff did not ring the receiver doorbell"
  pass "a failed receiver wake is loud and retries from an already-present handoff"
}

test_known_receiver_failure_remains_retryable_after_grace() {
  local home="$TMP_ROOT/known-fail-main" sub="$TMP_ROOT/known-fail-sub"
  local basebin rejectbin="$TMP_ROOT/known-fail-reject" out corr rec_count rc=0
  setup_homes "$home" "$sub"
  mkdir -p "$sub/data" "$rejectbin"
  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] known-fail - retain delivery across a failed doorbell (repo: alpha)

## Done
EOF
  printf '## Queued\n\n## Done\n' > "$sub/data/backlog.md"
  basebin=$(make_fake_tmux "$TMP_ROOT/known-fail-fake")
  cat > "$rejectbin/tmux" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" != send-keys ] || exit 1
exec "$FM_BASE_TMUX" "$@"
SH
  chmod +x "$rejectbin/tmux"

  out=$(PATH="$rejectbin:$basebin:$PATH" FM_BASE_TMUX="$basebin/tmux" \
    FM_HOME="$home" FM_FAKE_TMUX_WINDOW='firstmate:fm-design' \
    FM_FAKE_TMUX_LOG="$TMP_ROOT/known-fail-tmux.log" \
    FM_FAKE_TMUX_CAPTURE="$TMP_ROOT/known-fail-fake/pane.txt" \
    "$ROOT/bin/fm-backlog-handoff.sh" design known-fail 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "failed advisory doorbell negated durable handoff: $out"
  assert_contains "$out" 'doorbell did not reach' \
    "failed advisory doorbell was not reported"
  assert_grep 'known-fail' "$sub/data/backlog.md" "failed doorbell lost the durable item"
  assert_contains "$(inbox_body_stream "$home/state" design)" \
    'New routed work is in your backlog.' "failed doorbell lost the durable receiver instruction"
  rec_count=$(inbox_record_count "$home/state" design)
  [ "$rec_count" -eq 1 ] || fail "failed doorbell produced $rec_count inbox records"
  corr=$(grep -l '^task_id=design$' "$home/state/pending-replies"/* 2>/dev/null | head -n 1)
  [ -n "$corr" ] || fail "durable receiver instruction lost its reply expectation"
  [ -n "$(grep '^delivered_epoch=' "$corr" | cut -d= -f2-)" ] \
    || fail "durable enqueue was not recorded as delivered"

  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design known-fail \
    > "$TMP_ROOT/known-fail-retry.out" 2>&1 \
    || fail "idempotent handoff after failed doorbell failed: $(cat "$TMP_ROOT/known-fail-retry.out")"
  [ "$(inbox_record_count "$home/state" design)" -eq "$rec_count" ] \
    || fail "retry duplicated a receiver instruction already delivered by inbox"
  pass "a failed advisory doorbell leaves the inbox delivery successful and idempotent"
}

test_known_failure_restores_retry_after_reconciliation_race() {
  local home="$TMP_ROOT/reconcile-race-main" sub="$TMP_ROOT/reconcile-race-sub"
  local basebin blockbin="$TMP_ROOT/reconcile-race-block" handoff i corr phase
  setup_homes "$home" "$sub"
  mkdir -p "$sub/data" "$blockbin"
  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] reconcile-race - retry after concurrent reconciliation (repo: alpha)

## Done
EOF
  printf '## Queued\n\n## Done\n' > "$sub/data/backlog.md"
  basebin=$(make_fake_tmux "$TMP_ROOT/reconcile-race-fake")
  cat > "$blockbin/tmux" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = send-keys ]; then
  touch "$FM_RECONCILE_RACE_ENTERED"
  while [ ! -f "$FM_RECONCILE_RACE_RELEASE" ]; do sleep 0.02; done
  exit 1
fi
exec "$FM_BASE_TMUX" "$@"
SH
  chmod +x "$blockbin/tmux"

  PATH="$blockbin:$basebin:$PATH" FM_BASE_TMUX="$basebin/tmux" FM_HOME="$home" \
    FM_RECONCILE_RACE_ENTERED="$TMP_ROOT/reconcile-race.entered" \
    FM_RECONCILE_RACE_RELEASE="$TMP_ROOT/reconcile-race.release" \
    FM_FAKE_TMUX_WINDOW='firstmate:fm-design' \
    FM_FAKE_TMUX_LOG="$TMP_ROOT/reconcile-race-tmux.log" \
    FM_FAKE_TMUX_CAPTURE="$TMP_ROOT/reconcile-race-fake/pane.txt" \
    "$ROOT/bin/fm-backlog-handoff.sh" design reconcile-race \
    > "$TMP_ROOT/reconcile-race.out" 2>&1 &
  handoff=$!
  i=0
  while [ ! -f "$TMP_ROOT/reconcile-race.entered" ]; do
    kill -0 "$handoff" 2>/dev/null || fail "reconciliation-race handoff exited before backend delivery"
    i=$((i + 1))
    [ "$i" -le 250 ] || fail "reconciliation-race handoff never reached backend delivery"
    sleep 0.02
  done
  corr=$(cut -d: -f2- "$home/state/.backlog-handoff-design.wake-pending")
  FM_PENDING_REPLY_NOW=9999999999 bash -c '
    . "$1"
    fm_pending_reply_reconcile_delivery "$2" "$3"
  ' _ "$ROOT/bin/fm-pending-reply-lib.sh" "$home/state" "$corr" \
    || fail "concurrent watcher could not reconcile the durable enqueue"
  phase=$(sed -n 's/^phase=//p' "$home/state/pending-replies/$corr")
  [ "$phase" = awaiting_report ] \
    || fail "advisory ring race changed the delivered expectation to $phase"
  touch "$TMP_ROOT/reconcile-race.release"
  wait "$handoff" || fail "failed advisory ring negated the durable enqueue"
  assert_absent "$home/state/pending-replies/.delivery-confirmed-$corr" \
    "delivered enqueue retained a recovery marker"
  [ "$(inbox_record_count "$home/state" design)" -eq 1 ] \
    || fail "advisory ring race did not retain exactly one inbox record"

  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design reconcile-race \
    > "$TMP_ROOT/reconcile-race-retry.out" 2>&1 \
    || fail "idempotent handoff after the ring race failed: $(cat "$TMP_ROOT/reconcile-race-retry.out")"
  [ "$(inbox_record_count "$home/state" design)" -eq 1 ] \
    || fail "ring-race retry duplicated the durable receiver instruction"
  pass "concurrent reconciliation treats enqueue as delivery despite a failed advisory ring"
}

test_move_crash_keeps_wake_pending_for_recovery() {
  local home="$TMP_ROOT/move-crash-main" sub="$TMP_ROOT/move-crash-sub"
  local fakebin="$TMP_ROOT/move-crash-fakebin" real_tasks rc=0 prepared_state
  setup_homes "$home" "$sub"
  mkdir -p "$sub/data" "$fakebin"
  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] crash-item - survive the post-move crash (repo: alpha)

## Done
EOF
  printf '## Queued\n\n## Done\n' > "$sub/data/backlog.md"
  real_tasks=$(command -v tasks-axi)
  fm_fake_crash_injector "$fakebin"
  cat > "$fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
"$FM_REAL_TASKS_AXI" "$@"
rc=$?
case " $* " in
  *" --file "*" --to "*)
    if [ "$rc" -eq 0 ] && [ "${1:-}" = mv ]; then
      # Crash AFTER the durable move lands, and only return once the handoff is
      # observably gone so it cannot run its own post-move bookkeeping.
      handoff_pid=$(ps -o ppid= -p "$PPID" | tr -d '[:space:]')
      fm-crash-inject "$handoff_pid" || exit 1
    fi
    ;;
esac
exit "$rc"
SH
  chmod +x "$fakebin/tasks-axi"

  set +e
  FM_REAL_TASKS_AXI="$real_tasks" PATH="$fakebin:$PATH" FM_HOME="$home" \
    "$ROOT/bin/fm-backlog-handoff.sh" design crash-item > "$TMP_ROOT/move-crash.out" 2>&1
  rc=$?
  set +e
  [ "$rc" -ne 0 ] || fail "post-move crash fixture unexpectedly reported success"
  assert_grep 'crash-item' "$sub/data/backlog.md" "post-move crash did not leave the item durable"
  assert_present "$home/state/.backlog-handoff-design.wake-pending" \
    "post-move crash lost receiver wake intent"
  prepared_state=$(cat "$home/state/.backlog-handoff-design.wake-pending")
  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] unrelated-move - still waiting in the main backlog (repo: alpha)

## Done
EOF
  rc=0
  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design unrelated-move \
    > "$TMP_ROOT/move-crash-unrelated.out" 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "unrelated moving handoff discarded a post-move prepared wake"
  assert_contains "$(cat "$TMP_ROOT/move-crash-unrelated.out")" \
    'belongs to a different routed batch' \
    "unrelated handoff did not surface the unresolved prepared batch"
  [ "$(cat "$home/state/.backlog-handoff-design.wake-pending")" = "$prepared_state" ] \
    || fail "unrelated moving handoff changed the post-move prepared wake"
  assert_grep 'unrelated-move' "$home/data/backlog.md" \
    "unrelated moving handoff changed its source item before resolving the older wake"
  assert_no_grep 'unrelated-move' "$sub/data/backlog.md" \
    "unrelated moving handoff moved work despite the unresolved older wake"

  : > "$TMP_ROOT/default-tmux.log"
  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design crash-item \
    > "$TMP_ROOT/move-crash-retry.out" 2>&1 \
    || fail "post-move crash recovery failed: $(cat "$TMP_ROOT/move-crash-retry.out")"
  assert_contains "$(inbox_body_stream "$home/state" design)" \
    'New routed work is in your backlog.' \
    "post-move crash recovery did not enqueue the receiver instruction"
  [ "$(doorbell_count "$TMP_ROOT/default-tmux.log")" -eq 1 ] \
    || fail "post-move crash recovery did not ring the receiver doorbell"
  assert_absent "$home/state/.backlog-handoff-design.wake-pending" \
    "confirmed crash recovery left receiver wake pending"
  pass "a post-move crash preserves wake intent for an idempotent retry"
}

test_pre_move_crash_does_not_wake_until_move_lands() {
  local home="$TMP_ROOT/pre-move-crash-main" sub="$TMP_ROOT/pre-move-crash-sub"
  local fakebin="$TMP_ROOT/pre-move-crash-fakebin" real_tasks rc=0 wake_count
  setup_homes "$home" "$sub"
  mkdir -p "$sub/data" "$fakebin"
  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] pre-move-crash - wake only after durable move (repo: alpha)

## Done
EOF
  printf '## Queued\n\n## Done\n' > "$sub/data/backlog.md"
  real_tasks=$(command -v tasks-axi)
  fm_fake_crash_injector "$fakebin"
  cat > "$fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" --file "*" --to "*)
    if [ "${1:-}" = mv ]; then
      # Crash BEFORE the move and never run it. This fake outlives the handoff
      # it kills, so delegating to the real binary at all - even after a pause -
      # lets an orphan complete the move the case requires left undone.
      handoff_pid=$(ps -o ppid= -p "$PPID" | tr -d '[:space:]')
      fm-crash-inject "$handoff_pid" || exit 1
      exit 137
    fi
    ;;
esac
exec "$FM_REAL_TASKS_AXI" "$@"
SH
  chmod +x "$fakebin/tasks-axi"
  : > "$TMP_ROOT/default-tmux.log"

  set +e
  FM_REAL_TASKS_AXI="$real_tasks" PATH="$fakebin:$PATH" FM_HOME="$home" \
    "$ROOT/bin/fm-backlog-handoff.sh" design pre-move-crash > "$TMP_ROOT/pre-move-crash.out" 2>&1
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "pre-move crash fixture unexpectedly reported success"
  assert_grep 'pre-move-crash' "$home/data/backlog.md" "pre-move crash changed the source backlog"
  assert_no_grep 'pre-move-crash' "$sub/data/backlog.md" "pre-move crash changed the destination backlog"
  assert_present "$home/state/.backlog-handoff-design.wake-pending" \
    "pre-move crash lost its prepared wake intent"

  cat > "$sub/data/backlog.md" <<'EOF'
## Queued
- [ ] unrelated-ready - already durable from another handoff (repo: alpha)

## Done
EOF
  rc=0
  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design unrelated-ready \
    > "$TMP_ROOT/pre-move-unrelated.out" 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "unrelated handoff accepted another batch's prepared wake"
  assert_contains "$(cat "$TMP_ROOT/pre-move-unrelated.out")" \
    'belongs to a different routed batch' \
    "unrelated handoff did not report the prepared batch conflict"
  [ ! -s "$TMP_ROOT/default-tmux.log" ] \
    || fail "unrelated already-present work promoted another batch's prepared wake"
  assert_grep 'pre-move-crash' "$home/data/backlog.md" \
    "unrelated handoff changed the prepared batch's source item"
  assert_present "$home/state/.backlog-handoff-design.wake-pending" \
    "unrelated handoff discarded another batch's prepared wake"

  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design pre-move-crash \
    > "$TMP_ROOT/pre-move-crash-retry.out" 2>&1 \
    || fail "pre-move crash recovery failed: $(cat "$TMP_ROOT/pre-move-crash-retry.out")"
  assert_grep 'pre-move-crash' "$sub/data/backlog.md" "pre-move crash recovery did not move the item"
  wake_count=$(inbox_record_count "$home/state" design)
  [ "$wake_count" -eq 1 ] || fail "pre-move crash recovery emitted $wake_count receiver records"
  [ "$(doorbell_count "$TMP_ROOT/default-tmux.log")" -eq 1 ] \
    || fail "pre-move crash recovery did not ring exactly one receiver doorbell"
  pass "a pre-move crash wakes only after retry makes the item durable"
}

test_delivery_confirmation_crash_does_not_resend() {
  local home="$TMP_ROOT/confirm-crash-main" sub="$TMP_ROOT/confirm-crash-sub"
  local fakebin="$TMP_ROOT/confirm-crash-fakebin" real_rm rc=0 wake_count
  setup_homes "$home" "$sub"
  mkdir -p "$sub/data" "$fakebin"
  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] confirm-crash - preserve confirmed delivery (repo: alpha)

## Done
EOF
  printf '## Queued\n\n## Done\n' > "$sub/data/backlog.md"
  real_rm=$(command -v rm)
  fm_fake_crash_injector "$fakebin"
  cat > "$fakebin/rm" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ "$arg" = "$FM_CONFIRM_WAKE_MARKER" ] \
    && mkdir "$FM_CONFIRM_CRASH_ONCE" 2>/dev/null; then
    # Crash instead of clearing the marker, and confirm the handoff is gone
    # before returning so it cannot proceed past this step.
    fm-crash-inject "$PPID" || exit 1
    exit 0
  fi
done
exec "$FM_REAL_RM" "$@"
SH
  chmod +x "$fakebin/rm"
  : > "$TMP_ROOT/default-tmux.log"

  set +e
  PATH="$fakebin:$PATH" FM_REAL_RM="$real_rm" \
    FM_CONFIRM_CRASH_ONCE="$TMP_ROOT/confirm-crash.once" \
    FM_CONFIRM_WAKE_MARKER="$home/state/.backlog-handoff-design.wake-pending" \
    FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design confirm-crash \
    > "$TMP_ROOT/confirm-crash.out" 2>&1
  rc=$?
  set +e
  [ "$rc" -ne 0 ] || fail "post-confirmation crash fixture unexpectedly reported success"
  wake_count=$(inbox_record_count "$home/state" design)
  [ "$wake_count" -eq 1 ] || fail "post-confirmation crash did not deliver exactly one receiver record"
  [ "$(doorbell_count "$TMP_ROOT/default-tmux.log")" -eq 1 ] \
    || fail "post-confirmation crash did not ring exactly one receiver doorbell"
  case "$(cat "$home/state/.backlog-handoff-design.wake-pending")" in
    pending:*) ;;
    *) fail "post-confirmation crash lost its stable delivery correlation" ;;
  esac

  # Route different work before explicitly retrying the crashed invocation. The
  # completed old correlation must be reconciled, but must not stand in as the
  # delivery proof for this new durable move.
  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] after-crash - requires its own receiver wake (repo: alpha)

## Done
EOF
  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design after-crash \
    > "$TMP_ROOT/after-confirm-crash.out" 2>&1 \
    || fail "new handoff after a confirmation crash failed: $(cat "$TMP_ROOT/after-confirm-crash.out")"
  [ "$(inbox_record_count "$home/state" design)" -eq "$((wake_count + 1))" ] \
    || fail "completed stale correlation suppressed or duplicated the new receiver record"
  [ "$(doorbell_count "$TMP_ROOT/default-tmux.log")" -eq 2 ] \
    || fail "completed stale correlation suppressed or duplicated the new doorbell"
  assert_grep 'after-crash' "$sub/data/backlog.md" \
    "new item after a confirmation crash was not durably handed off"

  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design confirm-crash \
    > "$TMP_ROOT/confirm-crash-retry.out" 2>&1 \
    || fail "post-confirmation crash recovery failed: $(cat "$TMP_ROOT/confirm-crash-retry.out")"
  [ "$(inbox_record_count "$home/state" design)" -eq "$((wake_count + 1))" ] \
    || fail "post-confirmation crash recovery duplicated the receiver record"
  [ "$(doorbell_count "$TMP_ROOT/default-tmux.log")" -eq 2 ] \
    || fail "post-confirmation crash recovery duplicated the doorbell"
  assert_absent "$home/state/.backlog-handoff-design.wake-pending" \
    "post-confirmation crash recovery left wake state pending"
  pass "a post-confirmation crash reconciles once without suppressing a later handoff wake"
}

test_unresolved_delivery_attempt_refuses_immediate_resend() {
  local home="$TMP_ROOT/attempt-crash-main" sub="$TMP_ROOT/attempt-crash-sub"
  local fakebin="$TMP_ROOT/attempt-crash-fakebin" real_mv rc=0 wake_count out
  setup_homes "$home" "$sub"
  mkdir -p "$sub/data" "$fakebin"
  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] attempt-crash - do not resend an unresolved delivery (repo: alpha)

## Done
EOF
  printf '## Queued\n\n## Done\n' > "$sub/data/backlog.md"
  real_mv=$(command -v mv)
  fm_fake_crash_injector "$fakebin"
  cat > "$fakebin/mv" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ -f "$arg" ] && grep -q '^confirmed=' "$arg" 2>/dev/null; then
    # Crash instead of publishing the confirmed record, and confirm the handoff
    # is gone before returning so it cannot reach its later doorbell step.
    fm-crash-inject "$PPID" || exit 1
    exit 1
  fi
done
exec "$FM_REAL_MV" "$@"
SH
  chmod +x "$fakebin/mv"
  : > "$TMP_ROOT/default-tmux.log"

  set +e
  PATH="$fakebin:$PATH" FM_REAL_MV="$real_mv" FM_HOME="$home" \
    "$ROOT/bin/fm-backlog-handoff.sh" design attempt-crash \
    > "$TMP_ROOT/attempt-crash.out" 2>&1
  rc=$?
  set +e
  [ "$rc" -ne 0 ] || fail "unresolved-attempt crash fixture unexpectedly reported success"
  wake_count=$(inbox_record_count "$home/state" design)
  [ "$wake_count" -eq 1 ] || fail "unresolved-attempt crash did not deliver exactly one receiver record"
  [ "$(doorbell_count "$TMP_ROOT/default-tmux.log")" -eq 0 ] \
    || fail "delivery bookkeeping crash unexpectedly reached the later doorbell step"

  rc=0
  out=$(FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design attempt-crash 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "immediate retry resent or accepted an unresolved delivery attempt"
  assert_contains "$out" 'delivery for design is unresolved; refusing to resend correlation' \
    "immediate retry did not report the unresolved delivery boundary"
  [ "$(inbox_record_count "$home/state" design)" -eq "$wake_count" ] \
    || fail "immediate retry duplicated the unresolved receiver record"
  [ "$(doorbell_count "$TMP_ROOT/default-tmux.log")" -eq 0 ] \
    || fail "immediate retry rang for an unresolved delivery correlation"
  pass "an unresolved delivery attempt refuses an immediate duplicate wake"
}

test_concurrent_local_handoffs_serialize_move_and_wake() {
  local home="$TMP_ROOT/concurrent-main" sub="$TMP_ROOT/concurrent-sub"
  local basebin blockbin="$TMP_ROOT/concurrent-blockbin" first second i wake_count
  setup_homes "$home" "$sub"
  mkdir -p "$sub/data" "$blockbin"
  printf '## Queued\n\n## Done\n' > "$sub/data/backlog.md"
  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] concurrent-a - first routed item (repo: alpha)

## Done
EOF
  basebin=$(make_fake_tmux "$TMP_ROOT/concurrent-fake")
  cat > "$blockbin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"Firstmate instruction waiting:"*)
    if mkdir "$FM_BLOCK_WAKE_ONCE" 2>/dev/null; then
      touch "$FM_BLOCK_WAKE_ENTERED"
      while [ ! -f "$FM_BLOCK_WAKE_RELEASE" ]; do sleep 0.02; done
    fi
    ;;
esac
exec "$FM_BASE_TMUX" "$@"
SH
  chmod +x "$blockbin/tmux"

  PATH="$blockbin:$basebin:$PATH" FM_HOME="$home" FM_BASE_TMUX="$basebin/tmux" \
    FM_BLOCK_WAKE_ONCE="$TMP_ROOT/concurrent.once" \
    FM_BLOCK_WAKE_ENTERED="$TMP_ROOT/concurrent.entered" \
    FM_BLOCK_WAKE_RELEASE="$TMP_ROOT/concurrent.release" \
    FM_FAKE_TMUX_WINDOW='firstmate:fm-design' \
    FM_FAKE_TMUX_LOG="$TMP_ROOT/concurrent-tmux.log" \
    FM_FAKE_TMUX_CAPTURE="$TMP_ROOT/concurrent-fake/pane.txt" \
    "$ROOT/bin/fm-backlog-handoff.sh" design concurrent-a > "$TMP_ROOT/concurrent-a.out" 2>&1 &
  first=$!
  i=0
  while [ ! -f "$TMP_ROOT/concurrent.entered" ]; do
    kill -0 "$first" 2>/dev/null || fail "first concurrent handoff exited before its blocked wake"
    i=$((i + 1))
    [ "$i" -le 250 ] || fail "first concurrent handoff never reached its receiver wake"
    sleep 0.02
  done
  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] concurrent-b - second routed item (repo: alpha)

## Done
EOF
  PATH="$blockbin:$basebin:$PATH" FM_HOME="$home" FM_BASE_TMUX="$basebin/tmux" \
    FM_BLOCK_WAKE_ONCE="$TMP_ROOT/concurrent.once" \
    FM_BLOCK_WAKE_ENTERED="$TMP_ROOT/concurrent.entered" \
    FM_BLOCK_WAKE_RELEASE="$TMP_ROOT/concurrent.release" \
    FM_FAKE_TMUX_WINDOW='firstmate:fm-design' \
    FM_FAKE_TMUX_LOG="$TMP_ROOT/concurrent-tmux.log" \
    FM_FAKE_TMUX_CAPTURE="$TMP_ROOT/concurrent-fake/pane.txt" \
    "$ROOT/bin/fm-backlog-handoff.sh" design concurrent-b > "$TMP_ROOT/concurrent-b.out" 2>&1 &
  second=$!
  sleep 0.2
  assert_grep 'concurrent-b' "$home/data/backlog.md" \
    "second local handoff moved while the first still owned its wake"
  touch "$TMP_ROOT/concurrent.release"
  wait "$first" || fail "first serialized local handoff failed"
  wait "$second" || fail "second serialized local handoff failed"
  assert_grep 'concurrent-a' "$sub/data/backlog.md" "first serialized item was lost"
  assert_grep 'concurrent-b' "$sub/data/backlog.md" "second serialized item was lost"
  wake_count=$(inbox_record_count "$home/state" design)
  [ "$wake_count" -eq 2 ] || fail "serialized local handoffs produced $wake_count receiver records"
  [ "$(doorbell_count "$TMP_ROOT/concurrent-tmux.log")" -eq 2 ] \
    || fail "serialized local handoffs did not produce two receiver doorbells"
  pass "concurrent local handoffs serialize each durable move with its wake"
}

test_local_teardown_waits_for_handoff_wake() {
  local home="$TMP_ROOT/teardown-race-main" sub="$TMP_ROOT/teardown-race-sub"
  local basebin blockbin="$TMP_ROOT/teardown-race-blockbin" handoff teardown i
  setup_homes "$home" "$sub"
  printf 'project=%s\n' "$ROOT" >> "$home/state/design.meta"
  mkdir -p "$sub/data" "$blockbin"
  printf '## Queued\n\n## Done\n' > "$sub/data/backlog.md"
  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] teardown-race - routed while teardown starts (repo: alpha)

## Done
EOF
  basebin=$(make_fake_tmux "$TMP_ROOT/teardown-race-fake")
  cat > "$blockbin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"Firstmate instruction waiting:"*)
    touch "$FM_BLOCK_WAKE_ENTERED"
    while [ ! -f "$FM_BLOCK_WAKE_RELEASE" ]; do sleep 0.02; done
    ;;
esac
exec "$FM_BASE_TMUX" "$@"
SH
  chmod +x "$blockbin/tmux"
  PATH="$blockbin:$basebin:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_BASE_TMUX="$basebin/tmux" FM_BLOCK_WAKE_ENTERED="$TMP_ROOT/teardown-race.entered" \
    FM_BLOCK_WAKE_RELEASE="$TMP_ROOT/teardown-race.release" \
    FM_FAKE_TMUX_WINDOW='firstmate:fm-design' \
    FM_FAKE_TMUX_LOG="$TMP_ROOT/teardown-race-tmux.log" \
    FM_FAKE_TMUX_CAPTURE="$TMP_ROOT/teardown-race-fake/pane.txt" \
    "$ROOT/bin/fm-backlog-handoff.sh" design teardown-race > "$TMP_ROOT/teardown-race-handoff.out" 2>&1 &
  handoff=$!
  i=0
  while [ ! -f "$TMP_ROOT/teardown-race.entered" ]; do
    kill -0 "$handoff" 2>/dev/null || fail "teardown-race handoff exited before its blocked wake"
    i=$((i + 1))
    [ "$i" -le 250 ] || fail "teardown-race handoff never reached its receiver wake"
    sleep 0.02
  done
  PATH="$basebin:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_FAKE_TMUX_WINDOW='firstmate:fm-design' \
    FM_FAKE_TMUX_LOG="$TMP_ROOT/teardown-race-tmux.log" \
    FM_FAKE_TMUX_CAPTURE="$TMP_ROOT/teardown-race-fake/pane.txt" \
    "$ROOT/bin/fm-teardown.sh" design --force > "$TMP_ROOT/teardown-race-teardown.out" 2>&1 &
  teardown=$!
  sleep 0.3
  kill -0 "$teardown" 2>/dev/null \
    || fail "local teardown bypassed the in-flight handoff lock: $(cat "$TMP_ROOT/teardown-race-teardown.out")"
  [ -d "$sub" ] || fail "local teardown removed the receiver home before handoff wake completed"
  assert_grep 'teardown-race' "$sub/data/backlog.md" \
    "local teardown removed routed work before handoff wake completed"
  touch "$TMP_ROOT/teardown-race.release"
  wait "$handoff" || fail "teardown-race handoff failed after releasing its wake"
  wait "$teardown" 2>/dev/null || true
  pass "local teardown waits for the routed move and receiver wake"
}

test_local_teardown_preserves_wake_when_home_removal_fails() {
  local home="$TMP_ROOT/teardown-home-fail-main" sub="$TMP_ROOT/teardown-home-fail-sub"
  local fakebin rm_bin="$TMP_ROOT/teardown-home-fail-rm" real_rm corr rc=0 marker rec fail_home
  local marker_before="$TMP_ROOT/teardown-home-fail-marker.before"
  local rec_before="$TMP_ROOT/teardown-home-fail-record.before"
  setup_homes "$home" "$sub"
  printf 'project=%s\n' "$ROOT" >> "$home/state/design.meta"
  mkdir -p "$sub/data" "$rm_bin"
  printf '## Queued\n- [ ] still-routed - preserve its wake (repo: alpha)\n\n## Done\n' > "$sub/data/backlog.md"
  corr=$(FM_HOME="$home" bash -c '
    . "$1"
    fm_pending_reply_create "$2" "$2/state" design "New routed work is in your backlog."
  ' _ "$ROOT/bin/fm-pending-reply-lib.sh" "$home") \
    || fail "could not seed teardown wake state"
  marker="$home/state/.backlog-handoff-design.wake-pending"
  rec="$home/state/pending-replies/$corr"
  printf 'pending:%s\n' "$corr" > "$marker"
  cp -p -- "$marker" "$marker_before"
  cp -p -- "$rec" "$rec_before"
  real_rm=$(command -v rm)
  fail_home=$(cd "$sub" && pwd -P)
  cat > "$rm_bin/rm" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  [ "$arg" != "$FM_FAIL_HOME" ] || exit 1
done
exec "$FM_REAL_RM" "$@"
SH
  chmod +x "$rm_bin/rm"
  fakebin=$(make_fake_tmux "$TMP_ROOT/teardown-home-fail-fake")

  set +e
  PATH="$rm_bin:$fakebin:$PATH" FM_REAL_RM="$real_rm" FM_FAIL_HOME="$fail_home" \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_FAKE_TMUX_WINDOW='firstmate:fm-design' \
    FM_FAKE_TMUX_LOG="$TMP_ROOT/teardown-home-fail-tmux.log" \
    FM_FAKE_TMUX_CAPTURE="$TMP_ROOT/teardown-home-fail-fake/pane.txt" \
    "$ROOT/bin/fm-teardown.sh" design --force > "$TMP_ROOT/teardown-home-fail.out" 2>&1
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "teardown ignored the receiver-home removal failure"
  assert_present "$sub" "failed teardown did not preserve the receiver home"
  assert_grep 'still-routed' "$sub/data/backlog.md" "failed teardown lost routed backlog work"
  cmp -s "$marker_before" "$marker" \
    || fail "failed home removal changed the pending wake marker"
  cmp -s "$rec_before" "$rec" \
    || fail "failed home removal changed the pending wake correlation"
  assert_present "$home/state/design.meta" "failed teardown removed route metadata"
  assert_grep '- design ' "$home/data/secondmates.md" "failed teardown removed the registry route"

  PATH="$fakebin:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_FAKE_TMUX_WINDOW='firstmate:fm-design' \
    FM_FAKE_TMUX_LOG="$TMP_ROOT/teardown-home-fail-tmux.log" \
    FM_FAKE_TMUX_CAPTURE="$TMP_ROOT/teardown-home-fail-fake/pane.txt" \
    "$ROOT/bin/fm-teardown.sh" design --force > "$TMP_ROOT/teardown-home-retry.out" 2>&1 \
    || fail "teardown retry did not retire the preserved wake: $(cat "$TMP_ROOT/teardown-home-retry.out")"
  assert_absent "$sub" "teardown retry left the receiver home"
  assert_absent "$marker" "teardown retry left the pending wake marker"
  assert_absent "$rec" "teardown retry left the pending wake correlation"
  assert_no_grep '- design ' "$home/data/secondmates.md" "teardown retry left the registry route"
  pass "failed local home removal preserves its wake and a retry retires both"
}

# Exact multi-line block extract: header matching key plus following body lines
# (indented lines and blank separators between paragraphs), stopping at the next
# item header or unindented section heading (column-0 ##).
extract_item_block() {
  local file=$1 key=$2
  awk -v key="$key" '
    /^- \[[ x]\] / {
      rest = $0
      sub(/^- \[[ x]\] +/, "", rest)
      id = rest
      sub(/[ \t].*/, "", id)
      if (capturing) exit
      if (id == key) { print; capturing = 1; next }
      next
    }
    capturing && /^## / { exit }
    capturing && /^- \[[ x]\] / { exit }
    capturing && /^([ \t].*)?$/ { print; next }
    capturing { exit }
  ' "$file"
}

assert_block_equals() {
  local label=$1 expected=$2 actual=$3
  if [ "$expected" != "$actual" ]; then
    printf 'expected block:\n%s\nactual block:\n%s\n' "$expected" "$actual" >&2
    fail "$label"
  fi
}

# seed_public_commitment <home> <obligation> <work-home> <work-id>: the intake
# half of a promised public reply - the typed obligation, its bound work, and
# this home's registration - so a later handoff can be observed against a real
# unresolved commitment rather than a stub.
seed_public_commitment() {
  local home=$1 obligation=$2 work_home=$3 work_id=$4
  printf 'FMX_PAIRING_TOKEN=test-token\n' > "$home/.env"
  fm_test_tasks_toml "$home/.tasks.toml"
  jq -n --arg expires "$PUBLIC_FOLLOWUP_EXPIRES_AT" \
    '{request_id:"req-handoff", platform:"x",
      context_binding:{version:"ctx1", value:"ctx1_req-handoff"},
      public_safe_summary:"looking into the sign-in redirect",
      received_at:"2026-07-30T10:00:00Z",
      followup_expires_at:$expires,
      reservation_expires_at:$expires}' > "$home/request.json"
  jq -n '{type:"pr-merged", project:"alpha",
          required_deliverables:["pr_url"], completion_policy:"all-required"}' \
    > "$home/expected.json"
  jq -n --arg h "$work_home" --arg w "$work_id" \
    '{relation_id:"rel-code", work_ref:{home_id:$h, task_id:$w},
      role:"fulfills", required:true, generation:1}' > "$home/relation.json"
  (cd "$home" && tasks-axi public-followup add "$obligation" \
    --request-context-file "$home/request.json" --purpose promised-final \
    --expected-final-file "$home/expected.json" \
    --expires-at "$PUBLIC_OBLIGATION_EXPIRES_AT") >/dev/null \
    || fail "could not create the public commitment"
  (cd "$home" && tasks-axi public-followup bind-work "$obligation" \
    --relation-file "$home/relation.json") >/dev/null \
    || fail "could not bind work to the public commitment"
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" "$ROOT/bin/fm-public-followup.sh" register \
    "$obligation" --relation rel-code --work-home "$work_home" --work-id "$work_id" \
    --generation 1 >/dev/null \
    || fail "could not register the public commitment"
}

# A public promise binds its work by home AND id. Handing that work to a
# secondmate leaves the binding naming a home that no longer owns it, which used
# to go unnoticed until the promised reply was never delivered. The move itself
# stays safe; the staleness must be reported at the moment it is created.
test_handoff_warns_when_a_moved_item_still_owes_a_public_reply() {
  local home="$TMP_ROOT/pf-stale-main"
  local sub="$TMP_ROOT/pf-stale-sub"
  command -v jq >/dev/null 2>&1 || { echo "skip: jq not found (required by the public-commitment guard)"; return 0; }
  setup_homes "$home" "$sub"
  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] promised-item - fix the sign-in redirect (repo: alpha)
- [ ] plain-item - unrelated queued work (repo: alpha)

## Done
EOF
  seed_public_commitment "$home" pf-handoff main promised-item

  local out rc=0
  out=$(FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design promised-item plain-item 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "handoff must still succeed while reporting the stale binding: $out"
  assert_contains "$out" "handed off 2 item(s)" "the move itself must still be reported"
  assert_grep 'promised-item' "$sub/data/backlog.md" "the promised item did not reach the secondmate backlog"
  assert_contains "$out" "promised-item still owes a public reply bound to main/promised-item" \
    "the stale public-commitment binding was not reported"
  # The report must come from a genuinely unresolved commitment, not from a state
  # the guard merely could not verify.
  assert_contains "$out" "public commitment pf-handoff is still" \
    "the report did not carry the unresolved commitment the guard actually found"
  assert_contains "$out" "--work-home secondmate:design" \
    "the report did not name the rebinding that keeps the promise reachable"
  case "$out" in
    *"plain-item still owes"*) fail "an item with no public commitment must not be reported" ;;
  esac

  pass "handoff reports a moved item whose public commitment still binds this home"
}

# A home that never opted into the relay must pay nothing and say nothing here.
test_handoff_is_silent_about_public_commitments_without_the_relay() {
  local home="$TMP_ROOT/pf-silent-main"
  local sub="$TMP_ROOT/pf-silent-sub"
  setup_homes "$home" "$sub"
  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] quiet-item - ordinary queued work (repo: alpha)

## Done
EOF

  local out rc=0
  out=$(FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design quiet-item 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "handoff failed in a relay-free home: $out"
  case "$out" in
    *"public reply"*) fail "a relay-free home must not mention public commitments: $out" ;;
  esac
  assert_grep 'quiet-item' "$sub/data/backlog.md" "the item did not reach the secondmate backlog"
  pass "handoff says nothing about public commitments in a relay-free home"
}

test_body_moves_when_followed_by_another_item() {
  local home="$TMP_ROOT/body-next-item-main"
  local sub="$TMP_ROOT/body-next-item-sub"
  setup_homes "$home" "$sub"

  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] keep-a - stays first (repo: alpha)
  keep-a body line
- [ ] body-item - has a body (repo: alpha)
  Spec detail one.
  ## Intent
  Move the full block.
  trailing body line
- [ ] keep-b - stays after (repo: beta)
  keep-b body stays

## Done
EOF

  local expected_block
  expected_block=$(extract_item_block "$home/data/backlog.md" body-item)

  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design body-item >/dev/null \
    || fail "handoff of body-followed-by-item failed"

  local dest_block
  dest_block=$(extract_item_block "$sub/data/backlog.md" body-item)
  assert_block_equals "destination body block mismatch after item-boundary handoff" \
    "$expected_block" "$dest_block"

  assert_forwarding_row "$home/data/backlog.md" body-item design "body-item left more than its forwarding row in source"
  assert_no_grep 'Spec detail one' "$home/data/backlog.md" "orphaned body line stayed in source"
  assert_no_grep 'Move the full block' "$home/data/backlog.md" "orphaned body line stayed in source"
  assert_no_grep 'trailing body line' "$home/data/backlog.md" "orphaned trailing body stayed in source"
  # Indented heading must move with the item, not be left or treated as a section.
  assert_no_grep '## Intent' "$home/data/backlog.md" "indented ## Intent left in source as if a section"
  assert_grep '  ## Intent' "$sub/data/backlog.md" "indented ## Intent did not arrive at destination"

  assert_grep 'keep-a' "$home/data/backlog.md" "keep-a was wrongly removed"
  assert_grep '  keep-a body line' "$home/data/backlog.md" "keep-a body was disturbed"
  assert_grep 'keep-b' "$home/data/backlog.md" "keep-b was wrongly removed"
  assert_grep '  keep-b body stays' "$home/data/backlog.md" "keep-b body was disturbed"

  # keep-a's body must not have grown the orphaned lines of body-item.
  local keep_a_block
  keep_a_block=$(extract_item_block "$home/data/backlog.md" keep-a)
  assert_block_equals "keep-a block must not absorb orphaned body-item lines" \
    $'- [ ] keep-a - stays first (repo: alpha)\n  keep-a body line' \
    "$keep_a_block"

  pass "body followed by another item moves intact with no source orphans"
}

test_body_moves_when_followed_by_section_heading() {
  local home="$TMP_ROOT/body-section-main"
  local sub="$TMP_ROOT/body-section-sub"
  setup_homes "$home" "$sub"

  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] section-tail - body ends at section (repo: alpha)
  last queued body
  ## Intent
  still body until column-0 section

## Done
- [x] old-task - shipped - local main (merged 2026-07-01)
EOF

  local expected_block
  expected_block=$(extract_item_block "$home/data/backlog.md" section-tail)

  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design section-tail >/dev/null \
    || fail "handoff of body-followed-by-section failed"

  local dest_block
  dest_block=$(extract_item_block "$sub/data/backlog.md" section-tail)
  assert_block_equals "destination body block mismatch after section-boundary handoff" \
    "$expected_block" "$dest_block"

  assert_forwarding_row "$home/data/backlog.md" section-tail design "section-tail left more than its forwarding row in source"
  assert_no_grep 'last queued body' "$home/data/backlog.md" "body orphaned before ## Done"
  assert_no_grep 'still body until' "$home/data/backlog.md" "body after ## Intent orphaned"
  assert_grep 'old-task' "$home/data/backlog.md" "Done section item was disturbed"
  assert_grep '## Done' "$home/data/backlog.md" "Done section heading was disturbed"

  pass "body followed by section heading moves intact; section stays"
}

test_body_moves_when_last_lines_of_file() {
  local home="$TMP_ROOT/body-eof-main"
  local sub="$TMP_ROOT/body-eof-sub"
  setup_homes "$home" "$sub"

  # A source item that ends the file with no trailing newline is a valid shape;
  # printf builds that deliberately. It must move whole, indented ## line
  # included, into the destination the handoff seeds.
  {
    printf '%s\n' '## Queued'
    printf '%s\n' '- [ ] eof-item - ends the file (repo: alpha)'
    printf '%s\n' '  eof body line one'
    printf '%s\n' '  ## Intent'
    printf '%s' '  eof body line two'
  } > "$home/data/backlog.md"
  # tasks-axi owns the destination format: the moved block lands under ## Queued
  # in the standard three-section scaffold the handoff seeds for a fresh home.
  local expected_destination="$TMP_ROOT/body-eof-expected.md"
  {
    printf '%s\n' '## In flight'
    printf '%s\n' ''
    printf '%s\n' '## Queued'
    printf '%s\n' '- [ ] eof-item - ends the file (repo: alpha)'
    printf '%s\n' '  eof body line one'
    printf '%s\n' '  ## Intent'
    printf '%s\n' '  eof body line two'
    printf '%s\n' ''
    printf '%s\n' '## Done'
  } > "$expected_destination"

  local expected_block
  expected_block=$(extract_item_block "$home/data/backlog.md" eof-item)

  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design eof-item >/dev/null \
    || fail "handoff of EOF body item failed"

  local dest_block
  dest_block=$(extract_item_block "$sub/data/backlog.md" eof-item)
  assert_block_equals "destination body block mismatch for EOF item" \
    "$expected_block" "$dest_block"
  cmp -s "$expected_destination" "$sub/data/backlog.md" \
    || fail "EOF item did not land byte-exact under the seeded destination scaffold"

  # Source should have no item residual - only its forwarding row remains.
  assert_forwarding_row "$home/data/backlog.md" eof-item design "EOF item left more than its forwarding row in source"
  if grep -E 'eof body|## Intent' "$home/data/backlog.md" >/dev/null; then
    fail "EOF item left residual body lines in source"
  fi
  assert_grep '## Queued' "$home/data/backlog.md" "Queued section heading was lost"

  pass "body as last lines of the file moves intact"
}

test_eof_body_before_seeded_destination_section_keeps_boundary() {
  local home="$TMP_ROOT/body-eof-seeded-main"
  local sub="$TMP_ROOT/body-eof-seeded-sub"
  setup_homes "$home" "$sub"

  {
    printf '%s\n' '## Queued'
    printf '%s\n' '- [ ] seeded-eof-item - ends the file (repo: alpha)'
    printf '%s\n' '  seeded eof body one'
    printf '%s' '  seeded eof body two'
  } > "$home/data/backlog.md"
  # tasks-axi owns the destination whitespace: the moved block sits directly
  # under ## Queued with the section separator before the following ## Done, and
  # the EOF body stays a clean line above that heading (its boundary is kept).
  local expected_destination="$TMP_ROOT/body-eof-seeded-expected.md"
  {
    printf '%s\n' '## In flight'
    printf '%s\n' ''
    printf '%s\n' '## Queued'
    printf '%s\n' '- [ ] seeded-eof-item - ends the file (repo: alpha)'
    printf '%s\n' '  seeded eof body one'
    printf '%s\n' '  seeded eof body two'
    printf '%s\n' ''
    printf '%s\n' '## Done'
  } > "$expected_destination"

  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design seeded-eof-item >/dev/null \
    || fail "handoff of EOF body into seeded backlog failed"

  cmp -s "$expected_destination" "$sub/data/backlog.md" \
    || fail "EOF body did not remain separate from the seeded ## Done heading"

  pass "EOF body before a seeded destination section keeps its boundary"
}

test_untouched_eof_line_preserves_terminator() {
  local home="$TMP_ROOT/untouched-eof-main"
  local sub="$TMP_ROOT/untouched-eof-sub"
  setup_homes "$home" "$sub"

  {
    printf '%s\n' '## Queued'
    printf '%s\n' '- [ ] move-item - remove this block (repo: alpha)'
    printf '%s\n' '  move body'
    printf '%s\n' '- [ ] keep-item - retain this block (repo: beta)'
    printf '%s' '  keep body without a final newline'
  } > "$home/data/backlog.md"
  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design move-item >/dev/null \
    || fail "handoff before untouched EOF preservation check failed"

  # The forwarding row tasks-axi writes after the move follows the untouched
  # final record, so that record keeps its content and gains only a line end.
  assert_block_equals "handoff changed an untouched final record" \
    $'- [ ] keep-item - retain this block (repo: beta)\n  keep body without a final newline' \
    "$(extract_item_block "$home/data/backlog.md" keep-item)"
  assert_forwarding_row "$home/data/backlog.md" move-item design "the moved item left no forwarding row"
  assert_no_grep 'move body' "$home/data/backlog.md" "the moved item's body stayed in source"

  pass "untouched EOF record keeps its content beside the forwarding row"
}

test_body_handoff_is_idempotent() {
  local home="$TMP_ROOT/body-idem-main"
  local sub="$TMP_ROOT/body-idem-sub"
  setup_homes "$home" "$sub"

  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] neighbor - untouched (repo: alpha)
  neighbor body
- [ ] idem-item - multi-line for re-run (repo: alpha)
  ## Intent
  Idempotent body must not duplicate.
  final note

## Done
EOF

  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design idem-item >/dev/null \
    || fail "first handoff of body-carrying item failed"

  local main_after dest_after
  main_after=$(cat "$home/data/backlog.md")
  dest_after=$(cat "$sub/data/backlog.md")

  local out
  out=$(FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design idem-item 2>&1) \
    || fail "idempotent re-run of body-carrying item failed"
  assert_contains "$out" "already present" "re-run did not report skip of already-present key"

  [ "$main_after" = "$(cat "$home/data/backlog.md")" ] \
    || fail "idempotent re-run mutated the main backlog"
  [ "$dest_after" = "$(cat "$sub/data/backlog.md")" ] \
    || fail "idempotent re-run mutated the secondmate backlog"

  local count
  count=$(grep -cF -- '- [ ] idem-item - multi-line for re-run (repo: alpha)' "$sub/data/backlog.md")
  [ "$count" -eq 1 ] || fail "idempotent re-run duplicated the item header (count=$count)"
  count=$(grep -cF -- 'Idempotent body must not duplicate.' "$sub/data/backlog.md")
  [ "$count" -eq 1 ] || fail "idempotent re-run duplicated a body line (count=$count)"
  count=$(grep -cF -- '  ## Intent' "$sub/data/backlog.md")
  [ "$count" -eq 1 ] || fail "idempotent re-run duplicated indented ## Intent (count=$count)"

  assert_grep 'neighbor' "$home/data/backlog.md" "neighbor item was disturbed by re-run"
  assert_grep '  neighbor body' "$home/data/backlog.md" "neighbor body was disturbed by re-run"

  pass "body-carrying handoff is idempotent: re-run changes nothing"
}

test_noncanonical_indented_continuations_refuse_without_changes() {
  local home="$TMP_ROOT/noncanonical-main"
  local sub="$TMP_ROOT/noncanonical-sub"
  setup_homes "$home" "$sub"

  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] malformed-body - must not orphan continuations (repo: alpha)
 one-space continuation
EOF
  printf '\ttab continuation\n' >> "$home/data/backlog.md"
  cat >> "$home/data/backlog.md" <<'EOF'
- [ ] untouched-item - remains in the main backlog (repo: beta)
  canonical body
EOF
  cat > "$sub/data/backlog.md" <<'EOF'
## Queued
- [ ] resident-item - remains in the secondmate backlog (repo: alpha)
  resident body
EOF

  local source_before="$TMP_ROOT/noncanonical-source-before.md"
  local destination_before="$TMP_ROOT/noncanonical-destination-before.md"
  local out
  cp "$home/data/backlog.md" "$source_before"
  cp "$sub/data/backlog.md" "$destination_before"

  if out=$(FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design malformed-body 2>&1); then
    fail "handoff accepted a noncanonical indented continuation"
  fi

  assert_contains "$out" "malformed-body" "refusal did not name the selected item"
  assert_contains "$out" "one-space continuation" "refusal did not name the one-space continuation"
  assert_contains "$out" "tab continuation" "refusal did not name the tab continuation"
  cmp -s "$source_before" "$home/data/backlog.md" \
    || fail "noncanonical-continuation refusal changed the main backlog"
  cmp -s "$destination_before" "$sub/data/backlog.md" \
    || fail "noncanonical-continuation refusal changed the secondmate backlog"

  pass "noncanonical one-space and tab continuations refuse without changes"
}

test_indented_heading_is_not_section_boundary() {
  # Standalone focus on the tokenizer trap that caused the live incident.
  local home="$TMP_ROOT/intent-trap-main"
  local sub="$TMP_ROOT/intent-trap-sub"
  setup_homes "$home" "$sub" design

  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] ha-codex-fast-default-4e - harness default work (repo: firstmate)
  Context for the secondmate.
  ## Intent
  Deliver the full spec, not the title alone.
  ## Acceptance
  - body survives handoff
  - ## headings inside body stay body
- [ ] next-item - after the trap (repo: firstmate)
EOF

  local expected_block
  expected_block=$(extract_item_block "$home/data/backlog.md" ha-codex-fast-default-4e)

  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design ha-codex-fast-default-4e >/dev/null \
    || fail "handoff of ## Intent body item failed"

  local dest_block
  dest_block=$(extract_item_block "$sub/data/backlog.md" ha-codex-fast-default-4e)
  assert_block_equals "tokenizer trap: indented ## lines must move with the item" \
    "$expected_block" "$dest_block"

  # Source must not treat ## Intent / ## Acceptance as new sections that split the file.
  assert_forwarding_row "$home/data/backlog.md" ha-codex-fast-default-4e design \
    "tokenizer trap left more than the forwarding row in the source backlog"
  if grep -E 'Deliver the full spec|body survives handoff' \
    "$home/data/backlog.md" >/dev/null; then
    fail "tokenizer trap left item fragments in the source backlog"
  fi
  assert_grep 'next-item' "$home/data/backlog.md" "following item was lost after ## Intent body"
  # No spurious column-0 ## Intent or ## Acceptance section invented; writing
  # the forwarding row completes the source's own three-section scaffold.
  local heading_count
  heading_count=$(grep -cE '^## ' "$home/data/backlog.md")
  [ "$heading_count" -eq 3 ] || fail "source gained extra column-0 ## headings (count=$heading_count)"
  assert_no_regex '^## (Intent|Acceptance)' "$home/data/backlog.md" "source promoted a body heading to a section"
  heading_count=$(grep -cE '^## ' "$sub/data/backlog.md")
  # sub scaffold has In flight / Queued / Done
  [ "$heading_count" -eq 3 ] || fail "destination has unexpected ## section count (count=$heading_count)"

  pass "indented ## Intent / ## Acceptance are body, not section boundaries"
}

test_multi_paragraph_body_with_internal_blanks_moves_whole() {
  # The live re-orphan risk: a blank line inside a multi-paragraph body must not
  # terminate the block and strand the paragraphs after it. Blank lines are body
  # content and move with the item; only the next item header or a column-0
  # section heading ends the block. Includes an indented ## after a blank.
  local home="$TMP_ROOT/multi-para-main"
  local sub="$TMP_ROOT/multi-para-sub"
  setup_homes "$home" "$sub"

  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] before-multi - stays put (repo: alpha)
  before body
- [ ] multi-para - multi-paragraph body (repo: alpha)
  First paragraph line.

  Second paragraph after a blank.
  ## Intent

  Indented heading then blank then more.
  final line
- [ ] after-multi - subsequent item (repo: alpha)
  after body

## Done
EOF

  local expected_block
  expected_block=$(extract_item_block "$home/data/backlog.md" multi-para)

  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design multi-para >/dev/null \
    || fail "handoff of multi-paragraph body failed"

  local dest_block
  dest_block=$(extract_item_block "$sub/data/backlog.md" multi-para)
  assert_block_equals "multi-paragraph body with internal blanks must move whole" \
    "$expected_block" "$dest_block"

  # Every body line, including the ones after each internal blank, must leave the source.
  assert_forwarding_row "$home/data/backlog.md" multi-para design "multi-para left more than its forwarding row in source"
  assert_no_grep 'First paragraph line' "$home/data/backlog.md" "first paragraph orphaned in source"
  assert_no_grep 'Second paragraph after a blank' "$home/data/backlog.md" "post-blank paragraph orphaned in source"
  assert_no_grep 'Indented heading then blank then more' "$home/data/backlog.md" "post-blank body orphaned in source"
  assert_no_grep 'final line' "$home/data/backlog.md" "trailing body orphaned in source"
  assert_no_grep '## Intent' "$home/data/backlog.md" "indented ## Intent left in source as if a section"

  # The post-blank paragraphs must actually arrive at the destination.
  assert_grep '  Second paragraph after a blank.' "$sub/data/backlog.md" "post-blank paragraph did not arrive"
  assert_grep '  Indented heading then blank then more.' "$sub/data/backlog.md" "post-blank body did not arrive"
  assert_grep '  ## Intent' "$sub/data/backlog.md" "indented ## Intent did not arrive at destination"

  # Neighbors on both sides stay intact.
  assert_grep 'before-multi' "$home/data/backlog.md" "before-multi was wrongly removed"
  assert_grep '  before body' "$home/data/backlog.md" "before-multi body was disturbed"
  assert_grep 'after-multi' "$home/data/backlog.md" "after-multi was wrongly removed"
  assert_grep '  after body' "$home/data/backlog.md" "after-multi body was disturbed"

  # Idempotent re-run: already present, no duplication, no mutation.
  local main_after dest_after
  main_after=$(cat "$home/data/backlog.md")
  dest_after=$(cat "$sub/data/backlog.md")
  local out
  out=$(FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design multi-para 2>&1) \
    || fail "idempotent re-run of multi-paragraph body failed"
  assert_contains "$out" "already present" "re-run did not report skip of already-present key"
  [ "$main_after" = "$(cat "$home/data/backlog.md")" ] \
    || fail "idempotent re-run mutated the main backlog"
  [ "$dest_after" = "$(cat "$sub/data/backlog.md")" ] \
    || fail "idempotent re-run mutated the secondmate backlog"
  local count
  count=$(grep -cF -- '  Second paragraph after a blank.' "$sub/data/backlog.md")
  [ "$count" -eq 1 ] || fail "idempotent re-run duplicated a post-blank paragraph (count=$count)"

  pass "multi-paragraph body with internal blank lines moves whole and is idempotent"
}

# Registry lines may carry parentheticals in the summary before the structured
# (home: ...) field (e.g. "(id is legacy)"). The home extractor must still find
# the field; the old ^[^(]* regex treated those entries as home-less.
test_registry_home_with_pre_home_parentheses() {
  local home="$TMP_ROOT/reg-parens-main"
  local sub="$TMP_ROOT/reg-parens-sub"
  local id=oss-triage-t4
  setup_homes "$home" "$sub" "$id"
  local sub_abs
  sub_abs=$(cd "$sub" && pwd -P)
  # Prose parentheses before (home: ...) and punctuation inside scope match the live registry shape.
  printf -- '- %s - issue triage (id is legacy) (home: %s; scope: issue triage (child); semicolon is meaningful; projects: alpha; added 2026-07-09)\n' \
    "$id" "$sub_abs" > "$home/data/secondmates.md"
  FM_HOME="$home" "$ROOT/bin/fm-home-seed.sh" validate >/dev/null \
    || fail "home-seed validation rejected punctuation-bearing registry fields"

  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] paren-item - should hand off (repo: alpha)
  body line

## Done
EOF

  FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" "$id" paren-item >/dev/null \
    || fail "handoff failed for registry entry with parentheses before (home: ...)"

  assert_grep 'paren-item' "$sub/data/backlog.md" \
    "item did not arrive when registry summary had pre-home parentheses"
  assert_forwarding_row "$home/data/backlog.md" paren-item "$id" \
    "item left more than its forwarding row after handoff with pre-home parentheses"

  pass "registry home parses when summary has parentheses before (home: ...)"
}

# An entry that genuinely lacks (home: ...) must still fail cleanly (empty parse
# surfaces as "has no home"), not succeed or mis-parse prose.
test_registry_home_missing_field_fails_cleanly() {
  local home="$TMP_ROOT/reg-nohome-main"
  local sub="$TMP_ROOT/reg-nohome-sub"
  local id=no-home-mate
  mkdir -p "$home/data" "$home/state"
  seed_secondmate_home_marker "$sub" "$id"
  # Registered, but no structured (home: ...) field at all.
  printf -- '- %s - charter only (scope prose mentions home: /tmp/ignored-path)\n' \
    "$id" > "$home/data/secondmates.md"

  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] orphan-item - never moves (repo: alpha)

## Done
EOF

  local out rc=0
  out=$(FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" "$id" orphan-item 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "handoff succeeded for registry entry with no (home: ...) field"
  assert_contains "$out" "has no home" \
    "missing (home: ...) field did not report the clean 'has no home' error"
  assert_grep 'orphan-item' "$home/data/backlog.md" \
    "source backlog was mutated despite missing home"
  [ ! -f "$sub/data/backlog.md" ] || ! grep -q 'orphan-item' "$sub/data/backlog.md" 2>/dev/null \
    || fail "item appeared in secondmate backlog despite missing home"

  pass "registry entry without (home: ...) fails cleanly with has no home"
}

# A caller's working directory may hold a .tasks.toml for another backend (an
# operator checkout keeps a beads override). The handoff names explicit markdown
# files, so that override must not redirect the move.
test_cwd_tasks_toml_does_not_redirect_handoff() {
  local home="$TMP_ROOT/decoy-cwd-main" sub="$TMP_ROOT/decoy-cwd-sub" decoy="$TMP_ROOT/decoy-cwd" out
  setup_homes "$home" "$sub"
  cat > "$home/data/backlog.md" <<'EOF'
## Queued
- [ ] decoy-item - moves despite a cwd beads config (repo: alpha)
- [ ] decoy-keep - stays put (repo: alpha)

## Done
EOF
  mkdir -p "$decoy"
  printf 'backend = "beads"\n\n[beads]\ndb = "%s/missing/beads.db"\n' "$decoy" > "$decoy/.tasks.toml"

  out=$(cd "$decoy" && FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" design decoy-item 2>&1) \
    || fail "handoff from a cwd with a beads .tasks.toml failed: $out"
  assert_grep 'decoy-item' "$sub/data/backlog.md" "item did not reach the secondmate backlog"
  assert_forwarding_row "$home/data/backlog.md" decoy-item design "item stayed in the main backlog as work"
  assert_grep 'decoy-keep' "$home/data/backlog.md" "unrelated item was disturbed"
  pass "a cwd .tasks.toml for another backend does not redirect a markdown handoff"
}

# A main home whose local config/tasks-axi-backend selects fleet-tasks hands
# a store row to a local mate: the row's rendered copy lands in the mate's
# markdown backlog and the store row (tests/assets/fleet-tasks-stub.py) becomes its
# held forwarding row, while data/backlog.md is never read or written. The
# remote route, --resume-pending and the way back are in
# tests/fm-remote-backlog-handoff.test.sh. Needs the tasks-axi fork.
test_store_sender_hands_a_row_to_a_local_mate() {
  local home="$TMP_ROOT/store-main" sub="$TMP_ROOT/store-sub" store="$TMP_ROOT/store-local" out sum before i=0
  if ! tasks-axi update --help 2>&1 | grep -q -- '--meta' || ! tasks-axi show --help 2>&1 | grep -q -- --any-home \
    || ! command -v python3 >/dev/null 2>&1; then
    echo "skip: this tasks-axi has no update --meta or no home scope; the Fleet Tasks sender case needs the fleet-tasks-v6 build"
    return 0
  fi
  setup_homes "$home" "$sub"
  fm_test_tasks_toml "$home/.tasks.toml"
  mkdir -p "$home/config" "$store"
  printf 'fleet-tasks\n' > "$home/config/tasks-axi-backend"
  printf '## In flight\n\n## Queued\n- [ ] md-frozen - only in the frozen file (repo: alpha)\n\n## Done\n' > "$home/data/backlog.md"
  sum=$(cksum < "$home/data/backlog.md")
  jq -cn '[{id: "st-1", title: "Store work"}, {id: "st-2", title: "Same id as the mate row"}]
    | {tasks: map(. + {body: "The detail.\n\nOwner: fleet", lane: "ready",
    kind: "task", repo: "alpha", domain: "fleet", priority: "p1", owner: "fleet", options_json: null,
    created_at: "2026-12-10T12:00:00.000Z", updated_at: "2026-12-10T12:00:00.000Z", wake_at: null,
    due_at: null, asked_person: null, batch_tag: null, claim: null})}' > "$store/tasks.json"
  # The mate already keeps its own st-2, which no handoff of this home took.
  printf '## In flight\n\n## Queued\n- [ ] st-2 - the mate'"'"'s own row (repo: alpha)\n\n## Done\n' > "$sub/data/backlog.md"
  : > "$store/requests.log"
  python3 -I "$ROOT/tests/assets/fleet-tasks-stub.py" "$store/tasks.json" "$store/port" "$store/requests.log" &
  STORE_STUB_PID=$!
  while [ ! -s "$store/port" ]; do
    i=$((i + 1))
    [ "$i" -le 200 ] || fail "the Fleet Tasks stub did not start"
    sleep 0.05
  done
  out=$(FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="http://127.0.0.1:$(cat "$store/port")" \
    "$ROOT/bin/fm-backlog-handoff.sh" design st-1 2>&1) || fail "the store handoff to a local mate failed: $out"
  assert_grep 'The detail.' "$sub/data/backlog.md" "the local mate did not receive the store row's work"
  [ "$(jq -c '.tasks[0] | [.lane, .options_json.hold_kind, .title]' "$store/tasks.json")" \
    = '["parked","external","Handed off to secondmate design: Store work"]' ] \
    || fail "the store row is not the held forwarding row: $(jq -c '.tasks[0]' "$store/tasks.json")"
  [ "$(head -n 1 "$home/state/inbox/.handed-off/st-1" 2>/dev/null)" = design ] \
    || fail "the store handoff did not record the row as handed off"
  [ -f "$sub/state/inbox/.handed-in/st-1" ] || fail "the store handoff did not record the row in the mate home"
  before=$(wc -l < "$store/requests.log")
  out=$(FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="http://127.0.0.1:$(cat "$store/port")" \
    "$ROOT/bin/fm-backlog-handoff.sh" design st-1 2>&1) || fail "the store rerun failed: $out"
  assert_contains "$out" 'already present' "the store rerun did not find the mate's copy"
  ! tail -n +"$((before + 1))" "$store/requests.log" | jq -e 'select(.method == "POST")' >/dev/null \
    || fail "the store rerun wrote to the store"
  [ "$(grep -c '^- \[ \] st-1 ' "$sub/data/backlog.md")" -eq 1 ] || fail "the store rerun duplicated the mate's copy"
  # The same id in the mate is not this handoff's copy, so the store row stays
  # the main home's work, unwritten.
  before=$(wc -l < "$store/requests.log")
  out=$(FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="http://127.0.0.1:$(cat "$store/port")" \
    "$ROOT/bin/fm-backlog-handoff.sh" design st-2 2>&1) || true
  assert_contains "$out" 'not held for this handoff' "an id the mate already holds was not left alone: $out"
  ! tail -n +"$((before + 1))" "$store/requests.log" | jq -e 'select(.method == "POST")' >/dev/null \
    || fail "an id the mate already holds rewrote the store row"
  [ "$(cksum < "$home/data/backlog.md")" = "$sum" ] || fail "the store handoff changed data/backlog.md"
  kill "$STORE_STUB_PID" 2>/dev/null || true
  STORE_STUB_PID=
  pass "a fleet-tasks main home hands a store row to a local mate and holds the store row as its forwarding row"
}

# A main home whose local mate keeps its backlog in the same Fleet Tasks store
# hands it rows as a row edit plus the wake: each row's home becomes the
# mate's, nothing moves, no forwarding row and no handoff record is left, the
# main home's reads stop listing the rows and the mate's start, and the mate
# is woken. A rerun writes nothing and wakes it again. A row another home
# holds, a captain call, an unknown id, a row here left waiting on a moving
# row, an unfinished outbox handoff to the mate, a row owed a handoff note's
# reply and a row carrying a requester's line each refuse the whole batch
# before any write; a moving row's own blocker may stay behind. Needs the
# tasks-axi fork with its home scope.
test_store_sender_hands_a_row_to_a_store_mate() {
  local home="$TMP_ROOT/homes-main" sub="$TMP_ROOT/homes-sub" store="$TMP_ROOT/homes-store" out before i=0 url refused holder pending woken
  if ! tasks-axi show --help 2>&1 | grep -q -- --any-home || ! command -v python3 >/dev/null 2>&1; then
    echo "skip: this tasks-axi has no home scope; the store-to-store handoff needs the fork build"
    return 0
  fi
  setup_homes "$home" "$sub"
  fm_test_tasks_toml "$home/.tasks.toml"
  mkdir -p "$home/config" "$sub/config" "$store"
  printf 'fleet-tasks\n' > "$home/config/tasks-axi-backend"
  printf 'fleet-tasks\n' > "$sub/config/tasks-axi-backend"
  printf '## In flight\n\n## Queued\n- [ ] md-frozen - only in the frozen file (repo: alpha)\n\n## Done\n' > "$home/data/backlog.md"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$sub/data/backlog.md"
  jq -cn '[{id: "hm-1", title: "Store work"}, {id: "hm-2", title: "Next work", blocked_by: ["hm-1"]},
      {id: "hm-3", title: "A third home row", home: "other"},
      {id: "hm-4", title: "Plain work"},
      {id: "hm-7", title: "Gated work", blocked_by: ["hm-3"]},
      {id: "hm-11", title: "Work after the call", blocked_by: ["hm-cap"]},
      {id: "hm-12", title: "Requested work", body: "The detail.\n\njade-request: j-1\nOwner: fleet"},
      {id: "hm-cap", title: "Which one?", lane: "needs_you", kind: "captain", owner: "arjun", options_json: {ask: "Which?"}}]
    | {tasks: map({body: "The detail.\n\nOwner: fleet", lane: "ready", home: null,
    kind: "task", repo: "alpha", domain: "fleet", priority: "p1", owner: "fleet", options_json: null,
    created_at: "2026-12-10T12:00:00.000Z", updated_at: "2026-12-10T12:00:00.000Z", wake_at: null,
    due_at: null, asked_person: null, batch_tag: null, claim: null} + .)}' > "$store/tasks.json"
  : > "$store/requests.log"
  python3 -I "$ROOT/tests/assets/fleet-tasks-stub.py" "$store/tasks.json" "$store/port" "$store/requests.log" &
  STORE_STUB_PID=$!
  while [ ! -s "$store/port" ]; do
    i=$((i + 1))
    [ "$i" -le 200 ] || fail "the Fleet Tasks stub did not start"
    sleep 0.05
  done
  url="http://127.0.0.1:$(cat "$store/port")"

  # A blocker handed off without the row here that waits on it refuses, since
  # the store cannot drop the link and this home's work would wait on the
  # mate's.
  out=$(FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url" \
    "$ROOT/bin/fm-backlog-handoff.sh" design hm-1 2>&1) && fail "a blocker was handed off without the row waiting on it: $out"
  assert_contains "$out" "an open row here would wait on a row going to secondmate design (hm-2 waits on hm-1)" "the waiting row was not named: $out"
  assert_contains "$out" 'hand off each waiting row with its blocker' "the split refusal did not name the way: $out"
  assert_contains "$out" 'nothing was handed off' "the split refusal did not say nothing moved: $out"
  ! jq -e 'select(.method == "POST")' "$store/requests.log" >/dev/null || fail "a refused split wrote to the store"

  # A row whose control lock another writer holds is not edited, and nothing
  # in the batch is.
  sleep 60 &
  holder=$!
  mkdir -p "$home/state/.control-hm-1.lock"
  printf '%s\n' "$holder" > "$home/state/.control-hm-1.lock/pid"
  out=$(FM_HOME="$home" FM_HANDOFF_ROW_LOCK_SECS=1 FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url" \
    "$ROOT/bin/fm-backlog-handoff.sh" design hm-1 hm-2 2>&1) && { kill "$holder" 2>/dev/null; fail "a store handoff edited a row whose control lock was held: $out"; }
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  rm -rf "$home/state/.control-hm-1.lock"
  assert_contains "$out" "the control lock for hm-1 was not freed" "the store handoff did not wait on the row's lock: $out"
  ! jq -e 'select(.method == "POST")' "$store/requests.log" >/dev/null || fail "the refused store handoff wrote to the store"
  assert_absent "$home/state/.backlog-handoff-design.wake-pending" "the refused store handoff left a wake for nothing"

  out=$(FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url" \
    "$ROOT/bin/fm-backlog-handoff.sh" design hm-1 hm-2 2>&1) || fail "the store-to-store handoff failed: $out"
  assert_contains "$out" 'handed off 2 row(s) to secondmate design in the Fleet Tasks store: hm-1 hm-2' "the handoff did not report the edits: $out"
  [ "$(jq -c '[.tasks[] | select(.id == "hm-1" or .id == "hm-2") | [.lane, .home, .title]]' "$store/tasks.json")" = '[["ready","design","Store work"],["ready","design","Next work"]]' ] \
    || fail "the rows did not become the mate's, unchanged: $(jq -c '.tasks[] | select(.id == "hm-1" or .id == "hm-2")' "$store/tasks.json")"
  [ "$(jq -c 'select(.method == "POST") | [.path, (.body | fromjson | {home}), .headers["x-fleet-expected-home"]]' "$store/requests.log" | tr '\n' ' ')" \
    = '["/api/tasks/hm-1/edit",{"home":"design"},"main"] ["/api/tasks/hm-2/edit",{"home":"design"},"main"] ' ] \
    || fail "the handoff wrote more than each row's home, or not as the main home: $(jq -c 'select(.method == "POST")' "$store/requests.log")"
  out=$(FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url" "$ROOT/bin/fm-tasks-axi.sh" list 2>&1) \
    || fail "the main home could not list its rows: $out"
  assert_contains "$out" 'hm-4' "the main home lost its own row: $out"
  assert_not_contains "$out" 'hm-1,' "the main home still lists a handed-off row: $out"
  assert_not_contains "$out" 'hm-2,' "the main home still lists a handed-off row: $out"
  assert_not_contains "$out" 'hm-3' "the main home lists another home's row: $out"
  out=$(FM_HOME="$sub" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url" "$ROOT/bin/fm-tasks-axi.sh" list 2>&1) \
    || fail "the mate could not list its rows: $out"
  assert_contains "$out" 'hm-1' "the mate does not list a row it was handed: $out"
  assert_contains "$out" 'hm-2' "the mate does not list a row it was handed: $out"
  assert_not_contains "$out" 'hm-4' "the mate lists the main home's row: $out"
  # The link went with both of its rows: the mate starts the blocker first.
  out=$(FM_HOME="$sub" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url" "$ROOT/bin/fm-tasks-axi.sh" ready 2>&1) \
    || fail "the mate could not read its ready rows: $out"
  assert_contains "$out" 'hm-1' "the mate cannot start the blocker it was handed: $out"
  assert_not_contains "$out" 'hm-2' "the mate is offered a row whose blocker is still open: $out"
  # No handoff record: the store holds the row in the mate's home, and that is all.
  assert_absent "$home/state/inbox/.handed-off/hm-1" "the store handoff kept a handed-off record"
  assert_absent "$sub/state/inbox/.handed-in/hm-1" "the store handoff kept a handed-in record"
  assert_contains "$(inbox_body_stream "$home/state" design)" 'New routed work is in your backlog' "the mate was not woken"
  assert_absent "$home/state/.backlog-handoff-design.wake-pending" "the delivered wake stayed pending"
  grep -q '^- \[' "$sub/data/backlog.md" && fail "the store edit wrote a markdown copy into the mate's backlog"
  [ ! -e "$home/data/handoff/design.outbox.md" ] || fail "the store edit staged an outbox"

  # A rerun of the same command writes nothing and wakes the mate again, so
  # a run that stopped after its edits is finished by repeating it.
  before=$(wc -l < "$store/requests.log")
  woken=$(inbox_record_count "$home/state" design)
  out=$(FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url" \
    "$ROOT/bin/fm-backlog-handoff.sh" design hm-1 2>&1) || fail "the store-to-store rerun failed: $out"
  assert_contains "$out" "already in secondmate design's home" "the rerun did not find the row in the mate's home: $out"
  ! tail -n +"$((before + 1))" "$store/requests.log" | jq -e 'select(.method == "POST")' >/dev/null \
    || fail "the store-to-store rerun wrote to the store"
  [ "$(inbox_record_count "$home/state" design)" -eq "$((woken + 1))" ] || fail "the rerun did not wake the mate again"

  # A row's own blocker may stay where it is, in the mate's home, a third
  # home or this one (a captain call this home keeps): the store keeps the
  # link, so the row waits in the mate's home until the blocker closes.
  jq '.tasks += [(.tasks[] | select(.id == "hm-4") | .id = "hm-9" | .blocked_by = ["hm-1"])]' "$store/tasks.json" > "$store/tasks.next" \
    && mv "$store/tasks.next" "$store/tasks.json"
  out=$(FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url" \
    "$ROOT/bin/fm-backlog-handoff.sh" design hm-9 hm-7 hm-11 2>&1) || fail "rows whose blockers stay behind were refused: $out"
  [ "$(jq -c '[.tasks[] | select(.id == "hm-9" or .id == "hm-7" or .id == "hm-11") | .home]' "$store/tasks.json")" = '["design","design","design"]' ] \
    || fail "rows whose blockers stay behind did not move: $(jq -c '[.tasks[] | [.id, .home]]' "$store/tasks.json")"
  [ "$(jq -c '[.tasks[] | select(.id == "hm-7" or .id == "hm-11") | .blocked_by]' "$store/tasks.json")" = '[["hm-3"],["hm-cap"]]' ] \
    || fail "a moved row lost its link"
  out=$(FM_HOME="$sub" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url" "$ROOT/bin/fm-tasks-axi.sh" ready 2>&1) \
    || fail "the mate could not read its ready rows: $out"
  assert_not_contains "$out" 'hm-7' "the mate is offered a row whose third-home blocker is open: $out"
  assert_not_contains "$out" 'hm-11' "the mate is offered a row whose captain call here is open: $out"

  for refused in 'hm-3' 'hm-cap' 'hm-4 hm-3' 'hm-4 hm-none'; do
    before=$(wc -l < "$store/requests.log")
    # shellcheck disable=SC2086  # Each case is a list of keys.
    out=$(FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url" \
      "$ROOT/bin/fm-backlog-handoff.sh" design $refused 2>&1) && fail "the store-to-store handoff of $refused was not refused: $out"
    assert_contains "$out" 'nothing was handed off' "$refused was refused for another reason: $out"
    ! tail -n +"$((before + 1))" "$store/requests.log" | jq -e 'select(.method == "POST")' >/dev/null \
      || fail "the refused handoff of $refused wrote to the store"
  done
  assert_contains "$(FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url" \
    "$ROOT/bin/fm-backlog-handoff.sh" design hm-3 2>&1)" "it is home other's row" "a third home's row was not named as such"
  [ "$(jq -c '[.tasks[] | select(.id == "hm-3" or .id == "hm-4" or .id == "hm-cap") | .home]' "$store/tasks.json")" = '["other",null,null]' ] \
    || fail "a refused handoff moved a row: $(jq -c '[.tasks[] | [.id, .home]]' "$store/tasks.json")"

  # An edit the store committed but whose answer was lost is read back and
  # counted handed off.
  jq '.lose_answer = ["hm-4"]' "$store/tasks.json" > "$store/tasks.next" && mv "$store/tasks.next" "$store/tasks.json"
  out=$(FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url" \
    "$ROOT/bin/fm-backlog-handoff.sh" design hm-4 2>&1) || fail "a handoff whose edit answer was lost failed: $out"
  assert_contains "$out" 'handed off 1 row(s) to secondmate design in the Fleet Tasks store: hm-4' "the lost answer was not read back: $out"

  # A row carrying a requester's line refuses, naming the way by hand, since
  # its requester follows it from this home and a store handoff leaves none.
  before=$(wc -l < "$store/requests.log")
  out=$(FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url" \
    "$ROOT/bin/fm-backlog-handoff.sh" design hm-12 2>&1) && fail "a row carrying a jade-request line was handed off: $out"
  # shellcheck disable=SC2016  # The backticks are the message's own.
  assert_contains "$out" 'it carries `jade-request: j-1`' "the request line was not named: $out"
  assert_contains "$out" 'tasks-axi update hm-12 --meta home=design' "the request refusal did not name the way by hand: $out"
  ! tail -n +"$((before + 1))" "$store/requests.log" | jq -e 'select(.method == "POST")' >/dev/null \
    || fail "the refused request-line handoff wrote to the store"

  # The wake is marked before the first edit: an edit that fails after
  # another landed leaves the mate woken for the row that moved, and a run
  # that moves nothing leaves no wake behind.
  jq '.tasks += [(.tasks[] | select(.id == "hm-4") | (.id = "hm-13", .id = "hm-14") | .home = null)] | .fail_edit = ["hm-14"]' \
    "$store/tasks.json" > "$store/tasks.next" && mv "$store/tasks.next" "$store/tasks.json"
  out=$(FM_HOME="$home" FM_HANDOFF_STORE_EDIT_SECS=5 FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url" \
    "$ROOT/bin/fm-backlog-handoff.sh" design hm-14 2>&1) && fail "a failed store edit was reported handed off: $out"
  assert_contains "$out" 'hm-14 could not be handed to secondmate design' "the failed edit was not named: $out"
  assert_absent "$home/state/.backlog-handoff-design.wake-pending" "a run that moved nothing left a wake behind"
  woken=$(inbox_record_count "$home/state" design)
  out=$(FM_HOME="$home" FM_HANDOFF_STORE_EDIT_SECS=5 FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url" \
    "$ROOT/bin/fm-backlog-handoff.sh" design hm-13 hm-14 2>&1) && fail "a batch with a failed store edit succeeded: $out"
  assert_contains "$out" 'handed off before it: hm-13' "the row handed off before the failure was not named: $out"
  [ "$(inbox_record_count "$home/state" design)" -eq "$((woken + 1))" ] || fail "the mate was not woken for the row that moved"
  [ "$(jq -c '[.tasks[] | select(.id == "hm-13" or .id == "hm-14") | .home]' "$store/tasks.json")" = '["design",null]' ] \
    || fail "the failed batch moved the wrong rows"
  jq 'del(.fail_edit)' "$store/tasks.json" > "$store/tasks.next" && mv "$store/tasks.next" "$store/tasks.json"

  # An unfinished outbox handoff to the same mate (its outbox or its stage
  # still holds rows, or a row here still carries its hold without being its
  # forwarding row) refuses a store handoff before any write.
  jq '.tasks += [(.tasks[] | select(.id == "hm-7") | .id = "hm-6" | .home = null | .blocked_by = [])]' "$store/tasks.json" > "$store/tasks.next" \
    && mv "$store/tasks.next" "$store/tasks.json"
  for pending in "$home/data/handoff/design.outbox.md" "$home/state/.backlog-handoff-design.stage.md" held; do
    if [ "$pending" = held ]; then
      jq '.tasks += [(.tasks[] | select(.id == "hm-6") | .id = "hm-held" | .lane = "parked"
          | .options_json = {note: "handed off to secondmate design, closes when it reports the outcome", hold_kind: "external"})]' \
        "$store/tasks.json" > "$store/tasks.next" && mv "$store/tasks.next" "$store/tasks.json"
    else
      mkdir -p "${pending%/*}"
      printf '## Queued\n- [ ] md-out - staged work (repo: alpha)\n' > "$pending"
    fi
    before=$(wc -l < "$store/requests.log")
    out=$(FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url" \
      "$ROOT/bin/fm-backlog-handoff.sh" design hm-6 2>&1) && fail "a store handoff ran beside an unfinished outbox handoff ($pending): $out"
    assert_contains "$out" 'an outbox handoff to secondmate design is unfinished' "the refusal beside $pending gave another reason: $out"
    assert_contains "$out" '--resume-pending' "the refusal beside $pending did not name the way to finish it: $out"
    assert_contains "$out" 'tasks-axi unhold <key> --backend fleet-tasks' "the refusal beside $pending did not name the way by hand: $out"
    case "$pending" in
    held) assert_contains "$out" 'bin/fm-backlog-handoff.sh design hm-held)' "the held row's rerun was not named: $out" ;;
    *stage.md) assert_contains "$out" 'bin/fm-backlog-handoff.sh design md-out)' "the staged row's rerun was not named: $out" ;;
    esac
    ! tail -n +"$((before + 1))" "$store/requests.log" | jq -e 'select(.method == "POST")' >/dev/null \
      || fail "the store handoff beside $pending wrote to the store"
    if [ "$pending" = held ]; then
      assert_contains "$out" 'its hold is on hm-held' "the held row was not named: $out"
      jq '.tasks |= map(select(.id != "hm-held"))' "$store/tasks.json" > "$store/tasks.next" && mv "$store/tasks.next" "$store/tasks.json"
    else
      rm -f "$pending"
    fi
  done

  # A row owed a handoff note's reply refuses, naming the way by hand, until
  # the note has its reply.
  mkdir -p "$home/state/inbox/.requests" "$home/state/inbox/.replies"
  printf 'n-owed\n' > "$home/state/inbox/.requests/handoff:hm-6"
  printf 'request_id=handoff:hm-6\n--\nPlease do hm-6.\n' > "$home/state/inbox/n-owed.note"
  out=$(FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url" \
    "$ROOT/bin/fm-backlog-handoff.sh" design hm-6 2>&1) && fail "a row owed a note reply was handed off: $out"
  assert_contains "$out" 'it answers a handoff note here with no reply yet' "the owed note was not named: $out"
  assert_contains "$out" 'tasks-axi update hm-6 --meta home=design' "the owed-note refusal did not name the way by hand: $out"
  printf 'done\n' > "$home/state/inbox/.replies/n-owed"
  out=$(FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url" \
    "$ROOT/bin/fm-backlog-handoff.sh" design hm-6 2>&1) || fail "a row whose note has its reply was refused: $out"

  # An empty outbox left from an older handoff refuses too, naming its
  # removal by hand, since a Fleet Tasks mate never takes it and it would hold
  # back the mate's wake.
  jq '.tasks += [(.tasks[] | select(.id == "hm-6") | .id = "hm-10" | .home = null)]' "$store/tasks.json" > "$store/tasks.next" \
    && mv "$store/tasks.next" "$store/tasks.json"
  mkdir -p "$home/data/handoff"
  printf '## Queued\n' > "$home/data/handoff/design.outbox.md"
  before=$(wc -l < "$store/requests.log")
  out=$(FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url" \
    "$ROOT/bin/fm-backlog-handoff.sh" design hm-10 2>&1) && fail "a store handoff ran beside an empty outbox: $out"
  assert_contains "$out" "rm $home/data/handoff/design.outbox.md" "the empty outbox's removal was not named: $out"
  ! tail -n +"$((before + 1))" "$store/requests.log" | jq -e 'select(.method == "POST")' >/dev/null \
    || fail "the store handoff beside an empty outbox wrote to the store"
  rm -f "$home/data/handoff/design.outbox.md"
  [ "$(cksum < "$home/data/backlog.md")" = "$(printf '## In flight\n\n## Queued\n- [ ] md-frozen - only in the frozen file (repo: alpha)\n\n## Done\n' | cksum)" ] \
    || fail "the store-to-store handoff changed data/backlog.md"
  kill "$STORE_STUB_PID" 2>/dev/null || true
  STORE_STUB_PID=
  pass "a fleet-tasks main home hands rows to a fleet-tasks mate as a row edit plus the wake, and refuses before any write"
}

test_handoff_wakes_live_local_receiver
test_store_sender_hands_a_row_to_a_local_mate
test_store_sender_hands_a_row_to_a_store_mate
test_forwarding_row_closes_by_every_route_the_mate_closes_its_copy
test_a_report_the_close_could_not_write_is_retried_by_the_poll
test_resume_pending_adopts_a_row_handed_off_before_the_record
test_forwarding_row_closes_with_the_mates_pr
test_forwarding_row_closes_as_failed
test_failed_forwarding_row_carries_the_failure
test_interrupted_failed_close_finishes_on_the_next_poll
test_forwarding_row_closes_with_a_gitlab_merge_request
test_rehandoff_of_a_forwarded_row_is_idempotent
test_cwd_tasks_toml_does_not_redirect_handoff
test_failed_wake_retries_when_the_item_is_already_present
test_known_receiver_failure_remains_retryable_after_grace
test_known_failure_restores_retry_after_reconciliation_race
test_move_crash_keeps_wake_pending_for_recovery
test_pre_move_crash_does_not_wake_until_move_lands
test_delivery_confirmation_crash_does_not_resend
test_unresolved_delivery_attempt_refuses_immediate_resend
test_concurrent_local_handoffs_serialize_move_and_wake
test_local_teardown_waits_for_handoff_wake
test_local_teardown_preserves_wake_when_home_removal_fails
test_body_moves_when_followed_by_another_item
test_body_moves_when_followed_by_section_heading
test_multi_paragraph_body_with_internal_blanks_moves_whole
test_body_moves_when_last_lines_of_file
test_eof_body_before_seeded_destination_section_keeps_boundary
test_untouched_eof_line_preserves_terminator
test_body_handoff_is_idempotent
test_noncanonical_indented_continuations_refuse_without_changes
test_indented_heading_is_not_section_boundary
test_registry_home_with_pre_home_parentheses
test_registry_home_missing_field_fails_cleanly
test_handoff_warns_when_a_moved_item_still_owes_a_public_reply
test_handoff_is_silent_about_public_commitments_without_the_relay
test_handoff_refuses_a_claimed_row
test_handoff_waits_on_a_held_row_lock

echo "ALL TESTS PASSED"

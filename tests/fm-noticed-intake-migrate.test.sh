#!/usr/bin/env bash
# Behavior tests for bin/fm-noticed-intake-migrate.sh: a dry run changes
# nothing, --apply moves open idea and noticed filing holds into the intake
# lane and skips every other class with its reason, a rerun changes nothing,
# and --reverse gives each untouched row its captain hold back with the same
# hold bucket and age, leaving a row he answered since in intake.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

MIGRATE="$ROOT/bin/fm-noticed-intake-migrate.sh"
TMP_ROOT=$(fm_test_tmproot fm-noticed-intake-migrate)

command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  fakebin=$(fm_fakebin "$home")
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  printf '%s\n' "$home"
}

in_home() {  # <home> <command...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" FM_NOTICED_NOW=2026-12-10 "$@"
}

tasks() {  # <home> <tasks-axi args...>
  in_home "$1" "$ROOT/bin/fm-tasks-axi.sh" "${@:2}"
}

# hold <home> <id> <reason> [<flags>...]: a captain hold as filings before the
# intake lane made it, stamped a month back so the call reads aged.
hold() {
  FM_CAPTAIN_HOLD_NOW=2026-11-01T00:00:00Z in_home "$1" "$ROOT/bin/fm-captain-hold.sh" hold "$2" --kind reversible \
    --reason "$3" "${@:4}" >/dev/null
}

migrate() {  # <home> <args...>
  in_home "$1" "$MIGRATE" "${@:2}"
}

# The snapshot's view of each row: what makes a captain call, and its age.
snapshot_rows() {  # <home>
  in_home "$1" "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input \
    | jq -r '.backlog.records[] | select(.structured) | "\(.id) \(.hold_kind) \(.hold_bucket) \(.hold_age_days) \(.owned_by)"'
}

seed() {  # <home>
  local home=$1
  tasks "$home" add idea-a "Idea A" --kind idea --body "Idea 2026-10-30 by t1: Idea A" >/dev/null || return 1
  hold "$home" idea-a "Idea by t1 on 2026-10-30: Idea A Why it may matter: y" || return 1
  tasks "$home" add idea-g "Idea G" --kind idea --body "Idea 2026-10-30 by t1: Idea G" >/dev/null || return 1
  hold "$home" idea-g "Idea by t1 on 2026-10-30: Idea G Why it may matter: y" || return 1
  tasks "$home" add idea-d "Idea D" --kind idea --body "Idea 2026-10-30 by t1: Idea D" >/dev/null || return 1
  hold "$home" idea-d "Idea by t1" --until 2099-01-05 || return 1
  tasks "$home" add idea-e "Idea E" --kind idea --body "Idea 2026-10-30 by t1: Idea E" --batch board:atlas-1 >/dev/null || return 1
  hold "$home" idea-e "Idea by t1" || return 1
  tasks "$home" add noticed-b "Noticed B" --kind noticed --body "Noticed 2026-10-30 by t1: Noticed B" >/dev/null || return 1
  hold "$home" noticed-b "Noticed by t1 on 2026-10-30 (call: ruling): B Why it may matter: y" || return 1
  tasks "$home" add noticed-c "Noticed C" --kind noticed --body "Noticed 2026-10-30 by t1: Noticed C" >/dev/null || return 1
  hold "$home" noticed-c "Should we retire C?" || return 1
  tasks "$home" add noticed-f "Routine F" --kind noticed --body "Noticed 2026-10-30 by t1: Routine F" >/dev/null
}

test_forward_moves_filing_holds_and_skips_the_rest() {
  local home out before rc=0
  home=$(make_home forward)
  seed "$home" || fail "could not seed the backlog"
  cp "$home/data/backlog.md" "$home/before.md"
  out=$(migrate "$home") || fail "the dry run failed: $out"
  assert_equals "dry run: nothing is changed; pass --apply to do it
move: idea-a (idea)
move: idea-g (idea)
skipped: idea-d (his deferral to 2099-01-05 stands; run again after it)
skipped: idea-e (a member of Batch: board:atlas-1; it moves with its group's call)
move: noticed-b (noticed, call: ruling)
skipped: noticed-c (its hold asks another question than its filing)" "$out" "the dry run did not name each row's verdict"
  cmp -s "$home/before.md" "$home/data/backlog.md" || fail "the dry run changed the backlog"
  [ ! -e "$home/state/noticed/intake-migration.tsv" ] || fail "the dry run wrote the manifest"
  out=$(migrate "$home" --apply) || fail "the move failed: $out"
  assert_equals "move: idea-a (idea)
move: idea-g (idea)
skipped: idea-d (his deferral to 2099-01-05 stands; run again after it)
skipped: idea-e (a member of Batch: board:atlas-1; it moves with its group's call)
move: noticed-b (noticed, call: ruling)
skipped: noticed-c (its hold asks another question than its filing)" "$out" "the move did not report each row"
  out=$(snapshot_rows "$home")
  assert_contains "$out" "idea-a external null" "a moved idea still reads as a captain call"
  assert_contains "$out" "noticed-b external null" "a moved noticed call still reads as a captain call"
  assert_contains "$out" "noticed-c captain aged" "a skipped row lost its captain hold"
  assert_contains "$(tasks "$home" show noticed-b --full)" 'hold_reason: "intake: waits for the Monday triage, call: ruling"' \
    "a moved noticed call does not name its call kind"
  assert_contains "$(tasks "$home" show idea-a --full)" "Captain hold set: 2026-11-01T00:00:00Z" "the move dropped the hold's history"
  assert_contains "$(tasks "$home" show idea-a --full)" "Moved to intake 2026-12-10 from a captain hold" "the move left no note"
  assert_equals fleet "$(tasks "$home" owner idea-a)" "a moved row is not the fleet's"
  assert_contains "$(tasks "$home" ready)" "count: 1" "a moved row became dispatchable"
  assert_contains "$(in_home "$home" "$ROOT/bin/fm-noticed.sh" intake)" "idea-a	idea" "a moved idea is not in intake"
  # A rerun finds nothing left to move and changes nothing.
  cp "$home/data/backlog.md" "$home/after.md"
  out=$(migrate "$home" --apply) || fail "the rerun failed: $out"
  assert_contains "$out" "already: idea-a (in intake)" "the rerun did not see the moved row"
  cmp -s "$home/after.md" "$home/data/backlog.md" || fail "the rerun changed the backlog"
  # A secondmate home is refused.
  printf 'mate-1\n' > "$home/.fm-secondmate-home"
  out=$(migrate "$home" --apply 2>&1) || rc=$?
  expect_code 2 "$rc" "a secondmate home was migrated"
  assert_contains "$out" "is a secondmate home" "the refusal does not say why"
  pass "a dry run changes nothing, --apply moves only filing holds into intake with their history, and a rerun is a no-op"
}

test_reverse_restores_each_untouched_row_exactly() {
  local home out before after
  home=$(make_home reverse)
  seed "$home" || fail "could not seed the backlog"
  before=$(snapshot_rows "$home") || fail "the first snapshot failed"
  migrate "$home" --apply >/dev/null || fail "the move failed"
  # His answer on one moved row since the move keeps it in intake.
  in_home "$home" "$ROOT/bin/fm-noticed.sh" answer idea-g keep --words "Keep it" >/dev/null || fail "could not answer idea-g"
  in_home "$home" "$ROOT/bin/fm-noticed.sh" snooze idea-a >/dev/null || fail "could not snooze idea-a"
  cp "$home/data/backlog.md" "$home/moved.md"
  out=$(migrate "$home" --reverse) || fail "the reverse dry run failed: $out"
  assert_equals "dry run: nothing is changed; pass --apply to do it
restore: idea-a
skipped: idea-g (his answer is recorded since the move)
restore: noticed-b" "$out" "the reverse dry run did not name each row's verdict"
  cmp -s "$home/moved.md" "$home/data/backlog.md" || fail "the reverse dry run changed the backlog"
  out=$(migrate "$home" --reverse --apply) || fail "the reverse failed: $out"
  assert_equals "restore: idea-a
skipped: idea-g (his answer is recorded since the move)
restore: noticed-b" "$out" "the reverse did not report each row"
  after=$(snapshot_rows "$home") || fail "the last snapshot failed"
  assert_equals "$(printf '%s\n' "$before" | grep -v '^idea-g ')" "$(printf '%s\n' "$after" | grep -v '^idea-g ')" \
    "a restored row's hold kind, bucket, age or owner changed"
  assert_contains "$after" "idea-g external null" "the answered row left intake"
  assert_contains "$(tasks "$home" show idea-a --full)" "Moved back to a captain hold 2026-12-10" "the reverse left no note"
  assert_contains "$(tasks "$home" show idea-a --full)" "Intake snoozed 2026-12-10." "the reverse dropped the row's history"
  assert_equals "idea-g" "$(cut -f1 "$home/state/noticed/intake-migration.tsv")" "the manifest does not keep only the skipped row"
  out=$(migrate "$home" --reverse --apply) || fail "the reverse rerun failed: $out"
  assert_equals "skipped: idea-g (his answer is recorded since the move)" "$out" "the reverse rerun was not a no-op"
  # Forward again after the reverse moves the restored rows once more.
  out=$(migrate "$home" --apply) || fail "the second move failed: $out"
  assert_contains "$out" "move: idea-a (idea)" "a restored row could not be moved again"
  assert_contains "$out" "already: idea-g (in intake)" "the answered row was not left as it is"
  pass "--reverse restores each untouched row's captain hold, bucket and age exactly, and leaves a row he answered"
}

test_forward_moves_filing_holds_and_skips_the_rest
test_reverse_restores_each_untouched_row_exactly

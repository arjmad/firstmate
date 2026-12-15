#!/usr/bin/env bash
# Tests for bin/fm-scorecard.sh: the audit feedback loop's scorecard line,
# read from a home's own backlog (through the real bin/fm-fleet-snapshot.sh),
# its first sightings (bin/fm-noticed.sh) and its newest audit board.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SCORECARD="$ROOT/bin/fm-scorecard.sh"
TMP_ROOT=$(fm_test_tmproot fm-scorecard)

command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

# make_home <name>: a home whose backlog holds two old queued rows, one
# captain row, one held row, one noticed row seen again this week and one
# filed this week on its second sighting, plus one first sighting waiting.
make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/data" "$home/state/noticed" "$home/config" "$home/projects"
  fm_test_tasks_toml "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] old-ship - An old ship (kind: ship) (since 2026-10-01)
- [ ] ask-arjun - A call for Arjun (kind: captain) (since 2026-11-04)
- [ ] held-idea - An idea held for him (kind: idea) (since 2026-12-01) (hold: waiting on his word) (hold-kind: captain)
- [ ] noticed-came-back - A problem seen again (kind: noticed) (since 2026-11-20)
  Noticed 2026-11-20 by ship-a: a problem
  Seen again 2026-12-05 by ship-b: it happened again
- [ ] noticed-left-by-ship-c - A second sighting (kind: noticed) (since 2026-12-06)
  Noticed 2026-12-06 by ship-d: the same problem
  First seen 2026-10-02 by ship-c: the problem (data/ship-c/notes.md)
- [ ] noticed-reopened - A problem back this week (kind: noticed) (since 2026-11-01)
  Noticed 2026-11-01 by ship-f: a problem
  Back 2026-12-04, seen by ship-g: it broke again
- [ ] noticed-unarchived - A problem back from the archive (kind: noticed) (since 2026-12-03)
  Noticed 2026-12-03 by ship-h: a problem
  Back after an earlier noticed-unarchived closed; its record is in the Done archive.

## Done
EOF
  printf 'noticed-left-by-ship-e\t2026-12-04\tship-e\tdata/ship-e/notes.md\tone more problem\n' \
    > "$home/state/noticed/sightings.tsv"
  printf '%s\n' "$home"
}

scorecard() {  # <home>
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_DATA_OVERRIDE="$1/data" FM_CONFIG_OVERRIDE="$1/config" \
    FM_SCORECARD_NOW=2026-12-07 FM_SNAPSHOT_NOW=2026-12-07T00:00:00Z "$SCORECARD"
}

test_scorecard_reads_backlog_sightings_and_the_newest_board() {
  local home out
  home=$(make_home scorecard)
  out=$(scorecard "$home") || fail "the scorecard failed: $out"
  assert_equals "scorecard 2026-12-07: backlog 7 queued (cap 250: under), 3 filed in 7 days, 3 older than 30 days, oldest 2026-10-01; calls on Arjun 1 captain rows, oldest 2026-11-04 (1 captain holds, 1 live); came back 4 rows in 7 days, 1 first sightings waiting; last board none" \
    "$out" "the scorecard without a board"
  mkdir -p "$home/data/audit-cross-pass-1201" "$home/data/audit-cross-pass-1205"
  printf '%s\n' '{"id":"a1","prior_id":"x1","call":"retire"}' '{"id":"a2","prior_id":null,"call":"machinery"}' \
    > "$home/data/audit-cross-pass-1201/merged.jsonl"
  printf '%s\n' '{"id":"b1","prior_id":["a1"],"call":"machinery"}' '{"id":"b2","prior_id":[],"call":"routine"}' \
    '{"id":"b3","prior_id":"","call":"machinery"}' '{"id":"b4","call":"retire"}' \
    > "$home/data/audit-cross-pass-1205/merged.jsonl"
  touch -t 202612010000 "$home/data/audit-cross-pass-1201/merged.jsonl"
  touch -t 202612050000 "$home/data/audit-cross-pass-1205/merged.jsonl"
  out=$(scorecard "$home") || fail "the scorecard failed: $out"
  case "$out" in
    *"; last board 1205: recurrence 1/4 (25%), retire vs machinery 1/2") ;;
    *) fail "the newest board was not read, or an empty prior_id counted: $out" ;;
  esac
  touch -t 202612060000 "$home/data/audit-cross-pass-1201/merged.jsonl"
  out=$(scorecard "$home") || fail "the scorecard failed: $out"
  case "$out" in
    *"; last board 1201: recurrence 1/2 (50%), retire vs machinery 1/1") ;;
    *) fail "the board was not chosen by modification time: $out" ;;
  esac
  pass "the scorecard counts the queue against its cap, the calls on Arjun, the rows that came back, the waiting sightings and the newest board"
}

test_scorecard_says_over_the_cap_and_fails_on_a_bad_read() {
  local home out i rc=0
  home=$(make_home over-cap)
  for i in $(seq 1 250); do
    printf -- '- [ ] row-%s - Row %s (kind: task) (since 2026-12-06)\n' "$i" "$i"
  done > "$home/rows"
  awk -v rows="$home/rows" '{ print } /^## Queued$/ { while ((getline line < rows) > 0) print line }' \
    "$home/data/backlog.md" > "$home/backlog.new"
  mv "$home/backlog.new" "$home/data/backlog.md"
  out=$(scorecard "$home") || fail "the scorecard failed: $out"
  case "$out" in
    "scorecard 2026-12-07: backlog 257 queued (cap 250: over), 253 filed in 7 days,"*) ;;
    *) fail "a queue over the cap did not say so: $out" ;;
  esac
  mv "$home/data/backlog.md" "$home/backlog.kept"
  out=$(scorecard "$home" 2>&1) || rc=$?
  expect_code 1 "$rc" "a home with no backlog read as an empty queue: $out"
  mv "$home/backlog.kept" "$home/data/backlog.md"
  rc=0
  mkdir -p "$home/data/audit-cross-pass-1206"
  printf 'not json\n' > "$home/data/audit-cross-pass-1206/merged.jsonl"
  out=$(scorecard "$home" 2>&1) || rc=$?
  expect_code 1 "$rc" "an unreadable board did not fail the read"
  rc=0
  FM_SCORECARD_NOW=12-07 "$SCORECARD" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "a bad date was not refused"
  rc=0
  "$SCORECARD" --bogus >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "an unknown argument was not refused"
  pass "the scorecard says a queue over the cap is over it, and fails on a missing backlog, an unreadable board, a bad date or a bad argument"
}

test_scorecard_reads_backlog_sightings_and_the_newest_board
test_scorecard_says_over_the_cap_and_fails_on_a_bad_read

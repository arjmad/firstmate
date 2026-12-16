#!/usr/bin/env bash
# Tests for bin/fm-capture-land.sh: landing one skill-capture PR end to end.
# A copied bin/ keeps the real record, backlog, and teardown path while
# bin/fm-pr-merge.sh and bin/fm-fleet-sync.sh are stubs that log their calls,
# and a fake gh serves the pull request, so each case asserts what was
# refused, recorded, merged, settled, and closed.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

command -v tasks-axi >/dev/null 2>&1 || fail "these tests file backlog items with tasks-axi, which was not found"
TMP_ROOT=$(fm_test_tmproot fm-capture-land-tests)
URL=https://github.com/arjmad/nova/pull/266
HEAD_SHA=1111111111111111111111111111111111111111
OTHER_SHA=2222222222222222222222222222222222222222
DIFF_ID=3333333333333333333333333333333333333333
ID=capture-nova-266

# new_case: a code root with stubbed merge and sync, a home whose nova project
# is a capture project, and a fake gh serving an open, current capture PR.
# Echoes the case directory.
new_case() {
  local c
  c=$(mktemp -d "$TMP_ROOT/case.XXXXXX")
  mkdir -p "$c/code" "$c/home/config" "$c/home/data" "$c/home/state" "$c/home/projects" "$c/fakebin"
  cp -R "$ROOT/bin" "$c/code/bin"
  cat > "$c/code/bin/fm-pr-merge.sh" <<STUB
#!/usr/bin/env bash
[ "\${FM_REVIEW_REQUIRE_CAPTURE:-}" = 1 ] || exit 2
echo "\$*" >> '$c/merge.log'
echo merge >> '$c/order.log'
cp "\$FM_HOME/state/\$1.meta" '$c/meta-at-merge' 2>/dev/null || true
exit "\$(cat '$c/merge-rc' 2>/dev/null || echo 0)"
STUB
  # The code review stub: review-state is unreviewed (the default), reviewed,
  # or unreadable; review prints review-out (default: no findings) and
  # review-err on stderr and exits review-rc, and when review-moves-head exists
  # it rewrites the PR's head; record refuses, as the real one does, when the
  # PR's head is not its --expected-head, and otherwise marks the PR reviewed.
  cat > "$c/code/bin/fm-code-review.sh" <<STUB
#!/usr/bin/env bash
[ "\${FM_REVIEW_REQUIRE_CAPTURE:-}" = 1 ] || exit 2
echo "\$*" >> '$c/review.log'
echo "\$1" >> '$c/order.log'
state=\$(cat '$c/review-state' 2>/dev/null || echo unreviewed)
case "\$1" in
  status)
    case \$state in
      reviewed) echo "reviewed: diff $DIFF_ID of \$2 carries a code review record"; exit 0 ;;
      unreadable) echo "error: could not read \$2" >&2; exit 2 ;;
      *) echo "unreviewed: diff $DIFF_ID of \$2 is standard tier for review and carries no code review record for it"; exit 1 ;;
    esac ;;
  review)
    cat '$c/review-out' 2>/dev/null || echo "posted: 0 inline, 0 file and 0 general comments for 0 findings on \$2"
    cat '$c/review-err' >&2 2>/dev/null || true
    [ ! -e '$c/review-moves-head' ] || printf '%s\t%s\t%s\tmain\t%s\t%s\n' OPEN false nova/skill-capture $OTHER_SHA false > '$c/pr.tsv'
    exit "\$(cat '$c/review-rc' 2>/dev/null || echo 0)" ;;
  record)
    head=\$(cut -f5 '$c/pr.tsv')
    [ "\$3 \$4" = "--expected-head \$head" ] || { echo "error: the head of \$2 is \$head, not \$4 the caller reviewed, so nothing was recorded; review it again" >&2; exit 1; }
    echo reviewed > '$c/review-state'
    echo "reviewed: diff $DIFF_ID of \$2 carries a code review record"
    echo "published: review success at $HEAD_SHA" >&2 ;;
esac
STUB
  cat > "$c/code/bin/fm-fleet-sync.sh" <<STUB
#!/usr/bin/env bash
echo "\$*" >> '$c/sync.log'
[ "\${1:-}" != --settle-capture ] || cat '$c/sync-out' 2>/dev/null || true
STUB
  chmod +x "$c/code/bin/fm-pr-merge.sh" "$c/code/bin/fm-fleet-sync.sh" "$c/code/bin/fm-code-review.sh"
  cat > "$c/fakebin/gh" <<STUB
#!/usr/bin/env bash
echo "\$*" >> '$c/gh.log'
case "\$1 \$2" in
  "pr view") case "\$*" in
      *"-q .headRefOid"*) echo $HEAD_SHA ;;
      *"--jq .state") cat '$c/state-after-merge' 2>/dev/null || echo MERGED ;;
      *) cat '$c/pr.tsv' ;;
    esac ;;
  "api repos/arjmad/nova") echo main ;;
  "api repos/arjmad/nova/compare/"*) cat '$c/behind' ;;
  *) exit 1 ;;
esac
STUB
  chmod +x "$c/fakebin/gh"
  # The record's tmux-shaped endpoint is one no server holds, so teardown's
  # close must read exactly that, even on a host with no tmux installed.
  cat > "$c/fakebin/tmux" <<'STUB'
#!/usr/bin/env bash
echo "no server running on /tmp/tmux-fm-capture-land/default" >&2
exit 1
STUB
  chmod +x "$c/fakebin/tmux"
  git init -q "$c/home/projects/nova"
  git -C "$c/home/projects/nova" remote add origin git@github.com:arjmad/nova.git
  git init -q "$c/home/projects/other"
  git -C "$c/home/projects/other" remote add origin https://github.com/arjmad/other.git
  printf '%s\n' "nova ~/code/agents/nova capture=skills/:cron/skill-capture.sh echo post" \
    "other ~/code/other ./deploy.sh capture=skills/:x" > "$c/home/config/live-checkouts"
  fm_test_tasks_toml "$c/home/.tasks.toml"
  printf '%s\n' '## In flight' '' '## Queued' '' '## Done' > "$c/home/data/backlog.md"
  set_pr "$c" OPEN false nova/skill-capture "$HEAD_SHA"
  echo 0 > "$c/behind"
  echo "nova live ~/code/agents/nova: synced abc..def" > "$c/sync-out"
  printf '%s\n' "$c"
}

# set_pr <case> <state> <draft> <head-branch> <head-sha> [cross-repo]
set_pr() {
  printf '%s\t%s\t%s\tmain\t%s\t%s\n' "$2" "$3" "$4" "$5" "${6:-false}" > "$1/pr.tsv"
}

# land <case> [args...]: run the command; output in $OUT, exit in $RC.
land() {
  local c=$1
  shift
  RC=0
  OUT=$(PATH="$c/fakebin:$PATH" FM_HOME="$c/home" "$c/code/bin/fm-capture-land.sh" "$@" 2>&1) || RC=$?
}

backlog_section_of() {  # <case> <id>: the backlog section holding the item
  awk -v id="$2" '/^## /{s=$0} index($0, id) {print s; exit}' "$1/home/data/backlog.md"
}

test_lands_an_open_capture_pr_end_to_end() {
  local c
  c=$(new_case)
  land "$c" "$URL" --head "$HEAD_SHA"
  assert_equals 0 "$RC" "an open green capture PR lands: $OUT"
  assert_equals "$ID $URL" "$(cat "$c/merge.log")" "the merge goes through bin/fm-pr-merge.sh with the task record"
  grep -qx 'worktree=' "$c/meta-at-merge" || fail "the record names no worktree"
  grep -qxF "project=$c/home/projects/nova" "$c/meta-at-merge" || fail "the record names the capture project"
  grep -qxF "capture_land=$URL" "$c/meta-at-merge" || fail "the record is marked as this command's"
  assert_equals "--settle-capture $c/home/projects/nova" "$(head -1 "$c/sync.log")" "the live checkout is settled through fleet sync"
  assert_absent "$c/home/state/$ID.meta" "the record is closed"
  assert_equals "## Done" "$(backlog_section_of "$c" "$ID")" "the backlog item is Done"
  assert_contains "$OUT" "landed: $URL" "the outcome is reported"
  pass "an open capture PR is recorded, merged, settled, synced, and closed"
}

test_unreviewed_capture_is_reviewed_and_recorded_before_merge() {
  local c
  c=$(new_case)
  land "$c" "$URL" --head "$HEAD_SHA"
  assert_equals 0 "$RC" "an unreviewed capture PR with a clean review lands: $OUT"
  assert_equals "status review record merge" "$(tr '\n' ' ' < "$c/order.log" | sed 's/ $//')" \
    "the review runs and is recorded before the merge"
  assert_equals "review $URL --author capture" "$(sed -n 2p "$c/review.log")" \
    "the review runs on the review script's own pinned model"
  assert_contains "$(sed -n 3p "$c/review.log")" "record $URL --expected-head $HEAD_SHA --note " \
    "the record is bound to the checked head and names the unattended review"
  assert_contains "$OUT" "landed: $URL" "the outcome is reported"
  pass "an unreviewed capture PR gets its code review and record, then merges"
}

test_reviewed_capture_merges_without_a_new_review() {
  local c
  c=$(new_case)
  echo reviewed > "$c/review-state"
  land "$c" "$URL"
  assert_equals 0 "$RC" "a reviewed capture PR lands: $OUT"
  assert_equals "status merge" "$(tr '\n' ' ' < "$c/order.log" | sed 's/ $//')" "no second review or record runs"
  pass "a capture PR that already carries its record merges without a new review"
}

test_review_that_does_not_pass_keeps_the_record_and_merges_nothing() {
  local c
  # Findings: posted for the owner, never recorded over.
  c=$(new_case)
  echo "posted: 2 inline, 0 file and 0 general comments for 2 findings on $URL" > "$c/review-out"
  land "$c" "$URL"
  assert_equals 1 "$RC" "a review with findings does not land"
  assert_contains "$OUT" "on $URL; first run fm-code-review.sh plan $URL --author capture, escalate if it says so and follow its step_back; then answer" "capture recovery must plan before a fix"
  assert_contains "$OUT" "after a push run fm-code-review.sh review $URL --author capture" "capture fix must be reviewed"
  assert_contains "$OUT" "--answer ID" "capture recovery must explain blocker answers"
  assert_contains "$(printf '%s\n' "$OUT" | tail -n 1)" "not landed: code review posted 2 finding(s) on $URL" \
    "the last line, which autoland's wake carries, names the findings first, inside its 160 characters"
  assert_equals "status review" "$(tr '\n' ' ' < "$c/order.log" | sed 's/ $//')" "nothing is recorded or merged"
  assert_present "$c/home/state/$ID.meta" "the record stays for the re-run"
  assert_equals "## In flight" "$(backlog_section_of "$c" "$ID")" "the backlog item stays in flight"
  # A failed review run.
  c=$(new_case)
  echo 1 > "$c/review-rc"
  echo "error: the reviewer's own words" > "$c/review-out"
  printf '%s\n' "error: the review printed no JSON findings block, so no finding was posted; its output is above" \
    "error: run the review again" > "$c/review-err"
  land "$c" "$URL"
  assert_equals 1 "$RC" "a failed review does not land"
  assert_contains "$(printf '%s\n' "$OUT" | tail -n 1)" "not landed: code review failed: error: the review printed no JSON findings block" \
    "the script's first error, not the reviewer's words or its last hint, is the last line"
  assert_contains "$OUT" "error: run the review again" "the script's other diagnostics stay in the output"
  assert_absent "$c/merge.log" "nothing was merged"
  # A review that printed no posted: line.
  c=$(new_case)
  echo "something else" > "$c/review-out"
  land "$c" "$URL"
  assert_equals 1 "$RC" "a review whose finding count cannot be read does not land"
  assert_absent "$c/merge.log" "nothing was merged"
  # A head that moved during the review.
  c=$(new_case)
  : > "$c/review-moves-head"
  land "$c" "$URL" --head "$HEAD_SHA"
  assert_equals 1 "$RC" "a head that moved during the review does not land"
  assert_contains "$(printf '%s\n' "$OUT" | tail -n 1)" \
    "not landed: code review record failed: error: the head of $URL is $OTHER_SHA, not $HEAD_SHA the caller reviewed" \
    "the record bound to the checked head refuses the moved head, and says so last"
  assert_equals "unreviewed" "$(cat "$c/review-state" 2>/dev/null || echo unreviewed)" "a moved head is never recorded"
  assert_absent "$c/merge.log" "nothing was merged"
  # An unreadable review state.
  c=$(new_case)
  echo unreadable > "$c/review-state"
  land "$c" "$URL"
  assert_equals 1 "$RC" "an unreadable review state does not land"
  assert_equals "status" "$(tr '\n' ' ' < "$c/order.log" | sed 's/ $//')" "no review runs on an unreadable state"
  pass "a review with findings, a failed or unreadable review, or a moved head records nothing and merges nothing"
}

test_capture_start_off_entry_still_lands() {
  local c
  c=$(new_case)
  printf '%s\n' "nova ~/code/agents/nova lock=~/nova.lock capture-start=off running=~/nova.pid post-update=detached capture=skills/:cron/skill-capture.sh" \
    > "$c/home/config/live-checkouts"
  land "$c" "$URL" --head "$HEAD_SHA"
  assert_equals 0 "$RC" "a capture-start=off entry is still a capture project: $OUT"
  assert_equals "--settle-capture $c/home/projects/nova" "$(head -1 "$c/sync.log")" "its live checkout is still settled"
  pass "a capture project whose capture the sync never starts still lands and settles"
}

test_refuses_a_pr_that_is_not_a_capture_pr() {
  local c
  c=$(new_case)
  set_pr "$c" OPEN false fm/feature "$HEAD_SHA"
  land "$c" "$URL"
  assert_equals 1 "$RC" "a non-capture branch is refused"
  assert_contains "$OUT" "not arjmad/nova's capture branch nova/skill-capture" "the refusal names the branch rule"
  set_pr "$c" OPEN false nova/skill-capture "$HEAD_SHA" true
  land "$c" "$URL"
  assert_equals 1 "$RC" "a fork's capture-named branch is refused"
  land "$c" https://github.com/arjmad/other/pull/3
  assert_equals 1 "$RC" "a repository with no capture= entry is refused"
  assert_contains "$OUT" "no capture project's origin" "the refusal names the capture-project rule"
  land "$c" https://github.com/someone/nova/pull/266
  assert_equals 1 "$RC" "a same-named repository of another owner is refused"
  assert_absent "$c/merge.log" "nothing was merged"
  assert_absent "$c/home/state/$ID.meta" "nothing was recorded"
  assert_equals "" "$(backlog_section_of "$c" "$ID")" "nothing was filed"
  pass "only a capture project's own capture branch lands"
}

test_refuses_a_stale_or_draft_pr_before_recording() {
  local c
  c=$(new_case)
  land "$c" "$URL" --head "$OTHER_SHA"
  assert_equals 1 "$RC" "a head other than the noted one is refused"
  assert_contains "$OUT" "is stale: its head is $HEAD_SHA, not $OTHER_SHA" "the refusal names both heads"
  echo 2 > "$c/behind"
  land "$c" "$URL"
  assert_equals 1 "$RC" "a head behind the base is refused"
  assert_contains "$OUT" "2 commit(s) behind main" "the refusal says how far behind"
  echo 0 > "$c/behind"
  set_pr "$c" OPEN true nova/skill-capture "$HEAD_SHA"
  land "$c" "$URL"
  assert_equals 1 "$RC" "a draft is refused"
  set_pr "$c" CLOSED false nova/skill-capture "$HEAD_SHA"
  land "$c" "$URL"
  assert_equals 1 "$RC" "a closed PR is refused"
  assert_absent "$c/merge.log" "nothing was merged"
  assert_absent "$c/home/state/$ID.meta" "nothing was recorded"
  pass "a stale, draft, or closed PR is refused before anything is recorded"
}

test_refused_merge_keeps_the_record_and_a_rerun_lands() {
  local c
  c=$(new_case)
  echo 1 > "$c/merge-rc"
  echo OPEN > "$c/state-after-merge"
  land "$c" "$URL"
  assert_equals 1 "$RC" "a merge the guarded script refuses is not landed"
  assert_contains "$OUT" "not landed: bin/fm-pr-merge.sh refused $URL" "the refusal is reported"
  assert_present "$c/home/state/$ID.meta" "the record stays for the re-run"
  assert_equals "## In flight" "$(backlog_section_of "$c" "$ID")" "the backlog item stays in flight"
  assert_absent "$c/sync.log" "nothing is settled before a merge"
  echo 0 > "$c/merge-rc"
  rm -f "$c/state-after-merge"
  land "$c" "$URL"
  assert_equals 0 "$RC" "the re-run lands: $OUT"
  assert_contains "$OUT" "record: reusing task $ID" "the re-run reuses the record"
  assert_equals 2 "$(wc -l < "$c/merge.log" | tr -d ' ')" "the merge was tried twice"
  assert_equals 1 "$(grep -c "$ID" "$c/home/data/backlog.md")" "one backlog item"
  assert_absent "$c/home/state/$ID.meta" "the record is closed"
  pass "a refused merge leaves the record in flight and a re-run lands it"
}

test_merged_pr_settles_and_closes_without_merging() {
  local c
  c=$(new_case)
  set_pr "$c" MERGED false nova/skill-capture "$HEAD_SHA"
  land "$c" "$URL"
  assert_equals 0 "$RC" "an already merged capture PR finishes: $OUT"
  assert_absent "$c/merge.log" "a merged PR is not merged again"
  assert_present "$c/sync.log" "a merged PR is still settled and synced"
  assert_absent "$c/home/state/$ID.meta" "a merged PR leaves no record"
  pass "a re-run on a merged capture PR settles and syncs without merging"
}

test_stuck_settle_reports_after_landing() {
  local c
  c=$(new_case)
  echo "nova live ~/code/agents/nova: STUCK: cron/skill-capture.sh --settle failed (exit 1) - needs attention" > "$c/sync-out"
  land "$c" "$URL"
  assert_equals 3 "$RC" "a landed PR whose checkout did not settle exits 3"
  assert_contains "$OUT" "did not settle and go live" "the unfinished settle is reported"
  assert_absent "$c/home/state/$ID.meta" "the landed record is still closed"
  pass "a landed PR whose live checkout did not settle exits 3 for a re-run"
}

test_edits_waiting_for_the_scheduled_capture_still_land() {
  local c waiting
  c=$(new_case)
  waiting="nova live ~/code/agents/nova: live edits wait for the scheduled capture: 1 uncommitted path(s) under skills/ only, 1 commits behind origin/main; fast-forwards once it lands"
  printf '%s\n' "nova live ~/code/agents/nova: settle held: skills/b.md is still uncommitted, so the checkout cannot fast-forward yet; kept 1 settled path(s) at origin/main's text" \
    "$waiting" > "$c/sync-out"
  land "$c" "$URL"
  assert_equals 0 "$RC" "newer edits waiting for the scheduled capture do not make a landed PR unfinished: $OUT"
  assert_contains "$OUT" "landed: $URL; nova's live checkout keeps the landed paths at origin's text and fast-forwards once the scheduled capture of its newer edits lands" \
    "the outcome says the checkout catches up after the next scheduled capture"
  assert_absent "$c/home/state/$ID.meta" "the record is closed"
  c=$(new_case)
  printf '%s\n' "nova live ~/code/agents/nova: settle held: skills/b.md is still uncommitted, so the checkout cannot fast-forward yet; kept 0 settled path(s) at origin/main's text" \
    "nova live ~/code/agents/nova: synced 578fdf1..873e7a5; 1 uncommitted path(s) under skills/, none changed by origin, wait for the scheduled capture" \
    "nova live ~/code/agents/nova: post-update command ran at 873e7a5" > "$c/sync-out"
  land "$c" "$URL"
  assert_equals 0 "$RC" "a checkout that fast-forwarded under newer edits finishes the land: $OUT"
  assert_contains "$OUT" "landed: $URL; nova's live checkout is synced, and its newer edits wait for the scheduled capture" \
    "the outcome says it is synced with edits still waiting"
  c=$(new_case)
  printf '%s\n' "$waiting" \
    "nova live ~/code/agents/nova: activating: post-update command already running (pid 42, since 2026-11-27T20:00:00Z); the next sync runs it for 873e7a5 if it still needs to" > "$c/sync-out"
  land "$c" "$URL"
  assert_equals 0 "$RC" "a post-update still running beside waiting edits does not make the land unfinished: $OUT"
  c=$(new_case)
  printf '%s\n' "nova live ~/code/agents/nova: STUCK: cron/skill-capture.sh --settle failed (exit 1) - needs attention" "$waiting" > "$c/sync-out"
  land "$c" "$URL"
  assert_equals 3 "$RC" "a failed settle stays unfinished beside waiting edits"
  pass "a landed PR whose live checkout holds newer edits for the scheduled capture still finishes"
}

test_unsynced_live_checkout_is_unfinished() {
  local c line
  for line in "skipped: fetch failed" "capturing: 1 uncommitted path(s) under skills/ only; started x" ""; do
    c=$(new_case)
    if [ -n "$line" ]; then echo "nova live ~/code/agents/nova: $line" > "$c/sync-out"; else : > "$c/sync-out"; fi
    land "$c" "$URL"
    assert_equals 3 "$RC" "a live checkout that did not end synced is unfinished (${line:-no line}): $OUT"
  done
  pass "only a live checkout that ends synced counts as live"
}

test_merge_that_landed_despite_a_nonzero_exit_settles() {
  local c
  c=$(new_case)
  echo 1 > "$c/merge-rc"
  land "$c" "$URL"
  assert_equals 0 "$RC" "the forge's merged state wins over the merge script's exit: $OUT"
  assert_contains "$OUT" "merged, but bin/fm-pr-merge.sh exited 1" "the odd exit is reported"
  assert_present "$c/sync.log" "the landed PR is settled"
  assert_absent "$c/home/state/$ID.meta" "the record is closed"
  pass "a merge that landed but exited non-zero still settles and closes"
}

test_queued_merge_keeps_the_record() {
  local c
  c=$(new_case)
  echo OPEN > "$c/state-after-merge"
  land "$c" "$URL"
  assert_equals 3 "$RC" "a queued merge is not landed yet"
  assert_contains "$OUT" "queued: $URL is not merged yet" "the queue is reported"
  assert_absent "$c/sync.log" "nothing is settled before the merge lands"
  assert_present "$c/home/state/$ID.meta" "the record and its poll stay"
  pass "a merge the queue accepted but has not merged keeps the record"
}

test_foreign_record_is_never_reused() {
  local c
  c=$(new_case)
  printf 'window=x:fm-%s\nkind=ship\n' "$ID" > "$c/home/state/$ID.meta"
  land "$c" "$URL"
  assert_equals 1 "$RC" "a record this command did not write is refused"
  assert_contains "$OUT" "is not this command's record" "the refusal names the record"
  assert_absent "$c/merge.log" "nothing was merged"
  pass "an unrelated task record with the same id is never reused"
}

test_merge_time_record_reads_the_head_without_a_worktree() {
  local c out
  c=$(new_case)
  echo 1 > "$c/merge-rc"
  echo OPEN > "$c/state-after-merge"
  land "$c" "$URL"
  out=$(PATH="$c/fakebin:$PATH" FM_HOME="$c/home" "$c/code/bin/fm-pr-check.sh" "$ID" "$URL" 2>&1) \
    && fail "an arming pr-check on a record with no worktree must still refuse: $out"
  assert_contains "$out" "worktree missing" "an ordinary ready report still needs its worktree"
  out=$(PATH="$c/fakebin:$PATH" FM_HOME="$c/home" FM_PR_CHECK_MERGE=1 "$c/code/bin/fm-pr-check.sh" "$ID" "$URL" 2>&1) \
    || fail "the merge-time record must accept the forge head: $out"
  grep -qxF "pr=$URL" "$c/home/state/$ID.meta" || fail "pr= is recorded"
  grep -qxF "pr_head=$HEAD_SHA" "$c/home/state/$ID.meta" || fail "the forge head is recorded without a worktree"
  pass "bin/fm-pr-check.sh reads the forge head for a merge-time record that names no worktree"
}

# A real bin/fm-fleet-sync.sh settles a real live checkout: Nova's edit to
# skills/a.md is captured and merged, while skills/b.md holds an edit origin
# does not have yet, so the fast-forward stays blocked. The settle must not
# leave a.md at its pre-edit text under that block. Like Nova's capture, the
# fixture settles a path whose text matches origin's apart from trailing
# whitespace, so the live a.md carries some.
test_settle_never_reverts_a_landed_edit_the_fast_forward_cannot_bring_back() {
  local c live work
  c=$(new_case)
  cp "$ROOT/bin/fm-fleet-sync.sh" "$c/code/bin/fm-fleet-sync.sh"
  live="$c/live" work="$c/work"
  git init -q --bare "$c/origin.git"
  git -C "$c/origin.git" symbolic-ref HEAD refs/heads/main
  git init -q "$work"
  git -C "$work" symbolic-ref HEAD refs/heads/main
  git -C "$work" remote add origin "$c/origin.git"
  mkdir -p "$work/skills"
  printf 'old\n' > "$work/skills/a.md"
  printf 'b0\n' > "$work/skills/b.md"
  git -C "$work" add skills
  git -C "$work" commit -qm skills
  git -C "$work" push -q origin main
  git clone -q "$c/origin.git" "$live"
  printf 'new  \n' > "$live/skills/a.md"
  printf 'b-pending\n' > "$live/skills/b.md"
  printf 'new\n' > "$work/skills/a.md"
  git -C "$work" commit -qam "capture merged"
  git -C "$work" push -q origin main
  cat > "$c/capture.sh" <<'SCRIPT'
#!/usr/bin/env bash
[ "${1:-}" = --settle ] || exit 0
git fetch -q origin
git diff --name-only HEAD -- skills/ | while IFS= read -r path; do
  [ "$(sed 's/[[:space:]]*$//' "$path" | git hash-object --stdin)" = "$(git rev-parse -q --verify "origin/main:$path")" ] || continue
  git checkout -q HEAD -- "$path"
  echo "settled $path"
done
SCRIPT
  chmod +x "$c/capture.sh"
  printf '%s\n' "nova $live capture=skills/:$c/capture.sh" > "$c/home/config/live-checkouts"
  set_pr "$c" MERGED false nova/skill-capture "$HEAD_SHA"

  GIT_SSH_COMMAND=false land "$c" "$URL"
  assert_equals 3 "$RC" "a checkout the fast-forward cannot reach is unfinished: $OUT"
  assert_equals new "$(cat "$live/skills/a.md")" "the landed edit stays in the live checkout: $OUT"
  assert_equals b-pending "$(cat "$live/skills/b.md")" "the pending edit is untouched"
  assert_contains "$OUT" "nova live $live: settle held: skills/b.md is still uncommitted" "the held settle names the blocking path"
  assert_not_contains "$OUT" "nova live $live: synced" "the blocked checkout did not fast-forward"

  git -C "$live" add skills/b.md
  printf 'b0\n' > "$live/skills/b.md"
  GIT_SSH_COMMAND=false land "$c" "$URL"
  assert_equals 3 "$RC" "a staged edit also blocks the fast-forward: $OUT"
  assert_equals new "$(cat "$live/skills/a.md")" "a staged edit never lets the settle revert the landed edit: $OUT"
  assert_contains "$OUT" "nova live $live: settle held: skills/b.md is still uncommitted" "the held settle names the staged path"
  git -C "$live" reset -q
  printf 'b-pending\n' > "$live/skills/b.md"

  printf 'b-pending\n' > "$work/skills/b.md"
  git -C "$work" commit -qam "second capture merged"
  git -C "$work" push -q origin main
  GIT_SSH_COMMAND=false land "$c" "$URL"
  assert_equals 0 "$RC" "once origin holds every edit the settle runs and the checkout goes live: $OUT"
  assert_equals "$(git -C "$work" rev-parse HEAD)" "$(git -C "$live" rev-parse HEAD)" "the live checkout is at origin"
  assert_equals "" "$(git -C "$live" status --porcelain)" "the live checkout is clean"
  pass "a settle the fast-forward cannot follow leaves the landed edit in place"
}

test_lands_an_open_capture_pr_end_to_end
test_unreviewed_capture_is_reviewed_and_recorded_before_merge
test_reviewed_capture_merges_without_a_new_review
test_review_that_does_not_pass_keeps_the_record_and_merges_nothing
test_settle_never_reverts_a_landed_edit_the_fast_forward_cannot_bring_back
test_merge_time_record_reads_the_head_without_a_worktree
test_capture_start_off_entry_still_lands
test_refuses_a_pr_that_is_not_a_capture_pr
test_refuses_a_stale_or_draft_pr_before_recording
test_refused_merge_keeps_the_record_and_a_rerun_lands
test_merged_pr_settles_and_closes_without_merging
test_stuck_settle_reports_after_landing
test_edits_waiting_for_the_scheduled_capture_still_land
test_unsynced_live_checkout_is_unfinished
test_merge_that_landed_despite_a_nonzero_exit_settles
test_queued_merge_keeps_the_record
test_foreign_record_is_never_reused

#!/usr/bin/env bash
# Tests for bin/fm-pr-merge.sh: the head that merges: updating a behind
# GitHub PR, --expected-head pinning, and the landed-work (revert) and
# upstream-sync checks.
# Shared fixtures live in tests/pr-merge-helpers.sh; the core merge cases
# live in tests/fm-pr-merge.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/pr-merge-helpers.sh"

# --expected-head is optional. These cases pin the caller-supplied commit on
# every forge the script merges, and they refuse when that commit is not the
# one the forge write would bind.
test_expected_head_matching_reaches_each_forge() {
  local case_dir rc merge_line old long
  old=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  long=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
  [ "${#old}" -eq 40 ] || fail "expected-head-match: fixture sha is not 40 characters"
  [ "${#long}" -eq 64 ] || fail "expected-head-match: fixture sha is not 64 characters"

  case_dir=$(make_case expected-head-gh-match)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$old"
  : > "$case_dir/gh-axi.log"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/201 \
    --expected-head "$old" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "expected-head-gh-match: a matching head should merge: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 201 example/repo --squash
  assert_grep "green at head $old" "$case_dir/stderr" \
    "expected-head-gh-match: the verified line did not name the supplied head"

  case_dir=$(make_case expected-head-gh-match-64)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$long"
  : > "$case_dir/gh-axi.log"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/202 \
    --expected-head "$long" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "expected-head-gh-match-64: a 64-character head should merge: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 202 example/repo --squash

  case_dir=$(make_gitlab_case expected-head-gl-match)
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --expected-head "$MR_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "expected-head-gl-match: a matching head should merge: $(cat "$case_dir/stderr")"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  [ "$merge_line" = "GITLAB_HOST=$MR_HOST mr merge 7 -R $MR_PROJECT_URL --sha $MR_HEAD --yes" ] \
    || fail "expected-head-gl-match: the forge was not bound to the supplied head: '$merge_line'"

  case_dir=$(make_forgejo_case expected-head-fj-match)
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --expected-head "$FJ_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "expected-head-fj-match: a matching head should merge: $(cat "$case_dir/stderr")"
  merge_line=$(tea_merge_line "$case_dir/tea.log")
  case "$merge_line" in
    *"head_commit_id=$FJ_HEAD"*) : ;;
    *) fail "expected-head-fj-match: the forge was not bound to the supplied head: '$merge_line'" ;;
  esac
  pass "fm-pr-merge sends a matching --expected-head to each forge"
}

test_expected_head_mismatch_refuses_before_merge() {
  local case_dir rc old new
  old=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  new=dddddddddddddddddddddddddddddddddddddddd

  case_dir=$(make_case expected-head-gh-before)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$new"
  : > "$case_dir/gh-axi.log"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/203 \
    --expected-head "$old" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-gh-before: a replaced head must refuse"
  assert_grep "the live head is \"$new\", not the expected head $old" "$case_dir/stderr" \
    "expected-head-gh-before: the refusal did not name both heads"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-gh-before: gh pr merge ran after the live head moved"

  case_dir=$(make_gitlab_case expected-head-gl-before \
    head="$MR_STALE_HEAD" pipeline_sha="$MR_STALE_HEAD")
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --expected-head "$MR_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-gl-before: a replaced head must refuse"
  assert_grep "the live head is \"$MR_STALE_HEAD\", not the expected head $MR_HEAD" \
    "$case_dir/stderr" "expected-head-gl-before: the refusal did not name both heads"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "expected-head-gl-before: glab mr merge ran after the live head moved"

  case_dir=$(make_forgejo_case expected-head-fj-before head="$FJ_STALE_HEAD")
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --expected-head "$FJ_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-fj-before: a replaced head must refuse"
  assert_grep "the live head is \"$FJ_STALE_HEAD\", not the expected head $FJ_HEAD" \
    "$case_dir/stderr" "expected-head-fj-before: the refusal did not name both heads"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "expected-head-fj-before: a Forgejo merge ran after the live head moved"
  pass "fm-pr-merge refuses before any merge write when the live head differs from --expected-head"
}

test_expected_head_push_after_verify_is_refused_by_the_forge() {
  local case_dir rc merge_line old new
  old=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  new=dddddddddddddddddddddddddddddddddddddddd

  case_dir=$(make_case expected-head-gh-after)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$old"
  printf '%s\n' "$new" > "$case_dir/github-head-after-view"
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/gh-axi.log"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/204 \
    --expected-head "$old" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-gh-after: the forge must refuse the stale supplied head"
  assert_logged_gh_merge "$case_dir" 204 example/repo --squash
  assert_grep 'head out of date' "$case_dir/stderr" \
    "expected-head-gh-after: the forge refusal was not surfaced"
  assert_no_grep "--match-head-commit $new" "$case_dir/gh.log" \
    "expected-head-gh-after: the merge was bound to the head that landed after verification"

  case_dir=$(make_gitlab_case expected-head-gl-after)
  printf '%s\n' "$MR_STALE_HEAD" > "$case_dir/glab-head-after-view"
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --expected-head "$MR_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-gl-after: the forge must refuse the stale supplied head"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  [ "$merge_line" = "GITLAB_HOST=$MR_HOST mr merge 7 -R $MR_PROJECT_URL --sha $MR_HEAD --yes" ] \
    || fail "expected-head-gl-after: the forge was not asked for the supplied head: '$merge_line'"
  assert_grep 'head out of date' "$case_dir/stderr" \
    "expected-head-gl-after: the forge refusal was not surfaced"

  case_dir=$(make_forgejo_case expected-head-fj-after)
  printf '%s\n' "$FJ_STALE_HEAD" > "$case_dir/tea-head-after-view"
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --expected-head "$FJ_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-fj-after: the forge must refuse the stale supplied head"
  merge_line=$(tea_merge_line "$case_dir/tea.log")
  case "$merge_line" in
    *"head_commit_id=$FJ_HEAD"*) : ;;
    *) fail "expected-head-fj-after: the forge was not asked for the supplied head: '$merge_line'" ;;
  esac
  assert_no_grep "head_commit_id=$FJ_STALE_HEAD" "$case_dir/tea.log" \
    "expected-head-fj-after: the merge was bound to the head that landed after verification"
  assert_grep 'Forgejo did not confirm' "$case_dir/stderr" \
    "expected-head-fj-after: a rejected forge match was treated as merged"
  pass "fm-pr-merge binds the forge write to the supplied head after that head moves"
}

test_expected_head_later_preflight_does_not_adopt_a_new_head() {
  local case_dir rc old new
  old=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  new=dddddddddddddddddddddddddddddddddddddddd
  case_dir=$(make_case expected-head-gh-preflight)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$old"
  printf '%s\n' UNKNOWN MERGEABLE > "$case_dir/mergeable-sequence"
  printf '%s\n' "$old" "$new" > "$case_dir/github-head-by-call"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  FM_TEST_GH_MERGEABLE_SEQUENCE="$case_dir/mergeable-sequence" \
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/205 \
    --expected-head "$old" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-gh-preflight: a head that moves between preflight reads must refuse"
  assert_grep "the live head is \"$new\", not the expected head $old" "$case_dir/stderr" \
    "expected-head-gh-preflight: the later read was not compared with the supplied head"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-gh-preflight: a later preflight adopted the new head and merged it"
  [ "$(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")" -eq 2 ] \
    || fail "expected-head-gh-preflight: expected exactly 2 live reads, got $(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")"
  pass "fm-pr-merge does not replace --expected-head when a later preflight reads a new head"
}

test_expected_head_bad_inputs_refuse_before_effects() {
  local case_dir rc name code needle full other
  full=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  other=dddddddddddddddddddddddddddddddddddddddd
  for name in malformed short7 short12 upper missing equals equals-full twice \
    conflict-sha conflict-match; do
    case_dir=$(make_case "expected-head-bad-$name")
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" "$full"
    : > "$case_dir/gh-axi.log"
    case "$name" in
      malformed)
        code=2
        needle='full lowercase commit sha'
        set -- --expected-head 'zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz'
        ;;
      short7)
        code=2
        needle='full lowercase commit sha'
        set -- --expected-head abc1234
        ;;
      short12)
        code=2
        needle='full lowercase commit sha'
        set -- --expected-head abcdef123456
        ;;
      upper)
        code=2
        needle='full lowercase commit sha'
        set -- --expected-head BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
        ;;
      missing)
        code=2
        needle='requires a full commit sha'
        set -- --expected-head
        ;;
      equals)
        code=2
        needle='separate full commit sha argument'
        set -- --expected-head=
        ;;
      equals-full)
        code=2
        needle='separate full commit sha argument'
        set -- "--expected-head=$full"
        ;;
      twice)
        code=2
        needle='may be specified only once'
        set -- --expected-head "$full" --expected-head "$other"
        ;;
      conflict-sha)
        code=1
        needle='must not override the head commit'
        set -- --expected-head "$full" -- --sha "$other"
        ;;
      conflict-match)
        code=1
        needle='must not override the head commit'
        set -- --expected-head "$full" -- --match-head-commit "$other"
        ;;
    esac
    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/210 "$@" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code "$code" "$rc" "expected-head-bad-$name"
    assert_grep "$needle" "$case_dir/stderr" \
      "expected-head-bad-$name: refusal did not name the bad input"
    assert_no_grep 'pr=' "$case_dir/state/task-x1.meta" \
      "expected-head-bad-$name: state was recorded before the bad input was refused"
    assert_absent "$case_dir/state/task-x1.check.sh" \
      "expected-head-bad-$name: a bad input armed a merge poll"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "expected-head-bad-$name: gh pr merge ran for a bad input"
  done
  pass "fm-pr-merge refuses a malformed, abbreviated, missing, or conflicting --expected-head before any effect"
}

test_expected_head_keeps_existing_refusals() {
  local case_dir rc head
  head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

  case_dir=$(make_case expected-head-draft)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  jq -c '.isDraft = true' "$case_dir/github-view.json" > "$case_dir/github-view.tmp"
  mv "$case_dir/github-view.tmp" "$case_dir/github-view.json"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/211 \
    --expected-head "$head" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-draft: a draft must still refuse"
  assert_grep 'the pull request is a draft' "$case_dir/stderr" \
    "expected-head-draft: the draft refusal was skipped"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-draft: gh pr merge ran on a draft"

  case_dir=$(make_case expected-head-red)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/212 \
    --expected-head "$head" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-red: a red check must still refuse"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" \
    "expected-head-red: the red check was skipped"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-red: gh pr merge ran on a red check"

  case_dir=$(make_case expected-head-required)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_required "$case_dir" classic:ci classic:validate
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/213 \
    --expected-head "$head" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-required: a missing required check must still refuse"
  assert_grep "required check 'validate' has not reported at head $head" "$case_dir/stderr" \
    "expected-head-required: the missing required check was skipped"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-required: gh pr merge ran with a required check unreported"

  case_dir=$(make_case expected-head-hold)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  # Queued is enough. The hold check reads the captain-hold mark, and
  # fm-tasks-axi.sh refuses add --start without a dispatch record.
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-tasks-axi.sh" add task-x1 "Held merge" --kind ship --repo example \
    > "$case_dir/hold-add.out" 2> "$case_dir/hold-add.err" \
    || fail "expected-head-hold: could not add the task: $(cat "$case_dir/hold-add.err")"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-captain-hold.sh" hold task-x1 --reason "captain merge approval pending" \
    > "$case_dir/hold.out" 2> "$case_dir/hold.err" \
    || fail "expected-head-hold: could not hold the task: $(cat "$case_dir/hold.err")"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/214 \
    --expected-head "$head" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-hold: a captain hold must still refuse"
  assert_grep 'still held for the captain' "$case_dir/stderr" \
    "expected-head-hold: the hold refusal was skipped"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-hold: gh pr merge ran while the task was held"

  case_dir=$(make_gitlab_case expected-head-review discussions=false)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --expected-head "$MR_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-review: unresolved review discussion must still refuse"
  assert_grep 'blocking_discussions_resolved is "false", not true' "$case_dir/stderr" \
    "expected-head-review: the discussion refusal was skipped"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "expected-head-review: glab mr merge ran with review discussion open"

  case_dir=$(make_forgejo_case expected-head-fj-draft draft=true)
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --expected-head "$FJ_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-fj-draft: a Forgejo draft must still refuse"
  assert_grep 'the pull request is a draft' "$case_dir/stderr" \
    "expected-head-fj-draft: the draft refusal was skipped"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "expected-head-fj-draft: a Forgejo merge ran on a draft"

  case_dir=$(make_forgejo_case expected-head-fj-status)
  write_forgejo_status_json "$case_dir/tea-status.json" state=failure
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --expected-head "$FJ_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-fj-status: a failed combined status must still refuse"
  assert_grep 'the combined commit status is "failure", not success' "$case_dir/stderr" \
    "expected-head-fj-status: the status refusal was skipped"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "expected-head-fj-status: a Forgejo merge ran on a failed status"

  case_dir=$(make_case expected-head-away)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/215 \
    --expected-head "$head" --allow-red lint \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "expected-head-away: an attended-only waiver while away must still refuse"
  assert_grep '--allow-red is attended-only' "$case_dir/stderr" \
    "expected-head-away: the authority refusal was skipped"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-away: gh pr merge ran against the away authority"

  case_dir=$(make_case expected-head-identity)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf '\npr=https://github.com/example/repo/pull/99\n' >> "$case_dir/state/task-x1.meta"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/216 \
    --expected-head "$head" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "expected-head-identity: a different recorded PR must still refuse"
  assert_grep 'is bound to https://github.com/example/repo/pull/99' "$case_dir/stderr" \
    "expected-head-identity: the task identity refusal was skipped"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "expected-head-identity: gh pr merge ran for a task bound to another PR"
  pass "fm-pr-merge keeps draft, hold, review, check, authority, and identity refusals when --expected-head matches"
}

# A pull request GitHub reads as BEHIND its base, with no conflict and every
# check green. Its update moves it to updated_head, whose rollup the case
# writes with the given entries (default: the same green ci check).
# Args: case_dir head updated_head [<rollup-entry-json>...]
add_behind_case() {
  local case_dir=$1 head=$2 updated=$3 rollup='' entry
  shift 3
  add_gh_mocks "$case_dir" "$head"
  sed -i.bak 's/"mergeStateStatus":"CLEAN"/"mergeStateStatus":"BEHIND"/' "$case_dir/github-view.json"
  [ "$#" -gt 0 ] || set -- "$(check_run ci COMPLETED SUCCESS)"
  for entry in "$@"; do
    rollup="${rollup:+$rollup,}$entry"
  done
  cat > "$case_dir/github-view-after-update.json" <<JSON
{"state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefOid":"$updated","baseRefName":"main","statusCheckRollup":[$rollup]}
JSON
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"
}

run_behind_case() {
  local case_dir=$1
  shift
  set +e
  FM_PR_GITHUB_UPDATE_POLL=1 run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/95 "$@" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  RC=$?
  set -e
}

test_behind_pr_is_updated_from_base_then_merged_at_the_new_head() {
  local case_dir head=be41dbe41dbe41dbe41dbe41dbe41dbe41dbe41d updated=a11a11a11a11a11a11a11a11a11a11a11a11a11a
  case_dir=$(make_case behind-updated-merges)
  mkdir -p "$case_dir/wt"
  add_behind_case "$case_dir" "$head" "$updated"
  run_behind_case "$case_dir"
  expect_code 0 "$RC" "behind-updated-merges: a green two-way PR behind its base must update and merge: $(cat "$case_dir/stderr")"
  assert_grep "api -X PUT repos/example/repo/pulls/95/update-branch -f expected_head_sha=$head" "$case_dir/gh.log" \
    "behind-updated-merges: the update was not GitHub's merge-style update bound to the verified head"
  [ "$(grep -c 'update-branch' "$case_dir/gh.log")" -eq 1 ] \
    || fail "behind-updated-merges: the branch was updated more than once"
  assert_logged_gh_merge "$case_dir" 95 example/repo --squash
  assert_no_grep "match-head-commit $head" "$case_dir/gh.log" \
    "behind-updated-merges: the merge was bound to the head before the update"
  assert_grep "with every unwaived required check reported and every unwaived check green at head $updated" "$case_dir/stderr" \
    "behind-updated-merges: the gates did not run again at the updated head"
  assert_grep "verified: https://github.com/example/repo/pull/95 is merged" "$case_dir/stdout" \
    "behind-updated-merges: the landed merge was not verified"

  case_dir=$(make_case clean-not-updated)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  : > "$case_dir/gh.log"
  run_behind_case "$case_dir"
  expect_code 0 "$RC" "clean-not-updated: a CLEAN PR must merge"
  assert_no_grep 'update-branch' "$case_dir/gh.log" "clean-not-updated: a PR that is not behind was updated"
  # A check that reported at the old head but does not run again on the
  # update's merge commit, such as a label-triggered one, is not waited for.
  case_dir=$(make_case behind-old-only-check)
  mkdir -p "$case_dir/wt"
  add_behind_case "$case_dir" "$head" "$updated"
  sed -i.bak 's/"statusCheckRollup":\[/"statusCheckRollup":[{"__typename":"StatusContext","context":"label-check","state":"SUCCESS"},/' \
    "$case_dir/github-view.json"
  FM_PR_GITHUB_UPDATE_TIMEOUT=0 run_behind_case "$case_dir"
  expect_code 0 "$RC" "behind-old-only-check: a check that does not re-run must not hold the merge: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 95 example/repo --squash

  # The task's control lock is released for the wait, so the watcher and
  # other task controls are not blocked behind it. The wait really sleeps and
  # its timeout leaves room for the first poll's review publish on a slow
  # runner, so it always reaches a sleep before it times out.
  case_dir=$(make_case behind-lock-released)
  mkdir -p "$case_dir/wt"
  add_behind_case "$case_dir" "$head" "$updated" "$(check_run ci IN_PROGRESS -)"
  cat > "$case_dir/fakebin/sleep" <<SH
#!/usr/bin/env bash
{ [ -e "$case_dir/state/.control-task-x1.lock" ] || [ -L "$case_dir/state/.control-task-x1.lock" ]; } && echo held >> "$case_dir/lock-at-wait" || echo free >> "$case_dir/lock-at-wait"
exec $(type -P sleep) "\$@"
SH
  chmod +x "$case_dir/fakebin/sleep"
  FM_PR_GITHUB_UPDATE_TIMEOUT=5 run_behind_case "$case_dir"
  expect_code 1 "$RC" "behind-lock-released: a check still running must time out"
  assert_no_grep held "$case_dir/lock-at-wait" "behind-lock-released: the task's control lock was held through the wait"
  assert_grep free "$case_dir/lock-at-wait" "behind-lock-released: the wait did not run"
  pass "fm-pr-merge updates a green two-way PR that is only behind its base, re-checks it at the new head, and merges it there"
}

test_behind_pr_whose_update_fails_is_left_untouched() {
  local case_dir head=be42dbe42dbe42dbe42dbe42dbe42dbe42dbe42d
  case_dir=$(make_case behind-conflict)
  mkdir -p "$case_dir/wt"
  add_behind_case "$case_dir" "$head" a12a12a12a12a12a12a12a12a12a12a12a12a12a
  printf '%s\n' 'gh: merge conflict between base and head (HTTP 422)' > "$case_dir/github-update-branch-fail"
  run_behind_case "$case_dir"
  expect_code 1 "$RC" "behind-conflict: a failed update must refuse"
  assert_grep 'error: > gh: merge conflict between base and head' "$case_dir/stderr" \
    "behind-conflict: the forge's own words were not quoted"
  assert_grep "conflicts with main: steer task task-x1's worker to merge main into its branch" "$case_dir/stderr" \
    "behind-conflict: the refusal did not name the conflict and the worker"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "behind-conflict: a merge ran after the update failed"
  pass "fm-pr-merge refuses, merging nothing, when GitHub cannot update a behind PR from its base"
}

test_behind_pr_whose_checks_do_not_finish_is_not_merged() {
  local case_dir head=be43dbe43dbe43dbe43dbe43dbe43dbe43dbe43d updated=a13a13a13a13a13a13a13a13a13a13a13a13a13a
  case_dir=$(make_case behind-checks-pending)
  mkdir -p "$case_dir/wt"
  write_github_required "$case_dir" classic:gate
  add_behind_case "$case_dir" "$head" "$updated" "$(check_run ci IN_PROGRESS -)"
  sed -i.bak 's/"statusCheckRollup":\[/"statusCheckRollup":[{"__typename":"StatusContext","context":"gate","state":"SUCCESS"},/' \
    "$case_dir/github-view.json"
  FM_PR_GITHUB_UPDATE_TIMEOUT=0 run_behind_case "$case_dir"
  expect_code 1 "$RC" "behind-checks-pending: checks that never finish at the new head must refuse"
  assert_grep "did not finish within 0s (still waiting on: ci, gate)" "$case_dir/stderr" \
    "behind-checks-pending: the timeout did not name the pending and unreported checks"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "behind-checks-pending: a merge ran before the checks finished"
  pass "fm-pr-merge reports a behind PR as not merged when its checks at the updated head do not finish in time"
}

test_behind_pr_whose_update_changes_the_reviewed_diff_needs_a_fresh_review() {
  local case_dir head=be44dbe44dbe44dbe44dbe44dbe44dbe44dbe44d updated=a14a14a14a14a14a14a14a14a14a14a14a14a14a id
  case_dir=$(make_case behind-review-stale)
  mkdir -p "$case_dir/wt"
  add_behind_case "$case_dir" "$head" "$updated"
  write_github_pr_files "$case_dir" bin/tool.sh
  id=$(github_pr_diff_id "$case_dir")
  {
    printf '['
    github_pr_comment OWNER "<!-- fm-code-review v1 diff=$id head=$head -->"
    printf ']\n'
  } > "$case_dir/github-pr-comments.json"
  sed 's/^+echo new$/+echo newer/' "$case_dir/github-pr-diff" > "$case_dir/github-pr-diff-after-update"
  run_behind_case "$case_dir"
  expect_code 1 "$RC" "behind-review-stale: a diff the update changed must not carry the old review"
  assert_grep "reviewed: diff $id" "$case_dir/stderr" "behind-review-stale: the review did not pass before the update"
  assert_grep "earlier review record does not cover head $updated; it needs a fresh review" "$case_dir/stderr" \
    "behind-review-stale: the refusal did not say the update needs a fresh review"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "behind-review-stale: a merge ran without a review of the updated diff"

  # Where the base requires the review status, the run stops at the new head
  # with the review commands rather than waiting on a status only they make green.
  case_dir=$(make_case behind-review-required)
  mkdir -p "$case_dir/wt"
  add_behind_case "$case_dir" "$head" "$updated"
  write_github_required "$case_dir" classic:ci classic:review
  write_github_pr_files "$case_dir" bin/tool.sh
  id=$(github_pr_diff_id "$case_dir")
  {
    printf '['
    github_pr_comment OWNER "<!-- fm-code-review v1 diff=$id head=$head -->"
    printf ']\n'
  } > "$case_dir/github-pr-comments.json"
  sed 's/^+echo new$/+echo newer/' "$case_dir/github-pr-diff" > "$case_dir/github-pr-diff-after-update"
  run_behind_case "$case_dir"
  expect_code 1 "$RC" "behind-review-required: a diff the update changed must not merge"
  assert_grep "required review status cannot pass at the new head without a fresh review: unreviewed: diff" "$case_dir/stderr" \
    "behind-review-required: the run did not stop on the unreviewed new head: $(cat "$case_dir/stderr")"
  assert_grep "fm-code-review.sh review https://github.com/example/repo/pull/95 --model" "$case_dir/stderr" \
    "behind-review-required: the refusal did not name the review command"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "behind-review-required: a merge ran without a review of the updated diff"

  case_dir=$(make_case behind-review-carried)
  mkdir -p "$case_dir/wt"
  add_behind_case "$case_dir" "$head" "$updated"
  write_github_pr_files "$case_dir" bin/tool.sh
  id=$(github_pr_diff_id "$case_dir")
  {
    printf '['
    github_pr_comment OWNER "<!-- fm-code-review v1 diff=$id head=$head -->"
    printf ']\n'
  } > "$case_dir/github-pr-comments.json"
  run_behind_case "$case_dir"
  expect_code 0 "$RC" "behind-review-carried: an update that leaves the diff alone keeps its review: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 95 example/repo --squash

  # Where the base requires the review status, a publish GitHub refuses at the
  # new head is tried again on the next poll rather than waited out.
  case_dir=$(make_case behind-review-publish-retry)
  mkdir -p "$case_dir/wt"
  add_behind_case "$case_dir" "$head" "$updated"
  write_github_required "$case_dir" classic:ci classic:review
  write_github_pr_files "$case_dir" bin/tool.sh
  id=$(github_pr_diff_id "$case_dir")
  {
    printf '['
    github_pr_comment OWNER "<!-- fm-code-review v1 diff=$id head=$head -->"
    printf ']\n'
  } > "$case_dir/github-pr-comments.json"
  printf '%s\n' "$updated" > "$case_dir/github-statuses-fail-once"
  FM_PR_GITHUB_UPDATE_TIMEOUT=20 run_behind_case "$case_dir"
  expect_code 0 "$RC" "behind-review-publish-retry: a refused publish must be retried: $(cat "$case_dir/stderr")"
  [ ! -e "$case_dir/github-statuses-fail-once" ] || fail "behind-review-publish-retry: the refused post never happened"
  assert_grep "repos/example/repo/statuses/$updated state=success context=review" "$case_dir/github-statuses.log" \
    "behind-review-publish-retry: the review status was not posted at the new head"
  assert_logged_gh_merge "$case_dir" 95 example/repo --squash
  pass "fm-pr-merge keeps a behind PR's review only while the update leaves its reviewed diff unchanged"
}

test_behind_pr_still_behind_after_its_update_is_refused() {
  local case_dir head=be45dbe45dbe45dbe45dbe45dbe45dbe45dbe45d updated=a15a15a15a15a15a15a15a15a15a15a15a15a15a
  case_dir=$(make_case behind-again)
  mkdir -p "$case_dir/wt"
  add_behind_case "$case_dir" "$head" "$updated"
  sed -i.bak 's/"mergeStateStatus":"CLEAN"/"mergeStateStatus":"BEHIND"/' "$case_dir/github-view-after-update.json"
  run_behind_case "$case_dir"
  expect_code 1 "$RC" "behind-again: a head still behind after one update must refuse"
  assert_grep 'is behind main again after this run updated it once' "$case_dir/stderr" \
    "behind-again: the refusal did not say the base moved again"
  [ "$(grep -c 'update-branch' "$case_dir/gh.log")" -eq 1 ] \
    || fail "behind-again: the branch was updated more than once"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "behind-again: a merge ran on a head still behind"
  pass "fm-pr-merge updates a behind PR once per run and refuses when the base moved again"
}

test_behind_pr_is_not_updated_for_a_one_way_approval_or_auto() {
  local case_dir head=be46dbe46dbe46dbe46dbe46dbe46dbe46dbe46d updated=a16a16a16a16a16a16a16a16a16a16a16a16a16a
  case_dir=$(make_case behind-one-way-approved)
  mkdir -p "$case_dir/wt"
  add_behind_case "$case_dir" "$head" "$updated"
  file_task_x1 "$case_dir"
  set_pr_body "$case_dir/github-view.json" body "$(one_way_body)"
  printf 'one_way_hold=https://github.com/example/repo/pull/95 %s\n' "$head" >> "$case_dir/state/task-x1.meta"
  run_behind_case "$case_dir" --one-way-approved
  assert_grep "merging on the captain's explicit word" "$case_dir/stderr" \
    "behind-one-way-approved: the approved one-way door did not reach its merge"
  assert_no_grep 'update-branch' "$case_dir/gh.log" \
    "behind-one-way-approved: an approved one-way door's head was moved"

  case_dir=$(make_case behind-auto)
  mkdir -p "$case_dir/wt"
  add_behind_case "$case_dir" "$head" "$updated"
  run_behind_case "$case_dir" --attended-override -- --auto
  assert_grep "match-head-commit $head --squash --auto" "$case_dir/gh.log" \
    "behind-auto: the caller's --auto merge was not attempted at the verified head"
  assert_no_grep 'update-branch' "$case_dir/gh.log" "behind-auto: a caller-requested --auto was updated"
  pass "fm-pr-merge never updates a behind PR merging on --one-way-approved or a caller's --auto"
}

test_github_behind_update_refuses_concurrent_head_change() {
  local case_dir rc scenario old_head raced_head updated_head actual_head
  old_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  raced_head=cccccccccccccccccccccccccccccccccccccccc
  updated_head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  for scenario in no-pin expected-pin; do
    case_dir=$(make_case "github-behind-concurrent-$scenario")
    add_gh_mocks "$case_dir" "$old_head"
    jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
    mv "$case_dir/view.tmp" "$case_dir/github-view.json"
    jq --arg head "$updated_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head' \
      "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
    printf '%s\n' "$raced_head" > "$case_dir/github-head-after-view"
    printf '%s\n' "$updated_head" > "$case_dir/github-head-after-update"
    set -- --update-branch
    [ "$scenario" != expected-pin ] || set -- "$@" --expected-head "$old_head"
    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6189 "$@" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    actual_head=$(cat "$case_dir/github-server-head")
    [ "$actual_head" = "$raced_head" ] \
      || fail "github-behind-concurrent-$scenario: unchecked replacement head was changed to $actual_head; expected $raced_head"
    expect_code 1 "$rc" "github-behind-concurrent-$scenario: a concurrent push must refuse"
    assert_grep 'HTTP 422' "$case_dir/stderr" \
      "github-behind-concurrent-$scenario: refusal must surface the head-mismatch response"
    assert_absent "$case_dir/github-update-done" \
      "github-behind-concurrent-$scenario: the rejected update changed the source branch"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "github-behind-concurrent-$scenario: merged after the head mismatch"
    [ "$(grep -c '/pulls/6189/update-branch' "$case_dir/gh.log")" -eq 1 ] \
      || fail "github-behind-concurrent-$scenario: must make one bound request without retrying the replacement head"
    assert_grep "api --method PUT repos/example/repo/pulls/6189/update-branch -f expected_head_sha=$old_head" \
      "$case_dir/gh.log" "github-behind-concurrent-$scenario: update did not name the preflight head"
  done
  pass "fm-pr-merge refuses a concurrent source-head change before updating, with or without --expected-head"
}

test_github_updated_head_other_refusals_stop_waiting() {
  local case_dir rc blocker waiting visibility visible_head reason reads advice violations=''
  local old_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  local new_head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  for visibility in updated delayed; do
    visible_head=$new_head
    [ "$visibility" != delayed ] || visible_head=$old_head
    for blocker in draft closed conflict required-source; do
      for waiting in pending missing; do
        case_dir=$(make_case "github-behind-blocker-$visibility-$blocker-$waiting")
        add_gh_mocks "$case_dir" "$old_head"
        write_github_required "$case_dir" ruleset:ci
        jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
        mv "$case_dir/view.tmp" "$case_dir/github-view.json"
        jq --arg head "$visible_head" --arg waiting "$waiting" --arg blocker "$blocker" '
          .mergeStateStatus = "CLEAN" | .headRefOid = $head |
          .statusCheckRollup = (if $waiting == "pending" then
            [{"__typename":"CheckRun","name":"ci","status":"IN_PROGRESS","conclusion":null}]
          else [] end) |
          if $blocker == "draft" then .isDraft = true
          elif $blocker == "closed" then .state = "CLOSED"
          elif $blocker == "conflict" then .mergeable = "CONFLICTING" | .mergeStateStatus = "DIRTY"
          else . end' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
        printf '%s\n' "$visible_head" > "$case_dir/github-head-after-update"
        case "$blocker" in
          draft) reason='the pull request is a draft' ;;
          closed) reason='state is "CLOSED", not open' ;;
          conflict) reason='mergeStateStatus is DIRTY' ;;
          required-source)
            reason='the branch protection summary for base branch main could not be read'
            printf '%s\n' 'HTTP 502: required-check source unavailable' > "$case_dir/github-branch-fail-after-update"
            ;;
        esac
        set +e
        FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=1 \
          run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6190 --update-branch \
          > "$case_dir/stdout" 2> "$case_dir/stderr"
        rc=$?
        set -e
        expect_code 1 "$rc" "$visibility-$blocker-$waiting: the updated head must refuse"
        assert_grep "$reason" "$case_dir/stderr" "$visibility-$blocker-$waiting: missing the actual refusal reason"
        assert_no_grep 'pr merge' "$case_dir/gh.log" "$visibility-$blocker-$waiting: merged despite a blocker"
        assert_absent "$case_dir/state/.control-task-x1.lock" "$visibility-$blocker-$waiting: task control lock remained held"
        assert_absent "$case_dir/state/.afk-contract.lock" "$visibility-$blocker-$waiting: away-authority lock remained held"
        [ "$(grep -c '/pulls/6190/update-branch' "$case_dir/gh.log")" -eq 1 ] \
          || fail "$visibility-$blocker-$waiting: the update request was repeated"
        reads=$(grep -c 'statusCheckRollup' "$case_dir/gh.log")
        advice=false
        if grep -q 'checks are not ready\|once its checks pass' "$case_dir/stderr"; then advice=true; fi
        printf 'observation: visibility=%s blocker=%s waiting=%s preflight_reads=%s retry_advice=%s\n' \
          "$visibility" "$blocker" "$waiting" "$reads" "$advice"
        # Collect every masking combination before reporting a regression failure.
        [ "$reads" -eq 2 ] || violations="$violations $visibility-$blocker-$waiting retried after the blocker;"
        [ "$advice" = false ] || violations="$violations $visibility-$blocker-$waiting suggested waiting for checks;"
      done
    done
  done
  [ -z "$violations" ] || fail "$violations"
  pass "fm-pr-merge immediately refuses draft, closed, conflicting, or unreadable updated heads despite pending or missing checks"
}

test_github_behind_update_requires_opt_in_and_passing_guards() {
  local case_dir rc scenario head
  head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  for scenario in no-consent red draft unreadable-authority away-queue; do
    case_dir=$(make_case "github-behind-guard-$scenario")
    add_gh_mocks "$case_dir" "$head"
    jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
    mv "$case_dir/view.tmp" "$case_dir/github-view.json"
    case "$scenario" in
      red)
        jq '.statusCheckRollup[0].conclusion = "FAILURE"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
        mv "$case_dir/view.tmp" "$case_dir/github-view.json"
        ;;
      draft)
        jq '.isDraft = true' "$case_dir/github-view.json" > "$case_dir/view.tmp"
        mv "$case_dir/view.tmp" "$case_dir/github-view.json"
        ;;
      unreadable-authority) chmod 000 "$case_dir/home/data/backlog.md" ;;
      away-queue)
        printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
        write_away_record "$case_dir" --words 'merge task-x1 when green'
        ;;
    esac
    set +e
    if [ "$scenario" = no-consent ]; then
      # A two-way PR with no flags takes this fork's automatic update
      # (test_behind_pr_*), so the consent refusal is reached by a run that
      # pins its reviewed head, which the automatic update never moves.
      run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6184 --expected-head "$head" \
        > "$case_dir/stdout" 2> "$case_dir/stderr"
    else
      run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6184 --update-branch \
        > "$case_dir/stdout" 2> "$case_dir/stderr"
    fi
    rc=$?
    set -e
    chmod 644 "$case_dir/home/data/backlog.md"
    [ "$rc" -ne 0 ] || fail "github-behind-guard-$scenario: the merge must refuse"
    assert_no_grep '/update-branch' "$case_dir/gh.log" \
      "github-behind-guard-$scenario: a refused merge changed the source branch"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "github-behind-guard-$scenario: a refused merge reached the forge"
    [ "$(cat "$case_dir/github-head")" = "$head" ] \
      || fail "github-behind-guard-$scenario: the source head changed"
    if [ "$scenario" = no-consent ]; then
      assert_grep 'requires explicit --update-branch consent' "$case_dir/stderr" \
        "github-behind-guard-no-consent: refusal did not explain the opt-in"
    fi
  done
  pass "fm-pr-merge updates behind branches only with explicit opt-in after all guards pass"
}

test_github_behind_update_keeps_expected_head_pin() {
  local case_dir rc scenario expected old_head new_head
  old_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  new_head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  for scenario in initial-mismatch updated-mismatch; do
    case_dir=$(make_case "github-behind-expected-$scenario")
    add_gh_mocks "$case_dir" "$old_head"
    jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
    mv "$case_dir/view.tmp" "$case_dir/github-view.json"
    jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head' \
      "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
    printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
    expected=$old_head
    [ "$scenario" != initial-mismatch ] || expected=cccccccccccccccccccccccccccccccccccccccc
    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6188 \
      --update-branch --expected-head "$expected" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "github-behind-expected-$scenario: a mismatched head must refuse"
    assert_grep "not the expected head $expected" "$case_dir/stderr" \
      "github-behind-expected-$scenario: refusal must retain the caller's head pin"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "github-behind-expected-$scenario: merged a head the caller did not pin"
    if [ "$scenario" = initial-mismatch ]; then
      assert_no_grep '/update-branch' "$case_dir/gh.log" \
        "github-behind-expected-$scenario: updated before the caller's head matched"
      [ "$(cat "$case_dir/github-head")" = "$old_head" ] \
        || fail "github-behind-expected-$scenario: changed the unapproved source head"
    else
      assert_grep "api --method PUT repos/example/repo/pulls/6188/update-branch -f expected_head_sha=$old_head" "$case_dir/gh.log" \
        "github-behind-expected-$scenario: explicit consent should permit the update"
      [ "$(cat "$case_dir/github-head")" = "$new_head" ] \
        || fail "github-behind-expected-$scenario: the consented update did not advance"
    fi
  done
  pass "fm-pr-merge retains --expected-head before and after a consented behind-branch update"
}

# A consented update whose new diff no record covers, on a base that requires
# the review status, stops at once, yet still records the new head and keeps
# the verify's own refusal, here the caller's pin, beside the review commands.
test_github_behind_update_to_an_unreviewed_head_records_it_and_keeps_the_pin() {
  local case_dir id old_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa new_head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  case_dir=$(make_case github-behind-update-unreviewed)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci classic:review
  write_github_pr_files "$case_dir" bin/tool.sh
  id=$(github_pr_diff_id "$case_dir")
  { printf '['; github_pr_comment OWNER "<!-- fm-code-review v1 diff=$id head=$old_head -->"; printf ']\n'; } \
    > "$case_dir/github-pr-comments.json"
  sed 's/^+echo new$/+echo newer/' "$case_dir/github-pr-diff" > "$case_dir/github-pr-diff-after-update"
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
  mv "$case_dir/view.tmp" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6187 \
    --update-branch --expected-head "$old_head" > "$case_dir/stdout" 2> "$case_dir/stderr"
  RC=$?
  set -e
  expect_code 1 "$RC" "behind-update-unreviewed: an unreviewed updated head must not merge"
  assert_grep "required review status cannot pass at the new head without a fresh review" "$case_dir/stderr" \
    "behind-update-unreviewed: the run did not stop on the unreviewed head: $(cat "$case_dir/stderr")"
  assert_grep "not the expected head $old_head" "$case_dir/stderr" "behind-update-unreviewed: the pin's refusal was dropped"
  assert_grep "pr_head=$new_head" "$case_dir/state/task-x1.meta" "behind-update-unreviewed: the new head was not recorded"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "behind-update-unreviewed: gh pr merge ran"
  pass "fm-pr-merge records an updated head it stops on for a fresh review and keeps the verify's refusal"
}

test_github_updated_head_failure_refuses_without_waiting_for_pending() {
  local case_dir rc kind old_head new_head
  old_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  new_head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  for kind in check-run status-context; do
    case_dir=$(make_case "github-behind-failed-and-pending-$kind")
    add_gh_mocks "$case_dir" "$old_head"
    jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
    mv "$case_dir/view.tmp" "$case_dir/github-view.json"
    jq --arg head "$new_head" --arg kind "$kind" '
      .mergeStateStatus = "CLEAN" | .headRefOid = $head |
      .statusCheckRollup = (if $kind == "check-run" then
        [{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"},
         {"__typename":"CheckRun","name":"slow","status":"IN_PROGRESS","conclusion":null}]
      else
        [{"__typename":"StatusContext","context":"ci","state":"FAILURE"},
         {"__typename":"StatusContext","context":"slow","state":"PENDING"}]
      end)' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
    printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
    set +e
    FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=1 \
      run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6185 --update-branch \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "github-behind-failed-and-pending-$kind: a failed check must refuse"
    assert_grep "check 'ci' is not green" "$case_dir/stderr" \
      "github-behind-failed-and-pending-$kind: refusal did not name the failure"
    assert_no_grep 'checks are not ready' "$case_dir/stderr" \
      "github-behind-failed-and-pending-$kind: refusal obscured failure with a timeout"
    [ "$(grep -c 'statusCheckRollup' "$case_dir/gh.log")" -eq 2 ] \
      || fail "github-behind-failed-and-pending-$kind: retried after a known failure"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "github-behind-failed-and-pending-$kind: merged the failed head"
  done
  pass "fm-pr-merge refuses failed updated checks immediately while other checks are pending"
}

test_github_behind_updates_and_rechecks_before_merge() {
  local case_dir rc old_head new_head
  # The fork's run_pr_merge defaults the retry delay to 0, which would leave the
  # consented update's polling budget (five delays) empty; these cases await a
  # pending check or a transient UNKNOWN, so they need upstream's real poll.
  local -x FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=1
  old_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  new_head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  case_dir=$(make_case github-behind-green)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"

  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6178 --update-branch -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-behind-green: green updated head should merge: $(cat "$case_dir/stderr")"
  assert_grep "api --method PUT repos/example/repo/pulls/6178/update-branch -f expected_head_sha=$old_head" "$case_dir/gh.log" \
    "github-behind-green: the branch was not updated"
  assert_logged_gh_merge "$case_dir" 6178 example/repo --merge
  grep -qxF "pr_head=$new_head" "$case_dir/meta-at-merge" \
    || fail "github-behind-green: the updated head was not recorded before the merge"

  case_dir=$(make_case github-behind-delayed-head)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/view.tmp"
  mv "$case_dir/view.tmp" "$case_dir/github-view.json"
  cp "$case_dir/github-view.json" "$case_dir/github-view-after-update.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update-final.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=1 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6178 --update-branch -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-behind-delayed-head: the old visible head should be awaited: $(cat "$case_dir/stderr")"
  [ "$(grep -c 'statusCheckRollup' "$case_dir/gh.log")" -eq 3 ] \
    || fail "github-behind-delayed-head: did not wait for the new head"
  assert_grep "--match-head-commit $new_head" "$case_dir/gh.log" \
    "github-behind-delayed-head: did not merge the verified new head"
  grep -qxF "pr_head=$new_head" "$case_dir/meta-at-merge" \
    || fail "github-behind-delayed-head: the updated head was not recorded before merging"

  case_dir=$(make_case github-behind-pending-after-update)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head | .statusCheckRollup[0].status = "IN_PROGRESS" | .statusCheckRollup[0].conclusion = null' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  jq '.statusCheckRollup[0].status = "COMPLETED" | .statusCheckRollup[0].conclusion = "SUCCESS"' \
    "$case_dir/github-view-after-update.json" > "$case_dir/github-view-after-update-final.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6180 --update-branch -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-behind-pending-after-update: pending new check should be awaited: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 6180 example/repo --merge

  case_dir=$(make_case github-behind-red-after-update)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head | .statusCheckRollup[0].conclusion = "FAILURE"' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6179 --update-branch -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-behind-red-after-update: failed new check must refuse"
  assert_grep "api --method PUT repos/example/repo/pulls/6179/update-branch -f expected_head_sha=$old_head" "$case_dir/gh.log" \
    "github-behind-red-after-update: the branch was not updated"
  assert_grep "check 'ci' is not green" "$case_dir/stderr" \
    "github-behind-red-after-update: the failed new check was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-behind-red-after-update: the failed updated head was merged"
  grep -qxF "pr_head=$new_head" "$case_dir/state/task-x1.meta" \
    || fail "github-behind-red-after-update: the updated head was not recorded"
  case_dir=$(make_case github-behind-default-squash)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6181 --update-branch \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-behind-default-squash: default method should update and merge: $(cat "$case_dir/stderr")"
  assert_grep "api --method PUT repos/example/repo/pulls/6181/update-branch -f expected_head_sha=$old_head" "$case_dir/gh.log" \
    "github-behind-default-squash: the branch was not updated"
  assert_logged_gh_merge "$case_dir" 6181 example/repo --squash

  case_dir=$(make_case github-behind-unknown-after-update)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head | .mergeable = "UNKNOWN"' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  jq '.mergeable = "MERGEABLE"' "$case_dir/github-view-after-update.json" \
    > "$case_dir/github-view-after-update-final.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6182 --update-branch -- --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-behind-unknown-after-update: transient UNKNOWN should be awaited: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 6182 example/repo --squash

  case_dir=$(make_case github-behind-unknown-after-waived-red)
  add_gh_mocks "$case_dir" "$old_head"
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head | .mergeable = "UNKNOWN" | .statusCheckRollup[0].conclusion = "FAILURE"' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  jq '.mergeable = "MERGEABLE"' "$case_dir/github-view-after-update.json" \
    > "$case_dir/github-view-after-update-final.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6186 --update-branch --allow-red ci -- --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-behind-unknown-after-waived-red: UNKNOWN beside a waived failure should be awaited: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 6186 example/repo --squash

  case_dir=$(make_case github-behind-unreadable-after-update)
  add_gh_mocks "$case_dir" "$old_head"
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  printf '[]\n' > "$case_dir/github-view-after-update.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  set +e
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6187 --update-branch -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-behind-unreadable-after-update: an unreadable updated state must refuse"
  assert_grep 'could not read the GitHub pull request state' "$case_dir/stderr" \
    "github-behind-unreadable-after-update: the read failure was not reported"
  assert_no_grep 'head moved again' "$case_dir/stderr" \
    "github-behind-unreadable-after-update: a read failure was reported as a head change"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-behind-unreadable-after-update: an unverified head was merged"

  case_dir=$(make_case github-behind-pending-cap)
  add_gh_mocks "$case_dir" "$old_head"
  write_github_required "$case_dir" classic:ci
  jq '.mergeStateStatus = "BEHIND"' "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  mv "$case_dir/github-view-after-update.json" "$case_dir/github-view.json"
  jq --arg head "$new_head" '.mergeStateStatus = "CLEAN" | .headRefOid = $head | .statusCheckRollup[0].status = "IN_PROGRESS" | .statusCheckRollup[0].conclusion = null' \
    "$case_dir/github-view.json" > "$case_dir/github-view-after-update.json"
  printf '%s\n' "$new_head" > "$case_dir/github-head-after-update"
  set +e
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=1 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/6183 --update-branch -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-behind-pending-cap: checks still pending past the cap must stop"
  assert_grep "api --method PUT repos/example/repo/pulls/6183/update-branch -f expected_head_sha=$old_head" "$case_dir/gh.log" \
    "github-behind-pending-cap: the branch was not updated"
  assert_grep "was updated to $new_head but its checks are not ready; run the merge again once its checks pass" "$case_dir/stderr" \
    "github-behind-pending-cap: the stop message was not printed"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-behind-pending-cap: an unverified head was merged"
  pass "fm-pr-merge updates a green behind branch and merges only after the new head is green"
}

# A real history the landed-work reads are answered from (the gh mock's
# revert_api): main starts the notes, then "Land the second note" changes
# notes/a.md and adds notes/c.md after the pull request opened. The head is
# stale (rebased onto that commit but committed from the tree before it, the
# shape of a branch that silently undoes landed work), clean (on top of it,
# adding only its own note), or old-base (branched before it, adding only its
# own note); stale-late is stale opened and committed only after that commit
# landed, the way a worker opens its PR at the end; followup is clean but also
# edits the landed commit's changed note again; renamed is clean but also
# renames the landed commit's new note away. The merge variants are clean
# plus merges: sync merges in an upstream branch cut from the first commit,
# sync-long is sync with 120 upstream commits, sync-updated is sync after main moved and was merged into the branch,
# base-merged is clean after that same main merge, upstream-landed merges
# the upstream branch that main itself merged first, and pulled-update is clean
# whose remote copy took that main merge while a local fix was committed, then
# pulled with a merge; upstream-merge-only merges in an upstream merge, with
# its own change, of two upstream commits main already merged. Every path is Markdown, so the code review gate reads exempt.
# Leaves the landed commit in revert-landed and GitHub's squash of the head in
# revert-merged. Args: case_dir variant
add_revert_repo() {
  local case_dir=$1 variant=$2 repo="$1/revert-repo" base head tree
  revert_commit() {
    git -C "$repo" add -A
    GIT_AUTHOR_DATE=$1 GIT_COMMITTER_DATE=$1 git -C "$repo" commit -q -m "$2"
  }
  revert_merge() {
    GIT_AUTHOR_DATE=$1 GIT_COMMITTER_DATE=$1 git -C "$repo" merge -q --no-ff -m "$2" "$3"
  }
  git init -q -b main "$repo"
  mkdir -p "$repo/notes"
  printf 'one\n' > "$repo/notes/a.md"
  printf 'keep\n' > "$repo/notes/b.md"
  revert_commit 2026-01-01T00:00:00Z 'Start the notes'
  base=$(git -C "$repo" rev-parse HEAD)
  printf '2026-01-02T00:00:00Z\n' > "$case_dir/revert-created"
  printf 'two\n' > "$repo/notes/a.md"
  printf 'new\n' > "$repo/notes/c.md"
  revert_commit 2026-01-03T00:00:00Z 'Land the second note'
  git -C "$repo" rev-parse HEAD > "$case_dir/revert-landed"
  case "$variant" in
    stale|stale-late)
      git -C "$repo" checkout -q -b pr
      git -C "$repo" checkout -q "$base" -- notes
      rm "$repo/notes/c.md"
      ;;
    clean|stack-*|sync|sync-long|sync-updated|base-merged|upstream-landed|pulled-update|upstream-merge-only) git -C "$repo" checkout -q -b pr ;;
    followup)
      git -C "$repo" checkout -q -b pr
      printf 'three\n' > "$repo/notes/a.md"
      ;;
    renamed)
      git -C "$repo" checkout -q -b pr
      git -C "$repo" mv notes/c.md notes/e.md
      ;;
    old-base) git -C "$repo" checkout -q -b pr "$base" ;;
  esac
  printf 'mine\n' > "$repo/notes/d.md"
  revert_commit 2026-01-04T00:00:00Z 'Add my note'
  [ "$variant" != stale-late ] || printf '2026-01-05T00:00:00Z\n' > "$case_dir/revert-created"
  case "$variant" in
    stack-*)
      # A dependent PR imports successive revisions of the same feature.
      git -C "$repo" checkout -q -b feature main
      printf 'draft\n' > "$repo/notes/feature.md"
      revert_commit 2026-01-04T01:00:00Z 'Draft'
      git -C "$repo" checkout -q pr
      revert_merge 2026-01-04T02:00:00Z 'Import draft' feature
      git -C "$repo" checkout -q feature
      case "$variant" in
        stack-refresh|stack-resolution|stack-parallel)
          git -C "$repo" checkout -q main
          git -C "$repo" commit -q --allow-empty -m 'Advance base'
          git -C "$repo" checkout -q feature
          git -C "$repo" merge -q --no-ff --no-commit main
          printf 'resolved\n' > "$repo/notes/resolution.md"
          revert_commit 2026-01-04T03:00:00Z 'Merge main with a resolution' ;;
        *)
          printf 'final\n' > "$repo/notes/feature.md"
          revert_commit 2026-01-04T03:00:00Z 'Finish' ;;
      esac
      git -C "$repo" checkout -q pr
      revert_merge 2026-01-04T04:00:00Z 'Import final' feature
      if [ "$variant" = stack-parallel ]; then
        # The second copy imported the final tip directly. Neither copy
        # introduced any other work, and both need the same single proof.
        git -C "$repo" checkout -q -b copy pr~2
        revert_merge 2026-01-04T05:00:00Z 'Import final directly' feature
        git -C "$repo" checkout -q pr
        revert_merge 2026-01-04T06:00:00Z 'Combine copies' copy
      fi
      if [ "$variant" = stack-extra ]; then
        git -C "$repo" checkout -q -b independent main
        printf 'other\n' > "$repo/notes/other.md"
        revert_commit 2026-01-04T05:00:00Z 'Unlanded work'
        git -C "$repo" checkout -q pr
        revert_merge 2026-01-04T06:00:00Z 'Import other work' independent
      fi
      git -C "$repo" checkout -q main
      if [ "$variant" = stack-resolution ]; then
        # Only the draft landed. Its proof must not cover the resolution.
        git -C "$repo" branch -f feature feature^1
        git -C "$repo" checkout -q feature -- notes/feature.md
      else
        git -C "$repo" checkout -q feature -- notes
      fi
      [ "$variant" != stack-different ] || printf 'extra\n' > "$repo/notes/extra.md"
      revert_commit 2026-01-05T00:00:00Z 'Feature (#89)'
      jq -nc --arg tip "$(git -C "$repo" rev-parse feature)" --arg landed "$(git -C "$repo" rev-parse main)" \
        --arg variant "$variant" '
        [{merged_at: "2026-01-05T00:00:00Z", merge_commit_sha: $landed,
          base: {repo: {full_name: "example/repo"}, ref: "main"},
          head: {repo: {full_name: "example/repo"}, sha: $tip}}]
        | if $variant == "stack-fork" then .[0].head.repo.full_name = "other/repo"
          elif $variant == "stack-target" then .[0].base.ref = "other"
          elif $variant == "stack-open" then .[0].merged_at = null
          else . end' > "$case_dir/stack-pr"
      case "$variant" in
        stack-later)
          printf 'later\n' > "$repo/notes/later.md"
          revert_commit 2026-01-06T00:00:00Z 'Advance main' ;;
        stack-detached) git -C "$repo" reset -q --hard HEAD^ ;;
        stack-failure) : > "$case_dir/stack-api-fail" ;;
      esac
      git -C "$repo" checkout -q pr
      revert_merge 2026-01-07T00:00:00Z 'Update from main' main
      ;;
    sync|sync-long|sync-updated|upstream-landed)
      git -C "$repo" checkout -q -b upstream "$base"
      printf 'up one\n' > "$repo/notes/up1.md"
      revert_commit 2026-01-04T01:00:00Z 'Upstream first'
      printf 'up two\n' > "$repo/notes/up2.md"
      revert_commit 2026-01-04T02:00:00Z 'Upstream second'
      if [ "$variant" = sync-long ]; then
        for i in $(seq 3 120); do
          printf 'up %s\n' "$i" > "$repo/notes/up$i.md"
          revert_commit 2026-01-04T02:00:00Z "Upstream $i"
        done
      fi
      if [ "$variant" = upstream-landed ]; then
        git -C "$repo" checkout -q main
        revert_merge 2026-01-04T03:00:00Z 'Merge upstream into main' upstream
      fi
      git -C "$repo" checkout -q pr
      revert_merge 2026-01-04T04:00:00Z 'Sync upstream' upstream
      ;;
  esac
  case "$variant" in
    sync-updated|base-merged)
      git -C "$repo" checkout -q main
      printf 'later\n' > "$repo/notes/z.md"
      revert_commit 2026-01-05T00:00:00Z 'Land a later note'
      git -C "$repo" checkout -q pr
      revert_merge 2026-01-05T01:00:00Z "Merge branch 'main' into pr" main
      ;;
    upstream-merge-only)
      git -C "$repo" checkout -q -b upstream "$base"
      printf 'up a\n' > "$repo/notes/up-a.md"
      revert_commit 2026-01-04T01:00:00Z 'Upstream a'
      git -C "$repo" checkout -q -b upstream-b "$base"
      printf 'up b\n' > "$repo/notes/up-b.md"
      revert_commit 2026-01-04T02:00:00Z 'Upstream b'
      git -C "$repo" checkout -q main
      revert_merge 2026-01-04T03:00:00Z 'Merge upstream a into main' upstream
      revert_merge 2026-01-04T03:30:00Z 'Merge upstream b into main' upstream-b
      git -C "$repo" checkout -q upstream
      GIT_AUTHOR_DATE=2026-01-04T04:00:00Z GIT_COMMITTER_DATE=2026-01-04T04:00:00Z \
        git -C "$repo" merge -q --no-ff --no-commit upstream-b
      printf 'resolved\n' > "$repo/notes/up-res.md"
      revert_commit 2026-01-04T04:00:00Z 'Upstream merges b with a resolution'
      git -C "$repo" checkout -q pr
      revert_merge 2026-01-04T05:00:00Z 'Sync upstream' upstream
      ;;
    pulled-update)
      git -C "$repo" checkout -q main
      printf 'later\n' > "$repo/notes/z.md"
      revert_commit 2026-01-05T00:00:00Z 'Land a later note'
      git -C "$repo" checkout -q -b pr-remote pr
      revert_merge 2026-01-05T01:00:00Z "Merge branch 'main' into pr" main
      git -C "$repo" checkout -q pr
      printf 'fix\n' > "$repo/notes/f.md"
      revert_commit 2026-01-05T02:00:00Z 'Fix my note'
      revert_merge 2026-01-05T03:00:00Z "Merge branch 'pr' of origin into pr" pr-remote
      ;;
  esac
  head=$(git -C "$repo" rev-parse HEAD)
  git -C "$repo" checkout -q main
  tree=$(git -C "$repo" merge-tree --write-tree main "$head")
  git -C "$repo" commit-tree "$tree" -p main -m 'Add my note (#90)' > "$case_dir/revert-merged"
  add_gh_mocks "$case_dir" "$head"
  # The pull request's files as GitHub lists them, rename sources included.
  git -C "$repo" diff --name-status -M "$(git -C "$repo" merge-base main "$head")" "$head" \
    | jq -Rsc 'split("\n") | map(select(length > 0) | split("\t")
      | if (.[0] | startswith("R")) then {filename: .[2], previous_filename: .[1]} else {filename: .[1]} end)' \
    > "$case_dir/github-pr-files.json"
}

# Args: case_dir [merge args]...; sets RC.
run_revert_merge() {
  local case_dir=$1
  shift
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/90 "$@" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  RC=$?
  set -e
}

test_merge_that_undoes_landed_work_is_refused() {
  local case_dir landed
  case_dir=$(make_case landed-stale)
  mkdir -p "$case_dir/wt"
  add_revert_repo "$case_dir" stale
  landed=$(cat "$case_dir/revert-landed")
  run_revert_merge "$case_dir"
  expect_code 1 "$RC" "landed-stale: a head that undoes landed work must be refused"$'\n'"$(cat "$case_dir/stderr")"
  assert_grep "would undo these commits already on main:" "$case_dir/stderr" \
    "landed-stale: the refusal did not say what the merge undoes"$'\n'"$(cat "$case_dir/stderr")"
  assert_grep "${landed:0:12} Land the second note (2 file(s) back to their content before it: notes/a.md, notes/c.md)" \
    "$case_dir/stderr" "landed-stale: the refusal did not name the undone commit and its files"
  assert_grep 'pass --allow-revert only on the captain' "$case_dir/stderr" \
    "landed-stale: the refusal did not name the captain's waiver"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "landed-stale: gh pr merge ran for a head that undoes landed work"

  # A compare at GitHub's 300-file cap is decided from both trees instead.
  case_dir=$(make_case landed-stale-capped)
  mkdir -p "$case_dir/wt"
  add_revert_repo "$case_dir" stale
  git -C "$case_dir/revert-repo" rev-parse "$landed^" > "$case_dir/revert-compare-cap"
  run_revert_merge "$case_dir"
  expect_code 1 "$RC" "landed-stale-capped: a capped compare must still refuse"$'\n'"$(cat "$case_dir/stderr")"
  assert_grep "${landed:0:12} Land the second note (2 file(s) back to their content before it: notes/a.md, notes/c.md)" \
    "$case_dir/stderr" "landed-stale-capped: the trees did not name the undone files"

  # Opened and committed after the work landed, the head is still refused.
  case_dir=$(make_case landed-stale-late)
  mkdir -p "$case_dir/wt"
  add_revert_repo "$case_dir" stale-late
  run_revert_merge "$case_dir"
  expect_code 1 "$RC" "landed-stale-late: a late PR that undoes recent landed work must be refused"$'\n'"$(cat "$case_dir/stderr")"
  assert_grep "${landed:0:12} Land the second note (2 file(s)" "$case_dir/stderr" \
    "landed-stale-late: the refusal did not name the undone commit"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "landed-stale-late: gh pr merge ran for a late head that undoes landed work"
  pass "fm-pr-merge refuses a green PR whose head undoes a commit its base already holds, naming it"
}

test_merge_that_keeps_landed_work_verifies_both_sides() {
  local case_dir variant
  for variant in clean old-base followup renamed; do
    case_dir=$(make_case "landed-$variant")
    mkdir -p "$case_dir/wt"
    add_revert_repo "$case_dir" "$variant"
    run_revert_merge "$case_dir"
    expect_code 0 "$RC" "landed-$variant: a head that keeps landed work must merge"$'\n'"$(cat "$case_dir/stderr")"
    assert_grep 'undoes no commit landed on main since 2026-01-0' "$case_dir/stderr" \
      "landed-$variant: the pre-merge check did not report"
    assert_grep "verified: the merged commit $(cat "$case_dir/revert-merged") undoes no commit" "$case_dir/stderr" \
      "landed-$variant: the merged commit was not checked"
    assert_logged_gh_merge "$case_dir" 90 example/repo --squash
    # The check after the merge reuses the landed commit's files.
    [ "$(grep -c "repos/example/repo/commits/$(cat "$case_dir/revert-landed") " "$case_dir/gh.log")" -le 1 ] \
      || fail "landed-$variant: the landed commit's files were read twice"
  done

  # A compare at GitHub's 300-file cap is decided from both trees, which show
  # the head keeps the landed note.
  case_dir=$(make_case landed-followup-capped)
  mkdir -p "$case_dir/wt"
  add_revert_repo "$case_dir" followup
  git -C "$case_dir/revert-repo" rev-parse "$(cat "$case_dir/revert-landed")^" > "$case_dir/revert-compare-cap"
  run_revert_merge "$case_dir"
  expect_code 0 "$RC" "landed-followup-capped: a capped compare of a head that keeps landed work must merge"$'\n'"$(cat "$case_dir/stderr")"
  assert_grep 'git/trees/' "$case_dir/gh.log" "landed-followup-capped: the trees were not read"
  pass "fm-pr-merge merges a PR that keeps landed work and checks the merged commit too"
}

test_merged_commit_that_undoes_landed_work_is_reported() {
  local case_dir landed repo stale
  case_dir=$(make_case landed-merged-stale)
  mkdir -p "$case_dir/wt"
  add_revert_repo "$case_dir" clean
  repo=$case_dir/revert-repo
  landed=$(cat "$case_dir/revert-landed")
  # The forge lands a commit whose tree lost the landed note, though the head kept it.
  stale=$(git -C "$repo" commit-tree "$(git -C "$repo" rev-parse "$landed^^{tree}")" -p main -m 'Add my note (#90)')
  printf '%s\n' "$stale" > "$case_dir/revert-merged"
  run_revert_merge "$case_dir"
  expect_code 0 "$RC" "landed-merged-stale: a landed merge keeps its exit"$'\n'"$(cat "$case_dir/stderr")"
  assert_grep "actionable: merged https://github.com/example/repo/pull/90, and the merged commit $stale undid these commits on main" \
    "$case_dir/stderr" "landed-merged-stale: the undone work was not reported"
  assert_grep "${landed:0:12} Land the second note" "$case_dir/stderr" \
    "landed-merged-stale: the report did not name the undone commit"
  pass "fm-pr-merge reports a merged commit that undid landed work without failing the landed merge"
}

test_unreadable_landed_work_check_refuses() {
  local case_dir
  case_dir=$(make_case landed-unreadable)
  mkdir -p "$case_dir/wt"
  add_revert_repo "$case_dir" clean
  : > "$case_dir/revert-api-fail"
  run_revert_merge "$case_dir"
  expect_code 1 "$RC" "landed-unreadable: an unreadable check must refuse"
  assert_grep "whether merging it undoes landed work could not be read: the pull request's creation time could not be read" \
    "$case_dir/stderr" "landed-unreadable: the refusal did not say what could not be read"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "landed-unreadable: gh pr merge ran unchecked"
  pass "fm-pr-merge refuses when it cannot read whether a merge undoes landed work"
}

test_allow_revert_is_an_attended_github_waiver() {
  local case_dir
  case_dir=$(make_case landed-allow-revert)
  mkdir -p "$case_dir/wt"
  add_revert_repo "$case_dir" stale
  run_revert_merge "$case_dir" --allow-revert
  expect_code 0 "$RC" "landed-allow-revert: the captain's waiver must merge"$'\n'"$(cat "$case_dir/stderr")"
  assert_grep "waived: merging https://github.com/example/repo/pull/90 undoes these commits on main, on the captain's word:" \
    "$case_dir/stderr" "landed-allow-revert: the waiver did not name what it waived"
  assert_logged_gh_merge "$case_dir" 90 example/repo --squash
  # The merged commit undid that work as allowed, so nothing asks to restore it.
  git -C "$case_dir/revert-repo" commit-tree "$(git -C "$case_dir/revert-repo" rev-parse "pr^{tree}")" -p main -m 'Add my note (#90)' \
    > "$case_dir/revert-merged"
  run_revert_merge "$case_dir" --allow-revert
  assert_grep 'undid these commits on main, as --allow-revert allowed:' "$case_dir/stderr" \
    "landed-allow-revert: an allowed revert was not reported as allowed"
  assert_no_grep 'actionable:' "$case_dir/stderr" "landed-allow-revert: an allowed revert asked for a restore"

  case_dir=$(make_case landed-allow-revert-unreadable)
  mkdir -p "$case_dir/wt"
  add_revert_repo "$case_dir" stale
  : > "$case_dir/revert-api-fail"
  run_revert_merge "$case_dir" --allow-revert
  expect_code 0 "$RC" "landed-allow-revert-unreadable: the waiver covers an unreadable check"
  assert_grep 'waived: whether merging https://github.com/example/repo/pull/90 undoes landed work could not be read' \
    "$case_dir/stderr" "landed-allow-revert-unreadable: the waiver did not say the check was unreadable"

  case_dir=$(make_case landed-allow-revert-away)
  mkdir -p "$case_dir/wt"
  add_revert_repo "$case_dir" stale
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  run_revert_merge "$case_dir" --allow-revert
  expect_code 2 "$RC" "landed-allow-revert-away: --allow-revert must be refused while away"
  assert_grep '--allow-revert is attended-only' "$case_dir/stderr" \
    "landed-allow-revert-away: the refusal did not name attended-only"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "landed-allow-revert-away: gh pr merge ran while away"

  case_dir=$(make_case landed-allow-revert-value)
  run_revert_merge "$case_dir" --allow-revert=yes
  expect_code 2 "$RC" "landed-allow-revert-value: --allow-revert takes no value"

  case_dir=$(make_gitlab_case landed-allow-revert-gitlab)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --allow-revert > "$case_dir/stdout" 2> "$case_dir/stderr"
  RC=$?
  set -e
  expect_code 2 "$RC" "landed-allow-revert-gitlab: --allow-revert must not apply on GitLab"
  assert_grep '--allow-revert applies only to GitHub' "$case_dir/stderr" \
    "landed-allow-revert-gitlab: the refusal did not name GitHub"
  pass "fm-pr-merge's --allow-revert waives the landed-work check once, attended and on GitHub only"
}

test_stacked_squash_needs_identical_landing() {
  local case_dir variant
  for variant in exact later refresh resolution different detached fork target open extra failure rebase queue-rebase queue-squash queue-unknown retry-rebase retry-squash retry-unknown parallel; do
    case_dir=$(make_case "stack-$variant")
    mkdir -p "$case_dir/wt"
    add_revert_repo "$case_dir" "stack-$variant"
    case "$variant" in
      queue-rebase|retry-rebase) printf 'merge_method=REBASE\n' > "$case_dir/github-rules" ;;
      queue-squash|retry-squash) printf 'merge_method=SQUASH\n' > "$case_dir/github-rules" ;;
      queue-unknown|retry-unknown) : > "$case_dir/github-rules-fail" ;;
    esac
    case "$variant" in
      retry-*) run_revert_merge "$case_dir" -- --merge ;;
      later) run_revert_merge "$case_dir" -- --squash ;;
      rebase) run_revert_merge "$case_dir" -- --rebase ;;
      *) run_revert_merge "$case_dir" ;;
    esac
    case "$variant" in
      exact|later|refresh|queue-squash|parallel)
        expect_code 0 "$RC" "stack-$variant: identical landing should allow squash"$'\n'"$(cat "$case_dir/stderr")"
        assert_grep 'landed unchanged as' "$case_dir/stderr" "stack-$variant: missing proof"
        assert_logged_gh_merge "$case_dir" 90 example/repo --squash
        [ "$(grep -c '/commits/.*/pulls' "$case_dir/gh.log")" -eq 1 ] || fail "stack-$variant: expected a single proof" ;;
      *)
        case "$variant" in
          queue-*|retry-*) assert_no_grep 'ending in: -- --merge' "$case_dir/stderr" "stack-$variant: unsafe queue retry" ;;
        esac
        expect_code 1 "$RC" "stack-$variant: expected refusal"$'\n'"$(cat "$case_dir/stderr")"
        assert_grep 'merges in commits main does not hold' "$case_dir/stderr" "stack-$variant: wrong refusal"$'\n'"$(cat "$case_dir/stderr")"
        assert_no_grep 'pr merge' "$case_dir/gh.log" "stack-$variant: gh pr merge ran" ;;
    esac
  done
  pass "fm-pr-merge squashes repeated imports only with complete identical landing proof"
}

# An upstream sync merges in a lineage its base lacks, so a squash or rebase,
# the implicit default included, is refused and names --merge, which needs no
# read; merges of the base into the branch keep squashing.
test_upstream_sync_refuses_squash_and_rebase() {
  local case_dir variant args merge parent method
  for args in default --squash --rebase '--method squash'; do
    case_dir=$(make_case "sync-refuses-$(printf '%s' "$args" | tr ' ' -)")
    mkdir -p "$case_dir/wt"
    add_revert_repo "$case_dir" sync
    merge=$(git -C "$case_dir/revert-repo" rev-parse pr)
    parent=$(git -C "$case_dir/revert-repo" rev-parse upstream)
    if [ "$args" = default ]; then
      run_revert_merge "$case_dir"
    else
      read -r -a method <<< "$args"
      run_revert_merge "$case_dir" -- "${method[@]}"
    fi
    expect_code 1 "$RC" "sync-refuses $args: an upstream sync must not merge flattened"$'\n'"$(cat "$case_dir/stderr")"
    assert_grep "merges in commits main does not hold (an upstream sync, another unlanded branch, or a branch that landed by squash): merge commit ${merge:0:12} brings in ${parent:0:12}" "$case_dir/stderr" \
      "sync-refuses $args: the refusal did not name the merge and the merged-in parent"$'\n'"$(cat "$case_dir/stderr")"
    assert_grep 're-run the same command ending in: -- --merge' "$case_dir/stderr" \
      "sync-refuses $args: the refusal did not name --merge"
    assert_no_grep 'pr merge' "$case_dir/gh.log" "sync-refuses $args: gh pr merge ran for a flattened sync"
  done

  case_dir=$(make_case sync-updated-refuses)
  mkdir -p "$case_dir/wt"
  add_revert_repo "$case_dir" sync-updated
  run_revert_merge "$case_dir"
  expect_code 1 "$RC" "sync-updated: a sync merged with main afterwards must still refuse"$'\n'"$(cat "$case_dir/stderr")"
  assert_grep 're-run the same command ending in: -- --merge' "$case_dir/stderr" \
    "sync-updated: the refusal did not name --merge"

  # Upstream's only new commit is a merge, with its own change, of two commits
  # main already holds; it is still work the base lacks.
  case_dir=$(make_case sync-merge-only-refuses)
  mkdir -p "$case_dir/wt"
  add_revert_repo "$case_dir" upstream-merge-only
  run_revert_merge "$case_dir"
  expect_code 1 "$RC" "sync-merge-only: a sync bringing in only an upstream merge must refuse"$'\n'"$(cat "$case_dir/stderr")"
  assert_grep "merge commit $(git -C "$case_dir/revert-repo" rev-parse --short=12 pr) brings in $(git -C "$case_dir/revert-repo" rev-parse --short=12 upstream)" \
    "$case_dir/stderr" "sync-merge-only: the refusal did not name the sync merge"

  for args in --merge --method=merge; do
    case_dir=$(make_case "sync-merges-$args")
    mkdir -p "$case_dir/wt"
    add_revert_repo "$case_dir" sync
    : > "$case_dir/sync-api-fail"
    run_revert_merge "$case_dir" -- "$args"
    expect_code 0 "$RC" "sync-merges $args: an explicit merge commit must land"$'\n'"$(cat "$case_dir/stderr")"
    assert_logged_gh_merge "$case_dir" 90 example/repo "$args"
    assert_no_grep '&page=' "$case_dir/gh.log" "sync-merges $args: a merge commit read the sync list"
  done

  for variant in clean base-merged upstream-landed pulled-update; do
    case_dir=$(make_case "sync-squashes-$variant")
    mkdir -p "$case_dir/wt"
    add_revert_repo "$case_dir" "$variant"
    run_revert_merge "$case_dir"
    expect_code 0 "$RC" "sync-squashes $variant: a PR that merges in no other lineage must squash"$'\n'"$(cat "$case_dir/stderr")"
    assert_logged_gh_merge "$case_dir" 90 example/repo --squash
    assert_grep 'merges in no unverified lineage outside main' "$case_dir/stderr" \
      "sync-squashes $variant: the guard did not verify the head"
  done
  # A list longer than one page is read whole, its later pages pinned to the
  # base commit page one reported.
  case_dir=$(make_case sync-long-refuses)
  mkdir -p "$case_dir/wt"
  add_revert_repo "$case_dir" sync-long
  run_revert_merge "$case_dir"
  expect_code 1 "$RC" "sync-long: a sync past the first page must refuse"$'\n'"$(cat "$case_dir/stderr")"
  assert_grep "merge commit $(git -C "$case_dir/revert-repo" rev-parse --short=12 pr) brings in $(git -C "$case_dir/revert-repo" rev-parse --short=12 pr^2)" \
    "$case_dir/stderr" "sync-long: the refusal did not name the merge and the commit it brings in"
  assert_grep "compare/$(git -C "$case_dir/revert-repo" rev-parse main)...$(cat "$case_dir/github-head")?per_page=100&page=2" \
    "$case_dir/gh.log" "sync-long: page 2 was not read against the pinned base"
  pass "fm-pr-merge refuses to squash or rebase an upstream sync and names --merge, while base merges keep squashing"
}

# gh reads --merge=false and the short -m=false, alone or inside a cluster, so
# a method flag carrying a value can turn an explicit --merge into a squash the
# sync guard never sees; a commit text that only looks like one still merges.
test_method_flag_with_a_value_is_refused() {
  local case_dir args method n=0
  for args in '--merge --merge=false --squash=true' '--merge --merge=false -s' '--merge -m=false -s' \
    '--merge -sm=false' '--rebase=true' '--merge=true' '--squash=true'; do
    n=$((n + 1))
    case_dir=$(make_case "method-value-$n")
    mkdir -p "$case_dir/wt"
    add_revert_repo "$case_dir" sync
    read -r -a method <<< "$args"
    run_revert_merge "$case_dir" -- "${method[@]}"
    expect_code 1 "$RC" "method-value $args: a merge method flag with a value must be refused"$'\n'"$(cat "$case_dir/stderr")"
    assert_grep 'extra merge arguments must name the merge method as --squash, --merge, or --rebase, without a value' \
      "$case_dir/stderr" "method-value $args: the refusal did not say how to name the method"
    assert_no_grep 'pr merge' "$case_dir/gh.log" "method-value $args: gh pr merge ran"
  done

  case_dir=$(make_case method-value-in-commit-text)
  mkdir -p "$case_dir/wt"
  add_revert_repo "$case_dir" sync
  run_revert_merge "$case_dir" -- --merge -tm=false
  expect_code 0 "$RC" "method-value-in-commit-text: a subject is not a method flag"$'\n'"$(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 90 example/repo --merge -tm=false
  pass "fm-pr-merge refuses a GitHub merge method flag that carries a value"
}

# gh reads the argument after a value-taking option as that option's value, so
# a method flag there is a commit text to gh while the guard reads a method.
# A method flag in any other place, and a value only shaped like one, still merge.
test_method_flag_as_an_option_value_is_refused() {
  local case_dir args method n=0
  for args in '--squash --subject --merge' '--subject --merge -s' '--subject --merge' '-t --merge -s' \
    '-st --merge' '--body --merge -s' '-b --merge -s' '-F --merge -s' '--body-file --merge -s' \
    '-A --merge -s' '--author-email --merge -s' '--subject --rebase -s' '--subject --method -s' \
    '--subject --method=merge -s'; do
    n=$((n + 1))
    case_dir=$(make_case "method-as-value-$n")
    mkdir -p "$case_dir/wt"
    add_revert_repo "$case_dir" sync
    read -r -a method <<< "$args"
    run_revert_merge "$case_dir" -- "${method[@]}"
    expect_code 1 "$RC" "method-as-value $args: a method flag gh takes as a value must be refused"$'\n'"$(cat "$case_dir/stderr")"
    assert_grep 'extra merge arguments must not give a merge method flag as the value of another option' \
      "$case_dir/stderr" "method-as-value $args: the refusal did not name the swallowed method flag"
    assert_no_grep 'pr merge' "$case_dir/gh.log" "method-as-value $args: gh pr merge ran"
  done

  for args in '--merge' '--merge --subject=--squash' '--merge --subject -s' '--merge -tb' '--subject notes --merge'; do
    n=$((n + 1))
    case_dir=$(make_case "method-not-value-$n")
    mkdir -p "$case_dir/wt"
    add_revert_repo "$case_dir" sync
    read -r -a method <<< "$args"
    run_revert_merge "$case_dir" -- "${method[@]}"
    expect_code 0 "$RC" "method-not-value $args: gh and the guard both read a merge commit"$'\n'"$(cat "$case_dir/stderr")"
    assert_logged_gh_merge "$case_dir" 90 example/repo "${method[@]}"
  done
  pass "fm-pr-merge refuses a GitHub merge method flag that gh takes as another option's value"
}

# A commit list that cannot be read whole refuses a squash rather than
# passing it unjudged.
test_unreadable_sync_list_refuses_squash() {
  local case_dir switch
  for switch in sync-api-fail sync-compare-short; do
    case_dir=$(make_case "sync-unreadable-$switch")
    mkdir -p "$case_dir/wt"
    add_revert_repo "$case_dir" clean
    : > "$case_dir/$switch"
    run_revert_merge "$case_dir"
    expect_code 1 "$RC" "sync-unreadable $switch: an unread list must refuse a squash"$'\n'"$(cat "$case_dir/stderr")"
    assert_grep 'merges in a lineage main does not hold could not be read' "$case_dir/stderr" \
      "sync-unreadable $switch: the refusal did not say the list was unreadable"$'\n'"$(cat "$case_dir/stderr")"
    assert_grep 're-run the same command ending in: -- --merge' "$case_dir/stderr" \
      "sync-unreadable $switch: the refusal did not name --merge"
    assert_no_grep 'pr merge' "$case_dir/gh.log" "sync-unreadable $switch: gh pr merge ran"
  done
  pass "fm-pr-merge refuses a squash when the pull request's commit list cannot be read whole"
}

test_github_updated_head_other_refusals_stop_waiting
test_github_behind_update_refuses_concurrent_head_change
test_github_behind_update_requires_opt_in_and_passing_guards
test_github_behind_update_keeps_expected_head_pin
test_github_behind_update_to_an_unreviewed_head_records_it_and_keeps_the_pin
test_github_updated_head_failure_refuses_without_waiting_for_pending
test_github_behind_updates_and_rechecks_before_merge
test_merge_that_undoes_landed_work_is_refused
test_merge_that_keeps_landed_work_verifies_both_sides
test_stacked_squash_needs_identical_landing
test_upstream_sync_refuses_squash_and_rebase
test_method_flag_with_a_value_is_refused
test_method_flag_as_an_option_value_is_refused
test_unreadable_sync_list_refuses_squash
test_merged_commit_that_undoes_landed_work_is_reported
test_unreadable_landed_work_check_refuses
test_allow_revert_is_an_attended_github_waiver
test_behind_pr_is_updated_from_base_then_merged_at_the_new_head
test_behind_pr_whose_update_fails_is_left_untouched
test_behind_pr_whose_checks_do_not_finish_is_not_merged
test_behind_pr_whose_update_changes_the_reviewed_diff_needs_a_fresh_review
test_behind_pr_still_behind_after_its_update_is_refused
test_behind_pr_is_not_updated_for_a_one_way_approval_or_auto
test_expected_head_matching_reaches_each_forge
test_expected_head_mismatch_refuses_before_merge
test_expected_head_push_after_verify_is_refused_by_the_forge
test_expected_head_later_preflight_does_not_adopt_a_new_head
test_expected_head_bad_inputs_refuse_before_effects
test_expected_head_keeps_existing_refusals

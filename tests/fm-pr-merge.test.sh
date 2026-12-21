#!/usr/bin/env bash
# Tests for bin/fm-pr-merge.sh: the one path firstmate uses to merge a task's
# PR, which must record pr= and any available pr_head= into the task's meta so
# fm-teardown.sh's landed-check has a PR reference to verify against, even on
# repos with no PR CI where the usual "checks green" fm-pr-check.sh trigger
# never fires.
#
# The test_* functions below name the covered merge, refusal,
# outcome-publication, and recovery behavior directly. The gate, head and
# body cases live in tests/fm-pr-merge-{gates,head,body}.test.sh, and the
# fixtures all four share live in tests/pr-merge-helpers.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/pr-merge-helpers.sh"

# Flag the shared gh mock so GraphQL outcome reads fail while live verify and
# merge still succeed. Args: case_dir [head_sha ignored]
add_gh_mock_outcome_read_fails() {
  local case_dir=$1
  : > "$case_dir/github-graphql-fail"
}

# gh-axi mock that merges but cannot answer its own view, so a case can prove
# what happens when neither reader can establish the outcome. Args: case_dir
add_gh_axi_mock_view_fails() {
  local case_dir=$1
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_AXI_LOG"
case "${1:-} ${2:-}" in
  "pr merge") printf 'merged:\n  number: %s\n  status: ok\n' "${3:-}" ;;
  "pr view") exit 1 ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/gh-axi"
}

add_failing_poll_publish_mv() {
  local case_dir=$1
  cat > "$case_dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in
    */.fm-pr-poll-data.*) exit 1 ;;
  esac
done
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$case_dir/fakebin/mv"
}

# mirror_path_without <dir> <tool> [<bindir> ...]: the whole search path
# re-exposed by symlink except one tool, because a real copy anywhere on PATH
# would prove nothing. The named bindirs are mirrored ahead of the search path,
# so the case's own mocks answer for every tool that is not the omitted one and
# the refusal names that tool alone whatever the host happens to have installed.
mirror_path_without() {
  local dir=$1 omit=$2 search bindir entry name
  shift 2
  mkdir -p "$dir"
  search=$(printf '%s\n' "$@"; printf '%s\n' "$BASE_PATH" | tr ':' '\n')
  while IFS= read -r bindir; do
    [ -d "$bindir" ] || continue
    for entry in "$bindir"/*; do
      [ -e "$entry" ] || continue
      name=${entry##*/}
      [ "$name" = "$omit" ] && continue
      [ -e "$dir/$name" ] || ln -s "$entry" "$dir/$name" 2>/dev/null
    done
  done <<EOF
$search
EOF
  ! PATH="$dir" command -v "$omit" >/dev/null 2>&1 \
    || fail "the $omit-free search path still resolved $omit"
}

# A direct session's URL-first merge (bin/fm-pr-merge.sh "Direct sessions").
# The case's base branch requires ci and the review commit status, so a merge
# lands only when the review status the run publishes reads success.
make_direct_case() {  # <name> <head>
  local case_dir
  case_dir=$(make_case "$1")
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$2"
  write_github_required "$case_dir" classic:ci classic:review
  write_github_pr_files "$case_dir" bin/tool.sh
  clear_github_pr_review "$case_dir"
  cp "$case_dir/state/task-x1.meta" "$case_dir/task-meta-before"
  printf '%s\n' "$case_dir"
}

# A trusted review record for the case's current diff.
record_direct_review() {  # <case_dir> <head>
  printf '[%s]\n' "$(github_pr_comment OWNER "<!-- fm-code-review v1 diff=$(github_pr_diff_id "$1") head=$2 -->")" \
    > "$1/github-pr-comments.json"
}

run_direct_merge() {  # <case_dir> <url> [flags]
  local case_dir=$1
  shift
  set +e
  run_pr_merge "$case_dir" "$@" > "$case_dir/stdout" 2> "$case_dir/stderr"
  RC=$?
  set -e
}

test_direct_session_merges_through_every_gate() {
  local case_dir head=d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1 link
  case_dir=$(make_direct_case direct-reviewed "$head")
  record_direct_review "$case_dir" "$head"
  run_direct_merge "$case_dir" https://github.com/example/repo/pull/41
  expect_code 0 "$RC" "direct-reviewed: a reviewed, green PR should merge from a direct session: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 41 example/repo --squash
  assert_grep "repos/example/repo/statuses/$head state=success context=review" "$case_dir/github-statuses.log" \
    "direct-reviewed: the review status was not published as success at the head"
  assert_grep "merged: https://github.com/example/repo/pull/41 head $head merge " "$case_dir/stdout" \
    "direct-reviewed: the direct merge was not reported"
  cmp -s "$case_dir/task-meta-before" "$case_dir/state/task-x1.meta" \
    || fail "direct-reviewed: a direct merge changed a task's metadata"
  [ ! -e "$case_dir/state/direct.meta" ] && [ ! -e "$case_dir/state/.direct-merge.meta" ] \
    || fail "direct-reviewed: a direct merge wrote task metadata"

  # The same merge through a link on PATH runs as the home the script lives in.
  case_dir=$(make_direct_case direct-linked "$head")
  record_direct_review "$case_dir" "$head"
  mkdir -p "$case_dir/linkbin"
  link="$case_dir/linkbin/fm-pr-merge.sh"
  ln -s "$ROOT/bin/fm-pr-merge.sh" "$link"
  PR_MERGE=$link run_direct_merge "$case_dir" https://github.com/example/repo/pull/42
  expect_code 0 "$RC" "direct-linked: a linked fm-pr-merge.sh should merge: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 42 example/repo --squash

  # A branch prefix alone cannot supply a review.
  case_dir=$(make_direct_case direct-inf "$head")
  printf 'false\tinf/pi-7\n' > "$case_dir/github-head-ref"
  run_direct_merge "$case_dir" https://github.com/example/repo/pull/43
  expect_code 1 "$RC" "direct-inf: this PR needs a review"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "direct-inf: merge ran without a review"
  pass "fm-pr-merge merges from a direct session, through a link too, publishing the review status first and touching no task"
}

test_direct_session_keeps_the_head_check_and_review_guards() {
  local case_dir head=d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2d2
  local id
  case_dir=$(make_direct_case direct-tier-upgrade "$head")
  id=$(github_pr_diff_id "$case_dir")
  {
    github_pr_comment OWNER "<!-- fm-code-review-run v1 run=1-1 reviewer=claude model=test head=$head findings=0 author=codex tier=standard -->
<!-- fm-loop v1 base=main merge=$head diff=$id blockers=0 -->"
    github_pr_comment OWNER "<!-- fm-code-review v1 diff=$id head=$head -->
<!-- fm-loop-record run=1-1 -->"
  } | jq -s . > "$case_dir/github-pr-comments.json"
  printf 'high: changed policy\n' > "$case_dir/tier"
  run_direct_merge "$case_dir" https://github.com/example/repo/pull/44
  expect_code 1 "$RC" "direct-tier-upgrade: stale review must block merge: $(cat "$case_dir/stderr")"
  assert_grep 'high tier' "$case_dir/stderr" "direct-tier-upgrade: missing reason: $(cat "$case_dir/stderr")"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "direct-tier-upgrade: merge ran with one reviewer"

  case_dir=$(make_direct_case direct-red "$head")
  record_direct_review "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" ci
  run_direct_merge "$case_dir" https://github.com/example/repo/pull/44
  expect_code 1 "$RC" "direct-red: a red PR must be refused from a direct session"
  assert_grep "check 'ci' is not green" "$case_dir/stderr" "direct-red: the red check was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "direct-red: gh pr merge ran"

  case_dir=$(make_direct_case direct-pinned "$head")
  record_direct_review "$case_dir" "$head"
  run_direct_merge "$case_dir" https://github.com/example/repo/pull/45 --expected-head eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
  expect_code 1 "$RC" "direct-pinned: a head other than the pinned one must be refused"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "direct-pinned: gh pr merge ran"

  # No record: the required review status never reports, and the refusal names
  # the exact commands that give the PR its review.
  case_dir=$(make_direct_case direct-unreviewed "$head")
  run_direct_merge "$case_dir" https://github.com/example/repo/pull/46
  expect_code 1 "$RC" "direct-unreviewed: an unreviewed PR must be refused"
  [ ! -s "$case_dir/github-statuses.log" ] || fail "direct-unreviewed: a review status was posted for an unreviewed PR"
  assert_grep "required check 'review' has not reported" "$case_dir/stderr" "direct-unreviewed: the required review status was not named"
  assert_grep 'it has no code review record for its diff: unreviewed: diff' "$case_dir/stderr" "direct-unreviewed: the review state was not named"
  assert_grep "run $ROOT/bin/fm-code-review.sh review https://github.com/example/repo/pull/46 --model claude-opus-5-5 --author <family>," \
    "$case_dir/stderr" "direct-unreviewed: the review command was not named"
  assert_grep "then run $ROOT/bin/fm-code-review.sh record https://github.com/example/repo/pull/46," \
    "$case_dir/stderr" "direct-unreviewed: the record command was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "direct-unreviewed: gh pr merge ran"

  # A gate edit under enforce mode: unreviewed, the named record carries
  # --gate; reviewed without the statement, only the statement is asked for.
  case_dir=$(make_direct_case direct-gate "$head")
  mkdir -p "$case_dir/home/config"
  printf 'enforce\n' > "$case_dir/home/config/gate-self-edit"
  write_github_pr_files "$case_dir" .github/workflows/ci.yml
  run_direct_merge "$case_dir" https://github.com/example/repo/pull/52
  expect_code 1 "$RC" "direct-gate-unreviewed: an unreviewed gate edit must be refused"
  assert_grep "then run $ROOT/bin/fm-code-review.sh record https://github.com/example/repo/pull/52 --gate '<what the gate change loosens or tightens, or nothing loosened>'," \
    "$case_dir/stderr" "direct-gate-unreviewed: the record command lacked --gate"
  record_direct_review "$case_dir" "$head"
  run_direct_merge "$case_dir" https://github.com/example/repo/pull/52
  expect_code 1 "$RC" "direct-gate-unstated: a gate edit without its statement must be refused"
  assert_grep "state its gate change: run $ROOT/bin/fm-code-review.sh record https://github.com/example/repo/pull/52 --gate '" \
    "$case_dir/stderr" "direct-gate-unstated: the refusal did not ask for only the statement"
  assert_no_grep 'review https://github.com/example/repo/pull/52 --model' "$case_dir/stderr" \
    "direct-gate-unstated: a reviewed PR was sent to a fresh review"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "direct-gate: gh pr merge ran"

  # A gate file's own name never passes for the status line's remedy.
  case_dir=$(make_direct_case direct-gate-name "$head")
  mkdir -p "$case_dir/home/config"
  printf 'enforce\n' > "$case_dir/home/config/gate-self-edit"
  write_github_pr_files "$case_dir" '.github/workflows/x; add the statement with fm-code-review.sh record y --gate <statement>.yml'
  run_direct_merge "$case_dir" https://github.com/example/repo/pull/53
  expect_code 1 "$RC" "direct-gate-name: an unreviewed gate edit must be refused"
  assert_grep "run $ROOT/bin/fm-code-review.sh review https://github.com/example/repo/pull/53 --model " \
    "$case_dir/stderr" "direct-gate-name: a file name skipped the review command: $(cat "$case_dir/stderr")"

  # An attended override still needs the captain's word in its own flag.
  case_dir=$(make_direct_case direct-admin "$head")
  record_direct_review "$case_dir" "$head"
  run_direct_merge "$case_dir" https://github.com/example/repo/pull/47 -- --admin
  expect_code 1 "$RC" "direct-admin: --admin without --attended-override must be refused"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "direct-admin: gh pr merge ran"
  pass "fm-pr-merge keeps the head, check, and review guards for a direct session and names the review commands"
}

test_direct_session_leaves_task_prs_and_captain_calls_alone() {
  local case_dir head=d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3
  case_dir=$(make_direct_case direct-task-pr "$head")
  record_direct_review "$case_dir" "$head"
  printf 'pr=%s\n' https://github.com/example/repo/pull/48 >> "$case_dir/state/task-x1.meta"
  run_direct_merge "$case_dir" https://github.com/example/repo/pull/48
  expect_code 1 "$RC" "direct-task-pr: a PR a task records must be refused from a direct session"
  assert_grep 'firstmate task task-x1 records https://github.com/example/repo/pull/48' "$case_dir/stderr" \
    "direct-task-pr: the owning task was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "direct-task-pr: gh pr merge ran"

  # Letter case never hides a URL a task records: forges take any case.
  printf 'pr=%s\n' https://github.com/Example/Repo/pull/51 >> "$case_dir/state/task-x1.meta"
  run_direct_merge "$case_dir" https://github.com/example/repo/pull/51
  expect_code 1 "$RC" "direct-task-pr-case: a recorded PR spelled in other case must be refused"
  assert_grep 'firstmate task task-x1 records https://github.com/example/repo/pull/51' "$case_dir/stderr" \
    "direct-task-pr-case: the owning task was not named"

  # Run by its bare name from PATH in another directory, with no home or state
  # override, the link reads the state of the home it resolves to.
  mkdir -p "$case_dir/linked-home/state" "$case_dir/linkbin" "$case_dir/elsewhere"
  ln -s "$ROOT/bin" "$case_dir/linked-home/bin"
  ln -s "$case_dir/linked-home/bin/fm-pr-merge.sh" "$case_dir/linkbin/fm-pr-merge.sh"
  printf 'pr=%s\n' https://github.com/example/repo/pull/48 > "$case_dir/linked-home/state/task-x9.meta"
  set +e
  (cd "$case_dir/elsewhere" && env -u FM_ROOT_OVERRIDE -u FM_HOME -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE \
    HOME="$case_dir/user-home" PATH="$case_dir/linkbin:$PATH" \
    fm-pr-merge.sh https://github.com/example/repo/pull/48) > "$case_dir/stdout" 2> "$case_dir/stderr"
  RC=$?
  set -e
  expect_code 1 "$RC" "direct-path-link: the linked home's task PR must be refused"
  assert_grep 'firstmate task task-x9 records https://github.com/example/repo/pull/48' "$case_dir/stderr" \
    "direct-path-link: the link did not read its own home's state"

  # The task form never falls back to a direct merge when its task is unknown.
  run_direct_merge "$case_dir" task-unknown https://github.com/example/repo/pull/49
  expect_code 1 "$RC" "direct-no-fallback: an unknown task must still be refused"
  assert_grep 'task metadata is unavailable' "$case_dir/stderr" "direct-no-fallback: wrong refusal"

  # A one-way door is refused with the route to the captain, places no hold,
  # and merges on his explicit word.
  case_dir=$(make_direct_case direct-one-way "$head")
  record_direct_review "$case_dir" "$head"
  set_pr_body "$case_dir/github-view.json" body $'## Merge Danger\n\n**Door:** one-way\n\n**Blast Radius:** the live database'
  run_direct_merge "$case_dir" https://github.com/example/repo/pull/50
  expect_code 1 "$RC" "direct-one-way: a one-way door must be refused without the captain's word"
  assert_grep 'hand the merge call to firstmate with fleet-handoff' "$case_dir/stderr" "direct-one-way: no route to the captain"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "direct-one-way: gh pr merge ran"
  cmp -s "$case_dir/task-meta-before" "$case_dir/state/task-x1.meta" || fail "direct-one-way: a task was held"
  assert_grep "re-run with --one-way-approved --expected-head $head" "$case_dir/stderr" "direct-one-way: the refusal did not name the head to pin"
  # His word binds to a head: without the pin it merges nothing.
  run_direct_merge "$case_dir" https://github.com/example/repo/pull/50 --one-way-approved
  expect_code 1 "$RC" "direct-one-way-unpinned: --one-way-approved without --expected-head must be refused"
  assert_grep "needs --expected-head naming the head the captain approved" "$case_dir/stderr" "direct-one-way-unpinned: the refusal did not say why"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "direct-one-way-unpinned: gh pr merge ran"
  run_direct_merge "$case_dir" https://github.com/example/repo/pull/50 --one-way-approved --expected-head "$head"
  expect_code 0 "$RC" "direct-one-way-approved: the captain's word should merge it: $(cat "$case_dir/stderr")"
  assert_grep $'\tdirect\thttps://github.com/example/repo/pull/50\t' "$case_dir/state/one-way-door-merges.log" \
    "direct-one-way-approved: the one-way merge was not logged"
  pass "fm-pr-merge leaves a task's PR to its task, never falls back to a direct merge, and routes a direct one-way door to the captain"
}

# Direct landing (bin/fm-pr-merge.sh "Direct landing"): what a GitHub direct
# run says landed and how it goes live. It runs no sync and writes no record.

direct_merge_calls() {  # <case_dir>
  grep -c '^pr merge ' "$1/gh.log" || true
}

# One more check on the pull request, red, beside the green ones.
direct_add_red_check() {  # <case_dir> <name>
  local view
  view=$(jq -c --arg n "$2" '.statusCheckRollup += [{"__typename":"CheckRun","name":$n,"status":"COMPLETED","conclusion":"FAILURE"}]' "$1/github-view.json")
  printf '%s\n' "$view" > "$1/github-view.json"
}

# From here on GitHub reads the pull request as merged, so the live gates
# alone would refuse it as not open.
direct_forge_now_merged() {  # <case_dir>
  local view
  view=$(jq -c '.state = "MERGED"' "$1/github-view.json")
  printf '%s\n' "$view" > "$1/github-view.json"
  : > "$1/pr-merged"
}

test_direct_already_merged_pr_reports_what_landed() {
  local view case_dir head=d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4 url=https://github.com/example/repo/pull/60
  local commit=7777777777777777777777777777777777777777 other=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
  case_dir=$(make_direct_case direct-already-merged "$head")
  record_direct_review "$case_dir" "$head"
  set_pr_body "$case_dir/github-view.json" body $'## Merge Danger\n\n**Door:** one-way\n\n**Blast Radius:** the live database'
  printf '%s\n' "$commit" > "$case_dir/merge-commit"
  direct_forge_now_merged "$case_dir"
  run_direct_merge "$case_dir" "$url"
  expect_code 0 "$RC" "direct-already-merged: an already-merged PR should exit 0: $(cat "$case_dir/stderr")"
  [ "$(sed -n 1p "$case_dir/stdout")" = "merged: $url head $head merge $commit" ] \
    || fail "direct-already-merged: the first line did not say what landed: $(cat "$case_dir/stdout")"
  [ "$(direct_merge_calls "$case_dir")" = 0 ] || fail "direct-already-merged: the forge was asked to merge"
  assert_grep 'so this run submitted nothing, ran no landed-work check for it, and writes no one-way door log' "$case_dir/stderr" \
    "direct-already-merged: the run did not say which run checks the landed work and writes the one-way log"
  assert_no_grep 'undoes no commit' "$case_dir/stderr" "direct-already-merged: a landed-work check was reported as verified"
  assert_absent "$case_dir/state/one-way-door-merges.log" "direct-already-merged: a run that submitted nothing wrote the one-way log"
  assert_absent "$case_dir/state/direct-merges" "direct-already-merged: a merge record was written"
  cmp -s "$case_dir/task-meta-before" "$case_dir/state/task-x1.meta" || fail "direct-already-merged: a task's metadata changed"

  # The pinned head it merged at passes; any other head is refused, naming both.
  run_direct_merge "$case_dir" "$url" --expected-head "$head"
  expect_code 0 "$RC" "direct-already-merged-pinned: the head it merged at should pass: $(cat "$case_dir/stderr")"
  run_direct_merge "$case_dir" "$url" --expected-head "$other"
  expect_code 1 "$RC" "direct-already-merged-other-head: another expected head must be refused"
  assert_grep "error: $url is already merged at head $head, not at the --expected-head $other" "$case_dir/stderr" \
    "direct-already-merged-other-head: the refusal did not name both heads"
  assert_no_grep 'merged: ' "$case_dir/stdout" "direct-already-merged-other-head: a merged line was printed"
  assert_no_grep 'live: ' "$case_dir/stdout" "direct-already-merged-other-head: a live line was printed"

  # A URL a task records is still that task's, merged or not.
  printf 'pr=%s\n' "$url" >> "$case_dir/state/task-x1.meta"
  run_direct_merge "$case_dir" "$url"
  expect_code 1 "$RC" "direct-already-merged-task: a PR a task records must be refused"
  assert_grep "firstmate task task-x1 records $url" "$case_dir/stderr" "direct-already-merged-task: the owning task was not named"

  # A closed, unmerged pull request keeps the live gates' refusal.
  case_dir=$(make_direct_case direct-closed-unmerged "$head")
  record_direct_review "$case_dir" "$head"
  view=$(jq -c '.state = "CLOSED"' "$case_dir/github-view.json")
  printf '%s\n' "$view" > "$case_dir/github-view.json"
  run_direct_merge "$case_dir" "$url"
  expect_code 1 "$RC" "direct-closed-unmerged: a closed, unmerged PR must be refused"
  assert_no_grep 'merged: ' "$case_dir/stdout" "direct-closed-unmerged: a merged line was printed"
  [ "$(direct_merge_calls "$case_dir")" = 0 ] || fail "direct-closed-unmerged: the forge was asked to merge"
  pass "fm-pr-merge reports an already-merged GitHub PR from a direct session instead of refusing it, and refuses another expected head"
}

# The forge's read-back, not the merge command's exit, decides what a GitHub
# direct run reports.
test_direct_merge_reports_the_forge_read_back() {
  local case_dir head=d5d5d5d5d5d5d5d5d5d5d5d5d5d5d5d5d5d5d5d5 url=https://github.com/example/repo/pull/61
  local other=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee check failed
  # The command a run names for an outcome it cannot state only reads.
  check="gh pr view $url --json state,mergedAt,mergeCommit,headRefOid,autoMergeRequest"

  # gh pr merge fails, and the pull request reads back merged at the verified head.
  case_dir=$(make_direct_case direct-cli-failed-merged "$head")
  record_direct_review "$case_dir" "$head"
  printf '1\n' > "$case_dir/github-merge-rc"
  set_pr_body "$case_dir/github-view.json" body $'## Merge Danger\n\n**Door:** one-way\n\n**Blast Radius:** the live database'
  run_direct_merge "$case_dir" "$url" --one-way-approved --expected-head "$head"
  expect_code 0 "$RC" "direct-cli-failed-merged: a landed merge should exit 0 whatever the CLI said: $(cat "$case_dir/stderr")"
  assert_grep "merged: $url head $head merge 9999999999999999999999999999999999999999" "$case_dir/stdout" \
    "direct-cli-failed-merged: the landed merge was not reported"
  assert_grep $'\tdirect\t'"$url"$'\thead='"$head"$'\tthe live database' "$case_dir/state/one-way-door-merges.log" \
    "direct-cli-failed-merged: the one-way door merge was not logged"

  # It reads back merged at another head: someone else's merge, not this run's.
  case_dir=$(make_direct_case direct-cli-failed-other-head "$head")
  record_direct_review "$case_dir" "$head"
  printf '1\n' > "$case_dir/github-merge-rc"
  printf '%s\n' "$other" > "$case_dir/landed-head"
  run_direct_merge "$case_dir" "$url"
  expect_code 1 "$RC" "direct-cli-failed-other-head: another head's merge must be refused"
  assert_grep "error: $url merged at head $other, not at head $head, the one this run gated" "$case_dir/stderr" \
    "direct-cli-failed-other-head: the refusal did not name both heads"
  assert_no_grep 'merged: ' "$case_dir/stdout" "direct-cli-failed-other-head: another head's merge was reported as this run's"
  assert_no_grep 'verified: the merged commit' "$case_dir/stderr" \
    "direct-cli-failed-other-head: another head's merge was reported as checked"

  # gh pr merge exits 0 for a pull request someone else merged at another head:
  # refused before anything reads as verified, and nothing is logged for it.
  case_dir=$(make_direct_case direct-cli-ok-other-head "$head")
  record_direct_review "$case_dir" "$head"
  direct_add_red_check "$case_dir" lint
  set_pr_body "$case_dir/github-view.json" body $'## Merge Danger\n\n**Door:** one-way\n\n**Blast Radius:** the live database'
  printf '%s\n' "$other" > "$case_dir/landed-head"
  run_direct_merge "$case_dir" "$url" --one-way-approved --expected-head "$head" --allow-red lint
  expect_code 1 "$RC" "direct-cli-ok-other-head: another head's merge must be refused after a zero exit too"
  assert_absent "$case_dir/state/allow-red-waivers.log" "direct-cli-ok-other-head: a waiver was logged for a merge this run did not make"
  assert_grep "error: $url merged at head $other, not at head $head, the one this run gated" "$case_dir/stderr" \
    "direct-cli-ok-other-head: the refusal did not name both heads"
  assert_no_grep 'merged: ' "$case_dir/stdout" "direct-cli-ok-other-head: another head's merge was reported as this run's"
  assert_no_grep "verified: $url is merged" "$case_dir/stdout" "direct-cli-ok-other-head: another head's merge read as verified"
  assert_no_grep 'verified: the merged commit' "$case_dir/stderr" "direct-cli-ok-other-head: another head's merge was reported as checked"
  assert_absent "$case_dir/state/one-way-door-merges.log" "direct-cli-ok-other-head: another head's merge was logged as this run's one-way merge"

  # A waiver this run's own merge used is still logged, after the head check.
  case_dir=$(make_direct_case direct-waiver-logged "$head")
  record_direct_review "$case_dir" "$head"
  direct_add_red_check "$case_dir" lint
  run_direct_merge "$case_dir" "$url" --allow-red lint
  expect_code 0 "$RC" "direct-waiver-logged: a merge with a waived red check should land: $(cat "$case_dir/stderr")"
  assert_grep $'\tdirect\t'"$url"$'\thead='"$head"$'\tlint' "$case_dir/state/allow-red-waivers.log" \
    "direct-waiver-logged: the waiver of this run's own merge was not logged"

  # A merge that lands between the two reads is a merge, not a refusal.
  case_dir=$(make_direct_case direct-landed-between-reads "$head")
  record_direct_review "$case_dir" "$head"
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/pr-merged-after-merge"
  FM_TEST_GH_MERGE_STATE=open run_direct_merge "$case_dir" "$url" --attended-override -- --auto --squash
  expect_code 0 "$RC" "direct-landed-between-reads: a merge the second read shows should exit 0: $(cat "$case_dir/stderr")"
  assert_grep "merged: $url head $head merge " "$case_dir/stdout" "direct-landed-between-reads: the landed merge was not reported"

  # It reads back queued, after a failed command and after a successful one.
  case_dir=$(make_direct_case direct-cli-failed-queued "$head")
  record_direct_review "$case_dir" "$head"
  printf '1\n' > "$case_dir/github-merge-rc"
  write_github_outcome "$case_dir" OPEN false true main
  FM_TEST_GH_MERGE_STATE=open run_direct_merge "$case_dir" "$url"
  expect_code 0 "$RC" "direct-cli-failed-queued: a queued merge should exit 0 whatever the CLI said: $(cat "$case_dir/stderr")"
  [ "$(tail -n 1 "$case_dir/stdout")" = "queued: $url is in the merge queue at head $head, not merged yet; check it with: $check; once it merges, confirm that head with: --expected-head $head" ] \
    || fail "direct-cli-failed-queued: the last line did not say queued: $(tail -n 1 "$case_dir/stdout")"
  assert_no_grep 'merged: ' "$case_dir/stdout" "direct-cli-failed-queued: a queued merge was reported as merged"
  case_dir=$(make_direct_case direct-queued "$head")
  record_direct_review "$case_dir" "$head"
  write_github_outcome "$case_dir" OPEN false true main
  FM_TEST_GH_MERGE_STATE=open run_direct_merge "$case_dir" "$url"
  expect_code 0 "$RC" "direct-queued: a queued merge should exit 0: $(cat "$case_dir/stderr")"
  [ "$(tail -n 1 "$case_dir/stdout")" = "queued: $url is in the merge queue at head $head, not merged yet; check it with: $check; once it merges, confirm that head with: --expected-head $head" ] \
    || fail "direct-queued: the last line did not say queued: $(tail -n 1 "$case_dir/stdout")"
  assert_no_grep 'merged: ' "$case_dir/stdout" "direct-queued: a queued merge was reported as merged"
  assert_no_grep 'live: ' "$case_dir/stdout" "direct-queued: a queued merge printed a live line"
  # Once it has landed, running the direct form again reports it and submits nothing.
  direct_forge_now_merged "$case_dir"
  run_direct_merge "$case_dir" "$url" --expected-head "$head"
  expect_code 0 "$RC" "direct-queued: the confirming run should succeed: $(cat "$case_dir/stderr")"
  assert_grep "merged: $url head $head merge " "$case_dir/stdout" "direct-queued: the landed merge was not reported"
  [ "$(direct_merge_calls "$case_dir")" = 1 ] || fail "direct-queued: the confirming run asked the forge to merge again"

  # A caller's --auto with nothing landed is armed only when GitHub itself
  # reads an auto-merge request; without one the earlier refusal stands.
  case_dir=$(make_direct_case direct-auto-armed "$head")
  record_direct_review "$case_dir" "$head"
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/pr-auto-merge"
  FM_TEST_GH_MERGE_STATE=open run_direct_merge "$case_dir" "$url" --attended-override -- --auto --squash
  expect_code 0 "$RC" "direct-auto-armed: an armed auto-merge should exit 0: $(cat "$case_dir/stderr")"
  [ "$(tail -n 1 "$case_dir/stdout")" = "queued: $url has auto-merge armed at head $head, not merged yet; check it with: $check; once it merges, confirm that head with: --expected-head $head" ] \
    || fail "direct-auto-armed: the last line did not say armed: $(tail -n 1 "$case_dir/stdout")"
  assert_no_grep 'merged: ' "$case_dir/stdout" "direct-auto-armed: an armed merge was reported as merged"
  case_dir=$(make_direct_case direct-auto-not-armed "$head")
  record_direct_review "$case_dir" "$head"
  write_github_outcome "$case_dir" OPEN false false main
  FM_TEST_GH_MERGE_STATE=open run_direct_merge "$case_dir" "$url" --attended-override -- --auto --squash
  expect_code 1 "$RC" "direct-auto-not-armed: --auto with no auto-merge request on the forge must be refused"
  assert_no_grep 'queued: ' "$case_dir/stdout" "direct-auto-not-armed: an unarmed pull request was reported as queued"
  assert_grep "error: auto-merge was requested for $url and the merge command exited 0; GitHub reads no auto-merge request on it, and nothing is merged or in the merge queue" \
    "$case_dir/stderr" "direct-auto-not-armed: the refusal did not say what GitHub reads"
  assert_no_grep 'requested and armed' "$case_dir/stderr" "direct-auto-not-armed: the refusal said auto-merge was armed"

  # After a failed command the read-back decides too: an auto-merge request
  # GitHub holds is armed, and a merge the second read shows is a merge.
  case_dir=$(make_direct_case direct-cli-failed-auto-armed "$head")
  record_direct_review "$case_dir" "$head"
  printf '1\n' > "$case_dir/github-merge-rc"
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/pr-auto-merge"
  FM_TEST_GH_MERGE_STATE=open run_direct_merge "$case_dir" "$url" --attended-override -- --auto --squash
  expect_code 0 "$RC" "direct-cli-failed-auto-armed: an armed auto-merge should exit 0 whatever the CLI said: $(cat "$case_dir/stderr")"
  [ "$(tail -n 1 "$case_dir/stdout")" = "queued: $url has auto-merge armed at head $head, not merged yet; check it with: $check; once it merges, confirm that head with: --expected-head $head" ] \
    || fail "direct-cli-failed-auto-armed: the last line did not say armed: $(tail -n 1 "$case_dir/stdout")"
  case_dir=$(make_direct_case direct-cli-failed-landed-between-reads "$head")
  record_direct_review "$case_dir" "$head"
  printf '1\n' > "$case_dir/github-merge-rc"
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/pr-merged-after-merge"
  FM_TEST_GH_MERGE_STATE=open run_direct_merge "$case_dir" "$url"
  expect_code 0 "$RC" "direct-cli-failed-landed-between-reads: a merge the second read shows should exit 0: $(cat "$case_dir/stderr")"
  assert_grep "merged: $url head $head merge " "$case_dir/stdout" "direct-cli-failed-landed-between-reads: the landed merge was not reported"
  assert_grep 'reads back as state=MERGED, merged=true' "$case_dir/stderr" "direct-cli-failed-landed-between-reads: the read-back state was not the second read's"

  # Neither reader can say what happened: unknown, with the command to read it again.
  for failed in 0 1; do
    case_dir=$(make_direct_case "direct-outcome-unread-$failed" "$head")
    record_direct_review "$case_dir" "$head"
    add_gh_mock_outcome_read_fails "$case_dir"
    printf '%s\n' "$failed" > "$case_dir/github-merge-rc"
    FM_TEST_GH_MERGE_STATE=open run_direct_merge "$case_dir" "$url"
    [ "$RC" -ne 0 ] || fail "direct-outcome-unread-$failed: an unread outcome must exit nonzero"
    assert_grep "error: the outcome of merging $url is unknown, because the forge could not be read back; read it with: $check" \
      "$case_dir/stderr" "direct-outcome-unread-$failed: the run did not name a command that reads it"
    assert_no_grep 'merge poll' "$case_dir/stderr" "direct-outcome-unread-$failed: a direct run named a merge poll it never armed"
    assert_no_grep 'merged: ' "$case_dir/stdout" "direct-outcome-unread-$failed: an unread merge was reported as merged"
  done
  pass "fm-pr-merge reports a GitHub direct merge from the forge's read-back: merged, queued, armed, or unknown"
}

# The last word of a command line as a shell reads it.
direct_last_word() {
  while [ "$#" -gt 1 ]; do shift; done
  printf '%s\n' "${1:-}"
}

test_direct_merge_says_how_the_change_goes_live() {
  local case_dir head=d6d6d6d6d6d6d6d6d6d6d6d6d6d6d6d6d6d6d6d6 url=https://github.com/example/repo/pull/62 fork sync
  case_dir=$(make_direct_case direct-live "$head")
  record_direct_review "$case_dir" "$head"
  # The home's own checkout has the pull request's repository as its origin,
  # and projects/ holds: a clone of it, a clone of another repository, a clone
  # whose configured origin names it but is rewritten to a fork, and a plain
  # directory, which git would answer for with the home's origin.
  mkdir -p "$case_dir/home/projects/stray"
  git -C "$case_dir/home" init -q -b main
  git -C "$case_dir/home" remote add origin https://github.com/example/repo.git
  fm_git_init_commit "$case_dir/home/projects/svc"
  git -C "$case_dir/home/projects/svc" remote add origin git@github.com:Example/Repo.git
  fm_git_init_commit "$case_dir/home/projects/other"
  git -C "$case_dir/home/projects/other" remote add origin https://github.com/example/other.git
  fork="$case_dir/fork-origin.git"
  fm_git_init_commit "$case_dir/home/projects/forked"
  git -C "$case_dir/home/projects/forked" remote add origin https://github.com/example/repo.git
  git -C "$case_dir/home/projects/forked" config "url.file://$fork.insteadOf" https://github.com/example/repo.git
  [ "$(git -C "$case_dir/home/projects/forked" remote get-url origin)" = "file://$fork" ] \
    || fail "direct-live: the fork fixture's origin is not rewritten"
  [ "$(git -C "$case_dir/home/projects/stray" remote get-url origin)" = https://github.com/example/repo.git ] \
    || fail "direct-live: the stray directory does not resolve the enclosing home's origin"
  # A clone whose name needs quoting, and one whose default branch is not the
  # pull request's base branch.
  fm_git_init_commit "$case_dir/home/projects/my svc"
  git -C "$case_dir/home/projects/my svc" remote add origin https://github.com/example/repo
  fm_git_init_commit "$case_dir/home/projects/rel"
  git -C "$case_dir/home/projects/rel" branch -M develop
  git -C "$case_dir/home/projects/rel" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/develop
  # A clone with no origin/HEAD and another branch checked out still has main
  # as its default, as the sync reads it.
  git -C "$case_dir/home/projects/svc" checkout -q -b feature
  git -C "$case_dir/home/projects/rel" remote add origin https://github.com/example/repo.git
  sync=$(printf 'FM_HOME=%q %q' "$case_dir/home" "$ROOT/bin/fm-fleet-sync.sh")
  printf '600\n' > "$case_dir/home/config/fleet-sync-interval"
  printf 'svc %s touch ../svc-deployed\n' "$case_dir/home/projects/svc" > "$case_dir/home/config/live-checkouts"
  run_direct_merge "$case_dir" "$url"
  expect_code 0 "$RC" "direct-live: the merge should land: $(cat "$case_dir/stderr")"
  [ "$(grep -v '^verified: ' "$case_dir/stdout")" = "merged: $url head $head merge 9999999999999999999999999999999999999999
live: firstmate's scheduled sync, when its watcher is running, every 600s as configured, or now: $sync $(printf '%q' "$case_dir/home/projects/my svc")
live: firstmate's scheduled sync, when its watcher is running, every 600s as configured, or now: $sync $case_dir/home/projects/rel (note: $url merged into main, and a sync of this clone's default branch develop alone will not carry it)
live: firstmate's scheduled sync, when its watcher is running, every 600s as configured, or now: $sync $case_dir/home/projects/svc" ] \
    || fail "direct-live: the last lines did not say what landed and how it goes live: $(cat "$case_dir/stdout")"
  # The printed command is one a shell can run as it stands: its last word is
  # the clone's own directory, spaces and all.
  [ "$(eval "direct_last_word $(sed -n 's/^live: .* or now: //p' "$case_dir/stdout" | sed -n 1p)")" = "$case_dir/home/projects/my svc" ] \
    || fail "direct-live: the printed command does not name the clone's directory when read by a shell"
  assert_absent "$case_dir/svc-deployed" "direct-live: the merge ran a post-update command"
  assert_absent "$case_dir/state/live-checkouts" "direct-live: the merge ran a sync"

  # The scheduled sync is off: only the command applies.
  printf 'off\n' > "$case_dir/home/config/fleet-sync-interval"
  direct_forge_now_merged "$case_dir"
  run_direct_merge "$case_dir" "$url"
  expect_code 0 "$RC" "direct-live-off: the already-merged run should succeed: $(cat "$case_dir/stderr")"
  [ "$(tail -n 1 "$case_dir/stdout")" = "live: firstmate's scheduled sync is off, so only this command applies: $sync $case_dir/home/projects/svc" ] \
    || fail "direct-live-off: the last line did not say the scheduled sync is off: $(cat "$case_dir/stdout")"

  # No project is cloned from the repository.
  case_dir=$(make_direct_case direct-live-none "$head")
  record_direct_review "$case_dir" "$head"
  run_direct_merge "$case_dir" "$url"
  expect_code 0 "$RC" "direct-live-none: the merge should land: $(cat "$case_dir/stderr")"
  [ "$(tail -n 1 "$case_dir/stdout")" = "live: no project in this home is cloned from github.com/example/repo; nothing here activates it" ] \
    || fail "direct-live-none: the last line did not say nothing here activates it: $(cat "$case_dir/stdout")"
  pass "fm-pr-merge ends a GitHub direct merge with how the change goes live, for clone roots of the repository only, and runs nothing"
}

# config/direct-merge-sync: a direct merge syncs the projects it names at once.
make_direct_sync_case() {  # <name> <head> <post-update command>
  local case_dir work origin
  case_dir=$(make_direct_case "$1" "$2")
  record_direct_review "$case_dir" "$2"
  work="$case_dir/svc-work" origin="$case_dir/svc-origin.git"
  mkdir -p "$case_dir/home/projects"
  fm_git_init_commit "$work"
  git -C "$work" branch -M main
  git clone --quiet --bare "$work" "$origin"
  git clone --quiet "file://$origin" "$case_dir/home/projects/svc"
  git clone --quiet "file://$origin" "$case_dir/svc-live"
  # The clone reads as the pull request's repository and fetches the fixture.
  git -C "$case_dir/home/projects/svc" config remote.origin.url git@github.com:example/repo.git
  printf '#!/usr/bin/env bash\nexec git-upload-pack %q\n' "$origin" > "$case_dir/fake-ssh"
  chmod +x "$case_dir/fake-ssh"
  git -C "$case_dir/home/projects/svc" config core.sshCommand "$case_dir/fake-ssh"
  printf 'merged change\n' > "$work/merged.txt"
  git -C "$work" add merged.txt
  git -C "$work" commit -qm merged
  git -C "$work" push -q "file://$origin" main
  git -C "$work" rev-parse HEAD > "$case_dir/merge-commit"
  printf 'svc %s %s\n' "$case_dir/svc-live" "$3" > "$case_dir/home/config/live-checkouts"
  printf '# pilot\n\nsvc\n' > "$case_dir/home/config/direct-merge-sync"
  printf '%s\n' "$case_dir"
}

test_direct_merge_syncs_a_named_project() {
  local before case_dir commit log option head=d7d7d7d7d7d7d7d7d7d7d7d7d7d7d7d7d7d7d7d7 url=https://github.com/example/repo/pull/63
  case_dir=$(make_direct_sync_case direct-sync "$head" '')
  commit=$(cat "$case_dir/merge-commit")
  run_direct_merge "$case_dir" "$url"
  expect_code 0 "$RC" "direct-sync: the merge should land: $(cat "$case_dir/stderr")"
  [ "$(git -C "$case_dir/svc-live" rev-parse HEAD)" = "$commit" ] \
    || fail "direct-sync: the live checkout did not move: $(cat "$case_dir/stdout")"
  [ "$(tail -n 1 "$case_dir/stdout")" = "live check: svc live $case_dir/svc-live: holds $commit" ] \
    || fail "direct-sync: the last line does not prove the checkout: $(cat "$case_dir/stdout")"
  assert_grep "live: firstmate's scheduled sync" "$case_dir/stdout" "direct-sync: the command was not printed"
  # Repeating an interrupted run syncs again and merges nothing.
  git -C "$case_dir/svc-live" reset -q --hard HEAD~1
  direct_forge_now_merged "$case_dir"
  : > "$case_dir/gh.log"
  run_direct_merge "$case_dir" "$url"
  expect_code 0 "$RC" "direct-sync-again: the repeat should succeed: $(cat "$case_dir/stderr")"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" "direct-sync-again: the repeat merged"
  assert_grep "live check: svc live $case_dir/svc-live: holds $commit" "$case_dir/stdout" "direct-sync-again: no live check"

  # A held checkout is said plainly; the merge stands.
  case_dir=$(make_direct_sync_case direct-sync-dirty "$head" '')
  printf 'edit\n' > "$case_dir/svc-live/merged.txt"
  run_direct_merge "$case_dir" "$url"
  expect_code 0 "$RC" "direct-sync-dirty: the merge should land: $(cat "$case_dir/stderr")"
  assert_grep "live check: svc live $case_dir/svc-live: NOT LIVE: HEAD " "$case_dir/stdout" "direct-sync-dirty: read as live"
  [ "$(cat "$case_dir/svc-live/merged.txt")" = edit ] || fail "direct-sync-dirty: the live edit was lost"

  # A checkout with a post-update command is neither moved nor deployed.
  case_dir=$(make_direct_sync_case direct-sync-command "$head" 'touch ../ran')
  before=$(git -C "$case_dir/svc-live" rev-parse HEAD)
  run_direct_merge "$case_dir" "$url"
  expect_code 0 "$RC" "direct-sync-command: the merge should land: $(cat "$case_dir/stderr")"
  [ "$(git -C "$case_dir/svc-live" rev-parse HEAD)" = "$before" ] || fail "direct-sync-command: the checkout moved"
  assert_absent "$case_dir/ran" "direct-sync-command: a merge ran the post-update command"
  assert_grep "fm-fleet-sync.sh $case_dir/home/projects/svc" "$case_dir/stdout" "direct-sync-command: the owed command was not printed in full"
  assert_no_grep 'live check:' "$case_dir/stdout" "direct-sync-command: a declined project was checked"
  # Nor is it moved through a project clone that is the live checkout itself.
  mv "$case_dir/home/projects/svc" "$case_dir/svc-same"
  ln -s "$case_dir/svc-same" "$case_dir/home/projects/svc"
  printf 'svc %s lock=x touch ../ran\n' "$case_dir/svc-same" > "$case_dir/home/config/live-checkouts"
  before=$(git -C "$case_dir/svc-same" rev-parse HEAD)
  direct_forge_now_merged "$case_dir"
  run_direct_merge "$case_dir" "$url"
  expect_code 0 "$RC" "direct-sync-same: the repeat should succeed: $(cat "$case_dir/stderr")"
  [ "$(git -C "$case_dir/svc-same" rev-parse HEAD)" = "$before" ] || fail "direct-sync-same: the project pass moved the live checkout"
  # An option alone, or no entry, is declined too.
  printf 'svc %s capture=skills/:true\n' "$case_dir/svc-live" > "$case_dir/home/config/live-checkouts"
  run_direct_merge "$case_dir" "$url"
  assert_no_grep 'live: ran the sync' "$case_dir/stdout" "direct-sync-option: a capture entry was synced"
  assert_grep "live: firstmate's scheduled sync" "$case_dir/stdout" "direct-sync-option: the command was not printed"
  rm -f "$case_dir/home/config/live-checkouts"
  run_direct_merge "$case_dir" "$url"
  assert_no_grep 'live: ran the sync' "$case_dir/stdout" "direct-sync-no-entry: a project with no live checkout read as synced"

  # A plain directory inside a clone never answers with that clone's HEAD.
  case_dir=$(make_direct_sync_case direct-sync-nested "$head" '')
  mkdir -p "$case_dir/svc-work/nested"
  printf 'svc %s\n' "$case_dir/svc-work/nested" > "$case_dir/home/config/live-checkouts"
  run_direct_merge "$case_dir" "$url"
  assert_grep 'NOT LIVE: not the root of a clone' "$case_dir/stdout" "direct-sync-nested: a nested directory read as live"
  assert_grep "live: firstmate's scheduled sync" "$case_dir/stdout" "direct-sync-nested: an unproven checkout left out the command"

  # A slow sync is left to finish, and the merge returns naming its log.
  case_dir=$(make_direct_sync_case direct-sync-stalled "$head" '')
  commit=$(cat "$case_dir/merge-commit")
  printf '#!/usr/bin/env bash\nwhile [ ! -e %q ]; do sleep 0.2; done\nexec git-upload-pack %q\n' \
    "$case_dir/go" "$case_dir/svc-origin.git" > "$case_dir/fake-ssh"
  FM_DIRECT_SYNC_WAIT=2 run_direct_merge "$case_dir" "$url"
  expect_code 0 "$RC" "direct-sync-stalled: the merge should land: $(cat "$case_dir/stderr")"
  assert_grep 'live: the sync of svc is still running' "$case_dir/stdout" "direct-sync-stalled: the slow sync was not said"
  assert_grep "live: firstmate's scheduled sync" "$case_dir/stdout" "direct-sync-stalled: the command was not printed"
  touch "$case_dir/go"
  log=$(sed -n 's/.*live check lines appear in //p' "$case_dir/stdout")
  for _ in $(seq 60); do [ ! -s "$log.status" ] || break; sleep 0.5; done
  assert_grep "live check: svc live $case_dir/svc-live: holds $commit" "$log" "direct-sync-stalled: the sync did not finish by itself"
  rm -f "$log" "$log.status"

  # Losing the sync's log costs neither the command nor the exit status.
  case_dir=$(make_direct_sync_case direct-sync-lost-log "$head" '')
  mkdir -p "$case_dir/tmp"
  printf '#!/usr/bin/env bash\nrm -f %q/fm-direct-sync.*\nwhile [ ! -e %q ]; do sleep 0.2; done\nexit 1\n' \
    "$case_dir/tmp" "$case_dir/go" > "$case_dir/fake-ssh"
  TMPDIR="$case_dir/tmp" FM_DIRECT_SYNC_WAIT=2 run_direct_merge "$case_dir" "$url"
  touch "$case_dir/go"
  expect_code 0 "$RC" "direct-sync-lost-log: the merge should land: $(cat "$case_dir/stderr")"
  assert_grep "live: firstmate's scheduled sync" "$case_dir/stdout" "direct-sync-lost-log: the command was not printed"
  assert_grep 'live: the sync of svc is still running' "$case_dir/stdout" "direct-sync-lost-log: the running sync was not said"

  # An entry given a command or a lock during the fetch leaves the checkout be.
  for option in 'touch ../ran' 'lock=x'; do
    case_dir=$(make_direct_sync_case "direct-sync-changed-${option%%[ =]*}" "$head" '')
    before=$(git -C "$case_dir/svc-live" rev-parse HEAD)
    printf '#!/usr/bin/env bash\nwhile [ ! -e %q ]; do sleep 0.2; done\nexec git-upload-pack %q\n' \
      "$case_dir/go" "$case_dir/svc-origin.git" > "$case_dir/fake-ssh"
    FM_DIRECT_SYNC_WAIT=2 run_direct_merge "$case_dir" "$url"
    printf 'svc %s %s\n' "$case_dir/svc-live" "$option" > "$case_dir/home/config/live-checkouts"
    touch "$case_dir/go"
    log=$(sed -n 's/.*live check lines appear in //p' "$case_dir/stdout")
    for _ in $(seq 60); do [ ! -s "$log.status" ] || break; sleep 0.5; done
    assert_grep 'not synced: its entry is no longer just a project and a path' "$log" "direct-sync-changed: $option was not said"
    [ "$(git -C "$case_dir/svc-live" rev-parse HEAD)" = "$before" ] || fail "direct-sync-changed: $option: the checkout moved"
    assert_absent "$case_dir/ran" "direct-sync-changed: the added command ran"
    rm -f "$log" "$log.status"
  done

  # The same change inside the wait still leaves the command printed.
  case_dir=$(make_direct_sync_case direct-sync-changed-early "$head" '')
  printf '#!/usr/bin/env bash\nprintf "svc %%s lock=x\\n" %q > %q\nexec git-upload-pack %q\n' \
    "$case_dir/svc-live" "$case_dir/home/config/live-checkouts" "$case_dir/svc-origin.git" > "$case_dir/fake-ssh"
  run_direct_merge "$case_dir" "$url"
  assert_grep 'not synced: its entry is no longer just a project and a path' "$case_dir/stdout" "direct-sync-changed-early: the skip was not said"
  assert_grep "live: firstmate's scheduled sync" "$case_dir/stdout" "direct-sync-changed-early: the command was not printed"

  # The opt-in is read from the config directory the sync uses.
  case_dir=$(make_direct_sync_case direct-sync-override "$head" '')
  mkdir -p "$case_dir/other-config"
  cp "$case_dir/home/config/live-checkouts" "$case_dir/other-config/"
  FM_CONFIG_OVERRIDE="$case_dir/other-config" run_direct_merge "$case_dir" "$url"
  assert_no_grep 'live check:' "$case_dir/stdout" "direct-sync-override: the default config opted in another config's checkouts"

  # An unnamed project still only prints.
  case_dir=$(make_direct_sync_case direct-sync-unnamed "$head" '')
  printf 'svc-other\n' > "$case_dir/home/config/direct-merge-sync"
  run_direct_merge "$case_dir" "$url"
  assert_grep "live: firstmate's scheduled sync" "$case_dir/stdout" "direct-sync-unnamed: the command was not printed"
  assert_no_grep 'live check:' "$case_dir/stdout" "direct-sync-unnamed: an unnamed project was synced"
  pass "fm-pr-merge syncs and checks a project config/direct-merge-sync names after a direct merge"
}

# The task form, and a GitLab or Forgejo direct run, end as they did.
test_direct_landing_leaves_the_other_forms_alone() {
  local case_dir
  case_dir=$(merge_with_live_post_update task-form-unchanged 'touch ../svc-deployed')
  expect_code 0 "$(cat "$case_dir/rc")" "task-form-unchanged: a task's merge should succeed"
  [ "$(grep -c '^live: ' "$case_dir/stdout" || true)" = 0 ] || fail "task-form-unchanged: a task's merge printed a live line"
  assert_no_grep 'merged: https://github.com/example/repo/pull/66 head' "$case_dir/stdout" \
    "task-form-unchanged: a task's merge printed the direct merged line"
  assert_grep "post-merge: svc live $case_dir/svc-live: its post-update command already ran at" "$case_dir/stdout" \
    "task-form-unchanged: the task form lost its post-merge receipt"
  [ -e "$case_dir/svc-deployed" ] || fail "task-form-unchanged: the task form no longer syncs its project"
  # A merged PR a task records is still refused by the task form's own gates.
  direct_forge_now_merged "$case_dir"
  : > "$case_dir/gh.log"
  run_direct_merge "$case_dir" task-x1 https://github.com/example/repo/pull/66
  expect_code 1 "$RC" "task-form-unchanged: the task form must still refuse a merged PR"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" "task-form-unchanged: gh pr merge ran"

  case_dir=$(make_gitlab_case direct-gitlab-unchanged)
  run_direct_merge "$case_dir" "$MR_URL"
  expect_code 0 "$RC" "direct-gitlab-unchanged: a GitLab direct merge should land: $(cat "$case_dir/stderr")"
  [ "$(tail -n 1 "$case_dir/stdout")" = "merged: $MR_URL from a direct session; no firstmate task records it, so no outcome is reported to supervision and no live checkout is synced" ] \
    || fail "direct-gitlab-unchanged: the last line changed: $(cat "$case_dir/stdout")"
  # Armed for later, GitLab still exits 0 silently, as before.
  case_dir=$(make_gitlab_case direct-gitlab-armed-unchanged)
  : > "$case_dir/glab-stays-open"
  run_direct_merge "$case_dir" "$MR_URL"
  expect_code 0 "$RC" "direct-gitlab-armed-unchanged: an armed GitLab merge should exit 0: $(cat "$case_dir/stderr")"
  [ ! -s "$case_dir/stdout" ] || fail "direct-gitlab-armed-unchanged: the run printed something new: $(cat "$case_dir/stdout")"

  case_dir=$(make_forgejo_case direct-forgejo-unchanged)
  run_direct_merge "$case_dir" "$FJ_URL"
  expect_code 0 "$RC" "direct-forgejo-unchanged: a Forgejo direct merge should land: $(cat "$case_dir/stderr")"
  [ "$(tail -n 1 "$case_dir/stdout")" = "merged: $FJ_URL from a direct session; no firstmate task records it, so no outcome is reported to supervision and no live checkout is synced" ] \
    || fail "direct-forgejo-unchanged: the last line changed: $(cat "$case_dir/stdout")"
  pass "fm-pr-merge leaves the task form and a GitLab or Forgejo direct run as they were"
}

test_verified_merge_records_pr_and_head() {
  local case_dir rc
  case_dir=$(make_case records-before-merge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" deadbeefcafefeed0000000000000000deadbeef
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "records-before-merge: fm-pr-merge should succeed"
  assert_grep 'pr=https://github.com/example/repo/pull/9' "$case_dir/state/task-x1.meta" \
    "records-before-merge: pr= was not recorded"
  assert_grep 'pr_head=deadbeefcafefeed0000000000000000deadbeef' "$case_dir/state/task-x1.meta" \
    "records-before-merge: pr_head= was not recorded"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  pass "fm-pr-merge records pr= and pr_head= for a verified GitHub merge"
}

# A captain ruling dated after the task's recorded approval is listed when the
# ready PR is registered by hand and again as a note at merge time, and the
# merge still lands: the listing is advisory (bin/fm-later-rulings.sh).
test_later_rulings_are_listed_without_blocking_the_merge() {
  local case_dir rc
  command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found (later rulings)"; return 0; }
  case_dir=$(make_case later-rulings)
  add_gh_mocks "$case_dir" 7070707070707070707070707070707070707070
  : > "$case_dir/gh-axi.log"
  printf '%s\n' 'Arjun 2026-11-20 on the board: ship the drafted line.' > "$case_dir/answer.txt"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" PATH="$case_dir/fakebin:$PATH" \
    "$ROOT/bin/fm-captain-hold.sh" hold task-x1 --title "Land the drafted line" \
    --reason "approve the drafted line" --kind reversible --batch board:task-x1 >/dev/null 2>&1 \
    || fail "later-rulings: could not hold the task"
  # The answer is recorded two days after the date his words carry, so the
  # record's Resolved at stamp, not the prose date, dates the approval.
  FM_CAPTAIN_HOLD_NOW=2026-11-22T12:00:00Z \
    FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" PATH="$case_dir/fakebin:$PATH" \
    "$ROOT/bin/fm-captain-hold.sh" answer task-x1 --decision-file "$case_dir/answer.txt" --release \
    >/dev/null 2>&1 || fail "later-rulings: could not release the task"
  printf '%s\n' '# Captain' '' \
    '- Old rule (Arjun 2026-11-01): ship drafts as approved.' \
    '- Codex is the reviewer only (Arjun 2026-11-21): drop the second-builder role.' \
    '- Reviews stay short (Arjun 2026-11-23): one page at most.' \
    > "$case_dir/home/data/captain.md"

  set +e
  PR_MERGE="$ROOT/bin/fm-pr-check.sh" run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/71 \
    > "$case_dir/check-stdout" 2> "$case_dir/check-stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "later-rulings: registration should succeed: $(cat "$case_dir/check-stderr")"
  assert_grep 'later-rulings: task-x1 was approved 2026-11-22 (the earliest captain decision on its backlog row, recorded at 2026-11-22T12:00:00Z); 1 captain ruling' "$case_dir/check-stderr" \
    "later-rulings: registration did not date the approval from its Resolved at stamp"
  assert_grep 'data/captain.md:5 2026-11-23 - Reviews stay short' "$case_dir/check-stderr" \
    "later-rulings: registration did not name the ruling"
  assert_no_regex 'Old rule|Codex is the reviewer only' "$case_dir/check-stderr" \
    "later-rulings: a ruling dated before the stamped approval was listed"
  assert_no_grep 'later-rulings' "$case_dir/check-stdout" "later-rulings: the listing reached stdout"

  # A record written before the stamp existed carries no Resolved at line, so
  # the merge falls back to the first date of the captain's words.
  printf '%s\n' 'Resolution recorded by fm-captain-hold.' 'Decision digest: legacy' \
    'Resolution mode: released' '' 'Captain decision:' \
    'Arjun 2026-11-20 on the board: ship the drafted line.' > "$case_dir/legacy-body.txt"
  (cd "$case_dir/home" && tasks-axi update task-x1 --body-file "$case_dir/legacy-body.txt") >/dev/null 2>&1 \
    || fail "later-rulings: could not write the legacy resolution record"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/71 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "later-rulings: the merge should still succeed: $(cat "$case_dir/stderr")"
  assert_grep 'note: later-rulings: task-x1 was approved 2026-11-20 (the earliest captain decision on its backlog row); 2 captain ruling' "$case_dir/stderr" \
    "later-rulings: the merge did not fall back to the prose date of an unstamped record"
  assert_grep 'note:   data/captain.md:4 2026-11-21' "$case_dir/stderr" \
    "later-rulings: the merge note did not name the ruling"
  assert_logged_gh_merge "$case_dir" 71 example/repo --squash
  pass "a ruling dated after the recorded approval is listed at registration and noted at merge, dated by the Resolved at stamp or, without one, the prose date, and the merge still lands"
}

# A task's home patch (bin/fm-home-patch.sh, audit a1-61) prints as note: lines
# before the forge merge and is applied once an attended merge lands; a failed
# merge, an away merge and a companion PR leave it unapplied.
write_home_patch_fixture() {  # <case_dir>
  local home="$1/home"
  printf '%s\n' 'old learning' > "$home/data/learnings.md"
  printf '%s\n' 'new learning' > "$1/learnings.edit"
  FM_HOME="$home" bash "$ROOT/bin/fm-home-patch.sh" add task-x1 data/learnings.md "$1/learnings.edit" >/dev/null 2>&1 \
    || fail "home-patch: could not write the fixture patch"
}

test_home_patch_is_noted_then_applied_after_an_attended_merge() {
  local case_dir rc
  case_dir=$(make_case home-patch-attended)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" abababababababababababababababababababab
  write_home_patch_fixture "$case_dir"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/961 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "home-patch-attended: the merge should succeed: $(cat "$case_dir/stderr")"
  assert_grep 'note: +new learning' "$case_dir/stderr" "home-patch-attended: the diff was not noted"
  assert_grep 'note: home-patch: task-x1: applies cleanly' "$case_dir/stderr" \
    "home-patch-attended: the note carried no verdict"
  assert_grep 'home-patch: task-x1: applied to data/learnings.md' "$case_dir/stdout" \
    "home-patch-attended: the merge did not apply the patch"
  grep -qx 'new learning' "$case_dir/home/data/learnings.md" || fail "home-patch-attended: the home file was not patched"
  grep -q '^digest=' "$case_dir/home/data/task-x1/home-patch.shown" \
    || fail "home-patch-attended: the attended merge did not record the digest it showed"
  assert_logged_gh_merge "$case_dir" 961 example/repo --squash
  pass "an attended merge notes the home patch before the forge and applies it after"
}

test_home_patch_waits_on_a_failed_away_or_companion_merge() {
  local case_dir rc url=https://github.com/example/repo/pull/962
  case_dir=$(make_case home-patch-failed)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  write_home_patch_fixture "$case_dir"
  set +e
  run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "home-patch-failed: the merge should fail"
  grep -qx 'old learning' "$case_dir/home/data/learnings.md" || fail "home-patch-failed: a failed merge applied the patch"

  case_dir=$(make_case home-patch-away)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" acacacacacacacacacacacacacacacacacacacac
  printf '\nyolo=on\n' >> "$case_dir/state/task-x1.meta"
  write_away_record "$case_dir"
  write_home_patch_fixture "$case_dir"
  run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "home-patch-away: the away merge should succeed: $(cat "$case_dir/stderr")"
  assert_grep "actionable: merged $url under away authority, so its home patch data/task-x1/home-patch.md stays unapplied" \
    "$case_dir/stderr" "home-patch-away: no actionable line named the pending patch"
  grep -qx 'old learning' "$case_dir/home/data/learnings.md" || fail "home-patch-away: an away merge applied the patch"
  [ ! -e "$case_dir/home/data/task-x1/home-patch.shown" ] \
    || fail "home-patch-away: an away merge recorded a digest nobody reviewed"

  case_dir=$(make_case home-patch-companion)
  mkdir -p "$case_dir/wt"
  fm_git_init_commit "$case_dir/jobs-wt"
  printf '%s\n' "pr=$url" "also=jobs" "also_worktree_jobs=$case_dir/jobs-wt" \
    "also_project_jobs=$case_dir/jobs" "also_pr_jobs=https://github.com/example/jobs/pull/967" >> "$case_dir/state/task-x1.meta"
  add_gh_mocks "$case_dir" adadadadadadadadadadadadadadadadadadadad
  write_home_patch_fixture "$case_dir"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/jobs/pull/967 > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "home-patch-companion: the companion merge should succeed: $(cat "$case_dir/stderr")"
  assert_no_grep 'home-patch: task-x1' "$case_dir/stderr" "home-patch-companion: a companion merge noted the task's patch"
  grep -qx 'old learning' "$case_dir/home/data/learnings.md" || fail "home-patch-companion: a companion merge applied the patch"
  pass "a failed, away or companion merge leaves the home patch unapplied"
}

# A companion PR recorded on the task (fm-pr-check.sh --also) merges under the
# same gates without rebinding the task's own PR or reporting the task landed,
# while any other unrecorded PR stays refused as before.
test_recorded_companion_pr_merges_without_rebinding_the_task() {
  local case_dir rc main_url='https://github.com/example/repo/pull/9'
  local companion_url='https://github.com/example/jobs/pull/7'
  case_dir=$(make_case companion-merge)
  mkdir -p "$case_dir/wt"
  fm_git_init_commit "$case_dir/jobs-wt"
  printf '%s\n' "pr=$main_url" "also=jobs" "also_worktree_jobs=$case_dir/jobs-wt" \
    "also_project_jobs=$case_dir/jobs" "also_pr_jobs=$companion_url" >> "$case_dir/state/task-x1.meta"
  add_gh_mocks "$case_dir" 7777777777777777777777777777777777777777
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 "$companion_url" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "companion-merge: a recorded companion PR should merge: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 7 example/jobs --squash
  assert_grep "pr=$main_url" "$case_dir/state/task-x1.meta" "companion-merge: the task's own PR was rebound"
  assert_grep "also_pr_jobs=$companion_url" "$case_dir/state/task-x1.meta" \
    "companion-merge: the companion PR record was lost"
  assert_grep "merged: companion jobs PR $companion_url" "$case_dir/stdout" \
    "companion-merge: the merge did not say it landed only the companion"
  assert_absent "$case_dir/state/task-x1.merge-authority" \
    "companion-merge: a companion merge persisted the task's merge authority"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/other/pull/3 \
    > "$case_dir/stdout2" 2> "$case_dir/stderr2"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "companion-merge: an unrecorded PR merged against the task"
  assert_grep "is bound to $main_url" "$case_dir/stderr2" \
    "companion-merge: the unrecorded PR refusal changed"
  pass "fm-pr-merge merges a recorded companion PR without rebinding the task or reporting it landed"
}

# The forge call is the point of no return: once gh-axi has merged, nothing this
# script does afterwards can un-merge it. Proving pr= is already in the task's
# meta at that moment is what makes a later failure unable to lose the merge.
test_pr_metadata_is_recorded_before_the_forge_call() {
  local case_dir rc
  case_dir=$(make_case records-ahead-of-forge-call)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 5151515151515151515151515151515151515151
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/meta-at-merge"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/62 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "records-ahead-of-forge-call: fm-pr-merge should succeed"
  assert_logged_gh_merge "$case_dir" 62 example/repo --squash
  assert_grep 'pr=https://github.com/example/repo/pull/62' "$case_dir/meta-at-merge" \
    "records-ahead-of-forge-call: the merge ran before pr= was recorded"
  pass "fm-pr-merge records pr= before the forge call can land the merge"
}

test_merge_failure_propagates_after_recording() {
  local case_dir rc
  case_dir=$(make_case merge-fails)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/13 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "merge-fails: fm-pr-merge should propagate the gh-axi merge failure"
  assert_grep 'pr=https://github.com/example/repo/pull/13' "$case_dir/state/task-x1.meta" \
    "merge-fails: pr= should already be recorded even though the merge itself failed"
  pass "fm-pr-merge propagates a real merge failure without silently succeeding"
}

test_github_merged_outcome_is_verified() {
  local case_dir rc
  case_dir=$(make_case github-verified-merged)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 1010101010101010101010101010101010101010
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "github-verified-merged: a merged PR should succeed"
  assert_grep 'verified: https://github.com/example/repo/pull/51 is merged' \
    "$case_dir/stdout" "github-verified-merged: success was not reported as verified"
  assert_grep 'api graphql' "$case_dir/gh.log" \
    "github-verified-merged: the PR outcome was not read back after merging"
  pass "fm-pr-merge verifies a genuinely merged GitHub pull request"
}

# A confirmed merge brings the task's project clone current at once, so a merged
# change goes live without a separate fleet-sync step; a refused merge does not.
test_github_verified_merge_fast_forwards_the_project() {
  local case_dir rc work origin
  case_dir=$(make_case github-merge-syncs-project)
  mkdir -p "$case_dir/wt"
  work="$case_dir/project-work"
  origin="$case_dir/project-origin.git"
  fm_git_init_commit "$work"
  git -C "$work" branch -M main
  git clone --quiet --bare "$work" "$origin"
  git clone --quiet "file://$origin" "$case_dir/project"
  printf 'merged change\n' > "$work/merged.txt"
  git -C "$work" add merged.txt
  git -C "$work" commit -qm merged
  git -C "$work" push -q "file://$origin" main
  add_gh_mocks "$case_dir" 6464646464646464646464646464646464646464
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/64 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "github-merge-syncs-project: a merged PR should succeed"
  assert_grep "$case_dir/project: synced" "$case_dir/stdout" \
    "github-merge-syncs-project: the merge did not report the project sync"
  [ "$(git -C "$case_dir/project" rev-parse HEAD)" = "$(git -C "$work" rev-parse HEAD)" ] \
    || fail "github-merge-syncs-project: the project clone was not fast-forwarded to the merged main"
  assert_no_grep 'post-merge:' "$case_dir/stdout" \
    "github-merge-syncs-project: a merge with no live post-update run claimed a deploy ran"
  pass "fm-pr-merge fast-forwards the task's project clone after a confirmed merge"
}

# merge_with_live_post_update <case-name> <post-update command>: a merged PR
# whose project "svc" has a live checkout one commit behind origin, running the
# given post-update command. Prints the case dir; its stdout, stderr and rc
# files hold the merge's output and exit.
merge_with_live_post_update() {
  local case_dir work origin rc
  case_dir=$(make_case "$1")
  mkdir -p "$case_dir/wt" "$case_dir/home/projects"
  work="$case_dir/svc-work"
  origin="$case_dir/svc-origin.git"
  fm_git_init_commit "$work"
  git -C "$work" branch -M main
  git clone --quiet --bare "$work" "$origin"
  git clone --quiet "file://$origin" "$case_dir/home/projects/svc"
  git clone --quiet "file://$origin" "$case_dir/svc-live"
  printf 'merged change\n' > "$work/merged.txt"
  git -C "$work" add merged.txt
  git -C "$work" commit -qm merged
  git -C "$work" push -q "file://$origin" main
  sed -i.bak "s|^project=.*|project=$case_dir/home/projects/svc|" "$case_dir/state/task-x1.meta"
  rm -f "$case_dir/state/task-x1.meta.bak"
  printf 'svc %s %s\n' "$case_dir/svc-live" "$2" > "$case_dir/home/config/live-checkouts"
  add_gh_mocks "$case_dir" 6565656565656565656565656565656565656565
  : > "$case_dir/gh-axi.log"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/66 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  printf '%s\n' "$rc" > "$case_dir/rc"
  printf '%s\n' "$case_dir"
}

# A live checkout's post-update command is the deploy, and it may restart a
# service itself while it prints a "restart needed" verdict. The merge must say
# the deploy already ran, so the steer that resumes the worker asks only for
# read-only checks and never passes the verdict on as a restart still owed.
test_merge_says_a_live_post_update_already_ran() {
  local case_dir live
  case_dir=$(merge_with_live_post_update github-merge-live-post-update \
    'echo gateway_restart=needed reasons=config.yaml')
  live="$case_dir/svc-live"
  expect_code 0 "$(cat "$case_dir/rc")" "github-merge-live-post-update: a merged PR should succeed"
  assert_grep "svc live $live: post-update command ran at" "$case_dir/stdout" \
    "github-merge-live-post-update: the live checkout's post-update command did not run"
  assert_grep "gateway_restart=needed" "$case_dir/stderr" \
    "github-merge-live-post-update: the fixture's verdict line did not reach the output"
  assert_grep "post-merge: svc live $live: its post-update command already ran at $(git -C "$live" rev-parse --short HEAD), so the deploy and any restart it makes are done" \
    "$case_dir/stdout" \
    "github-merge-live-post-update: the merge did not say the live deploy already ran"
  assert_grep "asks only for read-only checks of this live checkout, never a redeploy or a service restart" \
    "$case_dir/stdout" \
    "github-merge-live-post-update: the merge did not limit the worker to read-only checks"
  pass "fm-pr-merge says a live checkout's post-update deploy already ran, so the worker only verifies"
}

# A failed post-update command reports STUCK with its last output lines; a
# success line quoted in that output must not read as a deploy that ran.
test_merge_gives_no_receipt_for_a_failed_post_update() {
  local case_dir
  # shellcheck disable=SC2016 # $PWD expands in the post-update command's own shell
  case_dir=$(merge_with_live_post_update github-merge-live-post-update-fails \
    'echo "svc live $PWD: post-update command ran at abc1234"; exit 1')
  expect_code 0 "$(cat "$case_dir/rc")" "github-merge-live-post-update-fails: a merged PR should succeed"
  assert_grep "needs attention; last output: svc live $case_dir/svc-live: post-update command ran at abc1234" "$case_dir/stdout" \
    "github-merge-live-post-update-fails: the STUCK line did not quote the command's output"
  assert_no_grep 'post-merge:' "$case_dir/stdout" \
    "github-merge-live-post-update-fails: a failed post-update command was reported as a deploy that ran"
  pass "fm-pr-merge gives no post-merge receipt for a failed post-update command"
}

test_failed_merge_does_not_sync_the_project() {
  local case_dir rc
  case_dir=$(make_case merge-fails-no-sync)
  mkdir -p "$case_dir/wt" "$case_dir/project"
  add_gh_mocks_merge_fails "$case_dir"
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/65 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "merge-fails-no-sync: the failed merge should still fail"
  assert_no_grep "$case_dir/project" "$case_dir/stdout" \
    "merge-fails-no-sync: a failed merge must not run the project sync"
  pass "fm-pr-merge runs no project sync when the merge did not land"
}

test_github_verified_merge_requires_poll_recording() {
  local case_dir rc
  case_dir=$(make_case github-poll-recording-fails)
  add_gh_mocks "$case_dir" 1111111111111111111111111111111111111111
  add_failing_poll_publish_mv "$case_dir"
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/55 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-poll-recording-fails: poll setup failure should fail the merge wrapper"
  assert_grep 'error: could not publish PR poll' "$case_dir/stderr" \
    "github-poll-recording-fails: poll setup failure was not reported"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-poll-recording-fails: failed poll setup was reported as a verified merge"
  assert_grep 'pr=https://github.com/example/repo/pull/55' "$case_dir/state/task-x1.meta" \
    "github-poll-recording-fails: metadata was not retained for the attempted merge"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "github-poll-recording-fails: the failed poll setup left a runnable poll"
  pass "fm-pr-merge refuses to claim a merge when poll recording fails"
}

test_github_open_unqueued_outcome_refuses() {
  local case_dir rc
  case_dir=$(make_case github-open-unqueued)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2020202020202020202020202020202020202020
  write_github_outcome "$case_dir" OPEN false false master
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/52 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-open-unqueued: an unproved merge must fail"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-open-unqueued: refusal did not name the concrete observed state"
  assert_grep 'pr=https://github.com/example/repo/pull/52' "$case_dir/state/task-x1.meta" \
    "github-open-unqueued: the attempted merge lost its PR reference"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-open-unqueued: the attempted merge did not leave its poll armed"
  pass "fm-pr-merge refuses a GitHub merge call that leaves the PR open and unqueued"
}

# GitHub reports mergeable=UNKNOWN for a short while after a push or a base
# branch change while it recomputes mergeability. When that is the only
# failing condition, the gate re-reads and re-checks every live condition on
# a bounded retry instead of refusing a pull request that is simply pending.
test_github_mergeable_unknown_retries_then_succeeds() {
  local case_dir rc head
  head=4242424242424242424242424242424242424242
  case_dir=$(make_case github-mergeable-unknown-then-mergeable)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf '%s\n' UNKNOWN MERGEABLE > "$case_dir/mergeable-sequence"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  FM_TEST_GH_MERGEABLE_SEQUENCE="$case_dir/mergeable-sequence" \
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/83 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "github-mergeable-unknown-then-mergeable: a merge should succeed once mergeable resolves"
  [ "$(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")" -eq 2 ] \
    || fail "github-mergeable-unknown-then-mergeable: expected exactly 2 mergeable reads, got $(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")"
  assert_logged_gh_merge "$case_dir" 83 example/repo --squash
  [ "$(grep -c '^pr merge ' "$case_dir/gh.log")" -eq 1 ] \
    || fail "github-mergeable-unknown-then-mergeable: the wrapper attempted more than one merge"
  assert_grep 'pr=https://github.com/example/repo/pull/83' "$case_dir/state/task-x1.meta" \
    "github-mergeable-unknown-then-mergeable: pr= was not recorded"
  pass "fm-pr-merge retries a bounded number of times when mergeable is UNKNOWN and merges once it resolves"
}

# GitHub sometimes refuses a merge of a pull request that reads CLEAN, for a
# moment such as a base branch that just moved; the same command a few seconds
# later lands. The merge path re-reads the pull request and retries only while
# it is still open and CLEAN at the head this run verified, and a pull request
# that is not CLEAN keeps its immediate refusal.
test_github_transient_refusal_of_a_clean_pr_is_retried() {
  local case_dir rc head url
  head=4343434343434343434343434343434343434343
  url=https://github.com/example/repo/pull/84
  case_dir=$(make_case github-transient-refusal-clean)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_outcome "$case_dir" OPEN false false main
  printf '%s\n' state=MERGED merged=true queued=false base=main > "$case_dir/github-outcome-after-merge"
  printf '%s\n' 'GraphQL: Base branch was modified. Review and try the merge again. (mergePullRequest)' \
    > "$case_dir/github-merge-fails-once"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "github-transient-refusal-clean: a CLEAN pull request refused once must land on the retry: $(cat "$case_dir/stderr")"
  [ "$(grep -c '^pr merge ' "$case_dir/gh.log")" -eq 2 ] \
    || fail "github-transient-refusal-clean: expected exactly 2 merge attempts, got $(grep -c '^pr merge ' "$case_dir/gh.log")"
  assert_grep "verified: $url is merged" "$case_dir/stdout" \
    "github-transient-refusal-clean: the landed retry was not verified"
  assert_no_grep 'GitHub merge outcome was not successful' "$case_dir/stderr" \
    "github-transient-refusal-clean: a landed merge was reported unmerged"

  case_dir=$(make_case github-refusal-waiver)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_outcome "$case_dir" OPEN false false main
  printf '%s\n' state=MERGED merged=true queued=false base=main > "$case_dir/github-outcome-after-merge"
  echo "first attempt refused" > "$case_dir/github-merge-fails-once"
  write_github_pr_files "$case_dir" bin/tool.sh
  record_direct_review "$case_dir" "$head"
  mv "$case_dir/github-pr-comments.json" "$case_dir/github-retry-comments"
  clear_github_pr_review "$case_dir"
  rc=0
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 "$url" --waive-review "test only" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "review arrived during retry: $(cat "$case_dir/stderr")"
  assert_grep 'waived:' "$case_dir/stderr" "first attempt did not need the waiver"
  assert_grep 'was not needed' "$case_dir/stderr" "retry ignored new record"
  [ ! -e "$case_dir/state/code-review-waivers.log" ] || fail "logged unused waiver from refused attempt"

  case_dir=$(make_case github-refusal-retargeted)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_outcome "$case_dir" OPEN false false main
  echo "base moved" > "$case_dir/github-merge-fails-once"
  jq '.baseRefName = "release"' "$case_dir/github-view.json" > "$case_dir/github-retry-view"
  rc=0
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "github-refusal-retargeted: cannot reuse verification on another target"
  [ "$(grep -c '^pr merge ' "$case_dir/gh.log")" -eq 1 ] || fail "retried after target changed"

  awk '/issues\/.*comments/ { review=NR } /state,mergeStateStatus,headRefOid,baseRefName/ { final=NR }
       END { exit !(review && final > review) }' "$case_dir/gh.log" || fail "retry did not recheck refs after review"

  case_dir=$(make_case github-refusal-not-clean)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  sed -i.bak 's/"mergeStateStatus":"CLEAN"/"mergeStateStatus":"BLOCKED"/' "$case_dir/github-view.json"
  write_github_outcome "$case_dir" OPEN false false main
  printf '%s\n' 'Pull request is not mergeable: the base branch policy prohibits the merge.' \
    > "$case_dir/github-merge-fails-once"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"
  set +e
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-refusal-not-clean: a refused pull request that is not CLEAN must stay refused"
  [ "$(grep -c '^pr merge ' "$case_dir/gh.log")" -eq 1 ] \
    || fail "github-refusal-not-clean: a pull request that is not CLEAN was retried"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-refusal-not-clean: the refusal lost its observed state"
  pass "fm-pr-merge retries a GitHub refusal only while the pull request is still open and CLEAN at the verified head"
}

# Every attempt still reads mergeable=UNKNOWN: the bound is spent and the gate
# reports mergeability as still pending rather than calling the pull request
# unmergeable, never attempting a merge on an unresolved read.
test_github_mergeable_unknown_exhausts_bound_and_reports_pending() {
  local case_dir rc head
  head=4343434343434343434343434343434343434343
  case_dir=$(make_case github-mergeable-unknown-exhausted)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf '%s\n' UNKNOWN > "$case_dir/mergeable-sequence"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  FM_TEST_GH_MERGEABLE_SEQUENCE="$case_dir/mergeable-sequence" \
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/84 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-mergeable-unknown-exhausted: a mergeable read that never resolves must still fail"
  [ "$(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")" -eq 5 ] \
    || fail "github-mergeable-unknown-exhausted: expected exactly 5 bounded mergeable reads, got $(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-mergeable-unknown-exhausted: a merge was attempted while mergeable never resolved"
  assert_grep "mergeability for https://github.com/example/repo/pull/84 is still being computed by GitHub; retry shortly" \
    "$case_dir/stderr" \
    "github-mergeable-unknown-exhausted: the exhausted retry did not report mergeability as still pending"
  pass "fm-pr-merge reports mergeability still pending after its bounded UNKNOWN retry is spent"
}

# A check that turns red between two UNKNOWN reads must refuse on the re-check:
# the retry re-reads every live condition, not only mergeable.
test_github_mergeable_unknown_retry_rechecks_checks() {
  local case_dir rc head
  head=4545454545454545454545454545454545454545
  case_dir=$(make_case github-mergeable-unknown-check-turns-red)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf '%s\n' UNKNOWN 'UNKNOWN FAILURE' > "$case_dir/mergeable-sequence"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  FM_TEST_GH_MERGEABLE_SEQUENCE="$case_dir/mergeable-sequence" \
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/86 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-mergeable-unknown-check-turns-red: a check that turned red must refuse"
  [ "$(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")" -eq 2 ] \
    || fail "github-mergeable-unknown-check-turns-red: expected exactly 2 reads, got $(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")"
  assert_grep "check 'ci' is not green" "$case_dir/stderr" \
    "github-mergeable-unknown-check-turns-red: the re-check did not refuse the red check"
  assert_no_grep 'still being computed' "$case_dir/stderr" \
    "github-mergeable-unknown-check-turns-red: a red check was reported as mergeability pending"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-mergeable-unknown-check-turns-red: gh pr merge ran after a check turned red"
  pass "fm-pr-merge refuses on the UNKNOWN re-check when a check turned red between reads"
}

# A real conflict (mergeable=CONFLICTING) is a different condition from GitHub
# still computing mergeability, and must refuse immediately like every other
# refusal, never retried.
test_github_mergeable_conflicting_is_not_retried() {
  local case_dir rc head
  head=4444444444444444444444444444444444444444
  case_dir=$(make_case github-mergeable-conflicting)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  jq -c '.mergeable = "CONFLICTING"' "$case_dir/github-view.json" > "$case_dir/github-view.tmp"
  mv "$case_dir/github-view.tmp" "$case_dir/github-view.json"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/85 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-mergeable-conflicting: a genuine conflict must refuse"
  [ "$(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")" -eq 1 ] \
    || fail "github-mergeable-conflicting: a genuine conflict was retried instead of refused immediately"
  assert_grep 'mergeable is "CONFLICTING", not MERGEABLE' "$case_dir/stderr" \
    "github-mergeable-conflicting: the conflict was not named"
  assert_no_grep 'still being computed' "$case_dir/stderr" \
    "github-mergeable-conflicting: a genuine conflict was reported as still being computed"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-mergeable-conflicting: gh pr merge ran on a conflicting PR"
  pass "fm-pr-merge refuses a genuine mergeable conflict immediately, without retrying"
}

test_github_unreadable_outcome_keeps_pr_bookkeeping() {
  local case_dir rc
  case_dir=$(make_case github-outcome-read-fails)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 3131313131313131313131313131313131313131
  add_gh_mock_outcome_read_fails "$case_dir" 3131313131313131313131313131313131313131
  add_gh_axi_mock_view_fails "$case_dir"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/57 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-outcome-read-fails: an unreadable outcome must fail"
  assert_grep 'could not read the GitHub pull request outcome after the merge attempt' \
    "$case_dir/stderr" "github-outcome-read-fails: the unreadable outcome was not reported"
  assert_grep 'the gh read failed and the gh-axi view could not prove the outcome either' \
    "$case_dir/stderr" "github-outcome-read-fails: the refusal did not name both failed reads"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-outcome-read-fails: an unproved merge was reported as verified"
  # The merge call itself returned success, so the pull request may well have
  # landed. Losing the reference here would leave teardown with nothing to
  # verify against and no merge poll to catch up.
  assert_grep 'pr=https://github.com/example/repo/pull/57' "$case_dir/state/task-x1.meta" \
    "github-outcome-read-fails: a successful merge call lost its PR reference"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-outcome-read-fails: no merge poll was armed for a merge that may have landed"
  pass "fm-pr-merge keeps PR bookkeeping when it cannot read a successful merge call's outcome"
}

test_github_refusal_quotes_the_forge_output() {
  local case_dir rc
  case_dir=$(make_case github-refusal-quotes-forge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 6161616161616161616161616161616161616161
  printf '%s\n' 'will be added to the merge queue when all requirements are met' \
    > "$case_dir/github-merge-output"
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/65 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-refusal-quotes-forge: an unproved merge must fail"
  assert_grep 'error: > will be added to the merge queue when all requirements are met' \
    "$case_dir/stderr" \
    "github-refusal-quotes-forge: the forge's own explanation was discarded on the refusal"
  assert_grep "not this script's verdict" "$case_dir/stderr" \
    "github-refusal-quotes-forge: the forge's text was not marked as the forge's own"
  assert_grep 'error: GitHub merge outcome was not successful: state=OPEN, merged=false, isInMergeQueue=false' \
    "$case_dir/stderr" "github-refusal-quotes-forge: the wrapper's own verdict was lost"
  # A forge sentence about the merge queue must never stand on its own line, or
  # it reads as this script's verdict rather than as quoted forge output.
  ! grep -qxF 'will be added to the merge queue when all requirements are met' \
    "$case_dir/stderr" \
    || fail "github-refusal-quotes-forge: forge text was emitted as the wrapper's own line"
  assert_no_grep 'will be added to the merge queue' "$case_dir/stdout" \
    "github-refusal-quotes-forge: the forge's unverified report leaked to stdout"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-refusal-quotes-forge: an unproved merge was reported as verified"
  pass "fm-pr-merge refuses with the forge's own output quoted apart from its verdict"
}

test_github_auto_merge_without_queue_refuses_legibly() {
  local case_dir rc spelling
  for spelling in --auto --auto=true; do
    case_dir=$(make_case "github-auto-no-queue${spelling#--auto}")
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" 7171717171717171717171717171717171717171
    write_github_outcome "$case_dir" OPEN false false main
    : > "$case_dir/github-rules"
    : > "$case_dir/gh-axi.log"
    : > "$case_dir/gh.log"

    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/66 \
      --attended-override -- "$spelling" --merge \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "github-auto-no-queue: an armed but unlanded auto-merge must still fail"
    assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
      "github-auto-no-queue: refusal did not name the concrete observed state"
    assert_grep 'auto-merge was requested and armed for https://github.com/example/repo/pull/66' \
      "$case_dir/stderr" "github-auto-no-queue: the refusal never explained the armed auto-merge"
    assert_grep 'nothing is merged or in the merge queue yet' "$case_dir/stderr" \
      "github-auto-no-queue: the refusal left the operator to infer the pending state"
    assert_logged_gh_merge "$case_dir" 66 example/repo "$spelling" --merge
    [ "$(grep -c '^pr merge ' "$case_dir/gh.log")" -eq 1 ] \
      || fail "github-auto-no-queue: the wrapper attempted more than one merge"
    assert_grep 'pr=https://github.com/example/repo/pull/66' "$case_dir/state/task-x1.meta" \
      "github-auto-no-queue: the attempted merge lost its PR reference"
    assert_present "$case_dir/state/task-x1.check.sh" \
      "github-auto-no-queue: the attempted merge did not leave its poll armed"
  done
  pass "fm-pr-merge explains an armed auto-merge that landed nothing on a queue-less base"
}

test_github_failed_merge_never_claims_armed_auto_merge() {
  local case_dir rc
  case_dir=$(make_case github-auto-merge-command-fails)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/67 --attended-override -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-auto-merge-command-fails: the forge failure must still fail the wrapper"
  assert_grep 'error: pr merge failed' "$case_dir/stderr" \
    "github-auto-merge-command-fails: the original forge error was masked"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-auto-merge-command-fails: refusal did not name the concrete observed state"
  assert_no_grep 'armed' "$case_dir/stderr" \
    "github-auto-merge-command-fails: a failed merge command was reported as an armed auto-merge"
  assert_grep 'auto-merge was requested for https://github.com/example/repo/pull/67' \
    "$case_dir/stderr" \
    "github-auto-merge-command-fails: the refusal never said auto-merge had only been requested"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-auto-merge-command-fails: a failed merge command was reported as verified"
  pass "fm-pr-merge never reports auto-merge as armed when the merge command failed"
}

test_github_failed_merge_with_queue_flags_never_claims_acceptance() {
  local case_dir rc
  case_dir=$(make_case github-failed-merge-queue-flags)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/74 --attended-override -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-failed-merge-queue-flags: the forge failure must still fail the wrapper"
  assert_grep 'error: pr merge failed' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: the original forge error was masked"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: refusal did not name the concrete observed state"
  assert_no_grep 'was accepted with the exact flags' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: a failed merge command was reported as an accepted request"
  assert_no_grep 'armed' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: a failed merge command was reported as an armed auto-merge"
  assert_grep 'base branch main requires the merge queue; retry with:' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: the failed merge command lost its concrete retry guidance"
  assert_grep 'task-x1 https://github.com/example/repo/pull/74 --attended-override -- --auto --merge' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: the retry guidance named no queue flags"

  # A direct merge's retry names its own URL-first form, never the placeholder task.
  case_dir=$(make_case github-failed-merge-queue-flags-direct)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
  set +e
  run_pr_merge "$case_dir" https://github.com/example/repo/pull/75 --attended-override -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-failed-merge-queue-flags-direct: the forge failure must still fail the wrapper"
  assert_grep "retry with: $ROOT/bin/fm-pr-merge.sh https://github.com/example/repo/pull/75 --attended-override -- --auto --merge" "$case_dir/stderr" \
    "github-failed-merge-queue-flags-direct: the retry did not name the URL-first form: $(cat "$case_dir/stderr")"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-failed-merge-queue-flags: a failed merge command was reported as verified"
  pass "fm-pr-merge claims no acceptance for a failed merge command carrying queue flags"
}

test_github_accepted_queue_flags_do_not_echo_back_the_same_command() {
  local case_dir rc
  case_dir=$(make_case github-accepted-queue-flags)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8181818181818181818181818181818181818181
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/68 --attended-override -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-accepted-queue-flags: an unproved merge must still fail"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-accepted-queue-flags: refusal did not name the concrete observed state"
  assert_grep 'this run refuses even though the request for https://github.com/example/repo/pull/68 was accepted with the exact flags base branch main requires (--auto --merge)' \
    "$case_dir/stderr" \
    "github-accepted-queue-flags: the refusal did not explain that the right flags were already used"
  assert_grep "re-check the pull request's merge queue state" "$case_dir/stderr" \
    "github-accepted-queue-flags: the refusal named no concrete next step"
  assert_no_grep 'retry with:' "$case_dir/stderr" \
    "github-accepted-queue-flags: the refusal echoed back the command that just refused"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-accepted-queue-flags: an unproved merge was reported as verified"
  pass "fm-pr-merge does not echo back queue flags the caller already used"
}

test_github_mismatched_queue_flags_still_name_the_retry() {
  local case_dir rc
  case_dir=$(make_case github-mismatched-queue-flags)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8282828282828282828282828282828282828282
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=REBASE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/69 --attended-override -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-mismatched-queue-flags: an unproved merge must still fail"
  assert_grep 'base branch main requires the merge queue; retry with:' "$case_dir/stderr" \
    "github-mismatched-queue-flags: a caller method the queue does not use lost its retry guidance"
  assert_grep '--attended-override -- --auto --rebase' "$case_dir/stderr" \
    "github-mismatched-queue-flags: the exact compatible flags were not named"
  pass "fm-pr-merge still names retry flags when the caller used a different method"
}

test_github_unrecognised_queue_method_still_names_the_queue() {
  local case_dir rc
  case_dir=$(make_case github-unrecognised-queue-method)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8383838383838383838383838383838383838383
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=FASTFORWARD\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/70 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-unrecognised-queue-method: an unproved merge must fail"
  assert_grep 'base branch main requires the merge queue, but its configured merge method (FASTFORWARD) is not one this script recognises' \
    "$case_dir/stderr" \
    "github-unrecognised-queue-method: a readable queue rule produced no queue mention"
  assert_no_grep 'retry with:' "$case_dir/stderr" \
    "github-unrecognised-queue-method: retry flags were named for a method nothing recognises"
  assert_no_grep '--auto --' "$case_dir/stderr" \
    "github-unrecognised-queue-method: a merge method was guessed for the caller"
  pass "fm-pr-merge names the queue requirement even when its method is unrecognised"
}

test_github_unreadable_queue_rules_are_not_reported_as_no_queue() {
  local case_dir rc
  case_dir=$(make_case github-unreadable-queue-rules)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8484848484848484848484848484848484848484
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/github-rules-fail"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/71 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-unreadable-queue-rules: an unproved merge must fail"
  assert_grep 'the branch rules for base branch main could not be read' "$case_dir/stderr" \
    "github-unreadable-queue-rules: an unreadable rules response read like a queue-less base"
  assert_no_grep 'retry with:' "$case_dir/stderr" \
    "github-unreadable-queue-rules: retry flags were named from rules nothing could read"
  pass "fm-pr-merge distinguishes unreadable branch rules from a base with no merge queue"
}

# A repository whose plan does not expose branch rules answers the rules
# endpoint with a 403 whose body is GitHub's own plan-upgrade message, not a
# generic auth or rate-limit failure. That repository cannot have a
# merge_queue rule either, so it must read as no queue rather than unreadable
# - an attended read still fails the merge here only because the queue-aware
# outcome read (api graphql) was never set up for this case, exactly like the
# no-queue-rule case below; the queue read itself is proven by the absence of
# 'merge-queue' wording in the refusal.
test_github_plan_gated_403_reads_as_no_queue() {
  local case_dir rc
  case_dir=$(make_case github-plan-gated-403)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8989898989898989898989898989898989898989
  write_github_outcome "$case_dir" OPEN false false main
  printf 'gh: Upgrade to GitHub Pro or make this repository public to enable this feature (HTTP 403)\n' \
    > "$case_dir/github-rules-fail-body"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/75 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-plan-gated-403: an unproved merge must fail"
  assert_no_grep 'merge queue' "$case_dir/stderr" \
    "github-plan-gated-403: a plan-gated 403 was read as an unreadable or present queue rule"
  assert_no_grep 'could not be read' "$case_dir/stderr" \
    "github-plan-gated-403: a plan-gated 403 was reported as an unreadable rules response"
  pass "fm-pr-merge reads a plan-gated 403 on branch rules as no merge queue, not unreadable"
}

test_github_no_queue_rule_says_nothing_about_a_queue() {
  local case_dir rc
  case_dir=$(make_case github-no-queue-rule)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8585858585858585858585858585858585858585
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/72 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-no-queue-rule: an unproved merge must fail"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-no-queue-rule: refusal did not name the concrete observed state"
  assert_no_grep 'merge queue' "$case_dir/stderr" \
    "github-no-queue-rule: a base with no queue rule was told it requires the merge queue"
  pass "fm-pr-merge says nothing about a merge queue when the base branch has no queue rule"
}

test_github_unmerged_fallback_cannot_replace_queue_aware_read() {
  local case_dir rc
  case_dir=$(make_case github-unmerged-fallback)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8686868686868686868686868686868686868686
  add_gh_mock_outcome_read_fails "$case_dir"
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_AXI_LOG"
case "${1:-} ${2:-}" in
  "pr view") printf 'pull_request:\n  number: %s\n  state: open\n' "$3" ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/gh-axi"
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/73 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-unmerged-fallback: an unproved merge must fail"
  assert_grep 'pr view 73 --repo example/repo' "$case_dir/gh-axi.log" \
    "github-unmerged-fallback: the fallback view was not consulted"
  assert_grep 'the gh read failed and the gh-axi view could not prove the outcome either' \
    "$case_dir/stderr" \
    "github-unmerged-fallback: an unmerged fallback was treated as a readable outcome"
  assert_no_grep 'GitHub merge outcome was not successful' "$case_dir/stderr" \
    "github-unmerged-fallback: an unmerged fallback reached detailed outcome handling"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-unmerged-fallback: an unproved merge was reported as verified"
  pass "fm-pr-merge accepts only a proved merge from the gh-axi fallback"
}

test_github_unreadable_outcome_refusal_quotes_the_forge_output() {
  local case_dir rc
  case_dir=$(make_case github-unreadable-outcome-quotes-forge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8787878787878787878787878787878787878787
  printf '%s\n' 'will be added to the merge queue when all requirements are met' \
    > "$case_dir/github-merge-output"
  add_gh_axi_mock_view_fails "$case_dir"
  add_gh_mock_outcome_read_fails "$case_dir" 8787878787878787878787878787878787878787
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/74 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-unreadable-outcome-quotes-forge: an unreadable outcome must fail"
  assert_grep 'could not read the GitHub pull request outcome after the merge attempt' \
    "$case_dir/stderr" \
    "github-unreadable-outcome-quotes-forge: the unreadable outcome was not reported"
  assert_grep 'error: > will be added to the merge queue when all requirements are met' \
    "$case_dir/stderr" \
    "github-unreadable-outcome-quotes-forge: the forge's only evidence was discarded"
  ! grep -qxF 'will be added to the merge queue when all requirements are met' \
    "$case_dir/stderr" \
    || fail "github-unreadable-outcome-quotes-forge: forge text was emitted as the wrapper's own line"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-unreadable-outcome-quotes-forge: an unproved merge was reported as verified"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-unreadable-outcome-quotes-forge: the attempted merge lost its merge poll"
  pass "fm-pr-merge quotes the forge output when it cannot read the outcome either"
}

test_github_failed_gh_read_falls_back_to_gh_axi() {
  local case_dir rc
  case_dir=$(make_case github-gh-read-falls-back)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 5151515151515151515151515151515151515151
  add_gh_mock_outcome_read_fails "$case_dir" 5151515151515151515151515151515151515151
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/63 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "github-gh-read-falls-back: a merge the gh-axi view proves must succeed"
  assert_grep 'pr view 63 --repo example/repo' "$case_dir/gh-axi.log" \
    "github-gh-read-falls-back: the gh-axi view was never consulted after gh's read failed"
  assert_grep 'verified: https://github.com/example/repo/pull/63 is merged' \
    "$case_dir/stdout" "github-gh-read-falls-back: the proven merge was not reported"
  assert_grep 'pr=https://github.com/example/repo/pull/63' "$case_dir/state/task-x1.meta" \
    "github-gh-read-falls-back: the merged PR was not recorded for teardown"
  pass "fm-pr-merge falls back to the gh-axi view when gh's read fails"
}

test_github_failed_merge_names_an_observed_landed_state() {
  local case_dir rc
  case_dir=$(make_case github-failed-merge-actually-landed)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  write_github_outcome "$case_dir" MERGED true false main
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/64 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-failed-merge-actually-landed: the forge failure must still fail the wrapper"
  assert_grep 'error: pr merge failed' "$case_dir/stderr" \
    "github-failed-merge-actually-landed: the original forge error was masked"
  assert_grep 'state=MERGED, merged=true, isInMergeQueue=false' "$case_dir/stderr" \
    "github-failed-merge-actually-landed: the observed landed state was never named"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-failed-merge-actually-landed: a failed merge command was reported as verified"
  assert_grep 'pr=https://github.com/example/repo/pull/64' "$case_dir/state/task-x1.meta" \
    "github-failed-merge-actually-landed: the landed PR lost its reference"
  pass "fm-pr-merge names a landed state hiding behind a failed GitHub merge command"
}

test_github_without_gh_still_uses_gh_axi_merge() {
  local case_dir ghless_path rc
  case_dir=$(make_case github-without-gh)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 4141414141414141414141414141414141414141
  rm "$case_dir/fakebin/gh"
  ghless_path="$case_dir/path-without-gh"
  mirror_path_without "$ghless_path" gh "$case_dir/fakebin"
  : > "$case_dir/gh-axi.log"

  set +e
  PATH="$ghless_path" run_pr_merge "$case_dir" task-x1 \
    https://github.com/example/repo/pull/60 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-without-gh: missing gh must refuse before recording"
  assert_grep 'merging a GitHub pull request requires gh on PATH' "$case_dir/stderr" \
    "github-without-gh: missing gh was not named"
  assert_no_grep 'pr=' "$case_dir/state/task-x1.meta" \
    "github-without-gh: pr= was recorded without gh"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "github-without-gh: a merge poll was armed without gh"
  pass "fm-pr-merge refuses a GitHub merge when gh is missing, before recording"
}

test_github_without_gh_failed_read_keeps_bookkeeping() {
  local case_dir ghless_path rc
  case_dir=$(make_case github-without-gh-read-fails)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 4141414141414141414141414141414141414141
  rm "$case_dir/fakebin/gh"
  ghless_path="$case_dir/path-without-gh"
  mirror_path_without "$ghless_path" gh "$case_dir/fakebin"
  : > "$case_dir/gh-axi.log"

  set +e
  PATH="$ghless_path" run_pr_merge "$case_dir" task-x1 \
    https://github.com/example/repo/pull/61 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-without-gh-read-fails: missing gh must refuse before recording"
  assert_grep 'merging a GitHub pull request requires gh on PATH' "$case_dir/stderr" \
    "github-without-gh-read-fails: missing gh was not named"
  assert_no_grep 'pr=' "$case_dir/state/task-x1.meta" \
    "github-without-gh-read-fails: pr= was recorded without gh"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "github-without-gh-read-fails: a merge poll was armed without gh"
  pass "fm-pr-merge refuses a GitHub merge when gh is missing rather than merging blind"
}

test_github_zero_exit_queue_required_refuses_with_exact_retry() {
  local case_dir rc
  case_dir=$(make_case github-zero-exit-queue-required)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2121212121212121212121212121212121212121
  write_github_outcome "$case_dir" OPEN false false 'release/2026'
  printf 'merge_method=REBASE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/56 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-zero-exit-queue-required: an unproved merge must fail"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-zero-exit-queue-required: refusal did not name the concrete observed state"
  assert_grep 'base branch release/2026 requires the merge queue' "$case_dir/stderr" \
    "github-zero-exit-queue-required: refusal did not name the queue requirement"
  assert_grep '--attended-override -- --auto --rebase' "$case_dir/stderr" \
    "github-zero-exit-queue-required: refusal did not name the exact compatible flags"
  assert_grep 'api --paginate repos/example/repo/rules/branches/release%2F2026' "$case_dir/gh.log" \
    "github-zero-exit-queue-required: queue rules were not read with pagination and encoded branch path"
  assert_logged_gh_merge "$case_dir" 56 example/repo --squash
  [ "$(grep -c '^pr merge ' "$case_dir/gh.log")" -eq 1 ] \
    || fail "github-zero-exit-queue-required: the wrapper attempted more than one merge"
  assert_no_grep --auto "$case_dir/gh.log" \
    "github-zero-exit-queue-required: queue flags were auto-applied to the attempted merge"
  assert_grep 'pr=https://github.com/example/repo/pull/56' "$case_dir/state/task-x1.meta" \
    "github-zero-exit-queue-required: the attempted merge lost its PR reference"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-zero-exit-queue-required: the attempted merge did not leave its poll armed"
  pass "fm-pr-merge reports exact queue retry flags after a zero-exit false success"
}

test_github_closed_unqueued_outcome_omits_retry_flags() {
  local case_dir rc
  case_dir=$(make_case github-closed-unqueued)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2323232323232323232323232323232323232323
  write_github_outcome "$case_dir" CLOSED false false master
  printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/57 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-closed-unqueued: an unproved merge must fail"
  assert_grep 'state=CLOSED, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-closed-unqueued: refusal did not name the concrete observed state"
  assert_no_grep 'requires the merge queue' "$case_dir/stderr" \
    "github-closed-unqueued: closed PR received unusable queue guidance"
  assert_no_grep '--attended-override -- --auto --merge' "$case_dir/stderr" \
    "github-closed-unqueued: closed PR received retry flags"
  assert_grep 'pr=https://github.com/example/repo/pull/57' "$case_dir/state/task-x1.meta" \
    "github-closed-unqueued: the attempted merge lost its PR reference"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-closed-unqueued: the attempted merge did not leave its poll armed"
  pass "fm-pr-merge omits merge-queue retry guidance for a closed GitHub PR"
}

test_github_queued_outcome_is_verified() {
  local case_dir rc
  case_dir=$(make_case github-verified-queued)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 3030303030303030303030303030303030303030
  write_github_outcome "$case_dir" OPEN false true master
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/53 --attended-override -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "github-verified-queued: a queued PR should succeed"
  assert_grep 'verified: https://github.com/example/repo/pull/53 is queued' \
    "$case_dir/stdout" "github-verified-queued: success was not reported as queued"
  assert_no_grep 'merged:' "$case_dir/stdout" \
    "github-verified-queued: the forge CLI's unverified merged report leaked through"
  assert_grep 'pr=https://github.com/example/repo/pull/53' "$case_dir/state/task-x1.meta" \
    "github-verified-queued: the queued PR was not recorded for teardown"
  pass "fm-pr-merge accepts and accurately reports a GitHub merge-queue entry"
}

test_github_queue_required_refusal_names_retry_flags() {
  local case_dir rc
  case_dir=$(make_case github-queue-required)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  write_github_outcome "$case_dir" OPEN false false master
  printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/54 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-queue-required: an incompatible direct merge must fail"
  assert_grep 'error: pr merge failed' "$case_dir/stderr" \
    "github-queue-required: the original forge failure was not preserved"
  assert_grep 'base branch master requires the merge queue' "$case_dir/stderr" \
    "github-queue-required: refusal did not name the queue requirement"
  grep -F -- '--attended-override -- --auto --merge' "$case_dir/stderr" >/dev/null \
    || fail "github-queue-required: refusal did not name the exact compatible flags"
  assert_logged_gh_merge "$case_dir" 54 example/repo --squash
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-queue-required: the failed forge call did not leave the merge poll armed"
  pass "fm-pr-merge explains how to retry with the required GitHub merge queue method"
}

test_github_agreeing_queue_rules_keep_retry_guidance() {
  local case_dir rc
  case_dir=$(make_case github-agreeing-queue-rules)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2424242424242424242424242424242424242424
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=REBASE\nmerge_method=REBASE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/58 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-agreeing-queue-rules: an unproved merge must fail"
  assert_grep 'base branch main requires the merge queue' "$case_dir/stderr" \
    "github-agreeing-queue-rules: refusal did not name the queue requirement"
  assert_grep '--attended-override -- --auto --rebase' "$case_dir/stderr" \
    "github-agreeing-queue-rules: agreeing rules omitted exact retry flags"
  assert_no_grep 'exact retry flags are ambiguous' "$case_dir/stderr" \
    "github-agreeing-queue-rules: agreeing rules were reported as ambiguous"
  pass "fm-pr-merge aggregates agreeing merge-queue rules"
}

test_github_conflicting_queue_rules_report_ambiguity() {
  local case_dir rc
  case_dir=$(make_case github-conflicting-queue-rules)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2525252525252525252525252525252525252525
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=MERGE\nmerge_method=SQUASH\nmerge_method=SQUASH\n' \
    > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/59 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-conflicting-queue-rules: an unproved merge must fail"
  assert_grep 'base branch main has conflicting merge queue methods (MERGE, SQUASH)' \
    "$case_dir/stderr" \
    "github-conflicting-queue-rules: conflicting methods were not named"
  assert_no_grep '--attended-override -- --auto --merge' "$case_dir/stderr" \
    "github-conflicting-queue-rules: an exact retry method was guessed"
  assert_no_grep '--attended-override -- --auto --squash' "$case_dir/stderr" \
    "github-conflicting-queue-rules: an exact retry method was guessed"
  assert_no_grep 'SQUASH, SQUASH' "$case_dir/stderr" \
    "github-conflicting-queue-rules: a repeated queue method was named twice"
  pass "fm-pr-merge reports ambiguity for conflicting merge-queue rules"
}

test_extra_merge_args_forwarded() {
  local case_dir rc
  case_dir=$(make_case extra-args)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2222222222222222222222222222222222222222
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/15 -- --squash --delete-branch \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "extra-args: branch deletion must be refused without --attended-override"
  assert_grep 'pass --attended-override only for an explicit captain instruction' "$case_dir/stderr" \
    "extra-args: refusal did not name --attended-override"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "extra-args: gh pr merge ran despite the denylist"

  case_dir=$(make_case extra-args-attended)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2222222222222222222222222222222222222222
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/15 \
    --attended-override -- --squash --delete-branch \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "extra-args-attended: attended override should merge"
  assert_logged_gh_merge "$case_dir" 15 example/repo --squash --delete-branch
  pass "fm-pr-merge refuses branch deletion unless --attended-override is passed"
}

test_missing_meta_refuses_before_merge() {
  local case_dir fakebin rc
  case_dir="$TMP_ROOT/missing-meta"
  fakebin="$case_dir/fakebin"
  mkdir -p "$case_dir/state" "$fakebin"
  add_gh_mocks "$case_dir" 3333333333333333333333333333333333333333
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" missing-x1 https://github.com/example/repo/pull/21 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "missing-meta: fm-pr-merge should refuse"
  assert_grep 'error: task metadata is unavailable' "$case_dir/stderr" \
    "missing-meta: refusal did not explain missing meta"
  [ ! -s "$case_dir/gh.log" ] || fail "missing-meta: gh pr merge was invoked"
  assert_absent "$case_dir/state/missing-x1.check.sh" \
    "missing-meta: fm-pr-check should not arm a poll for an unknown task"
  pass "fm-pr-merge refuses before merging when task meta is missing"
}

test_malformed_url_refuses_before_merge() {
  local case_dir rc
  case_dir=$(make_case malformed-url)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 4444444444444444444444444444444444444444
  : > "$case_dir/gh-axi.log"

  set +e
  # A near-miss GitLab URL: one namespace segment where a project needs at
  # least two. A well-formed merge request URL is merged now, so the refusal
  # has to be proven on a URL that genuinely does not parse.
  run_pr_merge "$case_dir" task-x1 'https://gitlab.com/example/-/merge_requests/1' \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 2 "$rc" "malformed-url: fm-pr-merge should refuse a malformed merge request URL"
  assert_grep 'error: invalid PR merge request' "$case_dir/stderr" \
    "malformed-url: refusal was not fixed and non-probing"
  assert_no_grep 'pr=https://gitlab.com/example/-/merge_requests/1' "$case_dir/state/task-x1.meta" \
    "malformed-url: malformed PR URL was recorded in meta"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "malformed-url: malformed PR URL armed a merge poll"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "malformed-url: gh-axi pr merge was invoked for a malformed URL"
  pass "fm-pr-merge refuses malformed PR URLs before calling gh-axi"
}

test_help_prints_usage_and_exits_zero() {
  local case_dir rc flag
  case_dir=$(make_case help)
  for flag in --help -h; do
    set +e
    run_pr_merge "$case_dir" "$flag" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 0 "$rc" "help: fm-pr-merge $flag must exit 0"
    assert_grep 'fm-pr-merge.sh <task-id> <pr-url>' "$case_dir/stdout" \
      "help: $flag must print the usage line from the header on stdout"
    assert_grep 'Merge method on GitHub defaults to --squash' "$case_dir/stdout" \
      "help: $flag must print the whole header, not a truncated range"
    assert_no_grep '^#' "$case_dir/stdout" \
      "help: $flag must strip the comment markers"
    [ ! -s "$case_dir/stderr" ] || fail "help: $flag wrote to stderr: $(cat "$case_dir/stderr")"
    [ ! -s "$case_dir/gh.log" ] || fail "help: $flag invoked gh"
  done
  pass "fm-pr-merge --help and -h print the header usage and exit 0"
}

test_rejects_unsafe_url_segments_before_recording() {
  local case_dir rc
  case_dir=$(make_case unsafe-url-segment)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8888888888888888888888888888888888888888
  : > "$case_dir/gh-axi.log"

  set +e
  # shellcheck disable=SC2016  # Literal command substitution probes URL parsing safety.
  run_pr_merge "$case_dir" task-x1 'https://github.com/evil$(echo pwned)/repo/pull/7' \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "unsafe-url-segment: fm-pr-merge should refuse unsafe owner/repo characters"
  assert_grep 'PR URL must match https://github.com/<owner>/<repo>/pull/<number>' "$case_dir/stderr" \
    "unsafe-url-segment: refusal did not explain the expected URL shape"
  # shellcheck disable=SC2016  # Literal command substitution must not reach meta.
  assert_no_grep 'pr=https://github.com/evil$(echo pwned)/repo/pull/7' "$case_dir/state/task-x1.meta" \
    "unsafe-url-segment: unsafe PR URL was recorded in meta"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "unsafe-url-segment: unsafe PR URL armed a merge poll"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "unsafe-url-segment: gh-axi pr merge was invoked for an unsafe URL"
  pass "fm-pr-merge refuses unsafe PR URL segments before recording state"
}

test_repo_override_args_refuse_before_recording() {
  local case_dir rc
  case_dir=$(make_case repo-override)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 9999999999999999999999999999999999999999
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/right/repo/pull/5 -- --repo wrong/repo \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "repo-override: fm-pr-merge should refuse repo override flags"
  assert_grep 'extra merge arguments must not override the repository' "$case_dir/stderr" \
    "repo-override: refusal did not explain the repo override"
  assert_no_grep 'pr=https://github.com/right/repo/pull/5' "$case_dir/state/task-x1.meta" \
    "repo-override: PR URL was recorded before rejecting repo override"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "repo-override: repo override armed a merge poll"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "repo-override: gh-axi pr merge was invoked despite repo override"
  pass "fm-pr-merge refuses repo override args before recording state"
}

# A bundled short-option cluster carries -R without ever being exactly -R, and
# both CLIs expand it one character at a time, so the guard has to read the
# whole cluster. On GitLab that redirect names an instance, not only a
# repository, so it must refuse before anything is recorded or read.
test_bundled_repo_override_args_refuse_before_recording() {
  local case_dir rc
  case_dir=$(make_case bundled-repo-override)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" abababababababababababababababababababab
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/right/repo/pull/6 -- -dR wrong/repo \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "bundled-repo-override: fm-pr-merge should refuse a bundled repo override"
  assert_grep 'extra merge arguments must not override the repository' "$case_dir/stderr" \
    "bundled-repo-override: refusal did not explain the repo override"
  assert_no_grep 'pr=https://github.com/right/repo/pull/6' "$case_dir/state/task-x1.meta" \
    "bundled-repo-override: PR URL was recorded before rejecting the bundled repo override"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "bundled-repo-override: a bundled repo override armed a merge poll"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "bundled-repo-override: gh-axi pr merge was invoked despite the bundled repo override"

  case_dir=$(make_gitlab_case bundled-repo-override-gitlab)

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" -- -yR https://other.example/g/p \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "bundled-repo-override-gitlab: fm-pr-merge should refuse a bundled instance override"
  assert_grep 'extra merge arguments must not override the repository' "$case_dir/stderr" \
    "bundled-repo-override-gitlab: refusal did not explain the repo override"
  assert_no_grep "pr=$MR_URL" "$case_dir/state/task-x1.meta" \
    "bundled-repo-override-gitlab: the URL was recorded before rejecting the bundled override"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "bundled-repo-override-gitlab: a bundled override armed a merge poll"
  [ ! -s "$case_dir/glab.log" ] \
    || fail "bundled-repo-override-gitlab: glab was invoked despite the bundled override"

  # Only a cluster carrying the repository flag is refused: every other short
  # cluster is still the caller's business and still reaches the forge.
  case_dir=$(make_case bundled-non-repo-cluster)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" bcbcbcbcbcbcbcbcbcbcbcbcbcbcbcbcbcbcbcbc
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/8 -- -d \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "bundled-non-repo-cluster: -d is branch deletion and must be refused"
  assert_grep 'pass --attended-override only for an explicit captain instruction' "$case_dir/stderr" \
    "bundled-non-repo-cluster: refusal did not name --attended-override"

  case_dir=$(make_case bundled-delete-attended)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" bcbcbcbcbcbcbcbcbcbcbcbcbcbcbcbcbcbcbcbc
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/8 --attended-override -- -d \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "bundled-delete-attended: attended override should merge"
  assert_logged_gh_merge "$case_dir" 8 example/repo --squash -d
  pass "fm-pr-merge refuses a bundled short-option repo override and refuses -d unless attended"
}

test_explicit_merge_method_not_overridden() {
  local case_dir
  case_dir=$(make_case explicit-merge-method)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 5555555555555555555555555555555555555555
  : > "$case_dir/gh-axi.log"

  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/22 -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "explicit-merge-method: fm-pr-merge failed"

  assert_logged_gh_merge "$case_dir" 22 example/repo --merge
  pass "fm-pr-merge does not add default --squash when the caller passes an explicit merge method"
}

test_method_equals_merge_method_not_overridden() {
  local case_dir
  case_dir=$(make_case method-equals-merge-method)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 7777777777777777777777777777777777777777
  : > "$case_dir/gh-axi.log"

  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/23 -- --method=merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "method-equals-merge-method: fm-pr-merge failed"

  assert_logged_gh_merge "$case_dir" 23 example/repo --method=merge
  pass "fm-pr-merge respects --method=<value> as an explicit merge method"
}

test_parses_pr_url_for_gh_axi() {
  local case_dir
  case_dir=$(make_case url-parsing)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 6666666666666666666666666666666666666666
  : > "$case_dir/gh-axi.log"

  run_pr_merge "$case_dir" task-x1 https://github.com/my-org/my-repo/pull/126 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "url-parsing: fm-pr-merge failed"

  assert_logged_gh_merge "$case_dir" 126 my-org/my-repo --squash
  pass "fm-pr-merge parses a GitHub PR URL into gh-axi number and --repo arguments"
}

test_gitlab_url_resolves_and_merges() {
  local case_dir rc merge_line
  case_dir=$(make_gitlab_case gitlab-merges)

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "gitlab-merges: a well-formed merge request URL should merge, not error"
  assert_grep "pr=$MR_URL" "$case_dir/state/task-x1.meta" \
    "gitlab-merges: pr= was not recorded before merging"
  assert_grep "GITLAB_HOST=$MR_HOST mr view 7 -R $MR_PROJECT_URL -F json" "$case_dir/glab.log" \
    "gitlab-merges: the pre-merge state was not read from the project URL"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  [ "$merge_line" = "GITLAB_HOST=$MR_HOST mr merge 7 -R $MR_PROJECT_URL --sha $MR_HEAD --yes" ] \
    || fail "gitlab-merges: unexpected merge invocation: '$merge_line'"
  assert_grep "successful pipeline at head $MR_HEAD" "$case_dir/stderr" \
    "gitlab-merges: the verified head was not reported"
  [ ! -s "$case_dir/gh-axi.log" ] || fail "gitlab-merges: a merge request reached the GitHub CLI"
  pass "fm-pr-merge merges a GitLab merge request through glab instead of refusing it"
}

test_gitlab_host_comes_from_the_url() {
  local case_dir rc host path project_url url
  host=gl.self-hosted.example
  path=deep/nested/group/project
  project_url="https://$host/$path"
  url="$project_url/-/merge_requests/31"
  case_dir=$(make_gitlab_case gitlab-host-from-url)

  set +e
  run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "gitlab-host-from-url: a self-hosted merge request should merge"
  assert_grep "GITLAB_HOST=$host mr view 31 -R $project_url -F json" "$case_dir/glab.log" \
    "gitlab-host-from-url: the read did not use the host from the URL"
  assert_grep "GITLAB_HOST=$host mr merge 31 -R $project_url" "$case_dir/glab.log" \
    "gitlab-host-from-url: the merge did not use the host from the URL"
  assert_no_grep 'gitlab.com' "$case_dir/glab.log" \
    "gitlab-host-from-url: a host was assumed instead of taken from the URL"
  assert_no_grep '<unset>' "$case_dir/glab.log" \
    "gitlab-host-from-url: glab was left to resolve the instance from its own default"
  pass "fm-pr-merge takes the GitLab instance from the URL rather than assuming one"
}

test_gitlab_imposes_no_merge_method() {
  local case_dir rc merge_line flag
  case_dir=$(make_gitlab_case gitlab-no-method)

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "gitlab-no-method: merge should succeed"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  for flag in --squash --rebase --merge --method; do
    case "$merge_line" in
      *"$flag"*) fail "gitlab-no-method: '$flag' was imposed on GitLab: '$merge_line'" ;;
    esac
  done
  pass "fm-pr-merge imposes no merge method on GitLab, leaving the project's own one"
}

test_gitlab_extra_args_forwarded() {
  local case_dir rc merge_line
  case_dir=$(make_gitlab_case gitlab-extra-args)

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" -- --remove-source-branch \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "gitlab-extra-args: source-branch deletion must be refused without --attended-override"
  assert_grep 'pass --attended-override only for an explicit captain instruction' "$case_dir/stderr" \
    "gitlab-extra-args: refusal did not name --attended-override"
  [ ! -s "$case_dir/glab.log" ] || fail "gitlab-extra-args: glab ran despite the denylist"

  case_dir=$(make_gitlab_case gitlab-extra-args-attended)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --attended-override -- --remove-source-branch \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "gitlab-extra-args-attended: attended override should merge"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  [ "$merge_line" = "GITLAB_HOST=$MR_HOST mr merge 7 -R $MR_PROJECT_URL --sha $MR_HEAD --yes --remove-source-branch" ] \
    || fail "gitlab-extra-args-attended: extra glab flags were not forwarded: '$merge_line'"
  pass "fm-pr-merge refuses GitLab source-branch deletion unless --attended-override is passed"
}

test_gitlab_merge_failure_propagates() {
  local case_dir rc
  case_dir=$(make_gitlab_case gitlab-merge-fails)
  : > "$case_dir/glab-merge-fails"

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "gitlab-merge-fails: a failing glab merge should not report success"
  assert_grep "pr=$MR_URL" "$case_dir/state/task-x1.meta" \
    "gitlab-merge-fails: pr= should already be recorded even though the merge failed"
  pass "fm-pr-merge propagates a real glab merge failure without silently succeeding"
}

# Each pre-merge condition, driven one at a time, so no condition can be
# carried by another. The refusal names that condition, no merge is attempted,
# and pr= is still recorded and the poll still armed exactly as the GitHub path
# leaves them when live verification or the gh merge fails.
test_gitlab_each_condition_refuses_independently() {
  local case_dir rc name expected spec
  set -- \
    "state|state=closed|state is \"closed\", not open" \
    "detail|detail=need_rebase|detailed_merge_status is \"need_rebase\", not mergeable" \
    "conflicts|conflicts=true|has_conflicts is \"true\", not false" \
    "discussions|discussions=false|blocking_discussions_resolved is \"false\", not true" \
    "pipeline-status|pipeline_status=failed|the head pipeline status is \"failed\", not success" \
    "pipeline-sha|pipeline_sha=$MR_STALE_HEAD|the head pipeline ran at \"$MR_STALE_HEAD\", not at the current head $MR_HEAD" \
    "no-pipeline|pipeline=null|the head pipeline status is \"none\", not success"
  for spec in "$@"; do
    name=${spec%%|*}
    expected=${spec##*|}
    spec=${spec#*|}
    case_dir=$(make_gitlab_case "gitlab-refuse-$name" "${spec%%|*}")

    set +e
    run_pr_merge "$case_dir" task-x1 "$MR_URL" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "gitlab-refuse-$name: fm-pr-merge should refuse"
    assert_grep "error: refusing to merge $MR_URL" "$case_dir/stderr" \
      "gitlab-refuse-$name: refusal did not name the merge request"
    assert_grep "$expected" "$case_dir/stderr" \
      "gitlab-refuse-$name: refusal did not name the failing condition"
    [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
      || fail "gitlab-refuse-$name: a merge was attempted despite the refusal"
    assert_grep "pr=$MR_URL" "$case_dir/state/task-x1.meta" \
      "gitlab-refuse-$name: a refusal should still leave the recorded PR reference"
    assert_present "$case_dir/state/task-x1.check.sh" \
      "gitlab-refuse-$name: a refusal should still leave the merge poll armed"
  done
  pass "fm-pr-merge refuses on each GitLab pre-merge condition independently"
}

test_gitlab_reports_every_failing_condition() {
  local case_dir rc expected
  case_dir=$(make_gitlab_case gitlab-refuse-all \
    state=closed detail=conflict conflicts=true discussions=false \
    pipeline_status=failed "pipeline_sha=$MR_STALE_HEAD")

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "gitlab-refuse-all: fm-pr-merge should refuse"
  for expected in \
    'state is "closed", not open' \
    'detailed_merge_status is "conflict", not mergeable' \
    'has_conflicts is "true", not false' \
    'blocking_discussions_resolved is "false", not true' \
    'the head pipeline status is "failed", not success' \
    "the head pipeline ran at \"$MR_STALE_HEAD\", not at the current head $MR_HEAD"
  do
    assert_grep "$expected" "$case_dir/stderr" \
      "gitlab-refuse-all: '$expected' was not reported"
  done
  pass "fm-pr-merge reports every failing GitLab condition, not only the first"
}

test_gitlab_stale_recorded_head_is_reported() {
  local case_dir rc merge_line
  case_dir=$(make_gitlab_case gitlab-stale-head)
  # The recorded head is what a rebase leaves behind. It is read before
  # fm-pr-check.sh rewrites the metadata, which drops a head it cannot resolve
  # for a GitLab task, so reading it afterwards would find nothing at all.
  printf 'pr_head=%s\n' "$MR_STALE_HEAD" >> "$case_dir/state/task-x1.meta"

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "gitlab-stale-head: the live head satisfies every condition, so it should merge"
  assert_grep "recorded head $MR_STALE_HEAD disagrees with the live head $MR_HEAD" \
    "$case_dir/stderr" "gitlab-stale-head: the stale recorded head was trusted silently"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  case "$merge_line" in
    *"--sha $MR_HEAD"*) : ;;
    *) fail "gitlab-stale-head: the merge was not bound to the live head: '$merge_line'" ;;
  esac
  assert_no_grep "pr_head=$MR_STALE_HEAD" "$case_dir/state/task-x1.meta" \
    "gitlab-stale-head: the recording step no longer drops an unresolvable GitLab head"
  pass "fm-pr-merge reports a stale recorded head and verifies the live one"
}

test_gitlab_unreadable_state_refuses() {
  local case_dir rc name
  for name in view-fails not-an-object split-value; do
    case_dir=$(make_gitlab_case "gitlab-unreadable-$name")
    case "$name" in
      view-fails) : > "$case_dir/glab-view-fails" ;;
      not-an-object) printf '[]\n' > "$case_dir/mr.json" ;;
      # A value carrying a newline splits into a line no field name matches, so
      # it must refuse rather than be truncated into a value a check accepts.
      split-value) write_mr_json "$case_dir/mr.json" 'state=opened\nnot-a-field' ;;
    esac

    set +e
    run_pr_merge "$case_dir" task-x1 "$MR_URL" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "gitlab-unreadable-$name: fm-pr-merge should refuse"
    assert_grep 'could not read the GitLab merge request state before merging' \
      "$case_dir/stderr" "gitlab-unreadable-$name: refusal did not name the unreadable state"
    [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
      || fail "gitlab-unreadable-$name: a merge was attempted on an unreadable state"
  done
  pass "fm-pr-merge refuses an unreadable GitLab merge request state rather than merging blind"
}

test_gitlab_invalid_head_refuses() {
  local case_dir rc
  case_dir=$(make_gitlab_case gitlab-invalid-head head=not-a-sha)

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "gitlab-invalid-head: fm-pr-merge should refuse"
  assert_grep 'could not read the GitLab merge request head commit before merging' \
    "$case_dir/stderr" "gitlab-invalid-head: refusal did not name the unreadable head"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "gitlab-invalid-head: a merge was bound to a head that is not a commit"
  pass "fm-pr-merge refuses a GitLab head commit it cannot validate"
}

test_gitlab_missing_tool_refuses_before_recording() {
  local case_dir rc tool other
  for tool in glab jq; do
    if [ "$tool" = glab ]; then other=jq; else other=glab; fi
    case_dir=$(make_gitlab_case "gitlab-no-$tool")
    mirror_path_without "$case_dir/no$tool" "$tool" "$case_dir/fakebin"
    # One tool absent, the other still answered by this case's own mock, so the
    # refusal names exactly one tool on a host that ships neither.
    PATH="$case_dir/no$tool" command -v "$other" >/dev/null 2>&1 \
      || fail "gitlab-no-$tool: the $tool-free search path lost the $other mock as well"

    set +e
    FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$case_dir/state" \
    FM_TEST_GH_AXI_LOG="$case_dir/gh-axi.log" \
    FM_TEST_GLAB_LOG="$case_dir/glab.log" \
    FM_TEST_GLAB_JSON="$case_dir/mr.json" \
    PATH="$case_dir/no$tool" \
      "$PR_MERGE" task-x1 "$MR_URL" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "gitlab-no-$tool: fm-pr-merge should refuse"
    assert_grep "error: merging a GitLab merge request requires $tool on PATH" \
      "$case_dir/stderr" "gitlab-no-$tool: refusal did not name the missing tool"
    assert_no_grep "pr=$MR_URL" "$case_dir/state/task-x1.meta" \
      "gitlab-no-$tool: a PR reference was recorded despite the missing tool"
    assert_absent "$case_dir/state/task-x1.check.sh" \
      "gitlab-no-$tool: a merge poll was armed despite the missing tool"
  done
  pass "fm-pr-merge refuses before recording anything when glab or jq is absent"
}

test_forgejo_url_resolves_and_merges() {
  local case_dir rc merge_line
  case_dir=$(make_forgejo_case forgejo-merges)

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "forgejo-merges: a well-formed pull request URL should merge, not error"
  assert_grep "pr=$FJ_URL" "$case_dir/state/task-x1.meta" \
    "forgejo-merges: pr= was not recorded before merging"
  assert_grep "--login $FJ_LOGIN --repo $FJ_OWNER/$FJ_REPO /repos/{owner}/{repo}/pulls/9" "$case_dir/tea.log" \
    "forgejo-merges: the pre-merge state was not read through the resolved login and repo slug"
  merge_line=$(tea_merge_line "$case_dir/tea.log")
  case "$merge_line" in
    *"--login $FJ_LOGIN --repo $FJ_OWNER/$FJ_REPO -X POST /repos/{owner}/{repo}/pulls/9/merge -f Do=merge -f head_commit_id=$FJ_HEAD"*) : ;;
    *) fail "forgejo-merges: unexpected merge invocation: '$merge_line'" ;;
  esac
  assert_grep "successful combined status at head $FJ_HEAD" "$case_dir/stderr" \
    "forgejo-merges: the verified head was not reported"
  [ ! -s "$case_dir/gh-axi.log" ] || fail "forgejo-merges: a pull request reached the GitHub CLI"
  pass "fm-pr-merge merges a Forgejo pull request through tea api instead of refusing it"
}

test_forgejo_login_resolves_from_the_host() {
  local case_dir rc host url
  host=git.self-hosted.example
  url="https://$host/$FJ_OWNER/$FJ_REPO/pulls/12"
  case_dir=$(make_forgejo_case forgejo-login-from-host)
  write_tea_logins_json "$case_dir/tea-logins.json" \
    other "https://unrelated.example" "$FJ_LOGIN" "https://$host:3000"

  set +e
  run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "forgejo-login-from-host: the matching login (port stripped) should be resolved and merge"
  assert_grep "--login $FJ_LOGIN --repo $FJ_OWNER/$FJ_REPO /repos/{owner}/{repo}/pulls/12" "$case_dir/tea.log" \
    "forgejo-login-from-host: the login was not resolved from the URL's host"
  assert_no_grep 'other' "$case_dir/tea.log" \
    "forgejo-login-from-host: an unrelated login name leaked into a tea invocation"
  pass "fm-pr-merge resolves the tea login by matching the PR's host against every registered login"
}

test_forgejo_refuses_when_login_is_ambiguous() {
  local case_dir rc name
  for name in none two; do
    case_dir=$(make_forgejo_case "forgejo-login-$name")
    case "$name" in
      none) write_tea_logins_json "$case_dir/tea-logins.json" unrelated "https://elsewhere.example" ;;
      two) write_tea_logins_json "$case_dir/tea-logins.json" a "https://$FJ_HOST" b "https://$FJ_HOST" ;;
    esac

    set +e
    run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "forgejo-login-$name: fm-pr-merge should refuse"
    assert_grep "requires exactly one 'tea login' registered for that host" "$case_dir/stderr" \
      "forgejo-login-$name: refusal did not name the login requirement"
    assert_no_grep "pr=$FJ_URL" "$case_dir/state/task-x1.meta" \
      "forgejo-login-$name: a PR reference was recorded despite the ambiguous login"
    [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
      || fail "forgejo-login-$name: a merge was attempted with an unresolved login"
  done
  pass "fm-pr-merge refuses when zero or more than one tea login matches the pull request's host"
}

test_forgejo_each_condition_refuses_independently() {
  local case_dir rc name expected spec
  set -- \
    "state|state=closed|state is \"closed\", not open" \
    "mergeable|mergeable=false|mergeable is \"false\", not true" \
    "draft|draft=true|the pull request is a draft"
  for spec in "$@"; do
    name=${spec%%|*}
    expected=${spec##*|}
    spec=${spec#*|}
    case_dir=$(make_forgejo_case "forgejo-refuse-$name" "${spec%%|*}")

    set +e
    run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "forgejo-refuse-$name: fm-pr-merge should refuse"
    assert_grep "error: refusing to merge $FJ_URL" "$case_dir/stderr" \
      "forgejo-refuse-$name: refusal did not name the pull request"
    assert_grep "$expected" "$case_dir/stderr" \
      "forgejo-refuse-$name: refusal did not name the failing condition"
    [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
      || fail "forgejo-refuse-$name: a merge was attempted despite the refusal"
    assert_grep "pr=$FJ_URL" "$case_dir/state/task-x1.meta" \
      "forgejo-refuse-$name: a refusal should still leave the recorded PR reference"
    assert_present "$case_dir/state/task-x1.check.sh" \
      "forgejo-refuse-$name: a refusal should still leave the merge poll armed"
  done
  pass "fm-pr-merge refuses on each Forgejo pre-merge condition independently"
}

test_forgejo_unconfigured_ci_refuses_as_none() {
  local case_dir rc
  case_dir=$(make_forgejo_case forgejo-ci-none)
  write_forgejo_status_json "$case_dir/tea-status.json" total_count=0

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "forgejo-ci-none: an open, mergeable PR with no configured CI should still refuse"
  assert_grep 'the combined commit status is "none", not success' "$case_dir/stderr" \
    "forgejo-ci-none: an absent combined status was not reported as none"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "forgejo-ci-none: a merge was attempted with no configured CI"
  pass "fm-pr-merge treats an unconfigured Forgejo combined status as none, refusing rather than skipping the check"
}

# The combined status endpoint computes its state from one page of contexts,
# so a failing context on a later page must still refuse the merge, and a
# head whose every page is green must still merge.
test_forgejo_combined_status_reads_every_page() {
  local case_dir rc
  case_dir=$(make_forgejo_case forgejo-status-page2-red)
  write_forgejo_status_json "$case_dir/tea-status-page2.json" state=failure

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "forgejo-status-page2-red: a failing context on page 2 should refuse"
  assert_grep 'the combined commit status is "failure", not success' "$case_dir/stderr" \
    "forgejo-status-page2-red: the later page's failure was not reported"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "forgejo-status-page2-red: a merge was attempted past a failing later page"

  case_dir=$(make_forgejo_case forgejo-status-page2-green)
  write_forgejo_status_json "$case_dir/tea-status-page2.json"

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "forgejo-status-page2-green: every green page should merge"
  assert_grep 'page=2' "$case_dir/tea.log" \
    "forgejo-status-page2-green: the second status page was never read"
  pass "fm-pr-merge reads every Forgejo combined-status page before merging"
}

test_forgejo_stale_recorded_head_is_reported() {
  local case_dir rc merge_line
  case_dir=$(make_forgejo_case forgejo-stale-head)
  # The recorded head is what a rebase leaves behind. It is read before
  # fm-pr-check.sh rewrites the metadata, which drops a head it cannot resolve
  # for a Forgejo task, so reading it afterwards would find nothing at all.
  printf 'pr_head=%s\n' "$FJ_STALE_HEAD" >> "$case_dir/state/task-x1.meta"

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "forgejo-stale-head: the live head satisfies every condition, so it should merge"
  assert_grep "recorded head $FJ_STALE_HEAD disagrees with the live head $FJ_HEAD" \
    "$case_dir/stderr" "forgejo-stale-head: the stale recorded head was trusted silently"
  merge_line=$(tea_merge_line "$case_dir/tea.log")
  case "$merge_line" in
    *"head_commit_id=$FJ_HEAD"*) : ;;
    *) fail "forgejo-stale-head: the merge was not bound to the live head: '$merge_line'" ;;
  esac
  assert_no_grep "pr_head=$FJ_STALE_HEAD" "$case_dir/state/task-x1.meta" \
    "forgejo-stale-head: the recording step no longer drops an unresolvable Forgejo head"
  pass "fm-pr-merge reports a stale recorded head and binds the merge to the live one instead"
}

test_forgejo_invalid_head_refuses() {
  local case_dir rc
  case_dir=$(make_forgejo_case forgejo-invalid-head head=not-a-sha)

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "forgejo-invalid-head: fm-pr-merge should refuse"
  assert_grep 'could not read the Forgejo pull request head commit before merging' \
    "$case_dir/stderr" "forgejo-invalid-head: refusal did not name the unreadable head"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "forgejo-invalid-head: a merge was bound to a head that is not a commit"
  pass "fm-pr-merge refuses a Forgejo head commit it cannot validate"
}

test_forgejo_missing_tool_refuses_before_recording() {
  local case_dir rc tool other
  for tool in tea jq; do
    if [ "$tool" = tea ]; then other=jq; else other=tea; fi
    case_dir=$(make_forgejo_case "forgejo-no-$tool")
    mirror_path_without "$case_dir/no$tool" "$tool" "$case_dir/fakebin"
    PATH="$case_dir/no$tool" command -v "$other" >/dev/null 2>&1 \
      || fail "forgejo-no-$tool: the $tool-free search path lost the $other mock as well"

    set +e
    FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$case_dir/state" \
    FM_TEST_GH_AXI_LOG="$case_dir/gh-axi.log" \
    FM_TEST_TEA_LOG="$case_dir/tea.log" \
    PATH="$case_dir/no$tool" \
      "$PR_MERGE" task-x1 "$FJ_URL" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "forgejo-no-$tool: fm-pr-merge should refuse"
    assert_grep "error: merging a Forgejo pull request requires $tool on PATH" \
      "$case_dir/stderr" "forgejo-no-$tool: refusal did not name the missing tool"
    assert_no_grep "pr=$FJ_URL" "$case_dir/state/task-x1.meta" \
      "forgejo-no-$tool: a PR reference was recorded despite the missing tool"
    assert_absent "$case_dir/state/task-x1.check.sh" \
      "forgejo-no-$tool: a merge poll was armed despite the missing tool"
  done
  pass "fm-pr-merge refuses before recording anything when tea or jq is absent"
}

# The single most consequential finding in docs/forgejo-tea-integration.md:
# "tea api" reports an HTTP-level failure (a head-out-of-date rejection
# included) with exit status 0, verified against a real instance. A rejected
# merge here must therefore be caught only by the follow-up confirm read, not
# by trusting this mock's own (successful) exit status.
test_forgejo_rejected_merge_is_never_trusted_by_exit_status() {
  local case_dir rc
  case_dir=$(make_forgejo_case forgejo-rejected-merge)
  : > "$case_dir/tea-merge-fails"

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "forgejo-rejected-merge: a rejected merge must fail even though tea api itself exits 0"
  assert_grep "Forgejo did not confirm $FJ_URL as merged" "$case_dir/stderr" \
    "forgejo-rejected-merge: refusal did not report the unconfirmed merge"
  assert_grep '"message":"merge failed"' "$case_dir/stderr" \
    "forgejo-rejected-merge: the forge's own rejection body was not quoted"
  [ ! -e "$case_dir/tea-merged" ] || fail "forgejo-rejected-merge: the mock recorded a landed merge"
  pass "fm-pr-merge never trusts tea api's exit status alone; a rejected merge is caught by the confirm read"
}

test_forgejo_transient_confirm_read_failure_still_persists_authority() {
  local case_dir rc
  case_dir=$(make_forgejo_case forgejo-confirm-retry)
  printf '2\n' > "$case_dir/tea-post-merge-view-failures"

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "forgejo-confirm-retry: a landed merge must not fail on a transient read-back failure"
  [ -e "$case_dir/tea-merged" ] || fail "forgejo-confirm-retry: the mock did not record the merge"
  [ "$(cat "$case_dir/tea-post-merge-view-failures")" = 0 ] \
    || fail "forgejo-confirm-retry: the confirmation read was not retried"
  [ "$(sed -n 6p "$case_dir/state/task-x1.merge-authority" 2>/dev/null || true)" = attended ] \
    || fail "forgejo-confirm-retry: the merge authority was not persisted: $(cat "$case_dir/state/task-x1.merge-authority" 2>/dev/null || true)"
  if grep -q "did not confirm" "$case_dir/stderr"; then
    fail "forgejo-confirm-retry: a landed merge was reported as unconfirmed"
  fi
  pass "fm-pr-merge retries a failed Forgejo confirmation read and persists the merge authority"
}

test_forgejo_merge_method_and_extra_args() {
  local case_dir rc merge_line style variant

  # With no method named, the repository's own default_merge_style decides,
  # whichever style it is.
  for style in squash rebase merge; do
    case_dir=$(make_forgejo_case "forgejo-default-method-$style")
    printf '{"default_merge_style":"%s"}\n' "$style" > "$case_dir/tea-repo.json"
    run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
      > "$case_dir/stdout" 2> "$case_dir/stderr" \
      || fail "forgejo-default-method-$style: an unqualified merge should succeed: $(cat "$case_dir/stderr")"
    [ "$(cat "$case_dir/tea-merge-do" 2>/dev/null)" = "$style" ] \
      || fail "forgejo-default-method-$style: the unqualified merge did not use the repository's default style"
  done

  # A named method wins without the repository read deciding anything.
  case_dir=$(make_forgejo_case forgejo-named-beats-default)
  printf '{"default_merge_style":"rebase"}\n' > "$case_dir/tea-repo.json"
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "forgejo-named-beats-default: --merge should succeed"
  [ "$(cat "$case_dir/tea-merge-do" 2>/dev/null)" = merge ] \
    || fail "forgejo-named-beats-default: a named method was overridden by the repository default"

  # An unreadable or unrecognized default refuses before any merge.
  for variant in unreadable unknown missing; do
    case_dir=$(make_forgejo_case "forgejo-default-$variant")
    case "$variant" in
      unreadable) : > "$case_dir/tea-repo-fails" ;;
      unknown) printf '{"default_merge_style":"manually-merged"}\n' > "$case_dir/tea-repo.json" ;;
      missing) printf '{"message":"not found"}\n' > "$case_dir/tea-repo.json" ;;
    esac
    set +e
    run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "forgejo-default-$variant: a merge with no readable default style must be refused"
    assert_grep "the repository's default merge style could not be read" "$case_dir/stderr" \
      "forgejo-default-$variant: refusal did not name the unreadable default style"
    [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
      || fail "forgejo-default-$variant: a merge was attempted without a readable default style"
  done

  case_dir=$(make_forgejo_case forgejo-squash-method)
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" -- --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "forgejo-squash-method: --squash should succeed"
  [ "$(cat "$case_dir/tea-merge-do" 2>/dev/null)" = squash ] \
    || fail "forgejo-squash-method: --squash did not select Do=squash"

  case_dir=$(make_forgejo_case forgejo-unsupported-arg)
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" -- --admin-something-unrecognized \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "forgejo-unsupported-arg: an unrecognized extra argument must be refused"
  assert_grep 'extra merge arguments are not yet supported for Forgejo merges' "$case_dir/stderr" \
    "forgejo-unsupported-arg: refusal did not name the unsupported-argument reason"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "forgejo-unsupported-arg: a merge was attempted despite the unsupported argument"

  pass "fm-pr-merge maps --squash/--rebase to Forgejo's Do field, defaults to the repository's default merge style, and refuses any other extra argument"
}

test_gitlab_head_override_args_refuse_before_recording() {
  local case_dir rc
  case_dir=$(make_gitlab_case gitlab-head-override)

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" -- --sha "$MR_STALE_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "gitlab-head-override: fm-pr-merge should refuse a caller head override"
  assert_grep 'extra merge arguments must not override the head commit' "$case_dir/stderr" \
    "gitlab-head-override: refusal did not explain the head override"
  assert_no_grep "pr=$MR_URL" "$case_dir/state/task-x1.meta" \
    "gitlab-head-override: the URL was recorded before rejecting the head override"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "gitlab-head-override: a head override armed a merge poll"
  [ ! -s "$case_dir/glab.log" ] || fail "gitlab-head-override: glab was invoked despite the head override"
  pass "fm-pr-merge refuses a GitLab head override before recording state"
}

test_github_still_forwards_sha_arg() {
  local case_dir rc
  case_dir=$(make_case github-sha-arg)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" dddddddddddddddddddddddddddddddddddddddd
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/44 -- --sha abc123 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-sha-arg: a caller --sha must be refused on GitHub too"
  assert_grep 'extra merge arguments must not override the head commit' "$case_dir/stderr" \
    "github-sha-arg: refusal did not name the head override"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-sha-arg: gh pr merge ran despite the head override"
  pass "fm-pr-merge refuses a caller --sha on GitHub because the head comes from the live read"
}

# --- durable merge outcome ---------------------------------------------------
# A merge that lands must leave a record outside the merging agent's memory.
# bin/fm-merge-outcome-lib.sh owns where that record goes; these cases pin the
# behavior through the real merge entrypoint.

# make_home_case <name> [<route> [<parent-home>]]: a case dir whose home is a
# secondmate home bound to a parent, or a plain main home when no route is
# given. Echoes the case dir; the home is "$case_dir/home".
make_home_case() {
  local name=$1 route=${2:-} parent=${3:-} case_dir home
  case_dir=$(make_case "$name")
  home="$case_dir/home"
  mkdir -p "$home" "$case_dir/wt"
  if [ -n "$route" ]; then
    printf '%s\n' mate-x >"$home/.fm-secondmate-home"
    {
      printf 'schema=fm-secondmate-parent.v1\n'
      printf 'route=%s\n' "$route"
      [ "$route" != local ] || printf 'parent_home=%s\n' "$parent"
    } >"$home/.fm-secondmate-parent"
  fi
  printf '%s\n' "$case_dir"
}

parent_reply_lines() {  # <file> <url>
  grep -c -F "$2" "$1" 2>/dev/null || true
}

test_secondmate_merge_reports_upward_once() {
  local case_dir replies url
  url=https://github.com/example/repo/pull/61
  case_dir=$(make_home_case secondmate-merge-reports remote)
  add_gh_mocks "$case_dir" 5555555555555555555555555555555555555555
  : >"$case_dir/gh-axi.log"
  replies="$case_dir/state/parent-replies.status"

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout" 2>"$case_dir/stderr" || fail "secondmate-merge-reports: merge failed"

  assert_grep "done [key=merged-task-x1]: merged task-x1 $url" <(sed -E 's/ \[at=[0-9]+\]//' "$replies") \
    "secondmate-merge-reports: the landed PR was not reported upward"
  [ "$(grep -c 'merged-task-x1' "$replies")" -eq 1 ] \
    || fail "secondmate-merge-reports: one merge produced more than one upward merge line"
  # The merge path registers the PR first, and that registration publishes the
  # child's ready line on the same channel from fm-pr-check itself.
  assert_grep "done [key=child-pr-task-x1]: child task-x1 PR ready: $url" <(sed -E 's/ \[at=[0-9]+\]//' "$replies") \
    "secondmate-merge-reports: the registration's ready line was not reported upward"

  # The same merge again: the forge accepts it in this fixture, so only the
  # at-most-once contract can keep the parent from being told twice.
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout2" 2>"$case_dir/stderr2" || fail "secondmate-merge-reports: repeat merge failed"
  [ "$(grep -c 'merged-task-x1' "$replies")" -eq 1 ] \
    || fail "secondmate-merge-reports: a repeat merge of the same PR duplicated the upward line"
  [ "$(parent_reply_lines "$replies" "$url")" -eq 2 ] \
    || fail "secondmate-merge-reports: a repeat merge changed the upward lines: $(cat "$replies")"
  pass "a merge a secondmate home performs itself is reported upward exactly once"
}

test_secondmate_merge_reports_on_the_local_route() {
  local case_dir parent_status url
  url=https://github.com/example/repo/pull/62
  case_dir=$(make_home_case secondmate-merge-local local "$TMP_ROOT/secondmate-merge-local/parent")
  mkdir -p "$TMP_ROOT/secondmate-merge-local/parent/state"
  add_gh_mocks "$case_dir" 6666666666666666666666666666666666666666
  : >"$case_dir/gh-axi.log"
  parent_status="$TMP_ROOT/secondmate-merge-local/parent/state/mate-x.status"

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout" 2>"$case_dir/stderr" || fail "secondmate-merge-local: merge failed"

  assert_grep "done [key=merged-task-x1]: merged task-x1 $url" <(sed -E 's/ \[at=[0-9]+\]//' "$parent_status") \
    "secondmate-merge-local: the landed PR did not reach the parent home's channel"
  [ ! -e "$case_dir/state/parent-replies.status" ] \
    || fail "secondmate-merge-local: a local-route report also wrote the remote reply channel"
  pass "a locally routed secondmate home reports the landed PR into its parent's own channel"
}

test_secondmate_merge_line_carries_the_task_corrs() {
  local case_dir replies url a b c d
  url=https://github.com/example/repo/pull/64
  a=0123456789abcdef
  b=fedcba9876543210
  c=00112233445566aa
  d=abcdefabcdef0123
  case_dir=$(make_home_case secondmate-merge-corrs remote)
  add_gh_mocks "$case_dir" 7777777777777777777777777777777777777777
  : >"$case_dir/gh-axi.log"
  replies="$case_dir/state/parent-replies.status"
  mkdir -p "$case_dir/state"
  # The mate already tied two requests to task-x1 on its keyed lines, one of
  # them twice and once in upper case; another task's corr, a key that only
  # shares the prefix, and a key merely mentioned deep in a note must not be
  # carried.
  {
    printf 'working [key=task-x1] [corr=%s] [at=1]: dispatched\n' "$a"
    printf 'working [key=task-x1-docs] [corr=%s] [at=2]: a different task\n' "$c"
    printf 'done [key=task-x2] [corr=%s] [at=3]: another task\n' "$c"
    printf 'working [at=4]: note naming [key=task-x1] [corr=%s] in prose\n' "$c"
    printf 'working [key=task-x1] [corr=%s] [at=5]: reposted\n' "$(printf '%s' "$a" | tr 'a-f' 'A-F')"
    # Bare tokens one space apart, plus a longer value and a prefixed token
    # that are not corr tokens at all.
    printf 'working [key=task-x1] [at=6]: corr=%s corr=%s xcorr=%s corr=%s0\n' "$b" "$d" "$c" "$c"
  } >"$replies"

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout" 2>"$case_dir/stderr" || fail "secondmate-merge-corrs: merge failed"

  assert_grep "done [key=merged-task-x1] [corr=$a] [corr=$b] [corr=$d]: merged task-x1 $url" \
    <(sed -E 's/ \[at=[0-9]+\]//' "$replies") \
    "secondmate-merge-corrs: the merged line did not carry every corr recorded for the task: $(cat "$replies")"
  [ "$(grep 'merged-task-x1' "$replies" | grep -c "$c")" -eq 0 ] \
    || fail "secondmate-merge-corrs: the merged line carried a corr that belongs to other work"
  pass "a secondmate's merged line carries every corr its keyed lines recorded for the task"
}

test_secondmate_merge_retry_with_new_corrs_reports_once() {
  local case_dir replies url
  url=https://github.com/example/repo/pull/65
  case_dir=$(make_home_case secondmate-merge-retry-corrs remote)
  add_gh_mocks "$case_dir" 8888888888888888888888888888888888888888
  : >"$case_dir/gh-axi.log"
  replies="$case_dir/state/parent-replies.status"
  mkdir -p "$case_dir/state"
  # An earlier attempt published the merged line but never committed its
  # notified marker, and the mate tied a request to the task since then.
  {
    printf 'done [key=merged-task-x1] [at=1]: merged task-x1 %s\n' "$url"
    printf 'working [key=task-x1] [corr=0123456789abcdef] [at=2]: dispatched\n'
  } >"$replies"

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout" 2>"$case_dir/stderr" || fail "secondmate-merge-retry-corrs: merge failed"

  [ "$(grep -c 'key=merged-task-x1' "$replies")" -eq 1 ] \
    || fail "secondmate-merge-retry-corrs: a retry whose corr set changed posted a second merged line: $(cat "$replies")"
  pass "a retried merge outcome whose corr tags changed is not posted twice"
}

test_failed_merge_reports_nothing() {
  local case_dir rc
  case_dir=$(make_home_case failed-merge-silent remote)
  add_gh_mocks_merge_fails "$case_dir"
  : >"$case_dir/gh-axi.log"

  set +e
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/63 \
    >"$case_dir/stdout" 2>"$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "failed-merge-silent: a failed merge should propagate"
  # The registration's ready line is a fact of its own; only a merge line
  # would misreport the unlanded merge.
  assert_no_grep 'merged-task-x1' "$case_dir/state/parent-replies.status" \
    "failed-merge-silent: a merge that never landed was reported as landed"
  pass "a refused or failed merge reports no outcome"
}

test_gitlab_refusal_reports_nothing() {
  local case_dir rc
  case_dir=$(make_gitlab_case gitlab-refusal-silent state=merged)
  mkdir -p "$case_dir/home"
  printf '%s\n' mate-x >"$case_dir/home/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=remote\n' >"$case_dir/home/.fm-secondmate-parent"

  set +e
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    >"$case_dir/stdout" 2>"$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "gitlab-refusal-silent: a refused GitLab merge should exit non-zero"
  # Registration succeeds before the later GitLab pre-merge refusal, so the
  # PR-ready fact is expected; only a merged outcome would be false.
  assert_no_grep 'merged-task-x1' "$case_dir/state/parent-replies.status" \
    "gitlab-refusal-silent: a refused merge request was reported as landed"
  pass "a GitLab merge refused before the forge call reports no outcome"
}

test_gitlab_merge_reports_upward() {
  local case_dir url
  case_dir=$(make_gitlab_case gitlab-merge-reports)
  mkdir -p "$case_dir/home"
  printf '%s\n' mate-x >"$case_dir/home/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=remote\n' >"$case_dir/home/.fm-secondmate-parent"
  url=$MR_URL

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout" 2>"$case_dir/stderr" || fail "gitlab-merge-reports: merge failed"

  assert_grep "done [key=merged-task-x1]: merged task-x1 $url" \
    <(sed -E 's/ \[at=[0-9]+\]//' "$case_dir/state/parent-replies.status") \
    "gitlab-merge-reports: a landed merge request was not reported upward"
  pass "a landed GitLab merge request is reported upward on the same channel"
}

test_queued_gitlab_merge_leaves_the_poll_armed() {
  local case_dir
  case_dir=$(make_gitlab_case queued-gitlab-merge)
  mkdir -p "$case_dir/home"
  : >"$case_dir/glab-stays-open"

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    >"$case_dir/stdout" 2>"$case_dir/stderr" \
    || fail "queued-gitlab-merge: accepted merge command failed"

  assert_absent "$case_dir/state/.wake-queue" \
    "queued-gitlab-merge: a queued merge was reported as landed"
  [ -f "$case_dir/state/task-x1.check.sh" ] \
    || fail "queued-gitlab-merge: the merge poll was not left armed"
  [ ! -e "$case_dir/state/task-x1.pr-poll-merge-notified" ] \
    || fail "queued-gitlab-merge: a queued merge was marked as reported"
  pass "a queued GitLab merge stays silent and leaves confirmation to the armed poll"
}

# The helm that ran the merge already holds its receipt on stdout, so an
# attended merge it made itself queues no wake that would hand it a second turn
# for the same event. Away-posture merges and merges this home only observed
# keep their wake: there the queue is the only record the captain gets.
test_attended_main_home_merge_queues_no_wake() {
  local case_dir url
  url=https://github.com/example/repo/pull/64
  case_dir=$(make_home_case main-merge-no-wake)
  add_gh_mocks "$case_dir" 7777777777777777777777777777777777777777
  : >"$case_dir/gh-axi.log"

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout" 2>"$case_dir/stderr" || fail "main-merge-no-wake: merge failed"

  assert_grep "verified: $url is merged" "$case_dir/stdout" \
    "main-merge-no-wake: the merging helm got no receipt on its own output"
  if [ -e "$case_dir/state/.wake-queue" ]; then
    assert_no_grep "merge landed: task-x1 $url" "$case_dir/state/.wake-queue" \
      "main-merge-no-wake: the helm's own attended merge queued a merge-landed wake"
  fi
  [ -f "$case_dir/state/task-x1.pr-poll-merge-notified" ] \
    || fail "main-merge-no-wake: the merge was not marked reported, so the poll would wake for it later"
  assert_absent "$case_dir/state/parent-replies.status" \
    "main-merge-no-wake: a main home wrote a parent reply channel it does not have"

  case_dir=$(make_home_case main-merge-away-wake)
  add_gh_mocks "$case_dir" 7777777777777777777777777777777777777777
  : >"$case_dir/gh-axi.log"
  write_away_record "$case_dir" --words 'merge it when green'
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout" 2>"$case_dir/stderr" || fail "main-merge-away-wake: merge failed"
  [ "$(grep -c -F "merge landed: task-x1 $url away" "$case_dir/state/.wake-queue")" -eq 1 ] \
    || fail "main-merge-away-wake: an away-posture merge left no single durable wake for the return brief"
  pass "an attended merge the helm makes itself queues no wake, while an away-posture merge still leaves one"
}

test_queued_github_merge_leaves_the_poll_armed() {
  local case_dir url
  url=https://github.com/example/repo/pull/66
  case_dir=$(make_home_case queued-github-merge)
  add_gh_mocks "$case_dir" 9999999999999999999999999999999999999999
  write_github_outcome "$case_dir" OPEN false true main
  : >"$case_dir/gh-axi.log"

  FM_TEST_GH_MERGE_STATE=open FM_TEST_HOME="$case_dir/home" \
    run_pr_merge "$case_dir" task-x1 "$url" \
      >"$case_dir/stdout" 2>"$case_dir/stderr" \
    || fail "queued-github-merge: accepted merge command failed"

  assert_absent "$case_dir/state/.wake-queue" \
    "queued-github-merge: a queued merge was reported as landed"
  [ -f "$case_dir/state/task-x1.check.sh" ] \
    || fail "queued-github-merge: the merge poll was not left armed"
  [ ! -e "$case_dir/state/task-x1.pr-poll-merge-notified" ] \
    || fail "queued-github-merge: a queued merge was marked as reported"
  pass "a queued GitHub merge stays silent and leaves confirmation to the armed poll"
}

test_distinct_merged_prs_keep_distinct_wakes() {
  local case_dir first_url second_url
  first_url=https://github.com/example/repo/pull/68
  second_url=https://github.com/example/repo/pull/69
  case_dir=$(make_home_case distinct-merge-wakes)
  add_gh_mocks "$case_dir" bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  : >"$case_dir/gh-axi.log"
  write_away_record "$case_dir" --words 'merge both when green'

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$first_url" \
    >"$case_dir/stdout-1" 2>"$case_dir/stderr-1" \
    || fail "distinct-merge-wakes: first merge failed"
  rm -f "$case_dir/state/task-x1.check.sh" \
    "$case_dir/state/task-x1.pr-poll" \
    "$case_dir/state/task-x1.pr-poll-registration"
  # The first PR's merge is already confirmed (the notified marker
  # fm_merge_outcome_report wrote), so the task's next PR is accepted with
  # pr= still bound to the first URL; no hand-edit of the recorded identity.
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$second_url" \
    >"$case_dir/stdout-2" 2>"$case_dir/stderr-2" \
    || fail "distinct-merge-wakes: second merge failed"

  [ "$(grep -c -F "$first_url" "$case_dir/state/.wake-queue")" -eq 1 ] \
    || fail "distinct-merge-wakes: first merge wake was missing or duplicated"
  [ "$(grep -c -F "$second_url" "$case_dir/state/.wake-queue")" -eq 1 ] \
    || fail "distinct-merge-wakes: second merge wake was missing or duplicated"
  FM_STATE_OVERRIDE="$case_dir/state" "$ROOT/bin/fm-wake-drain.sh" \
    >"$case_dir/drain.out" 2>"$case_dir/drain.err" \
    || fail "distinct-merge-wakes: wake drain failed"
  assert_grep "$first_url" "$case_dir/drain.out" \
    "distinct-merge-wakes: queue deduplication collapsed the first PR"
  assert_grep "$second_url" "$case_dir/drain.out" \
    "distinct-merge-wakes: queue deduplication collapsed the second PR"
  pass "distinct merged PRs for one task retain distinct captain-facing wakes"
}

test_uncommitted_marker_retry_is_never_silent() {
  local case_dir url count
  url=https://github.com/example/repo/pull/67
  case_dir=$(make_home_case uncommitted-wake-retry)
  add_gh_mocks "$case_dir" aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  : >"$case_dir/gh-axi.log"
  write_away_record "$case_dir" --words 'merge it when green'
  cat >"$case_dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
case "${!#}" in
  *.pr-poll-merge-notified)
    if mkdir "$FM_TEST_MARKER_FAILURE.claim" 2>/dev/null; then
      exit 1
    fi
    ;;
esac
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$case_dir/fakebin/mv"
  export FM_TEST_MARKER_FAILURE="$case_dir/marker-failure"
  export FM_TEST_REAL_MV
  FM_TEST_REAL_MV=$(command -v mv)

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout-1" 2>"$case_dir/stderr-1" \
    || fail "uncommitted-wake-retry: landed merge was reported as failed"
  assert_grep 'could not record the outcome' "$case_dir/stderr-1" \
    "uncommitted-wake-retry: failed marker commit was not loud"
  [ -f "$case_dir/state/task-x1.check.sh" ] \
    || fail "uncommitted-wake-retry: failed commit disarmed the retry poll"
  count=$(grep -c -F "$url" "$case_dir/state/.wake-queue")
  [ "$count" -ge 1 ] \
    || fail "uncommitted-wake-retry: failed marker commit lost the durable outcome"
  [ ! -e "$case_dir/state/task-x1.pr-poll-merge-notified" ] \
    || fail "uncommitted-wake-retry: failed marker commit was treated as complete"

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout-2" 2>"$case_dir/stderr-2" \
    || fail "uncommitted-wake-retry: retry failed"
  unset FM_TEST_MARKER_FAILURE FM_TEST_REAL_MV
  count=$(grep -c -F "$url" "$case_dir/state/.wake-queue")
  [ "$count" -ge 1 ] \
    || fail "uncommitted-wake-retry: retry left the merge silent"
  [ -f "$case_dir/state/task-x1.pr-poll-merge-notified" ] \
    || fail "uncommitted-wake-retry: retry did not commit the canonical marker"
  pass "an uncommitted marker retry preserves at least one durable outcome"
}

test_secondmate_without_parent_binding_is_loud() {
  local case_dir rc url
  url=https://github.com/example/repo/pull/65
  case_dir=$(make_home_case unbound-secondmate)
  add_gh_mocks "$case_dir" 8888888888888888888888888888888888888888
  : >"$case_dir/gh-axi.log"
  # A secondmate identity with no parent binding: exactly the seeding gap that
  # let three real merges land in silence.
  printf '%s\n' mate-x >"$case_dir/home/.fm-secondmate-home"

  set +e
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout" 2>"$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "unbound-secondmate: the merge itself landed and must not be reported as failed"
  assert_grep 'could not report it upward' "$case_dir/stderr" \
    "unbound-secondmate: a merge that could not be reported upward said nothing about it"
  assert_absent "$case_dir/state/.wake-queue" \
    "unbound-secondmate: a secondmate home fell back to the main-home record"
  pass "a secondmate home that cannot report upward says so instead of merging in silence"
}

# The merge gate asks whether the task is still held for the captain. A home
# that carries no backlog records no captain calls at all, so nothing can be
# held and the merge must proceed; a backlog that EXISTS but cannot be read may
# hide a live hold, so that one must refuse. The two states are distinct and
# only the second is a refusal.
test_absent_backlog_still_merges() {
  local case_dir rc
  case_dir=$(make_case absent-backlog-merges)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 6161616161616161616161616161616161616161
  : > "$case_dir/gh-axi.log"
  rm -f "$case_dir/home/data/backlog.md"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/61 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "absent-backlog-merges: a home with no backlog must still merge"
  assert_no_grep 'held for the captain' "$case_dir/stderr" \
    "absent-backlog-merges: an absent backlog was read as a captain hold"
  assert_logged_gh_merge "$case_dir" 61 example/repo --squash
  pass "fm-pr-merge proceeds when the home carries no backlog at all"
}

test_unreadable_backlog_refuses_the_merge() {
  local case_dir rc
  case_dir=$(make_case unreadable-backlog-refuses)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 6262626262626262626262626262626262626262
  : > "$case_dir/gh-axi.log"
  chmod 000 "$case_dir/home/data/backlog.md"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/62 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  chmod 644 "$case_dir/home/data/backlog.md"

  expect_code 1 "$rc" "unreadable-backlog-refuses: an unreadable authority record must refuse"
  assert_grep 'refusing to merge' "$case_dir/stderr" \
    "unreadable-backlog-refuses: the refusal did not say it refused to merge"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "unreadable-backlog-refuses: the forge merge ran despite an unreadable record"
  pass "fm-pr-merge refuses when the backlog exists but cannot be read"
}

test_unreadable_backend_config_refuses_the_merge() {
  local case_dir rc
  case_dir=$(make_case unreadable-backend-config-refuses)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 6363636363636363636363636363636363636363
  : > "$case_dir/gh-axi.log"
  rm -f "$case_dir/home/data/backlog.md"
  chmod 000 "$case_dir/home/.tasks.toml"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/63 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  chmod 644 "$case_dir/home/.tasks.toml"

  expect_code 1 "$rc" "unreadable-backend-config-refuses: an unreadable authority route must refuse"
  assert_grep 'tasks-axi backend configuration cannot be read' "$case_dir/stderr" \
    "unreadable-backend-config-refuses: the unreadable authority route was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "unreadable-backend-config-refuses: the forge merge ran despite an unreadable authority route"
  pass "fm-pr-merge refuses when its configured backend cannot be read"
}

test_unreadable_user_backend_config_refuses_the_merge() {
  local case_dir rc user_config
  case_dir=$(make_case unreadable-user-backend-config-refuses)
  user_config="$case_dir/user-home/.tasks-axi/config.toml"
  mkdir -p "$case_dir/wt" "${user_config%/*}"
  add_gh_mocks "$case_dir" 6464646464646464646464646464646464646464
  : > "$case_dir/gh-axi.log"
  rm -f "$case_dir/home/.tasks.toml" "$case_dir/home/data/backlog.md"
  printf '%s\n' 'backend = "beads"' > "$user_config"
  chmod 000 "$user_config"

  set +e
  FM_TEST_USER_HOME="$case_dir/user-home" \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/64 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  chmod 644 "$user_config"

  expect_code 1 "$rc" "unreadable-user-backend-config-refuses: an unreadable authority route must refuse"
  assert_grep "tasks-axi backend configuration cannot be read at $user_config" "$case_dir/stderr" \
    "unreadable-user-backend-config-refuses: the unreadable authority route was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "unreadable-user-backend-config-refuses: the forge merge ran despite an unreadable authority route"
  pass "fm-pr-merge refuses when its user backend configuration cannot be read"
}

test_untraversable_user_backend_config_directory_refuses_the_merge() {
  local case_dir rc user_config
  case_dir=$(make_case untraversable-user-backend-config-directory-refuses)
  user_config="$case_dir/user-home/.tasks-axi/config.toml"
  mkdir -p "$case_dir/wt" "${user_config%/*}"
  add_gh_mocks "$case_dir" 6666666666666666666666666666666666666666
  : > "$case_dir/gh-axi.log"
  rm -f "$case_dir/home/.tasks.toml" "$case_dir/home/data/backlog.md"
  printf '%s\n' 'backend = "beads"' > "$user_config"
  chmod 000 "${user_config%/*}"

  set +e
  FM_TEST_USER_HOME="$case_dir/user-home" \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/66 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  chmod 755 "${user_config%/*}"

  expect_code 1 "$rc" "untraversable-user-backend-config-directory-refuses: an unreadable authority route must refuse"
  assert_grep "tasks-axi backend configuration cannot be read at $user_config" "$case_dir/stderr" \
    "untraversable-user-backend-config-directory-refuses: the unreadable authority route was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "untraversable-user-backend-config-directory-refuses: the forge merge ran despite an unreadable authority route"
  pass "fm-pr-merge refuses when its user backend configuration directory cannot be traversed"
}

test_absent_user_backend_config_directory_and_backlog_still_merge() {
  local case_dir rc
  case_dir=$(make_case absent-user-backend-config-directory-and-backlog-merges)
  mkdir -p "$case_dir/wt" "$case_dir/user-home"
  add_gh_mocks "$case_dir" 6767676767676767676767676767676767676767
  : > "$case_dir/gh-axi.log"
  rm -f "$case_dir/home/.tasks.toml" "$case_dir/home/data/backlog.md"

  set +e
  FM_TEST_USER_HOME="$case_dir/user-home" \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/67 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "absent-user-backend-config-directory-and-backlog-merges: sound defaults and no backlog must permit merging"
  [ "$(grep -c '^pr merge ' "$case_dir/gh.log")" -eq 1 ] \
    || fail "absent-user-backend-config-directory-and-backlog-merges: the forge must merge exactly once"
  assert_logged_gh_merge "$case_dir" 67 example/repo --squash
  pass "fm-pr-merge proceeds once when its user configuration directory and backlog are genuinely absent"
}

test_backend_override_bypasses_unreadable_user_config() {
  local case_dir rc user_config
  case_dir=$(make_case backend-override-bypasses-unreadable-user-config)
  user_config="$case_dir/user-home/.tasks-axi/config.toml"
  mkdir -p "$case_dir/wt" "${user_config%/*}"
  add_gh_mocks "$case_dir" 6565656565656565656565656565656565656565
  : > "$case_dir/gh-axi.log"
  rm -f "$case_dir/home/.tasks.toml" "$case_dir/home/data/backlog.md"
  printf '%s\n' 'backend = "beads"' > "$user_config"
  chmod 000 "$user_config"

  set +e
  TASKS_AXI_BACKEND=markdown FM_TEST_USER_HOME="$case_dir/user-home" \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/65 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  chmod 644 "$user_config"

  expect_code 0 "$rc" "backend-override-bypasses-unreadable-user-config: an explicit backend must bypass config"
  assert_logged_gh_merge "$case_dir" 65 example/repo --squash
  pass "fm-pr-merge honors a backend override over an unreadable user configuration"
}

test_github_zero_exit_queue_required_refuses_with_exact_retry
test_github_closed_unqueued_outcome_omits_retry_flags
test_github_agreeing_queue_rules_keep_retry_guidance
test_github_conflicting_queue_rules_report_ambiguity
test_direct_session_merges_through_every_gate
test_direct_session_keeps_the_head_check_and_review_guards
test_direct_session_leaves_task_prs_and_captain_calls_alone
test_direct_already_merged_pr_reports_what_landed
test_direct_merge_reports_the_forge_read_back
test_direct_merge_says_how_the_change_goes_live
test_direct_merge_syncs_a_named_project
test_direct_landing_leaves_the_other_forms_alone
test_verified_merge_records_pr_and_head
test_later_rulings_are_listed_without_blocking_the_merge
test_home_patch_is_noted_then_applied_after_an_attended_merge
test_home_patch_waits_on_a_failed_away_or_companion_merge
test_recorded_companion_pr_merges_without_rebinding_the_task
test_pr_metadata_is_recorded_before_the_forge_call
test_merge_failure_propagates_after_recording
test_github_open_unqueued_outcome_refuses
test_github_mergeable_unknown_retries_then_succeeds
test_github_transient_refusal_of_a_clean_pr_is_retried
test_github_mergeable_unknown_exhausts_bound_and_reports_pending
test_github_mergeable_unknown_retry_rechecks_checks
test_github_mergeable_conflicting_is_not_retried
test_github_unreadable_outcome_keeps_pr_bookkeeping
test_github_refusal_quotes_the_forge_output
test_github_unreadable_outcome_refusal_quotes_the_forge_output
test_github_accepted_queue_flags_do_not_echo_back_the_same_command
test_github_mismatched_queue_flags_still_name_the_retry
test_github_unrecognised_queue_method_still_names_the_queue
test_github_unreadable_queue_rules_are_not_reported_as_no_queue
test_github_plan_gated_403_reads_as_no_queue
test_github_no_queue_rule_says_nothing_about_a_queue
test_github_unmerged_fallback_cannot_replace_queue_aware_read
test_github_auto_merge_without_queue_refuses_legibly
test_github_failed_merge_never_claims_armed_auto_merge
test_github_failed_merge_with_queue_flags_never_claims_acceptance
test_github_failed_gh_read_falls_back_to_gh_axi
test_github_failed_merge_names_an_observed_landed_state
test_github_without_gh_still_uses_gh_axi_merge
test_github_without_gh_failed_read_keeps_bookkeeping
test_github_merged_outcome_is_verified
test_github_verified_merge_fast_forwards_the_project
test_merge_says_a_live_post_update_already_ran
test_merge_gives_no_receipt_for_a_failed_post_update
test_failed_merge_does_not_sync_the_project
test_github_verified_merge_requires_poll_recording
test_github_queued_outcome_is_verified
test_github_queue_required_refusal_names_retry_flags
test_extra_merge_args_forwarded
test_missing_meta_refuses_before_merge
test_malformed_url_refuses_before_merge
test_help_prints_usage_and_exits_zero
test_rejects_unsafe_url_segments_before_recording
test_repo_override_args_refuse_before_recording
test_bundled_repo_override_args_refuse_before_recording
test_explicit_merge_method_not_overridden
test_method_equals_merge_method_not_overridden
test_parses_pr_url_for_gh_axi
test_github_still_forwards_sha_arg
test_gitlab_url_resolves_and_merges
test_gitlab_host_comes_from_the_url
test_gitlab_imposes_no_merge_method
test_gitlab_extra_args_forwarded
test_gitlab_merge_failure_propagates
test_gitlab_each_condition_refuses_independently
test_gitlab_reports_every_failing_condition
test_gitlab_stale_recorded_head_is_reported
test_gitlab_unreadable_state_refuses
test_gitlab_invalid_head_refuses
test_gitlab_missing_tool_refuses_before_recording
test_forgejo_url_resolves_and_merges
test_forgejo_login_resolves_from_the_host
test_forgejo_refuses_when_login_is_ambiguous
test_forgejo_each_condition_refuses_independently
test_forgejo_unconfigured_ci_refuses_as_none
test_forgejo_combined_status_reads_every_page
test_forgejo_stale_recorded_head_is_reported
test_forgejo_invalid_head_refuses
test_forgejo_missing_tool_refuses_before_recording
test_forgejo_rejected_merge_is_never_trusted_by_exit_status
test_forgejo_transient_confirm_read_failure_still_persists_authority
test_forgejo_merge_method_and_extra_args
test_gitlab_head_override_args_refuse_before_recording
test_secondmate_merge_reports_upward_once
test_secondmate_merge_reports_on_the_local_route
test_secondmate_merge_line_carries_the_task_corrs
test_secondmate_merge_retry_with_new_corrs_reports_once
test_gitlab_merge_reports_upward
test_queued_gitlab_merge_leaves_the_poll_armed
test_failed_merge_reports_nothing
test_gitlab_refusal_reports_nothing
test_attended_main_home_merge_queues_no_wake
test_queued_github_merge_leaves_the_poll_armed
test_distinct_merged_prs_keep_distinct_wakes
test_uncommitted_marker_retry_is_never_silent
test_secondmate_without_parent_binding_is_loud
test_absent_backlog_still_merges
test_unreadable_backlog_refuses_the_merge
test_unreadable_backend_config_refuses_the_merge
test_unreadable_user_backend_config_refuses_the_merge
test_untraversable_user_backend_config_directory_refuses_the_merge
test_absent_user_backend_config_directory_and_backlog_still_merge
test_backend_override_bypasses_unreadable_user_config

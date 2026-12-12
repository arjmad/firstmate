#!/usr/bin/env bash
# Tests for bin/fm-pr-merge.sh: the merge gates: required checks and their
# supersession, the --allow-red, --allow-missing and --allow-no-pipeline
# waivers, draft state, away and branch authority, quiet records, and the
# code-review gate.
# Shared fixtures live in tests/pr-merge-helpers.sh; the core merge cases
# live in tests/fm-pr-merge.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/pr-merge-helpers.sh"

# One CheckRun a workflow run published, linked to that run the way GitHub
# reports it. Args: run_id, then check_run's own arguments.
workflow_check() {
  local run=$1
  shift
  check_run "$@" | jq -c --arg u "https://github.com/example/repo/actions/runs/$run/job/${run}01" '.detailsUrl = $u'
}

# The workflow runs GitHub lists at the head. Args: case_dir <run-json>...
write_github_workflow_runs() {
  local case_dir=$1
  shift
  printf '%s\n' "$@" | jq -sc '{total_count: length, workflow_runs: .}' > "$case_dir/github-workflow-runs.json"
}

# One workflow run as the REST API reports it.
# Args: id run_number conclusion started [jq edit of the object]
workflow_run() {
  jq -nc --argjson id "$1" --argjson number "$2" --arg conclusion "$3" --arg started "$4" \
    '{id: $id, run_number: $number, workflow_id: 7, event: "pull_request",
      pull_requests: [{number: 90}], head_sha: "'"$(printf 'ab%.0s' {1..20})"'", status: "completed",
      conclusion: $conclusion, run_started_at: $started} | '"${5:-.}"
}

status_context() {
  local name=$1 state=$2
  printf '{"__typename":"StatusContext","context":"%s","state":"%s"}' "$name" "$state"
}

# Live GitHub JSON whose rollup holds the given entries verbatim, so a test can
# put several runs of one check name at the same head the way GitHub does after
# it cancels a pull request's in-flight run and re-triggers it. mergeStateStatus
# stays CLEAN because that is what GitHub reports for exactly this case.
# Args: case_dir head_sha <rollup-entry-json>...
write_github_rollup_json() {
  local case_dir=$1 head=$2 entry rollup=''
  shift 2
  for entry in "$@"; do
    rollup="${rollup:+$rollup,}$entry"
  done
  printf '%s\n' "$head" > "$case_dir/github-head"
  cat > "$case_dir/github-view.json" <<JSON
{"state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefOid":"$head","baseRefName":"main","statusCheckRollup":[$rollup]}
JSON
}

# The practical effect of the fix: while away, a private repository's plan-gated 403
# must no longer refuse the merge the way any other unreadable queue response
# does.
test_away_plan_gated_403_does_not_block_the_merge() {
  local case_dir rc url head
  head=cececececececececececececececececececece
  url=https://github.com/example/repo/pull/91
  case_dir=$(make_case away-plan-gated-403)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  printf 'gh: Upgrade to GitHub Pro or make this repository public to enable this feature (HTTP 403)\n' \
    > "$case_dir/github-rules-fail-body"
  printf '\nyolo=on\n' >> "$case_dir/state/task-x1.meta"
  write_away_record "$case_dir"
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "away-plan-gated-403: a private repo's plan-gated 403 must not block an away merge"
  assert_logged_gh_merge "$case_dir" 91 example/repo --squash
  pass "away merge proceeds on a plan-gated 403 because that repository cannot have a merge queue"
}

test_github_red_checks_refuse_and_allow_red_waives_named() {
  local case_dir rc head
  head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  case_dir=$(make_case github-red-checks)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/80 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-red: a red check must refuse"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" \
    "github-red: the red check was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-red: gh pr merge ran on a red PR"

  case_dir=$(make_case github-allow-red)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/81 \
    --allow-red lint \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "github-allow-red: named waiver should merge"
  assert_logged_gh_merge "$case_dir" 81 example/repo --squash
  pass "fm-pr-merge refuses red GitHub checks and waives only a named --allow-red check"
}

# A draft cannot be merged, and neither can a pull request whose draft state the
# forge did not report as a boolean; both refuse before any merge call.
test_github_draft_or_unreadable_draft_state_refuses() {
  local case_dir rc head label filter
  head=dddddddddddddddddddddddddddddddddddddddd
  for label in draft unreadable; do
    case_dir=$(make_case "github-$label")
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" "$head"
    case "$label" in
      draft) filter='.isDraft = true' ;;
      *) filter='del(.isDraft)' ;;
    esac
    jq -c "$filter" "$case_dir/github-view.json" > "$case_dir/github-view.tmp"
    mv "$case_dir/github-view.tmp" "$case_dir/github-view.json"

    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/82 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "github-$label: a pull request not read as non-draft must refuse"
    assert_grep "the pull request is a draft" "$case_dir/stderr" \
      "github-$label: the draft state was not named"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "github-$label: gh pr merge ran without a non-draft reading"
    assert_no_grep 'declare a wait instead of done' "$case_dir/stderr" \
      "github-$label: the arm-time draft refusal preempted the merge refusal"
    grep -qxF 'pr=https://github.com/example/repo/pull/82' "$case_dir/state/task-x1.meta" \
      || fail "github-$label: pr= was not recorded before the merge refusal"
  done
  pass "fm-pr-merge refuses a draft pull request and one with no boolean draft state"
}

# When the base branch advances, GitHub cancels a pull request's in-flight run
# and re-triggers it, leaving the cancelled run in the rollup beside the passing
# re-run while reporting the pull request itself CLEAN. The merge must follow the
# current run rather than the one that re-run replaced.
test_superseded_failed_check_run_no_longer_refuses() {
  local case_dir head
  head=cccccccccccccccccccccccccccccccccccccccc
  case_dir=$(make_case github-superseded-red)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run ci COMPLETED CANCELLED 2026-01-01T00:00:01Z)" \
    "$(check_run ci COMPLETED SUCCESS 2026-01-01T00:00:09Z)"

  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/90 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-superseded-red: a failed run replaced by a passing re-run must merge"$'\n'"$(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 90 example/repo --squash
  pass "fm-pr-merge merges when a failed check run was replaced by a passing re-run"
}

# Legacy status contexts remain independent from check runs, even when their
# reported names match.
test_check_runs_never_supersede_status_contexts() {
  local case_dir rc head
  head=cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd
  case_dir=$(make_case github-cross-check-kind)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(status_context ci FAILURE)" \
    "$(check_run ci COMPLETED SUCCESS 2026-01-01T00:00:09Z)"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/97 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-cross-check-kind: a failing status context must refuse"
  assert_grep "check 'ci' is not green" "$case_dir/stderr" \
    "github-cross-check-kind: the status context was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-cross-check-kind: a passing check run hid a failing status context"
  pass "fm-pr-merge never lets a check run supersede a legacy status context"
}

# The inverse, and the one that matters most: a check whose current run failed is
# still red however many earlier runs of it passed.
test_current_failed_check_run_still_refuses() {
  local case_dir rc head
  head=dddddddddddddddddddddddddddddddddddddddd
  case_dir=$(make_case github-current-red)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run ci COMPLETED SUCCESS 2026-01-01T00:00:01Z)" \
    "$(check_run ci COMPLETED FAILURE 2026-01-01T00:00:09Z)"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/91 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-current-red: a currently failing check must refuse"
  assert_grep "check 'ci' is not green" "$case_dir/stderr" \
    "github-current-red: the red check was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-current-red: gh pr merge ran on a currently failing check"
  pass "fm-pr-merge still refuses when a check's current run failed after an earlier pass"
}

# Run generation follows startedAt rather than the order overlapping runs finish.
test_late_finishing_old_success_does_not_hide_current_failure() {
  local case_dir rc head
  head=dededededededededededededededededededede
  case_dir=$(make_case github-old-success-finishes-last)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run ci COMPLETED SUCCESS 2026-01-01T00:00:01Z 2026-01-01T00:00:10Z)" \
    "$(check_run ci COMPLETED FAILURE 2026-01-01T00:00:09Z 2026-01-01T00:00:09Z)"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/98 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-old-success-finishes-last: the later-started failure must refuse"
  assert_grep "check 'ci' is not green" "$case_dir/stderr" \
    "github-old-success-finishes-last: the current failure was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-old-success-finishes-last: completion order hid the current failure"
  pass "fm-pr-merge uses start order when the old success finishes last"
}

# A cancelled old run may settle after the passing re-run that superseded it.
test_late_finishing_old_cancellation_is_superseded() {
  local case_dir head
  head=dfdfdfdfdfdfdfdfdfdfdfdfdfdfdfdfdfdfdfdf
  case_dir=$(make_case github-old-cancellation-finishes-last)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run ci COMPLETED CANCELLED 2026-01-01T00:00:01Z 2026-01-01T00:00:10Z)" \
    "$(check_run ci COMPLETED SUCCESS 2026-01-01T00:00:09Z 2026-01-01T00:00:09Z)"

  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/99 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-old-cancellation-finishes-last: the passing re-run must merge"$'\n'"$(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 99 example/repo --squash
  pass "fm-pr-merge supersedes an old cancellation that finishes last"
}

# The job names of the head a label run superseded 5 s after the ready run: the
# cancelled run never expanded them, and a draft run skipped them earlier under
# the same text (https://github.com/arjmad/firstmate/pull/362).
UNEXPANDED_LINT="\${{ github.event.pull_request.draft && 'Not run for draft - ' || '' }}Lint \${{ matrix.partition }}of\${{ strategy.job-total }}"

# Args: case_dir [full-suite run id] [full-suite conclusion] [cancelled entry's conclusion] [cancelled entry's run id]
write_superseded_cancellation() {
  local case_dir=$1 suite_run=${2:-200} suite=${3:-SUCCESS} conclusion=${4:-CANCELLED} run=${5:-100} head
  head=$(printf 'ab%.0s' {1..20})
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf '%s %s\n' "$suite_run" "$(printf '%s' "$suite" | tr '[:upper:]' '[:lower:]')" > "$case_dir/github-suite-job"
  write_github_rollup_json "$case_dir" "$head" \
    "$(workflow_check 90 "$UNEXPANDED_LINT" COMPLETED SKIPPED 2026-01-01T00:00:01Z)" \
    "$(workflow_check "$run" "$UNEXPANDED_LINT" COMPLETED "$conclusion" 2026-01-01T00:08:01Z)" \
    "$(workflow_check 100 'Full suite' COMPLETED FAILURE 2026-01-01T00:08:03Z)" \
    "$(workflow_check 200 'Lint 1of8' COMPLETED SUCCESS 2026-01-01T00:08:20Z)" \
    "$(workflow_check 200 'Full suite' COMPLETED SUCCESS 2026-01-01T00:20:00Z)"
}

test_cancelled_run_is_superseded_by_a_newer_green_run() {
  local case_dir
  case_dir=$(make_case github-cancelled-run-superseded)
  write_superseded_cancellation "$case_dir"
  write_github_workflow_runs "$case_dir" \
    "$(workflow_run 200 12 success 2026-01-01T00:08:05Z)" \
    "$(workflow_run 100 11 cancelled 2026-01-01T00:08:00Z)"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/90 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "a cancelled run's unexpanded job names must not refuse a head its newer green run passed"$'\n'"$(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 90 example/repo --squash
  assert_grep 'cancelled workflow run(s) 100' "$case_dir/stderr" \
    "the merge did not say which cancelled run it set aside"
  pass "fm-pr-merge judges a cancelled run by the newer green run of its workflow at the same head"
}

# Everything short of that: the cancelled check stays red and nothing merges.
test_cancelled_run_stays_red_without_a_newer_green_run() {
  local case_dir rc label cancelled green n=0
  local -a entry
  cancelled=$(workflow_run 100 11 cancelled 2026-01-01T00:08:00Z)
  green=$(workflow_run 200 12 success 2026-01-01T00:08:05Z)
  while IFS='|' read -r label r_edit s_edit entry_args; do
    n=$((n + 1))
    case_dir=$(make_case "github-cancelled-run-red-$n")
    IFS=' ' read -r -a entry <<<"$entry_args"
    write_superseded_cancellation "$case_dir" ${entry[@]+"${entry[@]}"}
    write_github_workflow_runs "$case_dir" \
      "$(workflow_run 300 20 success 2026-01-01T00:09:00Z '.workflow_id = 9')" \
      "$(printf '%s' "$green" | jq -c "${s_edit:-.}")" "$(printf '%s' "$cancelled" | jq -c "${r_edit:-.}")"
    [ "$label" != 'the runs cannot be read' ] || rm "$case_dir/github-workflow-runs.json"
    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/90 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "cancelled run, $label: must refuse"
    assert_grep "of\${{ strategy.job-total }}' is not green" "$case_dir/stderr" \
      "cancelled run, $label: the cancelled check was not named"
    assert_no_grep 'pr merge' "$case_dir/gh.log" "cancelled run, $label: gh pr merge ran"
  done <<'CASES'
the runs cannot be read|||
the newer run failed||.conclusion = "failure"|
the newer run was all skipped||.conclusion = "skipped"|
the newer run is still running||.status = "in_progress"|
another workflow passed||.workflow_id = 8|
another event's run passed||.event = "workflow_dispatch"|
another pull request's run passed||.pull_requests = [{number: 91}]|
the green run lists two pull requests||.pull_requests += [{number: 91}]|
the green run lists no pull request||.pull_requests = []|
the cancelled run lists another pull request|.pull_requests = [{number: 91}]||
another head's run passed||.head_sha = "cd"|
the green run is older||.run_number = 10|
the cancelled run was rerun after the green one|.run_started_at = "2026-01-01T00:09:00Z"||
the runs started in the same second|.run_started_at = "2026-01-01T00:08:05Z"||
the green run has no readable start||.run_started_at = null|
the cancelled run did not conclude cancelled|.conclusion = "failure"||
the cancelled run is running again|.status = "in_progress"||
the roll-up belongs to another run|||300
the roll-up job was skipped, though a check linked to it passed|||200 SKIPPED
the check failed rather than being cancelled|||200 SUCCESS FAILURE
the check belongs to no listed run|||200 SUCCESS CANCELLED 101
CASES
  [ "$n" -eq 21 ] || fail "expected 21 refused cases, ran $n"
  pass "fm-pr-merge keeps a cancelled run red without a newer green run of its workflow at the same head ($n cases)"
}

test_required_check_only_a_dropped_run_reported_counts_as_missing() {
  local case_dir rc
  case_dir=$(make_case github-cancelled-run-required)
  write_superseded_cancellation "$case_dir"
  jq -c --argjson c "$(workflow_check 100 validate COMPLETED CANCELLED 2026-01-01T00:08:02Z)" '.statusCheckRollup += [$c]' \
    "$case_dir/github-view.json" > "$case_dir/view.tmp" && mv "$case_dir/view.tmp" "$case_dir/github-view.json"
  write_github_required "$case_dir" classic:validate
  write_github_workflow_runs "$case_dir" \
    "$(workflow_run 200 12 success 2026-01-01T00:08:05Z)" \
    "$(workflow_run 100 11 cancelled 2026-01-01T00:08:00Z)"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/90 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "a required check only the cancelled run reported must refuse"
  assert_grep "required check 'validate' has not reported" "$case_dir/stderr" \
    "the required check the newer run never published was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "gh pr merge ran without a required check"
  pass "fm-pr-merge counts a required check only a set-aside run reported as never reported"
}

# A re-run that has not finished proves nothing, so it can neither be superseded
# nor supersede: the check stays red whether the run it replaces passed or failed.
test_unfinished_rerun_keeps_a_check_red() {
  local case_dir rc head prior
  head=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
  for prior in FAILURE SUCCESS; do
    case_dir=$(make_case "github-pending-rerun-$prior")
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" "$head"
    write_github_rollup_json "$case_dir" "$head" \
      "$(check_run ci COMPLETED "$prior" 2026-01-01T00:00:01Z)" \
      "$(check_run ci IN_PROGRESS - -)"

    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/92 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "github-pending-rerun-$prior: an unfinished re-run must refuse"
    assert_grep "check 'ci' is not green" "$case_dir/stderr" \
      "github-pending-rerun-$prior: the pending check was not named"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "github-pending-rerun-$prior: gh pr merge ran with a re-run still in flight"
  done
  pass "fm-pr-merge keeps a check red while its re-run is still in flight"
}

# Supersession is scoped to one check name, which is also the name --allow-red
# matches, so a newer passing check never clears a different check's failure.
test_supersession_never_crosses_check_names() {
  local case_dir rc head
  head=ffffffffffffffffffffffffffffffffffffffff
  case_dir=$(make_case github-cross-name)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run lint COMPLETED FAILURE 2026-01-01T00:00:01Z)" \
    "$(check_run ci COMPLETED SUCCESS 2026-01-01T00:00:09Z)"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/93 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-cross-name: another check passing must not clear this failure"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" \
    "github-cross-name: the red check was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-cross-name: gh pr merge ran on a red check of a different name"
  pass "fm-pr-merge never lets one check's pass clear another check's failure"
}

# Supersession has to be proven from the forge's own start timestamps, so a run
# GitHub dated in any other way is treated as undated and clears nothing.
test_undated_runs_never_supersede() {
  local case_dir rc spec label older newer
  local head=0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a
  set -- \
    'undated-failure|-|2026-01-01T00:00:09Z' \
    'undated-pass|2026-01-01T00:00:01Z|-' \
    'fractional-pass|2026-01-01T00:00:01Z|2026-01-01T00:00:09.500Z' \
    'offset-pass|2026-01-01T00:00:01Z|2026-01-01T00:00:09+00:00'
  for spec in "$@"; do
    label=${spec%%|*}
    older=${spec#*|}
    older=${older%%|*}
    newer=${spec##*|}
    case_dir=$(make_case "github-undated-$label")
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" "$head"
    write_github_rollup_json "$case_dir" "$head" \
      "$(check_run ci COMPLETED FAILURE "$older")" \
      "$(check_run ci COMPLETED SUCCESS "$newer")"

    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/94 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "github-undated-$label: an unproven supersession must refuse"
    assert_grep "check 'ci' is not green" "$case_dir/stderr" \
      "github-undated-$label: the red check was not named"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "github-undated-$label: gh pr merge ran on an unproven supersession"
  done
  pass "fm-pr-merge clears a failure only on a proven later pass of the same check"
}

# A superseded failure changes nothing about the waiver: --allow-red still covers
# exactly the named check, still needs every other check green, and the merge is
# still bound to the verified head.
test_allow_red_still_waives_only_the_current_failure() {
  local case_dir rc head
  head=0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b
  case_dir=$(make_case github-superseded-allow-red-wrong-name)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run ci COMPLETED FAILURE 2026-01-01T00:00:01Z)" \
    "$(check_run ci COMPLETED SUCCESS 2026-01-01T00:00:09Z)" \
    "$(check_run lint COMPLETED FAILURE 2026-01-01T00:00:09Z)"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/95 \
    --allow-red ci > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "superseded-allow-red-wrong-name: waiving the green check must not merge"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" \
    "superseded-allow-red-wrong-name: the unwaived red check was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "superseded-allow-red-wrong-name: gh pr merge ran with an unwaived red check"

  case_dir=$(make_case github-superseded-allow-red-named)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run ci COMPLETED FAILURE 2026-01-01T00:00:01Z)" \
    "$(check_run ci COMPLETED SUCCESS 2026-01-01T00:00:09Z)" \
    "$(check_run lint COMPLETED FAILURE 2026-01-01T00:00:09Z)"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/96 \
    --allow-red lint > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "superseded-allow-red-named: the named waiver should merge"$'\n'"$(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 96 example/repo --squash
  pass "fm-pr-merge keeps --allow-red scoped to its named check beside a superseded failure"
}

test_allow_red_is_refused_while_away() {
  local case_dir rc head
  head=abababababababababababababababababababab
  case_dir=$(make_case github-allow-red-away)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/82 \
    --allow-red lint \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "github-allow-red-away: --allow-red must be refused while away"
  assert_grep '--allow-red is attended-only' "$case_dir/stderr" \
    "github-allow-red-away: refusal did not name attended-only"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-allow-red-away: gh pr merge ran despite away --allow-red"

  case_dir=$(make_case github-allow-red-away-after-view)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  mv "$case_dir/state/.afk-contract" "$case_dir/away-record-after-view"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/82 \
    --allow-red lint \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "github-allow-red-away-after-view: late away publication must refuse --allow-red"
  assert_grep '--allow-red is attended-only' "$case_dir/stderr" \
    "github-allow-red-away-after-view: late refusal did not name attended-only"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-allow-red-away-after-view: gh pr merge ran after late away publication"
  pass "fm-pr-merge rechecks away presence before an attended red merge"
}

# A quiet-mode record is a present captain, not an away posture: the attended
# red-check waiver still works and the merge is recorded as attended.
test_quiet_record_keeps_merges_attended() {
  local case_dir head url
  head=adadadadadadadadadadadadadadadadadadadad
  url=https://github.com/example/repo/pull/84
  case_dir=$(make_case quiet-allow-red)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  FM_AFK_MODE=quiet write_away_record "$case_dir"
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" --allow-red lint \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "quiet-allow-red: the attended waiver was refused under quiet mode: $(cat "$case_dir/stderr")"
  assert_no_grep 'attended-only' "$case_dir/stderr" \
    "quiet-allow-red: quiet mode was treated as away"
  assert_logged_gh_merge "$case_dir" 84 example/repo --squash
  [ "$(sed -n 6p "$case_dir/state/task-x1.merge-authority" 2>/dev/null || true)" = attended ] \
    || fail "quiet-allow-red: the persisted merge authority is not attended: $(cat "$case_dir/state/task-x1.merge-authority" 2>/dev/null || true)"
  pass "fm-pr-merge keeps a quiet-mode home's merges attended, the named red-check waiver included"
}

test_allow_red_requires_one_separate_name() {
  local case_dir rc head
  head=afafafafafafafafafafafafafafafafafafafaf

  case_dir=$(make_case github-allow-red-equals)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/87 \
    --allow-red=lint > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "github-allow-red-equals: equals form must be refused"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-allow-red-equals: gh pr merge ran for the equals alias"

  case_dir=$(make_case github-allow-red-duplicate)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/88 \
    --allow-red lint --allow-red lint > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "github-allow-red-duplicate: the same name twice must be refused"
  assert_grep "names 'lint' twice" "$case_dir/stderr" \
    "github-allow-red-duplicate: the refusal did not name the repeated check"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-allow-red-duplicate: gh pr merge ran for duplicate waivers"
  pass "fm-pr-merge takes each red-check waiver as its own separately named argument"
}

# The captain may waive several red checks for one merge: each is named, and a
# red check nobody named, a roll-up of the waived ones included, still refuses.
test_allow_red_waives_each_named_check_and_nothing_else() {
  local case_dir rc head check
  head=a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2

  case_dir=$(make_case github-allow-red-two-named)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run 'Behavior portable serial 3' COMPLETED FAILURE)" \
    "$(check_run 'Full suite' COMPLETED FAILURE)" \
    "$(check_run lint COMPLETED SUCCESS)"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/89 \
    --allow-red 'Behavior portable serial 3' --allow-red 'Full suite' \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-allow-red-two-named: two named waivers should merge"$'\n'"$(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 89 example/repo --squash
  for check in 'Behavior portable serial 3' 'Full suite'; do
    printf 'task-x1\thttps://github.com/example/repo/pull/89\thead=%s\t%s\n' "$head" "$check"
  done > "$case_dir/want-log"
  [ "$(cut -f2- "$case_dir/state/allow-red-waivers.log" 2>/dev/null)" = "$(cat "$case_dir/want-log")" ] \
    || fail "github-allow-red-two-named: each waived check was not logged: $(cat "$case_dir/state/allow-red-waivers.log" 2>&1)"

  # A waiver no red check used is not logged, nor one whose merge the forge refused.
  case_dir=$(make_case github-allow-red-unused)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run unit COMPLETED FAILURE)" "$(check_run lint COMPLETED SUCCESS)"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/92 \
    --allow-red unit --allow-red lint > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-allow-red-unused: the named waivers should merge"$'\n'"$(cat "$case_dir/stderr")"
  [ "$(cut -f5 "$case_dir/state/allow-red-waivers.log" 2>/dev/null)" = unit ] \
    || fail "github-allow-red-unused: the log is not the one waived check: $(cat "$case_dir/state/allow-red-waivers.log" 2>&1)"
  case_dir=$(make_case github-allow-red-merge-fails)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir" "$head"
  write_github_outcome "$case_dir" OPEN false false main
  write_github_red_json "$case_dir" "$head" lint
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/93 \
    --allow-red lint > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "github-allow-red-merge-fails: a failed merge must fail"
  [ ! -e "$case_dir/state/allow-red-waivers.log" ] || fail "github-allow-red-merge-fails: a waiver was logged for a merge the forge refused"
  # A merge command that failed on a pull request that reads back merged landed it.
  case_dir=$(make_case github-allow-red-failed-but-merged)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf '1\n' > "$case_dir/github-merge-rc"
  write_github_red_json "$case_dir" "$head" lint
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/94 \
    --allow-red lint > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "github-allow-red-failed-but-merged: a failed merge command must fail"
  assert_grep 'reads back as state=MERGED' "$case_dir/stderr" "github-allow-red-failed-but-merged: the read-back was not reported"
  [ "$(cut -f5 "$case_dir/state/allow-red-waivers.log" 2>/dev/null)" = lint ] \
    || fail "github-allow-red-failed-but-merged: the landed waiver was not logged"

  case_dir=$(make_case github-allow-red-unnamed-rollup)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run 'Behavior portable serial 3' COMPLETED FAILURE)" \
    "$(check_run 'Full suite' COMPLETED FAILURE)" \
    "$(check_run unit COMPLETED FAILURE)"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/90 \
    --allow-red 'Behavior portable serial 3' --allow-red unit \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "github-allow-red-unnamed-rollup: an unnamed red roll-up must refuse"
  assert_grep "check 'Full suite' is not green" "$case_dir/stderr" \
    "github-allow-red-unnamed-rollup: the unnamed red check was not named"
  assert_no_grep "check 'unit' is not green" "$case_dir/stderr" \
    "github-allow-red-unnamed-rollup: a named waiver was not applied"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-allow-red-unnamed-rollup: gh pr merge ran with an unwaived red check"

  case_dir=$(make_case github-allow-red-nameless)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" "$(check_run '' COMPLETED FAILURE)"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/91 \
    --allow-red '(unnamed check)' > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "github-allow-red-nameless: the unnamed check's label must not waive it"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-allow-red-nameless: gh pr merge ran with a nameless red check"
  pass "fm-pr-merge waives each red check named by its own --allow-red and no other"
}

test_away_record_permits_any_green_merge_under_away_authority() {
  local case_dir rc url head
  head=acacacacacacacacacacacacacacacacacacacac
  url=https://github.com/example/repo/pull/83

  # No yolo, no per-task grant: the record's presence is the whole mechanical
  # fact, so a green merge proceeds and the ledger tags it away.
  case_dir=$(make_case away-green)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_away_record "$case_dir" --words 'merge the windows fix when green'
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "away-green: a green merge under the record should succeed: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 83 example/repo --squash
  assert_grep "merge landed: task-x1 $url away" "$case_dir/state/.wake-queue" \
    "away-green: the durable outcome did not tag away"
  assert_no_grep 'away-grant' "$case_dir/state/.wake-queue" \
    "away-green: the retired away-grant tag reappeared"
  [ "$(sed -n 6p "$case_dir/state/task-x1.merge-authority" 2>/dev/null || true)" = away ] \
    || fail "away-green: the persisted merge authority is not away: $(cat "$case_dir/state/task-x1.merge-authority" 2>/dev/null || true)"

  # A yolo=on task merges under the same away authority: the posture, not the
  # task's standing autonomy, is what the ledger records while away.
  case_dir=$(make_case away-yolo)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  printf '\nyolo=on\n' >> "$case_dir/state/task-x1.meta"
  write_away_record "$case_dir"
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "away-yolo: yolo green merge should succeed"
  assert_grep "merge landed: task-x1 $url away" "$case_dir/state/.wake-queue" \
    "away-yolo: the durable outcome did not tag away"

  # --attended-override re-enables forge flags for an explicit instruction; it
  # never skips the record read, and the merge still lands under away authority.
  case_dir=$(make_case away-attended-override)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_away_record "$case_dir" --words 'merge it when green'
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" --attended-override \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "away-attended-override: a green merge should succeed: $(cat "$case_dir/stderr")"
  assert_grep "merge landed: task-x1 $url away" "$case_dir/state/.wake-queue" \
    "away-attended-override: the durable outcome did not tag away"

  # Without the record the merge is attended, so the helm's own output is its
  # receipt and no merge-landed wake is queued at all.
  case_dir=$(make_case attended-no-wake)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "attended-no-wake: an attended green merge should succeed"
  [ ! -e "$case_dir/state/.wake-queue" ] || assert_no_grep "merge landed: task-x1 $url" "$case_dir/state/.wake-queue" \
    "attended-no-wake: an attended merge queued a merge-landed wake"
  pass "while the away-posture record exists any green merge lands under away authority, yolo or not, and attended merges queue no wake"
}

# While the away-posture record exists main is parked, so the supervision
# branch actor may reach the merge gate - and meets exactly the gate main
# would: any task merges green at its live head under away authority, a red
# one is refused whatever the words say, and without the record the branch is
# refused at the role partition before any forge call
# (docs/pi-supervision-branch.md "Postures").
test_away_branch_actor_merges_green_under_the_record() {
  local case_dir rc url head
  head=dadadadadadadadadadadadadadadadadadadada
  url=https://github.com/example/repo/pull/93

  case_dir=$(make_case away-branch-attended)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  set +e
  FM_SUPERVISION_ACTOR=branch run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 6 "$rc" "away-branch-attended: an attended branch must be refused at the partition"
  assert_grep 'does not record yolo=on' "$case_dir/stderr" \
    "away-branch-attended: refusal lost the standing-class wording"
  [ ! -e "$case_dir/gh.log" ] || assert_no_grep 'pr ' "$case_dir/gh.log" \
    "away-branch-attended: gh ran for an attended branch merge"

  # No yolo and no grant list: the record alone relocates the green merge.
  case_dir=$(make_case away-branch-green)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_away_record "$case_dir" --words 'merge the windows fix when green'
  FM_SUPERVISION_ACTOR=branch FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "away-branch-green: a green merge must succeed for the branch under the record: $(cat "$case_dir/stderr")"
  assert_grep 'main is parked' "$case_dir/stderr" \
    "away-branch-green: the relocation note was not printed"
  assert_logged_gh_merge "$case_dir" 93 example/repo --squash
  assert_grep "merge landed: task-x1 $url away" "$case_dir/state/.wake-queue" \
    "away-branch-green: the durable outcome did not tag away"

  # The green gate is absolute in this posture for the branch as for main: a
  # red check refuses on its own, and the attended waiver is refused too.
  case_dir=$(make_case away-branch-red)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    '{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-09-01T00:00:00Z"}'
  write_away_record "$case_dir" --words 'merge task-x1 even if lint is red'
  set +e
  FM_SUPERVISION_ACTOR=branch FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "away-branch-red: a red check must refuse the branch whatever the words say"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" \
    "away-branch-red: refusal did not name the red check"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-branch-red: gh pr merge ran for a red branch merge while away"
  set +e
  FM_SUPERVISION_ACTOR=branch FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" --allow-red lint \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "away-branch-red: --allow-red must stay attended-only for the branch"
  assert_grep 'allow-red is attended-only' "$case_dir/stderr" \
    "away-branch-red: refusal did not name the attended-only waiver"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-branch-red: gh pr merge ran for a waived red branch merge while away"
  pass "under the away-posture record the branch merges a green task, is refused on a red check with or without --allow-red, and is refused at the partition while attended"
}

# Attended, the branch merges only the standing class Arjun named for it
# (bin/fm-pr-merge.sh header, docs/fork-decisions.md 2026-10-27): a green,
# reviewed, explicit two-way door GitHub pull request of a yolo task, with no
# override flag. That merge is tagged branch and leaves main a silent landed
# branch outcome instead of a check wake.
# Args: case_name number door_body; leaves the case ready for a branch run.
branch_standing_case() {
  local case_dir id head=b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5
  case_dir=$(make_case "$1")
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  file_task_x1 "$case_dir"
  printf 'yolo=on\npr=https://github.com/example/repo/pull/%s\n' "$2" >> "$case_dir/state/task-x1.meta"
  write_github_pr_files "$case_dir" bin/tool.sh
  id=$(github_pr_diff_id "$case_dir")
  {
    printf '['
    github_pr_comment OWNER "<!-- fm-code-review v1 diff=$id head=$head -->"
    printf ']\n'
  } > "$case_dir/github-pr-comments.json"
  set_pr_body "$case_dir/github-view.json" body "$3"
  printf '%s\n' "$case_dir"
}

# Args: case_dir number [merge args]...; sets RC.
run_branch_merge() {
  local case_dir=$1 number=$2
  shift 2
  set +e
  FM_SUPERVISION_ACTOR=branch run_pr_merge "$case_dir" task-x1 "https://github.com/example/repo/pull/$number" "$@" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  RC=$?
  set -e
}

TWO_WAY_BODY=$'## Summary\n\nA fix.\n\n## Merge Danger\n\n**Door:** two-way\n\n**Blast Radius:** one script'

test_attended_branch_merges_its_standing_class() {
  local case_dir url=https://github.com/example/repo/pull/141 row
  case_dir=$(branch_standing_case branch-standing-green 141 "$TWO_WAY_BODY")
  run_branch_merge "$case_dir" 141
  expect_code 0 "$RC" "branch-standing-green: the standing class must merge for the attended branch"$'\n'"$(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 141 example/repo --squash
  assert_grep 'is marked a two-way door' "$case_dir/stderr" \
    "branch-standing-green: the door gate did not run"
  assert_grep 'reviewed: diff' "$case_dir/stderr" \
    "branch-standing-green: the code review gate did not run"
  [ "$(sed -n 6p "$case_dir/state/task-x1.merge-authority")" = branch ] \
    || fail "branch-standing-green: the merge authority was not persisted as branch"
  if [ -e "$case_dir/state/.wake-queue" ]; then
    assert_no_grep 'merge landed' "$case_dir/state/.wake-queue" \
      "branch-standing-green: a branch merge queued a check wake for main"
  fi
  row=$(cat "$case_dir/state/branch-outcomes.jsonl")
  [ "$(printf '%s' "$row" | jq -r '[.task, .verdict, .silent] | join(" ")')" = "task-x1 routine true" ] \
    || fail "branch-standing-green: no silent routine landed outcome: $row"
  assert_contains "$(printf '%s' "$row" | jq -r .summary)" "merged task-x1 $url" \
    "branch-standing-green: the landed outcome did not name the PR"
  assert_contains "$(printf '%s' "$row" | jq -r .wake)" "merge landed: task-x1 $url branch" \
    "branch-standing-green: the landed outcome did not carry the branch tag"

  # A merge poll that observes this merge first still wakes main, tagged
  # branch, so a merge the branch could not close in its own turn is closed.
  local poll_state="$TMP_ROOT/branch-standing-poll-state"
  mkdir -p "$poll_state"
  bash -c '. "$1/bin/fm-merge-outcome-lib.sh"; fm_merge_outcome_report "$2" "$3" task-x1 "$4" poll branch' _ \
    "$ROOT" "$case_dir/home" "$poll_state" "$url" || fail "branch-standing-poll: the poll outcome was not recorded"
  assert_grep "merge landed: task-x1 $url branch" "$poll_state/.wake-queue" \
    "branch-standing-poll: a poll of a branch merge did not wake main"
  [ ! -e "$poll_state/branch-outcomes.jsonl" ] \
    || fail "branch-standing-poll: a poll of a branch merge wrote a silent outcome instead"

  # Main's own merge of the same class is unchanged: it writes no branch
  # outcome and its persisted authority stays attended.
  case_dir=$(branch_standing_case main-standing-green 142 "$TWO_WAY_BODY")
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/142 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  RC=$?
  set -e
  expect_code 0 "$RC" "main-standing-green: main's merge changed"$'\n'"$(cat "$case_dir/stderr")"
  [ "$(sed -n 6p "$case_dir/state/task-x1.merge-authority")" = attended ] \
    || fail "main-standing-green: main's merge was not persisted as attended"
  [ ! -e "$case_dir/state/branch-outcomes.jsonl" ] \
    || fail "main-standing-green: main's merge wrote a branch outcome"
  pass "the attended branch merges a green, reviewed, two-way door yolo PR, tagged branch, with a silent landed outcome and no check wake"
}

# Every case outside the class refuses the branch toward main, exit 6, with no
# forge merge and no captain hold, naming each reason.
assert_branch_refused() {  # <case_dir> <label> <reason>
  expect_code 6 "$RC" "$2: the branch must be refused outside its standing class"$'\n'"$(cat "$1/stderr")"
  assert_grep 'refused for the supervision branch' "$1/stderr" "$2: refusal lost the branch wording"
  assert_grep "$3" "$1/stderr" "$2: refusal did not name its reason"
  assert_grep 'leave this merge to main' "$1/stderr" "$2: refusal did not send the merge to main"
  assert_no_grep 'pr merge' "$1/gh.log" "$2: gh pr merge ran for a refused branch merge"
  captain_hold "$1" open task-x1 >/dev/null 2>&1 && fail "$2: a refused branch merge held the task"
  return 0
}

# The 2026-11-03 fork patch: a ready PR whose task records no pr= yet is not
# left to main; the branch records it through fm-pr-check.sh, exactly as
# ship-landing does, and the same standing merge then lands under every gate.
test_attended_branch_records_a_ready_pr_then_merges_it() {
  local case_dir url=https://github.com/example/repo/pull/161 rc=0
  case_dir=$(branch_standing_case branch-records-then-merges 161 "$TWO_WAY_BODY")
  sed -i.bak '/^pr=/d' "$case_dir/state/task-x1.meta" && rm -f "$case_dir/state/task-x1.meta.bak"
  FM_SUPERVISION_ACTOR=branch FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_dir/home" \
    FM_STATE_OVERRIDE="$case_dir/state" FM_TEST_GH_LOG="$case_dir/gh.log" \
    FM_TEST_GH_AXI_LOG="$case_dir/gh-axi.log" FM_TEST_GH_VIEW_JSON="$case_dir/github-view.json" \
    FM_TEST_GH_HEAD="$case_dir/github-head" HOME="$case_dir/user-home" PATH="$case_dir/fakebin:$PATH" \
    "$ROOT/bin/fm-pr-check.sh" task-x1 "$url" > "$case_dir/check-stdout" 2> "$case_dir/check-stderr" || rc=$?
  expect_code 0 "$rc" "branch-records-then-merges: the branch could not record the ready PR: $(cat "$case_dir/check-stderr")"
  assert_grep "pr=$url" "$case_dir/state/task-x1.meta" "branch-records-then-merges: fm-pr-check.sh did not record pr="
  run_branch_merge "$case_dir" 161
  expect_code 0 "$RC" "branch-records-then-merges: the recorded PR must merge for the attended branch"$'\n'"$(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 161 example/repo --squash
  pass "the attended branch records a ready PR whose task lacks pr= through fm-pr-check.sh, then merges it under its standing class"
}

test_attended_branch_refuses_outside_its_standing_class() {
  local case_dir

  case_dir=$(branch_standing_case branch-no-yolo 151 "$TWO_WAY_BODY")
  sed -i.bak '/^yolo=/d' "$case_dir/state/task-x1.meta" && rm -f "$case_dir/state/task-x1.meta.bak"
  printf 'yolo=off\n' >> "$case_dir/state/task-x1.meta"
  run_branch_merge "$case_dir" 151
  assert_branch_refused "$case_dir" branch-no-yolo 'does not record yolo=on'
  assert_no_grep 'pr view' "$case_dir/gh.log" "branch-no-yolo: the forge was read before the actor refusal"

  case_dir=$(branch_standing_case branch-door-missing 152 $'## Summary\n\nAn older PR body.')
  run_branch_merge "$case_dir" 152
  assert_branch_refused "$case_dir" branch-door-missing 'does not name an explicit two-way door (read: missing)'

  case_dir=$(branch_standing_case branch-door-one-way 153 "$(one_way_body)")
  run_branch_merge "$case_dir" 153
  assert_branch_refused "$case_dir" branch-door-one-way 'does not name an explicit two-way door (read: one-way)'
  assert_no_grep 'one_way_hold=' "$case_dir/state/task-x1.meta" \
    "branch-door-one-way: the branch recorded a one-way merge call"

  # Only the task's own recorded pull request: none recorded, or another one.
  case_dir=$(branch_standing_case branch-no-pr 157 "$TWO_WAY_BODY")
  sed -i.bak '/^pr=/d' "$case_dir/state/task-x1.meta" && rm -f "$case_dir/state/task-x1.meta.bak"
  run_branch_merge "$case_dir" 157
  assert_branch_refused "$case_dir" branch-no-pr 'does not record https://github.com/example/repo/pull/157 as its pr='
  case_dir=$(branch_standing_case branch-other-pr 158 "$TWO_WAY_BODY")
  run_branch_merge "$case_dir" 159
  assert_branch_refused "$case_dir" branch-other-pr 'does not record https://github.com/example/repo/pull/159 as its pr='

  # An away record the actor gate did not read as live never lends the
  # branch away authority.
  case_dir=$(branch_standing_case branch-invalid-away 160 "$TWO_WAY_BODY")
  printf 'version: 99\n' > "$case_dir/state/.afk-contract"
  run_branch_merge "$case_dir" 160
  expect_code 6 "$RC" "branch-invalid-away: an unreadable away record must refuse the branch"
  assert_grep 'leave this merge to main' "$case_dir/stderr" "branch-invalid-away: refusal did not send the merge to main"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "branch-invalid-away: gh pr merge ran under an unreadable away record"

  for flag in --attended-override '--allow-red ci' '--allow-missing ci' '--waive-review reason' --one-way-approved --allow-revert; do
    case_dir=$(branch_standing_case "branch-flag-${flag%% *}" 154 "$TWO_WAY_BODY")
    # shellcheck disable=SC2086 # The flag and its value split on purpose.
    run_branch_merge "$case_dir" 154 $flag
    assert_branch_refused "$case_dir" "branch-flag-$flag" "an override flag needs the captain's word through main"
  done

  case_dir=$(make_case branch-gitlab)
  printf 'yolo=on\n' >> "$case_dir/state/task-x1.meta"
  set +e
  FM_SUPERVISION_ACTOR=branch run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  RC=$?
  set -e
  assert_branch_refused "$case_dir" branch-gitlab 'it is not a GitHub pull request'

  # The ordinary gates still hold inside the class: a red check and a missing
  # review refuse the branch as they refuse main.
  case_dir=$(branch_standing_case branch-red 155 "$TWO_WAY_BODY")
  write_github_red_json "$case_dir" "$(cat "$case_dir/github-head")" lint
  set_pr_body "$case_dir/github-view.json" body "$TWO_WAY_BODY"
  run_branch_merge "$case_dir" 155
  expect_code 6 "$RC" "branch-red: a red check must refuse the branch"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" "branch-red: refusal did not name the red check"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "branch-red: gh pr merge ran for a red branch merge"
  assert_grep 'leave this merge to main' "$case_dir/stderr" "branch-red: the ordinary refusal did not send the merge to main"

  case_dir=$(branch_standing_case branch-unreviewed 156 "$TWO_WAY_BODY")
  printf '%s\n' '[]' > "$case_dir/github-pr-comments.json"
  run_branch_merge "$case_dir" 156
  expect_code 6 "$RC" "branch-unreviewed: an unreviewed PR must refuse the branch"
  assert_grep 'unreviewed: diff' "$case_dir/stderr" "branch-unreviewed: refusal did not name the missing review"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "branch-unreviewed: gh pr merge ran without a review"
  assert_grep 'leave this merge to main' "$case_dir/stderr" "branch-unreviewed: the ordinary refusal did not send the merge to main"
  # A merge command that failed while the pull request reads back merged is
  # not a refusal either.
  case_dir=$(branch_standing_case branch-failed-but-merged 162 "$TWO_WAY_BODY")
  printf '1\n' > "$case_dir/github-merge-rc"
  run_branch_merge "$case_dir" 162
  [ "$RC" -ne 6 ] || fail "branch-failed-but-merged: a merge that reads back as merged was refused toward main"
  assert_grep 'reads back as state=MERGED' "$case_dir/stderr" "branch-failed-but-merged: the read-back was not reported"
  assert_no_grep 'leave this merge to main' "$case_dir/stderr" \
    "branch-failed-but-merged: a landed merge was sent back to main to merge"

  # A failure after the forge accepted the merge is not a refusal: it keeps
  # its own status and never asks main to merge it again.
  case_dir=$(branch_standing_case branch-accepted-unconfirmed 161 "$TWO_WAY_BODY")
  printf '%s\n' 'state=OPEN' 'merged=false' 'queued=false' 'base=main' > "$case_dir/github-outcome"
  run_branch_merge "$case_dir" 161
  expect_code 1 "$RC" "branch-accepted-unconfirmed: an accepted but unconfirmed merge must keep its own exit"$'\n'"$(cat "$case_dir/stderr")"
  assert_grep 'pr merge' "$case_dir/gh.log" "branch-accepted-unconfirmed: the forge merge never ran"
  assert_no_grep 'leave this merge to main' "$case_dir/stderr" \
    "branch-accepted-unconfirmed: an accepted merge was sent back to main to merge"
  pass "the attended branch is refused toward main outside its standing class, before any forge merge or captain hold"
}

# The race this closes: a branch merge passes the opening partition
# because the live record exists, then the captain returns and archives that
# record during the slow forge preflight. The locked authority recheck must
# treat that archive as absence and refuse the branch before gh pr merge.
# An empty away-record-after-view file is the mock's archive-during-view hook.
test_away_branch_refuses_when_record_archived_during_preflight() {
  local case_dir rc url head
  head=a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7
  url=https://github.com/example/repo/pull/127

  case_dir=$(make_case away-branch-archived-during-preflight)
  mkdir -p "$case_dir/wt" "$case_dir/home"
  add_gh_mocks "$case_dir" "$head"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  : > "$case_dir/away-record-after-view"
  set +e
  FM_SUPERVISION_ACTOR=branch FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 6 "$rc" "away-branch-archived-during-preflight: an archived record must refuse the branch under the lock"
  assert_grep 'main is parked' "$case_dir/stderr" \
    "away-branch-archived-during-preflight: the opening partition never saw the live record"
  assert_grep 'refused for the supervision branch' "$case_dir/stderr" \
    "away-branch-archived-during-preflight: refusal lost the partition wording"
  assert_grep 'pr view' "$case_dir/gh.log" \
    "away-branch-archived-during-preflight: the forge preflight never ran"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-branch-archived-during-preflight: gh pr merge ran after the record was archived"
  pass "a branch merge refuses under the lock when the away record is archived during preflight"
}

test_away_posture_refuses_asynchronous_merge_paths() {
  local case_dir rc url head merge_line
  head=abababababababababababababababababababab
  url=https://github.com/example/repo/pull/89

  case_dir=$(make_case away-auto-refused)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 "$url" --attended-override -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "away-auto-refused: auto-merge must be attended-only"
  assert_grep '--auto is attended-only' "$case_dir/stderr" \
    "away-auto-refused: refusal did not name the asynchronous flag"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-auto-refused: gh pr merge ran for an away auto-merge request"

  case_dir=$(make_case away-queue-refused)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "away-queue-refused: a required merge queue must refuse before submission"
  assert_grep 'merge-queue state does not prove an immediate merge' "$case_dir/stderr" \
    "away-queue-refused: refusal did not explain the away restriction"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-queue-refused: gh received a merge that could enter its queue"

  case_dir=$(make_gitlab_case away-gitlab-auto)
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --attended-override -- --auto-merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "away-gitlab-auto: GitLab auto-merge must refuse"
  assert_grep 'GitLab auto-merge is attended-only' "$case_dir/stderr" \
    "away-gitlab-auto: refusal did not name auto-merge"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "away-gitlab-auto: glab received an asynchronous merge"

  case_dir=$(make_gitlab_case away-gitlab-configured merge_when_pipeline_succeeds=true)
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "away-gitlab-configured: configured auto-merge must refuse"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "away-gitlab-configured: glab received a configured asynchronous merge"

  case_dir=$(make_gitlab_case away-gitlab-sync)
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "away-gitlab-sync: an immediate merge under the record should succeed"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  case "$merge_line" in
    *" --auto-merge=false") ;;
    *) fail "away-gitlab-sync: the final glab flag did not force an immediate merge: '$merge_line'" ;;
  esac
  pass "away posture permits immediate merges but refuses every asynchronous path"
}

test_away_record_does_not_bypass_red_or_identity() {
  local case_dir rc head
  head=adadadadadadadadadadadadadadadadadadadad
  case_dir=$(make_case away-record-red)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/84 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "away-record-red: the record must not waive red checks"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" \
    "away-record-red: C1 did not refuse the red check"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-record-red: gh pr merge ran on a red PR while away"

  case_dir=$(make_case pr-identity-mismatch)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf '\npr=https://github.com/example/repo/pull/99\n' >> "$case_dir/state/task-x1.meta"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/85 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "pr-identity: a different recorded URL must refuse"
  assert_grep 'is bound to https://github.com/example/repo/pull/99' "$case_dir/stderr" \
    "pr-identity: refusal did not name the recorded URL"
  pass "the away record does not bypass red checks, and a recorded pr= must match the URL"
}

test_unreadable_away_record_refuses_merge() {
  local case_dir rc
  case_dir=$(make_case away-unreadable)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" aeaeaeaeaeaeaeaeaeaeaeaeaeaeaeaeaeaeaeae
  printf 'not-a-contract\n' > "$case_dir/state/.afk-contract"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/86 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "away-unreadable: an unreadable away record must refuse"
  assert_grep 'away-posture record could not be read' "$case_dir/stderr" \
    "away-unreadable: refusal did not fail closed"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-unreadable: gh pr merge ran despite an unreadable record"
  pass "an unreadable away-posture record refuses the merge instead of skipping the record"
}

# The race this closes: the away record is read for merge authority and the
# forge is called afterwards, so an archive (the captain's return) or a
# replacement of the words landing in between would merge on authority that no
# longer holds.
# away_change_script writes the change the gh mock attempts from inside the
# forge call, which IS that window. Its body drives the real away-record
# commands /afk and the return use, never a file edit, and takes a one-second
# lock bound so a contended case refuses quickly instead of waiting.
away_change_script() {  # <case-dir> <name>; script body on stdin
  local case_dir=$1 name=$2 path
  path="$case_dir/$name"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'set -eu\n'
    printf 'export FM_TEST_AFK_CONTRACT_LOCK_TIMEOUT=1\n'
    printf 'CONTRACT="%s/bin/fm-afk-contract.sh"\n' "$ROOT"
    cat
  } > "$path"
  chmod +x "$path"
  printf '%s\n' "$path"
}

# Two away-record changes, each attempted from inside the merge's critical
# section: the archive a captain return performs, and the replacement /afk with
# new words performs. Neither may land there, and the merge must still complete
# on the authority it read.
test_away_record_cannot_change_between_the_authority_read_and_the_merge() {
  local case_dir rc mutate
  case_dir=$(make_case away-archive-at-merge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  mutate=$(away_change_script "$case_dir" archive-at-merge <<'SH'
"$CONTRACT" archive
SH
  )

  export FM_TEST_AWAY_MUTATE_AT_MERGE="$mutate"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/71 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  unset FM_TEST_AWAY_MUTATE_AT_MERGE

  expect_code 0 "$rc" "away-archive-at-merge: the green merge should still land"
  [ -s "$case_dir/away-mutate-rc" ] \
    || fail "away-archive-at-merge: the archive was never attempted inside the merge"
  [ "$(cat "$case_dir/away-mutate-rc")" != 0 ] \
    || fail "away-archive-at-merge: the archive landed inside the merge's critical section"
  assert_grep 'locked by live process' "$case_dir/away-mutate-output" \
    "away-archive-at-merge: the refused archive did not name the live holder"
  assert_equals 'merge task-x1 when green' "$(cat "$case_dir/away-words-at-merge" 2>/dev/null || true)" \
    "away-archive-at-merge: the record this merge read was not still standing at the forge call"
  assert_grep "merge landed: task-x1 https://github.com/example/repo/pull/71 away" \
    "$case_dir/state/.wake-queue" \
    "away-archive-at-merge: the landed merge was not recorded under the away authority it read"
  # The lock goes with the merge rather than leaking: the captain's return
  # archives the record on its first try once the merge is done.
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-afk-contract.sh" archive >/dev/null \
    || fail "away-archive-at-merge: the record stayed locked after the merge"

  case_dir=$(make_case away-replace-at-merge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  mutate=$(away_change_script "$case_dir" replace-at-merge <<'SH'
"$CONTRACT" enter --words 'hold everything for my return'
SH
  )
  export FM_TEST_AWAY_MUTATE_AT_MERGE="$mutate"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/72 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  unset FM_TEST_AWAY_MUTATE_AT_MERGE

  expect_code 0 "$rc" "away-replace-at-merge: the green merge should still land"
  [ "$(cat "$case_dir/away-mutate-rc" 2>/dev/null || true)" != 0 ] \
    || fail "away-replace-at-merge: the replacement landed inside the critical section"
  assert_equals 'merge task-x1 when green' "$(cat "$case_dir/away-words-at-merge" 2>/dev/null || true)" \
    "away-replace-at-merge: the words were replaced inside the merge's critical section"
  pass "no away-record archive or replacement lands between the authority read and the merge"
}

# The same serialization from the other side. A record change that wins the
# race lands BEFORE the in-lock authority read, and the merge then answers to
# what it finds there: an unreadable record refuses rather than merging on the
# record the opening partition saw. The lock decides an order, it never lets a
# stale read through.
test_a_record_made_unreadable_before_the_merge_refuses_it() {
  local case_dir rc
  case_dir=$(make_case away-unreadable-before-merge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d
  printf 'not-a-contract\n' > "$case_dir/away-record-after-view"
  write_away_record "$case_dir" --words 'merge task-x1 when green'

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/73 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "away-unreadable-before-merge: a record made unreadable before the authority read must refuse"
  assert_grep 'away-posture record could not be read' "$case_dir/stderr" \
    "away-unreadable-before-merge: refusal did not fail closed"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-unreadable-before-merge: gh pr merge ran on a record that could not be read"
  pass "a record made unreadable before the merge's own authority read refuses the merge"
}

# Fail closed. The lock is what makes the authority read and the merge one
# action, so a merge that cannot take it has no locked window to merge in and
# refuses - including on this attended case, where the record is absent and
# there is no away authority to read at all.
test_merge_refuses_when_the_away_record_cannot_be_locked() {
  local case_dir rc holder_pid i lock
  case_dir=$(make_case away-lock-unavailable)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 4e4e4e4e4e4e4e4e4e4e4e4e4e4e4e4e4e4e4e4e
  lock="$case_dir/state/.afk-contract.lock"

  FM_STATE_OVERRIDE="$case_dir/state" bash -c '
    . "$1"
    fm_lock_acquire_wait "$2" || exit 10
    printf "ready\n" > "$3"
    while [ ! -e "$4" ]; do sleep 0.05; done
    fm_lock_release "$2"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$lock" "$case_dir/holder.ready" "$case_dir/release-holder" &
  holder_pid=$!
  i=0
  while [ "$i" -lt 100 ] && [ ! -s "$case_dir/holder.ready" ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$case_dir/holder.ready" ] \
    || { kill "$holder_pid" 2>/dev/null || true; fail "away-lock-unavailable: the fixture never took the record lock"; }

  export FM_TEST_AFK_CONTRACT_LOCK_TIMEOUT=1
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/74 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  unset FM_TEST_AFK_CONTRACT_LOCK_TIMEOUT
  : > "$case_dir/release-holder"
  wait "$holder_pid" || fail "away-lock-unavailable: the fixture holder did not release cleanly"

  expect_code 1 "$rc" "away-lock-unavailable: an unlockable away record must refuse the merge"
  assert_grep 'could not be locked for the merge' "$case_dir/stderr" \
    "away-lock-unavailable: refusal did not name the lock it could not take"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "away-lock-unavailable: gh pr merge ran without the away-record lock"
  pass "a merge that cannot lock the away record refuses instead of merging unlocked"
}

test_allow_red_refused_on_gitlab() {
  local case_dir rc
  case_dir=$(make_gitlab_case gitlab-allow-red)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --allow-red lint \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "gitlab-allow-red: --allow-red must not apply on GitLab"
  assert_grep '--allow-red does not apply to GitLab' "$case_dir/stderr" \
    "gitlab-allow-red: refusal did not name GitLab"
  [ ! -s "$case_dir/glab.log" ] || fail "gitlab-allow-red: glab ran despite --allow-red"
  pass "fm-pr-merge refuses --allow-red on GitLab"
}

# A required check that never reported has no entry in the rollup at all, so
# it can only be found missing by reading the forge's own required set. Each
# case drives the GitHub path through the public entrypoint with a faked forge.
# Args: case_dir pr_number [merge args]...; sets RC.
run_required_case() {
  local case_dir=$1 number=$2
  shift 2
  set +e
  run_pr_merge "$case_dir" task-x1 "https://github.com/example/repo/pull/$number" "$@" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  RC=$?
  set -e
}

test_required_producer_identity() {
  local case_dir head kind variant expected app
  head=a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1
  for kind in classic ruleset; do
    for variant in wrong correct unreadable malformed stale waived; do
      case_dir=$(make_case "required-producer-$kind-$variant")
      add_gh_mocks "$case_dir" "$head"
      write_github_required "$case_dir" "$kind:ci"
      if [ "$kind" = classic ]; then
        jq '.protection.required_status_checks.checks[0].app_id = 15368' \
          "$case_dir/github-branch.json" > "$case_dir/updated.json"
        mv "$case_dir/updated.json" "$case_dir/github-branch.json"
      else
        jq '.[1].parameters.required_status_checks[0].integration_id = 15368' \
          "$case_dir/github-required-rules.json" > "$case_dir/updated.json"
        mv "$case_dir/updated.json" "$case_dir/github-required-rules.json"
      fi
      app=42
      [ "$variant" != correct ] || app=15368
      printf '{"check_runs":[{"name":"ci","app":{"id":%s},"head_sha":"%s"}]}\n' \
        "$app" "$head" > "$case_dir/github-runs.json"
      case "$variant" in
        unreadable) rm "$case_dir/github-runs.json" ;;
        malformed) printf '{}' > "$case_dir/github-runs.json" ;;
        stale) printf '{"check_runs":[{"name":"ci","app":{"id":15368},"head_sha":"bbbb"}]}' > "$case_dir/github-runs.json" ;;
      esac
      expected=1
      if [ "$variant" = waived ]; then
        run_required_case "$case_dir" 110 --attended-override --allow-missing ci -- --admin
        expected=0
      else
        run_required_case "$case_dir" 110 --attended-override -- --admin
        [ "$variant" != correct ] || expected=0
      fi
      expect_code "$expected" "$RC" "producer-$kind-$variant: $(cat "$case_dir/stderr")"
      if [ "$expected" = 1 ]; then
        assert_grep "required check 'ci' has not reported" "$case_dir/stderr" "producer absence not reported"
        assert_no_grep 'pr merge' "$case_dir/gh.log" "wrong producer reached merge"
      else
        assert_grep 'pr merge' "$case_dir/gh.log" "accepted producer did not merge"
      fi
      case "$variant" in
        unreadable|malformed|stale)
          assert_grep 'required check producers at head' "$case_dir/stderr" "producer read error not reported" ;;
      esac
    done
  done
  pass "fm-pr-merge enforces required producer identity and named waivers"
}

# A head with hundreds of long-named check runs makes even the retained
# producer set (name and app id per run) larger than the 128 KB Linux allows
# one command-line argument, so it must reach jq without passing through argv.
test_required_producer_identity_survives_a_large_check_run_set() {
  local case_dir head
  head=a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2
  case_dir=$(make_case required-producer-large)
  add_gh_mocks "$case_dir" "$head"
  write_github_required "$case_dir" classic:ci
  jq '.protection.required_status_checks.checks[0].app_id = 15368' \
    "$case_dir/github-branch.json" > "$case_dir/updated.json"
  mv "$case_dir/updated.json" "$case_dir/github-branch.json"
  jq -nc --arg head "$head" --arg pad "$(printf '%0500d' 0)" '
    {check_runs: ([range(300) | {name: "job-\(.)-\($pad)", app: {id: 42}, head_sha: $head}]
      + [{name: "ci", app: {id: 15368}, head_sha: $head}])}' \
    > "$case_dir/github-runs.json"
  [ "$(jq -c '[.check_runs[] | {name, app: {id: .app.id}}]' "$case_dir/github-runs.json" | wc -c)" -gt 131072 ] \
    || fail "producer-large: the retained producer set must exceed one argument's 128 KB limit"
  run_required_case "$case_dir" 112 --attended-override -- --admin
  expect_code 0 "$RC" "producer-large: a green required check must merge: $(cat "$case_dir/stderr")"
  assert_grep 'pr merge' "$case_dir/gh.log" "producer-large: the accepted producer did not merge"
  pass "fm-pr-merge reads a check-run set larger than one command-line argument"
}

# A commit status carries no app id to compare, so an app-bound required context
# that arrives as a green status matches by name, while the same context left
# unreported still refuses.
test_app_bound_required_status_context_matches_by_name() {
  local case_dir head kind variant
  head=a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7
  for kind in classic ruleset; do
    for variant in reported absent; do
      case_dir=$(make_case "required-app-status-$kind-$variant")
      add_gh_mocks "$case_dir" "$head"
      if [ "$variant" = reported ]; then
        write_github_rollup_json "$case_dir" "$head" \
          "$(check_run ci COMPLETED SUCCESS)" \
          "$(status_context 'license/cla' SUCCESS)"
      fi
      write_github_required "$case_dir" "$kind:license/cla"
      if [ "$kind" = classic ]; then
        jq '.protection.required_status_checks.checks[0].app_id = 865473' \
          "$case_dir/github-branch.json" > "$case_dir/updated.json"
        mv "$case_dir/updated.json" "$case_dir/github-branch.json"
      else
        jq '.[1].parameters.required_status_checks[0].integration_id = 865473' \
          "$case_dir/github-required-rules.json" > "$case_dir/updated.json"
        mv "$case_dir/updated.json" "$case_dir/github-required-rules.json"
      fi
      printf '{"check_runs":[{"name":"ci","app":{"id":42},"head_sha":"%s"}]}\n' \
        "$head" > "$case_dir/github-runs.json"
      run_required_case "$case_dir" 111
      if [ "$variant" = reported ]; then
        expect_code 0 "$RC" "app-status-$kind-reported: a green app-bound status must merge: $(cat "$case_dir/stderr")"
        assert_logged_gh_merge "$case_dir" 111 example/repo --squash
      else
        expect_code 1 "$RC" "app-status-$kind-absent: an unreported app-bound status must refuse"
        assert_grep "required check 'license/cla' has not reported" "$case_dir/stderr" \
          "app-status-$kind-absent: the unreported status was not named"
        assert_no_grep 'pr merge' "$case_dir/gh.log" \
          "app-status-$kind-absent: gh pr merge ran with the status unreported"
      fi
    done
  done
  pass "fm-pr-merge matches an app-bound required commit status by name"
}

test_required_partial_reads_report_all_failures() {
  local case_dir head variant
  head=a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1
  for variant in branch rules both; do
    case_dir=$(make_case "required-partial-$variant")
    add_gh_mocks "$case_dir" "$head"
    write_github_required "$case_dir" classic:validate ruleset:lint
    case "$variant" in
      branch|both) printf 'read failed' > "$case_dir/github-branch-fail" ;;
    esac
    case "$variant" in
      rules|both) printf 'read failed' > "$case_dir/github-required-rules-fail" ;;
    esac
    run_required_case "$case_dir" 111
    expect_code 1 "$RC" "partial-$variant must refuse"
    case "$variant" in
      branch|both) assert_grep 'branch protection summary for base branch main could not be read' "$case_dir/stderr" "lost branch error" ;;
    esac
    case "$variant" in
      rules|both) assert_grep 'branch rules for base branch main could not be read' "$case_dir/stderr" "lost rules error" ;;
    esac
    case "$variant" in
      branch) assert_grep "required check 'lint' has not reported" "$case_dir/stderr" "lost rules requirement" ;;
      rules) assert_grep "required check 'validate' has not reported" "$case_dir/stderr" "lost classic requirement" ;;
    esac
    assert_no_grep 'pr merge' "$case_dir/gh.log" "partial read reached merge"
  done
  pass "fm-pr-merge reports known missing checks and all independent read errors"
}

test_required_check_that_never_reported_refuses() {
  local case_dir head kind
  head=a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1
  for kind in classic ruleset; do
    case_dir=$(make_case "github-required-absent-$kind")
    add_gh_mocks "$case_dir" "$head"
    write_github_required "$case_dir" "$kind:ci" "$kind:validate"
    run_required_case "$case_dir" 90
    expect_code 1 "$RC" "required-absent-$kind: an unreported required check must refuse"
    assert_grep "required check 'validate' has not reported at head $head" "$case_dir/stderr" \
      "required-absent-$kind: the unreported required check was not named"
    assert_grep 'these required checks have not reported: validate' "$case_dir/stderr" \
      "required-absent-$kind: the summary did not name the unreported check"
    assert_no_grep "required check 'ci'" "$case_dir/stderr" \
      "required-absent-$kind: a reported green required check was called missing"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "required-absent-$kind: gh pr merge ran with a required check unreported"
    assert_no_grep 'verified: ' "$case_dir/stderr" \
      "required-absent-$kind: the refusal still claimed a verified head"
  done
  pass "fm-pr-merge refuses when a required check from branch protection or a ruleset never reported"
}

test_required_checks_reported_and_green_merge() {
  local case_dir head
  head=a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2
  case_dir=$(make_case github-required-present)
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run ci COMPLETED SUCCESS)" \
    "$(status_context 'license/cla' SUCCESS)"
  write_github_required "$case_dir" classic:ci ruleset:license/cla ruleset:ci
  run_required_case "$case_dir" 91
  expect_code 0 "$RC" "required-present: every required check reported and green must merge: $(cat "$case_dir/stderr")"
  assert_grep 'api repos/example/repo/branches/main' "$case_dir/gh.log" \
    "required-present: the branch protection summary was not read"
  assert_grep 'api --paginate repos/example/repo/rules/branches/main' "$case_dir/gh.log" \
    "required-present: the branch rules were not read"
  assert_grep "every unwaived required check reported and every unwaived check green at head $head" \
    "$case_dir/stderr" "required-present: the verified line did not state the required checks reported"
  assert_logged_gh_merge "$case_dir" 91 example/repo --squash
  pass "fm-pr-merge merges when every required check reported and is green"
}

test_red_and_unreported_checks_are_reported_together() {
  local case_dir head
  head=a3a3a3a3a3a3a3a3a3a3a3a3a3a3a3a3a3a3a3a3
  case_dir=$(make_case github-red-and-unreported)
  add_gh_mocks "$case_dir" "$head"
  write_github_rollup_json "$case_dir" "$head" \
    "$(check_run lint COMPLETED FAILURE)"
  sed 's/"isDraft":false/"isDraft":true/' "$case_dir/github-view.json" > "$case_dir/view.tmp"
  mv "$case_dir/view.tmp" "$case_dir/github-view.json"
  write_github_required "$case_dir" classic:lint ruleset:validate
  run_required_case "$case_dir" 92
  expect_code 1 "$RC" "red-and-unreported: must refuse"
  assert_grep 'the pull request is a draft' "$case_dir/stderr" \
    "red-and-unreported: the draft condition was dropped"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" \
    "red-and-unreported: the red check was dropped"
  assert_grep "required check 'validate' has not reported" "$case_dir/stderr" \
    "red-and-unreported: the unreported required check was dropped"
  assert_grep 'these checks are not green: lint' "$case_dir/stderr" \
    "red-and-unreported: the red summary was dropped"
  assert_grep 'these required checks have not reported: validate' "$case_dir/stderr" \
    "red-and-unreported: the unreported summary was dropped"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "red-and-unreported: gh pr merge ran"
  pass "fm-pr-merge reports a red check and an unreported required check together with every other failure"
}

test_unreadable_required_set_refuses() {
  local case_dir head label
  head=a4a4a4a4a4a4a4a4a4a4a4a4a4a4a4a4a4a4a4a4
  for label in branch-read-fails branch-shape rules-read-fails rules-forbidden rules-shape; do
    case_dir=$(make_case "github-required-unreadable-$label")
    add_gh_mocks "$case_dir" "$head"
    case "$label" in
      branch-read-fails)
        printf 'gh: Not Found (HTTP 404)\n' > "$case_dir/github-branch-fail"
        ;;
      branch-shape)
        printf '{"name":"main","protected":true}\n' > "$case_dir/github-branch.json"
        ;;
      rules-read-fails)
        printf 'gh: Not Found (HTTP 404)\n' > "$case_dir/github-required-rules-fail"
        ;;
      rules-forbidden)
        printf 'gh: Resource not accessible by personal access token (HTTP 403)\n' \
          > "$case_dir/github-required-rules-fail"
        ;;
      rules-shape)
        printf '[{"type":"required_status_checks","parameters":{}}]\n' \
          > "$case_dir/github-required-rules.json"
        ;;
    esac
    # A waiver names one check, so it can never stand in for a required set
    # that could not be read.
    run_required_case "$case_dir" 93 --allow-missing validate
    expect_code 1 "$RC" "required-unreadable-$label: an unreadable required set must refuse"
    case "$label" in
      branch-*)
        assert_grep 'the branch protection summary for base branch main could not be read, so a required check that has not reported cannot be ruled out' \
          "$case_dir/stderr" "required-unreadable-$label: the refusal did not name the unreadable source"
        ;;
      rules-*)
        assert_grep 'the branch rules for base branch main could not be read, so a required check that has not reported cannot be ruled out' \
          "$case_dir/stderr" "required-unreadable-$label: the refusal did not name the unreadable source"
        ;;
    esac
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "required-unreadable-$label: gh pr merge ran on an unreadable required set"
  done

  # GitHub's plan-gated refusal means the repository cannot have branch rules
  # at all, which is a readable answer, so the classic set alone decides.
  case_dir=$(make_case github-required-plan-gated)
  add_gh_mocks "$case_dir" "$head"
  printf 'gh: Upgrade to GitHub Pro or make this repository public to enable this feature. (HTTP 403)\n' \
    > "$case_dir/github-required-rules-fail"
  run_required_case "$case_dir" 94
  expect_code 0 "$RC" "required-plan-gated: a plan without branch rules must not read as unreadable: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 94 example/repo --squash

  case_dir=$(make_case github-required-plan-gated-classic-absent)
  add_gh_mocks "$case_dir" "$head"
  write_github_required "$case_dir" classic:validate
  printf 'gh: Upgrade to GitHub Pro or make this repository public to enable this feature. (HTTP 403)\n' \
    > "$case_dir/github-required-rules-fail"
  run_required_case "$case_dir" 95
  expect_code 1 "$RC" "required-plan-gated-classic-absent: a classic required check must still be enforced"
  assert_grep "required check 'validate' has not reported" "$case_dir/stderr" \
    "required-plan-gated-classic-absent: the unreported classic check was not named"
  pass "fm-pr-merge refuses when the required checks cannot be read, and tells a plan without rules apart"
}

test_allow_missing_waives_only_the_named_unreported_check() {
  local case_dir head
  head=a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5

  case_dir=$(make_case github-allow-missing-named)
  add_gh_mocks "$case_dir" "$head"
  write_github_required "$case_dir" classic:ci ruleset:validate
  run_required_case "$case_dir" 96 --allow-missing validate
  expect_code 0 "$RC" "allow-missing-named: the named waiver should merge: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 96 example/repo --squash

  case_dir=$(make_case github-allow-missing-other-missing)
  add_gh_mocks "$case_dir" "$head"
  write_github_required "$case_dir" ruleset:validate ruleset:e2e
  run_required_case "$case_dir" 97 --allow-missing validate
  expect_code 1 "$RC" "allow-missing-other-missing: another unreported check must still refuse"
  assert_grep "required check 'e2e' has not reported" "$case_dir/stderr" \
    "allow-missing-other-missing: the other unreported check was not named"
  assert_no_grep "required check 'validate'" "$case_dir/stderr" \
    "allow-missing-other-missing: the waived check was still reported"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "allow-missing-other-missing: gh pr merge ran with an unwaived unreported check"

  case_dir=$(make_case github-allow-missing-other-red)
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  write_github_required "$case_dir" ruleset:validate
  run_required_case "$case_dir" 98 --allow-missing validate
  expect_code 1 "$RC" "allow-missing-other-red: a red check must still refuse"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" \
    "allow-missing-other-red: the red check was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "allow-missing-other-red: gh pr merge ran with a red check"

  # The waiver covers absence only: a required check that did report red is
  # not missing, and waiving it takes --allow-red.
  case_dir=$(make_case github-allow-missing-names-red)
  add_gh_mocks "$case_dir" "$head"
  write_github_red_json "$case_dir" "$head" lint
  write_github_required "$case_dir" classic:lint
  run_required_case "$case_dir" 99 --allow-missing lint
  expect_code 1 "$RC" "allow-missing-names-red: a reported red check must not be waived as missing"
  assert_grep "check 'lint' is not green" "$case_dir/stderr" \
    "allow-missing-names-red: the red check was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "allow-missing-names-red: gh pr merge ran with a red required check"
  pass "fm-pr-merge --allow-missing waives only its named unreported check"
}

test_allow_missing_follows_the_allow_red_rules() {
  local case_dir head
  head=a6a6a6a6a6a6a6a6a6a6a6a6a6a6a6a6a6a6a6a6

  case_dir=$(make_case github-allow-missing-equals)
  add_gh_mocks "$case_dir" "$head"
  write_github_required "$case_dir" ruleset:validate
  run_required_case "$case_dir" 100 --allow-missing=validate
  expect_code 2 "$RC" "allow-missing-equals: the equals form must be refused"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "allow-missing-equals: gh pr merge ran for the equals form"

  case_dir=$(make_case github-allow-missing-duplicate)
  add_gh_mocks "$case_dir" "$head"
  write_github_required "$case_dir" ruleset:validate ruleset:e2e
  run_required_case "$case_dir" 101 --allow-missing validate --allow-missing e2e
  expect_code 2 "$RC" "allow-missing-duplicate: a second waiver must be refused"
  assert_grep '--allow-missing may be specified only once' "$case_dir/stderr" \
    "allow-missing-duplicate: the refusal did not say single use"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "allow-missing-duplicate: gh pr merge ran for two waivers"

  case_dir=$(make_case github-allow-missing-away)
  add_gh_mocks "$case_dir" "$head"
  write_github_required "$case_dir" ruleset:validate
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  run_required_case "$case_dir" 102 --allow-missing validate
  expect_code 2 "$RC" "allow-missing-away: the waiver must be refused while away"
  assert_grep '--allow-missing is attended-only' "$case_dir/stderr" \
    "allow-missing-away: the refusal did not name attended-only"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "allow-missing-away: gh pr merge ran despite an away waiver"

  case_dir=$(make_case github-allow-missing-away-after-view)
  add_gh_mocks "$case_dir" "$head"
  write_github_required "$case_dir" ruleset:validate
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  mv "$case_dir/state/.afk-contract" "$case_dir/away-record-after-view"
  run_required_case "$case_dir" 102 --allow-missing validate
  expect_code 2 "$RC" "allow-missing-away-after-view: late away publication must refuse the waiver"
  assert_grep '--allow-missing is attended-only' "$case_dir/stderr" \
    "allow-missing-away-after-view: the late refusal did not name attended-only"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "allow-missing-away-after-view: gh pr merge ran after late away publication"

  case_dir=$(make_case github-unreported-away)
  add_gh_mocks "$case_dir" "$head"
  write_github_required "$case_dir" ruleset:validate
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  run_required_case "$case_dir" 103
  expect_code 1 "$RC" "unreported-away: the away record must not waive an unreported check"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "unreported-away: gh pr merge ran with an unreported check while away"

  case_dir=$(make_gitlab_case gitlab-allow-missing)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --allow-missing validate \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  RC=$?
  set -e
  expect_code 2 "$RC" "gitlab-allow-missing: the waiver must not apply on GitLab"
  assert_grep '--allow-missing does not apply to GitLab' "$case_dir/stderr" \
    "gitlab-allow-missing: the refusal did not name GitLab"
  assert_grep '--allow-no-pipeline waives only a merge request with no head pipeline' "$case_dir/stderr" \
    "gitlab-allow-missing: the refusal did not point at the GitLab no-pipeline waiver"
  [ ! -s "$case_dir/glab.log" ] || fail "gitlab-allow-missing: glab ran despite the waiver"
  pass "fm-pr-merge --allow-missing is single use, attended-only, and GitHub-only like --allow-red"
}

test_allow_red_refused_on_forgejo() {
  local case_dir rc
  case_dir=$(make_forgejo_case forgejo-allow-red)
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --allow-red lint \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "forgejo-allow-red: --allow-red must not apply on Forgejo"
  assert_grep '--allow-red does not apply to Forgejo' "$case_dir/stderr" \
    "forgejo-allow-red: refusal did not name Forgejo"
  [ ! -s "$case_dir/tea.log" ] || fail "forgejo-allow-red: tea ran despite --allow-red"
  pass "fm-pr-merge refuses --allow-red on Forgejo"
}

test_allow_missing_refused_on_forgejo() {
  local case_dir rc
  case_dir=$(make_forgejo_case forgejo-allow-missing)
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --allow-missing validate \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "forgejo-allow-missing: --allow-missing must not apply on Forgejo"
  assert_grep '--allow-missing does not apply to Forgejo' "$case_dir/stderr" \
    "forgejo-allow-missing: refusal did not name Forgejo"
  [ ! -s "$case_dir/tea.log" ] || fail "forgejo-allow-missing: tea ran despite --allow-missing"
  pass "fm-pr-merge refuses --allow-missing on Forgejo"
}

# The code review gate (bin/fm-code-review.sh owns the classifier and record).
# Args: case_dir pr_number [merge args]...; sets RC.
run_review_case() {
  local case_dir=$1 number=$2
  shift 2
  set +e
  run_pr_merge "$case_dir" task-x1 "https://github.com/example/repo/pull/$number" "$@" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  RC=$?
  set -e
}

test_code_changing_pr_needs_a_trusted_review_record_for_its_diff() {
  local case_dir head=c0dec0dec0dec0dec0dec0dec0dec0dec0dec0de id
  case_dir=$(make_case review-missing)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_pr_files "$case_dir" docs/records/a.json bin/tool.sh
  clear_github_pr_review "$case_dir"
  run_review_case "$case_dir" 90
  expect_code 1 "$RC" "review-missing: an unreviewed code-changing PR must be refused"
  assert_grep 'unreviewed: diff' "$case_dir/stderr" "review-missing: refusal did not name the unreviewed diff"
  assert_grep 'fm-code-review.sh record' "$case_dir/stderr" "review-missing: refusal did not name the record step"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "review-missing: gh pr merge ran without a review"

  case_dir=$(make_case review-untrusted-or-stale)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_pr_files "$case_dir" bin/tool.sh
  id=$(github_pr_diff_id "$case_dir")
  {
    printf '['
    github_pr_comment NONE "<!-- fm-code-review v1 diff=$id head=$head -->"
    printf ','
    github_pr_comment OWNER "<!-- fm-code-review v1 diff=0123456789012345678901234567890123456789 head=$head -->"
    printf ']\n'
  } > "$case_dir/github-pr-comments.json"
  run_review_case "$case_dir" 91
  expect_code 1 "$RC" "review-untrusted-or-stale: an outsider's record or another diff's record must not count"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "review-untrusted-or-stale: gh pr merge ran"

  case_dir=$(make_case review-recorded)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_pr_files "$case_dir" bin/tool.sh
  id=$(github_pr_diff_id "$case_dir")
  {
    printf '['
    github_pr_comment COLLABORATOR "<!-- fm-code-review v1 diff=$id head=$head -->
Code review: findings fixed."
    printf ']\n'
  } > "$case_dir/github-pr-comments.json"
  run_review_case "$case_dir" 92
  expect_code 0 "$RC" "review-recorded: a reviewed code-changing PR must merge"
  assert_grep "reviewed: diff $id" "$case_dir/stderr" "review-recorded: the verified review was not reported"
  assert_logged_gh_merge "$case_dir" 92 example/repo --squash
  [ ! -e "$case_dir/state/code-review-waivers.log" ] || fail "review-recorded: a review that ran was logged as waived"
  pass "fm-pr-merge merges a code-changing PR only with a trusted review record for its current diff"
}

# The gate self-edit rule rides the same review gate: observe logs a merge
# enforce would refuse once it lands; enforce refuses it with the gate remedy.
test_gate_self_edit_observe_logs_and_enforce_refuses() {
  local case_dir head=c0dec0dec0dec0dec0dec0dec0dec0dec0dec0de id
  case_dir=$(make_case gate-observe)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_pr_files "$case_dir" .github/workflows/ci.yml
  id=$(github_pr_diff_id "$case_dir")
  { printf '['; github_pr_comment OWNER "<!-- fm-code-review v1 diff=$id head=$head -->"; printf ']\n'; } \
    > "$case_dir/github-pr-comments.json"
  run_review_case "$case_dir" 93
  expect_code 0 "$RC" "gate-observe: observe mode must not block the merge"
  assert_grep 'note: gate self-edit (observe): ' "$case_dir/stderr" "gate-observe: the would-block note was not printed"
  assert_logged_gh_merge "$case_dir" 93 example/repo --squash
  assert_grep "https://github.com/example/repo/pull/93	head=$head	" "$case_dir/state/gate-self-edit-observe.log" \
    "gate-observe: the landed merge was not logged as one enforce would refuse"

  case_dir=$(make_case gate-enforce)
  mkdir -p "$case_dir/wt" "$case_dir/home/config"
  printf 'enforce\n' > "$case_dir/home/config/gate-self-edit"
  add_gh_mocks "$case_dir" "$head"
  write_github_pr_files "$case_dir" .github/workflows/ci.yml
  id=$(github_pr_diff_id "$case_dir")
  { printf '['; github_pr_comment OWNER "<!-- fm-code-review v1 diff=$id head=$head -->"; printf ']\n'; } \
    > "$case_dir/github-pr-comments.json"
  run_review_case "$case_dir" 94
  expect_code 1 "$RC" "gate-enforce: a gate edit without a statement must be refused"
  assert_grep 'edits its own gate files (.github/workflows/ci.yml)' "$case_dir/stderr" "gate-enforce: the refusal did not name the gate files"
  assert_grep 'record https://github.com/example/repo/pull/94 --gate <statement>' "$case_dir/stderr" "gate-enforce: the refusal did not name the gate remedy"
  assert_grep "with $ROOT/bin/fm-code-review.sh record https://github.com/example/repo/pull/94 --gate '<statement>';" "$case_dir/stderr" "gate-enforce: the gate remedy did not name this home's script"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "gate-enforce: gh pr merge ran"

  # With no review yet, the record command the refusal names carries --gate,
  # which enforce mode refuses a record of a gate edit without.
  printf '[]\n' > "$case_dir/github-pr-comments.json"
  run_review_case "$case_dir" 94
  expect_code 1 "$RC" "gate-enforce-unreviewed: an unreviewed gate edit must be refused"
  assert_grep "run $ROOT/bin/fm-code-review.sh review https://github.com/example/repo/pull/94 --model " "$case_dir/stderr" "gate-enforce-unreviewed: the refusal did not name the review command"
  assert_grep "then run $ROOT/bin/fm-code-review.sh record https://github.com/example/repo/pull/94 --gate '<what the gate change loosens or tightens, or nothing loosened>'," "$case_dir/stderr" "gate-enforce-unreviewed: the record command lacked --gate"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "gate-enforce-unreviewed: gh pr merge ran"

  { printf '['; github_pr_comment OWNER "<!-- fm-code-review v1 diff=$id head=$head -->
Gate change: tightens the lint job; nothing loosened"; printf ']\n'; } > "$case_dir/github-pr-comments.json"
  run_review_case "$case_dir" 94
  expect_code 0 "$RC" "gate-enforce: a record stating the gate change must merge"
  assert_logged_gh_merge "$case_dir" 94 example/repo --squash
  [ ! -e "$case_dir/state/gate-self-edit-observe.log" ] || fail "gate-enforce: enforce mode wrote the observe log"
  pass "fm-pr-merge logs an observed gate self-edit after it lands and refuses an unstated one in enforce mode"
}

# Gives a case's repository a risk-tiers.toml on main, which the gh mock
# reports while the case keeps tier-remote.git. Args: case_dir
add_tier_remote() {
  git init -q --bare "$1/tier-remote.git"
}

# Arjun's 2026-11-10 ruling: no tier exempts a pull request, so under a table
# every merge needs its review, a path the table calls tinker and a record
# included, and the refusal names the exact commands that give it one.
test_review_tier_decides_whether_a_merge_needs_a_review() {
  local case_dir
  case_dir=$(make_case review-tinker)
  mkdir -p "$case_dir/wt"
  add_tier_remote "$case_dir"
  add_gh_mocks "$case_dir" cccccccccccccccccccccccccccccccccccccccc
  write_github_pr_files "$case_dir" hosts/thor/homebrew.nix
  clear_github_pr_review "$case_dir"
  run_review_case "$case_dir" 86
  expect_code 1 "$RC" "review-tinker: a PR the fleet's classifier calls standard must be refused without a review"
  assert_grep "is standard tier for review (the test table names it standard)" "$case_dir/stderr" "review-tinker: refusal did not say why"
  assert_grep "run $ROOT/bin/fm-code-review.sh review https://github.com/example/repo/pull/86 --model claude-opus-5-5 --author <family>," "$case_dir/stderr" "review-tinker: refusal did not name the resolved review command"
  assert_grep "then run $ROOT/bin/fm-code-review.sh record https://github.com/example/repo/pull/86," "$case_dir/stderr" "review-tinker: refusal did not name the record command"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "review-tinker: gh pr merge ran without a review"

  case_dir=$(make_case review-table-records)
  mkdir -p "$case_dir/wt"
  add_tier_remote "$case_dir"
  add_gh_mocks "$case_dir" cccccccccccccccccccccccccccccccccccccccc
  write_github_pr_files "$case_dir" docs/records/a.json
  clear_github_pr_review "$case_dir"
  run_review_case "$case_dir" 87
  expect_code 1 "$RC" "review-table-records: a records-only PR its own table calls tinker still takes the fleet's tier"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "review-table-records: gh pr merge ran without a review"

  # Low review tier (Arjun, 2026-12-10, review redesign spec item 1): the
  # merge needs no record, and the published review status says why.
  case_dir=$(make_case review-low)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" cccccccccccccccccccccccccccccccccccccccc
  write_github_pr_files "$case_dir" docs/records/a.json
  clear_github_pr_review "$case_dir"
  printf 'low: every changed path is low for example/repo: docs/records/a.json\n' > "$case_dir/tier"
  run_review_case "$case_dir" 88
  expect_code 0 "$RC" "review-low: a low-tier PR must merge on its checks alone: $(cat "$case_dir/stderr")"
  assert_grep "verified: exempt: https://github.com/example/repo/pull/88 is low tier for review" "$case_dir/stderr" "review-low: the exemption was not reported"
  assert_grep '--review example/repo --files ' "$case_dir/risk-tier.log" "review-low: the merge did not ask the fleet's classifier"
  assert_logged_gh_merge "$case_dir" 88 example/repo --squash
  pass "fm-pr-merge merges a low review tier on its checks alone and names the exact review commands for any other"
}

test_review_state_unreadable_refuses() {
  local case_dir
  case_dir=$(make_case review-unreadable)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" dededededededededededededededededededede
  : > "$case_dir/github-pr-comments-fail"
  run_review_case "$case_dir" 93
  expect_code 1 "$RC" "review-unreadable: unreadable review records must refuse"
  assert_grep 'code review state could not be read' "$case_dir/stderr" "review-unreadable: refusal did not say why"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "review-unreadable: gh pr merge ran"
  pass "fm-pr-merge refuses when the code review state cannot be read"
}

test_waive_review_merges_once_and_is_logged() {
  local case_dir head=feedfacefeedfacefeedfacefeedfacefeedface line
  case_dir=$(make_case review-waived)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_pr_files "$case_dir" bin/tool.sh
  clear_github_pr_review "$case_dir"
  run_review_case "$case_dir" 94 --waive-review 'hotfix, captain said ship it'
  expect_code 0 "$RC" "review-waived: an attended waiver must let the merge proceed"
  assert_logged_gh_merge "$case_dir" 94 example/repo --squash
  line=$(cat "$case_dir/state/code-review-waivers.log")
  case "$line" in
    *$'\ttask-x1\thttps://github.com/example/repo/pull/94\thead='"$head"$'\thotfix, captain said ship it') ;;
    *) fail "review-waived: unexpected waiver log line: $line" ;;
  esac

  case_dir=$(make_case review-waiver-unneeded)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  run_review_case "$case_dir" 95 --waive-review 'not needed'
  expect_code 0 "$RC" "review-waiver-unneeded: a reviewed PR must merge"
  assert_grep 'was not needed' "$case_dir/stderr" "review-waiver-unneeded: the unused waiver was not reported"
  [ ! -e "$case_dir/state/code-review-waivers.log" ] || fail "review-waiver-unneeded: an unused waiver was logged"
  case_dir=$(make_case review-waiver-merge-fails)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir" "$head"
  write_github_pr_files "$case_dir" bin/tool.sh
  clear_github_pr_review "$case_dir"
  run_review_case "$case_dir" 98 --waive-review 'merge will fail'
  [ "$RC" -ne 0 ] || fail "review-waiver-merge-fails: a failed merge must fail"
  [ ! -e "$case_dir/state/code-review-waivers.log" ] || fail "review-waiver-merge-fails: a waiver was logged for a merge the forge refused"
  pass "fm-pr-merge --waive-review merges an unreviewed PR and logs only a waiver a landed merge used"
}

test_waive_review_is_attended_github_only_and_well_formed() {
  local case_dir head=abcdabcdabcdabcdabcdabcdabcdabcdabcdabcd
  case_dir=$(make_case review-waiver-away)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_pr_files "$case_dir" bin/tool.sh
  clear_github_pr_review "$case_dir"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  run_review_case "$case_dir" 96 --waive-review 'away'
  expect_code 2 "$RC" "review-waiver-away: --waive-review must be refused while away"
  assert_grep '--waive-review is attended-only' "$case_dir/stderr" "review-waiver-away: refusal did not name attended-only"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "review-waiver-away: gh pr merge ran"
  [ ! -e "$case_dir/state/code-review-waivers.log" ] || fail "review-waiver-away: a refused waiver was logged"

  case_dir=$(make_gitlab_case gitlab-waive-review)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --waive-review 'gitlab' \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  RC=$?
  set -e
  expect_code 2 "$RC" "gitlab-waive-review: --waive-review must not apply on GitLab"
  assert_grep '--waive-review applies only to GitHub' "$case_dir/stderr" "gitlab-waive-review: refusal did not name GitHub"
  [ ! -s "$case_dir/glab.log" ] || fail "gitlab-waive-review: glab ran despite --waive-review"

  case_dir=$(make_case review-waiver-shape)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  run_review_case "$case_dir" 97 --waive-review
  expect_code 2 "$RC" "review-waiver-shape: --waive-review needs a reason"
  run_review_case "$case_dir" 97 --waive-review=inline
  expect_code 2 "$RC" "review-waiver-shape: --waive-review=<reason> must be refused"
  run_review_case "$case_dir" 97 --waive-review one --waive-review two
  expect_code 2 "$RC" "review-waiver-shape: a second --waive-review must be refused"
  run_review_case "$case_dir" 97 --waive-review $'two\nlines'
  expect_code 2 "$RC" "review-waiver-shape: a multi-line reason must be refused"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "review-waiver-shape: gh pr merge ran"
  pass "fm-pr-merge --waive-review is attended-only, GitHub-only, and takes one one-line reason"
}

# --allow-no-pipeline is for a GitLab repository that deliberately runs no merge
# request pipeline: it waives only a head_pipeline GitLab reports as null, and
# the merge stays bound to the verified head.
test_allow_no_pipeline_merges_only_a_null_head_pipeline() {
  local case_dir rc merge_line name spec expected
  case_dir=$(make_gitlab_case gitlab-no-pipeline-waived pipeline=null)
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --allow-no-pipeline \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "gitlab-no-pipeline-waived: a merge request with no head pipeline should merge: $(cat "$case_dir/stderr")"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  [ "$merge_line" = "GITLAB_HOST=$MR_HOST mr merge 7 -R $MR_PROJECT_URL --sha $MR_HEAD --yes" ] \
    || fail "gitlab-no-pipeline-waived: unexpected merge invocation: '$merge_line'"
  assert_grep "at head $MR_HEAD, with no head pipeline, waived by --allow-no-pipeline" "$case_dir/stderr" \
    "gitlab-no-pipeline-waived: the waived verification was not reported"

  case_dir=$(make_gitlab_case gitlab-no-pipeline-flag-absent pipeline=null)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "gitlab-no-pipeline-flag-absent: no head pipeline must still refuse by default"
  assert_grep 'the head pipeline status is "none", not success' "$case_dir/stderr" \
    "gitlab-no-pipeline-flag-absent: the refusal did not name the missing pipeline"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "gitlab-no-pipeline-flag-absent: a merge was attempted without the waiver"

  # A pipeline that exists is a verdict, never an absence, so the waiver does
  # not reach it; and every other condition still holds beside the waiver.
  set -- \
    "failed|pipeline_status=failed|the head pipeline status is \"failed\", not success" \
    "running|pipeline_status=running|the head pipeline status is \"running\", not success" \
    "canceled|pipeline_status=canceled|the head pipeline status is \"canceled\", not success" \
    "stale|pipeline_sha=$MR_STALE_HEAD|the head pipeline ran at \"$MR_STALE_HEAD\", not at the current head $MR_HEAD" \
    "not-mergeable|pipeline=null detail=ci_must_pass|detailed_merge_status is \"ci_must_pass\", not mergeable" \
    "discussions|pipeline=null discussions=false|blocking_discussions_resolved is \"false\", not true" \
    "conflicts|pipeline=null conflicts=true|has_conflicts is \"true\", not false"
  for spec in "$@"; do
    name=${spec%%|*}
    expected=${spec##*|}
    spec=${spec#*|}
    # shellcheck disable=SC2086 # the field list is deliberately word-split
    case_dir=$(make_gitlab_case "gitlab-no-pipeline-refuse-$name" ${spec%%|*})
    set +e
    run_pr_merge "$case_dir" task-x1 "$MR_URL" --allow-no-pipeline \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "gitlab-no-pipeline-refuse-$name: the waiver must not merge"
    assert_grep "$expected" "$case_dir/stderr" \
      "gitlab-no-pipeline-refuse-$name: the refusal did not name the failing condition"
    [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
      || fail "gitlab-no-pipeline-refuse-$name: a merge was attempted despite the refusal"
  done

  # An absent head_pipeline field is unreadable state, not a reported absence.
  case_dir=$(make_gitlab_case gitlab-no-pipeline-field-missing)
  "$JQ_BIN" -c 'del(.head_pipeline)' "$case_dir/mr.json" > "$case_dir/mr.json.new"
  mv "$case_dir/mr.json.new" "$case_dir/mr.json"
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --allow-no-pipeline \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "gitlab-no-pipeline-field-missing: an unread pipeline field must not be waived"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "gitlab-no-pipeline-field-missing: a merge was attempted on an unread pipeline field"
  pass "fm-pr-merge --allow-no-pipeline waives only a null GitLab head pipeline and keeps every other condition"
}

test_allow_no_pipeline_is_attended_only_and_gitlab_only() {
  local case_dir rc head
  case_dir=$(make_gitlab_case gitlab-no-pipeline-away pipeline=null)
  write_away_record "$case_dir" --words 'merge task-x1'
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --allow-no-pipeline \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "gitlab-no-pipeline-away: the waiver must be refused while away"
  assert_grep '--allow-no-pipeline is attended-only' "$case_dir/stderr" \
    "gitlab-no-pipeline-away: the refusal did not name attended-only"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "gitlab-no-pipeline-away: glab merged despite an away waiver"

  case_dir=$(make_gitlab_case gitlab-no-pipeline-equals pipeline=null)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --allow-no-pipeline=true \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "gitlab-no-pipeline-equals: a value must be refused"
  [ ! -s "$case_dir/glab.log" ] || fail "gitlab-no-pipeline-equals: glab ran for a valued flag"

  head=abababababababababababababababababababab
  case_dir=$(make_case github-no-pipeline)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/88 --allow-no-pipeline \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "github-no-pipeline: the waiver must not apply on GitHub"
  assert_grep '--allow-no-pipeline applies only to GitLab' "$case_dir/stderr" \
    "github-no-pipeline: the refusal did not name GitLab"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-no-pipeline: gh pr merge ran despite the waiver"

  case_dir=$(make_forgejo_case forgejo-no-pipeline)
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --allow-no-pipeline \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "forgejo-no-pipeline: the waiver must not apply on Forgejo"
  assert_grep '--allow-no-pipeline applies only to GitLab' "$case_dir/stderr" \
    "forgejo-no-pipeline: the refusal did not name GitLab"
  [ ! -s "$case_dir/tea.log" ] || fail "forgejo-no-pipeline: tea ran despite the waiver"
  pass "fm-pr-merge --allow-no-pipeline is attended-only, takes no value, and applies only to GitLab"
}

test_github_red_checks_refuse_and_allow_red_waives_named
test_github_draft_or_unreadable_draft_state_refuses
test_superseded_failed_check_run_no_longer_refuses
test_check_runs_never_supersede_status_contexts
test_current_failed_check_run_still_refuses
test_late_finishing_old_success_does_not_hide_current_failure
test_late_finishing_old_cancellation_is_superseded
test_cancelled_run_is_superseded_by_a_newer_green_run
test_cancelled_run_stays_red_without_a_newer_green_run
test_required_check_only_a_dropped_run_reported_counts_as_missing
test_unfinished_rerun_keeps_a_check_red
test_supersession_never_crosses_check_names
test_undated_runs_never_supersede
test_allow_red_still_waives_only_the_current_failure
test_allow_red_is_refused_while_away
test_quiet_record_keeps_merges_attended
test_allow_red_requires_one_separate_name
test_allow_red_waives_each_named_check_and_nothing_else
test_away_record_permits_any_green_merge_under_away_authority
test_away_branch_actor_merges_green_under_the_record
test_attended_branch_merges_its_standing_class
test_attended_branch_refuses_outside_its_standing_class
test_attended_branch_records_a_ready_pr_then_merges_it
test_away_branch_refuses_when_record_archived_during_preflight
test_away_posture_refuses_asynchronous_merge_paths
test_away_plan_gated_403_does_not_block_the_merge
test_away_record_does_not_bypass_red_or_identity
test_unreadable_away_record_refuses_merge
test_away_record_cannot_change_between_the_authority_read_and_the_merge
test_a_record_made_unreadable_before_the_merge_refuses_it
test_merge_refuses_when_the_away_record_cannot_be_locked
test_allow_red_refused_on_gitlab
test_required_check_that_never_reported_refuses
test_required_checks_reported_and_green_merge
test_red_and_unreported_checks_are_reported_together
test_unreadable_required_set_refuses
test_allow_missing_waives_only_the_named_unreported_check
test_allow_missing_follows_the_allow_red_rules
test_required_producer_identity
test_required_producer_identity_survives_a_large_check_run_set
test_app_bound_required_status_context_matches_by_name
test_required_partial_reads_report_all_failures
test_allow_red_refused_on_forgejo
test_allow_missing_refused_on_forgejo
test_code_changing_pr_needs_a_trusted_review_record_for_its_diff
test_gate_self_edit_observe_logs_and_enforce_refuses
test_review_tier_decides_whether_a_merge_needs_a_review
test_review_state_unreadable_refuses
test_waive_review_merges_once_and_is_logged
test_waive_review_is_attended_github_only_and_well_formed
test_allow_no_pipeline_merges_only_a_null_head_pipeline
test_allow_no_pipeline_is_attended_only_and_gitlab_only

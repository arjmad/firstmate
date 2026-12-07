#!/usr/bin/env bash
# Tests for bin/fm-pr-merge.sh: the gates the PR body drives: the Merge
# Danger door, the captain approval file, sites visual review, the squash
# summary, and the Class line.
# Shared fixtures live in tests/pr-merge-helpers.sh; the core merge cases
# live in tests/fm-pr-merge.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/pr-merge-helpers.sh"

test_two_way_and_missing_door_merge_as_today() {
  local case_dir rc
  case_dir=$(make_case door-two-way)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 7171717171717171717171717171717171717171
  file_task_x1 "$case_dir"
  # Prose naming a one-way door does not outvote a plain two-way Door line.
  set_pr_body "$case_dir/github-view.json" body $'## Merge Danger\n\nDoor: two-way door, revert is one click\n\nThis is not a one-way door.\n\nBlast Radius: docs'
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/71 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "door-two-way: a two-way door must merge under standing authority"$'\n'"$(cat "$case_dir/stderr")"
  assert_grep 'is marked a two-way door' "$case_dir/stderr" \
    "door-two-way: the two-way reading was not reported"
  assert_logged_gh_merge "$case_dir" 71 example/repo --squash

  case_dir=$(make_case door-missing)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 7272727272727272727272727272727272727272
  file_task_x1 "$case_dir"
  set_pr_body "$case_dir/github-view.json" body $'## Summary\n\nAn older PR body.'
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/72 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "door-missing: a body with no Door line must still merge"$'\n'"$(cat "$case_dir/stderr")"
  assert_grep 'carries no Door line' "$case_dir/stderr" \
    "door-missing: the missing Door line was not noticed"
  assert_logged_gh_merge "$case_dir" 72 example/repo --squash
  captain_hold "$case_dir" open task-x1 >/dev/null 2>&1 \
    && fail "door-missing: a body with no Door line held the task"
  pass "fm-pr-merge merges a two-way or unmarked door as today, noticing a missing Door line"
}

test_one_way_door_holds_for_the_captain_until_his_word() {
  local case_dir rc show line
  case_dir=$(make_case door-one-way)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 7373737373737373737373737373737373737373
  file_task_x1 "$case_dir"
  set_pr_body "$case_dir/github-view.json" body "$(one_way_body)"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/73 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "door-one-way: a one-way door must be refused under standing authority"
  assert_grep 'marks it a one-way door' "$case_dir/stderr" \
    "door-one-way: the refusal did not name the one-way door"
  assert_grep 'now held for the captain' "$case_dir/stderr" \
    "door-one-way: the refusal did not say the task is held"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "door-one-way: the forge merge ran on a one-way door"
  captain_hold "$case_dir" open task-x1 >/dev/null 2>&1 \
    || fail "door-one-way: the task is not held for the captain"
  show=$(FM_HOME="$case_dir/home" "$ROOT/bin/fm-tasks-axi.sh" show task-x1 --full)
  assert_contains "$show" \
    '[arjun-only] One-way door PR https://github.com/example/repo/pull/73 needs your explicit word to merge; blast radius: customer orders' \
    "door-one-way: the hold reason does not carry the PR and its blast radius"
  assert_grep 'one_way_hold=https://github.com/example/repo/pull/73 7373737373737373737373737373737373737373' \
    "$case_dir/state/task-x1.meta" "door-one-way: the merge call was not recorded in the task metadata"
  bash -c '. "$1/bin/fm-pr-lib.sh" && fm_pr_poll_artifacts_valid "$2" task-x1 "$1/bin/fm-pr-poll.sh"' \
    _ "$ROOT" "$case_dir/state" \
    || fail "door-one-way: the recorded merge call left the PR poll unauthenticated, so the watcher rejects it"

  # While held, even the captain's flag waits for the hold's release.
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/73 --one-way-approved \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "door-one-way: a still-held one-way door must not merge"
  assert_grep 'still held for the captain' "$case_dir/stderr" \
    "door-one-way: the still-held refusal was not reported"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "door-one-way: the forge merge ran while the task was held"

  printf 'Merge PR 73.\n' > "$case_dir/decision"
  captain_hold "$case_dir" answer task-x1 --decision-file "$case_dir/decision" --release >/dev/null \
    || fail "door-one-way: the captain's answer could not be recorded"
  # A released hold alone is not his word for this merge.
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/73 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "door-one-way: a one-way door without --one-way-approved must refuse again"
  assert_grep 'already brought the captain this merge call' "$case_dir/stderr" \
    "door-one-way: the answered call was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "door-one-way: the forge merge ran without the captain's flag"
  captain_hold "$case_dir" open task-x1 >/dev/null 2>&1 \
    && fail "door-one-way: an answered call was held a second time"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/73 --one-way-approved \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "door-one-way: the captain's explicit word must merge"$'\n'"$(cat "$case_dir/stderr")"
  assert_grep "merging on the captain's explicit word" "$case_dir/stderr" \
    "door-one-way: the explicit merge was not reported"
  assert_logged_gh_merge "$case_dir" 73 example/repo --squash
  line=$(cat "$case_dir/state/one-way-door-merges.log")
  case "$line" in
    *$'\ttask-x1\thttps://github.com/example/repo/pull/73\thead=7373737373737373737373737373737373737373\tcustomer orders') ;;
    *) fail "door-one-way: unexpected one-way merge log line: $line" ;;
  esac
  pass "fm-pr-merge holds a one-way door for the captain and merges it only on his explicit word"
}

test_unreadable_door_is_a_one_way_door_on_every_forge() {
  local case_dir rc
  case_dir=$(make_case door-placeholder)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 7474747474747474747474747474747474747474
  file_task_x1 "$case_dir"
  set_pr_body "$case_dir/github-view.json" body $'## Merge Danger\n\n**Door:** <one-way or two-way>\n'
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/74 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "door-placeholder: an unfilled Door line must refuse"
  assert_grep 'neither plainly one-way nor plainly two-way' "$case_dir/stderr" \
    "door-placeholder: the unreadable Door line was not named"
  assert_grep 'blast radius: not stated' "$case_dir/stderr" \
    "door-placeholder: a missing blast radius was not stated"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "door-placeholder: the forge merge ran on an unfilled Door line"

  local body n=0
  for body in \
    '| Door | one-way |' \
    '1. **Door:** one-way' \
    '### Door: one-way' \
    '_Door:_ one-way' \
    $'```bash\n~~~\n```\n**Door:** one-way' \
    $'```x```\n**Door:** one-way' \
    '- [x] **Door:** one-way' \
    $'Strips `<!--` markers.\n**Door:** one-way\nAnd `-->` too.' \
    $'    **Door:** one-way' \
    'Door - one-way' \
    $'<!--\nDoor: one-way when irreversible\n-->\n**Door:** two-way' \
    '| Door | Blast Radius |' \
    'Door: two-way|one-way' \
    $'## Merge Danger\n\n**Blast Radius:** docs'; do
    n=$((n + 1))
    case_dir=$(make_case "door-variant-$n")
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" 7676767676767676767676767676767676767676
    file_task_x1 "$case_dir"
    set_pr_body "$case_dir/github-view.json" body "$body"
    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/76 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "door-variant-$n: $body must be read as a one-way door"
    assert_no_grep 'pr merge' "$case_dir/gh.log" \
      "door-variant-$n: the forge merge ran on $body"
  done

  case_dir=$(make_gitlab_case door-gitlab)
  file_task_x1 "$case_dir"
  set_pr_body "$case_dir/mr.json" description "$(one_way_body)"
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "door-gitlab: a one-way GitLab merge request must refuse"
  assert_no_grep 'mr merge' "$case_dir/glab.log" \
    "door-gitlab: glab merged a one-way door"
  captain_hold "$case_dir" open task-x1 >/dev/null 2>&1 \
    || fail "door-gitlab: the task is not held for the captain"

  case_dir=$(make_forgejo_case door-forgejo)
  file_task_x1 "$case_dir"
  set_pr_body "$case_dir/pr.json" body "$(one_way_body)"
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "door-forgejo: a one-way Forgejo pull request must refuse"
  assert_no_grep 'pulls/9/merge' "$case_dir/tea.log" \
    "door-forgejo: tea merged a one-way door"
  pass "fm-pr-merge reads an unfilled Door line as one-way and gates GitLab and Forgejo too"
}

test_one_way_approved_needs_a_recorded_hold() {
  local case_dir rc
  case_dir=$(make_case door-unheld-flag)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 7878787878787878787878787878787878787878
  file_task_x1 "$case_dir"
  set_pr_body "$case_dir/github-view.json" body "$(one_way_body)"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/78 --one-way-approved \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "door-unheld-flag: the flag must not skip bringing the captain the call"
  assert_grep 'records none' "$case_dir/stderr" \
    "door-unheld-flag: the missing hold was not named"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "door-unheld-flag: the forge merge ran on a one-way door the captain never saw"
  pass "fm-pr-merge refuses --one-way-approved for a one-way door that was never held"
}

test_one_way_approval_binds_to_the_head_the_captain_saw() {
  local case_dir rc
  case_dir=$(make_case door-head-moved)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 7979797979797979797979797979797979797979
  file_task_x1 "$case_dir"
  set_pr_body "$case_dir/github-view.json" body $'## Merge Danger\n\n**Door:** one-way\n\n**Blast Radius:** state_dir layout'
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/79 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "door-head-moved: a one-way door must be refused"
  assert_grep 'blast radius: state_dir layout' "$case_dir/stderr" \
    "door-head-moved: the blast radius lost its underscore"
  printf 'Merge PR 79.\n' > "$case_dir/decision"
  captain_hold "$case_dir" answer task-x1 --decision-file "$case_dir/decision" --release >/dev/null \
    || fail "door-head-moved: the captain's answer could not be recorded"
  # A push after the captain was asked is not what he approved.
  set_pr_body "$case_dir/github-view.json" headRefOid 8080808080808080808080808080808080808080
  printf '%s\n' 8080808080808080808080808080808080808080 > "$case_dir/github-head"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/79 --one-way-approved \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "door-head-moved: the captain's word must not cover a new head"
  assert_grep 'records none' "$case_dir/stderr" \
    "door-head-moved: the moved head was not refused as unasked"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "door-head-moved: the forge merged a head the captain never saw"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/79 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "door-head-moved: the new head must be refused"
  captain_hold "$case_dir" open task-x1 >/dev/null 2>&1 \
    || fail "door-head-moved: the new head was not brought to the captain as a new call"
  pass "fm-pr-merge binds --one-way-approved to the head the captain was asked about"
}

test_unplaceable_hold_leaves_no_approval_record() {
  local case_dir rc
  case_dir=$(make_case door-unplaceable)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8181818181818181818181818181818181818181
  set_pr_body "$case_dir/github-view.json" body "$(one_way_body)"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/81 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "door-unplaceable: a one-way door must be refused"
  assert_grep 'could not be held for the captain' "$case_dir/stderr" \
    "door-unplaceable: the failed hold was not reported"
  assert_no_grep 'one_way_hold=' "$case_dir/state/task-x1.meta" \
    "door-unplaceable: a merge call no captain was asked kept its approval record"
  pass "fm-pr-merge withdraws the one-way record when the captain hold cannot be placed"
}

test_one_way_approved_is_attended_only() {
  local case_dir rc
  case_dir=$(make_case door-away)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 7575757575757575757575757575757575757575
  file_task_x1 "$case_dir"
  set_pr_body "$case_dir/github-view.json" body "$(one_way_body)"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/75 --one-way-approved \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "door-away: --one-way-approved must be refused while away"
  assert_grep '--one-way-approved is attended-only' "$case_dir/stderr" \
    "door-away: the refusal did not name attended-only"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "door-away: the forge merge ran on a one-way door while away"
  pass "fm-pr-merge refuses --one-way-approved while the away-posture record exists"
}

# The squash-summary cases. A no-mistakes PR body: the operator intent first,
# then the drafted summary, then the appendix and its attestation comment.
SQUASH_TITLE='fix: wake once when a ready PR degrades'
SQUASH_BODY=$'## Intent\n\nraw operator brief with ~/private/paths\n\n## What Changed\n\n- Wake the merge poll once when a ready PR degrades.\n- Add shared PR polling helpers.\n\n  Indented detail line.\n### Notes\n- A subheading stays in the section.\n\n## Risk Assessment\n\nlow\n\n## Pipeline\n\n<!-- no-mistakes-pipeline-attestation:v1 {} -->\n'
SQUASH_SECTION=$'- Wake the merge poll once when a ready PR degrades.\n- Add shared PR polling helpers.\n\n  Indented detail line.\n### Notes\n- A subheading stays in the section.'

# Args: case_dir title body. Writes the PR title and body gh reports.
write_github_text() {
  jq -n --arg t "$2" --arg b "$3" '{title: $t, body: $b}' > "$1/github-text.json"
}

# The value gh pr merge received for one flag, or the literal ABSENT.
# Args: case_dir flag
github_merge_flag_value() {
  local arg prev='' found=ABSENT
  while IFS= read -r -d '' arg; do
    if [ "$prev" = "$2" ]; then
      found=$arg
    fi
    prev=$arg
  done < "$1/github-merge-args"
  printf '%s' "$found"
}

test_squash_summary_uses_title_and_what_changed() {
  local case_dir
  case_dir=$(make_case squash-summary)
  add_gh_mocks "$case_dir" 5151515151515151515151515151515151515151
  : > "$case_dir/home/config/pr-squash-summary"
  write_github_text "$case_dir" "$SQUASH_TITLE" "$SQUASH_BODY"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/61 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  expect_code 0 "$?" "squash-summary: the merge should succeed: $(cat "$case_dir/stderr")"
  set -e
  grep -qzx -- '--squash' "$case_dir/github-merge-args" \
    || fail "squash-summary: the default squash method was dropped"
  [ "$(github_merge_flag_value "$case_dir" --subject)" = "$SQUASH_TITLE (#61)" ] \
    || fail "squash-summary: unexpected subject '$(github_merge_flag_value "$case_dir" --subject)'"
  [ "$(github_merge_flag_value "$case_dir" --body)" = "$SQUASH_SECTION" ] \
    || fail "squash-summary: unexpected body: '$(github_merge_flag_value "$case_dir" --body)'"
  pass "fm-pr-merge squash-merges with the PR title and only its What Changed section when opted in"
}

test_squash_summary_reads_crlf_bodies() {
  local case_dir
  case_dir=$(make_case squash-summary-crlf)
  add_gh_mocks "$case_dir" 5151515151515151515151515151515151515151
  : > "$case_dir/home/config/pr-squash-summary"
  write_github_text "$case_dir" "$SQUASH_TITLE" "${SQUASH_BODY//$'\n'/$'\r\n'}"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/62 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  expect_code 0 "$?" "squash-summary-crlf: the merge should succeed: $(cat "$case_dir/stderr")"
  set -e
  [ "$(github_merge_flag_value "$case_dir" --body)" = "$SQUASH_SECTION" ] \
    || fail "squash-summary-crlf: a web-edited CRLF body did not yield the bare section"
  pass "fm-pr-merge reads the What Changed section from a CRLF PR body"
}

# Every case where the summary must not be applied leaves today's merge line.
test_squash_summary_falls_back_to_repository_default() {
  local case_dir label
  for label in no-flag no-section empty-section unreadable merge-method rebase-method; do
    case_dir=$(make_case "squash-fallback-$label")
    add_gh_mocks "$case_dir" 5151515151515151515151515151515151515151
    [ "$label" = no-flag ] || : > "$case_dir/home/config/pr-squash-summary"
    case "$label" in
      no-section) write_github_text "$case_dir" "$SQUASH_TITLE" $'## Summary\n\nno drafted section\n' ;;
      empty-section) write_github_text "$case_dir" "$SQUASH_TITLE" $'## What Changed\n\n\n## Testing\n\nok\n' ;;
      unreadable) ;;
      *) write_github_text "$case_dir" "$SQUASH_TITLE" "$SQUASH_BODY" ;;
    esac
    set +e
    if [ "$label" = merge-method ]; then
      run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/63 -- --merge \
        > "$case_dir/stdout" 2> "$case_dir/stderr"
    elif [ "$label" = rebase-method ]; then
      run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/63 -- --rebase \
        > "$case_dir/stdout" 2> "$case_dir/stderr"
    else
      run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/63 \
        > "$case_dir/stdout" 2> "$case_dir/stderr"
    fi
    expect_code 0 "$?" "squash-fallback-$label: the merge should still succeed: $(cat "$case_dir/stderr")"
    set -e
    if [ "$label" = merge-method ]; then
      assert_logged_gh_merge "$case_dir" 63 example/repo --merge
    elif [ "$label" = rebase-method ]; then
      assert_logged_gh_merge "$case_dir" 63 example/repo --rebase
    else
      assert_logged_gh_merge "$case_dir" 63 example/repo --squash
    fi
    if [ "$label" = no-flag ]; then
      # Without the flag the run is today's: the exact merge line above, no
      # read of the PR text, and nothing new on stderr.
      assert_no_grep 'title,body' "$case_dir/gh.log" \
        "squash-fallback-no-flag: the PR text was read without the opt-in"
      assert_no_grep 'squash commit' "$case_dir/stderr" \
        "squash-fallback-no-flag: the opt-in reported on a run without it"
    fi
    if [ "$label" = unreadable ]; then
      assert_grep 'keeps the repository default' "$case_dir/stderr" \
        "squash-fallback-unreadable: the unread PR text was not reported"
    fi
  done
  pass "fm-pr-merge keeps the repository's squash text when not opted in, the section is absent or empty, the PR text is unreadable, or the method is merge or rebase"
}

test_squash_summary_caller_commit_text_wins() {
  local case_dir spelling
  for spelling in subject subject-eq body body-file short-t short-b short-cluster-b short-F; do
    case_dir=$(make_case "squash-caller-$spelling")
    add_gh_mocks "$case_dir" 5151515151515151515151515151515151515151
    : > "$case_dir/home/config/pr-squash-summary"
    write_github_text "$case_dir" "$SQUASH_TITLE" "$SQUASH_BODY"
    set -- --squash
    case "$spelling" in
      subject) set -- "$@" --subject 'caller subject' ;;
      subject-eq) set -- "$@" '--subject=caller subject' ;;
      body) set -- "$@" --body 'caller body' ;;
      body-file) set -- "$@" --body-file /dev/null ;;
      short-t) set -- "$@" -t 'caller subject' ;;
      short-b) set -- "$@" -b 'caller body' ;;
      short-cluster-b) set -- "$@" -sb 'caller body' ;;
      short-F) set -- "$@" -F /dev/null ;;
    esac
    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/64 -- "$@" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    expect_code 0 "$?" "squash-caller-$spelling: the merge should succeed: $(cat "$case_dir/stderr")"
    set -e
    assert_logged_gh_merge "$case_dir" 64 example/repo "$@"
    assert_no_grep 'What Changed\|Wake the merge poll' "$case_dir/gh.log" \
      "squash-caller-$spelling: the PR summary was added beside the caller's own commit text"
  done
  pass "fm-pr-merge never adds the PR summary when the caller passed its own subject or body"
}

test_squash_summary_leaves_gitlab_and_forgejo_untouched() {
  local case_dir merge_line
  case_dir=$(make_gitlab_case squash-gitlab)
  : > "$case_dir/home/config/pr-squash-summary"
  run_pr_merge "$case_dir" task-x1 "$MR_URL" > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "squash-gitlab: the merge should succeed: $(cat "$case_dir/stderr")"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  [ "$merge_line" = "GITLAB_HOST=$MR_HOST mr merge 7 -R $MR_PROJECT_URL --sha $MR_HEAD --yes" ] \
    || fail "squash-gitlab: the opt-in changed the GitLab merge: '$merge_line'"
  case_dir=$(make_forgejo_case squash-forgejo)
  : > "$case_dir/home/config/pr-squash-summary"
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "squash-forgejo: the merge should succeed: $(cat "$case_dir/stderr")"
  merge_line=$(tea_merge_line "$case_dir/tea.log")
  case "$merge_line" in
    *"/pulls/9/merge -f Do=merge -f head_commit_id=$FJ_HEAD") : ;;
    *) fail "squash-forgejo: the opt-in changed the Forgejo merge: '$merge_line'" ;;
  esac
  pass "fm-pr-merge leaves GitLab and Forgejo merges unchanged under the squash-summary opt-in"
}

# Fenced code is never read as a heading: a fenced "## What Changed" in the
# intent is not the section, and a "## " line inside a ``` or ~~~ block in the
# section does not end it (CommonMark: a fence closes only on a run of the
# same character at least as long as the one that opened it).
test_squash_summary_ignores_headings_inside_code_fences() {
  local case_dir label body want
  for label in fenced-heading-in-section fenced-section-before-real-one \
    inline-code-in-section inline-code-before-section; do
    case "$label" in
      # A backtick run whose info string holds a backtick is inline code
      # (CommonMark), so it opens no fence that could hide a heading.
      inline-code-in-section)
        body=$'## What Changed\n\n```fm --help``` now lists the flag.\n- Keep the rest.\n\n## Risk Assessment\n\nlow\n\n<!-- no-mistakes-pipeline-attestation:v1 {} -->\n'
        want=$'```fm --help``` now lists the flag.\n- Keep the rest.'
        ;;
      inline-code-before-section)
        body=$'## Intent\n\nRun ```fm --help``` first.\n\n## What Changed\n\n- Real summary.\n\n## Testing\n\nok\n'
        want='- Real summary.'
        ;;
      fenced-heading-in-section)
        body=$'## What Changed\n\n- Document the config file.\n\n````md\n## Usage\n```\nfm --help\n````\n\n~~~\n## Not a heading\n~~~\n- Keep the rest.\n\n## Risk Assessment\n\nlow\n'
        want=$'- Document the config file.\n\n````md\n## Usage\n```\nfm --help\n````\n\n~~~\n## Not a heading\n~~~\n- Keep the rest.'
        ;;
      fenced-section-before-real-one)
        body=$'## Intent\n\nExample body:\n\n```\n## What Changed\n- fake summary\n```\n\n## What Changed\n\n- Real summary.\n\n## Testing\n\nok\n'
        want='- Real summary.'
        ;;
    esac
    case_dir=$(make_case "squash-fence-$label")
    add_gh_mocks "$case_dir" 5151515151515151515151515151515151515151
    : > "$case_dir/home/config/pr-squash-summary"
    write_github_text "$case_dir" "$SQUASH_TITLE" "$body"
    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/65 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    expect_code 0 "$?" "squash-fence-$label: the merge should succeed: $(cat "$case_dir/stderr")"
    set -e
    [ "$(github_merge_flag_value "$case_dir" --body)" = "$want" ] \
      || fail "squash-fence-$label: unexpected body: '$(github_merge_flag_value "$case_dir" --body)'"
  done
  pass "fm-pr-merge ignores headings inside fenced code, and treats a backtick run holding a backtick as inline code, when reading the What Changed section"
}


# The captain-approval comment (audit a4-09): posted with the exact line before
# the merge, a failed post refuses, a bad file refuses before any forge call,
# and the flag is refused while away.
test_captain_approval_file_posts_the_approval_before_the_merge() {
  local case_dir rc head=a409a409a409a409a409a409a409a409a409a409
  case_dir=$(make_case captain-approval-posts)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf '  ship the new theme  \n\n  tonight\n' > "$case_dir/approval"
  touch -t 202611251230 "$case_dir/approval"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/97 \
    --captain-approval-file "$case_dir/approval" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "captain-approval-posts: the merge should succeed: $(cat "$case_dir/stderr")"
  [ "$(head -n 1 "$case_dir/github-posted-comment")" = "Approved: Arjun $(TZ=UTC date -u -r "$case_dir/approval" +%Y-%m-%d): ship the new theme tonight" ] \
    || fail "captain-approval-posts: unexpected comment: $(cat "$case_dir/github-posted-comment")"
  [ "$(sed -n 2p "$case_dir/github-posted-comment")" = "Head: $head" ] \
    || fail "captain-approval-posts: the comment does not name the verified head"
  head -n 1 "$case_dir/github-posted-comment" | grep -Eq '^Approved: Arjun [0-9]{4}-[0-9]{2}-[0-9]{2}: .+' \
    || fail "captain-approval-posts: the comment does not match the reader contract"
  [ "$(grep -n 'pr comment' "$case_dir/gh.log" | head -n 1 | cut -d: -f1)" -lt "$(grep -n 'pr merge' "$case_dir/gh.log" | head -n 1 | cut -d: -f1)" ] \
    || fail "captain-approval-posts: the comment did not post before the merge"
  pass "fm-pr-merge --captain-approval-file posts the Approved line before the merge"
}

test_captain_approval_file_failed_post_refuses_the_merge() {
  local case_dir rc head=a409a409a409a409a409a409a409a409a409a40a
  case_dir=$(make_case captain-approval-post-fails)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf 'ship it\n' > "$case_dir/approval"
  : > "$case_dir/github-comment-fails"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/97 \
    --captain-approval-file "$case_dir/approval" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "captain-approval-post-fails: a failed post must refuse"
  assert_grep "approval comment could not be posted" "$case_dir/stderr" \
    "captain-approval-post-fails: the refusal did not name the failed post"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "captain-approval-post-fails: the merge ran"
  pass "fm-pr-merge refuses the merge when the captain's approval comment does not post"
}

test_captain_approval_file_bad_file_refuses_before_the_forge() {
  local case_dir rc label head=a409a409a409a409a409a409a409a409a409a40b
  for label in missing empty binary; do
    case_dir=$(make_case "captain-approval-$label")
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" "$head"
    case "$label" in
      empty) printf '  \n' > "$case_dir/approval" ;;
      binary) printf 'ship\0it\n' > "$case_dir/approval" ;;
    esac
    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/97 \
      --captain-approval-file "$case_dir/approval" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 2 "$rc" "captain-approval-$label: a bad file must refuse"
    [ ! -s "$case_dir/gh.log" ] || fail "captain-approval-$label: a forge call ran: $(cat "$case_dir/gh.log")"
  done
  pass "fm-pr-merge refuses a missing, empty, or binary --captain-approval-file before any forge call"
}

test_captain_approval_file_is_refused_while_away() {
  local case_dir rc head=a409a409a409a409a409a409a409a409a409a40c
  case_dir=$(make_case captain-approval-away)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  printf 'ship it\n' > "$case_dir/approval"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/97 \
    --captain-approval-file "$case_dir/approval" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "captain-approval-away: the flag must be refused while away"
  assert_grep '--captain-approval-file is attended-only' "$case_dir/stderr" \
    "captain-approval-away: refusal did not name attended-only"
  assert_no_grep 'pr comment' "$case_dir/gh.log" "captain-approval-away: a comment posted"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "captain-approval-away: the merge ran"
  pass "fm-pr-merge refuses --captain-approval-file while away"
}

# The customer-visible sites gate (audit a4-15): an arjmad/sites PR whose
# body's Visual review section is not `none` merges only with
# --captain-approval-file, attended or away; any other repository, and a sites
# body that says `Visual review: none`, merges as before.
VISUAL_BODY=$'## Summary\n\nA new hero.\n\n## Visual review\n\nShots at 360 and 1280, before and after.\n'

# Args: case_name head body; leaves a GitHub case whose live body is body.
visual_review_case() {
  local case_dir
  case_dir=$(make_case "$1")
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$2"
  set_pr_body "$case_dir/github-view.json" body "$3"
  printf '%s\n' "$case_dir"
}

test_sites_visual_review_refuses_without_captain_approval() {
  local case_dir rc body n=0 head=a415a415a415a415a415a415a415a415a415a415
  for body in \
    "$VISUAL_BODY" \
    $'## Summary\n\nA fix with no Visual review section.\n' \
    $'Visual review: none of the shots clip\n' \
    $'## Visual review\n\nNone of the shots clip at 360.\n' \
    $'## Visual review\n\nSee below. Visual review: nonexistent\n' \
    $'\xc3\xa9 Visual review: none\n' \
    $'\xc2\xb2 Visual review: none\n' \
    $'\xe2\x9c\x94\xef\xb8\x8f Visual review: none\n' \
    ''; do
    n=$((n + 1))
    case_dir=$(visual_review_case "sites-visual-$n" "$head" "$body")
    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/arjmad/sites/pull/160 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "sites-visual-$n: a customer-visible sites PR must refuse without the approval: $(cat "$case_dir/stderr")"
    assert_grep "Visual review section is not \`none\`" "$case_dir/stderr" \
      "sites-visual-$n: the refusal did not name the Visual review section"
    assert_grep '--captain-approval-file <file>' "$case_dir/stderr" \
      "sites-visual-$n: the refusal did not name the flag that merges it"
    # Nothing is held here, so the refusal never points at `answer`, which
    # needs a hold.
    assert_no_grep 'fm-captain-hold.sh answer' "$case_dir/stderr" \
      "sites-visual-$n: the refusal named answer though nothing was held"
    assert_no_grep 'pr merge' "$case_dir/gh.log" "sites-visual-$n: the merge ran"
    assert_no_grep 'pr comment' "$case_dir/gh.log" "sites-visual-$n: a comment posted"
  done
  # The owner and repository match case-insensitively, as GitHub's do.
  case_dir=$(visual_review_case sites-visual-case "$head" "$VISUAL_BODY")
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/ArjMad/Sites/pull/160 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "sites-visual-case: a mixed-case sites URL must still refuse: $(cat "$case_dir/stderr")"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "sites-visual-case: the merge ran"
  pass "fm-pr-merge refuses a sites PR whose Visual review is not none, or has none at all, without --captain-approval-file"
}

# The refusal brings the captain the call once per head, in the fixed form
# Launchpad's Merges page lists (audit 5 a4-29).
test_sites_visual_review_refusal_holds_for_the_captain() {
  local case_dir rc show head=a429a429a429a429a429a429a429a429a429a429
  case_dir=$(visual_review_case sites-visual-hold "$head" \
    $'## Summary\n\nA quote-form fix.\n\n## Visual review\n\nBoard: https://lavish.example/b/851749a06f47fd35.\n\n## Merge Danger\n\n**Door:** two-way\n')
  file_task_x1 "$case_dir"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/arjmad/sites/pull/160 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "sites-visual-hold: a customer-visible sites PR must refuse without the approval"
  assert_grep "held for the captain's yes to its Visual review" "$case_dir/stderr" \
    "sites-visual-hold: the refusal did not say the task is held"
  assert_grep 'fm-captain-hold.sh answer task-x1 --decision-file <file> --release' "$case_dir/stderr" \
    "sites-visual-hold: the placed hold did not say how to record his answer"
  captain_hold "$case_dir" open task-x1 >/dev/null 2>&1 \
    || fail "sites-visual-hold: the task is not held for the captain"
  show=$(FM_HOME="$case_dir/home" "$ROOT/bin/fm-tasks-axi.sh" show task-x1 --full)
  assert_contains "$show" \
    '[arjun-only] Customer-visible PR https://github.com/arjmad/sites/pull/160 needs your yes to its Visual review: https://lavish.example/b/851749a06f47fd35' \
    "sites-visual-hold: the hold reason is not the fixed form with the board link"
  assert_grep "visual_hold=https://github.com/arjmad/sites/pull/160 $head" "$case_dir/state/task-x1.meta" \
    "sites-visual-hold: the merge call was not recorded in the task metadata"
  # While held, even his file waits for the release.
  printf 'Merge the quote-form fix.\n' > "$case_dir/decision"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/arjmad/sites/pull/160 \
    --captain-approval-file "$case_dir/decision" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "sites-visual-hold: a still-held task must not merge"
  assert_grep 'still held for the captain' "$case_dir/stderr" "sites-visual-hold: the still-held refusal was not reported"
  # Once he answers and the hold is released, a run without his file holds nothing again.
  captain_hold "$case_dir" answer task-x1 --decision-file "$case_dir/decision" --release >/dev/null \
    || fail "sites-visual-hold: the captain's answer could not be recorded"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/arjmad/sites/pull/160 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "sites-visual-hold: a re-run without the approval must still refuse"
  if captain_hold "$case_dir" open task-x1 >/dev/null 2>&1; then
    fail "sites-visual-hold: a second refusal at the same head held the task again"
  fi
  assert_no_grep 'pr merge' "$case_dir/gh.log" "sites-visual-hold: the merge ran"
  # His recorded words then merge it.
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/arjmad/sites/pull/160 \
    --captain-approval-file "$case_dir/decision" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "sites-visual-hold: the released, approved merge should succeed: $(cat "$case_dir/stderr")"
  assert_grep 'pr merge' "$case_dir/gh.log" "sites-visual-hold: the approved merge did not run"
  pass "fm-pr-merge holds a refused customer-visible sites PR for the captain once per head, in the Merges form, and merges on his released answer"
}

# The hold's board link is read from the field the none check reads, so any
# field that check takes for a Visual review also gives its link, and prose
# that only mentions a visual review gives none.
test_sites_visual_review_link_reads_the_none_field() {
  local body want got
  eval "$(sed -n '/^pr_body_visual_review_link() {/,/^}/p' "$ROOT/bin/fm-pr-merge.sh")"
  while IFS='|' read -r body want; do
    body=$(printf '%b' "$body")
    got=$(printf '%s\n' "$body" | pr_body_visual_review_link)
    [ "$got" = "$want" ] || fail "visual-link: got '$got', want '$want' for: $body"
  done <<'CASES'
**Visual review:** https://a.example/b.|https://a.example/b
\xe2\x9c\x85 Visual review: https://e.example/f|https://e.example/f
> Visual Review: see below\nhttps://g.example/h\n## Next\nhttps://no.example|https://g.example/h
## Visual review\n\nBoard (https://c.example/d).\n## Merge Danger\nhttps://no.example|https://c.example/d
## Visual review\n## Merge Danger\nhttps://no.example|
The visual review: https://no.example|
**Visual review:** hero and footer shots attached\n**Blast Radius:** see https://no.example/runs/123|
Visual review: see below\n\nhttps://no.example|
CASES
  pass "the Visual review link comes only from the field the none check reads"
}

test_sites_visual_review_merges_with_captain_approval() {
  local case_dir rc head=a415a415a415a415a415a415a415a415a415a416
  case_dir=$(visual_review_case sites-visual-approved "$head" "$VISUAL_BODY")
  printf 'ship the new hero\n' > "$case_dir/approval"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/arjmad/sites/pull/161 \
    --captain-approval-file "$case_dir/approval" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "sites-visual-approved: the approved merge should succeed: $(cat "$case_dir/stderr")"
  assert_grep 'merging on the captain'"'"'s approval' "$case_dir/stderr" \
    "sites-visual-approved: the merge did not say it is customer-visible"
  head -n 1 "$case_dir/github-posted-comment" | grep -Eq '^Approved: Arjun [0-9]{4}-[0-9]{2}-[0-9]{2}: ship the new hero$' \
    || fail "sites-visual-approved: unexpected comment: $(cat "$case_dir/github-posted-comment")"
  assert_logged_gh_merge "$case_dir" 161 arjmad/sites --squash
  pass "fm-pr-merge merges a customer-visible sites PR on --captain-approval-file"
}

test_sites_visual_review_none_merges_as_before() {
  local case_dir rc body n=0 head=a415a415a415a415a415a415a415a415a415a417
  for body in \
    $'## Summary\n\nTooling.\n\nVisual review: none\n' \
    $'**Visual review:** none. Tooling and docs only; nothing a customer sees changes.\n' \
    $'- Visual review: `none` (scripts only)\n' \
    $'## Visual review\n\n\nNone - tooling only.\n' \
    $'Visual review: none\xe2\x80\x94scripts only\n' \
    $'\xe2\x9c\x85 Visual review: none\n' \
    $'## Summary\r\n\r\nTooling.\r\n\r\nVisual review: none\r\n'; do
    n=$((n + 1))
    case_dir=$(visual_review_case "sites-none-$n" "$head" "$body")
    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/arjmad/sites/pull/162 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 0 "$rc" "sites-none-$n: a sites PR whose Visual review is none should merge: $(cat "$case_dir/stderr")"
    assert_logged_gh_merge "$case_dir" 162 arjmad/sites --squash
    assert_no_grep 'pr comment' "$case_dir/gh.log" "sites-none-$n: a comment posted"
  done
  # Another repository's PR is not read for a Visual review at all.
  case_dir=$(visual_review_case other-repo-visual "$head" "$VISUAL_BODY")
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/163 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "other-repo-visual: another repository's PR should merge as before: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 163 example/repo --squash
  pass "fm-pr-merge merges a sites PR whose Visual review says none, and any other repository's PR, as before"
}

# A sites PR that is both a one-way door and customer-visible takes one
# captain answer: the one-way hold names the approval flag too.
test_sites_visual_review_one_way_takes_one_answer() {
  local case_dir rc show head=a415a415a415a415a415a415a415a415a415a419
  case_dir=$(visual_review_case sites-visual-one-way "$head" "$(one_way_body)"$'\r\n## Visual review\r\n\r\nShots at 360 and 1280.\r\n')
  file_task_x1 "$case_dir"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/arjmad/sites/pull/165 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "sites-visual-one-way: the first run must hold for the captain"
  show=$(FM_HOME="$case_dir/home" "$ROOT/bin/fm-tasks-axi.sh" show task-x1 --full)
  assert_contains "$show" 'so his yes covers its Visual review preview and the merge passes --captain-approval-file too' \
    "sites-visual-one-way: the hold reason does not name the approval flag"
  printf 'Merge PR 165 and ship the shots.\n' > "$case_dir/decision"
  captain_hold "$case_dir" answer task-x1 --decision-file "$case_dir/decision" --release >/dev/null \
    || fail "sites-visual-one-way: the captain's answer could not be recorded"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/arjmad/sites/pull/165 --one-way-approved \
    --captain-approval-file "$case_dir/decision" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "sites-visual-one-way: his one answer must merge it: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 165 arjmad/sites --squash
  pass "fm-pr-merge brings the captain one call for a one-way, customer-visible sites PR"
}

test_sites_visual_review_waits_while_away() {
  local case_dir rc head=a415a415a415a415a415a415a415a415a415a418
  # Without the flag the gate refuses; the flag itself is refused while away
  # (test_captain_approval_file_is_refused_while_away).
  case_dir=$(visual_review_case sites-visual-away "$head" "$VISUAL_BODY")
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 https://github.com/arjmad/sites/pull/164 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "sites-visual-away: a customer-visible sites PR must not merge while away: $(cat "$case_dir/stderr")"
  assert_grep "Visual review section is not \`none\`" "$case_dir/stderr" \
    "sites-visual-away: the refusal did not name the Visual review section"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "sites-visual-away: the merge ran"
  pass "fm-pr-merge never merges a customer-visible sites PR while away"
}

# The effort-class gate (bin/fm-pr-class-lib.sh). class_brief writes task-x1's
# brief from the real scaffold's direct-PR Definition of done, so the marker the
# gate reads is the one bin/fm-dod-lib.sh renders, never a copy of it.
class_brief() {  # <case_dir>
  mkdir -p "$1/home/data/task-x1"
  bash -c '. "$1/bin/fm-dod-lib.sh"; fm_dod_block direct-PR task-x1' _ "$ROOT" \
    > "$1/home/data/task-x1/brief.md" || fail "could not render the scaffold's Definition of done"
}

test_pr_class_refuses_a_scaffold_brief_without_a_class_line() {
  local case_dir rc body n=0 head=c1a55c1a55c1a55c1a55c1a55c1a55c1a55c1a55
  for body in \
    $'## Summary\n\nA fix.\n' \
    $'## Summary\n\nThis PR sets the Class: sales line for later.\n' \
    $'Class: marketing\n' \
    $'Class: sales cost\n' \
    $'Class:\n' \
    $'Class: sales\nClass: fleet\n'; do
    n=$((n + 1))
    case_dir=$(visual_review_case "class-missing-$n" "$head" "$body")
    class_brief "$case_dir"
    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/170 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "class-missing-$n: a scaffold-briefed PR with no valid Class line must refuse: $(cat "$case_dir/stderr")"
    # shellcheck disable=SC2016 # the backticks are literal Markdown
    assert_grep 'add one line `Class: <word>` to the PR body' "$case_dir/stderr" \
      "class-missing-$n: the refusal did not say how to fix it: $(cat "$case_dir/stderr")"
    assert_no_grep 'pr merge' "$case_dir/gh.log" "class-missing-$n: the merge ran"
  done
  assert_grep "its Class line reads 'sales/fleet'" "$case_dir/stderr" \
    "class-missing-$n: two Class lines that disagree were not named"
  pass "fm-pr-merge refuses a scaffold-briefed PR whose body has no Class line, an unknown word, or two that disagree"
}

test_pr_class_merges_a_scaffold_brief_with_a_class_line() {
  local case_dir rc body word n=0 head=c1a55c1a55c1a55c1a55c1a55c1a55c1a55c1a56
  for body in \
    $'## Summary\n\nA fix.\n\nClass: sales\n' \
    $'**Class:** fleet\n' \
    $'- Class: `Cost`\n' \
    $'## Summary\r\n\r\nClass: run\r\n' \
    $'Class: time\n\n```text\nClass: marketing\nClass: <word>\n```\n'; do
    n=$((n + 1))
    case $n in 1) word=sales ;; 2) word=fleet ;; 3) word=cost ;; 4) word=run ;; 5) word='time' ;; esac
    case_dir=$(visual_review_case "class-ok-$n" "$head" "$body")
    class_brief "$case_dir"
    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/171 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 0 "$rc" "class-ok-$n: a scaffold-briefed PR with a Class line should merge: $(cat "$case_dir/stderr")"
    assert_grep "carries Class: $word" "$case_dir/stderr" "class-ok-$n: the class read was not reported"
    assert_logged_gh_merge "$case_dir" 171 example/repo --squash
  done
  pass "fm-pr-merge merges a scaffold-briefed PR that carries one known Class word"
}

# Firstmate's steer (2026-11-27): ships whose brief predates the Class
# instruction, and tasks with no scaffold brief at all such as a capture, must
# merge exactly as before.
test_pr_class_older_brief_and_no_brief_merge_as_before() {
  local case_dir rc head=c1a55c1a55c1a55c1a55c1a55c1a55c1a55c1a57
  case_dir=$(visual_review_case class-older-brief "$head" $'## Summary\n\nA fix.\n')
  mkdir -p "$case_dir/home/data/task-x1"
  # shellcheck disable=SC2016 # the backticks are literal Markdown
  printf '%s\n' '# Definition of done' 'Delivery contract: mode=direct-PR' \
    'Write the PR body with the `matt-pr` skill, around any lines the repository requires.' \
    > "$case_dir/home/data/task-x1/brief.md"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/172 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "class-older-brief: a ship briefed before the Class line should merge: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 172 example/repo --squash
  assert_no_grep 'Class' "$case_dir/stderr" "class-older-brief: the Class gate spoke for an older brief"

  case_dir=$(visual_review_case class-no-brief "$head" $'## Summary\n\nA capture.\n')
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/173 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "class-no-brief: a task with no brief should merge: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 173 example/repo --squash
  pass "fm-pr-merge merges a ship whose brief predates the Class line, and a task with no brief, as before"
}

test_pr_class_applies_on_gitlab_and_forgejo() {
  local case_dir rc
  case_dir=$(make_gitlab_case class-gitlab-missing)
  set_pr_body "$case_dir/mr.json" description $'## Summary\n\nA fix.\n'
  class_brief "$case_dir"
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "class-gitlab-missing: a scaffold-briefed merge request with no Class line must refuse: $(cat "$case_dir/stderr")"
  assert_no_grep 'mr merge' "$case_dir/glab.log" "class-gitlab-missing: the merge ran"

  case_dir=$(make_gitlab_case class-gitlab-ok)
  set_pr_body "$case_dir/mr.json" description $'Class: time\n'
  class_brief "$case_dir"
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "class-gitlab-ok: a merge request with a Class line should merge: $(cat "$case_dir/stderr")"
  assert_grep 'mr merge 7' "$case_dir/glab.log" "class-gitlab-ok: the merge did not run"

  case_dir=$(make_forgejo_case class-forgejo-missing)
  set_pr_body "$case_dir/pr.json" body $'## Summary\n\nA fix.\n'
  class_brief "$case_dir"
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "class-forgejo-missing: a scaffold-briefed Forgejo PR with no Class line must refuse: $(cat "$case_dir/stderr")"
  # shellcheck disable=SC2016 # the backticks are literal Markdown
  assert_grep 'add one line `Class: <word>`' "$case_dir/stderr" "class-forgejo-missing: the refusal was not the Class gate's"
  pass "fm-pr-merge applies the Class gate on GitLab and Forgejo too"
}

# The away Class line (docs/fork-decisions/2026-11-28-away-class-line.md):
# while away, --add-class appends one Class line to a body with none and the
# merge runs on; every other PR write stays refused.
run_class_case() {  # <case_dir> <pr-number> [args...]; sets RC
  local case_dir=$1 number=$2
  shift 2
  set +e
  FM_PR_GITHUB_CLASS_SETTLE=0 run_pr_merge "$case_dir" task-x1 "https://github.com/example/repo/pull/$number" "$@" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  RC=$?
  set -e
}

test_pr_class_away_add_class_adds_the_line_then_merges() {
  local case_dir body expected n=0 head=c1a55c1a55c1a55c1a55c1a55c1a55c1a55c1a58
  for body in $'## Summary\n\nA fix.\n' $'## Summary\r\n\r\nA fix.' ''; do
    n=$((n + 1))
    case $n in
      1) expected=$'## Summary\n\nA fix.\n\nClass: fleet\n' ;;
      2) expected=$'## Summary\r\n\r\nA fix.\n\nClass: fleet\n' ;;
      3) expected=$'Class: fleet\n' ;;
    esac
    case_dir=$(visual_review_case "class-away-add-$n" "$head" "$body")
    class_brief "$case_dir"
    write_away_record "$case_dir" --words 'merge task-x1 when green'
    run_class_case "$case_dir" 174 --add-class fleet
    expect_code 0 "$RC" "class-away-add-$n: the away merge should add the line and merge: $(cat "$case_dir/stderr")"
    [ "$(cat "$case_dir/github-edited-body"; printf x)" = "${expected}x" ] \
      || fail "class-away-add-$n: the edit was not the old body plus one Class line: $(cat "$case_dir/github-edited-body")"
    [ "$(grep -c '^pr edit' "$case_dir/gh.log")" -eq 1 ] || fail "class-away-add-$n: the body was not edited exactly once"
    assert_grep 'verified: added Class: fleet' "$case_dir/stderr" "class-away-add-$n: the write was not reported"
    assert_grep 'carries Class: fleet' "$case_dir/stderr" "class-away-add-$n: the gate did not read the added line"
    assert_logged_gh_merge "$case_dir" 174 example/repo --squash
  done

  # A re-run on a body that already carries the same word writes nothing.
  case_dir=$(visual_review_case class-away-add-rerun "$head" $'## Summary\n\nA fix.\n\nClass: fleet\n')
  class_brief "$case_dir"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  run_class_case "$case_dir" 175 --add-class fleet
  expect_code 0 "$RC" "class-away-add-rerun: a body with the same word should merge: $(cat "$case_dir/stderr")"
  assert_no_grep 'pr edit' "$case_dir/gh.log" "class-away-add-rerun: a body already carrying the line was edited"
  assert_logged_gh_merge "$case_dir" 175 example/repo --squash

  # Without the flag the away refusal names it.
  case_dir=$(visual_review_case class-away-hint "$head" $'## Summary\n\nA fix.\n')
  class_brief "$case_dir"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  run_class_case "$case_dir" 176
  expect_code 1 "$RC" "class-away-hint: an away merge with no Class line must refuse: $(cat "$case_dir/stderr")"
  assert_grep 'while away, re-run the merge with --add-class <word>' "$case_dir/stderr" \
    "class-away-hint: the away refusal did not name --add-class"
  assert_no_grep 'pr edit' "$case_dir/gh.log" "class-away-hint: the body was edited without the flag"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "class-away-hint: the merge ran"
  pass "fm-pr-merge --add-class adds one missing Class line while away, then merges on green"
}

test_pr_class_away_add_class_refuses_every_other_write() {
  local case_dir n=0 head=c1a55c1a55c1a55c1a55c1a55c1a55c1a55c1a59 body want
  # A body with another word or a bad one is never changed.
  for body in $'Class: sales\n' $'Class: marketing\n' $'Class: sales\nClass: run\n'; do
    n=$((n + 1))
    case_dir=$(visual_review_case "class-away-change-$n" "$head" "$body")
    class_brief "$case_dir"
    write_away_record "$case_dir" --words 'merge task-x1 when green'
    run_class_case "$case_dir" 177 --add-class fleet
    expect_code 1 "$RC" "class-away-change-$n: --add-class must not change a Class line: $(cat "$case_dir/stderr")"
    assert_grep 'only adds a missing line, never changes one' "$case_dir/stderr" \
      "class-away-change-$n: the refusal did not say why: $(cat "$case_dir/stderr")"
    assert_no_grep 'pr edit' "$case_dir/gh.log" "class-away-change-$n: the body was edited"
    assert_no_grep 'pr merge' "$case_dir/gh.log" "class-away-change-$n: the merge ran"
  done

  # A brief that asks for no line gets no write.
  case_dir=$(visual_review_case class-away-no-brief "$head" $'## Summary\n\nA capture.\n')
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  run_class_case "$case_dir" 178 --add-class fleet
  expect_code 1 "$RC" "class-away-no-brief: --add-class on a task with no Class brief must refuse"
  assert_grep 'asks for no Class line' "$case_dir/stderr" "class-away-no-brief: the refusal did not say why"
  assert_no_grep 'pr edit' "$case_dir/gh.log" "class-away-no-brief: the body was edited"

  # An unknown word is refused before any forge call.
  case_dir=$(visual_review_case class-away-bad-word "$head" $'## Summary\n\nA fix.\n')
  class_brief "$case_dir"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  run_class_case "$case_dir" 179 --add-class marketing
  expect_code 2 "$RC" "class-away-bad-word: an unknown word must be refused"
  assert_grep "--add-class 'marketing' is not one of" "$case_dir/stderr" "class-away-bad-word: the refusal did not name the word"
  [ ! -s "$case_dir/gh.log" ] || fail "class-away-bad-word: a forge call ran: $(cat "$case_dir/gh.log")"

  # A body that changed after the live verify is not written over.
  case_dir=$(visual_review_case class-away-raced "$head" $'## Summary\n\nA fix.\n')
  class_brief "$case_dir"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  printf '## Summary\n\nA fix, edited since.\n' > "$case_dir/github-body-before-edit"
  run_class_case "$case_dir" 180 --add-class fleet
  expect_code 1 "$RC" "class-away-raced: a changed body must refuse: $(cat "$case_dir/stderr")"
  assert_grep 'its body changed after it was read' "$case_dir/stderr" "class-away-raced: the refusal did not say why"
  assert_no_grep 'pr edit' "$case_dir/gh.log" "class-away-raced: the changed body was edited"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "class-away-raced: the merge ran"

  # A forge that stores anything but the old body plus the line refuses the merge.
  for want in edit-fails edit-stores; do
    case_dir=$(visual_review_case "class-away-$want" "$head" $'## Summary\n\nA fix.\n')
    class_brief "$case_dir"
    write_away_record "$case_dir" --words 'merge task-x1 when green'
    printf '## Summary\n\nSomething else.\n\nClass: fleet\n' > "$case_dir/github-$want"
    run_class_case "$case_dir" 181 --add-class fleet
    expect_code 1 "$RC" "class-away-$want: an edit that did not land as asked must refuse: $(cat "$case_dir/stderr")"
    assert_no_grep 'pr merge' "$case_dir/gh.log" "class-away-$want: the merge ran"
  done

  # A body ending inside an open code fence would hide the line, so nothing is written.
  case_dir=$(visual_review_case class-away-open-fence "$head" $'## Summary\n\n```text\nClass: <word>\n')
  class_brief "$case_dir"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  run_class_case "$case_dir" 184 --add-class fleet
  expect_code 1 "$RC" "class-away-open-fence: an open fence must refuse: $(cat "$case_dir/stderr")"
  assert_grep 'would not read as Class: fleet' "$case_dir/stderr" "class-away-open-fence: the refusal did not say why"
  assert_no_grep 'pr edit' "$case_dir/gh.log" "class-away-open-fence: the body was edited"

  # A check the edit started that fails at the same head stops the merge.
  case_dir=$(visual_review_case class-away-check-after-edit "$head" $'## Summary\n\nA fix.\n')
  class_brief "$case_dir"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  printf 'FAILURE' > "$case_dir/github-check-after-edit"
  run_class_case "$case_dir" 185 --add-class fleet
  expect_code 1 "$RC" "class-away-check-after-edit: a check that failed after the edit must refuse: $(cat "$case_dir/stderr")"
  assert_grep 'verified: added Class: fleet' "$case_dir/stderr" "class-away-check-after-edit: the line was not added"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "class-away-check-after-edit: the merge ran past the failed check"

  # One write per run: a line removed again after the edit is never re-added.
  case_dir=$(visual_review_case class-away-reverted "$head" $'## Summary\n\nA fix.\n')
  class_brief "$case_dir"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  printf '## Summary\n\nA fix.\n' > "$case_dir/github-body-reverts"
  run_class_case "$case_dir" 186 --add-class fleet
  expect_code 1 "$RC" "class-away-reverted: a line removed after the edit must refuse: $(cat "$case_dir/stderr")"
  [ "$(grep -c '^pr edit' "$case_dir/gh.log")" -eq 1 ] || fail "class-away-reverted: the body was written more than once"
  assert_grep 'writes no more and this PR waits' "$case_dir/stderr" "class-away-reverted: the refusal did not hold for the return"
  assert_no_grep 're-run the merge with --add-class' "$case_dir/stderr" "class-away-reverted: the refusal invited another write"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "class-away-reverted: the merge ran"

  # GitLab takes no away write.
  case_dir=$(make_gitlab_case class-away-gitlab)
  set_pr_body "$case_dir/mr.json" description $'## Summary\n\nA fix.\n'
  class_brief "$case_dir"
  write_away_record "$case_dir" --words 'merge task-x1 when green'
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --add-class fleet > "$case_dir/stdout" 2> "$case_dir/stderr"
  RC=$?
  set -e
  expect_code 2 "$RC" "class-away-gitlab: --add-class must be refused on GitLab"
  assert_grep '--add-class applies only to GitHub' "$case_dir/stderr" "class-away-gitlab: the refusal did not say why"
  pass "fm-pr-merge --add-class refuses every PR write but adding one missing Class line"
}

test_pr_class_add_class_is_refused_attended() {
  local case_dir head=c1a55c1a55c1a55c1a55c1a55c1a55c1a55c1a5a
  case_dir=$(visual_review_case class-attended-add "$head" $'## Summary\n\nA fix.\n')
  class_brief "$case_dir"
  run_class_case "$case_dir" 182 --add-class fleet
  expect_code 2 "$RC" "class-attended-add: --add-class must be refused attended: $(cat "$case_dir/stderr")"
  assert_grep '--add-class is away-only' "$case_dir/stderr" "class-attended-add: the refusal did not say away-only"
  assert_no_grep 'pr edit' "$case_dir/gh.log" "class-attended-add: the body was edited"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "class-attended-add: the merge ran"

  # The attended refusal without the flag is unchanged and writes nothing.
  case_dir=$(visual_review_case class-attended-plain "$head" $'## Summary\n\nA fix.\n')
  class_brief "$case_dir"
  run_class_case "$case_dir" 183
  expect_code 1 "$RC" "class-attended-plain: an attended merge with no Class line must refuse"
  # shellcheck disable=SC2016 # the backticks are literal Markdown
  assert_grep 'add one line `Class: <word>` to the PR body' "$case_dir/stderr" \
    "class-attended-plain: the attended refusal changed: $(cat "$case_dir/stderr")"
  assert_no_grep 'while away' "$case_dir/stderr" "class-attended-plain: the attended refusal named the away flag"
  assert_no_grep 'pr edit' "$case_dir/gh.log" "class-attended-plain: the body was edited"
  pass "fm-pr-merge refuses --add-class attended and keeps the attended Class refusal unchanged"
}

test_two_way_and_missing_door_merge_as_today
test_one_way_door_holds_for_the_captain_until_his_word
test_unreadable_door_is_a_one_way_door_on_every_forge
test_one_way_approved_needs_a_recorded_hold
test_one_way_approval_binds_to_the_head_the_captain_saw
test_unplaceable_hold_leaves_no_approval_record
test_one_way_approved_is_attended_only
test_squash_summary_uses_title_and_what_changed
test_squash_summary_reads_crlf_bodies
test_squash_summary_falls_back_to_repository_default
test_squash_summary_caller_commit_text_wins
test_squash_summary_leaves_gitlab_and_forgejo_untouched
test_squash_summary_ignores_headings_inside_code_fences
test_captain_approval_file_posts_the_approval_before_the_merge
test_captain_approval_file_failed_post_refuses_the_merge
test_captain_approval_file_bad_file_refuses_before_the_forge
test_captain_approval_file_is_refused_while_away
test_sites_visual_review_refuses_without_captain_approval
test_sites_visual_review_refusal_holds_for_the_captain
test_sites_visual_review_link_reads_the_none_field
test_sites_visual_review_merges_with_captain_approval
test_sites_visual_review_none_merges_as_before
test_sites_visual_review_waits_while_away
test_sites_visual_review_one_way_takes_one_answer
test_pr_class_refuses_a_scaffold_brief_without_a_class_line
test_pr_class_merges_a_scaffold_brief_with_a_class_line
test_pr_class_older_brief_and_no_brief_merge_as_before
test_pr_class_applies_on_gitlab_and_forgejo
test_pr_class_away_add_class_adds_the_line_then_merges
test_pr_class_away_add_class_refuses_every_other_write
test_pr_class_add_class_is_refused_attended

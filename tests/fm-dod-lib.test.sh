#!/usr/bin/env bash
# Behavior tests for bin/fm-dod-lib.sh's named-head reachability gate on ship
# done: acceptance (issue 4768). The gate must test the commit the worker names,
# not merely that some remote-tracking branch exists or moved.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$ROOT/bin/fm-dod-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-dod-lib)
fm_git_identity fmtest fmtest@example.invalid

accept_done() {  # <kind> <mode> <worktree> <project> <line> [<state> <id> <meta>]
  fm_dod_accept_ship_done "$@"
}

write_merge_marker() {  # <state> <id> <provider> <host> <path> <number>
  printf '%s\n' fm-pr-poll-merge-notified-v1 "$3" "$4" "$5" "$6" > "$1/$2.pr-poll-merge-notified"
  chmod 600 "$1/$2.pr-poll-merge-notified"
}

test_short_loop_floor_has_five_steps() {
  local out
  out=$(fm_dod_short_loop_block)
  [ "$(printf '%s\n' "$out" | grep -c '^[1-5]\. ')" -eq 5 ] || fail "short-loop floor must list five numbered steps"
  assert_contains "$out" "reproduce it before you change code" "short-loop floor lacks the reproduce step"
  assert_contains "$out" "did not prove" "short-loop floor lacks the honest-gaps step"
  pass "short-loop floor lists its five steps"
}

# Promotion demotes a scout-time method to context, so every promoted ship gets
# the floor once in its new contract, placed before the terminal done steps.
test_promotion_carries_the_short_loop_floor() {
  local home id meta out method instr floor_at done_at
  home="$TMP_ROOT/promote-floor-home"
  for method in none poteto-mode; do
    id="promote-floor-$method"
    meta="$home/state/$id.meta"
    mkdir -p "$home/state" "$home/data/$id"
    printf 'window=fm-%s\nkind=scout\nworktree=/tmp/wt\n' "$id" > "$meta"
    {
      printf '# Task\n## Captain%ss intent\nFix the bug.\n\n## Firstmate spec\nReproduce it first.\n' "'"
      [ "$method" = none ] || printf '\n### Method: poteto-mode\nFollow the entry.\n'
      printf '\n# Setup\nThis is a SCOUT task: the deliverable is a written report, not a PR.\n'
    } > "$home/data/$id/brief.md"
    out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-promote.sh" "$id" --mode direct-PR --yolo off 2>&1) \
      || fail "promoting a $method scout failed: $out"
    instr="$home/data/$id/ship-instructions.md"
    [ "$(grep -c '^Short-loop floor' "$instr")" -eq 1 ] || fail "$method: promoted ship must carry the floor exactly once"
    floor_at=$(grep -n '^Short-loop floor' "$instr" | cut -d: -f1)
    done_at=$(grep -n 'checks green` to the status file and stop' "$instr" | head -1 | cut -d: -f1)
    [ -n "$done_at" ] && [ "$floor_at" -lt "$done_at" ] || fail "$method: the floor must come before the done step"
  done
  pass "promotion carries the short-loop floor before the done step"
}

# Every delivery mode's contract carries the home-patch rule once, right after
# its "complete only when committed" line, naming the task's own patch file;
# a ship promoted with --home-patch gets it too (audit a1-61), and one promoted
# without it does not (audit a1-75).
test_every_mode_carries_the_home_patch_rule() {
  local mode out rule_at done_at home id
  for mode in direct-PR:none no-mistakes:none local-only:none direct-PR:gerrit no-mistakes:gerrit; do
    out=$(fm_dod_block "${mode%%:*}" hp-task "" "${mode#*:}" | fm_dod_with_home_patch_rule /home/x/data hp-task)
    [ "$(printf '%s\n' "$out" | grep -c 'fm-home-patch.sh add hp-task <home-relative path> <edited copy>')" -eq 1 ] \
      || fail "$mode: the DoD must name the home-patch command once"
    # shellcheck disable=SC2016 # The backticks are literal brief text.
    assert_contains "$out" '`/home/x/data/hp-task/home-patch.md`' "$mode: the rule did not name the task's patch file"
    rule_at=$(printf '%s\n' "$out" | grep -n 'fm-home-patch.sh add' | cut -d: -f1)
    done_at=$(printf '%s\n' "$out" | grep -n '^The task is complete only when committed on your branch' | head -1 | cut -d: -f1)
    [ "$rule_at" = "$((done_at + 1))" ] || fail "$mode: the rule must follow the complete-when-committed line"
    case "$mode" in
      local-only:*) assert_contains "$out" 'applies it by hand once your work is on local main' "$mode: no hand-apply wording" ;;
      *) assert_contains "$out" 'applies it once your work lands' "$mode: no landing wording" ;;
    esac
  done
  home="$TMP_ROOT/promote-home-patch"
  local want flag
  for id in promote-hp promote-no-hp; do
    want=0 flag=
    [ "$id" != promote-hp ] || { want=1; flag=--home-patch; }
    mkdir -p "$home/state" "$home/data/$id"
    printf 'window=fm-%s\nkind=scout\nworktree=/tmp/wt\n' "$id" > "$home/state/$id.meta"
    printf '# Task\n## Captain%ss intent\nFix the bug.\n\n## Firstmate spec\nReproduce it first.\n\n# Setup\nThis is a SCOUT task: the deliverable is a written report, not a PR.\n' "'" \
      > "$home/data/$id/brief.md"
    out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-promote.sh" "$id" --mode direct-PR --yolo off $flag 2>&1) \
      || fail "promoting a scout failed: $out"
    [ "$(grep -c "fm-home-patch.sh add $id " "$home/data/$id/ship-instructions.md")" -eq "$want" ] \
      || fail "a ship promoted ${flag:-without --home-patch} must carry the home-patch rule $want times"
  done
  pass "every delivery mode, and a ship promoted with --home-patch, carries the home-patch rule once"
}

test_floor_placement_refuses_a_dod_without_ship_branch() {
  printf '# Definition of done\nno branch line\n' | fm_dod_with_short_loop_floor >/dev/null 2>&1 \
    && fail "placing the floor must refuse a DoD with no Ship branch line"
  pass "floor placement refuses a DoD with no Ship branch line"
}

test_scout_done_is_not_gated() {
  local repo wt
  repo="$TMP_ROOT/scout-repo"
  wt="$TMP_ROOT/scout-wt"
  fm_git_worktree "$repo" "$wt" fm/scout
  git -C "$wt" commit -q --allow-empty -m 'only in the disposable copy'
  accept_done scout no-mistakes "$wt" "$repo" 'done: report written' \
    || fail "scout done: must not require named-head reachability outside the copy"
  pass "scout done: is not gated"
}

test_unpushed_ship_done_is_refused() {
  local repo wt sha reason rc
  repo="$TMP_ROOT/unpushed-repo"
  wt="$TMP_ROOT/unpushed-wt"
  fm_git_worktree "$repo" "$wt" fm/unpushed
  git -C "$wt" commit -q --allow-empty -m 'fix only in the worktree'
  sha=$(git -C "$wt" rev-parse HEAD)
  reason=$(accept_done ship no-mistakes "$wt" "$repo" "done: PR https://example.test/o/r/pull/1 checks green")
  rc=$?
  [ "$rc" -eq 1 ] || fail "unpushed ship done: was accepted (exit $rc)"
  case "$reason" in
    *"named head $sha is unreachable outside the worker copy") ;;
    *) fail "unpushed refusal did not name the commit: $reason" ;;
  esac
  pass "unpushed ship done: is refused"
}

test_remote_containing_named_head_is_accepted() {
  local repo wt sha
  repo="$TMP_ROOT/pushed-repo"
  wt="$TMP_ROOT/pushed-wt"
  fm_git_worktree "$repo" "$wt" fm/pushed
  git -C "$wt" commit -q --allow-empty -m 'fix on the branch'
  sha=$(git -C "$wt" rev-parse HEAD)
  git -C "$wt" update-ref refs/remotes/origin/fm/pushed "$sha"
  accept_done ship no-mistakes "$wt" "$repo" "done: PR https://example.test/o/r/pull/2 checks green" \
    || fail "named head on a remote-tracking ref was refused"
  pass "named head on a remote-tracking ref is accepted"
}

test_gate_mirror_only_named_head_is_refused() {
  local repo wt sha reason rc
  repo="$TMP_ROOT/mirror-repo"
  wt="$TMP_ROOT/mirror-wt"
  fm_git_worktree "$repo" "$wt" fm/mirror
  git -C "$wt" commit -q --allow-empty -m 'fix pushed only to the local gate'
  sha=$(git -C "$wt" rev-parse HEAD)
  # The local no-mistakes gate mirror lives on this machine, so a head that
  # only reached it has not left the machine.
  git -C "$wt" update-ref refs/remotes/no-mistakes/fm/mirror "$sha"
  reason=$(accept_done ship no-mistakes "$wt" "$repo" "done: PR https://example.test/o/r/pull/4 checks green")
  rc=$?
  [ "$rc" -eq 1 ] || fail "named head only on the no-mistakes gate mirror was accepted (exit $rc)"
  case "$reason" in
    *"named head $sha is unreachable outside the worker copy") ;;
    *) fail "gate-mirror refusal did not name the commit: $reason" ;;
  esac
  # A refresh fetches origin, which does not hold the head, and never counts
  # the mirror, so the refusal stands with no refresh failure to report.
  reason=$(FM_DOD_REFRESH_REMOTES=1 accept_done ship no-mistakes "$wt" "$repo" "done: PR https://example.test/o/r/pull/4 checks green")
  rc=$?
  [ "$rc" -eq 1 ] || fail "named head only on the gate mirror was accepted after a refresh (exit $rc)"
  case "$reason" in
    *"named head $sha is unreachable outside the worker copy") ;;
    *) fail "gate-mirror refusal after a refresh changed its reason: $reason" ;;
  esac
  git -C "$wt" update-ref refs/remotes/origin/fm/mirror "$sha"
  accept_done ship no-mistakes "$wt" "$repo" "done: PR https://example.test/o/r/pull/4 checks green" >/dev/null \
    || fail "named head on origin beside the gate mirror was refused"
  pass "named head only on the no-mistakes gate mirror is refused, even after a refresh; on origin it is accepted"
}

test_head_pushed_from_gate_clone_is_accepted_after_refresh() {
  local repo wt origin sha reason rc
  repo="$TMP_ROOT/gate-push-repo"
  wt="$TMP_ROOT/gate-push-wt"
  origin="$repo.origin.git"
  fm_git_worktree "$repo" "$wt" fm/gate-push
  git -C "$wt" commit -q --allow-empty -m 'fix the pipeline pushed from its gate clone'
  sha=$(git -C "$wt" rev-parse HEAD)
  git -C "$wt" update-ref refs/remotes/no-mistakes/fm/gate-push "$sha"
  # The pipeline pushes from its own gate clone, so origin holds the head while
  # neither the copy nor the project clone has fetched it.
  git -C "$origin" fetch -q "$wt" "fm/gate-push:refs/heads/fm/gate-push"
  [ "$(git -C "$origin" rev-parse refs/heads/fm/gate-push)" = "$sha" ] \
    || fail "fixture: origin does not hold the gate clone's push"
  ! git -C "$wt" rev-parse -q --verify refs/remotes/origin/fm/gate-push >/dev/null \
    || fail "fixture: the copy already tracks origin's branch"
  reason=$(accept_done ship no-mistakes "$wt" "$repo" "done: PR https://gitlab.example.test/g/r/-/merge_requests/5 checks green")
  rc=$?
  [ "$rc" -eq 1 ] || fail "a caller that does not refresh accepted an unfetched head (exit $rc)"
  case "$reason" in
    *"named head $sha is unreachable outside the worker copy") ;;
    *) fail "unfetched refusal without a refresh did not name the commit: $reason" ;;
  esac
  ! git -C "$wt" rev-parse -q --verify refs/remotes/origin/fm/gate-push >/dev/null \
    || fail "a caller that does not refresh fetched anyway"
  FM_DOD_REFRESH_REMOTES=1 accept_done ship no-mistakes "$wt" "$repo" "done: PR https://gitlab.example.test/g/r/-/merge_requests/5 checks green" >/dev/null \
    || fail "head origin holds through the gate clone was refused after a refresh"
  [ "$(git -C "$wt" rev-parse refs/remotes/origin/fm/gate-push)" = "$sha" ] \
    || fail "the refresh did not leave origin's head in the copy's refs"
  accept_done ship no-mistakes "$wt" "$repo" "done: PR https://gitlab.example.test/g/r/-/merge_requests/5 checks green" >/dev/null \
    || fail "a caller that does not refresh refused the head a refresh already fetched"
  pass "head origin holds through the gate clone is accepted after a refresh, and later reads see it"
}

test_passed_refresh_deadline_refuses_with_last_known_refs() {
  local repo wt origin sha reason rc
  repo="$TMP_ROOT/deadline-passed-repo"
  wt="$TMP_ROOT/deadline-passed-wt"
  origin="$repo.origin.git"
  fm_git_worktree "$repo" "$wt" fm/deadline-passed
  git -C "$wt" commit -q --allow-empty -m 'fix origin holds while the copy has not fetched it'
  sha=$(git -C "$wt" rev-parse HEAD)
  git -C "$origin" fetch -q "$wt" "fm/deadline-passed:refs/heads/fm/deadline-passed"
  reason=$(FM_DOD_REFRESH_REMOTES=1 FM_DOD_REFRESH_DEADLINE=1 accept_done ship no-mistakes "$wt" "$repo" "done: PR https://gitlab.example.test/g/r/-/merge_requests/8 checks green")
  rc=$?
  [ "$rc" -eq 1 ] || fail "a head was accepted although the refresh deadline had passed (exit $rc)"
  case "$reason" in
    *"named head $sha is unreachable outside the worker copy; could not refresh remote: origin, so this verdict used the last-known refs"*) ;;
    *) fail "a refusal past the refresh deadline did not say it used the last-known refs: $reason" ;;
  esac
  ! git -C "$wt" rev-parse -q --verify refs/remotes/origin/fm/deadline-passed >/dev/null \
    || fail "a refresh past its deadline fetched anyway"
  pass "past the refresh deadline nothing is fetched and the refusal says it used the last-known refs"
}

test_separate_project_clone_is_refreshed() {
  local repo wt origin sha reason rc
  repo="$TMP_ROOT/separate-project-repo"
  wt="$TMP_ROOT/separate-project-wt"
  origin="$repo.origin.git"
  fm_git_init_commit "$repo"
  fm_git_add_origin "$repo" "$origin"
  # The copy is a repository of its own whose only remote is the project clone,
  # so only a refresh of the project clone reaches the origin holding the head.
  git clone -q "$repo" "$wt"
  git -C "$wt" checkout -q -b fm/separate
  git -C "$wt" commit -q --allow-empty -m 'fix the pipeline pushed from its gate clone'
  sha=$(git -C "$wt" rev-parse HEAD)
  git -C "$origin" fetch -q "$wt" "fm/separate:refs/heads/fm/separate"
  [ "$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)" != \
    "$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir)" ] \
    || fail "fixture: the copy shares the project clone's git directory"
  reason=$(accept_done ship no-mistakes "$wt" "$repo" "done: PR https://gitlab.example.test/g/r/-/merge_requests/7 checks green")
  rc=$?
  [ "$rc" -eq 1 ] || fail "a caller that does not refresh accepted an unfetched head (exit $rc)"
  case "$reason" in
    *"named head $sha is unreachable outside the worker copy") ;;
    *) fail "unfetched refusal without a refresh did not name the commit: $reason" ;;
  esac
  FM_DOD_REFRESH_REMOTES=1 accept_done ship no-mistakes "$wt" "$repo" "done: PR https://gitlab.example.test/g/r/-/merge_requests/7 checks green" >/dev/null \
    || fail "head the project clone's origin holds was refused after a refresh"
  [ "$(git -C "$repo" rev-parse refs/remotes/origin/fm/separate)" = "$sha" ] \
    || fail "the refresh did not fetch the project clone's origin"
  ! git -C "$wt" rev-parse -q --verify refs/remotes/origin/fm/separate >/dev/null \
    || fail "fixture: the copy's own remote held the head"
  pass "a project clone with its own git directory is refreshed too, and its origin's head is accepted"
}

test_failed_refresh_refuses_with_last_known_refs() {
  local repo wt sha reason rc
  repo="$TMP_ROOT/refresh-fail-repo"
  wt="$TMP_ROOT/refresh-fail-wt"
  fm_git_worktree "$repo" "$wt" fm/refresh-fail
  git -C "$wt" commit -q --allow-empty -m 'fix behind an unreachable remote'
  sha=$(git -C "$wt" rev-parse HEAD)
  git -C "$repo" remote set-url origin "file://$TMP_ROOT/refresh-fail-missing.git"
  reason=$(FM_DOD_REFRESH_REMOTES=1 accept_done ship no-mistakes "$wt" "$repo" "done: PR https://example.test/o/r/pull/6 checks green")
  rc=$?
  [ "$rc" -eq 1 ] || fail "named head was accepted although the refresh failed (exit $rc)"
  case "$reason" in
    *"named head $sha is unreachable outside the worker copy; could not refresh remote: origin, so this verdict used the last-known refs"*) ;;
    *) fail "failed-refresh refusal did not say it used the last-known refs: $reason" ;;
  esac
  [ "$(printf '%s\n' "$reason" | wc -l | tr -d ' ')" = 1 ] \
    || fail "failed-refresh refusal is not one line: $reason"
  pass "a failed refresh still refuses and says the verdict used the last-known refs"
}

test_remote_hanging_before_origin_leaves_origin_its_refresh() {
  local repo wt origin fakebin sha start
  repo="$TMP_ROOT/hang-first-repo"
  wt="$TMP_ROOT/hang-first-wt"
  origin="$repo.origin.git"
  fakebin="$TMP_ROOT/hang-first-bin"
  fm_git_worktree "$repo" "$wt" fm/hang-first
  git -C "$wt" commit -q --allow-empty -m 'fix the pipeline pushed from its gate clone'
  sha=$(git -C "$wt" rev-parse HEAD)
  git -C "$origin" fetch -q "$wt" "fm/hang-first:refs/heads/fm/hang-first"
  # backup sorts before origin and never answers a fetch.
  mkdir -p "$fakebin"
  printf '%s\n' '#!/bin/sh' 'exec sleep 30' > "$fakebin/git-remote-hang"
  chmod +x "$fakebin/git-remote-hang"
  git -C "$repo" remote add backup hang::backup
  [ "$(git -C "$wt" remote | head -1)" = backup ] \
    || fail "fixture: the hanging remote is not listed before origin"
  FM_DOD_REFRESH_FAILED=
  start=$(date +%s)
  PATH="$fakebin:$PATH" FM_DOD_REFRESH_REMOTES=1 FM_DOD_REFRESH_DEADLINE=$((start + 4)) \
    accept_done ship no-mistakes "$wt" "$repo" "done: PR https://gitlab.example.test/g/r/-/merge_requests/9 checks green" >/dev/null \
    || fail "a remote hanging before origin under a short refresh deadline kept origin's head from being accepted"
  [ "$(git -C "$wt" rev-parse refs/remotes/origin/fm/hang-first)" = "$sha" ] \
    || fail "origin was not fetched behind a remote that hangs"
  [ "$FM_DOD_REFRESH_FAILED" = backup ] \
    || fail "the hanging remote was not named as not refreshed: '$FM_DOD_REFRESH_FAILED'"
  [ "$(date +%s)" -le $((start + 6)) ] || fail "the refresh outlived its deadline"
  pass "a remote that hangs and sorts before origin cannot take origin's refresh; origin's head is accepted and the hanging remote is named"
}

test_hanging_copy_remote_leaves_the_project_clone_its_refresh() {
  local repo wt origin fakebin sha reason rc start
  repo="$TMP_ROOT/copy-hang-repo"
  wt="$TMP_ROOT/copy-hang-wt"
  origin="$repo.origin.git"
  fakebin="$TMP_ROOT/copy-hang-bin"
  fm_git_init_commit "$repo"
  fm_git_add_origin "$repo" "$origin"
  # A standalone copy whose origin is the project clone and whose second remote
  # never answers a fetch; only the project clone's origin holds the head.
  git clone -q "$repo" "$wt"
  git -C "$wt" checkout -q -b fm/copy-hang
  git -C "$wt" commit -q --allow-empty -m 'fix the pipeline pushed from its gate clone'
  sha=$(git -C "$wt" rev-parse HEAD)
  git -C "$origin" fetch -q "$wt" "fm/copy-hang:refs/heads/fm/copy-hang"
  mkdir -p "$fakebin"
  printf '%s\n' '#!/bin/sh' 'exec sleep 30' > "$fakebin/git-remote-hang"
  chmod +x "$fakebin/git-remote-hang"
  git -C "$wt" remote add fork hang::fork
  [ "$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)" != \
    "$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir)" ] \
    || fail "fixture: the copy shares the project clone's git directory"
  reason=$(FM_DOD_REFRESH_REMOTES=1 FM_DOD_REFRESH_DEADLINE=1 accept_done ship no-mistakes "$wt" "$repo" "done: PR https://gitlab.example.test/g/r/-/merge_requests/10 checks green")
  rc=$?
  [ "$rc" -eq 1 ] || fail "a head was accepted although the refresh deadline had passed (exit $rc)"
  case "$reason" in
    *"could not refresh remote: origin, fork, origin (project clone), so this verdict used the last-known refs"*) ;;
    *) fail "the refusal did not tell the copy's remotes from the project clone's: $reason" ;;
  esac
  FM_DOD_REFRESH_FAILED=
  start=$(date +%s)
  PATH="$fakebin:$PATH" FM_DOD_REFRESH_REMOTES=1 FM_DOD_REFRESH_DEADLINE=$((start + 6)) \
    accept_done ship no-mistakes "$wt" "$repo" "done: PR https://gitlab.example.test/g/r/-/merge_requests/10 checks green" >/dev/null \
    || fail "a hanging remote in the copy kept the project clone's origin head from being accepted"
  [ "$(git -C "$repo" rev-parse refs/remotes/origin/fm/copy-hang)" = "$sha" ] \
    || fail "the project clone's origin was not fetched behind the copy's hanging remote"
  [ "$FM_DOD_REFRESH_FAILED" = fork ] \
    || fail "the hanging remote was not named as not refreshed: '$FM_DOD_REFRESH_FAILED'"
  [ "$(date +%s)" -le $((start + 8)) ] || fail "the refresh outlived its deadline"
  pass "a hanging remote in a standalone copy cannot take the project clone's refresh; its origin's head is accepted and failed remotes name their repository"
}

test_local_only_branch_beside_gate_mirror_is_accepted() {
  local repo wt sha
  repo="$TMP_ROOT/mirror-local-repo"
  wt="$TMP_ROOT/mirror-local-wt"
  fm_git_worktree "$repo" "$wt" fm/mirror-local
  git -C "$wt" commit -q --allow-empty -m 'local-only work also on the gate'
  sha=$(git -C "$wt" rev-parse HEAD)
  git -C "$wt" update-ref refs/remotes/no-mistakes/fm/mirror-local "$sha"
  accept_done ship local-only "$wt" "$repo" "done: ready in branch fm/mirror-local" >/dev/null \
    || fail "local-only named branch in the project clone was refused beside a gate mirror ref"
  pass "local-only named branch stays reachable when the gate mirror also holds it"
}

test_moved_branch_without_named_head_is_refused() {
  local repo wt main_sha fix_sha reason rc
  repo="$TMP_ROOT/moved-repo"
  wt="$TMP_ROOT/moved-wt"
  fm_git_worktree "$repo" "$wt" fm/moved
  main_sha=$(git -C "$repo" rev-parse main)
  git -C "$wt" commit -q --allow-empty -m 'the actual fix'
  fix_sha=$(git -C "$wt" rev-parse HEAD)
  # The fork branch exists and moved, but only to a merge of the default
  # branch: reachability of that branch is not reachability of the named head.
  git -C "$wt" update-ref refs/remotes/origin/fm/moved "$main_sha"
  reason=$(accept_done ship no-mistakes "$wt" "$repo" "done: PR https://example.test/o/r/pull/3 checks green")
  rc=$?
  [ "$rc" -eq 1 ] || fail "moved remote branch without the named head was accepted"
  case "$reason" in
    *"named head $fix_sha is unreachable outside the worker copy") ;;
    *) fail "moved-branch refusal did not name the fix commit: $reason" ;;
  esac
  pass "a moved remote branch that lacks the named head is refused"
}

test_no_mistakes_prevalidation_done_is_not_gated() {
  local repo wt
  repo="$TMP_ROOT/preval-repo"
  wt="$TMP_ROOT/preval-wt"
  fm_git_worktree "$repo" "$wt" fm/preval
  git -C "$wt" commit -q --allow-empty -m 'only in the disposable copy'
  accept_done ship no-mistakes "$wt" "$repo" 'done: implementation complete' \
    || fail "no-mistakes pre-validation done: must not require named-head reachability"
  pass "no-mistakes pre-validation done: is not gated"
}

test_local_only_linked_branch_is_accepted() {
  local repo wt
  repo="$TMP_ROOT/local-repo"
  wt="$TMP_ROOT/local-wt"
  fm_git_worktree "$repo" "$wt" fm/local
  git -C "$wt" commit -q --allow-empty -m 'local-only work'
  accept_done ship local-only "$wt" "$repo" "done: ready in branch fm/local" \
    || fail "local-only named branch in a linked worktree was refused"
  pass "local-only linked named branch is reachable from the project clone"
}

test_local_only_detached_head_is_refused() {
  local repo wt sha rc
  repo="$TMP_ROOT/detach-repo"
  wt="$TMP_ROOT/detach-wt"
  fm_git_worktree "$repo" "$wt" fm/detach
  git -C "$wt" commit -q --allow-empty -m 'detached only'
  sha=$(git -C "$wt" rev-parse HEAD)
  git -C "$wt" checkout -q --detach HEAD
  git -C "$wt" branch -q -D fm/detach
  accept_done ship local-only "$wt" "$repo" "done: ready in branch fm/detach" >/dev/null \
    && fail "detached local-only head whose branch was deleted was accepted"
  rc=0
  accept_done ship local-only "$wt" "$repo" "done: implementation complete" >/dev/null || rc=$?
  [ "$rc" -eq 1 ] || fail "detached local-only HEAD was accepted as done"
  pass "local-only detached HEAD only in the disposable copy is refused"
}

test_standalone_local_only_needs_project_ref() {
  local repo wt sha
  repo="$TMP_ROOT/stand-project"
  wt="$TMP_ROOT/stand-copy"
  fm_git_init_commit "$repo"
  git clone --quiet "$repo" "$wt"
  git -C "$wt" checkout -q -b fm/stand
  git -C "$wt" commit -q --allow-empty -m 'only in the standalone copy'
  sha=$(git -C "$wt" rev-parse HEAD)
  accept_done ship local-only "$wt" "$repo" "done: ready in branch fm/stand" >/dev/null \
    && fail "standalone local-only copy was accepted without the named head in the project clone"
  git -C "$repo" fetch -q "$wt" "fm/stand:fm/stand"
  [ "$(git -C "$repo" rev-parse fm/stand)" = "$sha" ] \
    || fail "project clone did not gain the named head"
  accept_done ship local-only "$wt" "$repo" "done: ready in branch fm/stand" \
    || fail "standalone local-only named head present in the project clone was refused"
  pass "standalone local-only done: requires the named head in the project clone"
}

test_free_text_sha_is_not_the_named_head() {
  local repo wt old new reason rc
  repo="$TMP_ROOT/hex-repo"
  wt="$TMP_ROOT/hex-wt"
  fm_git_worktree "$repo" "$wt" fm/hex
  old=$(git -C "$wt" rev-parse HEAD)
  git -C "$wt" update-ref refs/remotes/origin/main "$old"
  git -C "$wt" commit -q --allow-empty -m 'actual fix'
  new=$(git -C "$wt" rev-parse HEAD)
  reason=$(accept_done ship direct-PR "$wt" "$repo" "done: reverted $old and fixed the retry")
  rc=$?
  [ "$rc" -eq 1 ] || fail "free-text SHA on origin/main made an unpushed HEAD accept"
  case "$reason" in
    *"named head $new is unreachable outside the worker copy") ;;
    *) fail "free-text SHA scan still selected the old commit: $reason" ;;
  esac
  pass "a 40-hex token in the note is not the named head"
}

test_recorded_merged_pr_is_landed_after_prune() {
  local repo wt meta state
  repo="$TMP_ROOT/merged-repo"
  wt="$TMP_ROOT/merged-wt"
  state="$TMP_ROOT/merged-state"
  mkdir -p "$state"
  fm_git_worktree "$repo" "$wt" fm/merged
  git -C "$wt" commit -q --allow-empty -m 'fix, squash-merged and branch pruned'
  meta="$state/merged.meta"
  printf 'kind=ship\nmode=direct-PR\nworktree=%s\nproject=%s\npr=https://github.com/o/r/pull/7\n' \
    "$wt" "$repo" > "$meta"
  write_merge_marker "$state" merged github github.com o/r 7
  accept_done ship direct-PR "$wt" "$repo" "done: PR https://github.com/o/r/pull/7" "$state" merged "$meta" \
    || fail "recorded merged PR was refused after its remote-tracking ref was pruned"
  pass "a recorded merged PR satisfies the gate after prune"
}

test_captain_step_done_is_a_ci_ready_done() {
  local repo wt meta state line
  repo="$TMP_ROOT/captain-step-repo"
  wt="$TMP_ROOT/captain-step-wt"
  state="$TMP_ROOT/captain-step-state"
  mkdir -p "$state"
  fm_git_worktree "$repo" "$wt" fm/captain-step
  git -C "$wt" commit -q --allow-empty -m 'fix; only the captain step remains after merge'
  meta="$state/captain-step.meta"
  printf 'kind=ship\nmode=direct-PR\nworktree=%s\nproject=%s\npr=https://github.com/o/r/pull/7\n' \
    "$wt" "$repo" > "$meta"
  line="done [at=1794200000]: PR https://github.com/o/r/pull/7 checks green; captain step: link the bank account at the office"
  fm_dod_note_reports_ci_ready "$(status_line_note "$line")" \
    || fail "a done line ending in its captain step no longer reads as a CI-ready PR"
  if accept_done ship direct-PR "$wt" "$repo" "$line" "$state" captain-step "$meta" >/dev/null; then
    fail "a captain-step done was accepted while its head existed only in the worker copy"
  fi
  git -C "$wt" update-ref refs/remotes/origin/fm/captain-step HEAD
  accept_done ship direct-PR "$wt" "$repo" "$line" "$state" captain-step "$meta" \
    || fail "a pushed captain-step done was refused before its merge"
  git -C "$wt" update-ref -d refs/remotes/origin/fm/captain-step
  write_merge_marker "$state" captain-step github github.com o/r 7
  accept_done ship direct-PR "$wt" "$repo" "$line" "$state" captain-step "$meta" \
    || fail "a captain-step done reported after the merge was refused once its branch was pruned"
  pass "a done line ending in its captain step reads as CI-ready and passes the named-head gate before and after merge"
}

test_merge_marker_binds_to_the_named_pr() {
  local repo wt meta state reason rc sha
  repo="$TMP_ROOT/bind-repo"
  wt="$TMP_ROOT/bind-wt"
  state="$TMP_ROOT/bind-state"
  mkdir -p "$state"
  fm_git_worktree "$repo" "$wt" fm/bind
  git -C "$wt" commit -q --allow-empty -m 'second PR head, never pushed'
  sha=$(git -C "$wt" rev-parse HEAD)
  meta="$state/bind.meta"
  printf 'kind=ship\nmode=direct-PR\nworktree=%s\nproject=%s\npr=https://github.com/o/r/pull/7\n' \
    "$wt" "$repo" > "$meta"
  write_merge_marker "$state" bind github github.com o/r 7
  reason=$(accept_done ship direct-PR "$wt" "$repo" "done: PR https://github.com/o/r/pull/9 checks green" "$state" bind "$meta")
  rc=$?
  [ "$rc" -eq 1 ] || fail "merge of recorded PR 7 accepted an unpushed done naming PR 9"
  case "$reason" in
    *"named head $sha is unreachable outside the worker copy") ;;
    *) fail "PR 9 refusal did not name the unpushed head: $reason" ;;
  esac
  write_merge_marker "$state" bind github github.com other/r 7
  accept_done ship direct-PR "$wt" "$repo" "done: PR https://github.com/o/r/pull/7 checks green" "$state" bind "$meta" >/dev/null \
    && fail "merge marker for another repository's PR 7 was accepted"
  pass "the merged-PR short-circuit applies only to the recorded PR the done line names"
}

test_forge_recorded_head_is_accepted_without_local_object() {
  local repo wt meta state forge_head
  repo="$TMP_ROOT/forge-repo"
  wt="$TMP_ROOT/forge-wt"
  state="$TMP_ROOT/forge-state"
  mkdir -p "$state"
  fm_git_worktree "$repo" "$wt" fm/forge
  git -C "$wt" commit -q --allow-empty -m 'worker head, not pushed from this copy'
  # The pipeline's own commit: on the forge and in the gate repo, never
  # fetched into the worker clone.
  forge_head=0123456789abcdef0123456789abcdef01234567
  meta="$state/forge.meta"
  printf 'kind=ship\nmode=no-mistakes\nworktree=%s\nproject=%s\npr=https://github.com/o/r/pull/5\npr_head=%s\n' \
    "$wt" "$repo" "$forge_head" > "$meta"
  accept_done ship no-mistakes "$wt" "$repo" "done: PR https://github.com/o/r/pull/5 checks green" \
    "$state" forge "$meta" \
    || fail "forge-recorded pr_head the worker clone never fetched was refused"
  accept_done ship no-mistakes "$wt" "$repo" "done: PR https://github.com/o/r/pull/6 checks green" \
    "$state" forge "$meta" >/dev/null \
    && fail "pr_head recorded for PR 5 was accepted for a done naming PR 6"
  pass "a forge-recorded head for the named PR is accepted without a local object"
}

# A direct-PR worker pushes from its own copy: a commit made after the PR's
# recorded head, never pushed, is the named head and is refused.
test_direct_pr_recorded_head_does_not_cover_unpushed_commit() {
  local repo wt meta state pushed later reason rc
  repo="$TMP_ROOT/postopen-repo"
  wt="$TMP_ROOT/postopen-wt"
  state="$TMP_ROOT/postopen-state"
  mkdir -p "$state"
  fm_git_worktree "$repo" "$wt" fm/postopen
  git -C "$wt" commit -q --allow-empty -m 'pushed when the PR opened'
  pushed=$(git -C "$wt" rev-parse HEAD)
  git -C "$wt" update-ref refs/remotes/origin/fm/postopen "$pushed"
  git -C "$wt" commit -q --allow-empty -m 'the fix, only in the worktree'
  later=$(git -C "$wt" rev-parse HEAD)
  meta="$state/postopen.meta"
  printf 'kind=ship\nmode=direct-PR\nworktree=%s\nproject=%s\npr=https://github.com/o/r/pull/5\npr_head=%s\n' \
    "$wt" "$repo" "$pushed" > "$meta"
  reason=$(accept_done ship direct-PR "$wt" "$repo" "done: PR https://github.com/o/r/pull/5 checks green" "$state" postopen "$meta")
  rc=$?
  [ "$rc" -eq 1 ] || fail "direct-PR recorded pr_head accepted an unpushed later commit"
  case "$reason" in
    *"named head $later is unreachable outside the worker copy") ;;
    *) fail "direct-PR refusal did not name the unpushed commit: $reason" ;;
  esac
  pass "a direct-PR recorded head does not cover a later unpushed commit"
}

# A direct-PR worker on GitHub reports ready only once its checks passed, so a
# done naming a GitHub PR without `checks green` is refused even when its head
# is pushed; other forges keep the plain report.
test_direct_pr_github_done_requires_checks_green() {
  local repo wt sha reason rc
  repo="$TMP_ROOT/green-repo"
  wt="$TMP_ROOT/green-wt"
  fm_git_worktree "$repo" "$wt" fm/green
  git -C "$wt" commit -q --allow-empty -m 'pushed fix'
  sha=$(git -C "$wt" rev-parse HEAD)
  git -C "$wt" update-ref refs/remotes/origin/fm/green "$sha"
  reason=$(accept_done ship direct-PR "$wt" "$repo" "done: PR https://github.com/o/r/pull/5")
  rc=$?
  [ "$rc" -eq 1 ] || fail "a pushed direct-PR GitHub done without checks green was accepted"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_contains "$reason" 'ready report is `PR <url> checks green`' "the refusal did not name the checks-green report"
  accept_done ship direct-PR "$wt" "$repo" "done: PR https://github.com/o/r/pull/5 checks green" \
    || fail "a pushed direct-PR GitHub done reporting checks green was refused"
  reason=$(accept_done ship direct-PR "$wt" "$repo" "done: opened PR https://github.com/o/r/pull/5 for review")
  rc=$?
  [ "$rc" -eq 1 ] || fail "a direct-PR GitHub done naming its URL mid-note skipped the checks-green report"
  accept_done ship direct-PR "$wt" "$repo" "done: PR https://gitlab.com/o/r/-/merge_requests/5" \
    || fail "a pushed direct-PR GitLab done was held to the GitHub checks-green report"
  pass "a direct-PR GitHub done must report checks green; other forges keep the plain report"
}

test_ci_ready_requires_pr_reference() {
  local note
  for note in \
    'paused: PROD deploy watch, checks green on TEST' \
    'paused: checks green on TEST, PROPERTIES watch' \
    'PR checks green' \
    'PR #12 checks pending'; do
    if fm_dod_note_reports_ci_ready "$note"; then
      fail "non-CI-ready note accepted: $note"
    fi
  done
  for note in \
    'PR https://github.com/o/r/pull/5 checks green' \
    'checks green: https://github.com/o/r/pull/5' \
    'PR #12 checks green' \
    'checks green: PR#12' \
    'https://gitlab.com/o/r/-/merge_requests/5 checks green' \
    'https://git.example.org/team/repo/pulls/12 checks green'; do
    fm_dod_note_reports_ci_ready "$note" \
      || fail "CI-ready PR reference rejected: $note"
  done
  pass "CI-ready notes require checks green and an actual PR reference"
}

test_ci_ready_variants_are_gated() {
  local repo wt line rc
  repo="$TMP_ROOT/variant-repo"
  wt="$TMP_ROOT/variant-wt"
  fm_git_worktree "$repo" "$wt" fm/variant
  git -C "$wt" commit -q --allow-empty -m 'only in the disposable copy'
  for line in \
    'done: PR https://github.com/o/r/pull/5 checks green, risk low' \
    'done: PR https://github.com/o/r/pull/5 - checks green' \
    'done: PR https://github.com/o/r/pull/5 checks green.' \
    'done: PR https://github.com/o/r/pull/5 (checks green)'; do
    rc=0
    accept_done ship no-mistakes "$wt" "$repo" "$line" >/dev/null || rc=$?
    [ "$rc" -eq 1 ] || fail "no-mistakes CI-ready variant skipped the gate: $line"
  done
  pass "no-mistakes CI-ready done: with extra text is gated"
}

test_keyed_and_spaced_done_lines_are_gated() {
  local repo wt line mode rc
  repo="$TMP_ROOT/keyed-repo"
  wt="$TMP_ROOT/keyed-wt"
  fm_git_worktree "$repo" "$wt" fm/keyed
  git -C "$wt" commit -q --allow-empty -m 'only in the disposable copy'
  for line in \
    'no-mistakes|done [key=fix]: PR https://github.com/o/r/pull/5 checks green' \
    'no-mistakes|done : PR https://github.com/o/r/pull/5 checks green' \
    'direct-PR|done [key=fix]: PR https://github.com/o/r/pull/5 checks green' \
    'direct-PR|done: [key=fix] PR https://github.com/o/r/pull/5 checks green'; do
    mode=${line%%|*}
    rc=0
    accept_done ship "$mode" "$wt" "$repo" "${line#*|}" >/dev/null || rc=$?
    [ "$rc" -eq 1 ] || fail "$mode done line skipped the gate: ${line#*|}"
  done
  pass "keyed and spaced ship done: lines are gated"
}

test_non_done_lines_are_not_gated() {
  local repo wt
  repo="$TMP_ROOT/nongate-repo"
  wt="$TMP_ROOT/nongate-wt"
  fm_git_worktree "$repo" "$wt" fm/nongate
  git -C "$wt" commit -q --allow-empty -m 'unpushed'
  accept_done ship no-mistakes "$wt" "$repo" 'working: still implementing' \
    || fail "working: line was gated"
  accept_done ship no-mistakes "$wt" "$repo" 'blocked: waiting on a credential' \
    || fail "blocked: line was gated"
  pass "non-done lines are not gated"
}

# Issue 3608: a legacy `# Task` body's provenance marker must be read the way
# bin/fm-brief-heading-lib.sh reads headings - outside fenced blocks and never
# from an indented example - or a fenced `Captain:` sample becomes the ship
# contract's intent while the real ask is dropped.
test_fenced_and_indented_captain_lines_are_not_intent() {
  local home id meta out status words
  home="$TMP_ROOT/fenced-home"
  mkdir -p "$home/state" "$home/data"
  words=$(fm_brief_marked_captain_words 'Investigate the promotion gate.

```markdown
Captain: This fenced example must not become intent.
[captain] Neither must this one.
```

~~~
Captain: Nor this tilde-fenced one.
~~~

    Captain: An indented example is not the ask either.
	[captain] Nor a tab-indented one.
Keep this Firstmate constraint out of captain intent.')
  assert_equals "" "$words" "fenced or indented Captain lines were extracted as authorized intent"

  words=$(fm_brief_marked_captain_words '```
Captain: fenced example
```
  [captain] Preserve the real ask after the fence closes.
````
Captain: a longer fence that a shorter closer must not end
```
Captain: still fenced
````')
  assert_equals "Preserve the real ask after the fence closes." "$words" \
    "the marker after a closed fence, or inside a longer fence, was misread"

  id=promote-fenced-captain
  meta="$home/state/$id.meta"
  printf 'window=fm-%s\nkind=scout\nworktree=/tmp/wt\n' "$id" > "$meta"
  mkdir -p "$home/data/$id"
  cat > "$home/data/$id/brief.md" <<'EOF'
# Task
Investigate the promotion gate.

```markdown
Captain: This fenced example must not become intent.
```

    Captain: An indented example is not the ask either.

# Setup
This is a SCOUT task: the deliverable is a written report, not a PR.
EOF
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-promote.sh" "$id" --mode direct-PR --yolo off 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "promotion whose only Captain lines are fenced or indented examples should fail"
  assert_contains "$out" "has no provenance-marked Captain's intent" \
    "fenced-example promotion did not refuse like an unmarked legacy brief"
  assert_absent "$home/data/$id/ship-instructions.md" \
    "fenced-example promotion published a fenced sample as captain intent"
  assert_grep 'kind=scout' "$meta" "fenced-example promotion changed the task record"
  pass "fenced and indented Captain lines are not authorized intent"
}

# The draft check the DoD hands a worker must be the gh-axi path that rule 3 of
# every ship brief requires for views a person reads, never raw gh (issue 5325).
test_pr_based_dod_draft_check_uses_gh_axi() {
  local mode out
  for mode in direct-PR no-mistakes; do
    out="$TMP_ROOT/dod-$mode.md"
    fm_dod_block "$mode" dod-draft-task > "$out"
    assert_no_grep 'gh pr view' "$out" "$mode: DoD must not document a raw gh draft check"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep 'confirm it is not a draft (`gh-axi pr view <number>` must print `draft: no`' "$out" \
      "$mode: DoD must read the draft state through gh-axi"
  done
  pass "PR-based DoD draft check uses gh-axi"
}

# A repository whose CI gates once at ready (fleet, 2026-11-21) has its PRs
# opened as drafts until their reviews are done; the direct-PR DoD defers to
# that guidance, before the code review it moves onto the draft.
test_direct_pr_dod_defers_to_draft_until_ready_guidance() {
  local out draft_at review_at proto
  out="$TMP_ROOT/dod-draft-until-ready.md"
  fm_dod_block direct-PR dod-draft-ready-task > "$out"
  assert_grep "has its PRs opened as drafts until their reviews are done" "$out" \
    "direct-PR DoD must defer to a repository that opens PRs as drafts until reviewed"
  assert_grep "mark it ready after your last review push and after any local full suite that guidance names, before you wait for its checks" "$out" \
    "direct-PR DoD must mark a draft ready after the reviews and local suite and before the checks wait"
  # The checks steps live in the delivery protocol the block names by path.
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  proto=$(sed -n 's/^Read `\([^`]*\)` "Checks" before that wait.*/\1/p' "$out")
  [ -n "$proto" ] && [ -f "$proto" ] || fail "direct-PR DoD does not point at a readable delivery protocol: '$proto'"
  assert_grep "the local run is optional and belongs before you mark it ready" "$proto" \
    "the delivery protocol must keep a draft PR's local full suite optional and before it is marked ready"
  assert_grep "means a required check has not posted, so watch again until it posts and passes" "$proto" \
    "the delivery protocol must keep waiting while a required check has not posted"
  draft_at=$(grep -n 'open it as a draft instead' "$out" | head -1 | cut -d: -f1)
  review_at=$(grep -n '^Before that done report, give a code-changing GitHub PR its code review' "$out" | head -1 | cut -d: -f1)
  [ -n "$draft_at" ] && [ -n "$review_at" ] && [ "$draft_at" -lt "$review_at" ] \
    || fail "the draft-until-ready line must come before the code review it defers marking ready past"
  pass "direct-PR DoD defers to draft-until-ready guidance"
}

# A project registered +draft-until-ready (audit a1-59) gets only the draft
# wording, from the registry alone: both fm-brief.sh and fm-promote.sh read it,
# and an unregistered project keeps both sentences unchanged.
test_direct_pr_dod_renders_the_registered_draft_token() {
  local out home id meta draft_at review_at rc
  out="$TMP_ROOT/dod-draft-token.md"
  fm_dod_block direct-PR dod-draft-token-task "" none "" "" auto until-ready > "$out"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep 'open a PR with `gh-axi`: open it as a draft, do your reviews on the draft, and mark it ready after your last review push, before you wait for its checks.' "$out" \
    "a draft-until-ready project does not open its PR as a draft and mark it ready after the last review push"
  assert_no_grep 'ready for review, not a draft' "$out" "a draft-until-ready project is still told to open a ready PR"
  assert_no_grep "Only where the repository's own guidance" "$out" "a draft-until-ready project still gets the conditional wording"
  draft_at=$(grep -n 'open it as a draft, do your reviews on the draft' "$out" | cut -d: -f1)
  review_at=$(grep -n '^Before that done report, give a code-changing GitHub PR its code review' "$out" | cut -d: -f1)
  [ -n "$draft_at" ] && [ -n "$review_at" ] && [ "$draft_at" -lt "$review_at" ] \
    || fail "the draft line must come before the code review it defers marking ready past"
  for args in "no-mistakes:none" "direct-PR:forgejo" "local-only:none"; do
    rc=0
    fm_dod_block "${args%%:*}" dod-draft-token-task "" "${args#*:}" "" "" auto until-ready >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || fail "draft=until-ready was accepted on $args"
  done
  rc=0
  fm_dod_block direct-PR dod-draft-token-task "" none "" "" auto sometimes >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "an unknown draft posture was accepted"

  home="$TMP_ROOT/draft-token-home"
  mkdir -p "$home/data" "$home/state"
  printf '%s\n' '## Projects' \
    '- drafted [direct-PR +yolo +draft-until-ready] - opens drafts (added 2026-01-01)' \
    '- plain [direct-PR +yolo] - opens ready PRs (added 2026-01-01)' \
    '- wrong [no-mistakes +draft-until-ready] - a refused token (added 2026-01-01)' > "$home/data/projects.md"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" draft-brief drafted --mode direct-PR >/dev/null 2>&1 \
    || fail "fm-brief.sh refused a draft-until-ready project"
  assert_grep 'open it as a draft, do your reviews on the draft' "$home/data/draft-brief/brief.md" \
    "fm-brief.sh did not read the registered draft token"
  assert_no_grep 'ready for review, not a draft' "$home/data/draft-brief/brief.md" "fm-brief.sh kept the ready wording on a draft project"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" plain-brief plain --mode direct-PR >/dev/null 2>&1 \
    || fail "fm-brief.sh refused a project with no draft token"
  assert_grep 'ready for review, not a draft' "$home/data/plain-brief/brief.md" "a project with no draft token lost the ready wording"
  assert_grep "Only where the repository's own guidance" "$home/data/plain-brief/brief.md" "a project with no draft token lost the conditional wording"
  # A token registered where it cannot apply is refused whatever the task's mode.
  for mode in direct-PR no-mistakes; do
    rc=0
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "wrong-brief-$mode" wrong --mode "$mode" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "fm-brief.sh --mode $mode accepted a refused registry draft token"
    assert_contains "$out" "+draft-until-ready" "fm-brief.sh --mode $mode refused the draft token without naming it"
    [ ! -e "$home/data/wrong-brief-$mode/brief.md" ] || fail "a refused draft token still wrote a $mode brief"
  done
  # Companion PRs follow the same DoD, so --also keeps the guidance-gated wording.
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" draft-also drafted --mode direct-PR --also plain >/dev/null 2>&1 \
    || fail "fm-brief.sh refused a draft-until-ready ship with a companion"
  assert_grep "Only where the repository's own guidance" "$home/data/draft-also/brief.md" \
    "a ship with a companion repository lost the wording that defers to each repository's guidance"

  id="draft-promote"
  meta="$home/state/$id.meta"
  mkdir -p "$home/data/$id"
  printf 'window=fm-%s\nkind=scout\nworktree=/tmp/wt\nproject=%s\n' "$id" "$home/projects/drafted" > "$meta"
  printf '%s\n' '# Task' "## Captain's intent" 'Fix it.' '' '## Firstmate spec' 'Reproduce first.' '' '# Setup' 'You are in a disposable git worktree.' > "$home/data/$id/brief.md"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-promote.sh" "$id" --mode direct-PR --yolo on 2>&1) \
    || fail "fm-promote.sh refused a draft-until-ready project"$'\n'"$out"
  assert_grep 'open it as a draft, do your reviews on the draft' "$home/data/$id/ship-instructions.md" \
    "fm-promote.sh did not read the registered draft token"
  pass "direct-PR DoD renders only the draft wording for a project registered +draft-until-ready"
}

# A scaffold block rendered below a placeholder (bin/fm-brief.sh --method) must
# not hide a forgotten fill: a line that is still exactly the placeholder is an
# unfilled subsection, while a placeholder quoted inside a sentence is content.
test_task_placeholder_guard_sees_a_leftover_line() {
  local brief
  brief="$TMP_ROOT/placeholder-guard.md"
  printf '%s\n' "# Task" "## Captain's intent" "Fix the flaky test." "" "## Firstmate spec" \
    "{FIRSTMATE_SPEC}" "" "### Method: poteto-mode" "Read the entry by path." "" "# Setup" > "$brief"
  fm_brief_task_placeholders_present "$brief" \
    || fail "a placeholder line above a rendered method block was not reported as unfilled"
  printf '%s\n' "# Task" "## Captain's intent" "  {TASK}  " "" "## Firstmate spec" "Keep it small." "" "# Setup" > "$brief"
  fm_brief_task_placeholders_present "$brief" \
    || fail "an indented placeholder line was not reported as unfilled"
  printf '%s\n' "# Task" "## Captain's intent" "Fix the flaky test." "" "## Firstmate spec" \
    "Keep literal \`{FIRSTMATE_SPEC}\` examples intact." "" "### Method: poteto-mode" "Read the entry by path." "" "# Setup" > "$brief"
  if fm_brief_task_placeholders_present "$brief"; then
    fail "a placeholder quoted inside a filled sentence was reported as unfilled"
  fi
  pass "task placeholder guard sees a leftover placeholder line below which more text was rendered"
}

# A scout spawned on a named base keeps that base through promotion: the ship
# instructions start from it and the PR targets it; local-only cannot carry it.
test_promotion_keeps_the_recorded_base_branch() {
  local home id meta out status mode
  home="$TMP_ROOT/promote-base-home"
  for mode in direct-PR local-only; do
    id="promote-base-$mode"
    meta="$home/state/$id.meta"
    mkdir -p "$home/state" "$home/data/$id"
    printf 'window=fm-%s\nkind=scout\nworktree=/tmp/wt\nbase_branch=feature/hub\n' "$id" > "$meta"
    cat > "$home/data/$id/brief.md" <<'EOF'
# Task
## Captain's intent
Fix the hub bug.

## Firstmate spec
Reproduce it first.

# Setup
You are in a disposable git worktree of proj, at a detached HEAD on a clean copy of its base branch.
Base branch: feature/hub
EOF
    out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-promote.sh" "$id" --mode "$mode" --yolo off 2>&1)
    status=$?
    if [ "$mode" = direct-PR ]; then
      expect_code 0 "$status" "promoting a scout with a recorded base should succeed"$'\n'"$out"
      # shellcheck disable=SC2016  # literal backticks in rendered prose must stay unexpanded
      assert_grep 'Return to a clean copy of the base branch `feature/hub`' "$home/data/$id/ship-instructions.md" \
        "promotion did not start the ship from the recorded base"
      # shellcheck disable=SC2016
      assert_grep 'against the base branch `feature/hub`' "$home/data/$id/ship-instructions.md" \
        "promotion did not target the PR at the recorded base"
      assert_grep 'base_branch=feature/hub' "$meta" "promotion dropped the recorded base"
    else
      [ "$status" -ne 0 ] || fail "promoting a based scout to local-only should be refused"
      assert_contains "$out" "mode=local-only" "the local-only promotion refusal did not explain itself"
      assert_grep 'kind=scout' "$meta" "a refused promotion changed the task record"
    fi
  done
  pass "promotion keeps a scout's recorded base branch and refuses local-only for it"
}

# A direct-PR GitHub DoD waits for the PR's checks, names the required-gate
# trap, and asks for the checks-green report; other forges keep the plain one.
test_direct_pr_dod_waits_for_checks_green() {
  local out review_line checks_line done_line proto
  out="$TMP_ROOT/dod-checks-direct.md"
  fm_dod_block direct-PR dod-checks-task > "$out"
  assert_grep 'gh-axi pr checks <number> --watch --fail-fast' "$out" "direct-PR DoD does not wait for the PR's checks"
  assert_grep 'gate-wait [at=<epoch>]: checks on PR {url}' "$out" "direct-PR DoD does not declare the checks wait"
  # The DoD keeps only the wait itself; every other checks step is the protocol's.
  assert_no_grep 'merge_state' "$out" "direct-PR DoD still restates the protocol's checks steps"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep 'for a PR outside GitHub, report `done [at=<epoch>]: PR {url}`' "$out" "direct-PR DoD holds a non-GitHub PR to the GitHub report"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep 'Then append `done [at=<epoch>]: PR {url} checks green`' "$out" "direct-PR DoD does not ask for checks green"
  review_line=$(grep -n '^Before that done report, give a code-changing GitHub PR its code review' "$out" | cut -d: -f1)
  checks_line=$(grep -n '^On a GitHub PR, then wait for its checks' "$out" | cut -d: -f1)
  done_line=$(grep -n '^Then append `done' "$out" | cut -d: -f1)
  [ "$review_line" -lt "$checks_line" ] && [ "$checks_line" -lt "$done_line" ] \
    || fail "the checks wait must follow the review and precede the done report"
  # The full checks steps live in the delivery protocol the block names by path.
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  proto=$(sed -n 's/^Read `\([^`]*\)` "Checks" before that wait.*/\1/p' "$out")
  [ -n "$proto" ] && [ -f "$proto" ] || fail "direct-PR DoD does not point at a readable delivery protocol: '$proto'"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep 'a `merge_state` of blocked while every listed check is green means a required check has not posted' "$proto" \
    "the protocol does not catch a required check that never reported"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep 'the watch can exit 0 at once on the checks the draft run skipped, so an exit 0 from it is green only once a check that ran has passed (its summary is not `0 passed`)' "$proto" \
    "the protocol lets a just-readied draft's skipped runs read as green"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep 'so always read `gh-axi pr view <number>` after the watch' "$proto" "the protocol does not require the merge_state read after the watch"
  assert_grep 'That watch returns at once while nothing is pending, so first hold the condition wait' "$proto" "the protocol sends a worker back to a watch that returns at once"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep 'Run `gh-axi pr close <number>` then `gh-axi pr reopen <number>`' "$proto" "the protocol leaves a stranded Actions run with no recovery"
  assert_grep 'never as a single-suite run, and with no untracked files left in the tree' "$proto" "the protocol does not name the fleet-gate trap"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep 'A required `fleet-gate` or `gate` status posts only from a full `./check.sh` run' "$proto" "the protocol does not name the fleet-gate status"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep 'append `working [at=<epoch>]: fixing {check}`, push the fix, and wait again' "$proto" "the protocol leaves a fixing worker declared as waiting"
  out="$TMP_ROOT/dod-checks-forgejo.md"
  fm_dod_block direct-PR dod-checks-task "" forgejo > "$out"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep 'Then append `done [at=<epoch>]: PR {url}` to the status file' "$out" "forgejo direct-PR DoD changed its report"
  assert_no_grep 'gh-axi pr checks' "$out" "forgejo direct-PR DoD names a GitHub checks command"
  pass "direct-PR GitHub DoD waits for checks and reports checks green"
}

# The review model comes from <config>/code-review-model, defaulting to
# claude-opus-5-5 when absent, empty, or not a plain model id.
test_code_review_model_pin() {
  local cfg="$TMP_ROOT/review-model-cfg" out
  mkdir -p "$cfg"
  [ "$(CONFIG=$cfg fm_dod_code_review_model)" = claude-opus-5-5 ] || fail "absent file: review model is not the default"
  : > "$cfg/code-review-model"
  [ "$(CONFIG=$cfg fm_dod_code_review_model)" = claude-opus-5-5 ] || fail "empty file: review model is not the default"
  printf ' claude-fable-5-2 \nignored\n' > "$cfg/code-review-model"
  [ "$(CONFIG=$cfg fm_dod_code_review_model)" = claude-fable-5-2 ] || fail "file: review model is not its first trimmed line"
  out=$(CONFIG=$cfg fm_dod_code_review_block direct-PR)
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_contains "$out" '`<model>` as `claude-fable-5-2`' "the review step does not carry the pinned model"
  printf 'x;rm -rf ~\n' > "$cfg/code-review-model"
  [ "$(CONFIG=$cfg fm_dod_code_review_model)" = claude-opus-5-5 ] || fail "unsafe id: review model is not the default"
  pass "code review model pin reads config/code-review-model with a claude-opus-5-5 default"
}

# A PR-based DoD on GitHub hands the worker the code review step before its
# done report, naming a review script that runs and posts the findings
# itself; a forge it cannot post to, and local-only, carry none.
test_pr_based_dod_carries_the_code_review_step() {
  local mode out cli proto review_line done_line sol_line claude_line recheck_line rc
  for mode in direct-PR no-mistakes; do
    out="$TMP_ROOT/dod-review-$mode.md"
    fm_dod_block "$mode" dod-review-task > "$out"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    cli=$(sed -n 's/^Run `\([^ ]*\) status <pr-url>`.*/\1/p' "$out")
    [ -n "$cli" ] || fail "$mode: DoD does not carry the code review step"
    "$cli" classify bin/x.sh | grep -qx code-changing || fail "$mode: the DoD's review script does not run: $cli"
    # The full steps live in the delivery protocol the block names by path.
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    proto=$(sed -n 's/^Read `\([^`]*\)` "Code review" before this step.*/\1/p' "$out")
    [ -n "$proto" ] && [ -f "$proto" ] || fail "$mode: DoD does not point at a readable delivery protocol: '$proto'"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep 'with `<review script>` as `'"$cli"'` and `<model>` as `claude-opus-5-5`' "$out" "$mode: DoD does not name the review script and the default pinned model for the protocol"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep '`<review script> review <pr-url> --model <model>`' "$proto" "$mode: the protocol does not run the review through the script on the pinned model"
    assert_grep 'Do not invoke the skill in your own session instead' "$proto" "$mode: the protocol lets the worker run the review on its own session's model"
    assert_grep 'then posts each finding to the PR itself' "$proto" "$mode: the protocol does not say the script posts the findings"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep 'or `review` exits non-zero, append `blocked:`' "$proto" "$mode: the protocol does not block on a failed review run"
    # The DoD keeps the pointer and the lines a worker must see first (audit a1-65).
    assert_no_grep 'tstack-sol-loop' "$out" "$mode: DoD still restates the protocol's review steps"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep 'On `unreviewed`, report done only after `'"$cli"' record <pr-url>`' "$out" "$mode: DoD does not hold an unreviewed PR's done until record"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep 'prints `reviewed`.' "$out" "$mode: DoD does not hold done until record prints reviewed"
    rc=0
    "$cli" review https://gitlab.example/group/project/-/merge_requests/7 --model claude-opus-5-5 2>/dev/null || rc=$?
    [ "$rc" -eq 2 ] || fail "$mode: the DoD's review script does not refuse a non-GitHub URL before it runs"
    assert_grep "$cli record <pr-url>" "$out" "$mode: DoD does not name the record step"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep 'Pushes that fix or answer this review'"'"'s findings are covered by the one `record` you run after your last push' "$proto" \
      "$mode: the protocol does not say one record after the last push covers the fix round"
    assert_grep "<review script> record <pr-url> --carry" "$proto" "$mode: the protocol does not offer the carry for a small follow-up"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep 'its message says whether to run the carry again or `/code-review` again' "$proto" "$mode: the protocol does not say the carry's refusal names the next step"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep "also pass \`--gate '<what the change loosens or tightens" "$proto" "$mode: the protocol does not carry the gate statement"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_no_grep 'and then you run `/code-review` again' "$out" "$mode: DoD still sends the worker to a new review after every carry"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep 'first run the `tstack-sol-loop` skill' "$proto" "$mode: the protocol does not run the Sol pre-check"
    assert_grep 'at most 3 rounds, never the skill'"'"'s extended 5' "$proto" "$mode: the protocol does not cap Sol at three rounds"
    assert_grep 'Settle each Sol finding as that skill says' "$proto" "$mode: the protocol does not settle Sol findings by the skill's rules"
    assert_grep 'decline nits and out-of-scope findings in one line in its ledger' "$proto" "$mode: the protocol does not settle Sol findings by the skill's rules"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep 'Before such a new `/code-review`, run `tstack-sol-loop` again as a fresh loop of one round on the change since the record, outside the first loop'"'"'s 3' "$proto" "$mode: the protocol does not give a refused carry its own Sol round"
    assert_grep 'that user is firstmate: append `needs-decision' "$proto" "$mode: the protocol does not send an open Sol finding to firstmate"
    assert_grep 'skip the loop instead, never substitute another model' "$proto" "$mode: the protocol gives no fallback when Sol is unreachable"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep 'append `working [at=<epoch>]: Sol skipped: {reason}` so firstmate sees it' "$proto" "$mode: the protocol skips Sol without telling firstmate"
    assert_grep "<review script> record <pr-url> --note 'Sol: <N> rounds, <model>, <verdict>'" "$proto" "$mode: the protocol does not record the Sol outcome"
    assert_grep "--note 'Sol: skipped, <reason>'" "$proto" "$mode: the protocol does not record a skipped Sol loop"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep 'With three already posted, a change that would need another `/code-review` pass does not get one' "$proto" "$mode: the protocol does not stop a fourth review pass"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep 'comments you posted without a `fm-code-review-carry` or `fm-code-review-gate` line, rather than relying on memory' "$proto" "$mode: the protocol does not say how to count review passes"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    sol_line=$(grep -n 'first run the `tstack-sol-loop` skill' "$proto" | cut -d: -f1)
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    claude_line=$(grep -n 'Then run Claude Code'"'"'s built-in `/code-review` once on the pinned model' "$proto" | cut -d: -f1)
    [ -n "$claude_line" ] && [ "$sol_line" -lt "$claude_line" ] || fail "$mode: the protocol's Sol loop does not come before the one /code-review"
    assert_no_grep "A later push that changes the PR's diff needs the review again" "$out" "$mode: DoD still says every fix push needs a new review"
    review_line=$(grep -n '^Before that done report, give a code-changing GitHub PR its code review' "$out" | cut -d: -f1)
    done_line=$(grep -n '^Then append `done' "$out" | cut -d: -f1)
    [ "$review_line" -lt "$done_line" ] || fail "$mode: the review step comes after the done report"
  done
  assert_grep 'run after the /no-mistakes run that pushes your last fix, prints' "$TMP_ROOT/dod-review-no-mistakes.md" \
    "no-mistakes: review fixes must ride the pipeline"
  assert_grep 'a no-mistakes worker commits and runs /no-mistakes again so the pipeline pushes it' "$proto" \
    "no-mistakes: the protocol does not route review fixes through the pipeline"
  assert_grep 'run after your last push, prints' "$TMP_ROOT/dod-review-direct-PR.md" \
    "direct-PR: the record does not follow the last push"
  # A pr=manual no-mistakes ship opens its PR by hand and still carries the step.
  out="$TMP_ROOT/dod-review-manual.md"
  fm_dod_block no-mistakes dod-review-task "" none "" "" manual > "$out"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep 'fm-code-review.sh status <pr-url>` first' "$out" "pr=manual: DoD does not carry the code review step"
  assert_grep 'beyond the code-review step below' "$out" "pr=manual: DoD forbids the review's own PR comments"
  review_line=$(grep -n '^Before that done report, give a code-changing GitHub PR its code review' "$out" | cut -d: -f1)
  done_line=$(grep -n '^Then append `done' "$out" | cut -d: -f1)
  [ -n "$review_line" ] && [ "$review_line" -lt "$done_line" ] || fail "pr=manual: the review step does not come before the done report"
  recheck_line=$(grep -n '^When the review led you to push, wait for the PR'"'"'s checks again' "$out" | cut -d: -f1)
  [ -n "$recheck_line" ] && [ "$review_line" -lt "$recheck_line" ] && [ "$recheck_line" -lt "$done_line" ] \
    || fail "pr=manual: the checks are not waited for again after the review's push"
  for mode in direct-PR:forgejo direct-PR:gerrit no-mistakes:forgejo local-only:none; do
    out="$TMP_ROOT/dod-review-${mode%%:*}-${mode#*:}.md"
    fm_dod_block "${mode%%:*}" dod-review-task "" "${mode#*:}" > "$out"
    assert_no_grep 'code-review' "$out" "$mode: DoD carries a review /code-review cannot post"
  done
  pass "PR-based GitHub DoD carries the code review step before done"
}

# A worker that opens its own PR writes the body the one-way door merge gate
# reads (bin/fm-pr-merge.sh); a contract whose PR body the pipeline or a review
# tool writes, or that opens no PR, carries no such step.
test_direct_pr_dod_writes_the_matt_pr_body() {
  local mode out
  for mode in direct-PR:none direct-PR:forgejo; do
    out="$TMP_ROOT/dod-pr-body-${mode#*:}.md"
    fm_dod_block direct-PR dod-body-task "" "${mode#*:}" > "$out"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep 'Write the PR body with the `matt-pr` skill' "$out" "$mode: DoD does not name the matt-pr skill"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep '`**Door:** one-way` or `**Door:** two-way`' "$out" "$mode: DoD does not name the Door line"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep '`**Blast Radius:**`' "$out" "$mode: DoD does not name the Blast Radius line"
    assert_grep "waits for the captain's own word" "$out" "$mode: DoD does not say what a one-way door changes"
  done
  for mode in no-mistakes:none local-only:none direct-PR:gerrit; do
    out="$TMP_ROOT/dod-pr-body-${mode%%:*}-${mode#*:}.md"
    fm_dod_block "${mode%%:*}" dod-body-task "" "${mode#*:}" > "$out"
    assert_no_grep 'matt-pr' "$out" "$mode: DoD asks for a PR body it does not write"
  done
  pass "direct-PR DoD has the worker write its PR body with matt-pr's Door and Blast Radius lines"
}

test_short_loop_floor_has_five_steps
test_promotion_carries_the_short_loop_floor
test_floor_placement_refuses_a_dod_without_ship_branch
test_every_mode_carries_the_home_patch_rule
test_scout_done_is_not_gated
test_unpushed_ship_done_is_refused
test_no_mistakes_prevalidation_done_is_not_gated
test_remote_containing_named_head_is_accepted
test_gate_mirror_only_named_head_is_refused
test_head_pushed_from_gate_clone_is_accepted_after_refresh
test_separate_project_clone_is_refreshed
test_passed_refresh_deadline_refuses_with_last_known_refs
test_failed_refresh_refuses_with_last_known_refs
test_remote_hanging_before_origin_leaves_origin_its_refresh
test_hanging_copy_remote_leaves_the_project_clone_its_refresh
test_local_only_branch_beside_gate_mirror_is_accepted
test_moved_branch_without_named_head_is_refused
test_free_text_sha_is_not_the_named_head
test_recorded_merged_pr_is_landed_after_prune
test_captain_step_done_is_a_ci_ready_done
test_merge_marker_binds_to_the_named_pr
test_forge_recorded_head_is_accepted_without_local_object
test_direct_pr_recorded_head_does_not_cover_unpushed_commit
test_direct_pr_github_done_requires_checks_green
test_ci_ready_requires_pr_reference
test_ci_ready_variants_are_gated
test_keyed_and_spaced_done_lines_are_gated
test_local_only_linked_branch_is_accepted
test_local_only_detached_head_is_refused
test_standalone_local_only_needs_project_ref
test_non_done_lines_are_not_gated
test_fenced_and_indented_captain_lines_are_not_intent
test_pr_based_dod_draft_check_uses_gh_axi
test_direct_pr_dod_defers_to_draft_until_ready_guidance
test_direct_pr_dod_renders_the_registered_draft_token
test_direct_pr_dod_waits_for_checks_green
test_pr_based_dod_carries_the_code_review_step
test_direct_pr_dod_writes_the_matt_pr_body
test_task_placeholder_guard_sees_a_leftover_line
test_promotion_keeps_the_recorded_base_branch

# The launch role is the generated text a worker receives. It must keep the
# skill name, so a session that registers the skill loads it by name, and must
# name the skill file as the fallback for a session where the name does not
# resolve.
test_code_review_model_pin
test_worker_role_names_skill_and_fallback_file() {
  local role_file path
  role_file="$TMP_ROOT/worker-role.txt"
  path="$ROOT/.agents/skills/firstmate-coding-guidelines/SKILL.md"
  [ -f "$path" ] || fail "Firstmate skill file is missing at $path"
  fm_brief_worker_role "$TMP_ROOT/state" upstream-4751 "$ROOT" >"$role_file"
  assert_grep "\`CONTRIBUTING.md\` and \`firstmate-coding-guidelines\` for Firstmate changes" "$role_file" \
    "worker role did not name the skill"
  assert_grep "If the \`firstmate-coding-guidelines\` skill name does not resolve in this session, read \`$path\` instead." "$role_file" \
    "worker role did not name the skill file as the fallback"
  assert_no_grep "Skill tool cannot resolve" "$role_file" \
    "worker role claims the Skill tool never resolves the skill"
  pass "worker role names the skill and its fallback skill file"
}

# forge=external: a review tool uploads its own snapshot, so nothing is pushed.
# The fixtures name an invented tool and an RFC 6761 reserved host only.
EXT_CFG="$TMP_ROOT/external-config"
mkdir -p "$EXT_CFG"
# shellcheck disable=SC2016 # Backticks are literal adapter text.
printf '%s\n' 'Run `review-tool upload --draft` and stop at a draft with checks green.' > "$EXT_CFG/external-review.md"

test_external_forge_is_direct_pr_only() {
  local out
  fm_forge_valid_for_mode external direct-PR test 2>/dev/null || fail "forge=external direct-PR was refused"
  out=$(fm_forge_valid_for_mode external no-mistakes test 2>&1) && fail "forge=external no-mistakes was accepted"
  assert_contains "$out" "ships direct-PR only for now" "the no-mistakes refusal did not say why"
  out=$(fm_forge_valid_for_mode external local-only test 2>&1) && fail "forge=external local-only was accepted"
  assert_contains "$out" "cannot ship mode=local-only" "the local-only refusal did not say why"
  out=$(fm_base_branch_valid release direct-PR external test 2>&1) && fail "a base branch was accepted on forge=external"
  pass "forge=external composes with direct-PR only and refuses a base branch"
}

test_external_rule_one_forbids_every_task_push() {
  local rule
  rule=$(CONFIG=$EXT_CFG fm_ship_rule_one direct-PR t1 fm/t1 external) || fail "external rule one did not render"
  assert_contains "$rule" "Never push to \`origin\`" "external rule one does not forbid the origin push"
  assert_contains "$rule" "never push your \`fm/t1\` branch or any \`fm/\`-prefixed branch to any remote" \
    "external rule one does not forbid the task-prefixed push"
  assert_not_contains "$rule" "push only your" "external rule one still invites a branch push"
  assert_not_contains "$rule" "personal backup remote" "external rule one offers a backup nobody configured"
  printf 'backup\n' > "$EXT_CFG/external-review-backup"
  rule=$(CONFIG=$EXT_CFG fm_ship_rule_one direct-PR t1 fm/t1 external) || fail "external rule one with a backup did not render"
  rm -f "$EXT_CFG/external-review-backup"
  assert_contains "$rule" "\`git push backup HEAD:refs/heads/backup/t1\`" "external rule one does not name the backup copy"
  pass "external rule one forbids origin and task-prefixed pushes and names only the backup copy"
}

test_external_dod_renders_the_adapter() {
  local dod out
  dod=$(CONFIG=$EXT_CFG fm_dod_block direct-PR t1 fm/t1 external) || fail "external DoD did not render"
  assert_contains "$dod" "Delivery contract: mode=direct-PR forge=external" "external DoD lacks its contract line"
  assert_contains "$dod" "done [at=<epoch>]: review {url} uploaded for review" "external DoD lacks the ready grammar"
  assert_contains "$dod" "## Review tool instructions (home configuration)" "external DoD lacks the adapter section"
  assert_contains "$dod" "review-tool upload --draft" "external DoD lacks the adapter body"
  assert_not_contains "$dod" "push your branch and open a PR" "external DoD still asks for a pushed PR"
  out=$(CONFIG="$TMP_ROOT/no-such-config" fm_dod_block direct-PR t1 fm/t1 external 2>&1) \
    && fail "external DoD rendered with no adapter"
  assert_contains "$out" "external-review.md" "the missing-adapter refusal did not name the file"
  pass "external DoD renders the contract, the review grammar, and the adapter, and refuses without one"
}

# A review-tool fixture: a worker copy, its meta recording forge=external, and
# optionally a backup remote. Sets EXT_WT, EXT_REPO, EXT_META.
external_fixture() {  # <name> [backup]
  local name=$1 backup=${2:-}
  EXT_REPO="$TMP_ROOT/$name-repo"
  EXT_WT="$TMP_ROOT/$name-wt"
  fm_git_worktree "$EXT_REPO" "$EXT_WT" "fm/$name"
  git -C "$EXT_WT" commit -q --allow-empty -m 'change only in the copy'
  EXT_META="$TMP_ROOT/$name.meta"
  if [ -n "$backup" ]; then
    fm_write_meta "$EXT_META" kind=ship mode=direct-PR forge=external backup_remote=backup backup_prefix=backup/
  else
    fm_write_meta "$EXT_META" kind=ship mode=direct-PR forge=external
  fi
}

ext_accept() {  # <line>
  CONFIG=$EXT_CFG fm_dod_accept_ship_done ship direct-PR "$EXT_WT" "$EXT_REPO" "$1" "$TMP_ROOT" ext "$EXT_META"
}

test_external_review_done_without_backup_is_accepted_on_the_url() {
  local reason
  external_fixture ext-nobackup
  ext_accept 'done [at=1]: review https://review.example.test/r/123 uploaded for review' \
    || fail "an external review done with HEAD only in the copy was refused with no backup recorded"
  reason=$(ext_accept 'done [at=1]: PR https://github.com/o/r/pull/1') && fail "a PR done on an external project was accepted"
  assert_contains "$reason" "never a PR" "the PR refusal did not point at the review grammar"
  for bad in 'http://review.example.test/r/1' 'https://review.example.test/r/1?x=1' \
    'https://review.example.test/r/1#c' 'https://github.com/o/r/pull/1'; do
    reason=$(ext_accept "done [at=1]: review $bad uploaded for review") && fail "review URL $bad was accepted"
  done
  printf '%s\n' '^https://review\.example\.test/r/[1-9][0-9]*$' > "$EXT_CFG/external-review-url"
  reason=$(ext_accept 'done [at=1]: review https://other.example.test/r/1 uploaded for review') \
    && fail "a review URL outside config/external-review-url was accepted"
  ext_accept 'done [at=1]: review https://review.example.test/r/7 uploaded for review' \
    || fail "a review URL matching config/external-review-url was refused"
  rm -f "$EXT_CFG/external-review-url"
  pass "external review done: accepted on a canonical URL alone without a backup; PR, non-https, query, fragment, forge, and pattern mismatches refused"
}

test_external_review_done_with_backup_needs_the_copy() {
  local reason sha
  external_fixture ext-backup backup
  sha=$(git -C "$EXT_WT" rev-parse HEAD)
  reason=$(ext_accept 'done [at=1]: review https://review.example.test/r/9 uploaded for review') \
    && fail "a backed-up external done was accepted before the copy existed"
  assert_contains "$reason" "not on the backup remote backup" "the backup refusal did not name the remote"
  git -C "$EXT_WT" update-ref refs/remotes/backup/fm/ext-backup "$sha"
  reason=$(ext_accept 'done [at=1]: review https://review.example.test/r/9 uploaded for review') \
    && fail "a copy outside the backup prefix satisfied the backup gate"
  git -C "$EXT_WT" update-ref refs/remotes/backup/backup/ext-backup "$sha"
  ext_accept 'done [at=1]: review https://review.example.test/r/9 uploaded for review' \
    || fail "a backed-up external done was refused once HEAD was on the backup namespace"
  pass "external review done with a backup: refused until HEAD is under refs/remotes/backup/backup/, then accepted"
}

test_external_forge_is_direct_pr_only
test_external_rule_one_forbids_every_task_push
test_external_dod_renders_the_adapter
test_external_review_done_without_backup_is_accepted_on_the_url
test_external_review_done_with_backup_needs_the_copy

test_worker_role_names_skill_and_fallback_file

echo "all fm-dod-lib tests passed"

#!/usr/bin/env bash
# Shared fixtures for the bin/fm-pr-merge.sh suites: tests/fm-pr-merge.test.sh
# and tests/fm-pr-merge-{gates,head,body}.test.sh.
#
# Source this from a pr-merge test file right after tests/lib.sh:
#   # shellcheck source=tests/pr-merge-helpers.sh
#   . "$(dirname "${BASH_SOURCE[0]}")/pr-merge-helpers.sh"
set -u

fm_git_identity fmtest fmtest@example.invalid

PR_MERGE="$ROOT/bin/fm-pr-merge.sh"
TMP_ROOT=$(fm_test_tmproot fm-pr-merge-tests)
# shellcheck disable=SC2034 # read by the sourcing fm-pr-merge*.test.sh files
BASE_PATH=$PATH

# The GitLab fixture. A placeholder host that resolves nowhere, and a namespace
# deeper than one group, because a GitLab project has no owner/repository pair.
MR_HOST=gitlab.example
MR_PATH=group/subgroup/project
MR_PROJECT_URL="https://$MR_HOST/$MR_PATH"
# shellcheck disable=SC2034 # read by the sourcing fm-pr-merge*.test.sh files
MR_URL="$MR_PROJECT_URL/-/merge_requests/7"
MR_HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
# shellcheck disable=SC2034 # read by the sourcing fm-pr-merge*.test.sh files
MR_STALE_HEAD=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

# The Forgejo fixture. A placeholder host that resolves nowhere, exactly two
# path segments (owner/repository, no subgroup nesting), and the plural
# "pulls" route Forgejo/Gitea use.
FJ_HOST=forgejo.example
FJ_OWNER=fixture
FJ_REPO=fixture-repo
FJ_LOGIN=fm-fixture
# shellcheck disable=SC2034 # read by the sourcing fm-pr-merge*.test.sh files
FJ_URL="https://$FJ_HOST/$FJ_OWNER/$FJ_REPO/pulls/9"
FJ_HEAD=cccccccccccccccccccccccccccccccccccccccc
# shellcheck disable=SC2034 # read by the sourcing fm-pr-merge*.test.sh files
FJ_STALE_HEAD=dddddddddddddddddddddddddddddddddddddddd

JQ_BIN=$(command -v jq) || fail "these tests read glab's JSON with the real jq, which was not found"
REAL_MV=$(command -v mv) || fail "these tests need mv to simulate a failed poll publish"

# Build a fresh sandbox for one test case: a state dir with task metadata and a
# directory for its forge-command mocks. Echoes the case directory.
make_case() {
  local name=$1 case_dir fakebin
  case_dir="$TMP_ROOT/$name"
  fakebin="$case_dir/fakebin"
  mkdir -p "$case_dir/state" "$case_dir/home/data" "$case_dir/home/config" "$fakebin"
  fm_git_init_commit "$case_dir/wt"
  git -C "$case_dir/wt" update-ref refs/remotes/origin/main "$(git -C "$case_dir/wt" rev-parse HEAD)"
  fm_test_tasks_toml "$case_dir/home/.tasks.toml"
  printf '%s\n' '## In flight' '' '## Queued' '' '## Done' \
    > "$case_dir/home/data/backlog.md"
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=fm-task-x1" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=ship" \
    "mode=no-mistakes"
  printf '%s\n' \
    'state=MERGED' \
    'merged=true' \
    'queued=false' \
    'base=main' > "$case_dir/github-outcome"
  : > "$case_dir/github-rules"
  # The base branch the forge reports by default: unprotected, with no ruleset
  # rule, so nothing is required unless a case says otherwise.
  write_github_required "$case_dir"
  # The fleet's review classifier, a stand-in reading the case's tier file.
  fm_fake_risk_tier "$fakebin"
  : > "$case_dir/gh.log"
  # The worktree is a git copy whose HEAD is on a remote-tracking ref, as a
  # pushed ship task's is, so fm-pr-check.sh's named-head gate accepts it when
  # the forge supplies no head (GitLab). No project clone exists on disk.
  printf '%s\n' "$case_dir"
}

# The base branch's required checks as GitHub reports them: the classic branch
# protection summary on the branch, and the active ruleset rules for it. Each
# name is given as classic:<context> or ruleset:<context>; with no names the
# branch is unprotected and has no rules. Args: case_dir [kind:name]...
write_github_required() {
  local case_dir=$1 spec contexts='' checks='' rules='' protected=false
  shift
  for spec in "$@"; do
    case "$spec" in
      classic:*)
        protected=true
        contexts="${contexts:+$contexts,}\"${spec#classic:}\""
        checks="${checks:+$checks,}{\"context\":\"${spec#classic:}\",\"app_id\":null}"
        ;;
      ruleset:*)
        rules="${rules:+$rules,}{\"type\":\"required_status_checks\",\"parameters\":{\"required_status_checks\":[{\"context\":\"${spec#ruleset:}\"}]}}"
        ;;
      *) fail "write_github_required: unknown spec '$spec'" ;;
    esac
  done
  printf '{"name":"main","protected":%s,"protection":{"enabled":%s,"required_status_checks":{"enforcement_level":"%s","contexts":[%s],"checks":[%s]}}}\n' \
    "$protected" "$protected" "$([ "$protected" = true ] && echo non_admins || echo off)" "$contexts" "$checks" \
    > "$case_dir/github-branch.json"
  printf '[{"type":"deletion"}%s]\n' "${rules:+,$rules}" > "$case_dir/github-required-rules.json"
}

# Live GitHub JSON for the pre-merge verify, plus gh-axi for the
# post-merge fallback view. Merge itself is `gh pr merge --match-head-commit`.
# Args: case_dir head_sha
write_github_live_json() {
  local case_dir=$1 head=$2
  printf '%s\n' "$head" > "$case_dir/github-head"
  cat > "$case_dir/github-view.json" <<JSON
{"state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefOid":"$head","baseRefName":"main","statusCheckRollup":[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}]}
JSON
}

write_github_red_json() {
  local case_dir=$1 head=$2 name=$3
  printf '%s\n' "$head" > "$case_dir/github-head"
  cat > "$case_dir/github-view.json" <<JSON
{"state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefOid":"$head","baseRefName":"main","statusCheckRollup":[{"__typename":"CheckRun","name":"$name","status":"COMPLETED","conclusion":"FAILURE"}]}
JSON
}

# One CheckRun rollup entry the way GitHub reports it. A conclusion or timestamp
# of "-" is emitted as JSON null. Args: name status conclusion [startedAt]
# [completedAt]
check_run() {
  local name=$1 status=$2 conclusion=$3 started=${4:--} completed=${5:-${4:--}}
  local conclusion_json='null' started_json='null' completed_json='null'
  [ "$conclusion" = - ] || conclusion_json="\"$conclusion\""
  [ "$started" = - ] || started_json="\"$started\""
  [ "$completed" = - ] || completed_json="\"$completed\""
  printf '{"__typename":"CheckRun","name":"%s","status":"%s","conclusion":%s,"startedAt":%s,"completedAt":%s}' \
    "$name" "$status" "$conclusion_json" "$started_json" "$completed_json"
}

assert_logged_gh_merge() {
  local case_dir=$1 number=$2 repo=$3 head line extra=
  shift 3
  head=$(cat "$case_dir/github-head")
  [ "$#" -eq 0 ] || extra=" $*"
  line="pr merge $number --repo $repo --match-head-commit $head$extra"
  grep -qxF "$line" "$case_dir/gh.log" \
    || fail "expected gh merge line: $line"$'\n'"got: $(grep '^pr merge ' "$case_dir/gh.log" || true)"
}

# The pull request's changed files, diff, and comments that
# bin/fm-code-review.sh reads. By default the base branch keeps no
# risk-tiers.toml and an owner's record covers the fixture diff, so the code
# review gate passes as reviewed and every other case is untouched; a case
# that needs an unreviewed pull request writes its own comments.
# Args: case_dir path...
write_github_pr_files() {
  local case_dir=$1
  shift
  printf '%s\n' "$@" | jq -R . | jq -sc 'map({filename: .})' > "$case_dir/github-pr-files.json"
}

# No review record: the pull request's comments are empty.
clear_github_pr_review() {  # <case_dir>
  printf '%s\n' '[]' > "$1/github-pr-comments.json"
}

# One PR comment as GitHub's issue-comments API reports it. Args: author_association body
github_pr_comment() {
  jq -nc --arg a "$1" --arg b "$2" '{author_association: $a, body: $b}'
}

# The diff id bin/fm-code-review.sh computes for this case's fixture diff.
github_pr_diff_id() {
  git patch-id --verbatim < "$1/github-pr-diff" | awk '{ print $1 }'
}

add_gh_mocks() {
  local case_dir=$1 head=$2
  write_github_live_json "$case_dir" "$head"
  write_github_pr_files "$case_dir" bin/tool.sh
  cat > "$case_dir/github-pr-diff" <<'DIFF'
diff --git a/bin/tool.sh b/bin/tool.sh
index 1111111..2222222 100755
--- a/bin/tool.sh
+++ b/bin/tool.sh
@@ -1,2 +1,2 @@
 #!/usr/bin/env bash
-echo old
+echo new
DIFF
  printf '[%s]\n' "$(github_pr_comment OWNER "<!-- fm-code-review v1 diff=$(github_pr_diff_id "$case_dir") head=$head -->")" \
    > "$case_dir/github-pr-comments.json"
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_AXI_LOG"
case "${1:-} ${2:-}" in
  "pr view")
    [ "$#" -eq 5 ] && [ "${4:-}" = --repo ] || exit 2
    printf 'pull_request:\n  number: %s\n  state: %s\n' "$3" "${FM_TEST_GH_MERGE_STATE:-merged}"
    ;;
esac
exit 0
SH
  cat > "$case_dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_LOG"
fixtures=${FM_TEST_GH_VIEW_JSON%/*}
# Apply a --jq filter the way gh does, with the real jq over the fixture.
gh_jq() {
  local prev='' arg filter='.'
  for arg in "${@:2}"; do
    [ "$prev" != --jq ] || filter=$arg
    prev=$arg
  done
  jq -r "$filter" "$1"
}
# Name-status lines from git as GitHub file objects.
revert_files_json() {
  jq -Rsc 'split("\n") | map(select(length > 0) | split("\t")
    | if (.[0] | startswith("R")) then {filename: .[2], previous_filename: .[1]} else {filename: .[1]} end)'
}
revert_api() {
  local endpoint='' arg repo="$fixtures/revert-repo" query a b mb status files commits page per_page
  for arg in "$@"; do
    case "$arg" in repos/*) endpoint=$arg; break ;; esac
  done
  query=${endpoint#*\?}
  [ "$query" != "$endpoint" ] || query=
  endpoint=${endpoint%%\?*}
  if [ ! -d "$repo" ]; then
    case "$endpoint" in
      # The pull request as GitHub's REST API reads it: merged once the case's
      # pr-merged file exists (the merge mock below writes it when the case's
      # outcome says merged), with the commit it merged as (merge-commit), the
      # head it merged at (landed-head, else the live head), and an auto-merge
      # request when pr-auto-merge exists.
      */pulls/*)
        pr_state=open pr_merged=false pr_auto=null
        [ ! -f "$fixtures/pr-merged" ] || { pr_state=closed; pr_merged=true; }
        [ ! -f "$fixtures/pr-auto-merge" ] || pr_auto='{"merge_method":"squash"}'
        printf '{"created_at":"2026-01-01T00:00:00Z","state":"%s","merged":%s,"merge_commit_sha":"%s","head":{"sha":"%s"},"base":{"ref":"%s"},"auto_merge":%s}\n' \
          "$pr_state" "$pr_merged" \
          "$(cat "$fixtures/merge-commit" 2>/dev/null || printf '9999999999999999999999999999999999999999')" \
          "$(cat "$fixtures/landed-head" 2>/dev/null || cat "$fixtures/github-head" 2>/dev/null)" \
          "$(cat "$fixtures/base-ref" 2>/dev/null || printf main)" \
          "$pr_auto"
        ;;
      */compare/*) printf '{"status":"ahead","merge_base_commit":{"sha":"8888888888888888888888888888888888888888"},"base_commit":{"sha":"8888888888888888888888888888888888888888"},"total_commits":0,"commits":[],"files":[]}\n' ;;
      */commits) printf '[]\n' ;;
      */git/trees/*) printf '{"truncated":false,"tree":[]}\n' ;;
      *) printf '{"files":[]}\n' ;;
    esac
    return 0
  fi
  case "$endpoint" in
    */pulls/*)
      jq -nc --arg c "$(cat "$fixtures/revert-created")" --arg m "$(cat "$fixtures/revert-merged" 2>/dev/null)" \
        '{created_at: $c, merge_commit_sha: (if $m == "" then null else $m end)}'
      ;;
    */compare/*)
      a=${endpoint##*/compare/}; b=${a#*...}; a=${a%%...*}
      a=$(git -C "$repo" rev-parse --verify -q "$a^{commit}") || return 1
      b=$(git -C "$repo" rev-parse --verify -q "$b^{commit}") || return 1
      mb=$(git -C "$repo" merge-base "$a" "$b") || return 1
      if [ "$a" = "$b" ]; then status=identical
      elif [ "$mb" = "$a" ]; then status=ahead
      elif [ "$mb" = "$b" ]; then status=behind
      else status=diverged; fi
      # A compare from the capped commit lists GitHub's 300 files at most.
      files=$(git -C "$repo" diff --name-status -M "$mb" "$b" | revert_files_json)
      if [ "$a" = "$(cat "$fixtures/revert-compare-cap" 2>/dev/null)" ]; then
        files=$(jq -nc '[range(300) | {filename: "filler/\(.)"}]')
      fi
      # GitHub lists the commits the head holds and the base does not, oldest
      # first, and pages them when the query names a page.
      commits=$(TZ=UTC git -C "$repo" log --reverse --format='%H%x09%P%x09%ad' --date=format-local:%Y-%m-%dT%H:%M:%SZ "$a..$b" \
        | jq -Rsc 'split("\n") | map(select(length > 0) | split("\t")
          | {sha: .[0], parents: (.[1] | split(" ") | map(select(length > 0) | {sha: .})), commit: {author: {date: .[2]}}})')
      page=$(printf '%s' "$query" | tr '&' '\n' | sed -n 's/^page=//p')
      per_page=$(printf '%s' "$query" | tr '&' '\n' | sed -n 's/^per_page=//p')
      jq -nc --arg s "$status" --arg mb "$mb" --arg base "$a" \
        --argjson files "$files" --argjson commits "$commits" \
        --arg page "$page" --arg per "${per_page:-100}" \
        '{status: $s, merge_base_commit: {sha: $mb}, base_commit: {sha: $base}, files: $files,
          total_commits: ($commits | length),
          commits: (if $page == "" then $commits
            else $commits[(($page | tonumber) - 1) * ($per | tonumber):($page | tonumber) * ($per | tonumber)] end)}'
      ;;
    */commits)
      a=$(printf '%s' "$query" | tr '&' '\n' | sed -n 's/^sha=//p')
      b=$(printf '%s' "$query" | tr '&' '\n' | sed -n 's/^since=//p')
      mb=$(printf '%s' "$query" | tr '&' '\n' | sed -n 's/^per_page=//p')
      git -C "$repo" log ${b:+--since="$b"} -n "${mb:-30}" --format='%H%x09%P%x09%s' "$a" \
        | jq -Rsc 'split("\n") | map(select(length > 0) | split("\t")
          | {sha: .[0], parents: (.[1] | split(" ") | map(select(length > 0) | {sha: .})), commit: {message: .[2]}})'
      ;;
    */git/trees/*)
      git -C "$repo" ls-tree -r "${endpoint##*/git/trees/}" \
        | jq -Rsc '{truncated: false, tree: (split("\n") | map(select(length > 0) | split("\t") as $f
          | ($f[0] | split(" ")) as $m | {path: $f[1], type: $m[1], sha: $m[2]}))}'
      ;;
    */commits/*/pulls)
      if [ -f "$fixtures/stack-pr" ]; then cat "$fixtures/stack-pr"; else printf '[]\n'; fi
      [ ! -f "$fixtures/stack-api-fail" ]
      ;;
    */git/commits/*)
      git -C "$repo" show -s --format='%H %T %P' "${endpoint##*/git/commits/}" \
        | jq -R 'split(" ") | {sha: .[0], tree: {sha: .[1]}, parents: .[2:] | map({sha: .})}'
      ;;
    */commits/*)
      a=${endpoint##*/commits/}
      if git -C "$repo" rev-parse --verify -q "$a^" > /dev/null; then
        git -C "$repo" diff --name-status -M "$a^" "$a" | revert_files_json | jq -c '{files: .}'
      else
        git -C "$repo" diff-tree --root -r --name-status --no-commit-id "$a" | revert_files_json | jq -c '{files: .}'
      fi
      ;;
  esac
}
case "${1:-} ${2:-}" in
  "pr diff")
    [ ! -f "$fixtures/github-pr-diff-fail" ] || exit 1
    cat "$fixtures/github-pr-diff"
    exit 0
    ;;
  "pr view")
    case " $* " in
      *statusCheckRollup*)
        view_json=$FM_TEST_GH_VIEW_JSON
        if [ -f "${FM_TEST_GH_UPDATE_VIEW:-}" ] && [ -f "${FM_TEST_GH_UPDATE_DONE:-}" ]; then
          view_json=$FM_TEST_GH_UPDATE_VIEW
        fi
        if [ -n "${FM_TEST_GH_MERGEABLE_SEQUENCE:-}" ]; then
          call_n=$(( $(cat "$FM_TEST_GH_MERGEABLE_CALLS" 2>/dev/null || echo 0) + 1 ))
          printf '%s\n' "$call_n" > "$FM_TEST_GH_MERGEABLE_CALLS"
          call_m=$(sed -n "${call_n}p" "$FM_TEST_GH_MERGEABLE_SEQUENCE")
          [ -n "$call_m" ] || call_m=$(tail -n1 "$FM_TEST_GH_MERGEABLE_SEQUENCE")
          # An optional second word overrides the first check's conclusion.
          read -r call_m call_c <<< "$call_m"
          call_h=
          view_dir=$(dirname "$FM_TEST_GH_VIEW_JSON")
          if [ -f "$view_dir/github-head-by-call" ]; then
            call_h=$(sed -n "${call_n}p" "$view_dir/github-head-by-call")
          fi
          jq -c --arg m "$call_m" --arg c "${call_c:-}" --arg h "$call_h" \
            '.mergeable = $m | if $h != "" then .headRefOid = $h else . end | if $c != "" then .statusCheckRollup[0].conclusion = $c else . end' \
            "$view_json"
        else
          cat "$view_json"
        fi
        if [ -f "${FM_TEST_GH_UPDATE_VIEW:-}" ] && [ -f "${FM_TEST_GH_UPDATE_DONE:-}" ] \
          && [ -f "${FM_TEST_GH_UPDATE_FINAL_VIEW:-}" ]; then
          cp "$FM_TEST_GH_UPDATE_FINAL_VIEW" "$FM_TEST_GH_UPDATE_VIEW"
        fi
        if [ -f "${FM_TEST_AWAY_RECORD_AFTER_VIEW:-}" ]; then
          if [ -s "${FM_TEST_AWAY_RECORD_AFTER_VIEW}" ]; then
            cp "$FM_TEST_AWAY_RECORD_AFTER_VIEW" "$FM_STATE_OVERRIDE/.afk-contract"
          else
            rm -f "$FM_STATE_OVERRIDE/.afk-contract"
          fi
        fi
        view_dir=$(dirname "$FM_TEST_GH_VIEW_JSON")
        if [ -f "$view_dir/github-head-after-view" ]; then
          cp "$view_dir/github-head-after-view" "$view_dir/github-server-head"
          rm -f "$view_dir/github-head-after-view"
        fi
        exit 0
        ;;
      *" state,mergeStateStatus,headRefOid,baseRefName "*)
        cat "$FM_TEST_GH_VIEW_JSON"
        exit 0
        ;;
      *" --json headRefOid,baseRefName "*)
        jq -r '[.headRefOid,.baseRefName] | @tsv' "$FM_TEST_GH_VIEW_JSON"
        exit 0
        ;;
      *" --json baseRefName "*)
        jq -r .baseRefName "$FM_TEST_GH_VIEW_JSON"
        exit 0
        ;;
      *" headRefName,isCrossRepository "*)
        # The head branch bin/fm-code-review.sh reads, already through its
        # --jq filter; a case with no fixture reads as a task branch.
        cat "$fixtures/github-head-ref" 2>/dev/null || printf 'false\tfm/task-x1\n'
        exit 0
        ;;
      *headRefOid*)
        cat "$FM_TEST_GH_HEAD"
        exit 0
        ;;
      *isDraft*)
        cat "$FM_TEST_GH_VIEW_JSON"
        exit 0
        ;;
      *" --json title,body "*)
        [ -f "${FM_TEST_GH_TEXT_JSON:-}" ] || exit 1
        cat "$FM_TEST_GH_TEXT_JSON"
        exit 0
        ;;
      *" --json body "*)
        # The away Class line's re-read; a fixture body changes under it.
        if [ -f "$fixtures/github-body-before-edit" ]; then
          jq -c --rawfile b "$fixtures/github-body-before-edit" '.body = $b' "$FM_TEST_GH_VIEW_JSON" \
            > "$FM_TEST_GH_VIEW_JSON.tmp" && mv "$FM_TEST_GH_VIEW_JSON.tmp" "$FM_TEST_GH_VIEW_JSON"
          rm -f "$fixtures/github-body-before-edit"
        fi
        jq -c '{body}' "$FM_TEST_GH_VIEW_JSON"
        # After the edit's read-back, someone else removes the line again.
        if [ -f "$fixtures/github-body-reverts" ] && [ -f "$fixtures/github-edited-body" ]; then
          jq -c --rawfile b "$fixtures/github-body-reverts" '.body = $b' "$FM_TEST_GH_VIEW_JSON" \
            > "$FM_TEST_GH_VIEW_JSON.tmp" && mv "$FM_TEST_GH_VIEW_JSON.tmp" "$FM_TEST_GH_VIEW_JSON"
        fi
        exit 0
        ;;
    esac
    ;;
  "pr edit")
    # The away Class line: the new body is kept and becomes the live body,
    # unless a fixture fails the edit or the forge stores something else.
    cat > "$fixtures/github-edited-body"
    [ ! -f "$fixtures/github-edit-fails" ] || exit 1
    stored="$fixtures/github-edited-body"
    [ ! -f "$fixtures/github-edit-stores" ] || stored="$fixtures/github-edit-stores"
    jq -c --rawfile b "$stored" '.body = $b' "$FM_TEST_GH_VIEW_JSON" \
      > "$FM_TEST_GH_VIEW_JSON.tmp" && mv "$FM_TEST_GH_VIEW_JSON.tmp" "$FM_TEST_GH_VIEW_JSON"
    # A workflow the edit started reports at the same head.
    if [ -f "$fixtures/github-check-after-edit" ]; then
      jq -c --arg c "$(cat "$fixtures/github-check-after-edit")" '.statusCheckRollup[0].conclusion = $c' \
        "$FM_TEST_GH_VIEW_JSON" > "$FM_TEST_GH_VIEW_JSON.tmp" && mv "$FM_TEST_GH_VIEW_JSON.tmp" "$FM_TEST_GH_VIEW_JSON"
    fi
    exit 0
    ;;
  "pr comment")
    # The captain-approval comment: its body is kept, and a fixture fails it.
    cat > "$fixtures/github-posted-comment"
    [ ! -f "$fixtures/github-comment-fails" ] || exit 1
    exit 0
    ;;
  "pr merge")
    [ -z "${FM_TEST_GH_MERGE_ARGS:-}" ] || printf '%s\0' "$@" > "$FM_TEST_GH_MERGE_ARGS"
    # A transient refusal: the first merge attempt fails with the forge's own
    # words while the pull request stays open, and the next one lands.
    if [ -f "$fixtures/github-merge-fails-once" ]; then
      cat "$fixtures/github-merge-fails-once"
      rm -f "$fixtures/github-merge-fails-once"
      if [ -s "$fixtures/github-retry-comments" ]; then
        cp "$fixtures/github-retry-comments" "$fixtures/github-pr-comments.json"
      fi
      if [ -s "$fixtures/github-retry-view" ]; then
        cp "$fixtures/github-retry-view" "$FM_TEST_GH_VIEW_JSON"
      fi
      exit 1
    fi
    if [ -f "$fixtures/github-outcome-after-merge" ]; then
      cp "$fixtures/github-outcome-after-merge" "$FM_TEST_GH_OUTCOME"
    fi
    # Whatever this command exits with, GitHub's REST read agrees with the
    # outcome the case gives the GraphQL read.
    # A case's pr-merged-after-merge file makes that read say merged from
    # here on though the GraphQL read does not, as a merge landing between
    # the two reads does.
    if grep -qx 'merged=true' "$FM_TEST_GH_OUTCOME" 2>/dev/null || [ -f "$fixtures/pr-merged-after-merge" ]; then
      : > "$fixtures/pr-merged"
    fi
    if [ -n "${FM_TEST_META_AT_MERGE:-}" ] && [ -f "${FM_STATE_OVERRIDE:-}/task-x1.meta" ]; then
      cat "$FM_STATE_OVERRIDE/task-x1.meta" > "$FM_TEST_META_AT_MERGE"
    fi
    # The forge call runs inside the merge's critical section, so a real
    # away-record change attempted from here is the TOCTOU itself: whatever
    # happens to it happens between the authority read and the merge.
    if [ -x "${FM_TEST_AWAY_MUTATE_AT_MERGE:-}" ]; then
      away_rc=0
      "$FM_TEST_AWAY_MUTATE_AT_MERGE" > "$FM_TEST_AWAY_MUTATE_OUT" 2>&1 || away_rc=$?
      printf '%s\n' "$away_rc" > "$FM_TEST_AWAY_MUTATE_RC"
      "$FM_TEST_ROOT/bin/fm-afk-contract.sh" words \
        > "$FM_TEST_AWAY_WORDS_AT_MERGE" 2>/dev/null \
        || printf 'no-live-record\n' > "$FM_TEST_AWAY_WORDS_AT_MERGE"
    fi
    view_dir=$(dirname "$FM_TEST_GH_VIEW_JSON")
    if [ -f "$view_dir/github-server-head" ]; then
      match=
      prev=
      for arg in "$@"; do
        if [ "$prev" = "--match-head-commit" ]; then
          match=$arg
        fi
        prev=$arg
      done
      if [ -n "$match" ] && [ "$match" != "$(cat "$view_dir/github-server-head")" ]; then
        printf 'error: head out of date\n' >&2
        exit 1
      fi
    fi
    if [ -n "${FM_TEST_GH_MERGE_OUTPUT:-}" ]; then
      printf '%s\n' "$FM_TEST_GH_MERGE_OUTPUT"
    else
      printf 'merged:\n  number: %s\n  status: ok\n' "${3:-}"
    fi
    merge_rc=0
    if [ -f "${FM_TEST_GH_MERGE_RC_FILE:-}" ]; then
      merge_rc=$(cat "$FM_TEST_GH_MERGE_RC_FILE")
    fi
    exit "$merge_rc"
    ;;
  "api graphql")
    if [ -f "${FM_TEST_GH_GRAPHQL_FAIL:-}" ]; then
      echo 'error: could not reach the GitHub API' >&2
      exit 1
    fi
    cat "$FM_TEST_GH_OUTCOME"
    exit 0
    ;;
  api\ *)
    # The code review reads (bin/fm-code-review.sh), then the required-check
    # reads: the branch itself, and its rules read without the merge-queue
    # filter the queue reader below applies.
    case " $* " in
      *" repos/"*"/commits/"*"/status "*)
        # The head's combined status: the review status this case last posted
        # at that head, since GitHub keeps statuses per commit.
        sha=" $* "
        sha=${sha#*/commits/}
        sha=${sha%%/status *}
        state=$(grep -F "/statuses/$sha " "$fixtures/github-statuses.log" 2>/dev/null \
          | sed -n 's/.* state=\([a-z]*\) context=review$/\1/p' | tail -n 1)
        jq -nc --arg s "$state" '{statuses: (if $s == "" then [] else [{context: "review", state: $s}] end)}' \
          > "$fixtures/github-commit-status.json"
        gh_jq "$fixtures/github-commit-status.json" "$@"
        exit $?
        ;;
      *" repos/"*"/statuses/"*)
        # The review commit status (bin/fm-code-review.sh publish): logged,
        # and reported in the live view's rollup as GitHub would report it.
        line=
        for arg in "$@"; do
          case "$arg" in repos/*|state=*|context=*) line="${line:+$line }$arg" ;; esac
        done
        # A case's github-statuses-fail-once names one head whose first post
        # GitHub refuses.
        if [ -f "$fixtures/github-statuses-fail-once" ] \
          && [ "${line%% *}" = "repos/example/repo/statuses/$(cat "$fixtures/github-statuses-fail-once")" ]; then
          rm -f "$fixtures/github-statuses-fail-once"
          echo 'gh: Server Error (HTTP 502)' >&2
          exit 1
        fi
        printf '%s\n' "$line" >> "$fixtures/github-statuses.log"
        state=${line#* state=}
        state=${state%% *}
        sha=${line%% *}
        sha=${sha##*/}
        jq -c --arg s "$(printf '%s' "$state" | tr '[:lower:]' '[:upper:]')" --arg h "$sha" \
          'if .headRefOid != $h then . else
            .statusCheckRollup = ([.statusCheckRollup[] | select(.context != "review")]
            + [{__typename: "StatusContext", context: "review", state: $s}]) end' \
          "$FM_TEST_GH_VIEW_JSON" > "$FM_TEST_GH_VIEW_JSON.tmp" \
          && mv "$FM_TEST_GH_VIEW_JSON.tmp" "$FM_TEST_GH_VIEW_JSON"
        exit 0
        ;;
      *" repos/"*"/pulls/"*"/update-branch "*)
        # Two callers share this endpoint: the fork's automatic behind-base
        # update (gh api -X PUT, driven by the case's after-update fixtures)
        # and upstream's consented --update-branch (gh api --method PUT,
        # driven by FM_TEST_GH_UPDATE_HEAD and the server-head race fixture).
        if [ "${2:-}" = -X ]; then
          # GitHub's merge-style branch update: a refusal answers with the
          # forge's own words; otherwise the pull request moves to the case's
          # updated head, and its diff to the updated diff when the case has one.
          if [ -f "$fixtures/github-update-branch-fail" ]; then
            cat "$fixtures/github-update-branch-fail" >&2
            exit 1
          fi
          if [ -f "$fixtures/github-view-after-update.json" ]; then
            cp "$fixtures/github-view-after-update.json" "$FM_TEST_GH_VIEW_JSON"
            jq -r .headRefOid "$FM_TEST_GH_VIEW_JSON" > "$FM_TEST_GH_HEAD"
          fi
          [ ! -f "$fixtures/github-pr-diff-after-update" ] \
            || cp "$fixtures/github-pr-diff-after-update" "$fixtures/github-pr-diff"
          printf '{"message":"Updating pull request branch."}\n'
          exit 0
        fi
        [ "${2:-}" = --method ] && [ "${3:-}" = PUT ] || exit 2
        expected=
        for arg in "$@"; do
          case "$arg" in expected_head_sha=*) expected=${arg#expected_head_sha=} ;; esac
        done
        [ -n "$expected" ] || exit 2
        server_head="$(dirname "$FM_TEST_GH_VIEW_JSON")/github-server-head"
        current=$(cat "$server_head" 2>/dev/null || cat "$FM_TEST_GH_HEAD")
        if [ "$current" != "$expected" ]; then
          printf 'gh: Head branch was modified. Review and try again. (HTTP 422)\n' >&2
          exit 1
        fi
        cp "$FM_TEST_GH_UPDATE_HEAD" "$FM_TEST_GH_HEAD"
        cp "$FM_TEST_GH_UPDATE_HEAD" "$server_head"
        [ ! -f "$fixtures/github-pr-diff-after-update" ] \
          || cp "$fixtures/github-pr-diff-after-update" "$fixtures/github-pr-diff"
        : > "$FM_TEST_GH_UPDATE_DONE"
        printf '{"message":"Updating pull request branch."}\n'
        exit 0
        ;;
      *" repos/"*"/pulls/"*"/files "*)
        [ ! -f "$fixtures/github-pr-files-fail" ] || exit 1
        gh_jq "$fixtures/github-pr-files.json" "$@"
        exit $?
        ;;
      *" repos/"*"/issues/"*"/comments "*)
        [ ! -f "$fixtures/github-pr-comments-fail" ] || exit 1
        gh_jq "$fixtures/github-pr-comments.json" "$@"
        exit $?
        ;;
      *" repos/"*"/contents/risk-tiers.toml?ref=main "*)
        if [ -d "$fixtures/tier-remote.git" ]; then
          printf 'file\n'
          exit 0
        fi
        echo 'gh: Not Found (HTTP 404)' >&2
        exit 1
        ;;
      *" repos/"*"/contents/"*)
        # The gate self-edit read of the base branch's check.sh
        # (bin/fm-code-review.sh): absent unless the case writes one.
        if [ -f "$fixtures/github-base-check.sh" ]; then
          cat "$fixtures/github-base-check.sh"
          exit 0
        fi
        echo 'gh: Not Found (HTTP 404)' >&2
        exit 1
        ;;
      *" repos/"*"/commits/"*"/check-runs"*)
        case "$*" in
          *"/commits/$(cat "$FM_TEST_GH_HEAD")/check-runs"*) ;;
          *) exit 1 ;;
        esac
        cat "$FM_TEST_GH_RUNS"
        exit $?
        ;;
      *" repos/"*"/actions/runs/"*"/jobs?filter=latest&"*)
        # A passing lint job for every run, and a Full suite job only for the
        # run the fixture names, with the conclusion it names.
        id="$*"
        id=${id##*/actions/runs/}
        id=${id%%/*}
        read -r suite_run suite < "$fixtures/github-suite-job" || exit 1
        [ "$id" = "$suite_run" ] || suite_run=
        jq -nc --arg id "$id" --arg run "$suite_run" --arg c "${suite:-}" --arg h "$(cat "$FM_TEST_GH_HEAD")" \
          '[{name: "Lint 1of8", conclusion: "success"}, (if $run == "" then empty else {name: "Full suite", conclusion: $c} end)]
            | {jobs: map(. + {run_id: ($id | tonumber), head_sha: $h, status: "completed"})}'
        exit 0
        ;;
      *" repos/"*"/actions/runs?head_sha=$(cat "$FM_TEST_GH_HEAD")&"*)
        [ -f "$fixtures/github-workflow-runs.json" ] || exit 1
        cat "$fixtures/github-workflow-runs.json"
        exit 0
        ;;
      *" repos/"*"/compare/"*"&page="*)
        # The upstream-sync read (github_side_merges), paged and with its own
        # failure switch; sync-compare-short loses the newest listed commit.
        [ ! -f "$fixtures/sync-api-fail" ] || exit 1
        revert_api "$@" > "$fixtures/sync-api.json" || exit 1
        if [ -f "$fixtures/sync-compare-short" ]; then
          short=$(jq -c '.commits |= .[:-1]' "$fixtures/sync-api.json") || exit 1
          printf '%s\n' "$short" > "$fixtures/sync-api.json"
        fi
        gh_jq "$fixtures/sync-api.json" "$@"
        exit $?
        ;;
      *" repos/"*"/pulls/"*|*" repos/"*"/compare/"*|*" repos/"*"/commits"*|*" repos/"*"/git/commits/"*|*" repos/"*"/git/trees/"*)
        # The landed-work reads (bin/fm-pr-revert-lib.sh), answered from the
        # case's revert-repo git fixture the way GitHub's REST API would, or
        # with nothing landed when the case keeps none.
        [ ! -f "$fixtures/revert-api-fail" ] || exit 1
        revert_api "$@" > "$fixtures/revert-api.json" || exit 1
        gh_jq "$fixtures/revert-api.json" "$@"
        exit $?
        ;;
      *" repos/"*"/rules/branches/"*merge_queue*) ;;
      *" repos/"*"/rules/branches/"*)
        if [ -f "${FM_TEST_GH_REQUIRED_RULES_FAIL:-}" ]; then
          cat "$FM_TEST_GH_REQUIRED_RULES_FAIL" >&2
          exit 1
        fi
        cat "$FM_TEST_GH_REQUIRED_RULES"
        exit 0
        ;;
      *" repos/"*"/branches/"*)
        if [ -f "$FM_TEST_GH_BRANCH_FAIL-after-update" ] && [ -f "$FM_TEST_GH_UPDATE_DONE" ]; then
          cat "$FM_TEST_GH_BRANCH_FAIL-after-update" >&2
          exit 1
        fi
        if [ -f "${FM_TEST_GH_BRANCH_FAIL:-}" ]; then
          cat "$FM_TEST_GH_BRANCH_FAIL" >&2
          exit 1
        fi
        cat "$FM_TEST_GH_BRANCH"
        exit 0
        ;;
    esac
    if [ -f "${FM_TEST_GH_RULES_FAIL_BODY:-}" ]; then
      cat "$FM_TEST_GH_RULES_FAIL_BODY" >&2
      exit 1
    fi
    if [ -f "${FM_TEST_GH_RULES_FAIL:-}" ]; then
      exit 1
    fi
    cat "$FM_TEST_GH_RULES"
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/gh-axi" "$case_dir/fakebin/gh"
}

# gh mock that fails the merge call but succeeds live verify, so a real merge
# failure is distinguishable from the recording step.
add_gh_mocks_merge_fails() {
  local case_dir=$1
  local head=${2:-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb}
  add_gh_mocks "$case_dir" "$head"
  printf '1\n' > "$case_dir/github-merge-rc"
  printf 'error: pr merge failed\n' > "$case_dir/github-merge-output"
}

# glab mock recording every invocation together with the GITLAB_HOST it was
# given, so a test can prove the instance came from the URL. `mr view` answers
# from the case's JSON payload; marker files in the case dir drive the failure
# modes, so no test has to leak environment into a shared runner.
add_glab_mock() {
  local case_dir=$1
  cat > "$case_dir/fakebin/glab" <<'SH'
#!/usr/bin/env bash
printf 'GITLAB_HOST=%s %s\n' "${GITLAB_HOST-<unset>}" "$*" >> "$FM_TEST_GLAB_LOG"
case_dir=$(dirname "$FM_TEST_GLAB_JSON")
case "${1:-} ${2:-}" in
  "mr view")
    [ ! -e "$case_dir/glab-view-fails" ] || exit 1
    if [ -e "$case_dir/glab-merge-called" ] && [ ! -e "$case_dir/glab-stays-open" ]; then
      cat "$case_dir/mr-post.json"
    else
      cat "$FM_TEST_GLAB_JSON"
      if [ -f "$case_dir/glab-head-after-view" ]; then
        cp "$case_dir/glab-head-after-view" "$case_dir/glab-server-head"
        rm -f "$case_dir/glab-head-after-view"
      fi
    fi
    exit 0
    ;;
  "mr merge")
    if [ -f "$case_dir/glab-server-head" ]; then
      sha=
      prev=
      for arg in "$@"; do
        if [ "$prev" = "--sha" ]; then
          sha=$arg
        fi
        prev=$arg
      done
      if [ -n "$sha" ] && [ "$sha" != "$(cat "$case_dir/glab-server-head")" ]; then
        echo "error: head out of date" >&2
        exit 1
      fi
    fi
    [ ! -e "$case_dir/glab-merge-fails" ] || { echo "error: mr merge failed" >&2 ; exit 1 ; }
    : > "$case_dir/glab-merge-called"
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/glab"
  ln -sf "$JQ_BIN" "$case_dir/fakebin/jq"
}

# write_mr_json <file> [<field>=<value> ...]
# A merge request payload that satisfies every pre-merge condition, with the
# named fields overridden so one case drives exactly one condition. Values are
# written into the JSON as-is, so a value may carry a JSON escape.
write_mr_json() {
  local file=$1 kv key value
  local state=opened detail=mergeable conflicts=false discussions=true
  local head=$MR_HEAD pipeline_sha=$MR_HEAD pipeline_status=success pipeline=present
  local merge_when_pipeline_succeeds=false merge_after=null
  shift
  for kv in "$@"; do
    key=${kv%%=*}
    value=${kv#*=}
    case "$key" in
      state) state=$value ;;
      detail) detail=$value ;;
      conflicts) conflicts=$value ;;
      discussions) discussions=$value ;;
      head) head=$value ;;
      pipeline_sha) pipeline_sha=$value ;;
      pipeline_status) pipeline_status=$value ;;
      pipeline) pipeline=$value ;;
      merge_when_pipeline_succeeds) merge_when_pipeline_succeeds=$value ;;
      merge_after) merge_after=$value ;;
      *) fail "write_mr_json: unknown field '$key'" ;;
    esac
  done
  if [ "$pipeline" = present ]; then
    pipeline=$(printf '{"sha":"%s","status":"%s"}' "$pipeline_sha" "$pipeline_status")
  fi
  printf '{"iid":7,"state":"%s","detailed_merge_status":"%s","has_conflicts":%s,' \
    "$state" "$detail" "$conflicts" > "$file"
  printf '"blocking_discussions_resolved":%s,"sha":"%s","head_pipeline":%s,' \
    "$discussions" "$head" "$pipeline" >> "$file"
  printf '"merge_when_pipeline_succeeds":%s,"merge_after":%s}\n' \
    "$merge_when_pipeline_succeeds" "$merge_after" >> "$file"
}

# tea mock recording every invocation, so a test can prove the login and
# --repo slug used. "login list" answers from a fixture logins file; a plain
# read of /repos/.../pulls/<n> answers from pr.json (or pr-post.json once a
# merge has been recorded, mirroring add_glab_mock's post-merge switch);
# /repos/.../commits/<sha>/status answers its first page from tea-status.json
# and page <n> from tea-status-page<n>.json, an empty page once that file is
# absent, so a case can put a failing context past the first page; a POST to
# .../pulls/<n>/merge is the one path that can actually record a merge. The
# repository read /repos/{owner}/{repo} answers from tea-repo.json, or a
# default_merge_style of merge when that file is absent.
# Verified against a real Forgejo instance that "tea api" reports an
# HTTP-level failure with exit status 0 and the error only in the body
# (docs/forgejo-tea-integration.md), so every branch here exits 0 too - a test
# that wants a merge refused writes tea-merge-fails and expects fm-pr-merge.sh
# to detect it only through the follow-up confirm read, never through this
# mock's own exit status.
add_tea_mock() {
  local case_dir=$1
  cat > "$case_dir/fakebin/tea" <<'SH'
#!/usr/bin/env bash
set -u
log_dir=$(dirname "$FM_TEST_TEA_LOG")
printf '%s\n' "$*" >> "$FM_TEST_TEA_LOG"

if [ "${1:-} ${2:-}" = "login list" ]; then
  cat "$log_dir/tea-logins.json"
  exit 0
fi

[ "${1:-}" = api ] || exit 0
shift
endpoint= do_value= head_commit_id=
while [ $# -gt 0 ]; do
  case "$1" in
    -X) shift 2 ;;
    --login|--repo) shift 2 ;;
    -f)
      case "$2" in
        Do=*) do_value=${2#Do=} ;;
        head_commit_id=*) head_commit_id=${2#head_commit_id=} ;;
      esac
      shift 2
      ;;
    /repos/*) endpoint=$1; shift ;;
    *) shift ;;
  esac
done
case "$endpoint" in
  */status|*/status\?*)
    [ ! -e "$log_dir/tea-status-fails" ] || exit 1
    page=1
    case "$endpoint" in
      *page=*) page=${endpoint##*page=}; page=${page%%&*} ;;
    esac
    if [ "$page" = 1 ]; then
      cat "$log_dir/tea-status.json"
    elif [ -e "$log_dir/tea-status-page$page.json" ]; then
      cat "$log_dir/tea-status-page$page.json"
    else
      printf '{"state":"","total_count":0,"statuses":[]}\n'
    fi
    ;;
  "/repos/{owner}/{repo}")
    [ ! -e "$log_dir/tea-repo-fails" ] || exit 1
    if [ -e "$log_dir/tea-repo.json" ]; then
      cat "$log_dir/tea-repo.json"
    else
      printf '{"default_merge_style":"merge"}\n'
    fi
    ;;
  */merge)
    if [ -e "$log_dir/tea-merge-fails" ]; then
      printf '{"message":"merge failed"}\n'
    elif [ -e "$log_dir/tea-expected-head" ] \
      && [ "$head_commit_id" != "$(cat "$log_dir/tea-expected-head")" ]; then
      printf '{"message":"head out of date"}\n'
    else
      : > "$log_dir/tea-merge-called"
      printf '%s\n' "$do_value" > "$log_dir/tea-merge-do"
      : > "$log_dir/tea-merged"
      printf '{}\n'
    fi
    ;;
  *)
    [ ! -e "$log_dir/tea-view-fails" ] || exit 1
    if [ -e "$log_dir/tea-merged" ] && [ -s "$log_dir/tea-post-merge-view-failures" ]; then
      left=$(cat "$log_dir/tea-post-merge-view-failures")
      if [ "$left" -gt 0 ]; then
        printf '%s\n' "$((left - 1))" > "$log_dir/tea-post-merge-view-failures"
        exit 1
      fi
    fi
    if [ -e "$log_dir/tea-merged" ]; then
      cat "$log_dir/pr-post.json"
    else
      cat "$log_dir/pr.json"
      if [ -f "$log_dir/tea-head-after-view" ]; then
        cp "$log_dir/tea-head-after-view" "$log_dir/tea-expected-head"
        rm -f "$log_dir/tea-head-after-view"
      fi
    fi
    ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/tea"
  ln -sf "$JQ_BIN" "$case_dir/fakebin/jq"
}

# write_forgejo_pr_json <file> [<field>=<value> ...]
# A pull request payload that satisfies every pre-merge condition by default,
# with named fields overridden so one case drives exactly one condition.
write_forgejo_pr_json() {
  local file=$1 kv key value
  local state=open mergeable=true merged=false draft=false head=$FJ_HEAD
  shift
  for kv in "$@"; do
    key=${kv%%=*}
    value=${kv#*=}
    case "$key" in
      state) state=$value ;;
      mergeable) mergeable=$value ;;
      merged) merged=$value ;;
      draft) draft=$value ;;
      head) head=$value ;;
      *) fail "write_forgejo_pr_json: unknown field '$key'" ;;
    esac
  done
  printf '{"state":"%s","mergeable":%s,"merged":%s,"draft":%s,"head":{"sha":"%s"}}\n' \
    "$state" "$mergeable" "$merged" "$draft" "$head" > "$file"
}

# write_forgejo_status_json <file> [state=<value>] [total_count=<n>]
# Defaults to a successful combined status; total_count=0 renders the
# unconfigured-CI shape verified against a real instance (empty state, zero
# count), regardless of any state= override.
write_forgejo_status_json() {
  local file=$1 kv key value
  local state=success total=1
  shift
  for kv in "$@"; do
    key=${kv%%=*}
    value=${kv#*=}
    case "$key" in
      state) state=$value ;;
      total_count) total=$value ;;
      *) fail "write_forgejo_status_json: unknown field '$key'" ;;
    esac
  done
  if [ "$total" = 0 ]; then
    printf '{"state":"","total_count":0,"statuses":[]}\n' > "$file"
  else
    printf '{"state":"%s","total_count":%s,"statuses":[%s]}\n' "$state" "$total" \
      "$(seq "$total" | sed "s/.*/{\"context\":\"ci-&\",\"status\":\"$state\"}/" | paste -sd, -)" \
      > "$file"
  fi
}

# write_tea_logins_json <file> <name> <url> [<name> <url> ...]
# Reproduces the multi-line pretty-printed shape of a real
# `tea login list --output json` (docs/forgejo-tea-integration.md). The login
# match parses it as JSON, so tests/fm-pr-check-security.test.sh pins the
# compact single-line shapes separately.
write_tea_logins_json() {
  local file=$1 name url first=1
  shift
  : > "$file"
  printf '[\n' >> "$file"
  while [ "$#" -gt 0 ]; do
    name=$1
    url=$2
    shift 2
    [ "$first" = 1 ] || printf ',\n' >> "$file"
    first=0
    printf '  {\n    "name": "%s",\n    "url": "%s",\n    "ssh_host": "",\n    "user": "",\n    "default": "false"\n  }' \
      "$name" "$url" >> "$file"
  done
  printf '\n]\n' >> "$file"
}

# make_forgejo_case <name> [<pr-field>=<value> ...]: a case dir with the tea
# mock, a matching login fixture, a pull request payload, and a successful
# combined status. Echoes the case dir.
make_forgejo_case() {
  local name=$1 case_dir
  shift
  case_dir=$(make_case "$name")
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
  add_tea_mock "$case_dir"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/tea.log"
  write_tea_logins_json "$case_dir/tea-logins.json" "$FJ_LOGIN" "https://$FJ_HOST"
  write_forgejo_pr_json "$case_dir/pr.json" "$@"
  write_forgejo_pr_json "$case_dir/pr-post.json" state=closed mergeable=false merged=true head="$FJ_HEAD"
  write_forgejo_status_json "$case_dir/tea-status.json"
  printf '%s\n' "$FJ_HEAD" > "$case_dir/tea-expected-head"
  printf '%s\n' "$case_dir"
}

# make_gitlab_case <name> [<field>=<value> ...]: a case dir with both forge
# mocks and a merge request payload. Echoes the case dir.
make_gitlab_case() {
  local name=$1 case_dir
  shift
  case_dir=$(make_case "$name")
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" cccccccccccccccccccccccccccccccccccccccc
  add_glab_mock "$case_dir"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/glab.log"
  write_mr_json "$case_dir/mr.json" "$@"
  write_mr_json "$case_dir/mr-post.json" state=merged
  printf '%s\n' "$case_dir"
}

# The merge line glab was asked to run, so a test asserts one exact invocation
# rather than a substring of the whole log.
glab_merge_line() {
  grep -F ' mr merge ' "$1" || true
}

run_pr_merge() {
  local case_dir=$1 rc; shift
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_HOME="${FM_TEST_HOME:-$case_dir/home}" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_TEST_GH_AXI_LOG="$case_dir/gh-axi.log" \
  FM_TEST_GH_LOG="$case_dir/gh.log" \
  FM_TEST_GH_OUTCOME="$case_dir/github-outcome" \
  FM_TEST_GH_RULES="$case_dir/github-rules" \
  FM_TEST_GH_VIEW_JSON="$case_dir/github-view.json" \
  FM_TEST_GH_MERGEABLE_SEQUENCE="${FM_TEST_GH_MERGEABLE_SEQUENCE:-}" \
  FM_TEST_GH_MERGEABLE_CALLS="$case_dir/mergeable-calls" \
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY="${FM_PR_GITHUB_MERGEABLE_RETRY_DELAY:-0}" \
  FM_TEST_GH_UPDATE_VIEW="$case_dir/github-view-after-update.json" \
  FM_TEST_GH_UPDATE_FINAL_VIEW="$case_dir/github-view-after-update-final.json" \
  FM_TEST_GH_UPDATE_DONE="$case_dir/github-update-done" \
  FM_TEST_GH_UPDATE_HEAD="$case_dir/github-head-after-update" \
  FM_TEST_GH_HEAD="$case_dir/github-head" \
  FM_TEST_GH_TEXT_JSON="$case_dir/github-text.json" \
  FM_TEST_GH_MERGE_ARGS="$case_dir/github-merge-args" \
  FM_TEST_GH_RUNS="$case_dir/github-runs.json" \
  FM_TEST_GH_MERGE_RC_FILE="$case_dir/github-merge-rc" \
  FM_TEST_GH_MERGE_OUTPUT="$(cat "$case_dir/github-merge-output" 2>/dev/null || true)" \
  FM_TEST_GH_GRAPHQL_FAIL="$case_dir/github-graphql-fail" \
  FM_TEST_GH_RULES_FAIL="$case_dir/github-rules-fail" \
  FM_TEST_GH_RULES_FAIL_BODY="$case_dir/github-rules-fail-body" \
  FM_TEST_GH_BRANCH="$case_dir/github-branch.json" \
  FM_TEST_GH_BRANCH_FAIL="$case_dir/github-branch-fail" \
  FM_TEST_GH_REQUIRED_RULES="$case_dir/github-required-rules.json" \
  FM_TEST_GH_REQUIRED_RULES_FAIL="$case_dir/github-required-rules-fail" \
  FM_TEST_META_AT_MERGE="$case_dir/meta-at-merge" \
  FM_TEST_AWAY_RECORD_AFTER_VIEW="$case_dir/away-record-after-view" \
  FM_TEST_ROOT="$ROOT" \
  FM_TEST_AWAY_MUTATE_AT_MERGE="${FM_TEST_AWAY_MUTATE_AT_MERGE:-}" \
  FM_TEST_AWAY_MUTATE_OUT="$case_dir/away-mutate-output" \
  FM_TEST_AWAY_MUTATE_RC="$case_dir/away-mutate-rc" \
  FM_TEST_AWAY_WORDS_AT_MERGE="$case_dir/away-words-at-merge" \
  FM_TEST_REAL_MV="$REAL_MV" \
  FM_TEST_GLAB_LOG="$case_dir/glab.log" \
  FM_TEST_GLAB_JSON="$case_dir/mr.json" \
  FM_TEST_TEA_LOG="$case_dir/tea.log" \
  FM_RISK_TIER="$case_dir/fakebin/risk-tier" \
  HOME="${FM_TEST_USER_HOME:-$case_dir/user-home}" \
  PATH="$case_dir/fakebin:$PATH" \
    "$PR_MERGE" "$@"
  rc=$?
  if [ "${case_dir##*/}" = unsafe-url-segment ] && [ "$rc" -eq 2 ]; then
    echo 'error: PR URL must match https://github.com/<owner>/<repo>/pull/<number>' >&2
    return 1
  fi
  return "$rc"
}

write_github_outcome() {
  local case_dir=$1 state=$2 merged=$3 queued=$4 base=$5
  printf '%s\n' \
    "state=$state" \
    "merged=$merged" \
    "queued=$queued" \
    "base=$base" > "$case_dir/github-outcome"
}

write_away_record() {
  local case_dir=$1
  shift
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-afk-contract.sh" enter "$@" >/dev/null
}

# tea_merge_line <tea.log> [n]: the nth (default: last) merge invocation logged
# against a .../pulls/<n>/merge endpoint, or empty if none.
tea_merge_line() {
  grep -F '/merge' "$1" 2>/dev/null | tail -1
}

# The PR body's Merge Danger section, set on a forge fixture's live view.
# Args: json_file field body
set_pr_body() {
  local file=$1 field=$2 body=$3
  jq --arg f "$field" --arg b "$body" '.[$f] = $b' "$file" > "$file.tmp" && mv "$file.tmp" "$file"
}

# File task-x1 in the case home's backlog, so a one-way door can hold it.
file_task_x1() {
  printf '%s\n' '## In flight' \
    '- [ ] task-x1 - Ship the sample change (repo: repo) (kind: ship) (since 2026-10-26)' \
    '' '## Queued' '' '## Done' > "$1/home/data/backlog.md"
}

captain_hold() {  # <case_dir> <args...>
  local case_dir=$1
  shift
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-captain-hold.sh" "$@"
}

one_way_body() {
  printf '## Summary\r\n\r\nA migration.\r\n\r\n## Merge Danger\r\n\r\n**Door:** One-way\r\n\r\nDrops a column.\r\n\r\n**Blast Radius:** customer orders\r\n'
}

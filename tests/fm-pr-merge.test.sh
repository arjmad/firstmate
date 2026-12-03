#!/usr/bin/env bash
# Tests for bin/fm-pr-merge.sh: the one path firstmate uses to merge a task's
# PR, which must record pr= and any available pr_head= into the task's meta so
# fm-teardown.sh's landed-check has a PR reference to verify against, even on
# repos with no PR CI where the usual "checks green" fm-pr-check.sh trigger
# never fires.
#
# The test_* functions below name the covered merge, refusal, live-head,
# away-authority, outcome-publication, and recovery behavior directly.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

PR_MERGE="$ROOT/bin/fm-pr-merge.sh"
TMP_ROOT=$(fm_test_tmproot fm-pr-merge-tests)
BASE_PATH=$PATH

# The GitLab fixture. A placeholder host that resolves nowhere, and a namespace
# deeper than one group, because a GitLab project has no owner/repository pair.
MR_HOST=gitlab.example
MR_PATH=group/subgroup/project
MR_PROJECT_URL="https://$MR_HOST/$MR_PATH"
MR_URL="$MR_PROJECT_URL/-/merge_requests/7"
MR_HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
MR_STALE_HEAD=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

# The Forgejo fixture. A placeholder host that resolves nowhere, exactly two
# path segments (owner/repository, no subgroup nesting), and the plural
# "pulls" route Forgejo/Gitea use.
FJ_HOST=forgejo.example
FJ_OWNER=fixture
FJ_REPO=fixture-repo
FJ_LOGIN=fm-fixture
FJ_URL="https://$FJ_HOST/$FJ_OWNER/$FJ_REPO/pulls/9"
FJ_HEAD=cccccccccccccccccccccccccccccccccccccccc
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
# risk-tiers.toml and the one changed file is a record, so the code review
# gate passes as exempt and every other case is untouched.
# Args: case_dir path...
write_github_pr_files() {
  local case_dir=$1
  shift
  printf '%s\n' "$@" | jq -R . | jq -sc 'map({filename: .})' > "$case_dir/github-pr-files.json"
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
  write_github_pr_files "$case_dir" docs/records/2026-10-17.json
  printf '%s\n' '[]' > "$case_dir/github-pr-comments.json"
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
      */pulls/*) printf '{"created_at":"2026-01-01T00:00:00Z","merge_commit_sha":"9999999999999999999999999999999999999999"}\n' ;;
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
      *" state,mergeStateStatus,headRefOid "*)
        cat "$FM_TEST_GH_VIEW_JSON"
        exit 0
        ;;
      *" --json baseRefName "*)
        jq -r .baseRefName "$FM_TEST_GH_VIEW_JSON"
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
      exit 1
    fi
    if [ -f "$fixtures/github-outcome-after-merge" ]; then
      cp "$fixtures/github-outcome-after-merge" "$FM_TEST_GH_OUTCOME"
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
      *" repos/"*"/pulls/"*|*" repos/"*"/compare/"*|*" repos/"*"/commits"*|*" repos/"*"/git/trees/"*)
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

# tea_merge_line <tea.log> [n]: the nth (default: last) merge invocation logged
# against a .../pulls/<n>/merge endpoint, or empty if none.
tea_merge_line() {
  grep -F '/merge' "$1" 2>/dev/null | tail -1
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
  # other task controls are not blocked behind it.
  case_dir=$(make_case behind-lock-released)
  mkdir -p "$case_dir/wt"
  add_behind_case "$case_dir" "$head" "$updated" "$(check_run ci IN_PROGRESS -)"
  cat > "$case_dir/fakebin/sleep" <<SH
#!/usr/bin/env bash
{ [ -e "$case_dir/state/.control-task-x1.lock" ] || [ -L "$case_dir/state/.control-task-x1.lock" ]; } && echo held >> "$case_dir/lock-at-wait" || echo free >> "$case_dir/lock-at-wait"
exit 0
SH
  chmod +x "$case_dir/fakebin/sleep"
  FM_PR_GITHUB_UPDATE_TIMEOUT=1 run_behind_case "$case_dir"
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

test_github_updated_head_other_refusals_stop_waiting
test_github_behind_update_refuses_concurrent_head_change
test_github_zero_exit_queue_required_refuses_with_exact_retry
test_github_closed_unqueued_outcome_omits_retry_flags
test_github_agreeing_queue_rules_keep_retry_guidance
test_github_conflicting_queue_rules_report_ambiguity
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
  assert_no_grep 'pr merge' "$case_dir/gh.log" "gate-enforce: gh pr merge ran"

  { printf '['; github_pr_comment OWNER "<!-- fm-code-review v1 diff=$id head=$head -->
Gate change: tightens the lint job; nothing loosened"; printf ']\n'; } > "$case_dir/github-pr-comments.json"
  run_review_case "$case_dir" 94
  expect_code 0 "$RC" "gate-enforce: a record stating the gate change must merge"
  assert_logged_gh_merge "$case_dir" 94 example/repo --squash
  [ ! -e "$case_dir/state/gate-self-edit-observe.log" ] || fail "gate-enforce: enforce mode wrote the observe log"
  pass "fm-pr-merge logs an observed gate self-edit after it lands and refuses an unstated one in enforce mode"
}

# Gives a case's repository a risk-tiers.toml on main and a pull request head
# in a local remote that the code review's clone fetches, with a stub classifier
# that prints the tier line given; the head is left in tier-head for
# add_gh_mocks. Args: case_dir pr_number tier_line
add_tier_remote() {
  local case_dir=$1 number=$2 work="$1/tier-work"
  git init -q --bare "$case_dir/tier-remote.git"
  git init -q -b main "$work"
  printf 'default = "shared"\n' > "$work/risk-tiers.toml"
  git -C "$work" add -A
  git -C "$work" -c user.name=t -c user.email=t@example.com commit -q -m main
  git -C "$work" push -q "$case_dir/tier-remote.git" HEAD:refs/heads/main "HEAD:refs/pull/$number/head"
  git -C "$work" rev-parse HEAD > "$case_dir/tier-head"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" %q\n' "$3" > "$case_dir/fakebin/risk-tier"
  chmod +x "$case_dir/fakebin/risk-tier"
}

# Runs run_review_case with the case's tier remote and stub classifier.
run_tier_review_case() {
  local case_dir=$1
  FM_RISK_TIER="$case_dir/fakebin/risk-tier" GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0="url.$case_dir/tier-remote.git.insteadOf" \
    GIT_CONFIG_VALUE_0=https://github.com/example/repo.git \
    run_review_case "$@"
}

test_tier_table_decides_whether_a_merge_needs_review() {
  local case_dir
  case_dir=$(make_case review-tinker)
  mkdir -p "$case_dir/wt"
  add_tier_remote "$case_dir" 86 'tinker: every change against origin/main is tinker for thor: hosts/thor/homebrew.nix'
  add_gh_mocks "$case_dir" "$(cat "$case_dir/tier-head")"
  write_github_pr_files "$case_dir" hosts/thor/homebrew.nix
  run_tier_review_case "$case_dir" 86
  expect_code 0 "$RC" "review-tinker: a tinker PR must merge without a review"
  assert_grep 'is tinker under its risk-tiers.toml' "$case_dir/stderr" "review-tinker: the tier exemption was not reported"
  assert_logged_gh_merge "$case_dir" 86 example/repo --squash

  # Under a table the record exemption no longer applies.
  case_dir=$(make_case review-table-shared)
  mkdir -p "$case_dir/wt"
  add_tier_remote "$case_dir" 87 'shared: docs/records/2026-10-17.json matches no rule (default shared)'
  add_gh_mocks "$case_dir" "$(cat "$case_dir/tier-head")"
  run_tier_review_case "$case_dir" 87
  expect_code 1 "$RC" "review-table-shared: a shared PR must be refused without a review"
  assert_grep 'is shared under its risk-tiers.toml' "$case_dir/stderr" "review-table-shared: refusal did not name the tier"
  assert_no_grep 'pr merge' "$case_dir/gh.log" "review-table-shared: gh pr merge ran without a review"
  pass "fm-pr-merge lets the repository's tier table decide which PRs need a review"
}

test_review_state_unreadable_refuses() {
  local case_dir
  case_dir=$(make_case review-unreadable)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" dededededededededededededededededededede
  : > "$case_dir/github-pr-files-fail"
  run_review_case "$case_dir" 93
  expect_code 1 "$RC" "review-unreadable: an unreadable file list must refuse"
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
  expect_code 0 "$RC" "review-waiver-unneeded: an exempt PR must merge"
  assert_grep 'was not needed' "$case_dir/stderr" "review-waiver-unneeded: the unused waiver was not reported"
  [ ! -e "$case_dir/state/code-review-waivers.log" ] || fail "review-waiver-unneeded: an unused waiver was logged"
  case_dir=$(make_case review-waiver-merge-fails)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir" "$head"
  write_github_pr_files "$case_dir" bin/tool.sh
  run_review_case "$case_dir" 98 --waive-review 'merge will fail'
  [ "$RC" -ne 0 ] || fail "review-waiver-merge-fails: a failed merge must fail"
  [ ! -e "$case_dir/state/code-review-waivers.log" ] || fail "review-waiver-merge-fails: a waiver was logged for a merge the forge refused"
  pass "fm-pr-merge --waive-review merges an unreviewed PR and logs only a waiver a landed merge used"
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

test_waive_review_is_attended_github_only_and_well_formed() {
  local case_dir head=abcdabcdabcdabcdabcdabcdabcdabcdabcdabcd
  case_dir=$(make_case review-waiver-away)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  write_github_pr_files "$case_dir" bin/tool.sh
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
test_github_behind_update_requires_opt_in_and_passing_guards
test_github_behind_update_keeps_expected_head_pin
test_github_updated_head_failure_refuses_without_waiting_for_pending
test_github_behind_updates_and_rechecks_before_merge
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
test_app_bound_required_status_context_matches_by_name
test_required_partial_reads_report_all_failures
test_allow_red_refused_on_forgejo
test_allow_missing_refused_on_forgejo
test_code_changing_pr_needs_a_trusted_review_record_for_its_diff
test_gate_self_edit_observe_logs_and_enforce_refuses
test_tier_table_decides_whether_a_merge_needs_review
test_review_state_unreadable_refuses
test_waive_review_merges_once_and_is_logged
test_waive_review_is_attended_github_only_and_well_formed
test_allow_no_pipeline_merges_only_a_null_head_pipeline
test_allow_no_pipeline_is_attended_only_and_gitlab_only
test_two_way_and_missing_door_merge_as_today
test_one_way_door_holds_for_the_captain_until_his_word
test_unreadable_door_is_a_one_way_door_on_every_forge
test_one_way_approved_needs_a_recorded_hold
test_one_way_approval_binds_to_the_head_the_captain_saw
test_unplaceable_hold_leaves_no_approval_record
test_one_way_approved_is_attended_only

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
    clean|sync|sync-long|sync-updated|base-merged|upstream-landed|pulled-update|upstream-merge-only) git -C "$repo" checkout -q -b pr ;;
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
    assert_grep 'merges in no lineage outside main' "$case_dir/stderr" \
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

test_merge_that_undoes_landed_work_is_refused
test_merge_that_keeps_landed_work_verifies_both_sides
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

#!/usr/bin/env bash
# Tests for bin/fm-code-review.sh: the code-changing classifier, the review
# status of a GitHub pull request, and the record that marks one reviewed,
# driven through the public entrypoint against a faked gh that applies its
# --jq filters with the real jq.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CODE_REVIEW="$ROOT/bin/fm-code-review.sh"
TMP_ROOT=$(fm_test_tmproot fm-code-review-tests)
command -v jq >/dev/null 2>&1 || fail "these tests apply gh's --jq filters with the real jq, which was not found"
URL=https://github.com/example/repo/pull/12
HEAD_SHA=1234567890abcdef1234567890abcdef12345678
# The fleet's review classifier, a stand-in reading each case's tier file, so
# no case reads the host's ~/nix; a case sets FM_RISK_TIER to test another.
fm_fake_risk_tier "$TMP_ROOT/classifier"
export FM_RISK_TIER="$TMP_ROOT/classifier/risk-tier"

# A fixture directory holding the PR's files, diff, comments, and head, and a
# fake gh over it. Main keeps no risk-tiers.toml until a case builds a remote
# with make_remote. `gh pr comment` appends an OWNER comment, as the
# authenticated repository owner's comment reads back. Args: name path...
make_case() {
  local name=$1 dir
  shift
  dir="$TMP_ROOT/$name"
  mkdir -p "$dir/fakebin"
  printf '%s\n' "$@" | jq -R . | jq -sc 'map({filename: .})' > "$dir/files.json"
  printf '%s\n' '[]' > "$dir/comments.json"
  printf '%s\n' "$HEAD_SHA" > "$dir/head"
  mkdir -p "$dir/tmp" "$dir/state"
  # The task record of the default head branch fm/change: a Codex worker wrote
  # it, so a review runs the Claude reviewer unless a case says otherwise.
  printf 'harness=codex\nbranch=fm/change\nmodel=gpt-test-sol\n' > "$dir/state/change.meta"
  printf '# Fleet core\n\nCore.\n' > "$dir/core.md"
  cat > "$dir/diff" <<'DIFF'
diff --git a/bin/tool.sh b/bin/tool.sh
index 1111111..2222222 100755
--- a/bin/tool.sh
+++ b/bin/tool.sh
@@ -1,2 +1,2 @@
 #!/usr/bin/env bash
-echo old
+echo new
DIFF
  cat > "$dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_DIR/gh.log"
gh_jq() {
  local prev='' arg filter='.'
  for arg in "${@:2}"; do
    [ "$prev" != --jq ] || filter=$arg
    prev=$arg
  done
  jq -r "$filter" "$1"
}
case "$1 $2" in
  "api --paginate")
    case "$3" in
      repos/example/repo/pulls/12/files)
        [ ! -f "$FM_TEST_DIR/files-fail" ] || exit 1
        gh_jq "$FM_TEST_DIR/files.json" "$@"
        ;;
      repos/example/repo/issues/12/comments) gh_jq "$FM_TEST_DIR/comments.json" "$@" ;;
      *) exit 1 ;;
    esac
    ;;
  "api repos/example/repo/contents/risk-tiers.toml?ref=main")
    if [ -f "$FM_TEST_DIR/table-fail" ]; then
      echo 'gh: Server Error (HTTP 502)' >&2
      exit 1
    fi
    if ! git --git-dir="$FM_TEST_DIR/remote.git" cat-file -e main:risk-tiers.toml 2>/dev/null; then
      echo 'gh: Not Found (HTTP 404)' >&2
      exit 1
    fi
    printf 'file\n'
    ;;
  "api repos/example/repo/contents/"*)
    # A file on the base branch, raw, from the case's base/ directory.
    path=${2#repos/example/repo/contents/}
    ref=${path#*\?ref=}
    path=${path%%\?*}
    [ "$ref" = "$(cat "$FM_TEST_DIR/base-ref" 2>/dev/null || echo main)" ] || { echo 'gh: No commit found for the ref (HTTP 404)' >&2; exit 1; }
    if [ -f "$FM_TEST_DIR/contents-fail" ]; then
      echo 'gh: Server Error (HTTP 502)' >&2
      exit 1
    fi
    [ -f "$FM_TEST_DIR/base/$path" ] || { echo 'gh: Not Found (HTTP 404)' >&2; exit 1; }
    cat "$FM_TEST_DIR/base/$path"
    ;;
  "pr diff")
    case " $* " in
      *" --help "*)
        [ -f "$FM_TEST_DIR/old-gh" ] || printf '      --allow-escape-sequences   Output escape sequences\n'
        exit 0
        ;;
    esac
    if [ -f "$FM_TEST_DIR/old-gh" ]; then
      case " $* " in
        *" --allow-escape-sequences "*) printf 'unknown flag: --allow-escape-sequences\n' >&2; exit 1 ;;
      esac
    fi
    if [ -f "$FM_TEST_DIR/diff-escapes" ]; then
      case " $* " in
        *" --allow-escape-sequences "*) ;;
        *)
          printf 'the diff contains terminal escape sequences; pass --allow-escape-sequences to output it anyway\n' >&2
          exit 1
          ;;
      esac
    fi
    if [ -f "$FM_TEST_DIR/diff-fail" ]; then
      cat "$FM_TEST_DIR/diff-fail" >&2
      exit 1
    fi
    cat "$FM_TEST_DIR/diff"
    if [ -f "$FM_TEST_DIR/move-patch" ]; then
      mv "$FM_TEST_DIR/move-patch" "$FM_TEST_DIR/diff"
    fi
    ;;
  "api repos/example/repo/commits/"*"/status")
    # The head's combined status: the review status this case last posted.
    [ ! -f "$FM_TEST_DIR/commit-status-fail" ] || exit 1
    state=$(sed -n 's/.* state=\([a-z]*\) context=review .*/\1/p' "$FM_TEST_DIR/statuses.log" 2>/dev/null | tail -n 1)
    jq -nc --arg s "$state" '{statuses: (if $s == "" then [] else [{context: "review", state: $s}] end)}' \
      > "$FM_TEST_DIR/commit-status.json"
    gh_jq "$FM_TEST_DIR/commit-status.json" "$@"
    ;;
  "api repos/example/repo/compare/"*"?per_page=1")
    if [ -f "$FM_TEST_DIR/move-late" ]; then
      mv "$FM_TEST_DIR/move-late" "$FM_TEST_DIR/move-target"
    elif [ -f "$FM_TEST_DIR/move-target" ]; then
      mv "$FM_TEST_DIR/move-target" "$FM_TEST_DIR/base-ref"
    fi
    if [ -f "$FM_TEST_DIR/live-merge" ]; then
      cat "$FM_TEST_DIR/live-merge"
    else
      git --git-dir="$FM_TEST_DIR/remote.git" merge-base main refs/pull/12/head
    fi
    ;;
  "api repos/example/repo/compare/"*)
    [ -f "$FM_TEST_DIR/compare.json" ] || exit 1
    gh_jq "$FM_TEST_DIR/compare.json" "$@"
    ;;
  "pr view")
    case " $* " in
      *" headRefOid,baseRefName "*)
        printf '%s\t%s\n' "$(cat "$FM_TEST_DIR/head")" "$(cat "$FM_TEST_DIR/base-ref" 2>/dev/null || echo main)"
        exit 0
        ;;
      *" baseRefName "*)
        cat "$FM_TEST_DIR/base-ref" 2>/dev/null || echo main
        exit 0
        ;;
      *" title,body "*)
        [ ! -f "$FM_TEST_DIR/intent-fail" ] || exit 1
        cat "$FM_TEST_DIR/intent.json" 2>/dev/null || printf '{"title": "Fix the tool", "body": "It printed old."}\n'
        exit 0
        ;;
      *" isDraft "*)
        cat "$FM_TEST_DIR/is-draft" 2>/dev/null || echo true
        exit 0
        ;;
      *" headRefName,isCrossRepository "*)
        # Already through the --jq filter: fork flag, tab, head branch.
        [ ! -f "$FM_TEST_DIR/head-ref-fail" ] || exit 1
        cat "$FM_TEST_DIR/head-ref" 2>/dev/null || printf 'false\tfm/change\n'
        exit 0
        ;;
    esac
    # A heads file, one head per line, is read one line per call: a push
    # landing between two reads.
    if [ -s "$FM_TEST_DIR/heads" ]; then
      sed -n 1p "$FM_TEST_DIR/heads"
      sed 1d "$FM_TEST_DIR/heads" > "$FM_TEST_DIR/heads.next" && mv "$FM_TEST_DIR/heads.next" "$FM_TEST_DIR/heads"
    else
      cat "$FM_TEST_DIR/head"
    fi
    ;;
  "api -X")
    # The review commit status: logged as endpoint and fields, one line.
    case "$3 $4" in
      "POST repos/example/repo/statuses/"*)
        [ ! -f "$FM_TEST_DIR/statuses-fail" ] || exit 1
        shift 3
        line=$1
        shift
        while [ "$#" -gt 0 ]; do
          [ "$1" != -f ] || { line="$line $2"; shift; }
          shift
        done
        printf '%s\n' "$line" >> "$FM_TEST_DIR/statuses.log"
        exit 0
        ;;
    esac
    # An inline review comment: refused (HTTP 422) for a path:line listed in
    # inline-refuse, as GitHub refuses a line outside the diff. A file comment
    # has no line, so path:null refuses a file outside the diff.
    [ "$3 $4" = "POST repos/example/repo/pulls/12/comments" ] || exit 1
    body=$(cat)
    if [ -f "$FM_TEST_DIR/inline-refuse" ] \
      && grep -qxF "$(printf '%s' "$body" | jq -r '.path + ":" + (.line | tostring)')" "$FM_TEST_DIR/inline-refuse"; then
      echo 'gh: Unprocessable Entity (HTTP 422)' >&2
      exit 1
    fi
    [ -f "$FM_TEST_DIR/inline.json" ] || printf '[]\n' > "$FM_TEST_DIR/inline.json"
    jq -c --argjson c "$body" '. + [$c]' "$FM_TEST_DIR/inline.json" \
      > "$FM_TEST_DIR/inline.next" && mv "$FM_TEST_DIR/inline.next" "$FM_TEST_DIR/inline.json"
    ;;
  "pr ready")
    [ ! -f "$FM_TEST_DIR/ready-fail" ] || exit 1
    case " $* " in *" --undo "*) echo true > "$FM_TEST_DIR/is-draft" ;; *) exit 1 ;; esac
    ;;
  "pr comment")
    [ ! -f "$FM_TEST_DIR/comment-fail" ] || exit 1
    body=$(cat)
    case "$body" in
      '<!-- fm-code-review-run '*) [ ! -f "$FM_TEST_DIR/run-fails" ] || exit 1 ;;
      '<!-- fm-code-review v1 '*) [ ! -f "$FM_TEST_DIR/retarget" ] || echo release > "$FM_TEST_DIR/base-ref" ;;
    esac
    jq -c --arg b "$body" '. + [{author_association: "OWNER", body: $b}]' "$FM_TEST_DIR/comments.json" \
      > "$FM_TEST_DIR/comments.next" && mv "$FM_TEST_DIR/comments.next" "$FM_TEST_DIR/comments.json"
    ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$dir/fakebin/gh"
  : > "$dir/gh.log"
  printf '%s\n' "$dir"
}

# Runs the script against a case. Args: dir args...; sets RC, OUT, ERR.
run_case() {
  local dir=$1
  shift
  set +e
  FM_TEST_DIR="$dir" PATH="$dir/fakebin:$PATH" TMPDIR="$dir/tmp" \
    FM_CONFIG_OVERRIDE="$dir/config" \
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$dir/remote.git.insteadOf" \
    GIT_CONFIG_VALUE_0=https://github.com/example/repo.git \
    "$CODE_REVIEW" "$@" > "$dir/out" 2> "$dir/err"
  RC=$?
  set -e
  OUT=$(cat "$dir/out")
  ERR=$(cat "$dir/err")
}

diff_id() {
  git patch-id --verbatim < "$1/diff" | awk '{ print $1 }'
}

# The repository a review's clone fetches: main holds the table at
# $dir/table.toml and bin/tool.sh, and refs/pull/12/head adds one commit that
# writes each listed path. Args: dir path...
make_remote() {
  local dir=$1 work path
  shift
  work="$dir/remote-work"
  git init -q --bare "$dir/remote.git"
  git -C "$dir/remote.git" config uploadpack.allowFilter true
  git init -q -b main "$work"
  mkdir -p "$work/bin"
  printf 'echo old\n' > "$work/bin/tool.sh"
  cp "$dir/table.toml" "$work/risk-tiers.toml"
  git -C "$work" add -A
  git -C "$work" -c user.name=t -c user.email=t@example.com commit -q -m main
  for path in "$@"; do
    mkdir -p "$work/$(dirname "$path")"
    printf 'changed\n' >> "$work/$path"
  done
  git -C "$work" add -A
  git -C "$work" -c user.name=t -c user.email=t@example.com commit -q -m change
  git -C "$work" push -q "$dir/remote.git" HEAD~1:refs/heads/main HEAD:refs/pull/12/head
  git -C "$work" rev-parse HEAD > "$dir/pr-head"
  cp "$dir/pr-head" "$dir/head"
}

# A tier table like the fleet's: Thor is tinker, the gate is shared, and
# everything else, business seed and data included, is business. Args: dir
write_table() {
  cat > "$1/table.toml" <<'TOML'
default = "business"
ignore = ["docs/**", "*.md"]
max_tinker_lines = 400

[[tinker]]
host = "thor"
paths = ["hosts/thor/**"]
readback = "brew list --cask <name> on Thor"

[[shared]]
paths = ["check.sh", "hooks/**"]
TOML
}

# Arjun's 2026-11-10 ruling ("Keep both on everything"): no path exempts a
# pull request, so a records, receipts, data, seed, or Markdown-only one is
# reviewed like any other.
test_status_reviews_every_path() {
  local dir id
  dir=$(make_case status-paths data/x.csv docs/records/a.json docs/receipts/r.pdf seed/products.json README.md)
  id=$(diff_id "$dir")
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "status-paths: a records and Markdown-only PR must need a review"
  [ "$OUT" = "unreviewed: diff $id of $URL is standard tier for review (the test table names it standard), and carries no code review record for it" ] \
    || fail "status-paths: got '$OUT'"
  run_case "$dir" classify docs/records/a.json
  [ "$RC" != 0 ] || fail "status-paths: the classify subcommand should be gone"
  # A link to the script, such as one on PATH, runs it from its own home.
  mkdir -p "$dir/linked/bin"
  ln -s "$CODE_REVIEW" "$dir/linked/fm-code-review.sh"
  ln -s ../fm-code-review.sh "$dir/linked/bin/fm-code-review.sh"
  set +e
  FM_TEST_DIR="$dir" PATH="$dir/fakebin:$PATH" TMPDIR="$dir/tmp" FM_CONFIG_OVERRIDE="$dir/config" \
    "$dir/linked/bin/fm-code-review.sh" status "$URL" > "$dir/out" 2> "$dir/err"
  RC=$?
  set -e
  expect_code 1 "$RC" "status-paths: the script did not run through a chain of links: $(cat "$dir/err")"
  pass "fm-code-review status reviews a records, data, seed, or Markdown-only pull request too"
}

test_status_reads_unreviewed_and_reviewed() {
  local dir id
  dir=$(make_case status-unreviewed bin/tool.sh)
  id=$(diff_id "$dir")
  jq -nc --arg b "<!-- fm-code-review v1 diff=$id head=$HEAD_SHA -->" \
    '[{author_association: "CONTRIBUTOR", body: $b}, {author_association: "OWNER", body: ("quoted " + $b)}]' \
    > "$dir/comments.json"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "status-unreviewed: an untrusted or inexact record must not count"
  [ "$OUT" = "unreviewed: diff $id of $URL is standard tier for review (the test table names it standard), and carries no code review record for it" ] \
    || fail "status-unreviewed: got '$OUT'"

  jq -nc --arg b "note above
<!-- fm-code-review v1 diff=$id head=$HEAD_SHA -->
Code review done." '[{author_association: "MEMBER", body: $b}]' > "$dir/comments.json"
  run_case "$dir" status "$URL"
  expect_code 0 "$RC" "status-reviewed: a member's record for this diff should count"
  [ "$OUT" = "reviewed: diff $id of $URL carries a code review record" ] || fail "status-reviewed: got '$OUT'"

  # A rebase moves line numbers and the index line but leaves the change alone.
  sed -e 's/^@@ -1,2 +1,2 @@$/@@ -40,2 +40,2 @@/' -e 's/^index .*/index 3333333..4444444 100755/' \
    "$dir/diff" > "$dir/diff.next" && mv "$dir/diff.next" "$dir/diff"
  run_case "$dir" status "$URL"
  expect_code 0 "$RC" "status-rebased: a rebase that keeps the change should keep the record"
  sed 's/^+echo new$/+  echo new/' "$dir/diff" > "$dir/diff.next" && mv "$dir/diff.next" "$dir/diff"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "status-reindented: an indentation-only change needs a new review"
  sed 's/^+  echo new$/+echo newer/' "$dir/diff" > "$dir/diff.next" && mv "$dir/diff.next" "$dir/diff"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "status-changed: a changed diff needs a new review"

  # A record whose comment GitHub stored with CRLF line endings still counts.
  id=$(diff_id "$dir")
  jq -nc --arg b "$(printf '<!-- fm-code-review v1 diff=%s head=%s -->\r\nReviewed.\r' "$id" "$HEAD_SHA")" \
    '[{author_association: "OWNER", body: $b}]' > "$dir/comments.json"
  run_case "$dir" status "$URL"
  expect_code 0 "$RC" "status-crlf: a CRLF record should count"
  pass "fm-code-review status reads unreviewed and reviewed by trusted record and diff"
}

test_status_handles_github_limits() {
  local dir
  # GitHub will not serve a very large PR's diff, so the head commit keys it,
  # while any other failed diff read leaves the state unreadable.
  dir=$(make_case status-no-diff bin/tool.sh)
  printf 'could not find pull request diff: HTTP 401: Bad credentials\n' > "$dir/diff-fail"
  run_case "$dir" status "$URL"
  expect_code 2 "$RC" "status-diff-error: a transient diff failure must read as unreadable"
  printf 'could not find pull request diff: HTTP 406: Sorry, the diff exceeded the maximum number of files (300).\n' > "$dir/diff-fail"
  jq -nc --arg b "<!-- fm-code-review v1 diff=$HEAD_SHA head=$HEAD_SHA -->" \
    '[{author_association: "OWNER", body: $b}]' > "$dir/comments.json"
  run_case "$dir" status "$URL"
  expect_code 0 "$RC" "status-no-diff: a head-keyed record should count when the diff is unavailable"
  printf '%s\n' 9999999999999999999999999999999999999999 > "$dir/head"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "status-no-diff: a new head needs a new review when the diff is unavailable"

  # gh refuses a diff holding terminal escape sequences unless told to print
  # it; the fingerprint must still come from that diff, not read unreadable.
  dir=$(make_case status-escapes bin/tool.sh)
  : > "$dir/diff-escapes"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "status-escapes: a diff with escape sequences must still be fingerprinted"
  assert_contains "$(cat "$dir/gh.log")" "--allow-escape-sequences" "status-escapes: the diff was not read with the flag"
  run_case "$dir" record "$URL"
  expect_code 0 "$RC" "status-escapes: a diff with escape sequences must still be recordable"
  run_case "$dir" status "$URL"
  expect_code 0 "$RC" "status-escapes: the recorded diff must then read reviewed"

  # A gh too old to know the flag is never passed it.
  dir=$(make_case status-old-gh bin/tool.sh)
  : > "$dir/old-gh"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "status-old-gh: an older gh must still fingerprint an ordinary diff"
  pass "fm-code-review status keys an unservable diff by head and reads a diff gh calls unsafe to print on any gh"
}

test_status_refuses_non_github_urls() {
  local dir
  dir=$(make_case status-non-github bin/tool.sh)
  run_case "$dir" status https://gitlab.example/group/project/-/merge_requests/7
  expect_code 2 "$RC" "status-gitlab: a GitLab URL is not reviewable here"
  run_case "$dir" status
  expect_code 2 "$RC" "status-usage: a missing URL is a usage error"
  pass "fm-code-review status refuses non-GitHub URLs and a missing URL"
}

test_args_carry_the_merge_gate_focus() {
  local dir
  dir=$(make_case args bin/tool.sh)
  run_case "$dir" args "$URL"
  expect_code 0 "$RC" "args: a GitHub PR URL should print the review arguments"
  [ "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" = 1 ] || fail "args: the arguments must be one line, got: $OUT"
  case "$OUT" in
    "medium --comment $URL Merge-gate focus for this review: "*) ;;
    *) fail "args: the arguments do not start with the level, --comment, the PR URL, and the focus: $OUT" ;;
  esac
  assert_contains "$OUT" 'run gh pr view 12 --repo github.com/example/repo --json title,body' "args: the focus does not name this PR's description"
  assert_contains "$OUT" "never that line's position in the diff text" "args: the focus does not ask for file line numbers"
  assert_contains "$OUT" 'a finding is blocking only when at least one of these holds' "args: the focus does not carry the blocking bar"
  [ "$(grep -v -e ' --json baseRefName ' -e '^api repos/example/repo/contents/REVIEW.md?ref=main ' "$dir/gh.log")" = '' ] \
    || fail "args: printing the arguments may only read the base branch's REVIEW.md: $(cat "$dir/gh.log")"
  run_case "$dir" args https://gitlab.example/group/project/-/merge_requests/7
  expect_code 2 "$RC" "args-gitlab: a GitLab URL gets no review arguments"
  run_case "$dir" args
  expect_code 2 "$RC" "args-usage: a missing URL is a usage error"
  pass "fm-code-review args prints the one-line review arguments with the merge-gate focus"
}

# A fake claude in the case's fakebin: logs each argument on its own line and
# the directory it ran in, checks out a branch there as the skill may, and
# prints claude-out with @PWD@ replaced by that directory, exiting claude-rc.
# The caller's work repository sits on branch ship; the review's throwaway
# clone fetches from remote.git, which make_remote may already have built.
# Args: dir
make_claude() {
  local work
  cat > "$1/fakebin/claude" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$FM_TEST_DIR/claude.log"
cat > "$FM_TEST_DIR/claude.prompt"
pwd -P > "$FM_TEST_DIR/claude.pwd"
git checkout -q -b reviewer-checkout 2>/dev/null || true
sed "s|@PWD@|$(pwd -P)|g" "$FM_TEST_DIR/claude-out"
exit "$(cat "$FM_TEST_DIR/claude-rc" 2>/dev/null || echo 0)"
SH
  chmod +x "$1/fakebin/claude"
  git init -q -b ship "$1/work"
  git -C "$1/work" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m ship
  if [ ! -d "$1/remote.git" ]; then
    work="$1/remote-work"
    git init -q --bare "$1/remote.git"
    git -C "$1/remote.git" config uploadpack.allowFilter true
    git init -q -b main "$work"
    mkdir -p "$work/bin"
    printf 'echo old\n' > "$work/bin/tool.sh"
    git -C "$work" add -A
    git -C "$work" -c user.name=t -c user.email=t@example.com commit -q -m main
    printf 'echo new\n' > "$work/bin/tool.sh"
    git -C "$work" -c user.name=t -c user.email=t@example.com commit -q -am change
    # Two base branches, since a case may name release as the PR's base.
    git -C "$work" push -q "$1/remote.git" HEAD~1:refs/heads/main HEAD~1:refs/heads/release HEAD:refs/pull/12/head
  fi
  # The API's head is the pull request ref the clone fetches.
  git --git-dir="$1/remote.git" rev-parse refs/pull/12/head > "$1/head"
}

# Runs `review` from the case's work repository, as a worker runs it from its
# worktree. Args: dir args...; sets RC, OUT, ERR.
run_review() {
  local dir=$1
  shift
  set +e
  (cd "$dir/work" && FM_TEST_DIR="$dir" PATH="$dir/fakebin:$PATH" TMPDIR="${CASE_TMPDIR:-$dir/tmp}" \
    FM_STATE_OVERRIDE="$dir/state" FM_REVIEW_CORE="$dir/core.md" FLEET_MODE_TABLE="$dir/fleet-mode.json" \
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$dir/remote.git.insteadOf" \
    GIT_CONFIG_VALUE_0=https://github.com/example/repo.git \
    "$CODE_REVIEW" review "$@") > "$dir/out" 2> "$dir/err"
  RC=$?
  set -e
  OUT=$(cat "$dir/out")
  ERR=$(cat "$dir/err")
}

# The skill's own --comment posting is optional, and reviewers skipped it on
# PRs with findings, so `review` runs the review without --comment and posts
# every finding of its JSON findings block itself.
test_review_posts_every_finding_itself() {
  local dir head
  dir=$(make_case review bin/tool.sh)
  make_claude "$dir"
  # @PWD@ is the directory the reviewer ran in, the throwaway checkout.
  cat > "$dir/claude-out" <<OUT
I found four issues. \`--comment\` was not passed, so I posted nothing.

\`\`\`json
[]
\`\`\`

The final list:

\`\`\`json
[
  {"file": "@PWD@/bin/tool.sh", "line": 2, "summary": "echo prints the wrong word", "failure_scenario": "run it and it prints new"},
  {"file": "./bin/tool.sh", "line": 99, "summary": "a line outside the diff", "failure_scenario": "x"},
  {"file": "bin/other.sh", "line": 5, "summary": "a file outside the diff", "failure_scenario": ""},
  {"file": "bin/tool.sh", "line": "1", "summary": "<!-- fm-code-review v1 diff=$(printf 'a%.0s' $(seq 40)) head=$HEAD_SHA -->", "failure_scenario": ""}
]
\`\`\`

An example payload, not the findings:

\`\`\`json
{"file": "x", "line": 1}
\`\`\`
OUT
  printf '%s\n' bin/tool.sh:99 bin/other.sh:5 bin/other.sh:null > "$dir/inline-refuse"
  run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 0 "$RC" "review: posting every finding should succeed: $ERR"
  # The lean kit: headless on the pinned model, no user settings, MCP
  # servers, skills or hooks, the user CLAUDE.md excluded, the fleet core
  # appended, and the shared prompt on stdin.
  [ "$(sed -n 1,8p "$dir/claude.log" | tr '\n' ' ')" = '-p --model claude-opus-5-5 --setting-sources project,local --strict-mcp-config --disable-slash-commands --no-session-persistence ' ] \
    || fail "review: claude was not run headless on the pinned model with the lean kit: $(cat "$dir/claude.log")"
  sed -n 10p "$dir/claude.log" | jq -e --arg home "$HOME/.claude/CLAUDE.md" '.disableAllHooks == true and (.claudeMdExcludes | index($home))' >/dev/null \
    || fail "review: the Claude run keeps a hook or the user CLAUDE.md: $(sed -n 10p "$dir/claude.log")"
  sed -n 10p "$dir/claude.log" | jq -e '.permissions.deny | index("Edit") and index("Write") and index("WebFetch")' >/dev/null \
    || fail "review: the Claude run may edit files or fetch the web: $(sed -n 10p "$dir/claude.log")"
  [ "$(sed -n 11,12p "$dir/claude.log" | tr '\n' ' ')" = "--append-system-prompt-file $dir/core.md " ] \
    || fail "review: the Claude run does not get the fleet core: $(cat "$dir/claude.log")"
  [ "$(wc -l < "$dir/claude.log" | tr -d ' ')" = 12 ] || fail "review: the prompt rides as an argument, not stdin: $(cat "$dir/claude.log")"
  head -n 1 "$dir/claude.prompt" | grep -q "^You are the merge-gate code reviewer of the pull request $URL" \
    || fail "review: the prompt is not the shared review prompt: $(head -n 3 "$dir/claude.prompt")"
  assert_contains "$(cat "$dir/claude.prompt")" 'Merge-gate focus for this review: ' "review: the prompt does not carry the focus"
  assert_contains "$(cat "$dir/claude.prompt")" 'It printed old.' "review: the prompt does not quote the pull request's description"
  assert_contains "$(cat "$dir/claude.prompt")" '+echo new' "review: the prompt does not quote the change"
  assert_contains "$(cat "$dir/claude.prompt")" 'never another checkout under ~/code or ~/nix' "review: the prompt does not keep the reviewer in its clone"
  ! grep -q -- '--comment\|/code-review' "$dir/claude.log" || fail "review: the reviewer was asked to post, so findings could post twice"
  assert_contains "$OUT" "its author is codex (from firstmate task record change (harness=codex model=gpt-test-sol)); reviewer: claude" \
    "review: the review does not say which author family it read and where from"
  assert_contains "$OUT" 'I found four issues.' "review: the review output was not printed"
  assert_contains "$OUT" "posted: 2 inline, 1 file and 1 general comments for 4 findings on $URL" "review: the posted line is wrong (a later non-array block must not hide the findings)"
  assert_contains "$ERR" 'GitHub refused the inline comment at bin/tool.sh:99, so it is posted as a comment on the file: gh: Unprocessable Entity (HTTP 422)' \
    "review: an inline refusal fell back without saying why"
  assert_contains "$ERR" 'GitHub refused the comment on the file bin/other.sh, so it is posted as a general comment: gh: Unprocessable Entity (HTTP 422)' \
    "review: a file refusal fell back without saying why"
  head=$(cat "$dir/head")
  [ "$(jq -r '[.[] | select(.subject_type != "file") | .path + ":" + (.line | tostring) + ":" + .side + ":" + .commit_id] | join(" ")' "$dir/inline.json")" \
    = "bin/tool.sh:2:RIGHT:$head bin/tool.sh:1:RIGHT:$head" ] \
    || fail "review: inline comments are not on the repository paths at the head: $(cat "$dir/inline.json")"
  jq -r '.[0].body' "$dir/inline.json" | grep -qx 'Failure scenario: run it and it prints new' \
    || fail "review: the inline body does not carry the failure scenario"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  jq -r '.[0].body' "$dir/inline.json" | grep -qx '\*\*Claude `claude-opus-5-5`\*\*: echo prints the wrong word' \
    || fail "review: the inline body does not name its reviewer: $(jq -r '.[0].body' "$dir/inline.json")"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  jq -r --arg head "$head" '.[] | select(.subject_type == "file" and .path == "bin/tool.sh" and .commit_id == $head) | .body' "$dir/inline.json" \
    | grep -q '^`bin/tool.sh:99`: \*\*Claude `claude-opus-5-5`\*\*: a line outside the diff' \
    || fail "review: a refused inline finding did not fall back to a comment on its file naming the line"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  jq -r '.[0].body' "$dir/comments.json" | grep -q '^`bin/other.sh:5`: \*\*Claude `claude-opus-5-5`\*\*: a file outside the diff' \
    || fail "review: a refused file finding did not fall back to a general comment naming its file and line"
  ! jq -r '.[] | select(.body | startswith("<!-- fm-code-review-run v1 ") | not) | .body' "$dir/inline.json" "$dir/comments.json" | grep -q '<!--' \
    || fail "review: a finding's text kept a marker opener"
  # One run comment, after the findings, names the reviewer and what it read.
  [ "$(jq -r '[.[] | select(.body | startswith("<!-- fm-code-review-run v1 "))] | length' "$dir/comments.json")" = 1 ] \
    || fail "review: the review did not post exactly one run comment: $(cat "$dir/comments.json")"
  jq -r '.[-1].body' "$dir/comments.json" | sed -n 1p \
    | grep -qx "<!-- fm-code-review-run v1 run=[0-9-]* reviewer=claude model=claude-opus-5-5 head=$head findings=4 author=codex tier=standard -->" \
    || fail "review: the run comment marker is wrong: $(jq -r '.[-1].body' "$dir/comments.json")"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "review: a posted finding must not read as a review record"
  pass "fm-code-review review runs the review without --comment and posts every finding itself"
}

# The skill may check the pull request out where it runs, so `review` runs it
# in a throwaway clone at the base branch and removes that clone on success and
# failure alike; the caller's checkout keeps its branch and HEAD.
# shellcheck disable=SC2016  # the backticks are Markdown fences, not expansion
test_review_runs_in_a_throwaway_checkout() {
  local dir head rc_file reviewed main
  for rc_file in 0 3; do
    dir=$(make_case "review-throwaway-$rc_file" bin/tool.sh)
    make_claude "$dir"
    printf 'No defects.\n\n```json\n[]\n```\n' > "$dir/claude-out"
    printf '%s\n' "$rc_file" > "$dir/claude-rc"
    head=$(git -C "$dir/work" rev-parse HEAD)
    run_review "$dir" "$URL" --model claude-opus-5-5
    [ "$rc_file" = 0 ] && expect_code 0 "$RC" "review-throwaway: the review should succeed: $ERR"
    [ "$rc_file" = 3 ] && expect_code 1 "$RC" "review-throwaway: a failed review run must fail"
    reviewed=$(cat "$dir/claude.pwd")
    [ "$reviewed" != "$(cd "$dir/work" && pwd -P)" ] || fail "review-throwaway: the review ran in the caller's checkout"
    case "$reviewed" in "$(cd "$dir/tmp" && pwd -P)"/fm-code-review-run.*/fm-code-review-checkout.*) ;; *) fail "review-throwaway: the review ran outside a throwaway checkout in its run's directory: $reviewed" ;; esac
    [ ! -e "$reviewed" ] || fail "review-throwaway: the throwaway checkout was left behind (claude rc $rc_file)"
    [ "$(git -C "$dir/work" symbolic-ref --short HEAD)" = ship ] || fail "review-throwaway: the caller's checkout left its branch"
    [ "$(git -C "$dir/work" rev-parse HEAD)" = "$head" ] || fail "review-throwaway: the caller's HEAD moved"
  done
  # A caller inside a git hook has GIT_DIR and GIT_WORK_TREE set; the review
  # still runs in its own clone and leaves the caller's checkout alone.
  dir=$(make_case review-throwaway-gitdir bin/tool.sh)
  make_claude "$dir"
  printf 'No defects.\n\n```json\n[]\n```\n' > "$dir/claude-out"
  head=$(git -C "$dir/work" rev-parse HEAD)
  GIT_DIR="$dir/work/.git" GIT_WORK_TREE="$dir/work" run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 0 "$RC" "review-throwaway-gitdir: the review should succeed: $ERR"
  [ "$(git -C "$dir/work" symbolic-ref --short HEAD)" = ship ] || fail "review-throwaway-gitdir: an inherited GIT_DIR moved the caller's branch"
  [ "$(git -C "$dir/work" rev-parse HEAD)" = "$head" ] || fail "review-throwaway-gitdir: the caller's HEAD moved"
  # A TMPDIR reached through a symlink, as on macOS: the reviewer reports the
  # physical clone path, and the finding still posts inline at its repo path.
  dir=$(make_case review-throwaway-symlink bin/tool.sh)
  make_claude "$dir"
  ln -s "$dir/tmp" "$dir/tmplink"
  printf '```json\n[{"file": "@PWD@/bin/tool.sh", "line": 2, "summary": "wrong word", "failure_scenario": "it prints new"}]\n```\n' > "$dir/claude-out"
  CASE_TMPDIR="$dir/tmplink" run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 0 "$RC" "review-throwaway-symlink: the review should succeed: $ERR"
  assert_contains "$OUT" "posted: 1 inline, 0 file and 0 general comments for 1 findings on $URL" \
    "review-throwaway-symlink: a finding under a symlinked TMPDIR did not post inline: $OUT $ERR"
  [ "$(jq -r '.[0].path' "$dir/inline.json")" = bin/tool.sh ] \
    || fail "review-throwaway-symlink: the inline finding kept the clone path: $(cat "$dir/inline.json")"
  # The checkout started at the base branch, with the pull request head beside it.
  dir=$(make_case review-throwaway-base bin/tool.sh)
  make_claude "$dir"
  cat > "$dir/fakebin/claude" <<'SH'
#!/usr/bin/env bash
git rev-parse HEAD > "$FM_TEST_DIR/claude.head"
git rev-parse refs/remotes/origin/pr/12 > "$FM_TEST_DIR/claude.pr"
printf 'No defects.\n\n```json\n[]\n```\n'
SH
  run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 0 "$RC" "review-throwaway-base: the review should succeed: $ERR"
  main=$(git --git-dir="$dir/remote.git" rev-parse main)
  [ "$(cat "$dir/claude.head")" = "$main" ] || fail "review-throwaway-base: the review did not start at the base branch"
  [ "$(cat "$dir/claude.pr")" = "$(git --git-dir="$dir/remote.git" rev-parse refs/pull/12/head)" ] \
    || fail "review-throwaway-base: the pull request head was not fetched beside the base"
  rm -rf "$dir/remote.git"
  run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 1 "$RC" "review-throwaway-base: an unreachable remote must fail rather than review in place"
  assert_contains "$ERR" 'could not make a throwaway checkout' "review-throwaway-base: the error did not say why"
  [ -z "$(find "$dir/tmp" -mindepth 1 -maxdepth 1)" ] || fail "review-throwaway-base: a failed clone was left behind: $(find "$dir/tmp" -mindepth 1 -maxdepth 1)"
  pass "fm-code-review review runs in a throwaway checkout at the base branch and leaves the caller's checkout alone"
}

# shellcheck disable=SC2016  # the backticks are Markdown fences, not expansion
test_review_fails_closed() {
  local dir
  dir=$(make_case review-empty bin/tool.sh)
  make_claude "$dir"
  printf 'No defects.\n\n```json\n[]\n```\n' > "$dir/claude-out"
  run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 0 "$RC" "review-empty: a review with no findings should succeed"
  assert_contains "$OUT" 'posted: 0 inline, 0 file and 0 general comments for 0 findings' "review-empty: wrong posted line"
  [ ! -e "$dir/inline.json" ] && [ "$(jq length "$dir/comments.json")" = 1 ] || fail "review-empty: something but the run comment was posted"
  jq -r '.[0].body' "$dir/comments.json" | grep -q 'findings=0 author=codex tier=standard -->' \
    || fail "review-empty: a clean review did not post its run comment: $(cat "$dir/comments.json")"

  dir=$(make_case review-no-block bin/tool.sh)
  make_claude "$dir"
  printf 'I could not finish the review.\n' > "$dir/claude-out"
  run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 1 "$RC" "review-no-block: a review with no findings block must fail"
  assert_contains "$ERR" 'printed no JSON findings block' "review-no-block: the error did not say why"

  dir=$(make_case review-claude-fails bin/tool.sh)
  make_claude "$dir"
  printf 'No defects.\n\n```json\n[]\n```\n' > "$dir/claude-out"
  printf '3\n' > "$dir/claude-rc"
  run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 1 "$RC" "review-claude-fails: a failed review run must fail"
  assert_contains "$ERR" 'exited 3' "review-claude-fails: the error did not name the exit"

  dir=$(make_case review-post-fails bin/tool.sh)
  make_claude "$dir"
  printf '```json\n[{"file": "bin/tool.sh", "summary": "no line"}]\n```\n' > "$dir/claude-out"
  : > "$dir/comment-fail"
  run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 1 "$RC" "review-post-fails: a finding that cannot be posted must fail the run"
  assert_contains "$ERR" 'could not post the finding at bin/tool.sh:?' "review-post-fails: the error did not name the finding"

  dir=$(make_case review-usage bin/tool.sh)
  make_claude "$dir"
  run_review "$dir" "$URL" --model
  expect_code 2 "$RC" "review-usage: --model without a model is a usage error"
  run_review "$dir" https://gitlab.example/group/project/-/merge_requests/7 --model claude-opus-5-5
  expect_code 2 "$RC" "review-gitlab: a GitLab URL gets no review"
  [ ! -e "$dir/claude.log" ] || fail "review-usage: a refused review still ran claude"

  dir=$(make_case review-default-model bin/tool.sh)
  make_claude "$dir"
  printf '```json\n[]\n```\n' > "$dir/claude-out"
  mkdir -p "$dir/config"
  echo claude-pinned-model > "$dir/config/code-review-model"
  FM_CONFIG_OVERRIDE="$dir/config" run_review "$dir" "$URL"
  expect_code 0 "$RC" "review-default-model: a review without --model runs: $ERR"
  [ "$(sed -n 2,3p "$dir/claude.log" | tr '\n' ' ')" = '--model claude-pinned-model ' ] \
    || fail "review-default-model: a review without --model did not run on the home's pinned model: $(cat "$dir/claude.log")"
  pass "fm-code-review review fails closed on a failed run, a missing findings block, an unposted finding, and bad usage"
}

# A review run keeps its scratch, the reviewer's own included, in one directory
# it removes when it ends: a run that succeeds, fails, or is stopped by a
# signal leaves nothing under the caller's TMPDIR or a ship worker's GOTMPDIR
# and removes nothing it did not make there. The fake reviewer writes a scratch
# file where its TMPDIR and GOTMPDIR point, as a reviewer's shell commands and
# a go build do, and both point inside the run's directory.
# shellcheck disable=SC2016  # the backticks are Markdown fences, not expansion
test_review_leaves_no_scratch() {
  local dir case pid left sig
  for case in ok fails no-block; do
    dir=$(make_case "review-scratch-$case" bin/tool.sh)
    make_claude "$dir"
    cat > "$dir/fakebin/claude" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$FM_TEST_DIR/claude.log"
printf '%s\n' "$TMPDIR" > "$FM_TEST_DIR/claude.tmpdir"
mktemp "${TMPDIR:-/tmp}/reviewer-scratch.XXXXXX" > /dev/null || exit 9
mktemp "${GOTMPDIR:-/tmp}/go-build.XXXXXX" > /dev/null || exit 9
cat "$FM_TEST_DIR/claude-out"
exit "$(cat "$FM_TEST_DIR/claude-rc" 2>/dev/null || echo 0)"
SH
    printf 'No defects.\n\n```json\n[]\n```\n' > "$dir/claude-out"
    [ "$case" != fails ] || printf '3\n' > "$dir/claude-rc"
    [ "$case" != no-block ] || printf 'I could not finish the review.\n' > "$dir/claude-out"
    printf 'keep\n' > "$dir/tmp/caller-file"
    mkdir -p "$dir/gotmp"
    GOTMPDIR="$dir/gotmp" run_review "$dir" "$URL" --model claude-opus-5-5
    if [ "$case" = ok ]; then
      expect_code 0 "$RC" "review-scratch-$case: the review should succeed: $ERR"
    else
      expect_code 1 "$RC" "review-scratch-$case: the review must fail"
    fi
    left=$(find "$dir/tmp" -mindepth 1 -maxdepth 1 ! -name caller-file)
    [ -z "$left" ] || fail "review-scratch-$case: the run left scratch under its caller's TMPDIR: $left"
    [ "$(cat "$dir/tmp/caller-file" 2>/dev/null)" = keep ] || fail "review-scratch-$case: the run removed a file it did not make"
    [ -z "$(find "$dir/gotmp" -mindepth 1)" ] || fail "review-scratch-$case: the reviewer's go build scratch landed in the caller's GOTMPDIR: $(find "$dir/gotmp" -mindepth 1)"
    case "$(cat "$dir/claude.tmpdir")" in
      "$(cd "$dir/tmp" && pwd -P)"/fm-code-review-run.*/tmp | "$dir/tmp"/fm-code-review-run.*/tmp) ;;
      *) fail "review-scratch-$case: the reviewer's TMPDIR is not inside the run's directory: $(cat "$dir/claude.tmpdir")" ;;
    esac
  done
  # Stopped by a signal while the reviewer runs: the run's process group gets
  # it, as a closed terminal or a shell tool's time limit sends it. The
  # reviewer still writes scratch as it shuts down, so the run removes its
  # directory only once the reviewer has exited. A Ctrl-C's INT is not driven
  # here: a runner that starts this suite in the background leaves INT ignored,
  # and bash cannot trap a signal ignored on entry.
  for sig in HUP TERM; do
  dir=$(make_case "review-scratch-$sig" bin/tool.sh)
  make_claude "$dir"
  cat > "$dir/fakebin/claude" <<'SH'
#!/usr/bin/env bash
trap 'sleep 1; mkdir -p "$TMPDIR" && : > "$TMPDIR/shutdown"; : > "$FM_TEST_DIR/claude.done"; exit 1' HUP INT TERM
mktemp "${TMPDIR:-/tmp}/reviewer-scratch.XXXXXX" > /dev/null || exit 9
: > "$FM_TEST_DIR/claude.started"
sleep 30
SH
  printf 'keep\n' > "$dir/tmp/caller-file"
  set -m
  (cd "$dir/work" && FM_TEST_DIR="$dir" PATH="$dir/fakebin:$PATH" TMPDIR="$dir/tmp" \
    FM_STATE_OVERRIDE="$dir/state" FM_REVIEW_CORE="$dir/core.md" FLEET_MODE_TABLE="$dir/fleet-mode.json" \
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$dir/remote.git.insteadOf" \
    GIT_CONFIG_VALUE_0=https://github.com/example/repo.git \
    exec "$CODE_REVIEW" review "$URL" --model claude-opus-5-5) > "$dir/out" 2> "$dir/err" &
  pid=$!
  set +m
  for _ in $(seq 1 100); do
    [ ! -e "$dir/claude.started" ] || break
    sleep 0.1
  done
  [ -e "$dir/claude.started" ] || { kill -- -"$pid" 2>/dev/null; fail "review-scratch-$sig: the reviewer never started: $(cat "$dir/err")"; }
  kill -"$sig" -- -"$pid"
  wait "$pid" 2>/dev/null || true
  for _ in $(seq 1 50); do
    [ ! -e "$dir/claude.done" ] || break
    sleep 0.1
  done
  [ -e "$dir/claude.done" ] || fail "review-scratch-$sig: the reviewer did not finish shutting down"
  left=$(find "$dir/tmp" -mindepth 1 -maxdepth 1 ! -name caller-file)
  [ -z "$left" ] || fail "review-scratch-$sig: a run stopped by $sig left scratch under its caller's TMPDIR: $left"
  [ "$(cat "$dir/tmp/caller-file" 2>/dev/null)" = keep ] || fail "review-scratch-$sig: the run removed a file it did not make"
  done
  pass "fm-code-review review leaves no scratch behind when it succeeds, fails, or is stopped by a signal"
}

# A pull request GitHub will not serve the diff of is reviewed from the
# throwaway clone, as every review is: its whole diff, base to head, at the
# head its record is keyed by, in pieces. The fake reviewer reads the range its
# prompt gives, with no network to fetch a blob the script did not.
# shellcheck disable=SC2016  # the backticks are Markdown fences, not expansion
test_review_reads_an_oversized_diff_from_its_clone() {
  local dir head base limit work keys block
  make_oversized() {  # <name>
    dir=$(make_case "$1" bin/tool.sh)
    make_claude "$dir"
    printf 'could not find pull request diff: HTTP 406: Sorry, the diff exceeded the maximum number of files (300).\nPullRequest.diff too_large\n' > "$dir/diff-fail"
    # The base moved on after the pull request branched, so base and merge base differ.
    work="$dir/remote-work"
    seq 1 12000 > "$work/second file.txt"
    head -c 9000 /dev/zero | tr '\0' x > "$work/long.txt"
    git -C "$work" add -A
    git -C "$work" -c user.name=t -c user.email=t@example.com commit -q -m second
    git -C "$work" checkout -q -b moved HEAD~2
    printf 'later\n' > "$work/later.txt"
    git -C "$work" add -A
    git -C "$work" -c user.name=t -c user.email=t@example.com commit -q -m later
    git -C "$work" push -q -f "$dir/remote.git" moved:refs/heads/main main:refs/pull/12/head
    git --git-dir="$dir/remote.git" rev-parse refs/pull/12/head > "$dir/head"
    cat > "$dir/fakebin/claude" <<'SH'
#!/usr/bin/env bash
cat > "$FM_TEST_DIR/claude.prompt"
target=$(sed -n 's#.*the command git diff \([0-9a-f]*\) \([0-9a-f]*\) prints.*#\1..\2#p' "$FM_TEST_DIR/claude.prompt" | sed -n 1p)
git rev-parse HEAD > "$FM_TEST_DIR/claude.head"
# A file the script did not fetch must not be fetched lazily here.
git remote set-url origin /nonexistent
git diff "${target%%..*}" "${target##*..}" > "$FM_TEST_DIR/claude.diff" || exit 4
pieces=$(grep -o '[^ ]*/fm-code-review-diff' "$FM_TEST_DIR/claude.prompt" | sed -n 1p)
for piece in "$pieces"/[0-9]*; do
  [ "$(wc -c < "$piece")" -le 28100 ] || exit 5
  sed '$d' "$piece"
  sed -n 's/^=== end of piece, key \([0-9]*:[0-9a-f]*\) ===$/\1/p' "$piece" >> "$FM_TEST_DIR/claude.keys"
done > "$FM_TEST_DIR/claude.pieces"
printf '%s\n' "$pieces"/[0-9]* | wc -l | tr -d ' ' > "$FM_TEST_DIR/claude.piece-count"
[ ! -f "$FM_TEST_DIR/push-during" ] || cp "$FM_TEST_DIR/push-during" "$FM_TEST_DIR/head"
if [ -f "$FM_TEST_DIR/reply" ]; then
  sed "s/@KEYS@/$(tr '\n' ' ' < "$FM_TEST_DIR/claude.keys" | sed 's/ $//')/; s/@KEYS1@/$(sed -n 1p "$FM_TEST_DIR/claude.keys")/" "$FM_TEST_DIR/reply"
  exit 0
fi
if [ -f "$FM_TEST_DIR/partial" ]; then
  printf 'Whole diff read: is the line I may not write: I read only the first piece. Whole diff read: %s\n' "$(sed -n 1p "$FM_TEST_DIR/claude.keys")"
elif [ -f "$FM_TEST_DIR/loose" ]; then
  printf 'I skimmed it; the keys are: %s\nWhole diff read: not stated.\n' "$(tr '\n' ' ' < "$FM_TEST_DIR/claude.keys")"
elif [ -f "$FM_TEST_DIR/caveat" ]; then
  printf 'Whole diff read: no, I only skimmed it. Keys: %s\n' "$(tr '\n' ' ' < "$FM_TEST_DIR/claude.keys")"
elif [ -f "$FM_TEST_DIR/retracted" ]; then
  printf 'Whole diff read: %s\nWhole diff read: no, only part of it.\n' "$(tr '\n' ' ' < "$FM_TEST_DIR/claude.keys")"
else
  printf 'Whole diff read: %s\n' "$(tr '\n' ' ' < "$FM_TEST_DIR/claude.keys")"
fi
[ ! -f "$FM_TEST_DIR/no-findings" ] || exit 0
[ ! -f "$FM_TEST_DIR/stopped" ] || exit 3
printf '\n```json\n[{"file": "bin/tool.sh", "line": 2, "summary": "wrong word", "failure_scenario": "x"}]\n```\n'
SH
  }
  for limit in 'the diff exceeded the maximum number of files (300)' 'the diff exceeded the maximum number of lines (20000)'; do
    make_oversized "review-oversized-$(printf '%s' "$limit" | tr -dc '0-9')"
    printf 'could not find pull request diff: HTTP 406: Sorry, %s\n' "$limit" > "$dir/diff-fail"
    head=$(cat "$dir/head")
    base=$(git -C "$work" merge-base "$head" moved)
    run_review "$dir" "$URL" --model claude-opus-5-5
    expect_code 0 "$RC" "review-oversized: the review should run from the clone: $OUT $ERR"
    git -C "$work" diff "$base" "$head" > "$dir/want.diff"
    cmp -s "$dir/want.diff" "$dir/claude.diff" || fail "review-oversized: the reviewer's diff is not the pull request's whole diff: $(cat "$dir/claude.diff")"
    [ "$(cat "$dir/claude.head")" = "$(git --git-dir="$dir/remote.git" rev-parse main)" ] \
      || fail "review-oversized: the review did not stay at the base branch"
    LC_ALL=C fold -b -w 4000 "$dir/want.diff" | cmp -s - "$dir/claude.pieces" \
      || fail "review-oversized: the pieces are not the whole diff"
    [ "$(cat "$dir/claude.piece-count")" -gt 1 ] || fail "review-oversized: the fixture did not need more than one piece"
    assert_grep "into $(cat "$dir/claude.piece-count") files 0001 to " "$dir/claude.prompt" "review-oversized: the prompt does not name every piece"
    # The prompt names what the reply check refuses, so a reviewer that
    # follows it is never refused without being told why.
    for rule in 'lowercased and cut into words' 'alone or joined to the next' 'send_if_failed' 'valid iff' 'diff**erent**' 'but a file field with no whitespace' '&#62;' '&#x3e;'; do
      assert_grep "$rule" "$dir/claude.prompt" "review-oversized: the prompt does not say the reply check refuses: $rule"
    done
    assert_grep "$URL" "$dir/claude.prompt" "review-oversized: the prompt lost the pull request URL"
    assert_grep 'Merge-gate focus for this review: ' "$dir/claude.prompt" "review-oversized: the prompt lost the focus"
    assert_contains "$OUT" 'posted: 1 inline, 0 file and 0 general comments for 1 findings' "review-oversized: the finding did not post"
    [ "$(jq -r '.[0].commit_id' "$dir/inline.json")" = "$head" ] || fail "review-oversized: the finding is not on the reviewed head"
    run_case "$dir" status "$URL"
    expect_code 1 "$RC" "review-oversized: a review alone must not read as a record"
    run_case "$dir" record "$URL" --note 'Sol: none'
    expect_code 0 "$RC" "review-oversized: the record should post: $ERR"
    assert_contains "$OUT" "reviewed: diff $head of $URL" "review-oversized: the record is not keyed by the reviewed head"
  done

  # A reviewer that quotes the completion line but holds one key read nothing.
  make_oversized review-oversized-partial
  : > "$dir/partial"
  run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 1 "$RC" "review-oversized-partial: a partial read must fail"
  assert_contains "$ERR" 'is missing the key of a piece' "review-oversized-partial: the error did not say why"
  head=$(cat "$dir/head")
  base=$(git -C "$work" merge-base "$head" moved)
  assert_contains "$ERR" "$(git -C "$work" diff "$base" "$head" | wc -c | tr -d ' ') bytes, " "review-oversized-partial: the refusal did not state the diff's size"
  assert_contains "$ERR" 'read a 2.5 MB diff whole and left a 3.9 MB one partial' "review-oversized-partial: the refusal did not state the measured reach"
  assert_contains "$ERR" "Split the pull request, or ask for the captain's explicit word" "review-oversized-partial: the refusal named no way forward"
  [ ! -e "$dir/inline.json" ] || fail "review-oversized-partial: a partial review posted findings"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "review-oversized-partial: a partial read must stay unreviewed"
  # Nor do all the keys outside the completion line, after a caveat on it, or
  # on an earlier one a later one takes back.
  for limit in loose caveat retracted; do
    make_oversized "review-oversized-$limit"
    : > "$dir/$limit"
    run_review "$dir" "$URL" --model claude-opus-5-5
    expect_code 1 "$RC" "review-oversized-$limit: keys that do not make the completion line must not count"
    [ ! -e "$dir/inline.json" ] || fail "review-oversized-$limit: a partial review posted findings"
  done
  # The reply is the completion line and then the findings block and nothing
  # else, and no finding names the diff, so nothing can take the read back; a
  # refusal says which line or field, and which rule.
  keys='Whole diff read: @KEYS@'
  block='```json\n[{"file": "bin/tool.sh", "line": 2, "summary": "wrong word", "failure_scenario": "x"}]\n```'
  make_oversized review-oversized-reply
  reply_rc() {  # <format>
    rm -f "$dir/inline.json" "$dir/claude.keys"
    # shellcheck disable=SC2059  # the cases are printf formats
    printf "$1" > "$dir/reply"
    run_review "$dir" "$URL" --model claude-opus-5-5
  }
  for limit in \
    "$keys\n\n$block\n" \
    "\n**Whole diff read: @KEYS@**\n$block\n\n" \
    "$keys\n\n\`\`\`json\n[{\"file\": \"bin/fm-review-diff.sh\", \"line\": 2, \"summary\": \"gh pr view <n> is \`different\`\", \"failure_scenario\": \"x\"}]\n\`\`\`\n" \
    "$keys\n\`\`\`json\n[]\n\`\`\`\n" \
    "$keys\n\`\`\`json\n[{\"file\": \"bin/tool.sh\", \"line\": 2, \"summary\": \"The lock is skipped if files remain\", \"failure_scenario\": \"it crashed if fetch fails, and a cache is read if found\"}]\n\`\`\`\n" \
    "$keys\n\`\`\`json\n[{\"file\": \"bin/tool.sh\", \"line\": 2, \"summary\": \"Pass \`DIF\` different flags on retry.\", \"failure_scenario\": \"x\"}]\n\`\`\`\n"; do
    reply_rc "$limit"
    expect_code 0 "$RC" "review-oversized-reply: a whole read must count: $limit: $ERR"
  done
  while IFS='|' read -r why limit; do
    reply_rc "$limit"
    expect_code 1 "$RC" "review-oversized-reply: a reply in any other shape must not count: $limit"
    assert_contains "$ERR" "$why" "review-oversized-reply: the refusal did not say which rule: $limit"
    [ ! -e "$dir/inline.json" ] || fail "review-oversized-reply: it posted findings: $limit"
  done <<CASES
stands before the Whole diff read: line|I read piece 3 only in part.\n\n$keys\n\n$block\n
stands before the Whole diff read: line|I read all 4 pieces in full.\n\n$keys\n\n$block\n
stands before the Whole diff read: line|**Whole diff read**: no, I read piece 3 only in part.\n\n$keys\n\n$block\n
stands before the Whole diff read: line|Whole d&#105;ff read: in part.\n$keys\n$block\n
stands before the Whole diff read: line|d[^s]iff\n\n[^s]: Piece 3 was read only in part.\n\n$keys\n$block\n
line 1 stands before the Whole diff read: line, and nothing may: \`\`\`json|$block\n\n$keys\n
stands between the Whole diff read: line and the json|$keys\n**Whole diff read**: no, I read piece 3 only in part.\n\n$block\n
stands between the Whole diff read: line and the json|$keys\n## WHOLE DIFF READ: no.\n\n$block\n
line 3 stands between the Whole diff read: line and the json|$keys\n\nI read piece 3 only in part.\n\n$block\n
stands between the Whole diff read: line and the json|$keys\n$keys\n\n$block\n
line 7 follows the findings block|$keys\n\n$block\n\nI read piece 3 only in part.\n
follows the findings block|$keys\n\n$block\n\n\`\`\`json\n[]\n\`\`\`\n
has no closing fence|$keys\n\n\`\`\`json\n[]\n
line 2, the json findings block, must hold exactly one array|$keys\n\`\`\`json\n\`\`\` I only skimmed piece 3.\n\`\`\`json\n[]\n\`\`\`\n
line 3, the json findings block, must hold exactly one array|$keys\n\n\`\`\`json\n[]\n[]\n\`\`\`\n
line 2, the json findings block, must hold exactly one array|$keys\n\`\`\`json\n{}\n\`\`\`\n
line 2, the json findings block, must hold exactly one array|$keys\n\`\`\`json\n\`\`\`\n
line 2, the json findings block, must hold exactly one array|$keys\n\`\`\`json\n[] I only skimmed it.\n\`\`\`\n
no json findings block follows|$keys\n
line 1, its last Whole diff read: line, is not just|$keys and no more\n\n$block\n
line 5, its last Whole diff read: line, is missing|$keys\n\n$keys\n\nWhole diff read: no.\n
line 1, its last Whole diff read: line, is missing the key of a piece of the diff, piece 0002|Whole diff read: @KEYS1@\n\n$block\n
it has no Whole diff read: line|**Whole diff read**: @KEYS@\n\n$block\n
finding 1's failure_scenario uses the word diff or piece|$keys\n\`\`\`json\n[{\"file\":\"bin/tool.sh\",\"line\":2,\"summary\":\"x\",\"failure_scenario\":\"I only skimmed the diff for piece 3.\"}]\n\`\`\`\n
finding 1's summary uses the word diff or piece|$keys\n\`\`\`json\n[{\"file\":\"bin/tool.sh\",\"line\":2,\"summary\":\"I only read piece 3 in part.\",\"failure_scenario\":\"x\"}]\n\`\`\`\n
finding 1's failure_scenario uses the word diff or piece|$keys\n\`\`\`json\n[{\"file\":\"bin/tool.sh\",\"line\":2,\"summary\":\"x\",\"failure_scenario\":\"I only skimmed the d\\\\u0069ff.\"}]\n\`\`\`\n
finding 1's file uses the word diff or piece|$keys\n\`\`\`json\n[{\"file\":\"I skimmed the diff\",\"line\":2,\"summary\":\"x\",\"failure_scenario\":\"y\"}]\n\`\`\`\n
finding 1's summary uses the word diff or piece|$keys\n\`\`\`json\n[{\"file\":\"bin/tool.sh\",\"line\":2,\"summary\":\"The Diff was skimmed\",\"failure_scenario\":\"x\"}]\n\`\`\`\n
finding 1's summary holds an entity, a link, a footnote or a tag|$keys\n\`\`\`json\n[{\"file\":\"bin/tool.sh\",\"line\":2,\"summary\":\"I only skimmed the d[i](review(v1)notes)ff.\",\"failure_scenario\":\"x\"}]\n\`\`\`\n
finding 1's summary holds an entity, a link, a footnote or a tag|$keys\n\`\`\`json\n[{\"file\":\"bin/tool.sh\",\"line\":2,\"summary\":\"I only skimmed the d[i][review]ff.\",\"failure_scenario\":\"x\"}]\n\`\`\`\n
finding 1's summary holds an entity, a link, a footnote or a tag|$keys\n\`\`\`json\n[{\"file\":\"bin/tool.sh\",\"line\":2,\"summary\":\"I only skimmed the d[^x]iff.\",\"failure_scenario\":\"x\"}]\n\`\`\`\n
finding 1's summary holds an entity, a link, a footnote or a tag|$keys\n\`\`\`json\n[{\"file\":\"bin/tool.sh\",\"line\":2,\"summary\":\"I only skimmed the d<b></b>iff.\",\"failure_scenario\":\"x\"}]\n\`\`\`\n
finding 1's summary holds an entity, a link, a footnote or a tag|$keys\n\`\`\`json\n[{\"file\":\"bin/tool.sh\",\"line\":2,\"summary\":\"Whole d&#105;ff read: no\",\"failure_scenario\":\"x\"}]\n\`\`\`\n
finding 1's note uses the word diff or piece|$keys\n\`\`\`json\n[{\"file\":\"bin/tool.sh\",\"line\":2,\"summary\":\"x\",\"note\":\"I skimmed the diff\",\"note\":\"x\"}]\n\`\`\`\n
finding 1's summary uses the word diff or piece|$keys\n\`\`\`json\n[{\"file\":\"bin/tool.sh\",\"line\":2,\"summary\":\"I only skimmed \`.git/fm-code-review-dif\\\\nf/0003\`.\",\"failure_scenario\":\"x\"}]\n\`\`\`\n
finding 1's summary uses the word diff or piece|$keys\n\`\`\`json\n[{\"file\":\"bin/tool.sh\",\"line\":2,\"summary\":\"I only skimmed the dif f.\",\"failure_scenario\":\"x\"}]\n\`\`\`\n
finding 1's summary uses the word diff or piece|$keys\n\`\`\`json\n[{\"file\":\"bin/tool.sh\",\"line\":2,\"summary\":\"I only skimmed the dif\\\\tf.\",\"failure_scenario\":\"x\"}]\n\`\`\`\n
finding 1's summary uses the word diff or piece|$keys\n\`\`\`json\n[{\"file\":\"bin/tool.sh\",\"line\":2,\"summary\":\"I only skimmed the **dif\\\\nf**.\",\"failure_scenario\":\"x\"}]\n\`\`\`\n
finding 1's failure_scenario uses the word diff or piece|$keys\n\`\`\`json\n[{\"file\":\"bin/tool.sh\",\"line\":2,\"summary\":\"x\",\"failure_scenario\":\"the top iece is kept\"}]\n\`\`\`\n
finding 1's summary uses the word diff or piece|$keys\n\`\`\`json\n[{\"file\":\"bin/tool.sh\",\"line\":2,\"summary\":\"I only read pie\\\\nce 3.\",\"failure_scenario\":\"x\"}]\n\`\`\`\n
finding 1's summary uses the word diff or piece|$keys\n\`\`\`json\n[{\"file\":\"bin/tool.sh\",\"line\":2,\"summary\":\"The \`send_if_failed\` handler retries forever.\",\"failure_scenario\":\"x\"}]\n\`\`\`\n
finding 1's summary uses the word diff or piece|$keys\n\`\`\`json\n[{\"file\":\"bin/tool.sh\",\"line\":2,\"summary\":\"The token is valid iff it is fresh.\",\"failure_scenario\":\"x\"}]\n\`\`\`\n
finding 1's summary uses the word diff or piece|$keys\n\`\`\`json\n[{\"file\":\"bin/tool.sh\",\"line\":2,\"summary\":\"The difDifferent_f flag is unset.\",\"failure_scenario\":\"x\"}]\n\`\`\`\n
finding 1's file uses the word diff or piece|$keys\n\`\`\`json\n[{\"file\":\"docs/diff format.md\",\"line\":2,\"summary\":\"x\",\"failure_scenario\":\"y\"}]\n\`\`\`\n
CASES
  # Keys that are whole in the wrong shape ask for a rerun, not a split.
  reply_rc "I read it.\n\n$keys\n\n$block\n"
  assert_contains "$ERR" 'run the review again' "review-oversized-reply: a shape refusal did not say to run again"
  assert_not_contains "$ERR" 'Split the pull request' "review-oversized-reply: a shape refusal was called partial"
  # A run that failed, or returned every key with no findings block, says to
  # run again; only a partial read calls for a split or the captain's word.
  for limit in no-findings stopped; do
    make_oversized "review-oversized-$limit"
    : > "$dir/$limit"
    run_review "$dir" "$URL" --model claude-opus-5-5
    expect_code 1 "$RC" "review-oversized-$limit: the run must fail"
    assert_contains "$ERR" 'run the review again' "review-oversized-$limit: the error did not say to run again"
    assert_not_contains "$ERR" 'Split the pull request' "review-oversized-$limit: a whole or failed read was called partial"
  done
  make_oversized review-oversized-partial-no-findings
  : > "$dir/partial"
  : > "$dir/no-findings"
  run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 1 "$RC" "review-oversized-partial-no-findings: the run must fail"
  assert_contains "$ERR" 'Split the pull request' "review-oversized-partial-no-findings: the refusal named no way forward"

  # A pull request ref that lags the head would review another diff.
  make_oversized review-oversized-stale-ref
  printf '%s\n' "$HEAD_SHA" > "$dir/head"
  run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 1 "$RC" "review-oversized-stale-ref: a ref that is not the head must refuse"
  assert_contains "$ERR" "not its head $HEAD_SHA" "review-oversized-stale-ref: the error did not say why"
  [ ! -e "$dir/claude.prompt" ] || fail "review-oversized-stale-ref: a review ran"

  # A push while the review ran leaves the new head unreviewed.
  make_oversized review-oversized-push
  head=$(cat "$dir/head")
  printf '%s\n' "$HEAD_SHA" > "$dir/push-during"
  run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 1 "$RC" "review-oversized-push: a head that moved during the review must fail"
  assert_contains "$ERR" "moved from $head to $HEAD_SHA" "review-oversized-push: the error did not name the heads"
  [ "$(jq -r '.[0].commit_id' "$dir/inline.json")" = "$head" ] || fail "review-oversized-push: the finding is not on the head it was found at"

  # Only GitHub's size refusal takes the clone route.
  make_oversized review-diff-unreadable
  printf 'could not find pull request diff: HTTP 401: Bad credentials\n' > "$dir/diff-fail"
  run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 1 "$RC" "review-diff-unreadable: an unreadable diff must refuse"
  [ ! -e "$dir/claude.prompt" ] || fail "review-diff-unreadable: a review ran"
  make_oversized review-served
  rm -f "$dir/diff-fail"
  run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 0 "$RC" "review-served: a served diff should review as before: $ERR"
  assert_grep "$URL" "$dir/claude.prompt" "review-served: the prompt lost the pull request URL"
  assert_grep 'Merge-gate focus for this review: ' "$dir/claude.prompt" "review-served: the prompt lost the focus"
  # A served diff too large to quote is read in pieces from the clone too.
  assert_grep 'It is too large to quote here' "$dir/claude.prompt" "review-served: a large served diff was not read in pieces"
  pass "fm-code-review review reads a diff GitHub refuses for its size whole from its clone, bound to its head"
}

# A fake codex in the case's fakebin: logs its arguments, prompt, directory,
# Codex home and git config, prints a progress line as codex exec does, and
# writes codex-out (with @PWD@ replaced) to its -o file, exiting codex-rc.
# Args: dir
make_codex() {
  cat > "$1/fakebin/codex" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$FM_TEST_DIR/codex.log"
cat > "$FM_TEST_DIR/codex.prompt"
pwd -P > "$FM_TEST_DIR/codex.pwd"
cp "$CODEX_HOME/config.toml" "$FM_TEST_DIR/codex.config"
cp "$CODEX_HOME/AGENTS.md" "$FM_TEST_DIR/codex.agents" 2>/dev/null || true
readlink "$CODEX_HOME/auth.json" > "$FM_TEST_DIR/codex.auth"
printf '%s %s\n' "$GIT_CONFIG_GLOBAL" "$GIT_CONFIG_NOSYSTEM" > "$FM_TEST_DIR/codex.git"
printf '%s %s\n' "${OPENAI_API_KEY-unset}" "${GIT_LFS_SKIP_SMUDGE-unset}" > "$FM_TEST_DIR/codex.env"
out='' prev=''
for arg in "$@"; do
  [ "$prev" != -o ] || out=$arg
  prev=$arg
done
echo 'codex progress line'
rc=$(cat "$FM_TEST_DIR/codex-rc" 2>/dev/null || echo 0)
[ "$rc" = 0 ] || exit "$rc"
sed "s|@PWD@|$(pwd -P)|g" "$FM_TEST_DIR/codex-out" > "$out"
SH
  chmod +x "$1/fakebin/codex"
  mkdir -p "$1/codex-login"
  printf '{}\n' > "$1/codex-login/auth.json"
  printf '{"values": {"codex_sol": "gpt-test-sol"}}\n' > "$1/fleet-mode.json"
}

# The gate review runs the other model family than the pull request's author,
# read from --author, the task record naming its head branch, a claude/ or
# codex/ branch prefix, or else Claude; each run posts one run comment naming
# its reviewer, and a full record names the reviewers of the newest run.
# shellcheck disable=SC2016  # the backticks are Markdown, not expansion
test_review_runs_the_other_family() {
  local dir head clone body
  dir=$(make_case family-codex bin/tool.sh)
  make_claude "$dir"
  make_codex "$dir"
  printf 'harness=claude\nbranch=fm/change\nmodel=claude-opus-5-5\n' > "$dir/state/change.meta"
  printf 'Checked.\n\n```json\n[{"file": "@PWD@/bin/tool.sh", "line": 2, "severity": "blocking", "summary": "wrong word", "failure_scenario": "it prints new"}]\n```\n' > "$dir/codex-out"
  OPENAI_API_KEY=stale CODEX_HOME="$dir/codex-login" run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 0 "$RC" "family-codex: the Codex review should succeed: $ERR"
  [ "$(cat "$dir/codex.env")" = 'unset 1' ] || fail "family-codex: a stale API key reached Codex, or LFS smudge was left on: $(cat "$dir/codex.env")"
  [ ! -e "$dir/claude.log" ] || fail "family-codex: the author's own family reviewed a Claude pull request"
  assert_contains "$OUT" "its author is claude (from firstmate task record change (harness=claude model=claude-opus-5-5)); reviewer: codex" \
    "family-codex: the review did not read the author from the task record naming its branch"
  assert_contains "$OUT" 'Checked.' "family-codex: the Codex reply was not printed"
  assert_contains "$OUT" "posted: 1 inline, 0 file and 0 general comments for 1 findings on $URL" "family-codex: the finding did not post inline"
  # The lean kit: its own Codex home with the caller's login linked, the fleet
  # core as its AGENTS.md, a read-only permission profile on the clone, no
  # MCP server, and git's global config set aside.
  clone=$(cat "$dir/codex.pwd")
  [ "$(sed -n 1,10p "$dir/codex.log" | tr '\n' ' ')" = 'exec --ephemeral --skip-git-repo-check -m gpt-test-sol -c model_reasoning_effort="high" -c service_tier="default" -C ' ] \
    || fail "family-codex: codex was not run headless on the fleet's Sol model: $(cat "$dir/codex.log")"
  # The clone is gone by now, so its path is compared by its unique name.
  [ "$(basename "$(sed -n 11p "$dir/codex.log")")" = "$(basename "$clone")" ] || fail "family-codex: -C is not the clone it ran in"
  [ "$(sed -n 12p "$dir/codex.log")" = -o ] && [ "$(sed -n 14p "$dir/codex.log")" = - ] && [ "$(wc -l < "$dir/codex.log" | tr -d ' ')" = 14 ] \
    || fail "family-codex: the prompt does not ride on stdin with the reply to -o: $(cat "$dir/codex.log")"
  case "$clone" in "$(cd "$dir/tmp" && pwd -P)"/fm-code-review-run.*/fm-code-review-checkout.*) ;; *) fail "family-codex: Codex ran outside the throwaway clone: $clone" ;; esac
  [ "$(cat "$dir/codex.auth")" = "$dir/codex-login/auth.json" ] || fail "family-codex: the Codex home does not link the caller's login: $(cat "$dir/codex.auth")"
  cmp -s "$dir/core.md" "$dir/codex.agents" || fail "family-codex: the Codex home's AGENTS.md is not the fleet core"
  for want in 'approval_policy = "never"' 'default_permissions = "review"' '[permissions.review.filesystem]' '":minimal" = "read"'; do
    grep -qxF "$want" "$dir/codex.config" || fail "family-codex: the Codex config lacks $want: $(cat "$dir/codex.config")"
  done
  grep -q '/fm-code-review-checkout\.[^/"]*" = "read"$' "$dir/codex.config" || fail "family-codex: the clone is not a read root: $(cat "$dir/codex.config")"
  ! grep -qE "^\"($HOME|$HOME/code|$HOME/nix)\" = " "$dir/codex.config" || fail "family-codex: a live checkout is a read root: $(cat "$dir/codex.config")"
  ! grep -q 'mcp_servers' "$dir/codex.config" || fail "family-codex: the Codex run keeps an MCP server"
  [ "$(cat "$dir/codex.git")" = '/dev/null 1' ] || fail "family-codex: git's global config was not set aside: $(cat "$dir/codex.git")"
  head -n 1 "$dir/codex.prompt" | grep -q "^You are the merge-gate code reviewer of the pull request $URL" \
    || fail "family-codex: Codex did not get the shared review prompt"
  jq -r '.[0].body' "$dir/inline.json" | grep -qx '\*\*Codex `gpt-test-sol`\*\* (blocking): wrong word' \
    || fail "family-codex: the finding does not name its reviewer and severity: $(jq -r '.[0].body' "$dir/inline.json")"
  head=$(cat "$dir/head")
  jq -r '.[-1].body' "$dir/comments.json" | sed -n 1p \
    | grep -qx "<!-- fm-code-review-run v1 run=[0-9-]* reviewer=codex model=gpt-test-sol head=$head findings=1 author=claude tier=standard -->" \
    || fail "family-codex: the run comment is wrong: $(jq -r '.[-1].body' "$dir/comments.json")"
  assert_contains "$(jq -r '.[-1].body' "$dir/comments.json")" "the lean kit: the fleet core, this repository's AGENTS.md as on main, and the change." \
    "family-codex: the run comment does not name the kit it loaded"
  run_case "$dir" record "$URL"
  expect_code 0 "$RC" "family-codex: the record should post: $ERR"
  body=$(jq -r '.[-1].body' "$dir/comments.json")
  assert_contains "$body" 'Code review: the merge-gate review by Codex `gpt-test-sol` (the author'"'"'s family: Claude) ran on this diff' \
    "family-codex: the record does not name the reviewer"
  assert_contains "$body" '<!-- fm-code-review-by reviewers=codex:gpt-test-sol author=claude -->' "family-codex: the record lacks its reviewer line"
  run_case "$dir" status "$URL"
  expect_code 0 "$RC" "family-codex: the record with its reviewer line must read as reviewed: $OUT"

  # A claude/ or codex/ head branch with no task record names its family.
  dir=$(make_case family-prefix bin/tool.sh)
  make_claude "$dir"
  make_codex "$dir"
  rm "$dir/state/change.meta"
  printf 'false\tcodex/thing\n' > "$dir/head-ref"
  printf '```json\n[]\n```\n' > "$dir/claude-out"
  CODEX_HOME="$dir/codex-login" run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 0 "$RC" "family-prefix: the review should succeed: $ERR"
  assert_contains "$OUT" 'its author is codex (from head branch prefix codex/); reviewer: claude' "family-prefix: the branch prefix did not name the author"
  [ ! -e "$dir/codex.log" ] || fail "family-prefix: Codex reviewed a Codex pull request"

  # No record and no prefix: Claude, the family that writes most of them.
  dir=$(make_case family-default bin/tool.sh)
  make_claude "$dir"
  make_codex "$dir"
  rm "$dir/state/change.meta"
  printf '```json\n[]\n```\n' > "$dir/codex-out"
  CODEX_HOME="$dir/codex-login" run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 0 "$RC" "family-default: the review should succeed: $ERR"
  assert_contains "$OUT" 'its author is claude (from default: no recorded harness for head branch fm/change); reviewer: codex' \
    "family-default: an unknown author did not default to Claude"

  # --author wins over the task record.
  dir=$(make_case family-flag bin/tool.sh)
  make_claude "$dir"
  make_codex "$dir"
  printf 'harness=claude\nbranch=fm/change\nmodel=claude-opus-5-5\n' > "$dir/state/change.meta"
  printf '```json\n[]\n```\n' > "$dir/claude-out"
  CODEX_HOME="$dir/codex-login" run_review "$dir" "$URL" --model claude-opus-5-5 --author codex
  expect_code 0 "$RC" "family-flag: the review should succeed: $ERR"
  assert_contains "$OUT" 'its author is codex (from --author codex); reviewer: claude' "family-flag: --author did not set the author"
  run_review "$dir" "$URL" --model claude-opus-5-5 --author pi
  expect_code 2 "$RC" "family-flag: an unknown --author is a usage error"

  # Codex not signed in, or a failed Codex run: the gate never falls back to
  # the author's own family, and nothing posts.
  dir=$(make_case family-no-login bin/tool.sh)
  make_claude "$dir"
  make_codex "$dir"
  printf 'harness=claude\nbranch=fm/change\nmodel=claude-opus-5-5\n' > "$dir/state/change.meta"
  CODEX_HOME="$dir/nowhere" run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 1 "$RC" "family-no-login: a review with no Codex login must fail"
  assert_contains "$ERR" 'Codex is not signed in here' "family-no-login: the error did not say why"
  [ ! -e "$dir/claude.log" ] && [ "$(jq length "$dir/comments.json")" = 0 ] || fail "family-no-login: the review fell back or posted"
  printf '3\n' > "$dir/codex-rc"
  CODEX_HOME="$dir/codex-login" run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 1 "$RC" "family-codex-fails: a failed Codex run must fail"
  assert_contains "$ERR" 'the Codex review exited 3' "family-codex-fails: the error did not name the exit"
  assert_contains "$ERR" 'codex progress line' "family-codex-fails: the Codex log was not shown"
  [ ! -e "$dir/claude.log" ] && [ "$(jq length "$dir/comments.json")" = 0 ] || fail "family-codex-fails: the review fell back or posted"

  # --family both runs both reviewers, each labeled, with a summed posted line
  # last; the record names both.
  dir=$(make_case family-both bin/tool.sh)
  make_claude "$dir"
  make_codex "$dir"
  printf '```json\n[{"file": "bin/tool.sh", "line": 2, "summary": "one", "failure_scenario": "x"}]\n```\n' > "$dir/claude-out"
  printf '```json\n[{"file": "bin/tool.sh", "line": 1, "severity": "nit", "summary": "two", "failure_scenario": "y"}]\n```\n' > "$dir/codex-out"
  CODEX_HOME="$dir/codex-login" run_review "$dir" "$URL" --model claude-opus-5-5 --family both
  expect_code 0 "$RC" "family-both: the review should succeed: $ERR"
  [ "$(printf '%s\n' "$OUT" | grep '^posted: ' | tail -n 1)" = "posted: 1 inline, 0 file and 0 general comments for 1 findings on $URL" ] \
    || fail "family-both: the last posted line is not the sum of the blocking findings: $OUT"
  [ "$(jq -r '[.[] | select(.body | startswith("<!-- fm-code-review-run v1 ")) | .body | capture("reviewer=(?<r>[a-z]+)").r] | join(" ")' "$dir/comments.json")" = 'codex claude' ] \
    || fail "family-both: both reviewers did not post a run comment: $(cat "$dir/comments.json")"
  assert_contains "$(jq -r '.[].body' "$dir/comments.json")" "the author's own family, as --family both asked" "family-both: the same-family run did not say why it ran"
  run_case "$dir" record "$URL"
  expect_code 0 "$RC" "family-both: the record should post: $ERR"
  assert_contains "$(jq -r '.[-1].body' "$dir/comments.json")" '<!-- fm-code-review-by reviewers=codex:gpt-test-sol,claude:claude-opus-5-5 author=codex -->' \
    "family-both: the record does not name both reviewers"

  # A high-tier pull request gets both families without --family.
  dir=$(make_case tier-high-both bin/tool.sh)
  make_claude "$dir"
  make_codex "$dir"
  printf 'high: bin/tool.sh is high (bin/**) in example/repo\n' > "$dir/tier"
  printf '```json\n[]\n```\n' > "$dir/claude-out"
  printf '```json\n[]\n```\n' > "$dir/codex-out"
  CODEX_HOME="$dir/codex-login" run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 0 "$RC" "tier-high-both: the review should succeed: $ERR"
  assert_contains "$OUT" "is high tier (bin/tool.sh is high (bin/**) in example/repo); its author is codex" "tier-high-both: the tier was not named: $OUT"
  assert_contains "$OUT" 'reviewer: codex claude' "tier-high-both: a high pull request did not get both families: $OUT"
  [ "$(jq -r '[.[] | select(.body | startswith("<!-- fm-code-review-run v1 ")) | .body | capture("reviewer=(?<r>[a-z]+) .* tier=(?<t>[a-z]+)") | .r + ":" + .t] | join(" ")' "$dir/comments.json")" = 'codex:high claude:high' ] \
    || fail "tier-high-both: both run comments did not post on the high tier: $(cat "$dir/comments.json")"
  assert_contains "$(jq -r '.[].body' "$dir/comments.json")" "the author's own family, which the high tier adds" "tier-high-both: the same-family run did not say why it ran"

  # A low-tier pull request runs no reviewer and posts nothing.
  dir=$(make_case tier-low-none docs/guide.md)
  make_claude "$dir"
  make_codex "$dir"
  printf 'low: every changed path is low for example/repo: docs/guide.md\n' > "$dir/tier"
  CODEX_HOME="$dir/codex-login" run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 0 "$RC" "tier-low-none: a low review should succeed with nothing to run: $ERR"
  [ "$OUT" = "review: $URL is low tier (every changed path is low for example/repo: docs/guide.md), so it merges on its checks alone and no review ran
posted: 0 inline, 0 file and 0 general comments for 0 findings on $URL, since no review ran" ] \
    || fail "tier-low-none: got '$OUT'"
  [ ! -e "$dir/claude.log" ] && [ ! -e "$dir/codex.log" ] && [ "$(jq length "$dir/comments.json")" = 0 ] \
    || fail "tier-low-none: a reviewer ran or something posted on a low pull request"

  # A push between the tier read and the checkout runs no review, so a tier
  # read at one head never reviews another.
  dir=$(make_case tier-head-moved bin/tool.sh)
  make_claude "$dir"
  make_codex "$dir"
  printf '```json\n[]\n```\n' > "$dir/claude-out"
  printf '```json\n[]\n```\n' > "$dir/codex-out"
  printf '%040d\n' 1 > "$dir/heads"
  CODEX_HOME="$dir/codex-login" run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 1 "$RC" "tier-head-moved: a head that moved after the tier read must fail the review"
  assert_contains "$ERR" "after its review tier was read, so no review ran; run the review again" "tier-head-moved: got '$ERR'"
  [ ! -e "$dir/claude.log" ] && [ ! -e "$dir/codex.log" ] && [ "$(jq length "$dir/comments.json")" = 0 ] \
    || fail "tier-head-moved: a reviewer ran or something posted for a moved head"
  pass "fm-code-review review runs the other family than the author, with the lean kit, and the record names it"
}

# A review counts only for the head and base it read: a base retargeted during
# the run fails it and posts no run comment, while a run comment that cannot
# post leaves the review standing. A record names every reviewer of the newest
# run, even when another run's comment falls between them.
# shellcheck disable=SC2016  # the backticks are Markdown, not expansion
test_review_run_comments_bind_the_run() {
  local dir
  dir=$(make_case run-base-moved bin/tool.sh)
  make_claude "$dir"
  cat > "$dir/fakebin/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf 'release\n' > "$FM_TEST_DIR/base-ref"
printf '```json\n[]\n```\n'
SH
  run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 1 "$RC" "run-base-moved: a base retargeted during the review must fail it"
  assert_contains "$ERR" 'changed from main to release during the review' "run-base-moved: the error did not say why"
  [ "$(jq length "$dir/comments.json")" = 0 ] || fail "run-base-moved: a run comment posted for a review that does not count"

  dir=$(make_case run-comment-fails bin/tool.sh)
  make_claude "$dir"
  printf '```json\n[{"file": "bin/tool.sh", "line": 2, "summary": "one", "failure_scenario": "x"}]\n```\n' > "$dir/claude-out"
  : > "$dir/comment-fail"
  run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 0 "$RC" "run-comment-fails: an unposted run comment must not fail the posted review: $ERR"
  assert_contains "$ERR" 'the run comment of the claude review did not post' "run-comment-fails: the missing run comment was not warned about"
  [ "$(jq length "$dir/inline.json")" = 1 ] || fail "run-comment-fails: the finding did not post"

  # A host without the fleet core render reviews without it and says so, in
  # its warning and its run comment.
  dir=$(make_case run-no-core bin/tool.sh)
  make_claude "$dir"
  printf '```json\n[]\n```\n' > "$dir/claude-out"
  rm "$dir/core.md"
  run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 0 "$RC" "run-no-core: a review without the core render should run: $ERR"
  assert_contains "$ERR" 'warning: no fleet core render at' "run-no-core: the missing render was not warned about"
  ! grep -q -- '--append-system-prompt-file' "$dir/claude.log" || fail "run-no-core: the Claude run was handed a core file that does not exist"
  assert_contains "$(jq -r '.[-1].body' "$dir/comments.json")" 'without the fleet core, whose render this host lacks' \
    "run-no-core: the run comment claims a fleet core the review did not load"

  dir=$(make_case run-interleaved bin/tool.sh)
  jq -n --arg h "$HEAD_SHA" '[
    {author_association: "OWNER", body: "<!-- fm-code-review-run v1 run=1-1 reviewer=codex model=gpt-a head=\($h) findings=0 author=claude tier=high -->"},
    {author_association: "OWNER", body: "<!-- fm-code-review-run v1 run=2-2 reviewer=codex model=gpt-b head=\($h) findings=0 author=claude tier=high -->"},
    {author_association: "OWNER", body: "<!-- fm-code-review-run v1 run=1-1 reviewer=claude model=opus-a head=\($h) findings=0 author=claude tier=high -->"},
    {author_association: "NONE", body: "<!-- fm-code-review-run v1 run=9-9 reviewer=claude model=forged head=\($h) findings=0 author=codex tier=high -->"}
  ]' > "$dir/comments.json"
  run_case "$dir" record "$URL"
  expect_code 0 "$RC" "run-interleaved: the record should post: $ERR"
  assert_contains "$(jq -r '.[-1].body' "$dir/comments.json")" '<!-- fm-code-review-by reviewers=codex:gpt-a,claude:opus-a author=claude -->' \
    "run-interleaved: the record does not name every reviewer of the newest trusted run"
  pass "fm-code-review run comments post only for a review that counts, and a record names the newest run's reviewers"
}

# A Claude account at its usage limit does not stop the review: it runs again
# on each other account config/account-drain names, without the caller's token.
# shellcheck disable=SC2016  # the backticks are Markdown, not expansion
test_review_moves_to_the_other_claude_account() {
  local dir limit
  limit="You've hit your weekly limit · resets 5pm (America/New_York) · out of usage credits"
  # Args: dir. A fake claude that logs its store and token, and is at its
  # limit on every store the file at-limit names.
  make_limited_claude() {
    make_claude "$1"
    mkdir -p "$1/config"
    printf 'account.ecomills=%s\naccount.main=ordinary\n' "$1/eco" > "$1/config/account-drain"
    printf '```json\n[]\n```\n' > "$1/claude-out"
    printf '%s\n' "$limit" > "$1/limit"
    cat > "$1/fakebin/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf '%s token=%s\n' "${CLAUDE_CONFIG_DIR:-ordinary}" "${CLAUDE_CODE_OAUTH_TOKEN:-none}" >> "$FM_TEST_DIR/stores"
printf '%s\n' "$@" > "$FM_TEST_DIR/claude.log"
if grep -qxF -- "${CLAUDE_CONFIG_DIR:-ordinary}" "$FM_TEST_DIR/at-limit"; then
  cat "$FM_TEST_DIR/limit"
  exit 1
fi
cat "$FM_TEST_DIR/claude-out"
SH
  }

  dir=$(make_case limit-store bin/tool.sh)
  make_limited_claude "$dir"
  printf '%s\n' "$dir/eco" > "$dir/at-limit"
  CLAUDE_CODE_OAUTH_TOKEN='' FM_CONFIG_OVERRIDE="$dir/config" CLAUDE_CONFIG_DIR="$dir/eco" \
    run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 0 "$RC" "limit-store: a review at its limit must run on the other account: $ERR"
  [ "$(cat "$dir/stores")" = "$dir/eco token=none"$'\n'"ordinary token=none" ] || fail "limit-store: ran on $(cat "$dir/stores")"
  assert_contains "$ERR" 'at its usage limit, so the review runs again on the account in ordinary' "limit-store: the switch was not said"
  assert_contains "$OUT" 'for 0 findings on ' "limit-store: the review did not post"
  ! grep -qF -- "$dir/eco/CLAUDE.md" "$dir/claude.log" || fail "limit-store: the second run excluded the first store's CLAUDE.md"

  # A token hides the caller's account, so every account is tried without it.
  dir=$(make_case limit-token bin/tool.sh)
  make_limited_claude "$dir"
  printf 'ordinary\n%s\n' "$dir/unattended" > "$dir/at-limit"
  CLAUDE_CODE_OAUTH_TOKEN=secret FM_CONFIG_OVERRIDE="$dir/config" CLAUDE_CONFIG_DIR="$dir/unattended" \
    run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 0 "$RC" "limit-token: the review must move off the token's account: $ERR"
  [ "$(cat "$dir/stores")" = "$dir/unattended token=secret"$'\n'"$dir/eco token=none" ] || fail "limit-token: ran on $(cat "$dir/stores")"

  # Every account at its limit: no finding posts and the error says so.
  dir=$(make_case limit-all bin/tool.sh)
  make_limited_claude "$dir"
  printf 'ordinary\n%s\n' "$dir/eco" > "$dir/at-limit"
  CLAUDE_CODE_OAUTH_TOKEN='' FM_CONFIG_OVERRIDE="$dir/config" CLAUDE_CONFIG_DIR='' \
    run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 1 "$RC" "limit-all: a review with no account left must fail"
  assert_contains "$ERR" 'at a usage limit on every Claude account config/account-drain names' "limit-all: got '$ERR'"
  [ "$(jq length "$dir/comments.json")" = 0 ] || fail "limit-all: something posted for a review that never ran"

  # Any other failure, and a home that names no accounts, runs once.
  dir=$(make_case limit-other-failure bin/tool.sh)
  make_limited_claude "$dir"
  printf 'ordinary\n' > "$dir/at-limit"
  printf 'API Error: overloaded\n' > "$dir/limit"
  CLAUDE_CODE_OAUTH_TOKEN='' FM_CONFIG_OVERRIDE="$dir/config" CLAUDE_CONFIG_DIR='' \
    run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 1 "$RC" "limit-other-failure: another failure must fail the review"
  [ "$(wc -l < "$dir/stores" | tr -d ' ')" = 1 ] || fail "limit-other-failure: another failure was retried"
  dir=$(make_case limit-unconfigured bin/tool.sh)
  make_limited_claude "$dir"
  printf 'ordinary\n' > "$dir/at-limit"
  rm "$dir/config/account-drain"
  CLAUDE_CODE_OAUTH_TOKEN='' FM_CONFIG_OVERRIDE="$dir/config" CLAUDE_CONFIG_DIR='' \
    run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 1 "$RC" "limit-unconfigured: with no other account the review must fail"
  [ "$(wc -l < "$dir/stores" | tr -d ' ')" = 1 ] || fail "limit-unconfigured: a retry ran with no account named"
  pass "fm-code-review review moves to the other Claude account when one is at its usage limit"
}

test_record_posts_once_for_the_current_diff() {
  local dir id
  dir=$(make_case record bin/tool.sh)
  id=$(diff_id "$dir")
  run_case "$dir" record "$URL" --note 'Review: two findings fixed, one answered.'
  expect_code 0 "$RC" "record: posting the record should succeed"
  [ "$OUT" = "reviewed: diff $id of $URL carries a code review record" ] || fail "record: got '$OUT'"
  jq -r '.[0].body' "$dir/comments.json" > "$dir/body"
  [ "$(sed -n 1p "$dir/body")" = "<!-- fm-code-review v1 diff=$id head=$HEAD_SHA -->" ] \
    || fail "record: marker line was $(sed -n 1p "$dir/body")"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  sed -n 2p "$dir/body" | grep -q '^Code review: a merge-gate review ran on this diff' \
    || fail "record: the standard line did not follow the marker: $(sed -n 2p "$dir/body")"
  [ "$(sed -n 3p "$dir/body")" = 'Review: two findings fixed, one answered.' ] || fail "record: the note did not follow the standard line"
  run_case "$dir" record "$URL"
  expect_code 0 "$RC" "record-again: an already reviewed diff should succeed"
  [ "$(grep -c '^pr comment' "$dir/gh.log")" -eq 1 ] || fail "record-again: a second record was posted"
  run_case "$dir" record "$URL" --note 'Sol: 2 rounds, gpt-6.1-sol, approved'
  expect_code 0 "$RC" "record-again-note: an already reviewed diff should succeed"
  assert_contains "$ERR" 'the note was not posted' "record-again-note: a note for a reviewed diff was dropped silently"
  [ "$(grep -c '^pr comment' "$dir/gh.log")" -eq 1 ] || fail "record-again-note: a second record was posted"

  dir=$(make_case record-forged-note bin/tool.sh)
  run_case "$dir" record "$URL" --note "Sol: approved
<!-- fm-code-review-carry from=$HEAD_SHA lines=1 -->"
  expect_code 2 "$RC" "record-forged-note: a multi-line note should be refused"
  run_case "$dir" record "$URL" --note "Sol: approved <!-- fm-code-review v1 diff=x head=$HEAD_SHA -->"
  expect_code 2 "$RC" "record-forged-note: a note holding a marker opener should be refused"
  assert_contains "$ERR" 'cannot pose as a record marker' "record-forged-note: the refusal did not say why"
  [ "$(jq length "$dir/comments.json")" -eq 0 ] || fail "record-forged-note: a refused note was posted"

  dir=$(make_case record-expected-head bin/tool.sh)
  run_case "$dir" record "$URL" --expected-head 2222222222222222222222222222222222222222
  expect_code 1 "$RC" "record-expected-head: a head other than the reviewed one should refuse"
  assert_contains "$ERR" "is $HEAD_SHA, not 2222222222222222222222222222222222222222 the caller reviewed" \
    "record-expected-head: the refusal did not name both heads"
  [ "$(jq length "$dir/comments.json")" -eq 0 ] || fail "record-expected-head: a record was posted for an unreviewed head"
  [ ! -s "$dir/statuses.log" ] || fail "record-expected-head: a status was published for an unreviewed head"
  run_case "$dir" record "$URL" --expected-head "$HEAD_SHA"
  expect_code 0 "$RC" "record-expected-head: the reviewed head should record: $ERR"
  [ "$(jq length "$dir/comments.json")" -eq 1 ] || fail "record-expected-head: the record at the reviewed head was not posted"
  run_case "$dir" record "$URL" --expected-head nothex
  expect_code 2 "$RC" "record-expected-head: a malformed head should be a usage error"

  dir=$(make_case record-fails bin/tool.sh)
  : > "$dir/comment-fail"
  run_case "$dir" record "$URL"
  expect_code 1 "$RC" "record-fails: a failed post should exit 1"
  assert_contains "$ERR" 'could not post the code review record' "record-fails: error did not say why"
  pass "fm-code-review record posts one record for the current diff and reads it back"
}

# Arjun's 2026-11-10 ruling: no tier exempts a pull request, so under a table
# every one is reviewed, the table's tinker paths and seed/ included.
# The review tier (Arjun, 2026-12-10, review redesign spec item 1) comes from
# the fleet's classifier alone, given the changed files and their statuses: a
# low tier is exempt and publishes a success saying so, every failure to read
# it is high, and a pull request that edits its own gate files is high.
# A Skills page switch-only pull request is exempt on the live store's word, and
# every doubt leaves it standard.
test_status_exempts_a_switch_only_pull_request() {
  local dir store head base mode want repo before
  for mode in proven hook refused branch fork repository missing moved; do
    dir=$(make_case "switch-$mode" skills/drive/SKILL.md)
    write_table "$dir"
    make_remote "$dir" skills/drive/SKILL.md
    head=$(git --git-dir="$dir/remote.git" rev-parse refs/pull/12/head)
    base=$(git --git-dir="$dir/remote.git" merge-base main "$head")
    printf '%s\n' "$head" > "$dir/head"
    printf 'false\tfleet/skill-switches-abc\n' > "$dir/head-ref"
    store="$dir/store"
    git clone --quiet --no-checkout -b main "$dir/remote.git" "$store"
    mkdir -p "$store/scripts"
    # shellcheck disable=SC2016 # the stand-in expands these when it runs
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/switch.log"\nexit "$(cat "%s/switch-rc")"\n' "$dir" "$dir" \
      > "$store/scripts/skills-switch"
    chmod +x "$store/scripts/skills-switch"
    echo 0 > "$dir/switch-rc"
    repo=example/repo
    want=1
    case $mode in
      proven|hook) want=0 ;;
      refused) echo 1 > "$dir/switch-rc" ;;
      branch) printf 'false\tfm/change\n' > "$dir/head-ref" ;;
      fork) printf 'true\tfleet/skill-switches-abc\n' > "$dir/head-ref" ;;
      repository) repo=arjmad/skills ;;
      missing) rm "$store/scripts/skills-switch" ;;
      moved) printf '%s\n%s\n' "$head" "$HEAD_SHA" > "$dir/heads" ;;
    esac
    before=$(find "$store" -type f -not -path '*/scripts/*' -exec cksum {} + | sort)
    if [ "$mode" = hook ]; then
      GIT_DIR="$dir/remote-work/.git" FM_SKILLS_STORE="$store" FM_SKILLS_REPOSITORY="$repo" run_case "$dir" status "$URL"
    else
      FM_SKILLS_STORE="$store" FM_SKILLS_REPOSITORY="$repo" run_case "$dir" status "$URL"
    fi
    [ "$(find "$store" -type f -not -path '*/scripts/*' -exec cksum {} + | sort)" = "$before" ] || fail "switch-$mode: the live store changed"
    [ -z "$(ls -A "$dir/tmp")" ] || fail "switch-$mode: a scratch repository was left behind"
    expect_code "$want" "$RC" "switch-$mode: got '$OUT' ($ERR)"
    if [ "$want" = 0 ]; then
      [ "$OUT" = "exempt: $URL is low tier for review (it holds only the on and off switches Arjun applied on the Skills page), so it merges on its checks alone" ] \
        || fail "switch-proven: got '$OUT'"
      grep -qE -- "^--repository [^ ]*/proof\.git --verify $base $head\$" "$dir/switch.log" || fail "switch-proven: the store was asked '$(cat "$dir/switch.log")'"
    else
      assert_contains "$OUT" "is standard tier for review" "switch-$mode: got '$OUT'"
    fi
  done
  pass "fm-code-review status exempts a Skills page switch-only pull request on the live store's proof, and nothing else"
}

test_status_reads_the_review_tier() {
  local dir id
  dir=$(make_case tier-standard hosts/thor/homebrew.nix)
  jq -c '.[0] += {status: "renamed", changes: 4, previous_filename: "hosts/thor/old.nix"}' "$dir/files.json" \
    > "$dir/files.next" && mv "$dir/files.next" "$dir/files.json"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "tier-standard: a standard pull request needs a review"
  id=$(diff_id "$dir")
  [ "$OUT" = "unreviewed: diff $id of $URL is standard tier for review (the test table names it standard), and carries no code review record for it" ] \
    || fail "tier-standard: got '$OUT' ($ERR)"
  [ "$(cat "$dir/risk-tier.log")" = "--review example/repo --files $(sed -n 's/^--review example\/repo --files //p' "$dir/risk-tier.log")" ] \
    || fail "tier-standard: the classifier was not asked for the review tier: $(cat "$dir/risk-tier.log")"
  [ "$(cat "$dir/risk-tier-files")" = "$(printf 'renamed\t4\thosts/thor/homebrew.nix\thosts/thor/old.nix')" ] \
    || fail "tier-standard: the classifier did not get each file's status, size and old name: $(cat "$dir/risk-tier-files")"
  [ -z "$(ls -A "$dir/tmp")" ] || fail "tier-standard: a scratch file was left behind"

  # Low: exempt, a success status that says why, and no record.
  dir=$(make_case tier-low docs/guide.md)
  printf 'low: every changed path is low for example/repo: docs/guide.md\n' > "$dir/tier"
  run_case "$dir" status "$URL"
  expect_code 0 "$RC" "tier-low: a low pull request is exempt: $OUT $ERR"
  [ "$OUT" = "exempt: $URL is low tier for review (every changed path is low for example/repo: docs/guide.md), so it merges on its checks alone" ] \
    || fail "tier-low: got '$OUT'"
  run_case "$dir" publish "$URL"
  expect_code 0 "$RC" "tier-low: publish should post the exempt status: $ERR"
  assert_grep "state=success context=review description=exempt: low review tier, so it merges on its checks alone" \
    "$dir/statuses.log" "tier-low: the published status did not say the tier exempts it"
  run_case "$dir" record "$URL"
  expect_code 0 "$RC" "tier-low: record on a low pull request needs nothing: $ERR"
  [ "$(jq length "$dir/comments.json")" = 0 ] || fail "tier-low: a record posted on a low pull request"

  # Low but editing its own gate file: high, never exempt, in every gate
  # self-edit mode, and so is a low pull request whose gate files cannot be
  # listed.
  for mode in observe off enforce; do
    dir=$(make_case "tier-low-gate-$mode" REVIEW.md)
    gate_mode "$dir" "$mode"
    printf 'low: every changed path is low for example/repo: REVIEW.md\n' > "$dir/tier"
    run_case "$dir" status "$URL"
    expect_code 1 "$RC" "tier-low-gate-$mode: a gate edit is never exempt"
    assert_contains "$OUT" "is high tier for review (it edits its own gate files (REVIEW.md))" "tier-low-gate-$mode: got '$OUT'"
  done
  for mode in observe off; do
    dir=$(make_case "tier-low-unlisted-$mode" docs/guide.md)
    gate_mode "$dir" "$mode"
    printf 'low: every changed path is low for example/repo: docs/guide.md\n' > "$dir/tier"
    : > "$dir/contents-fail"
    run_case "$dir" status "$URL"
    expect_code 1 "$RC" "tier-low-unlisted-$mode: a low pull request whose gate files cannot be listed is not exempt"
    assert_contains "$OUT" "is high tier for review (read as high, because its gate files could not be listed: check.sh on its base branch could not be read)" \
      "tier-low-unlisted-$mode: got '$OUT'"
  done

  # No classifier, an answer that is no tier, an unreadable file list, or a
  # list at GitHub's cap: high, with a warning, never exempt.
  dir=$(make_case tier-none docs/guide.md)
  FM_RISK_TIER="$dir/nowhere/risk-tier" run_case "$dir" status "$URL"
  expect_code 1 "$RC" "tier-none: with no classifier the pull request needs a review"
  assert_contains "$OUT" "is high tier for review (read as high, because the fleet's classifier $dir/nowhere/risk-tier is not an executable file)" \
    "tier-none: got '$OUT'"
  assert_contains "$ERR" "warning: the review tier of $URL reads as high" "tier-none: no warning"
  printf 'risk-tier: the table does not parse\n' > "$dir/tier"
  printf '2\n' > "$dir/tier-rc"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "tier-garbled: a classifier that gives no tier leaves a review"
  assert_contains "$OUT" "is high tier for review (read as high, because the fleet's classifier" "tier-garbled: got '$OUT'"
  rm "$dir/tier" "$dir/tier-rc"
  : > "$dir/files-fail"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "tier-files: an unreadable file list leaves a review"
  assert_contains "$OUT" "is high tier for review (read as high, because its changed files could not be read)" "tier-files: got '$OUT'"
  rm "$dir/files-fail"
  printf 'low: all low\n' > "$dir/tier"
  jq -nc '[range(3000) | {filename: "docs/f\(.).md"}]' > "$dir/files.json"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "tier-cap: a file list at GitHub's cap leaves a review"
  assert_contains "$OUT" "is high tier for review (read as high, because GitHub lists at most 3000 changed files" "tier-cap: got '$OUT'"

  # A repository's own risk-tiers.toml decides nothing; only the fleet's
  # classifier does.
  dir=$(make_case table-tinker hosts/thor/homebrew.nix)
  gate_mode "$dir" off
  write_table "$dir"
  make_remote "$dir" hosts/thor/homebrew.nix
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "table-tinker: a pull request its own table calls tinker still takes the fleet's tier"
  id=$(diff_id "$dir")
  [ "$OUT" = "unreviewed: diff $id of $URL is standard tier for review (the test table names it standard), and carries no code review record for it" ] \
    || fail "table-tinker: got '$OUT' ($ERR)"
  assert_no_grep 'risk-tiers.toml' "$dir/gh.log" "table-tinker: status read the repository's own table"

  dir=$(make_case table-seed seed/ads.json)
  write_table "$dir"
  make_remote "$dir" seed/ads.json
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "table-seed: a seed/ pull request under a table needs a review"

  dir=$(make_case table-shared hooks/pre-push)
  write_table "$dir"
  make_remote "$dir" hooks/pre-push
  run_case "$dir" record "$URL"
  expect_code 0 "$RC" "table-shared: recording a tabled pull request's review should succeed"
  assert_contains "$OUT" 'reviewed: diff' "table-shared: record read back '$OUT'"
  [ -z "$(ls -A "$dir/tmp")" ] || fail "table-shared: a scratch file was left behind"
  pass "fm-code-review status takes the review tier from the fleet's classifier: low is exempt, a failure or a gate edit is high"
}

# Only a carry reads the table, so an unreadable one leaves status and a full
# record standing and refuses only the carry.
test_unreadable_table_refuses_only_a_carry() {
  local dir id
  dir=$(make_case table-unknown hosts/thor/a.nix)
  write_table "$dir"
  make_remote "$dir" hosts/thor/a.nix
  : > "$dir/table-fail"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "table-unknown: status must not need the table: $ERR"
  assert_no_grep 'risk-tiers.toml' "$dir/gh.log" "table-unknown: status read the table"
  id=$(diff_id "$dir")
  run_case "$dir" record "$URL"
  expect_code 0 "$RC" "table-unknown: a full record must not need the table: $ERR"
  [ "$OUT" = "reviewed: diff $id of $URL carries a code review record" ] || fail "table-unknown: record read back '$OUT'"

  dir=$(make_case table-unknown-carry bin/tool.sh)
  full_record "$dir" "$REVIEWED_HEAD"
  write_compare "$dir" ahead 'bin/tool.sh 4'
  : > "$dir/table-fail"
  run_case "$dir" record "$URL" --carry
  expect_code 2 "$RC" "table-unknown-carry: a carry must fail closed on an unreadable table"
  assert_contains "$ERR" 'keeps a risk-tiers.toml on main' "table-unknown-carry: error did not say why"
  pass "an unreadable risk-tiers.toml refuses only a carry, never status or a full record"
}

# A previous branch-prefix exception must never bypass the gate check.
test_status_checks_gate_edits_on_every_branch() {
  local dir
  dir=$(make_case inf-table hosts/thor/a.nix check.sh)
  gate_mode "$dir" enforce
  write_table "$dir"
  make_remote "$dir" hosts/thor/a.nix check.sh
  printf 'false\tinf/edit-gate\n' > "$dir/head-ref"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "gate edit requires review on every branch: $ERR"
  assert_contains "$OUT" "high tier" "a gate edit must get a high review tier"
  pass "branch names cannot bypass gate review"
}

# The `review` commit status branch protection can require: posted at the head
# the verdict was read for, never at a head that moved meanwhile.
test_publish_posts_the_review_status_at_the_head() {
  local dir id
  dir=$(make_case publish bin/tool.sh)
  id=$(diff_id "$dir")
  run_case "$dir" publish "$URL"
  expect_code 1 "$RC" "publish: an unreviewed pull request should exit 1"
  [ "$OUT" = "unreviewed: diff $id of $URL is standard tier for review (the test table names it standard), and carries no code review record for it" ] \
    || fail "publish: status line was '$OUT'"
  assert_contains "$ERR" "published: review left unposted at $HEAD_SHA" "publish: no published line"
  [ ! -s "$dir/statuses.log" ] || fail "publish: an unreviewed head with no review status should get none"

  run_case "$dir" record "$URL"
  expect_code 0 "$RC" "publish-record: a record should publish success: $ERR"
  assert_contains "$ERR" "published: review success at $HEAD_SHA" "publish-record: record did not publish"
  [ "$(tail -n 1 "$dir/statuses.log")" = "repos/example/repo/statuses/$HEAD_SHA state=success context=review description=reviewed: a code review record covers diff ${id:0:12}" ] \
    || fail "publish-record: posted '$(tail -n 1 "$dir/statuses.log")'"
  run_case "$dir" record "$URL"
  expect_code 0 "$RC" "publish-record-again: a record needing nothing new still publishes"
  [ "$(wc -l < "$dir/statuses.log")" -eq 2 ] || fail "publish-record-again: expected a second post"
  run_case "$dir" publish "$URL"
  expect_code 0 "$RC" "publish-reviewed: a reviewed pull request should exit 0"
  [ "$(tail -n 1 "$dir/statuses.log" | sed 's/ description=.*//')" = "repos/example/repo/statuses/$HEAD_SHA state=success context=review" ] \
    || fail "publish-reviewed: posted '$(tail -n 1 "$dir/statuses.log")'"
  # The diff changes under the same head: the earlier success is replaced.
  sed 's/^+echo new$/+echo newer/' "$dir/diff" > "$dir/diff.next" && mv "$dir/diff.next" "$dir/diff"
  run_case "$dir" publish "$URL"
  expect_code 1 "$RC" "publish-stale: a changed diff should read unreviewed"
  [ "$(tail -n 1 "$dir/statuses.log")" = "repos/example/repo/statuses/$HEAD_SHA state=pending context=review description=unreviewed: run fm-code-review.sh review, then record" ] \
    || fail "publish-stale: posted '$(tail -n 1 "$dir/statuses.log")'"

  dir=$(make_case publish-status-unreadable bin/tool.sh)
  : > "$dir/commit-status-fail"
  run_case "$dir" publish "$URL"
  expect_code 1 "$RC" "publish-status-unreadable: an unreviewed pull request should exit 1"
  assert_grep 'state=pending context=review' "$dir/statuses.log" "publish-status-unreadable: an unreadable status must be overwritten with pending"

  # A seed/ and Markdown-only pull request is reviewed like any other.
  dir=$(make_case publish-paths seed/a.json README.md)
  run_case "$dir" publish "$URL"
  expect_code 1 "$RC" "publish-paths: a seed and Markdown-only pull request should read unreviewed"
  [ ! -s "$dir/statuses.log" ] || fail "publish-paths: posted '$(cat "$dir/statuses.log")'"

  dir=$(make_case publish-inf bin/tool.sh)
  printf 'false\tinf/x\n' > "$dir/head-ref"
  run_case "$dir" publish "$URL"
  expect_code 1 "$RC" "publish: branch prefix bypassed review"
  [ ! -s "$dir/statuses.log" ] || fail "unreviewed branch posted success"

  dir=$(make_case publish-moved bin/tool.sh)
  jq -nc --arg b "<!-- fm-code-review v1 diff=$(diff_id "$dir") head=$HEAD_SHA -->" \
    '[{author_association: "OWNER", body: $b}]' > "$dir/comments.json"
  printf '%s\n' "$HEAD_SHA" eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee > "$dir/heads"
  run_case "$dir" publish "$URL"
  expect_code 2 "$RC" "publish-moved: a head that moved must post nothing"
  assert_contains "$ERR" 'moved from' "publish-moved: error did not say why"
  [ ! -s "$dir/statuses.log" ] || fail "publish-moved: a status was posted for a moved head"

  dir=$(make_case publish-unreadable bin/tool.sh)
  printf 'could not find pull request diff: HTTP 401: Bad credentials\n' > "$dir/diff-fail"
  run_case "$dir" publish "$URL"
  expect_code 2 "$RC" "publish-unreadable: an unreadable state must post nothing"
  [ ! -s "$dir/statuses.log" ] || fail "publish-unreadable: a status was posted for an unreadable state"

  dir=$(make_case publish-refused bin/tool.sh)
  : > "$dir/statuses-fail"
  run_case "$dir" record "$URL"
  expect_code 0 "$RC" "publish-refused-record: a record whose status does not post still stands"
  assert_contains "$ERR" 'the record stands, but the review status was not posted' "publish-refused-record: no warning"
  [ "$(jq length "$dir/comments.json")" -eq 1 ] || fail "publish-refused-record: the record itself should stand"
  run_case "$dir" publish "$URL"
  expect_code 2 "$RC" "publish-refused: a status GitHub refuses should exit 2"
  pass "fm-code-review publish posts the review status at the head it read, and record publishes it"
}

# A trusted full record for an earlier diff at <head>, plus optional extra
# comment bodies. Args: dir head [body...]
REVIEWED_HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
OLD_DIFF=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
full_record() {
  local dir=$1 head=$2
  shift 2
  jq -c --arg b "<!-- fm-code-review v1 diff=$OLD_DIFF head=$head -->
Code review: ran." '. + [{author_association: "OWNER", body: $b}]' "$dir/comments.json" > "$dir/comments.next"
  mv "$dir/comments.next" "$dir/comments.json"
}

# The compare between the reviewed head and the PR head: status, then one
# "path changes [none]" argument per file ("none" means no text patch).
# Args: dir status file...
write_compare() {
  local dir=$1 status=$2 spec
  shift 2
  for spec in "$@"; do printf '%s\n' "$spec"; done \
    | jq -R 'split(" ") | {filename: .[0], changes: (.[1] | tonumber)} + (if .[2] == "none" then {} else {patch: "@@"} end)' \
    | jq -sc --arg s "$status" '{status: $s, files: .}' > "$dir/compare.json"
}

test_record_carry_covers_a_small_follow_up() {
  local dir id
  dir=$(make_case carry-small bin/tool.sh)
  id=$(diff_id "$dir")
  full_record "$dir" "$REVIEWED_HEAD"
  write_compare "$dir" ahead 'bin/tool.sh 4' 'tests/tool.test.sh 6' 'docs/guide.md 80'
  run_case "$dir" record "$URL" --carry --note 'Sol: 1 round, gpt-6.1-sol, approved'
  expect_code 0 "$RC" "carry-small: ten changed lines outside exempt paths should carry"
  [ "$OUT" = "reviewed: diff $id of $URL carries a code review record" ] || fail "carry-small: got '$OUT'"
  assert_grep "api repos/example/repo/compare/$REVIEWED_HEAD...$HEAD_SHA" "$dir/gh.log" "carry-small: did not compare the reviewed head with the PR head"
  jq -r '.[-1].body' "$dir/comments.json" > "$dir/body"
  [ "$(sed -n 1p "$dir/body")" = "<!-- fm-code-review v1 diff=$id head=$HEAD_SHA -->" ] || fail "carry-small: marker line was $(sed -n 1p "$dir/body")"
  [ "$(sed -n 2p "$dir/body")" = "<!-- fm-code-review-carry from=$REVIEWED_HEAD lines=10 -->" ] || fail "carry-small: carry line was $(sed -n 2p "$dir/body")"
  sed -n 3p "$dir/body" | grep -q "^Code review carried from the full review recorded at $REVIEWED_HEAD" \
    || fail "carry-small: the carry's standard line was $(sed -n 3p "$dir/body")"
  [ "$(sed -n 4p "$dir/body")" = 'Sol: 1 round, gpt-6.1-sol, approved' ] || fail "carry-small: the note did not follow the carry's standard line"
  run_case "$dir" status "$URL"
  expect_code 0 "$RC" "carry-small: a carried record must read as reviewed"

  dir=$(make_case carry-exempt bin/tool.sh)
  full_record "$dir" "$REVIEWED_HEAD"
  write_compare "$dir" ahead 'docs/fork-decisions.md 400' 'data/x.csv 900'
  run_case "$dir" record "$URL" --carry
  expect_code 0 "$RC" "carry-exempt: an exempt-only follow-up of any size should carry"
  pass "fm-code-review record --carry carries the last full review over a small or exempt-only follow-up"
}

test_record_carry_refuses_what_it_cannot_cover() {
  local dir
  dir=$(make_case carry-none bin/tool.sh)
  write_compare "$dir" ahead 'bin/tool.sh 1'
  run_case "$dir" record "$URL" --carry
  expect_code 1 "$RC" "carry-none: a PR with no full record has nothing to carry"
  assert_contains "$ERR" 'no full code review record to carry' "carry-none: error did not say why"

  dir=$(make_case carry-large bin/tool.sh)
  full_record "$dir" "$REVIEWED_HEAD"
  write_compare "$dir" ahead 'bin/tool.sh 6' 'bin/other.sh 5' 'README.md 50'
  run_case "$dir" record "$URL" --carry
  expect_code 1 "$RC" "carry-large: eleven changed lines outside exempt paths must not carry"
  assert_contains "$ERR" 'changes 11 counted lines, more than the carry cap of 10' "carry-large: error did not name the count and cap"

  dir=$(make_case carry-rebased bin/tool.sh)
  full_record "$dir" "$REVIEWED_HEAD"
  write_compare "$dir" diverged 'bin/tool.sh 1'
  run_case "$dir" record "$URL" --carry
  expect_code 1 "$RC" "carry-rebased: a head that does not descend from the reviewed head must not carry"
  assert_contains "$ERR" 'does not descend from the reviewed head' "carry-rebased: error did not say why"

  dir=$(make_case carry-identical bin/tool.sh)
  full_record "$dir" "$HEAD_SHA"
  write_compare "$dir" identical
  run_case "$dir" record "$URL" --carry
  expect_code 1 "$RC" "carry-identical: a changed diff at the reviewed head (the base moved) must not carry"
  assert_contains "$ERR" 'its diff changed only because the base moved' "carry-identical: error did not say why"

  dir=$(make_case carry-rename-in bin/tool.sh)
  full_record "$dir" "$REVIEWED_HEAD"
  write_compare "$dir" ahead 'bin/helper.sh 1'
  jq -c '.files[0].previous_filename = "notes/helper.md"' "$dir/compare.json" > "$dir/compare.next" && mv "$dir/compare.next" "$dir/compare.json"
  run_case "$dir" record "$URL" --carry
  expect_code 1 "$RC" "carry-rename-in: a file renamed from an exempt path into code must not carry"
  assert_contains "$ERR" 'whole content is new to review' "carry-rename-in: error did not say why"

  dir=$(make_case carry-moved bin/tool.sh)
  full_record "$dir" "$REVIEWED_HEAD"
  write_compare "$dir" ahead 'bin/tool.sh 1'
  printf '%s\n' "$HEAD_SHA" "$HEAD_SHA" eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee > "$dir/heads"
  run_case "$dir" record "$URL" --carry
  expect_code 1 "$RC" "carry-moved: a head that moves while the carry is measured must not carry"
  assert_contains "$ERR" 'moved while the carry was measured' "carry-moved: error did not say why"

  dir=$(make_case carry-binary bin/tool.sh)
  full_record "$dir" "$REVIEWED_HEAD"
  write_compare "$dir" ahead 'bin/logo.png 0 none'
  run_case "$dir" record "$URL" --carry
  expect_code 1 "$RC" "carry-binary: a non-exempt change without a text patch must not carry"

  dir=$(make_case carry-renamed bin/tool.sh)
  full_record "$dir" "$REVIEWED_HEAD"
  write_compare "$dir" ahead 'docs/tool.md 1'
  jq -c '.files[0].previous_filename = "bin/tool.sh"' "$dir/compare.json" > "$dir/compare.next" && mv "$dir/compare.next" "$dir/compare.json"
  run_case "$dir" record "$URL" --carry
  expect_code 0 "$RC" "carry-renamed: a one-line rename out of code should count its old name and carry under the cap"
  assert_contains "$(jq -r '.[-1].body' "$dir/comments.json")" 'lines=1 -->' "carry-renamed: the rename's lines were not counted"

  dir=$(make_case carry-unreadable bin/tool.sh)
  full_record "$dir" "$REVIEWED_HEAD"
  run_case "$dir" record "$URL" --carry
  expect_code 2 "$RC" "carry-unreadable: a compare that cannot be read should exit 2"

  for dir in "$TMP_ROOT"/carry-none "$TMP_ROOT"/carry-large "$TMP_ROOT"/carry-rebased "$TMP_ROOT"/carry-identical \
    "$TMP_ROOT"/carry-rename-in "$TMP_ROOT"/carry-moved "$TMP_ROOT"/carry-binary "$TMP_ROOT"/carry-unreadable; do
    assert_no_grep 'pr comment' "$dir/gh.log" "$(basename "$dir"): a refused carry posted a record"
  done
  pass "fm-code-review record --carry refuses no full record, the cap, a rebase, an unchanged head, a rename into code, a moving head, an unmeasurable file, and an unreadable compare"
}

# Under a risk-tiers.toml no path is exempt, so a carry counts Markdown and
# data lines too.
test_record_carry_counts_every_path_under_a_table() {
  local dir
  dir=$(make_case carry-table seed/ads.json)
  write_table "$dir"
  make_remote "$dir" seed/ads.json
  full_record "$dir" "$REVIEWED_HEAD"
  write_compare "$dir" ahead 'AGENTS.md 400'
  run_case "$dir" record "$URL" --carry
  expect_code 1 "$RC" "carry-table: a large Markdown follow-up under a table must not carry"
  assert_contains "$ERR" 'changes 400 counted lines' "carry-table: the Markdown lines were not counted"
  write_compare "$dir" ahead 'AGENTS.md 3'
  run_case "$dir" record "$URL" --carry
  expect_code 0 "$RC" "carry-table: a small follow-up under a table should carry"
  pass "fm-code-review record --carry counts every path under a risk-tiers.toml"
}

# A carry measures from the last full review, never from an earlier carry, so
# a chain of small carries cannot add up past the cap unreviewed.
test_record_carry_measures_from_the_last_full_review() {
  local dir carried=cccccccccccccccccccccccccccccccccccccccc
  dir=$(make_case carry-chain bin/tool.sh)
  full_record "$dir" "$REVIEWED_HEAD"
  jq -c --arg b "<!-- fm-code-review v1 diff=$OLD_DIFF head=$carried -->
<!-- fm-code-review-carry from=$REVIEWED_HEAD lines=9 -->
Carried." '. + [{author_association: "OWNER", body: $b}]' "$dir/comments.json" > "$dir/comments.next"
  mv "$dir/comments.next" "$dir/comments.json"
  jq -c '. + [{author_association: "NONE", body: "<!-- fm-code-review v1 diff=\($d) head=\($h) -->"}]' \
    --arg d "$OLD_DIFF" --arg h dddddddddddddddddddddddddddddddddddddddd "$dir/comments.json" > "$dir/comments.next"
  mv "$dir/comments.next" "$dir/comments.json"
  write_compare "$dir" ahead 'bin/tool.sh 3'
  run_case "$dir" record "$URL" --carry
  expect_code 0 "$RC" "carry-chain: the follow-up within the cap should carry"
  assert_grep "api repos/example/repo/compare/$REVIEWED_HEAD...$HEAD_SHA" "$dir/gh.log" "carry-chain: did not measure from the last full review"
  assert_no_grep "compare/$carried" "$dir/gh.log" "carry-chain: measured from an earlier carry"
  assert_no_grep "compare/dddd" "$dir/gh.log" "carry-chain: measured from an untrusted author's record"
  pass "fm-code-review record --carry measures from the last trusted full review, not an earlier carry"
}

# The gate self-edit rule (docs/fork-decisions/2026-11-17-gate-self-edit.md).
# Args: dir mode
gate_mode() {
  mkdir -p "$1/config"
  printf '%s\n' "$2" > "$1/config/gate-self-edit"
}

# A trusted record comment for the case's current diff. Args: dir [extra line]
gate_record() {
  local dir=$1 body
  body="<!-- fm-code-review v1 diff=$(diff_id "$dir") head=$HEAD_SHA -->
Code review: ran."
  [ "$#" -lt 2 ] || body="$body
$2"
  jq -c --arg b "$body" '. + [{author_association: "OWNER", body: $b}]' "$dir/comments.json" > "$dir/comments.next"
  mv "$dir/comments.next" "$dir/comments.json"
}

test_gate_self_edit_observe_keeps_verdicts_and_notes_would_block() {
  local dir id
  # Observe is the default: no config/gate-self-edit at all.
  dir=$(make_case gate-observe check.sh)
  gate_record "$dir"
  id=$(diff_id "$dir")
  run_case "$dir" status "$URL"
  expect_code 0 "$RC" "gate-observe: observe mode must keep the reviewed verdict"
  [ "$(printf '%s\n' "$OUT" | sed -n 1p)" = "reviewed: diff $id of $URL carries a code review record" ] \
    || fail "gate-observe: the first status line changed: $OUT"
  [ "$(printf '%s\n' "$OUT" | sed -n 2p)" = "gate-observe: $URL edits its own gate files (check.sh) and no code review record for its current diff states what the gate change loosens or tightens; enforce mode would refuse its merge until record --gate posts one" ] \
    || fail "gate-observe: the would-block line is wrong: $OUT"

  run_case "$dir" record "$URL" --gate 'tightens: adds the shellcheck step; nothing loosened'
  expect_code 0 "$RC" "gate-observe: record --gate on a reviewed diff must post the statement: $ERR"
  [ "$OUT" = "reviewed: diff $id of $URL carries a code review record stating its gate change" ] \
    || fail "gate-observe: after the statement status still notes the gate: $OUT"
  jq -r '.[-1].body' "$dir/comments.json" | grep -qx 'Gate change: tightens: adds the shellcheck step; nothing loosened' \
    || fail "gate-observe: the record does not carry the statement line: $(jq -r '.[-1].body' "$dir/comments.json")"
  # The diff already had its full record, so the statement claims no review.
  jq -r '.[-1].body' "$dir/comments.json" | grep -qx '<!-- fm-code-review-gate -->' \
    || fail "gate-observe: a statement at a reviewed diff posed as a new review: $(jq -r '.[-1].body' "$dir/comments.json")"

  # A REVIEW.md-only pull request is reviewed like any other, and is noted.
  dir=$(make_case gate-observe-prose REVIEW.md)
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "gate-observe-prose: a REVIEW.md-only PR must need a review"
  case "$OUT" in
    "unreviewed: "*$'\n'"gate-observe: $URL edits its own gate files (REVIEW.md) "*) ;;
    *) fail "gate-observe-prose: got '$OUT'" ;;
  esac

  # A diff its carry covers gets a statement-only record: it neither poses
  # as a full review nor re-measures the carry, which a rebase would break.
  dir=$(make_case gate-observe-carried check.sh)
  id=$(diff_id "$dir")
  full_record "$dir" "$REVIEWED_HEAD"
  write_compare "$dir" ahead 'check.sh 2'
  run_case "$dir" record "$URL" --carry
  expect_code 0 "$RC" "gate-observe-carried: the follow-up should carry: $ERR"
  run_case "$dir" record "$URL" --gate 'tightens: adds the shellcheck step; nothing loosened'
  expect_code 0 "$RC" "gate-observe-carried: record --gate on a carried diff must post: $ERR"
  [ "$OUT" = "reviewed: diff $id of $URL carries a code review record stating its gate change" ] \
    || fail "gate-observe-carried: got '$OUT'"
  jq -r '.[-1].body' "$dir/comments.json" > "$dir/body"
  [ "$(sed -n 2p "$dir/body")" = "<!-- fm-code-review-gate -->" ] \
    || fail "gate-observe-carried: the statement record is not statement-only: $(cat "$dir/body")"

  # The same holds when enforce mode reads the carried diff unreviewed for
  # want of the statement.
  dir=$(make_case gate-enforce-carried check.sh)
  id=$(diff_id "$dir")
  full_record "$dir" "$REVIEWED_HEAD"
  write_compare "$dir" ahead 'check.sh 2'
  run_case "$dir" record "$URL" --carry
  expect_code 0 "$RC" "gate-enforce-carried: the follow-up should carry in observe mode: $ERR"
  gate_mode "$dir" enforce
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "gate-enforce-carried: enforce mode must hold the carried diff for its statement"
  run_case "$dir" record "$URL" --gate 'tightens: adds the shellcheck step; nothing loosened'
  expect_code 0 "$RC" "gate-enforce-carried: record --gate on a carried diff must post: $ERR"
  jq -r '.[-1].body' "$dir/comments.json" > "$dir/body"
  [ "$(sed -n 2p "$dir/body")" = "<!-- fm-code-review-gate -->" ] \
    || fail "gate-enforce-carried: the statement record is not statement-only: $(cat "$dir/body")"

  # A pull request off the gate prints the one line as before.
  dir=$(make_case gate-observe-none bin/tool.sh src/check.sh docs/check.sh.md)
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "gate-observe-none: an ordinary unreviewed PR stays unreviewed"
  [ "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" = 1 ] || fail "gate-observe-none: a PR off the gate got a second line: $OUT"

  # An unreadable gate read is noted, never refused, in observe mode.
  dir=$(make_case gate-observe-unreadable check.sh)
  gate_record "$dir"
  : > "$dir/contents-fail"
  run_case "$dir" status "$URL"
  expect_code 0 "$RC" "gate-observe-unreadable: observe mode must not fail closed"
  assert_contains "$OUT" "gate-observe: the gate check of $URL could not run, because check.sh on its base branch could not be read" \
    "gate-observe-unreadable: the note did not say what could not be read"
  pass "fm-code-review observe mode keeps every verdict and notes a merge enforce mode would refuse"
}

# shellcheck disable=SC2016  # the check.sh lines are fixture text, not expansion
test_gate_self_edit_enforce_holds_until_the_record_states_the_change() {
  local dir id path
  dir=$(make_case gate-enforce-prose REVIEW.md)
  gate_mode "$dir" enforce
  id=$(diff_id "$dir")
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "gate-enforce-prose: a REVIEW.md-only PR must need a review in enforce mode"
  [ "$OUT" = "unreviewed: diff $id of $URL is high tier for review (it edits its own gate files (REVIEW.md)), and carries no code review record for it; it also edits its own gate files (REVIEW.md), so after its /code-review the record needs --gate <statement>" ] \
    || fail "gate-enforce-prose: got '$OUT'"

  # A plain record cannot pass the gate, nor can a carry, nor a statement
  # that names neither direction.
  run_case "$dir" record "$URL"
  expect_code 1 "$RC" "gate-enforce-record: record without --gate must be refused"
  assert_contains "$ERR" 'its record needs --gate' "gate-enforce-record: the refusal did not name --gate"
  run_case "$dir" record "$URL" --carry
  expect_code 1 "$RC" "gate-enforce-carry: a carry without --gate must be refused"
  [ "$(jq length "$dir/comments.json")" = 0 ] || fail "gate-enforce-record: a refused record posted anyway"
  run_case "$dir" record "$URL" --gate 'looks fine'
  expect_code 2 "$RC" "gate-enforce-vague: a statement without loosen or tighten is a usage error"
  run_case "$dir" record "$URL" --gate 'Nothing loosened: the rules only gain an item'
  expect_code 0 "$RC" "gate-enforce-stated: record --gate must pass the gate: $ERR"
  [ "$OUT" = "reviewed: diff $id of $URL carries a code review record stating its gate change" ] \
    || fail "gate-enforce-stated: got '$OUT'"

  # The statement must sit in a trusted record for the current diff.
  dir=$(make_case gate-enforce-split .github/workflows/ci.yml)
  gate_mode "$dir" enforce
  gate_record "$dir"
  jq -c '. + [{author_association: "OWNER", body: "Gate change: nothing loosened"},
    {author_association: "CONTRIBUTOR", body: ("<!-- fm-code-review v1 diff=" + $id + " head=" + $h + " -->\nGate change: nothing loosened")}]' \
    --arg id "$(diff_id "$dir")" --arg h "$HEAD_SHA" "$dir/comments.json" > "$dir/comments.next"
  mv "$dir/comments.next" "$dir/comments.json"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "gate-enforce-split: a statement apart from the record, or from a stranger, must not count"

  # Which paths are gate files: the fixed set, renames, and what the base
  # branch's check.sh sources literally.
  for path in check.sh .github/workflows/gate.yml .claude/skills/verify/SKILL.md .claude/skills/verify-shipping/run.sh scripts/lib.sh tests/helpers.sh; do
    dir=$(make_case "gate-enforce-path-${path//\//-}" "$path")
    gate_mode "$dir" enforce
    mkdir -p "$dir/base"
    printf '%s\n' '#!/usr/bin/env bash' '. "$REPO_ROOT/scripts/lib.sh"' "  source ./tests/helpers.sh # helpers" \
      '. "$(dirname "$0")/x.sh"' 'source /etc/profile' > "$dir/base/check.sh"
    run_case "$dir" status "$URL"
    expect_code 1 "$RC" "gate-enforce-path: $path must be a gate file"
    assert_contains "$OUT" "edits its own gate files ($path)" "gate-enforce-path: $path was not named"
  done
  for path in x.sh etc/profile .claude/skills/other/SKILL.md .github/workflows.md lib/check.sh; do
    dir=$(make_case "gate-enforce-off-${path//\//-}" "$path")
    gate_mode "$dir" enforce
    mkdir -p "$dir/base"
    printf '%s\n' '. "$(dirname "$0")/x.sh"' 'source /etc/profile' > "$dir/base/check.sh"
    gate_record "$dir"
    run_case "$dir" status "$URL"
    case "$OUT" in *"gate files"*) fail "gate-enforce-off: $path must not be a gate file: $OUT" ;; esac
  done
  dir=$(make_case gate-enforce-rename docs/ci.txt)
  gate_mode "$dir" enforce
  jq -c '.[0].previous_filename = ".github/workflows/ci.yml"' "$dir/files.json" > "$dir/files.next" && mv "$dir/files.next" "$dir/files.json"
  run_case "$dir" status "$URL"
  assert_contains "$OUT" "edits its own gate files (.github/workflows/ci.yml)" "gate-enforce-rename: a workflow renamed away was not a gate edit"

  # The base branch's check.sh decides, never the pull request's branch name.
  dir=$(make_case gate-enforce-base scripts/lib.sh)
  gate_mode "$dir" enforce
  printf 'release\n' > "$dir/base-ref"
  mkdir -p "$dir/base"
  printf '. scripts/lib.sh\n' > "$dir/base/check.sh"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "gate-enforce-base: the file the base check.sh sources must be a gate file"
  assert_grep 'contents/check.sh?ref=release ' "$dir/gh.log" "gate-enforce-base: check.sh was not read from the base branch"

  # Enforce fails closed on an unreadable gate read; off reads nothing.
  dir=$(make_case gate-enforce-unreadable check.sh)
  gate_mode "$dir" enforce
  : > "$dir/contents-fail"
  run_case "$dir" status "$URL"
  expect_code 2 "$RC" "gate-enforce-unreadable: enforce mode must fail closed"
  dir=$(make_case gate-off REVIEW.md)
  gate_mode "$dir" off
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "gate-off: off mode keeps the unreviewed verdict"
  [ "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" = 1 ] || fail "gate-off: off mode printed a note: $OUT"
  # Off mode asks for no statement, but the review tier still lists the gate
  # files, so a gate edit is high.
  assert_contains "$OUT" "is high tier for review (it edits its own gate files (REVIEW.md))" "gate-off: got '$OUT'"
  dir=$(make_case gate-typo REVIEW.md)
  gate_mode "$dir" enfroce
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "gate-typo: an unknown mode must enforce"
  assert_contains "$ERR" "reads 'enfroce', not off, observe, or enforce" "gate-typo: no warning named the bad mode"
  pass "fm-code-review enforce mode holds a gate edit until a trusted record for its diff states the change"
}

test_gate_self_edit_under_a_table() {
  local dir
  dir=$(make_case gate-table check.sh)
  gate_mode "$dir" enforce
  write_table "$dir"
  make_remote "$dir" check.sh
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "gate-table: a tabled PR that edits check.sh must not be reviewed without its statement: $ERR"
  assert_contains "$OUT" "edits its own gate files (check.sh)" "gate-table: the gate files were not named"
  pass "fm-code-review enforce mode holds a gate edit under a tier table too"
}

# shellcheck disable=SC2016  # the backticks are Markdown fences, not expansion
test_review_reads_review_md_from_the_base_branch() {
  local dir focus
  dir=$(make_case review-rules-none bin/tool.sh)
  make_claude "$dir"
  printf 'No defects.\n\n```json\n[]\n```\n' > "$dir/claude-out"
  run_case "$dir" args "$URL"
  focus=${OUT#"medium --comment $URL "}
  run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 0 "$RC" "review-rules-none: a base with no REVIEW.md should review as before: $ERR"
  # The focus line is followed by the review instructions, with no rules line.
  [ "$(grep -A1 '^11\. Severity: ' "$dir/claude.prompt" | sed -n 2p | cut -c1-14)" = 'How to review:' ] \
    || fail "review-rules-none: the prompt changed without a REVIEW.md: $(cat "$dir/claude.prompt")"
  ! grep -q '^Repository review rules' "$dir/claude.prompt" || fail "review-rules-none: the prompt carries rules no REVIEW.md gave"
  case "$focus" in *REVIEW.md*) fail "review-rules-none: the focus names a REVIEW.md that does not exist" ;; esac

  dir=$(make_case review-rules bin/tool.sh REVIEW.md)
  make_claude "$dir"
  printf 'No defects.\n\n```json\n[]\n```\n' > "$dir/claude-out"
  printf 'release\n' > "$dir/base-ref"
  mkdir -p "$dir/base"
  printf '%s\n' '# Review rules' '- When the diff touches bin/: every new script has a test.' > "$dir/base/REVIEW.md"
  # Its own REVIEW.md edit makes it high tier; --family keeps this to Claude.
  run_review "$dir" "$URL" --model claude-opus-5-5 --family claude
  expect_code 0 "$RC" "review-rules: the review should run with the base rules: $ERR"
  case "$(grep -A1 '^11\. Severity: ' "$dir/claude.prompt" | sed -n 2p)" in
    "Repository review rules: the REVIEW.md text below is as committed on the base branch release, with the files it includes in place; "*"Check only the items whose trigger matches this diff"*"REVIEW.md begins: # Review rules - When the diff touches bin/: every new script has a test. REVIEW.md ends.") ;;
    *) fail "review-rules: the prompt does not carry the base branch's REVIEW.md after the focus: $(cat "$dir/claude.prompt")" ;;
  esac
  assert_grep 'api repos/example/repo/contents/REVIEW.md?ref=release ' "$dir/gh.log" "review-rules: REVIEW.md was not read at the base branch"

  dir=$(make_case review-rules-unreadable bin/tool.sh)
  make_claude "$dir"
  printf 'No defects.\n\n```json\n[]\n```\n' > "$dir/claude-out"
  : > "$dir/contents-fail"
  run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 1 "$RC" "review-rules-unreadable: an unreadable REVIEW.md must fail the review"
  [ ! -e "$dir/claude.log" ] || fail "review-rules-unreadable: the review ran without its rules"
  pass "fm-code-review review hands the reviewer REVIEW.md from the base branch, and nothing when there is none"
}

# The prompt a review would run with. Args: dir; sets PROMPT.
# shellcheck disable=SC2016  # the backticks are Markdown fences, not expansion
review_prompt() {
  make_claude "$1"
  printf 'No defects.\n\n```json\n[]\n```\n' > "$1/claude-out"
  run_review "$1" "$URL" --model claude-opus-5-5
  PROMPT=$(cat "$1/claude.prompt" 2>/dev/null)
}

# shellcheck disable=SC2016  # the backticks are Markdown fences, not expansion
test_review_md_includes_follow_the_service_rules() {
  local dir i
  dir=$(make_case rules-includes bin/tool.sh)
  mkdir -p "$dir/base/.claude/skills/style"
  printf '%s\n' 'Root rule.' '@rules-a.md' '```' '@rules-b.md' '```' '@missing.md' '@sub/x.md' '@rules a.md' \
    '@.claude/skills/style/SKILL.md' > "$dir/base/REVIEW.md"
  printf '%s\n' 'Rule A.' '@rules-b.md' > "$dir/base/rules-a.md"
  printf 'Rule B.\n' > "$dir/base/rules-b.md"
  printf 'Skill rule.\n' > "$dir/base/.claude/skills/style/SKILL.md"
  review_prompt "$dir"
  expect_code 0 "$RC" "rules-includes: the review should run: $ERR"
  assert_contains "$PROMPT" 'REVIEW.md begins: Root rule. Rule A. @rules-b.md ``` @rules-b.md ``` @missing.md @sub/x.md @rules a.md Skill rule. REVIEW.md ends.' \
    "rules-includes: includes were not placed one level deep, outside fences, by plain name"

  # A fence closes only on its own marker, and trailing blanks or a CR line
  # ending still include.
  dir=$(make_case rules-fences bin/tool.sh)
  mkdir -p "$dir/base"
  printf '%s\n' '```' '~~~' '@rules-b.md' '```' '@rules-b.md  ' $'@rules-a.md\r' > "$dir/base/REVIEW.md"
  printf 'Rule A.\n' > "$dir/base/rules-a.md"
  printf 'Rule B.\n' > "$dir/base/rules-b.md"
  review_prompt "$dir"
  expect_code 0 "$RC" "rules-fences: the review should run: $ERR"
  assert_contains "$PROMPT" 'REVIEW.md begins: ``` ~~~ @rules-b.md ``` Rule B. Rule A. REVIEW.md ends.' \
    "rules-fences: a mixed fence or a trailing blank changed what was included"

  # The business repository's shape: the checklist lives only in root files
  # pulled in by blank-line-separated @review-*.md lines.
  dir=$(make_case rules-business bin/tool.sh)
  mkdir -p "$dir/base"
  printf '%s\n' '# Review instructions' '' 'Check only the items whose trigger matches the diff.' '' \
    '@review-browser-labels.md' '' '@review-sync-stock.md' '' '@review-runner-mail.md' > "$dir/base/REVIEW.md"
  printf '%s\n' '### B1. A label is bought once' '- **Trigger:** `labels/`.' > "$dir/base/review-browser-labels.md"
  printf '%s\n' '### S1. A zero nobody counted is never pushed' '- **Trigger:** `sync/cycle.py`.' > "$dir/base/review-sync-stock.md"
  printf '%s\n' '### M1. A customer mail is sent once' '- **Trigger:** `mail/`.' > "$dir/base/review-runner-mail.md"
  review_prompt "$dir"
  expect_code 0 "$RC" "rules-business: the review should run: $ERR"
  for item in '### B1. A label is bought once' '### S1. A zero nobody counted is never pushed' '### M1. A customer mail is sent once'; do
    assert_contains "$PROMPT" "$item" "rules-business: the included item '$item' did not reach the reviewer"
  done
  case "$PROMPT" in *'@review-'*) fail "rules-business: an include line reached the reviewer unexpanded" ;; esac

  dir=$(make_case rules-limits bin/tool.sh)
  mkdir -p "$dir/base"
  printf 'Root.\n' > "$dir/base/REVIEW.md"
  for i in 1 2 3 4 5 6 7 8 9; do
    printf 'R%s.\n' "$i" > "$dir/base/r$i.md"
    printf '@r%s.md\n' "$i" >> "$dir/base/REVIEW.md"
  done
  head -c 150000 /dev/zero | tr '\0' x > "$dir/base/big.md"
  printf '@big.md\n' >> "$dir/base/REVIEW.md"
  review_prompt "$dir"
  expect_code 0 "$RC" "rules-limits: the review should run: $ERR"
  assert_contains "$PROMPT" '2 of its include lines were skipped' "rules-limits: the ninth file and the oversized one were not reported skipped"
  assert_contains "$PROMPT" 'R8. REVIEW.md ends.' "rules-limits: the first eight files were not included"
  assert_contains "$ERR" '2 include lines of REVIEW.md' "rules-limits: the skip was not warned about"

  dir=$(make_case rules-too-big bin/tool.sh)
  mkdir -p "$dir/base"
  head -c 150001 /dev/zero | tr '\0' x > "$dir/base/REVIEW.md"
  review_prompt "$dir"
  expect_code 0 "$RC" "rules-too-big: the review should run without the rules: $ERR"
  assert_contains "$PROMPT" 'was skipped because it reaches the 150000-byte limit' "rules-too-big: the prompt did not say REVIEW.md was skipped"
  case "$PROMPT" in *xxxxxxxx*) fail "rules-too-big: the oversized REVIEW.md reached the prompt" ;; esac
  pass "fm-code-review includes REVIEW.md's @ files one level deep within the service's file and byte limits"
}

test_review_loop_pilot() {
  local dir work i head old id
  dir=$(make_case loop bin/tool.sh)
  make_claude "$dir"
  work=$dir/remote-work
  printf '\140\140\140json\n[]\n\140\140\140\n' > "$dir/claude-out"
  run_case "$dir" plan "$URL" --author codex
  expect_code 0 "$RC" "loop: plan failed $ERR"
  assert_contains "$OUT" '"action":"full"' "loop: first review must be full"
  [ ! -f "$dir/claude.log" ] && [ "$(jq length "$dir/comments.json")" = 0 ] || fail "loop: plan was not read only"
  for i in 1 2 3 4 5 6 7 8 9 10 11; do
    if [ "$i" -gt 1 ]; then
      old=$(cat "$dir/head")
      printf 'echo fix%s\n' "$i" >> "$work/bin/tool.sh"
      git -C "$work" -c user.name=t -c user.email=t@example.com commit -q -am "fix$i"
      git -C "$work" push -q "$dir/remote.git" HEAD:refs/pull/12/head
      git -C "$work" rev-parse HEAD > "$dir/head"
    fi
    git -C "$work" diff "$(git -C "$work" rev-list --max-parents=0 HEAD)" HEAD > "$dir/diff"
    head=$(cat "$dir/head")
    FM_REVIEW_LOOP=pilot run_case "$dir" record "$URL" --author codex
    expect_code 1 "$RC" "loop: stale or absent run was recorded at $head"
    FM_REVIEW_LOOP=pilot run_review "$dir" "$URL"
    if [ "$i" -eq 11 ]; then
      expect_code 1 "$RC" "loop: the eleventh round should go to the owner"
      assert_contains "$ERR" 'owner decision required' "loop: cap was not explained"
      break
    fi
    expect_code 0 "$RC" "loop: review $i failed $ERR"
    if [ "$i" -gt 1 ]; then
      assert_contains "$(cat "$dir/claude.prompt")" "git diff $old $head" "loop: no delta"
      if grep -q '^+echo new$' "$dir/claude.prompt"; then fail "loop: reread old change"; fi
    fi
    FM_REVIEW_LOOP=pilot run_case "$dir" record "$URL" --author codex
    expect_code 0 "$RC" "loop: matching review was refused $ERR"
    assert_contains "$(cat "$dir/comments.json")" 'fm-loop-record run=' "loop: record missing run"
  done
  dir=$(make_case loop-high bin/tool.sh)
  make_claude "$dir"
  make_codex "$dir"
  printf 'high: high tier\n' > "$dir/tier"
  printf '\140\140\140json\n[]\n\140\140\140\n' > "$dir/claude-out"
  printf '\140\140\140json\n[{"file":"bin/tool.sh","line":1,"severity":"blocking","summary":"wrong","failure_scenario":"prints new"}]\n\140\140\140\n' > "$dir/codex-out"
  printf 'invalid reply\n' > "$dir/claude-out"
  CODEX_HOME="$dir/codex-login" run_review "$dir" "$URL" --author gemini
  expect_code 1 "$RC" "loop: bad second response did not stop the pair"
  [ ! -e "$dir/inline.json" ] && [ "$(jq length "$dir/comments.json")" = 0 ] || fail "loop: partial pair posted"
  printf '\140\140\140json\n[]\n\140\140\140\n' > "$dir/claude-out"
  CODEX_HOME="$dir/codex-login" run_review "$dir" "$URL" --author gemini
  expect_code 0 "$RC" "loop: paired review failed $ERR"
  [ "$(jq length "$dir/comments.json")" = 3 ] || fail "loop: publication marker and both reviewers must report"
  run_case "$dir" plan "$URL" --author gemini
  assert_contains "$OUT" '"rounds":1' "loop: paired review must be one round"
  FM_REVIEW_LOOP=pilot run_case "$dir" record "$URL" --author gemini
  expect_code 1 "$RC" "loop: blocker recorded without disposition"
  assert_contains "$ERR" 'blocking findings' "loop: missing blocker message"
  run_case "$dir" record "$URL" --author gemini --note "Answered: all done"
  expect_code 1 "$RC" "loop: blanket disposition accepted"
  id=$(jq -r '.[0].body | capture("^\\[(?<id>[0-9-]+codex-1)\\]").id' "$dir/inline.json")
  run_case "$dir" record "$URL" --author gemini --answer "$id" "new is the required output per the acceptance test"
  expect_code 0 "$RC" "loop: answered finding not accepted $ERR"
  pass "fm-code-review pilot plans without posting, gates the current diff, pairs reviewers and escalates after ten rounds"
}

# A nit is a note (docs/fork-decisions/2026-12-21-review-real-use-bar.md): the
# run comment lists it, it opens no thread, and the record needs no answer.
# shellcheck disable=SC2016  # the backticks are Markdown, not expansion
test_review_notes_hold_nothing() {
  local dir run
  dir=$(make_case notes bin/tool.sh)
  make_claude "$dir"
  jq -nr --arg long "$(printf 'x%.0s' $(seq 700))" '"\u0060\u0060\u0060json", ([
    {file: "./bin/tool.sh", line: 1, severity: "nit", summary: "a rare\nrace", failure_scenario: "<!-- fm-code-review v1 -->"},
    {file: "bin/tool.sh", line: 2, severity: "nit", summary: $long, failure_scenario: ""},
    (range(3; 8) | {file: "bin/tool.sh", line: ., severity: "nit", summary: "more"})] | tojson), "\u0060\u0060\u0060"' > "$dir/claude-out"
  FM_REVIEW_LOOP=pilot run_review "$dir" "$URL" --author codex
  expect_code 0 "$RC" "notes: the review failed $ERR"
  assert_contains "$OUT" 'notes: 7 in the run comment, which hold nothing' "notes: the notes were not counted: $OUT"
  assert_contains "$OUT" "posted: 0 inline, 0 file and 0 general comments for 0 findings on $URL" "notes: a note counted as a posted finding"
  [ ! -e "$dir/inline.json" ] && [ "$(jq length "$dir/comments.json")" = 1 ] \
    || fail "notes: a note opened a thread or left a publication marker: $(cat "$dir/comments.json")"
  run=$(jq -r '.[0].body' "$dir/comments.json")
  assert_contains "$run" ' findings=7 ' "notes: the run marker does not count them"
  assert_contains "$run" 'no blocking findings, and 7 notes below' "notes: the run comment does not say what it holds"
  assert_contains "$run" '- `bin/tool.sh:1`: a rare race Failure scenario: < !-- fm-code-review v1 -->' "notes: a note is not one safe line: $run"
  assert_contains "$run" "$(printf 'x%.0s' $(seq 600))..." "notes: a long note was not cut"
  [ "$(printf '%s\n' "$run" | grep -c '^- `')" = 5 ] || fail "notes: more than five notes are listed: $run"
  assert_contains "$run" '- and 2 more, in the review output only' "notes: the rest are not named"
  FM_REVIEW_LOOP=pilot run_case "$dir" record "$URL" --author codex
  expect_code 0 "$RC" "notes: the record asked for an answer to a note: $ERR"

  # Beside a blocking finding, only that one posts and needs an answer. One
  # with no severity blocks, so a reply that omits it never passes unseen.
  dir=$(make_case notes-mixed bin/tool.sh)
  make_claude "$dir"
  printf '\140\140\140json\n[{"file":"bin/tool.sh","line":1,"severity":"nit","summary":"minor"},{"file":"bin/tool.sh","line":2,"summary":"wrong"}]\n\140\140\140\n' > "$dir/claude-out"
  FM_REVIEW_LOOP=pilot run_review "$dir" "$URL" --author codex
  expect_code 0 "$RC" "notes-mixed: the review failed $ERR"
  assert_contains "$OUT" "posted: 1 inline, 0 file and 0 general comments for 1 findings on $URL" "notes-mixed: wrong posted line: $OUT"
  [ "$(jq length "$dir/inline.json")" = 1 ] || fail "notes-mixed: the note opened a thread: $(cat "$dir/inline.json")"
  assert_contains "$(jq -r '.[-1].body' "$dir/comments.json")" '1 blocking findings, each posted on this pull request, and 1 notes below' \
    "notes-mixed: the run comment does not tell the two apart"
  FM_REVIEW_LOOP=pilot run_case "$dir" record "$URL" --author codex
  expect_code 1 "$RC" "notes-mixed: the blocking finding was recorded with no answer"
  pass "fm-code-review lists nits as notes in the run comment, which open no thread and need no answer"
}

# Adds a workflow to the case's base branch and its pull request's history, so
# the clone's base branch skips a draft as a real gate does. Args: dir
draft_gate() {
  local work=$1/remote-work head
  git -C "$work" checkout -q --detach HEAD~1
  mkdir -p "$work/.github/workflows"
  printf 'jobs:\n  gate:\n    if: github.event.pull_request.draft == false\n' > "$work/.github/workflows/gate.yml"
  git -C "$work" add -A
  git -C "$work" -c user.name=t -c user.email=t@example.com commit -q -m gate
  git -C "$work" push -q "$1/remote.git" HEAD:refs/heads/main
  printf 'echo new\n' > "$work/bin/tool.sh"
  git -C "$work" -c user.name=t -c user.email=t@example.com commit -q -am change
  git -C "$work" push -q --force "$1/remote.git" HEAD:refs/pull/12/head
  head=$(git -C "$work" rev-parse HEAD)
  printf '%s\n' "$head" > "$1/head"
  git -C "$work" diff HEAD~1 HEAD > "$1/diff"
}

# Pushes one more fix commit to the case's pull request. Args: dir n
push_fix() {
  local work=$1/remote-work
  printf 'echo fix%s\n' "$2" >> "$work/bin/tool.sh"
  git -C "$work" -c user.name=t -c user.email=t@example.com commit -q -am "fix$2"
  git -C "$work" push -q "$1/remote.git" HEAD:refs/pull/12/head
  git -C "$work" rev-parse HEAD > "$1/head"
  git -C "$work" diff "$(git --git-dir="$1/remote.git" rev-parse main)" HEAD > "$1/diff"
}

# Later rounds (docs/fork-decisions/2026-12-24-later-review-rounds.md): a
# document finding needs more than ordinary use to block, Codex reviews alone
# after two rounds by both families, and a review that blocks puts a ready
# pull request back to draft where the base branch's gate skips drafts.
test_review_later_rounds() {
  local dir i blocker clean
  local rule='12. This pull request was reviewed before'
  blocker='\140\140\140json\n[{"file":"bin/tool.sh","line":1,"severity":"blocking","summary":"wrong","failure_scenario":"prints new"}]\n\140\140\140\n'
  clean='\140\140\140json\n[]\n\140\140\140\n'
  dir=$(make_case later bin/tool.sh)
  make_claude "$dir"
  make_codex "$dir"
  draft_gate "$dir"
  printf 'high: high tier\n' > "$dir/tier"
  # shellcheck disable=SC2059  # the variables hold the fixture's formats
  printf "$clean" > "$dir/claude-out"
  # shellcheck disable=SC2059
  printf "$blocker" > "$dir/codex-out"
  echo false > "$dir/is-draft"
  for i in 1 2 3 4; do
    [ "$i" = 1 ] || push_fix "$dir" "$i"
    rm -f "$dir/claude.prompt" "$dir/codex.prompt"
    # shellcheck disable=SC2059
    [ "$i" -lt 4 ] || printf "$clean" > "$dir/codex-out"
    CODEX_HOME="$dir/codex-login" run_review "$dir" "$URL" --author claude
    expect_code 0 "$RC" "later: review $i failed $ERR"
    [ -f "$dir/codex.prompt" ] || fail "later: Codex did not review round $i"
    if [ "$i" -le 2 ]; then
      [ -f "$dir/claude.prompt" ] || fail "later: Claude did not review round $i"
    else
      [ ! -f "$dir/claude.prompt" ] || fail "later: Claude reviewed round $i"
      assert_contains "$OUT" 'so Codex alone reviews this round' "later: round $i did not say who reviews: $OUT"
    fi
    if [ "$i" = 1 ]; then
      assert_no_grep "$rule" "$dir/codex.prompt" "later: the first round softened the bar"
      assert_contains "$OUT" "draft: $URL is a draft again" "later: a blocked ready pull request was not put back to draft: $OUT"
      [ "$(cat "$dir/is-draft")" = true ] || fail "later: the pull request is still ready"
    else
      assert_grep "$rule" "$dir/codex.prompt" "later: round $i did not soften the bar for documents"
    fi
  done
  [ "$(grep -c '^pr ready ' "$dir/gh.log")" = 1 ] || fail "later: a draft was put back to draft again"
  run_case "$dir" plan "$URL" --author claude
  assert_contains "$OUT" '"rounds":4' "later: a round by Codex alone was not counted: $OUT"
  assert_contains "$OUT" '"action":"covered"' "later: a round by Codex alone does not cover the head: $OUT"

  # A clean review, a repository whose gate runs on drafts, and a capture all
  # leave a ready pull request ready.
  dir=$(make_case later-clean bin/tool.sh)
  make_claude "$dir"
  draft_gate "$dir"
  echo false > "$dir/is-draft"
  # shellcheck disable=SC2059
  printf "$clean" > "$dir/claude-out"
  run_review "$dir" "$URL" --author codex
  expect_code 0 "$RC" "later-clean: the review failed $ERR"
  assert_no_grep 'pr ready ' "$dir/gh.log" "later-clean: a clean review touched the draft state"
  dir=$(make_case later-no-gate bin/tool.sh)
  make_claude "$dir"
  echo false > "$dir/is-draft"
  # shellcheck disable=SC2059
  printf "$blocker" > "$dir/claude-out"
  run_review "$dir" "$URL" --author codex
  expect_code 0 "$RC" "later-no-gate: the review failed $ERR"
  assert_no_grep 'pr ready ' "$dir/gh.log" "later-no-gate: a repository with no draft gate lost its ready state"
  dir=$(make_case later-other-base bin/tool.sh)
  make_claude "$dir"
  draft_gate "$dir"
  git -C "$dir/remote-work" push -q --force "$dir/remote.git" HEAD~1:refs/heads/release
  echo release > "$dir/base-ref"
  echo false > "$dir/is-draft"
  # shellcheck disable=SC2059
  printf "$blocker" > "$dir/claude-out"
  run_review "$dir" "$URL" --author codex
  expect_code 0 "$RC" "later-other-base: the review failed $ERR"
  assert_no_grep 'pr ready ' "$dir/gh.log" "later-other-base: a pull request main's gate never runs on lost its ready state"
  dir=$(make_case later-capture bin/tool.sh)
  make_claude "$dir"
  make_codex "$dir"
  draft_gate "$dir"
  echo false > "$dir/is-draft"
  # shellcheck disable=SC2059
  printf "$blocker" > "$dir/claude-out"
  cp "$dir/claude-out" "$dir/codex-out"
  CODEX_HOME="$dir/codex-login" run_review "$dir" "$URL" --author capture
  expect_code 0 "$RC" "later-capture: the review failed $ERR"
  assert_no_grep 'pr ready ' "$dir/gh.log" "later-capture: a capture was put back to draft"

  # The review stands when GitHub refuses the draft.
  dir=$(make_case later-refused bin/tool.sh)
  make_claude "$dir"
  draft_gate "$dir"
  echo false > "$dir/is-draft"
  touch "$dir/ready-fail"
  # shellcheck disable=SC2059
  printf "$blocker" > "$dir/claude-out"
  run_review "$dir" "$URL" --author codex
  expect_code 0 "$RC" "later-refused: a refused draft failed the review $ERR"
  assert_contains "$ERR" 'could not be put back to draft' "later-refused: nothing said so: $ERR"
  pass "later rounds soften the bar for documents, drop to Codex after two paired rounds and put a blocked pull request back to draft"
}

# The decision row a fake tasks-axi answers with. Args: dir id words
write_decision() {
  local dir=$1
  mkdir -p "$dir/home/data"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$dir/home/data/backlog.md"
  jq -n --arg id "$2" --arg words "$3" --arg url "$URL" '{task: {
    id: $id, title: "Allow one extra round", state: "done", kind: "captain", hold: null, held: false,
    body: ("Resolution recorded by fm-captain-hold.\nDecision digest: 0\nResolution mode: answered\nResolved at: 2026-12-16T03:14:02Z\n\nCaptain decision:\n" + $words + "\n"),
    meta: {options_json: {ask: "Allow one extra round?", note: ("Pull request " + $url)}, proof_json: {captain_words: $words, captain_decision: $words}}}}' \
    > "$dir/row-$2.json"
  cat > "$dir/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" != --version ] || { echo 0.2.7; exit 0; }
case " $* " in
  " show "*" --any-home "*) [ ! -f "$FM_TEST_DIR/row-$2.json" ] || exec cat "$FM_TEST_DIR/row-$2.json" ;;
esac
echo 'code: NOT_FOUND'
exit 1
SH
  chmod +x "$dir/fakebin/tasks-axi"
}

# One owner decision lets one capped pull request run, record and publish
# exactly one more round.
test_review_round_extension() {
  local dir work i id count
  dir=$(make_case loop-extend bin/tool.sh)
  make_claude "$dir"
  work=$dir/remote-work
  printf '\140\140\140json\n[{"file":"bin/tool.sh","line":1,"severity":"blocking","summary":"wrong","failure_scenario":"prints new"}]\n\140\140\140\n' > "$dir/claude-out"
  write_decision "$dir" yes "Approve one extra round for PR 12. Keep all checks."
  write_decision "$dir" no "Keep 12 held"
  set --
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    if [ "$i" -gt 1 ]; then
      printf 'echo fix%s\n' "$i" >> "$work/bin/tool.sh"
      git -C "$work" -c user.name=t -c user.email=t@example.com commit -q -am "fix$i"
      git -C "$work" push -q "$dir/remote.git" HEAD:refs/pull/12/head
      git -C "$work" rev-parse HEAD > "$dir/head"
    fi
    git -C "$work" diff "$(git -C "$work" rev-list --max-parents=0 HEAD)" HEAD > "$dir/diff"
    run_review "$dir" "$URL" --author codex
    if [ "$i" = 11 ]; then
      expect_code 1 "$RC" "extend: the cap moved without a decision"
      count=$(jq length "$dir/comments.json")
      for id in missing no; do
        FM_HOME="$dir/home" run_case "$dir" extend "$URL" --decision "$id"
        expect_code 1 "$RC" "extend: decision $id was accepted"
      done
      assert_contains "$ERR" 'does not approve one extra round' "extend: a declined decision was not explained"
      FM_HOME="$dir/home" run_case "$dir" extend "${URL}3" --decision yes
      expect_code 1 "$RC" "extend: a decision on another pull request was accepted"
      [ "$(jq length "$dir/comments.json")" = "$count" ] || fail "extend: a refusal posted a comment"
      FM_HOME="$dir/home" run_case "$dir" extend "$URL" --decision yes
      expect_code 0 "$RC" "extend: an approved decision was refused $ERR"
      assert_contains "$OUT" 'Approve one extra round for PR 12.' "extend: the answer was not shown"
      FM_HOME="$dir/home" run_case "$dir" extend "$URL" --decision yes
      expect_code 1 "$RC" "extend: one decision was granted twice"
      [ "$(jq length "$dir/comments.json")" = "$((count + 1))" ] || fail "extend: the second use posted a comment"
      run_review "$dir" "$URL" --author codex
      assert_contains "$OUT" '"action":"delta"' "extend: the extra round was not a follow-up"
    fi
    if [ "$i" = 12 ]; then
      expect_code 1 "$RC" "extend: one decision gave two rounds"
      assert_contains "$ERR" 'all 11 review rounds used' "extend: the spent extension was not explained"
      break
    fi
    expect_code 0 "$RC" "extend: round $i failed $ERR"
    assert_contains "$OUT" 'next: run plan again before you fix' "extend: round $i did not send the author back to plan"
    case $i in
      2 | 3 | 10)
        count=$OUT
        run_case "$dir" plan "$URL" --author codex
        assert_contains "$OUT" '"action":"covered"' "extend: round $i does not read back as covered"
        if [ "$i" = 3 ]; then
          assert_contains "$OUT" '"step_back":' "extend: the plan after round three does not say to step back"
        else
          assert_not_contains "$OUT" '"step_back":' "extend: the plan after round $i says to step back"
        fi
        OUT=$count
        ;;
      4)
        FM_HOME="$dir/home" run_case "$dir" extend "$URL" --decision yes
        expect_code 1 "$RC" "extend: a round was granted below the cap"
        assert_contains "$ERR" 'used 4 of 10 review rounds' "extend: the early grant was not explained"
        ;;
    esac
    id=$(jq -r 'last.body | capture("^\\[(?<id>[0-9-]+claude-1)\\]").id' "$dir/inline.json")
    [ "$i" != 11 ] || {
      run_case "$dir" record "$URL" --author codex --answer "$id" "tested"
      expect_code 1 "$RC" "extend: the extra round waived earlier blockers"
    }
    set -- "$@" --answer "$id" "tested"
    [ "$i" = 11 ] || continue
    run_case "$dir" record "$URL" --author codex "$@"
    expect_code 0 "$RC" "extend: the extra round was not recordable $ERR"
    run_case "$dir" publish "$URL"
    expect_code 0 "$RC" "extend: the extra round was not publishable $ERR"
    assert_contains "$OUT" 'reviewed: ' "extend: the extra round did not read back"
    assert_contains "$(tail -n 1 "$dir/statuses.log")" 'state=success' "extend: no success status"
  done
  mkdir -p "$dir/config"
  echo ghe.example.com > "$dir/config/github-hosts"
  # shellcheck disable=SC2016  # the fake gh expands these, not this shell
  printf '#!/usr/bin/env bash\necho "${GH_HOST:-ambient}" >> "$FM_TEST_DIR/hosts.log"\nexit 1\n' > "$dir/fakebin/gh"
  GH_HOST='' run_case "$dir" status "${URL/github.com/ghe.example.com}"
  [ "$(sort -u "$dir/hosts.log")" = ghe.example.com ] || fail "extend: status read another host than the URL names"
  pass "one owner decision grants one pull request exactly one more round"
}

test_review_base_update() {
  local dir work previous current
  dir=$(make_case loop-update bin/tool.sh)
  make_claude "$dir"
  work=$dir/remote-work
  git -C "$work" diff HEAD~1 HEAD > "$dir/diff"
  printf '\140\140\140json\n[]\n\140\140\140\n' > "$dir/claude-out"
  run_review "$dir" "$URL"
  expect_code 0 "$RC" "base update: initial review failed $ERR"
  run_case "$dir" record "$URL"
  expect_code 0 "$RC" "base update: initial record failed $ERR"
  previous=$(cat "$dir/head")
  git -C "$work" checkout -qb upstream HEAD~1
  echo upstream > "$work/other"
  git -C "$work" add other
  git -C "$work" -c user.name=t -c user.email=t@example.com commit -qm upstream
  git -C "$work" checkout -q main
  git -C "$work" -c user.name=t -c user.email=t@example.com merge -q --no-edit upstream
  git -C "$work" push -q "$dir/remote.git" upstream:refs/heads/main HEAD:refs/pull/12/head
  current=$(git -C "$work" rev-parse HEAD)
  echo "$current" > "$dir/head"
  git -C "$work" diff upstream HEAD > "$dir/diff"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "base update: inherited old record"
  run_review "$dir" "$URL"
  expect_code 0 "$RC" "base update: could not review new head $ERR"
  assert_contains "$(cat "$dir/claude.prompt")" "git diff $previous $current" "base update: wrong scope"
  assert_contains "$(cat "$dir/claude.prompt")" "+upstream" "base update: missing incoming change"
  run_case "$dir" record "$URL" --expected-head "$current"
  expect_code 0 "$RC" "base update: fresh record failed $ERR"

  # A fix on top of another base merge has no provable delta, so the whole
  # change is read again.
  git -C "$work" checkout -q upstream
  echo later > "$work/other"
  git -C "$work" -c user.name=t -c user.email=t@example.com commit -qam later
  git -C "$work" checkout -q main
  git -C "$work" -c user.name=t -c user.email=t@example.com merge -q --no-edit upstream
  echo 'echo fixed' >> "$work/bin/tool.sh"
  git -C "$work" -c user.name=t -c user.email=t@example.com commit -qam fix
  git -C "$work" push -q "$dir/remote.git" upstream:refs/heads/main HEAD:refs/pull/12/head
  git -C "$work" rev-parse HEAD > "$dir/head"
  git -C "$work" diff upstream HEAD > "$dir/diff"
  run_review "$dir" "$URL"
  expect_code 0 "$RC" "base update: a fix pushed with a base merge did not run $ERR"
  assert_contains "$OUT" '"action":"full"' "base update: the mixed push was not a full review"
  assert_no_grep 'Follow-up. Only the changes since' "$dir/claude.prompt" "base update: the mixed push was limited to a delta"
  assert_grep '+echo fixed' "$dir/claude.prompt" "base update: the full review lacks the fix"
  assert_grep '+echo new' "$dir/claude.prompt" "base update: the full review lacks the reviewed change"
  assert_no_grep '+later' "$dir/claude.prompt" "base update: the full review shows the base branch's own change"
  run_case "$dir" record "$URL" --expected-head "$(cat "$dir/head")"
  expect_code 0 "$RC" "base update: the full review was not recordable $ERR"

  # A hand resolution that moves the edit to a twin block keeps the patch id,
  # so only the merge's own tree shows that it is not a plain update.
  dir=$(make_case loop-twin bin/tool.sh)
  make_claude "$dir"
  work=$dir/remote-work
  printf '\140\140\140json\n[{"file":"bin/tool.sh","line":1,"severity":"blocking","summary":"wrong","failure_scenario":"prints new"}]\n\140\140\140\n' > "$dir/claude-out"
  git -C "$work" checkout -qb upstream HEAD~1
  printf '%s\n' p1 p2 p3 x q1 q2 q3 p1 p2 p3 x q1 q2 q3 > "$work/twin"
  git -C "$work" add twin
  git -C "$work" -c user.name=t -c user.email=t@example.com commit -qm twin
  git -C "$work" checkout -q main
  git -C "$work" -c user.name=t -c user.email=t@example.com merge -q --no-edit upstream
  printf '%s\n' p1 p2 p3 y q1 q2 q3 p1 p2 p3 x q1 q2 q3 > "$work/twin"
  git -C "$work" -c user.name=t -c user.email=t@example.com commit -qam edit
  git -C "$work" push -q "$dir/remote.git" upstream:refs/heads/main HEAD:refs/pull/12/head
  git -C "$work" rev-parse HEAD > "$dir/head"
  git -C "$work" diff upstream HEAD > "$dir/diff"
  run_review "$dir" "$URL"
  expect_code 0 "$RC" "base update: the twin review failed $ERR"
  previous=$(git -C "$work" patch-id --verbatim < "$dir/diff" | cut -d' ' -f1)
  git -C "$work" checkout -q upstream
  printf '%s\n' p1 p2 p3 z q1 q2 q3 p1 p2 p3 x q1 q2 q3 > "$work/twin"
  git -C "$work" -c user.name=t -c user.email=t@example.com commit -qam theirs
  git -C "$work" checkout -q main
  if git -C "$work" -c user.name=t -c user.email=t@example.com merge -q --no-edit upstream >/dev/null 2>&1; then
    fail "base update: the twin merge did not conflict"
  fi
  printf '%s\n' p1 p2 p3 z q1 q2 q3 p1 p2 p3 y q1 q2 q3 > "$work/twin"
  git -C "$work" -c user.name=t -c user.email=t@example.com commit -qam resolved
  git -C "$work" push -q "$dir/remote.git" upstream:refs/heads/main HEAD:refs/pull/12/head
  git -C "$work" rev-parse HEAD > "$dir/head"
  git -C "$work" diff upstream HEAD > "$dir/diff"
  [ "$(git -C "$work" patch-id --verbatim < "$dir/diff" | cut -d' ' -f1)" = "$previous" ] \
    || fail "base update: the twin resolution changed the patch id, so it proves nothing"
  # A merge git cannot check is an error, not a conflict.
  cat > "$dir/fakebin/git" <<SH
#!/usr/bin/env bash
case " \$* " in *" merge-tree "*) exit 128 ;; esac
exec "$(command -v git)" "\$@"
SH
  chmod +x "$dir/fakebin/git"
  run_review "$dir" "$URL"
  expect_code 1 "$RC" "base update: an unreadable merge was guessed"
  assert_contains "$ERR" 'could not check the base merge' "base update: the unreadable merge was not explained"
  rm "$dir/fakebin/git"
  run_review "$dir" "$URL"
  expect_code 0 "$RC" "base update: the hand resolution did not run $ERR"
  assert_contains "$OUT" '"action":"full"' "base update: a hand resolution passed as a plain base update"
  assert_grep 'the branch took in base changes with no provable delta' "$dir/claude.prompt" "base update: the prompt gives the wrong reason for a full review"
  pass "a verified base merge needs a delta review, and one mixed with a fix or a hand resolution a full review"
}

# A capture rewrites its one commit and force-pushes, so the reviewed head
# is no ancestor of the fix. That capture gets a counted full review with
# its open blockers; any other author's rewrite still goes to the owner.
test_review_loop_capture_force_push() {
  local dir work id author old
  for author in capture codex; do
    dir=$(make_case "loop-rewrite-$author" bin/tool.sh)
    make_claude "$dir"
    make_codex "$dir"
    work=$dir/remote-work
    git -C "$work" diff HEAD~1 HEAD > "$dir/diff"
    printf '\140\140\140json\n[{"file":"bin/tool.sh","line":1,"severity":"blocking","summary":"wrong","failure_scenario":"prints new"}]\n\140\140\140\n' > "$dir/claude-out"
    printf '\140\140\140json\n[]\n\140\140\140\n' > "$dir/codex-out"
    CODEX_HOME="$dir/codex-login" run_review "$dir" "$URL" --author "$author"
    expect_code 0 "$RC" "rewrite-$author: the first review failed $ERR"
    id=$(jq -r '.[0].body | capture("^\\[(?<id>[0-9-]+claude-1)\\]").id' "$dir/inline.json")
    printf '\140\140\140json\n[]\n\140\140\140\n' > "$dir/claude-out"
    old=$(cat "$dir/head")
    echo 'echo fixed' >> "$work/bin/tool.sh"
    git -C "$work" -c user.name=t -c user.email=t@example.com commit -q --amend -am rewritten
    git -C "$work" push -qf "$dir/remote.git" HEAD:refs/pull/12/head
    # The forge drops the replaced commit, so the review's clone cannot read it.
    git -C "$dir/remote.git" reflog expire --expire=now --all
    git -C "$dir/remote.git" gc -q --prune=now
    ! git -C "$dir/remote.git" cat-file -e "$old^{commit}" 2>/dev/null \
      || fail "rewrite-$author: the remote still holds the replaced commit $old"
    git -C "$work" rev-parse HEAD > "$dir/head"
    git -C "$work" diff HEAD~1 HEAD > "$dir/diff"
    CODEX_HOME="$dir/codex-login" run_review "$dir" "$URL" --author "$author"
    if [ "$author" = codex ]; then
      expect_code 1 "$RC" "rewrite-codex: a rewritten history was reviewed"
      assert_contains "$ERR" 'unverified ancestry or empty delta, owner decision required' "rewrite-codex: the rewrite did not go to the owner"
      continue
    fi
    expect_code 0 "$RC" "rewrite-capture: the rewritten capture did not run $ERR"
    assert_contains "$OUT" '"action":"full"' "rewrite-capture: the rewritten capture was not a full review"
    assert_no_grep 'Follow-up. Only the changes since' "$dir/claude.prompt" "rewrite-capture: the full review was limited to a delta"
    assert_grep 'a capture replaced the reviewed commit' "$dir/claude.prompt" "rewrite-capture: the prompt gives the wrong reason for a full review"
    for prompt in claude codex; do
      assert_grep '+echo fixed' "$dir/$prompt.prompt" "rewrite-capture: the $prompt full review lacks the fix"
      assert_grep '+echo new' "$dir/$prompt.prompt" "rewrite-capture: the $prompt full review lacks the reviewed change"
      assert_grep "$id" "$dir/$prompt.prompt" "rewrite-capture: the $prompt full review was not shown the open blocker"
    done
    run_case "$dir" plan "$URL" --author capture
    assert_contains "$OUT" '"rounds":2' "rewrite-capture: the full review did not spend a round"
    run_case "$dir" record "$URL" --author capture --answer "$id" "the fix prints fixed after new"
    expect_code 0 "$RC" "rewrite-capture: the full review was not recordable $ERR"
  done
  pass "a rewritten capture gets a counted full review, and another author's rewrite goes to the owner"
}

# A tier change below the cap runs a fresh full review by the new tier's
# reviewers, which spends a round and keeps the earlier open blockers.
test_review_loop_tier_change() {
  local dir id head prompt
  dir=$(make_case loop-tier bin/tool.sh)
  make_claude "$dir"
  make_codex "$dir"
  git -C "$dir/remote-work" diff HEAD~1 HEAD > "$dir/diff"
  head=$(cat "$dir/head")
  printf '\140\140\140json\n[{"file":"bin/tool.sh","line":1,"severity":"blocking","summary":"contract requires old","failure_scenario":"caller sees new"}]\n\140\140\140\n' > "$dir/claude-out"
  run_review "$dir" "$URL" --author codex
  expect_code 0 "$RC" "loop-tier: standard review failed $ERR"
  id=$(jq -r '.[0].body | capture("^\\[(?<id>[0-9-]+claude-1)\\]").id' "$dir/inline.json")
  printf '\140\140\140json\n[]\n\140\140\140\n' > "$dir/claude-out"
  cp "$dir/claude-out" "$dir/codex-out"

  printf 'high: changed policy\n' > "$dir/tier"
  CODEX_HOME="$dir/codex-login" run_review "$dir" "$URL" --author codex
  expect_code 0 "$RC" "loop-tier: the raised tier did not run $ERR"
  assert_contains "$OUT" '"action":"full"' "loop-tier: the raised tier was not a full review"
  assert_no_grep 'Follow-up. Only the changes since' "$dir/claude.prompt" "loop-tier: the full review was limited to a delta"
  for prompt in claude codex; do
    assert_grep '+echo new' "$dir/$prompt.prompt" "loop-tier: the $prompt full review lacks the whole change"
    assert_grep "$id" "$dir/$prompt.prompt" "loop-tier: the $prompt full review was not shown the open blocker"
  done
  [ "$(jq -r '[.[].body | select(startswith("<!-- fm-code-review-run v1 ")) | capture("reviewer=(?<r>[a-z]+) .* tier=(?<t>[a-z]+)") | .r + ":" + .t] | join(" ")' "$dir/comments.json")" = 'claude:standard claude:high codex:high' ] \
    || fail "loop-tier: the raised tier did not get both reviewers: $(cat "$dir/comments.json")"
  run_case "$dir" record "$URL" --author codex --expected-head "$head"
  expect_code 1 "$RC" "loop-tier: the tier change dropped an open blocker"
  assert_contains "$ERR" "$id" "loop-tier: the open blocker was not named"
  run_case "$dir" record "$URL" --author codex --expected-head "$head" --answer "$id" "test verifies the caller accepts new"
  expect_code 0 "$RC" "loop-tier: the full review was not recordable $ERR"

  printf 'standard: policy restored\n' > "$dir/tier"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "loop-tier: a lowered tier reused the high record"
  run_review "$dir" "$URL" --author codex
  expect_code 0 "$RC" "loop-tier: the lowered tier did not run $ERR"
  assert_contains "$OUT" '"rounds":2' "loop-tier: the raised tier did not spend a round"
  assert_no_grep 'Check the previous failures below' "$dir/claude.prompt" "loop-tier: an answered blocker reached the next prompt"
  run_case "$dir" record "$URL" --author codex
  expect_code 0 "$RC" "loop-tier: the lowered tier was not recordable $ERR"

  printf 'high: changed policy\n' > "$dir/tier"
  CODEX_HOME="$dir/codex-login" run_review "$dir" "$URL" --author codex
  expect_code 0 "$RC" "loop-tier: the tier raised again did not run $ERR"
  assert_contains "$OUT" '"rounds":3' "loop-tier: the lowered tier did not spend a round"
  pass "a tier change below the cap gets a counted full review and keeps open blockers"
}

test_review_loop_publication() {
  local dir id
  dir=$(make_case loop-publish bin/tool.sh)
  make_claude "$dir"
  printf 'low: document\n' > "$dir/tier"
  run_case "$dir" plan "$URL"
  assert_contains "$OUT" '"action":"checks"' "loop: low plan"
  run_review "$dir" "$URL"
  expect_code 0 "$RC" "loop: low review should skip comparison"
  assert_no_grep '/compare/' "$dir/gh.log" "loop: exemption required a live comparison"
  printf 'standard: code\n' > "$dir/tier"
  printf 'false\tinf/test\n' > "$dir/head-ref"
  run_case "$dir" plan "$URL" --author codex
  assert_contains "$OUT" '"action":"full"' "loop: branch prefix must not skip review"
  rm "$dir/head-ref"
  printf '\140\140\140json\n[{"file":"bin/tool.sh","line":1,"severity":"blocking","summary":"lost","failure_scenario":"caller"}]\n\140\140\140\n' > "$dir/claude-out"
  touch "$dir/run-fails"
  run_review "$dir" "$URL"
  expect_code 1 "$RC" "loop: accepted partial publication"
  [ -s "$dir/inline.json" ] || fail "loop: no partial finding for test"
  run_case "$dir" plan "$URL" --author codex
  assert_contains "$OUT" '"action":"escalate"' "loop: missing run after inline finding"
  printf 'low: document\n' > "$dir/tier"
  run_case "$dir" plan "$URL"
  assert_contains "$OUT" '"action":"escalate"' "loop: low tier masked partial publication"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "loop: status ignored interruption"
  dir=$(make_case loop-legacy-gate check.sh)
  id=$(diff_id "$dir")
  jq -nc --arg b "<!-- fm-code-review v1 diff=$id head=$HEAD_SHA -->" \
    '[{author_association:"OWNER",body:$b}]' > "$dir/comments.json"
  run_case "$dir" record "$URL" --gate "nothing loosened"
  expect_code 0 "$RC" "loop: legacy statement refused $ERR"
  assert_contains "$(cat "$dir/comments.json")" 'fm-code-review-gate' "loop: no statement-only update"
  run_case "$dir" record "$URL"
  expect_code 0 "$RC" "loop: default retry lost legacy review $ERR"
  assert_contains "$ERR" "published: review success" "loop: legacy approval not republished"
  [ "$(jq length "$dir/comments.json")" = 2 ] || fail "loop: duplicate legacy record"
  dir=$(make_case loop-base bin/tool.sh)
  make_claude "$dir"
  make_codex "$dir"
  printf '\140\140\140json\n[]\n\140\140\140\n' > "$dir/claude-out"
  # A note holds nothing, so it does not stop the retry below from resuming.
  printf '\140\140\140json\n[{"file":"bin/tool.sh","line":1,"severity":"nit","summary":"rare"}]\n\140\140\140\n' > "$dir/codex-out"
  CODEX_HOME="$dir/codex-login" run_review "$dir" "$URL" --author capture
  expect_code 0 "$RC" "loop: capture reviewer failure $ERR"
  [ "$(jq length "$dir/comments.json")" = 2 ] || fail "loop: capture lacks both reports"
  # No model login is available on retry: consume the clean pair once.
  rm "$dir/fakebin/claude" "$dir/fakebin/codex"
  FM_REVIEW_LOOP=off run_review "$dir" "$URL" --author capture
  expect_code 0 "$RC" "loop: clean interrupted capture did not resume $ERR"
  assert_contains "$OUT" 'resuming a clean capture' "loop: capture retry reran review"
  [ "$(jq length "$dir/comments.json")" = 2 ] || fail "loop: duplicate capture reports"
  touch "$dir/retarget"
  run_case "$dir" record "$URL"
  expect_code 1 "$RC" "loop: switched base during readback"
  [ ! -s "$dir/statuses.log" ] || fail "loop: published on another branch"
  rm "$dir/base-ref" "$dir/retarget"
  printf 'release\n' > "$dir/move-target"
  run_case "$dir" record "$URL"
  expect_code 2 "$RC" "loop: record retry accepted a retarget during publication"
  [[ $OUT != *reviewed:* ]] || fail "loop: stale retry announced success"
  rm "$dir/base-ref"
  printf 'release\n' > "$dir/move-late"
  run_case "$dir" publish "$URL"
  expect_code 2 "$RC" "loop: target moved during final patch verification"
  rm "$dir/base-ref"
  echo different > "$dir/move-patch"
  run_case "$dir" publish "$URL"
  expect_code 2 "$RC" "loop: published after patch changed at the same head"
  [ ! -s "$dir/statuses.log" ] || fail "loop: stale status was written"
  pass "bounded publication, exemptions, captures, legacy statements and base changes"
}

test_review_pair_cancel() {
  local dir name pid rc=0 count
  dir=$(make_case loop-stop bin/tool.sh)
  make_claude "$dir"
  make_codex "$dir"
  printf 'high: protected\n' > "$dir/tier"
  for name in claude codex; do
    cat > "$dir/fakebin/$name" <<'RUNNER'
#!/usr/bin/env bash
trap 'sleep 0.3; [ ! -d "$PWD/.git" ] || touch "$FM_TEST_DIR/${0##*/}.stopped"; exit 0' TERM
echo $$ > "$FM_TEST_DIR/${0##*/}.pid"
while :; do sleep 0.1; done
RUNNER
  done
  (cd "$dir/work" && FM_TEST_DIR="$dir" PATH="$dir/fakebin:$PATH" TMPDIR="$dir/tmp" \
    FM_CONFIG_OVERRIDE="$dir/config" FLEET_MODE_TABLE="$dir/fleet-mode.json" \
    CODEX_HOME="$dir/codex-login" FM_STATE_OVERRIDE="$dir/state" FM_REVIEW_CORE="$dir/core.md" \
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$dir/remote.git.insteadOf" \
    GIT_CONFIG_VALUE_0=https://github.com/example/repo.git \
    exec "$CODE_REVIEW" review "$URL" --author codex) > "$dir/out" 2> "$dir/err" &
  pid=$!
  for ((count=0; count<100; count++)); do
    [ ! -s "$dir/codex.pid" ] || [ ! -s "$dir/claude.pid" ] || break
    sleep 0.1
  done
  kill -TERM "$pid" || fail "loop: launch failed $(cat "$dir/err")"
  wait "$pid" || rc=$?
  expect_code 143 "$rc" "loop: parent did not exit on TERM"
  for name in claude codex; do
    [ -s "$dir/$name.pid" ] || fail "loop: missing $name pid $(cat "$dir/err")"
    [ -e "$dir/$name.stopped" ] || fail "loop: checkout removed before $name stopped"
    if kill -0 "$(cat "$dir/$name.pid")" 2>/dev/null; then fail "loop: $name survived launcher shutdown"; fi
  done
  [ "$(jq length "$dir/comments.json")" = 0 ] || fail "loop: cancelled pair posted"
  pass "bounded review stops both reviewer groups before deleting scratch"
}

test_review_pair_timeout() {
  local dir
  dir=$(make_case loop-timeout bin/tool.sh)
  make_claude "$dir"
  make_codex "$dir"
  printf 'high: protected\n' > "$dir/tier"
  printf '\140\140\140json\n[]\n\140\140\140\n' > "$dir/claude-out"
  # A timed-out CLI leaves a child in the runner's process group.
  cat > "$dir/fakebin/codex" <<'RUNNER'
#!/usr/bin/env bash
(
  trap '[ ! -d "$PWD/.git" ] || touch "$FM_TEST_DIR/stopped"; exit 0' TERM
  touch "$FM_TEST_DIR/launched"
  sleep 20
) </dev/null >/dev/null 2>&1 &
while [ ! -f "$FM_TEST_DIR/launched" ]; do sleep 0.05; done
exit 124
RUNNER
  CODEX_HOME="$dir/codex-login" run_review "$dir" "$URL" --author codex
  expect_code 1 "$RC" "loop: timed out review succeeded"
  [ -e "$dir/stopped" ] || fail "loop: tool outlived paired timeout $ERR"
  [ "$(jq length "$dir/comments.json")" = 0 ] || fail "loop: timeout posted"
  pass "bounded pair drains surviving tools even after the reviewer exits"
}

test_review_loop_safety() {
  local dir work id
  dir=$(make_case loop-safety bin/tool.sh)
  make_claude "$dir"
  work=$dir/remote-work
  git -C "$work" diff HEAD~1 HEAD > "$dir/diff"
  run_case "$dir" record "$URL"
  expect_code 1 "$RC" "loop: a bare record without evidence succeeded"
  printf '\140\140\140json\n[{"file":"bin/tool.sh","line":1,"severity":"blocking","summary":"contract requires old","failure_scenario":"caller sees new"}]\n\140\140\140\n' > "$dir/claude-out"
  run_review "$dir" "$URL"
  expect_code 0 "$RC" "loop: first review failed $ERR"
  id=$(jq -r '.[0].body | capture("^\\[(?<id>[0-9-]+claude-1)\\]").id' "$dir/inline.json")
  printf '# comment only\n' >> "$work/bin/tool.sh"
  git -C "$work" -c user.name=t -c user.email=t@example.com commit -q -am comment
  git -C "$work" push -q "$dir/remote.git" HEAD:refs/pull/12/head
  git -C "$work" rev-parse HEAD > "$dir/head"
  git -C "$work" diff HEAD~2 HEAD > "$dir/diff"
  printf '\140\140\140json\n[]\n\140\140\140\n' > "$dir/claude-out"
  run_review "$dir" "$URL"
  expect_code 0 "$RC" "loop: follow-up failed $ERR"
  assert_contains "$(cat "$dir/claude.prompt")" "contract requires old" "loop: prior blocker not shown"
  FM_REVIEW_LOOP=off run_case "$dir" record "$URL"
  expect_code 1 "$RC" "loop: unanswered blocker was dropped"
  run_case "$dir" record "$URL" --answer "$id" "test verifies the caller accepts new"
  expect_code 0 "$RC" "loop: answer refused $ERR"
  run_case "$dir" status "$URL"
  expect_code 0 "$RC" "loop: matching recorded review failed $ERR"
  FM_REVIEW_REQUIRE_CAPTURE=1 run_case "$dir" status "$URL"
  expect_code 1 "$RC" "loop: capture accepted a one-family record"
  FM_REVIEW_REQUIRE_CAPTURE=1 run_case "$dir" record "$URL"
  expect_code 1 "$RC" "loop: capture reused a generic author"
  printf 'high: changed policy\n' > "$dir/tier"
  FM_REVIEW_LOOP=off run_case "$dir" status "$URL"
  expect_code 1 "$RC" "loop: legacy merge status accepted stale standard review"
  run_case "$dir" record "$URL"
  expect_code 1 "$RC" "loop: record accepted stale standard review"
  run_case "$dir" publish "$URL"
  expect_code 1 "$RC" "loop: published stale review"
  assert_contains "$ERR" 'published: review pending' "loop: stale green was not cleared"
  run_case "$dir" record "$URL" --carry
  expect_code 1 "$RC" "loop: carry bypassed risk increase"
  (
    exec 8>>"$XDG_CACHE_HOME/fm-review-locks/example-repo-12"
    python3 -c 'import fcntl; fcntl.flock(8, fcntl.LOCK_EX)'
    FM_REVIEW_LOOP=off run_review "$dir" "$URL"
    expect_code 1 "$RC" "loop: concurrent review was allowed"
    assert_contains "$ERR" 'another review or record' "loop: lock failed $ERR"
  )
  pass "fm-code-review preserves blockers, invalidates stale proof and serializes same-host writers"
}

export XDG_CACHE_HOME="$TMP_ROOT/cache"
unset FM_REVIEW_LOOP
python3 -B "$ROOT/tests/test_review_loop.py" || fail "review evidence tests failed"
test_review_loop_pilot
test_review_notes_hold_nothing
test_review_later_rounds
test_review_round_extension
test_review_loop_safety
test_review_loop_tier_change
test_review_loop_capture_force_push
test_review_loop_publication
test_review_base_update
test_review_pair_cancel
test_review_pair_timeout
# Compatibility suite for the pre-rollout commands and old forge records.
export FM_REVIEW_LOOP=off
test_status_reviews_every_path
test_status_reads_the_review_tier
test_status_exempts_a_switch_only_pull_request
test_unreadable_table_refuses_only_a_carry
test_status_checks_gate_edits_on_every_branch
test_publish_posts_the_review_status_at_the_head
test_status_reads_unreviewed_and_reviewed
test_status_handles_github_limits
test_status_refuses_non_github_urls
test_args_carry_the_merge_gate_focus
test_review_posts_every_finding_itself
test_review_runs_in_a_throwaway_checkout
test_review_fails_closed
test_review_leaves_no_scratch
test_review_reads_an_oversized_diff_from_its_clone
test_review_runs_the_other_family
test_review_run_comments_bind_the_run
test_review_moves_to_the_other_claude_account
test_record_posts_once_for_the_current_diff
test_record_carry_covers_a_small_follow_up
test_record_carry_refuses_what_it_cannot_cover
test_record_carry_measures_from_the_last_full_review
test_record_carry_counts_every_path_under_a_table
test_gate_self_edit_observe_keeps_verdicts_and_notes_would_block
test_gate_self_edit_enforce_holds_until_the_record_states_the_change
test_gate_self_edit_under_a_table
test_review_reads_review_md_from_the_base_branch
test_review_md_includes_follow_the_service_rules

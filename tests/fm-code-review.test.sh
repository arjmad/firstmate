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
  mkdir -p "$dir/tmp"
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
    ;;
  "api repos/example/repo/compare/"*)
    [ -f "$FM_TEST_DIR/compare.json" ] || exit 1
    gh_jq "$FM_TEST_DIR/compare.json" "$@"
    ;;
  "pr view")
    case " $* " in
      *" baseRefName "*)
        cat "$FM_TEST_DIR/base-ref" 2>/dev/null || echo main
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
  "pr comment")
    [ ! -f "$FM_TEST_DIR/comment-fail" ] || exit 1
    body=$(cat)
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
    FM_RISK_TIER="${FM_TEST_CLASSIFIER:-$dir/fakebin/risk-tier}" \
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

# The repository the classifier's clone fetches: main holds the table at
# $dir/table.toml and bin/tool.sh, and refs/pull/12/head adds one commit that
# writes each listed path. A stub classifier stands in for the fleet's
# risk-tier: it checks the clone it was handed and prints $dir/tier. Args: dir
# path...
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
  cat > "$dir/fakebin/risk-tier" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_DIR/classifier.log"
[ "$1 $3" = "--root --head" ] && [ "$#" -eq 4 ] || { echo "stub: usage" >&2; exit 2; }
cmp -s "$2/risk-tiers.toml" "$FM_TEST_DIR/table.toml" || { echo "stub: main's table is not in the tree" >&2; exit 2; }
git -C "$2" rev-parse -q --verify origin/main > /dev/null || { echo "stub: no origin/main" >&2; exit 2; }
[ "$4" = "$(cat "$FM_TEST_DIR/pr-head")" ] || { echo "stub: not the PR head" >&2; exit 2; }
cat "$FM_TEST_DIR/tier"
exit "$(cat "$FM_TEST_DIR/tier-rc" 2>/dev/null || echo 0)"
SH
  chmod +x "$dir/fakebin/risk-tier"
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

test_classify_exempts_records_receipts_data_seed_and_markdown_only() {
  local dir path
  dir=$(make_case classify)
  for path in docs/records/2026/a.json docs/receipts/r.pdf data/x/y.csv seed/products.json README.md docs/guide.md; do
    run_case "$dir" classify "$path"
    [ "$OUT" = exempt ] || fail "classify: $path should be exempt, got '$OUT'"
  done
  for path in bin/tool.sh docs/recordsx/a.json src/data/x.py seed.sql README.md.sh .github/workflows/ci.yml docs/guide.html; do
    run_case "$dir" classify "$path"
    [ "$OUT" = code-changing ] || fail "classify: $path should be code-changing, got '$OUT'"
  done
  run_case "$dir" classify docs/records/a.json data/b README.md
  [ "$OUT" = exempt ] || fail "classify: an all-exempt set should be exempt, got '$OUT'"
  run_case "$dir" classify docs/records/a.json bin/tool.sh
  [ "$OUT" = code-changing ] || fail "classify: one code path should make the set code-changing, got '$OUT'"
  printf '%s\n' data/a '' seed/b | FM_TEST_DIR="$dir" "$CODE_REVIEW" classify > "$dir/out"
  [ "$(cat "$dir/out")" = exempt ] || fail "classify: stdin paths should classify the same way"
  pass "fm-code-review classify exempts only records, receipts, data, seed, and Markdown paths"
}

test_status_reads_exempt_unreviewed_and_reviewed() {
  local dir id
  dir=$(make_case status-exempt data/x.csv docs/records/a.json)
  run_case "$dir" status "$URL"
  expect_code 0 "$RC" "status-exempt: an exempt PR should exit 0"
  case "$OUT" in exempt:*) ;; *) fail "status-exempt: got '$OUT'" ;; esac
  assert_no_grep 'pr diff' "$dir/gh.log" "status-exempt: an exempt PR needs no diff read"

  dir=$(make_case status-rename docs/new-name.md)
  jq -c '.[0].previous_filename = "bin/old.sh"' "$dir/files.json" > "$dir/files.next" && mv "$dir/files.next" "$dir/files.json"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "status-rename: a rename out of code is code-changing"

  dir=$(make_case status-unreviewed bin/tool.sh)
  id=$(diff_id "$dir")
  jq -nc --arg b "<!-- fm-code-review v1 diff=$id head=$HEAD_SHA -->" \
    '[{author_association: "CONTRIBUTOR", body: $b}, {author_association: "OWNER", body: ("quoted " + $b)}]' \
    > "$dir/comments.json"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "status-unreviewed: an untrusted or inexact record must not count"
  [ "$OUT" = "unreviewed: diff $id of $URL changes code and carries no code review record for it" ] \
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
  pass "fm-code-review status reads exempt, unreviewed, and reviewed by trusted record and diff"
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

  # GitHub lists at most 3000 files, so the unlisted rest may be code.
  dir=$(make_case status-file-cap)
  seq 1 3000 | sed 's|^|docs/records/r|' | jq -R . | jq -sc 'map({filename: .})' > "$dir/files.json"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "status-file-cap: a PR at the file-list cap must count as code-changing"
  pass "fm-code-review status keys an unservable diff by head, reads a diff gh calls unsafe to print on any gh, and treats the file-list cap as code"
}

test_status_refuses_unreadable_and_non_github() {
  local dir
  dir=$(make_case status-unreadable bin/tool.sh)
  : > "$dir/files-fail"
  run_case "$dir" status "$URL"
  expect_code 2 "$RC" "status-unreadable: an unreadable file list should exit 2"
  assert_contains "$ERR" 'could not read the changed files' "status-unreadable: error did not say why"
  run_case "$dir" status https://gitlab.example/group/project/-/merge_requests/7
  expect_code 2 "$RC" "status-gitlab: a GitLab URL is not reviewable here"
  run_case "$dir" status
  expect_code 2 "$RC" "status-usage: a missing URL is a usage error"
  pass "fm-code-review status refuses unreadable PRs and non-GitHub URLs"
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
}

# Runs `review` from the case's work repository, as a worker runs it from its
# worktree. Args: dir args...; sets RC, OUT, ERR.
run_review() {
  local dir=$1
  shift
  set +e
  (cd "$dir/work" && FM_TEST_DIR="$dir" PATH="$dir/fakebin:$PATH" TMPDIR="${CASE_TMPDIR:-$dir/tmp}" \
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
  local dir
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
  [ "$(sed -n 1,5p "$dir/claude.log" | tr '\n' ' ')" = '-p --settings {"disableAllHooks":true} --model claude-opus-5-5 ' ] \
    || fail "review: claude was not run headless on the pinned model with every hook off: $(cat "$dir/claude.log")"
  case "$(sed -n 6p "$dir/claude.log")" in
    "/code-review medium $URL Merge-gate focus for this review: "*) ;;
    *) fail "review: the prompt is not the review with the PR URL and the focus: $(sed -n 6p "$dir/claude.log")" ;;
  esac
  ! grep -q -- '--comment' "$dir/claude.log" || fail "review: the reviewer was asked to post, so findings could post twice"
  assert_contains "$OUT" 'I found four issues.' "review: the review output was not printed"
  assert_contains "$OUT" "posted: 2 inline, 1 file and 1 general comments for 4 findings on $URL" "review: the posted line is wrong (a later non-array block must not hide the findings)"
  assert_contains "$ERR" 'GitHub refused the inline comment at bin/tool.sh:99, so it is posted as a comment on the file: gh: Unprocessable Entity (HTTP 422)' \
    "review: an inline refusal fell back without saying why"
  assert_contains "$ERR" 'GitHub refused the comment on the file bin/other.sh, so it is posted as a general comment: gh: Unprocessable Entity (HTTP 422)' \
    "review: a file refusal fell back without saying why"
  [ "$(jq -r '[.[] | select(.subject_type != "file") | .path + ":" + (.line | tostring) + ":" + .side + ":" + .commit_id] | join(" ")' "$dir/inline.json")" \
    = "bin/tool.sh:2:RIGHT:$HEAD_SHA bin/tool.sh:1:RIGHT:$HEAD_SHA" ] \
    || fail "review: inline comments are not on the repository paths at the head: $(cat "$dir/inline.json")"
  jq -r '.[0].body' "$dir/inline.json" | grep -qx 'Failure scenario: run it and it prints new' \
    || fail "review: the inline body does not carry the failure scenario"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  jq -r --arg head "$HEAD_SHA" '.[] | select(.subject_type == "file" and .path == "bin/tool.sh" and .commit_id == $head) | .body' "$dir/inline.json" \
    | grep -q '^`bin/tool.sh:99`: a line outside the diff' \
    || fail "review: a refused inline finding did not fall back to a comment on its file naming the line"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  jq -r '.[0].body' "$dir/comments.json" | grep -q '^`bin/other.sh:5`: a file outside the diff' \
    || fail "review: a refused file finding did not fall back to a general comment naming its file and line"
  ! jq -r '.[].body' "$dir/inline.json" "$dir/comments.json" | grep -q '<!--' \
    || fail "review: a finding's text kept a marker opener"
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
  [ ! -e "$dir/inline.json" ] && [ "$(jq length "$dir/comments.json")" = 0 ] || fail "review-empty: something was posted"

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
  run_review "$dir" "$URL"
  expect_code 2 "$RC" "review-usage: a review without --model is a usage error"
  run_review "$dir" https://gitlab.example/group/project/-/merge_requests/7 --model claude-opus-5-5
  expect_code 2 "$RC" "review-gitlab: a GitLab URL gets no review"
  [ ! -e "$dir/claude.log" ] || fail "review-usage: a refused review still ran claude"
  pass "fm-code-review review fails closed on a failed run, a missing findings block, an unposted finding, and bad usage"
}

# A review run keeps its scratch, the reviewer's own included, in one directory
# it removes when it ends: a run that succeeds, fails, or is stopped by a
# signal leaves nothing under the caller's TMPDIR or a ship worker's GOTMPDIR
# and removes nothing it did not make there. The fake reviewer writes a scratch
# file where its TMPDIR and GOTMPDIR point, as a reviewer's shell commands and
# a go build do, and the prompt names that directory.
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
    assert_contains "$(sed -n 6p "$dir/claude.log")" "$(cat "$dir/claude.tmpdir")" \
      "review-scratch-$case: the prompt does not name the reviewer's TMPDIR"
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

# The skill stops when `gh pr diff` is refused, so a pull request GitHub will
# not serve the diff of is reviewed from the throwaway clone: its whole diff,
# base to head, at the head its record is keyed by. The fake reviewer stops as
# the skill does on a pull request target, and else reads the range it is given.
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
printf '%s\n' "${@: -1}" > "$FM_TEST_DIR/claude.prompt"
target=$(sed -n 's#^/code-review medium \([^ ]*\) .*#\1#p' "$FM_TEST_DIR/claude.prompt")
case $target in
  https://*)
    gh pr diff 12 --repo example/repo > /dev/null 2>&1 || { echo 'Could not read GitHub pull request: `gh pr diff` was refused or failed, so nothing was reviewed.'; exit 0; }
    printf 'Done.\n\n```json\n[]\n```\n'
    exit 0
    ;;
esac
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
  assert_grep "/code-review medium $URL Merge-gate focus" "$dir/claude.prompt" "review-served: the prompt is not the pull request URL and the focus"
  pass "fm-code-review review reads a diff GitHub refuses for its size whole from its clone, bound to its head"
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
  sed -n 2p "$dir/body" | grep -q '^Code review: Claude Code `/code-review` (medium) ran on this diff' \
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

  dir=$(make_case record-exempt seed/a.json)
  run_case "$dir" record "$URL"
  expect_code 0 "$RC" "record-exempt: an exempt PR needs no record"
  assert_no_grep 'pr comment' "$dir/gh.log" "record-exempt: a record was posted for an exempt PR"

  dir=$(make_case record-fails bin/tool.sh)
  : > "$dir/comment-fail"
  run_case "$dir" record "$URL"
  expect_code 1 "$RC" "record-fails: a failed post should exit 1"
  assert_contains "$ERR" 'could not post the code review record' "record-fails: error did not say why"
  pass "fm-code-review record posts one record for the current diff and reads it back"
}

test_status_with_a_table_asks_the_classifier_for_the_tier() {
  local dir id
  dir=$(make_case table-tinker hosts/thor/homebrew.nix)
  # The gate self-edit check reads the changed files on its own; off here, so
  # the read below proves the tier comes from the table alone.
  gate_mode "$dir" off
  write_table "$dir"
  make_remote "$dir" hosts/thor/homebrew.nix
  printf 'tinker: every change against origin/main (abc) is tinker for thor: hosts/thor/homebrew.nix\n' > "$dir/tier"
  run_case "$dir" status "$URL"
  expect_code 0 "$RC" "table-tinker: a tinker PR should be exempt"
  [ "$OUT" = "exempt: $URL is tinker under its risk-tiers.toml: every change against origin/main (abc) is tinker for thor: hosts/thor/homebrew.nix" ] \
    || fail "table-tinker: got '$OUT' ($ERR)"
  assert_no_grep 'pr diff' "$dir/gh.log" "table-tinker: a tinker PR needs no diff read"
  assert_no_grep 'pulls/12/files' "$dir/gh.log" "table-tinker: the table, not the path list, decides"
  [ -z "$(ls -A "$dir/tmp")" ] || fail "table-tinker: the classifier's clone was left behind"

  # The tier, not the path exemption, decides: seed/ is reviewed under a table.
  dir=$(make_case table-business seed/ads.json)
  write_table "$dir"
  make_remote "$dir" seed/ads.json
  printf 'business: seed/ads.json matches no rule (default business)\n' > "$dir/tier"
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "table-business: a business PR needs a review"
  id=$(diff_id "$dir")
  [ "$OUT" = "unreviewed: diff $id of $URL is business under its risk-tiers.toml (seed/ads.json matches no rule (default business)) and carries no code review record for it" ] \
    || fail "table-business: got '$OUT' ($ERR)"

  dir=$(make_case table-shared hooks/pre-push)
  write_table "$dir"
  make_remote "$dir" hooks/pre-push
  printf 'shared: hooks/pre-push is shared (check.sh, hooks/**)\n' > "$dir/tier"
  run_case "$dir" record "$URL"
  expect_code 0 "$RC" "table-shared: recording a shared PR's review should succeed"
  assert_contains "$OUT" 'reviewed: diff' "table-shared: record read back '$OUT'"
  [ "$(wc -l < "$dir/classifier.log")" -eq 1 ] || fail "table-shared: the classifier ran more than once in one record"
  pass "fm-code-review status takes a tabled repository's tier from its classifier: tinker exempt, others reviewed"
}

test_status_with_a_table_fails_closed() {
  local dir
  dir=$(make_case table-refused hosts/thor/a.nix)
  write_table "$dir"
  make_remote "$dir" hosts/thor/a.nix
  printf '' > "$dir/tier"
  printf '2\n' > "$dir/tier-rc"
  run_case "$dir" status "$URL"
  expect_code 2 "$RC" "table-refused: a classifier that refuses the table must leave the state unreadable"

  printf 'tinker: printed before a failure\n' > "$dir/tier"
  printf '1\n' > "$dir/tier-rc"
  run_case "$dir" status "$URL"
  expect_code 2 "$RC" "table-failed-tier: a classifier that fails after printing a tier must leave the state unreadable"

  printf 'fast: whatever\n' > "$dir/tier"
  printf '0\n' > "$dir/tier-rc"
  run_case "$dir" status "$URL"
  expect_code 2 "$RC" "table-garbled: a line that names no tier must leave the state unreadable"
  assert_contains "$ERR" 'printed no tier' "table-garbled: error did not say why"

  printf 'tinker: fine\n' > "$dir/tier"
  FM_TEST_CLASSIFIER="$dir/no-such-risk-tier" run_case "$dir" status "$URL"
  expect_code 2 "$RC" "table-no-classifier: a missing classifier must leave the state unreadable"
  assert_contains "$ERR" 'no-such-risk-tier is not an executable file' "table-no-classifier: error did not name it"

  # GitHub can serve a new head before its pull request ref moves to it.
  printf '%s\n' 9999999999999999999999999999999999999999 > "$dir/head"
  run_case "$dir" status "$URL"
  expect_code 2 "$RC" "table-ref-lags: a pull request ref behind the head must not be classified"
  assert_contains "$ERR" 'not its head 9999999999999999999999999999999999999999 yet' "table-ref-lags: error did not say why"
  cp "$dir/pr-head" "$dir/head"

  git --git-dir="$dir/remote.git" update-ref -d refs/pull/12/head
  run_case "$dir" status "$URL"
  expect_code 2 "$RC" "table-no-head: an unfetchable PR head must leave the state unreadable"
  assert_contains "$ERR" 'could not fetch main and the head' "table-no-head: error did not say why"

  : > "$dir/table-fail"
  run_case "$dir" status "$URL"
  expect_code 2 "$RC" "table-unknown: an unreadable table check must leave the state unreadable"
  assert_contains "$ERR" 'keeps a risk-tiers.toml on main' "table-unknown: error did not say why"
  [ -z "$(ls -A "$dir/tmp")" ] || fail "table-refused: a classifier clone was left behind"
  pass "fm-code-review status fails closed when a tabled repository's tier cannot be read"
}

# The fleet's classifier is a `#!/usr/bin/env python3` script that imports
# tomllib, and a host can put a python3 without it (3.9) first on PATH while a
# newer one sits later. The case puts a python3 that cannot import tomllib, and
# python3.11 to python3.14 that run nothing, ahead of the real interpreter, so
# the status read must find the later python3 itself; with no usable
# interpreter left on PATH it must fail closed and say why.
test_status_with_a_table_finds_a_python_with_tomllib() {
  local dir real name py_dir no_py path_dir tool
  local -a path_dirs
  real=$(command -v python3 2>/dev/null)
  if [ -z "$real" ] || ! "$real" -c 'import tomllib' >/dev/null 2>&1; then
    echo "skip: no python3 with tomllib on PATH to stand behind the old one"
    return 0
  fi
  dir=$(make_case table-old-python hosts/thor/homebrew.nix)
  gate_mode "$dir" off
  write_table "$dir"
  make_remote "$dir" hosts/thor/homebrew.nix
  printf 'tinker: every change is tinker for thor: hosts/thor/homebrew.nix\n' > "$dir/tier"
  cat > "$dir/fakebin/risk-tier" <<'PYSRC'
#!/usr/bin/env python3
import os
import sys
import tomllib
with open(os.path.join(sys.argv[2], "risk-tiers.toml"), "rb") as stream:
    tomllib.load(stream)
with open(os.path.join(os.environ["FM_TEST_DIR"], "tier")) as stream:
    sys.stdout.write(stream.read())
PYSRC
  chmod +x "$dir/fakebin/risk-tier"
  py_dir="$dir/old-python"
  mkdir -p "$py_dir"
  cat > "$py_dir/python3" <<'SH'
#!/usr/bin/env bash
echo "old python: no such module" >&2
exit 1
SH
  for name in python3.11 python3.12 python3.13 python3.14; do
    printf '#!/usr/bin/env bash\nexit 1\n' > "$py_dir/$name"
  done
  chmod +x "$py_dir"/python3*
  # The old interpreter really shadows the classifier's own lookup.
  if FM_TEST_DIR="$dir" PATH="$py_dir:$PATH" "$dir/fakebin/risk-tier" --root "$dir/remote-work" >/dev/null 2>&1; then
    fail "table-old-python: the classifier ran under the shadowing python3, so the case proves nothing"
  fi
  PATH="$py_dir:$PATH" run_case "$dir" status "$URL"
  expect_code 0 "$RC" "table-old-python: a later python3 with tomllib should classify the PR ($ERR)"
  assert_contains "$OUT" 'is tinker under its risk-tiers.toml' "table-old-python: got '$OUT'"
  [ -z "$(ls -A "$dir/tmp")" ] || fail "table-old-python: the classifier's clone or interpreter shim was left behind"

  # Nothing on PATH can import tomllib: every other tool stays reachable through
  # a directory of links that leaves out each python.
  no_py="$dir/no-python"
  mkdir -p "$no_py"
  IFS=: read -r -a path_dirs <<< "$PATH"
  for path_dir in "${path_dirs[@]}"; do
    [ -n "$path_dir" ] && [ -d "$path_dir" ] || continue
    for tool in "$path_dir"/*; do
      name=${tool##*/}
      case "$name" in python*) continue ;; esac
      [ -x "$tool" ] && [ ! -e "$no_py/$name" ] || continue
      ln -s "$tool" "$no_py/$name"
    done
  done
  PATH="$py_dir:$no_py" run_case "$dir" status "$URL"
  expect_code 2 "$RC" "table-no-tomllib: a classifier with no usable python must leave the state unreadable"
  assert_contains "$ERR" 'tomllib' "table-no-tomllib: the error did not name the missing tomllib"
  [ -z "$(ls -A "$dir/tmp")" ] || fail "table-no-tomllib: the classifier's clone was left behind"
  pass "fm-code-review status runs a tabled repository's classifier on a python3 with tomllib, wherever it sits on PATH"
}

# The fleet's own classifier, when this host has it (FM_TEST_RISK_TIER, or
# FLEET_NIX's bin/risk-tier), on the cases the stub cannot speak for.
test_status_with_the_fleet_classifier() {
  local classifier=${FM_TEST_RISK_TIER:-${FLEET_NIX:-$HOME/nix}/bin/risk-tier} dir
  if [ ! -x "$classifier" ]; then
    echo "skip: no fleet risk-tier classifier at $classifier (set FM_TEST_RISK_TIER)"
    return 0
  fi
  dir=$(make_case real-tinker hosts/thor/homebrew.nix docs/thor.md)
  write_table "$dir"
  make_remote "$dir" hosts/thor/homebrew.nix docs/thor.md
  FM_TEST_CLASSIFIER=$classifier run_case "$dir" status "$URL"
  expect_code 0 "$RC" "real-tinker: a Thor-only PR should be exempt ($ERR)"
  assert_contains "$OUT" 'is tinker under its risk-tiers.toml' "real-tinker: got '$OUT'"

  dir=$(make_case real-seed seed/ads.json)
  write_table "$dir"
  make_remote "$dir" seed/ads.json
  FM_TEST_CLASSIFIER=$classifier run_case "$dir" status "$URL"
  expect_code 1 "$RC" "real-seed: a seed/ PR should need a review ($ERR)"
  assert_contains "$OUT" 'is business under' "real-seed: got '$OUT'"

  # A PR that rewrites the table to make itself tinker is still the default.
  dir=$(make_case real-self risk-tiers.toml hosts/thor/a.nix)
  write_table "$dir"
  make_remote "$dir" hosts/thor/a.nix
  printf '[[tinker]]\npaths = ["**"]\nreadback = "none"\n' > "$dir/remote-work/extra.toml"
  (cd "$dir/remote-work" && git checkout -q HEAD -- . && sed -i.bak '/^\[\[shared\]\]/,$d' risk-tiers.toml \
    && rm -f risk-tiers.toml.bak && cat extra.toml >> risk-tiers.toml && rm extra.toml \
    && git add -A && git -c user.name=t -c user.email=t@example.com commit -q -m lower \
    && git push -q -f "$dir/remote.git" HEAD:refs/pull/12/head && git rev-parse HEAD > "$dir/head")
  FM_TEST_CLASSIFIER=$classifier run_case "$dir" status "$URL"
  expect_code 1 "$RC" "real-self: a PR that lowers its own table must need a review ($ERR)"
  assert_contains "$OUT" 'risk-tiers.toml itself changed' "real-self: got '$OUT'"

  dir=$(make_case real-docs docs/guide.md)
  write_table "$dir"
  make_remote "$dir" docs/guide.md
  FM_TEST_CLASSIFIER=$classifier run_case "$dir" status "$URL"
  expect_code 1 "$RC" "real-docs: a PR of only ignored paths takes the default and needs a review ($ERR)"
  pass "fm-code-review status with the fleet classifier: Thor exempt, seed reviewed, a self-lowering table reviewed"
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

# Under a risk-tiers.toml only the table exempts a path, so a carry counts
# Markdown and data lines too.
test_record_carry_counts_every_path_under_a_table() {
  local dir
  dir=$(make_case carry-table seed/ads.json)
  write_table "$dir"
  make_remote "$dir" seed/ads.json
  printf 'business: seed/ads.json matches no rule (default business)\n' > "$dir/tier"
  full_record "$dir" "$REVIEWED_HEAD"
  write_compare "$dir" ahead 'AGENTS.md 400'
  run_case "$dir" record "$URL" --carry
  expect_code 1 "$RC" "carry-table: a large Markdown follow-up under a table must not carry"
  assert_contains "$ERR" 'changes 400 counted lines' "carry-table: the Markdown lines were not counted"
  write_compare "$dir" ahead 'AGENTS.md 3'
  run_case "$dir" record "$URL" --carry
  expect_code 0 "$RC" "carry-table: a small follow-up under a table should carry"
  pass "fm-code-review record --carry counts every path where a risk-tiers.toml decides"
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

  # A REVIEW.md-only pull request stays exempt, but is noted.
  dir=$(make_case gate-observe-exempt REVIEW.md)
  run_case "$dir" status "$URL"
  expect_code 0 "$RC" "gate-observe-exempt: observe mode must keep the exempt verdict"
  case "$OUT" in
    "exempt: "*$'\n'"gate-observe: $URL edits its own gate files (REVIEW.md) "*) ;;
    *) fail "gate-observe-exempt: got '$OUT'" ;;
  esac
  # Nor does a statement post there: a record at an exempt diff would pose as
  # a full review that later carries measure from.
  run_case "$dir" record "$URL" --gate 'Nothing loosened: the rules only gain an item'
  expect_code 0 "$RC" "gate-observe-exempt: record --gate stays a no-op on an exempt diff"
  assert_contains "$ERR" 'needs no gate statement at this diff' "gate-observe-exempt: record did not say the statement was not posted"
  [ "$(jq length "$dir/comments.json")" = 0 ] || fail "gate-observe-exempt: record --gate posted on an exempt diff"
  case "$OUT" in
    "exempt: "*$'\n'"gate-observe: "*) ;;
    *) fail "gate-observe-exempt: after record --gate got '$OUT'" ;;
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
  dir=$(make_case gate-enforce-exempt REVIEW.md)
  gate_mode "$dir" enforce
  id=$(diff_id "$dir")
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "gate-enforce-exempt: a REVIEW.md-only PR must not be exempt in enforce mode"
  [ "$OUT" = "unreviewed: diff $id of $URL would be exempt by its paths and carries no code review record for it; it also edits its own gate files (REVIEW.md), so after its /code-review the record needs --gate <statement>" ] \
    || fail "gate-enforce-exempt: got '$OUT'"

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
  expect_code 0 "$RC" "gate-off: off mode keeps the exempt verdict"
  [ "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" = 1 ] || fail "gate-off: off mode printed a note: $OUT"
  assert_no_grep 'contents/check.sh' "$dir/gh.log" "gate-off: off mode read the gate"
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
  printf 'tinker: the change is small\n' > "$dir/tier"
  make_remote "$dir" check.sh
  run_case "$dir" status "$URL"
  expect_code 1 "$RC" "gate-table: a tinker PR that edits check.sh must not be exempt in enforce mode: $ERR"
  assert_contains "$OUT" "edits its own gate files (check.sh)" "gate-table: the gate files were not named"
  pass "fm-code-review enforce mode holds a gate edit even where the tier table calls it tinker"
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
  # The prompt is the focus and then only the sentence that names the
  # reviewer's scratch directory.
  case "$(sed -n 6p "$dir/claude.log")" in
    "/code-review medium $URL $focus Scratch: your TMPDIR is "*) ;;
    *) fail "review-rules-none: the prompt changed without a REVIEW.md: $(sed -n 6p "$dir/claude.log")" ;;
  esac
  case "$focus" in *REVIEW.md*) fail "review-rules-none: the focus names a REVIEW.md that does not exist" ;; esac

  dir=$(make_case review-rules bin/tool.sh REVIEW.md)
  make_claude "$dir"
  printf 'No defects.\n\n```json\n[]\n```\n' > "$dir/claude-out"
  printf 'release\n' > "$dir/base-ref"
  mkdir -p "$dir/base"
  printf '%s\n' '# Review rules' '- When the diff touches bin/: every new script has a test.' > "$dir/base/REVIEW.md"
  run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 0 "$RC" "review-rules: the review should run with the base rules: $ERR"
  case "$(sed -n 6p "$dir/claude.log")" in
    "/code-review medium $URL Merge-gate focus for this review: "*"Repository review rules: the REVIEW.md text below is as committed on the base branch release, with the files it includes in place; "*"Check only the items whose trigger matches this diff"*"REVIEW.md begins: # Review rules - When the diff touches bin/: every new script has a test. REVIEW.md ends. Scratch: your TMPDIR is "*) ;;
    *) fail "review-rules: the prompt does not carry the base branch's REVIEW.md: $(sed -n 6p "$dir/claude.log")" ;;
  esac
  assert_grep 'api repos/example/repo/contents/REVIEW.md?ref=release ' "$dir/gh.log" "review-rules: REVIEW.md was not read at the base branch"
  [ "$(wc -l < "$dir/claude.log" | tr -d ' ')" = 6 ] || fail "review-rules: the prompt is not one argument"

  dir=$(make_case review-rules-unreadable bin/tool.sh)
  make_claude "$dir"
  printf 'No defects.\n\n```json\n[]\n```\n' > "$dir/claude-out"
  : > "$dir/contents-fail"
  run_review "$dir" "$URL" --model claude-opus-5-5
  expect_code 1 "$RC" "review-rules-unreadable: an unreadable REVIEW.md must fail the review"
  [ ! -e "$dir/claude.log" ] || fail "review-rules-unreadable: the review ran without its rules"
  pass "fm-code-review review hands the reviewer REVIEW.md from the base branch, and nothing when there is none"
}

# The prompt argument a review would run with. Args: dir; sets PROMPT.
# shellcheck disable=SC2016  # the backticks are Markdown fences, not expansion
review_prompt() {
  make_claude "$1"
  printf 'No defects.\n\n```json\n[]\n```\n' > "$1/claude-out"
  run_review "$1" "$URL" --model claude-opus-5-5
  PROMPT=$(sed -n 6p "$1/claude.log" 2>/dev/null)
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

test_classify_exempts_records_receipts_data_seed_and_markdown_only
test_status_with_a_table_asks_the_classifier_for_the_tier
test_status_with_a_table_fails_closed
test_status_with_a_table_finds_a_python_with_tomllib
test_status_with_the_fleet_classifier
test_status_reads_exempt_unreviewed_and_reviewed
test_status_handles_github_limits
test_status_refuses_unreadable_and_non_github
test_args_carry_the_merge_gate_focus
test_review_posts_every_finding_itself
test_review_runs_in_a_throwaway_checkout
test_review_fails_closed
test_review_leaves_no_scratch
test_review_reads_an_oversized_diff_from_its_clone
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

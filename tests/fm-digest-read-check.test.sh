#!/usr/bin/env bash
# Behavior tests for the forced read of a spilled session-start digest:
# bin/fm-digest-read-check.sh (arm, check, record) and the Claude-only save and
# arm path in bin/fm-sessionstart-run.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CHECK="$ROOT/bin/fm-digest-read-check.sh"
TMP_ROOT=$(fm_test_tmproot fm-digest-read-tests)
PRIMARY="$TMP_ROOT/primary"
STATE="$PRIMARY/state"
OUT="$TMP_ROOT/out"
ERR="$TMP_ROOT/err"
SID=0b1c2d3e-aaaa-bbbb-cccc-111122223333
OTHER_SID=99999999-aaaa-bbbb-cccc-111122223333

mkdir -p "$PRIMARY/bin" "$STATE"
printf '# fixture\n' > "$PRIMARY/AGENTS.md"
git -C "$PRIMARY" init -q

COPY="$STATE/.digest-read/$SID.txt"
PENDING="$STATE/.digest-read/$SID.pending"
DOC="$STATE/.digest-read/$SID.supervision.md"

# write_digest <file> <lines> [tag]: a digest shaped like the real one - a fixed
# cue line, then a line naming the copy - padded past the default
# 10,000-character spill threshold. Two digests of one session differ only in
# their body, which the tag changes.
write_digest() {
  local file=$1 lines=$2 tag=${3:-a}
  mkdir -p "$(dirname "$file")"
  {
    printf 'READ CUE: if this output ends with "Output too large ... Full output saved to <path>",\n'
    printf 'It is also saved at %s\n' "$COPY"
    awk -v n="$lines" -v tag="$tag" 'BEGIN { for (i = 3; i <= n; i++) printf "digest %s line %04d padding padding padding\n", tag, i }'
  } > "$file"
}

# spill_of <copy> <spill>: Claude's saved hook output, final newline trimmed.
spill_of() {
  mkdir -p "$(dirname "$2")"
  head -c "$(($(wc -c < "$1") - 1))" "$1" > "$2"
}

arm() {  # [supervision-copy]
  env FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
    "$CHECK" arm "$SID" "$COPY" "$@" >/dev/null 2>&1
}

# write_doc <lines>: a saved supervision instructions copy.
write_doc() {
  mkdir -p "$(dirname "$DOC")"
  awk -v n="$1" 'BEGIN { for (i = 1; i <= n; i++) printf "supervision rule %03d\n", i }' > "$DOC"
}

payload() {  # <session> <tool> [file_path] [offset] [limit]
  jq -cn --arg s "$1" --arg t "$2" --arg f "${3:-}" --arg o "${4:-}" --arg l "${5:-}" '
    { session_id: $s, hook_event_name: "PreToolUse", tool_name: $t,
      tool_input: ( {}
        + (if $f == "" then {} else { file_path: $f } end)
        + (if $o == "" then {} else { offset: ($o | tonumber) } end)
        + (if $l == "" then {} else { limit: ($l | tonumber) } end) ) }'
}

run_check() {  # <payload> [env...]
  local body=$1 rc=0
  shift
  : > "$OUT"; : > "$ERR"
  printf '%s' "$body" | env FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" "$@" \
    "$CHECK" check --claude > "$OUT" 2> "$ERR" || rc=$?
  return "$rc"
}

run_record() {  # <payload>
  printf '%s' "$1" | env FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
    "$CHECK" record >/dev/null 2>&1
}

expect_allow() {  # <label> <payload> [env...]
  local label=$1 body=$2 rc=0
  shift 2
  run_check "$body" "$@" || rc=$?
  [ "$rc" -eq 0 ] || fail "$label must allow, got exit $rc: $(cat "$ERR")"
  [ ! -s "$OUT" ] || fail "$label allow wrote stdout: $(cat "$OUT")"
  [ ! -s "$ERR" ] || fail "$label allow wrote stderr: $(cat "$ERR")"
}

expect_deny() {  # <label> <payload>
  local label=$1 body=$2 rc=0
  run_check "$body" || rc=$?
  [ "$rc" -eq 2 ] || fail "$label must deny with exit 2, got $rc"
  [ ! -s "$OUT" ] || fail "$label deny wrote stdout: $(cat "$OUT")"
  jq -e '.hookSpecificOutput.permissionDecision == "deny"' "$ERR" >/dev/null 2>&1 \
    || fail "$label deny omitted Claude's permission decision: $(cat "$ERR")"
  jq -e --arg copy "$COPY" '.systemMessage | startswith("[digest-read]") and contains($copy)' "$ERR" >/dev/null 2>&1 \
    || fail "$label deny message lost its code or the copy path: $(cat "$ERR")"
}

reset_arm() {
  rm -rf "$STATE/.digest-read"
  write_digest "$COPY" "${1:-1000}"
  arm
}

test_small_digest_never_arms() {
  rm -rf "$STATE/.digest-read"
  write_digest "$COPY" 20
  arm
  [ ! -e "$PENDING" ] || fail "a digest under the spill threshold armed the forced read"
  expect_allow "unarmed Bash" "$(payload "$SID" Bash)"
  pass "a digest small enough to show inline arms nothing"
}

test_spilled_digest_refuses_other_tools_until_read() {
  reset_arm 1000
  [ -f "$PENDING" ] || fail "a spilled-size digest did not arm"
  expect_deny "Bash while unread" "$(payload "$SID" Bash)"
  expect_deny "Edit while unread" "$(payload "$SID" Edit "$PRIMARY/AGENTS.md")"
  expect_deny "Read of another file" "$(payload "$SID" Read "$PRIMARY/AGENTS.md")"
  expect_deny "MCP tool while unread" "$(payload "$SID" mcp__x__y)"
  run_check "$(payload "$SID" Bash)" || true
  jq -e '.systemMessage | contains("1000 lines, still unread: 1-1000") and contains("blocked tool: Bash")' "$ERR" >/dev/null 2>&1 \
    || fail "deny message does not name the unread lines and blocked tool: $(cat "$ERR")"
  expect_allow "Read of the copy" "$(payload "$SID" Read "$COPY")"
  expect_allow "another session" "$(payload "$OTHER_SID" Bash)"
  pass "an armed session may only Read its digest, and other sessions are untouched"
}

test_chunked_reads_disarm_only_when_every_line_is_covered() {
  reset_arm 1000
  run_record "$(payload "$SID" Read "$COPY" 1 600)"
  [ -f "$PENDING" ] || fail "a partial read disarmed the forced read"
  run_check "$(payload "$SID" Bash)" || true
  jq -e '.systemMessage | contains("still unread: 601-1000")' "$ERR" >/dev/null 2>&1 \
    || fail "deny message does not narrow to the unread lines: $(cat "$ERR")"
  run_record "$(payload "$SID" Bash)"
  run_record "$(payload "$SID" Read "$PRIMARY/AGENTS.md")"
  [ -f "$PENDING" ] || fail "a read of another file disarmed the forced read"
  run_record "$(payload "$SID" Read "$COPY" 601 600)"
  [ ! -e "$PENDING" ] || fail "covering every line did not disarm"
  expect_allow "Bash after full read" "$(payload "$SID" Bash)"

  reset_arm 1000
  run_record "$(payload "$SID" Read "$COPY")"
  [ ! -e "$PENDING" ] || fail "one default 2000-line read of a 1000-line digest did not disarm"

  # A limit with no offset starts at line 1; it must not be read as an offset.
  reset_arm 1000
  run_record "$(payload "$SID" Read "$COPY" "" 600)"
  run_record "$(payload "$SID" Read "$COPY" 1 600)"
  [ -f "$PENDING" ] || fail "a limit-only read was recorded past line 600, clearing unread lines"
  run_check "$(payload "$SID" Bash)" || true
  jq -e '.systemMessage | contains("still unread: 601-1000")' "$ERR" >/dev/null 2>&1 \
    || fail "a limit-only read was not recorded as lines 1-600: $(cat "$ERR")"
  pass "chunked reads disarm only once every line is covered, and a default read covers 2000 lines"
}

test_spill_file_counts_only_when_it_is_this_digest() {
  local spill="$TMP_ROOT/claude/proj/$SID/tool-results/hook-1234-stdout.txt"
  local foreign="$TMP_ROOT/claude/proj/$SID/tool-results/hook-5678-stdout.txt"
  local other_session="$TMP_ROOT/claude/proj/$OTHER_SID/tool-results/hook-1234-stdout.txt"
  reset_arm 1000
  mkdir -p "$(dirname "$spill")" "$(dirname "$other_session")"
  spill_of "$COPY" "$spill"
  spill_of "$COPY" "$other_session"
  printf 'some other hook output\n' > "$foreign"
  expect_allow "Read of the spill" "$(payload "$SID" Read "$spill")"
  expect_deny "Read of another hook's spill" "$(payload "$SID" Read "$foreign")"
  expect_deny "Read of another session's spill" "$(payload "$SID" Read "$other_session")"
  run_record "$(payload "$SID" Read "$foreign")"
  [ -f "$PENDING" ] || fail "reading another hook's spill disarmed the forced read"
  run_record "$(payload "$SID" Read "$spill" 1 500)"
  run_record "$(payload "$SID" Read "$COPY" 501 500)"
  [ ! -e "$PENDING" ] || fail "reads split across the spill and the copy did not disarm"

  # After a re-emit, the earlier spill of the same session shares the cue
  # lines but is not this digest, so reading it neither passes nor counts.
  write_digest "$COPY" 1000 b
  arm
  expect_deny "Read of the session's older spill" "$(payload "$SID" Read "$spill")"
  run_record "$(payload "$SID" Read "$spill")"
  [ -f "$PENDING" ] || fail "reading an older spill of the same session disarmed the new digest"
  pass "the saved hook output counts as the digest only when it holds exactly this digest"
}

test_rearm_requires_a_fresh_read() {
  reset_arm 1000
  run_record "$(payload "$SID" Read "$COPY")"
  [ ! -e "$PENDING" ] || fail "setup: full read did not disarm"
  write_digest "$COPY" 1200
  arm
  expect_deny "Bash after a re-emit" "$(payload "$SID" Bash)"
  pass "a later digest for the same session (a compaction re-emit) must be read again"
}

test_fail_open_paths() {
  local rc=0 linked="$TMP_ROOT/linked-repo" wt="$TMP_ROOT/linked-wt"
  reset_arm 1000
  expect_allow "escape hatch" "$(payload "$SID" Bash)" FM_ALLOW_UNREAD_DIGEST=1
  expect_allow "empty payload" ""
  expect_allow "malformed payload" "not json"
  expect_allow "invalid session id" "$(payload "../x" Bash)"
  rm -f "$COPY"
  expect_allow "missing copy" "$(payload "$SID" Bash)"
  [ ! -e "$PENDING" ] || fail "a missing copy did not disarm"

  # A linked task worktree is never a primary home, even with an arm record.
  fm_git_worktree "$linked" "$wt" digest-read-test
  mkdir -p "$wt/bin" "$wt/state/.digest-read"
  printf '# fixture\n' > "$wt/AGENTS.md"
  write_digest "$wt/state/.digest-read/$SID.txt" 1000
  printf 'copy %s\n' "$wt/state/.digest-read/$SID.txt" > "$wt/state/.digest-read/$SID.pending"
  : > "$OUT"; : > "$ERR"
  payload "$SID" Bash | env FM_ROOT_OVERRIDE="$wt" FM_HOME="$wt" FM_STATE_OVERRIDE="$wt/state" \
    "$CHECK" check --claude > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 0 ] && [ ! -s "$ERR" ] || fail "a linked task worktree was not inert: rc=$rc $(cat "$ERR")"
  pass "escape hatch, bad transport, a missing copy, and a task worktree all fail open"
}

test_runner_saves_and_arms_only_for_claude() {
  local fixture="$TMP_ROOT/runner" out copy pending
  mkdir -p "$fixture/bin" "$fixture/state" "$fixture/data" "$fixture/config"
  git -C "$fixture" init -q
  : > "$fixture/AGENTS.md"
  cp "$ROOT/bin/fm-sessionstart-run.sh" "$ROOT/bin/fm-sessionstart-nudge.sh" \
    "$ROOT/bin/fm-primary-scope-lib.sh" "$ROOT/bin/fm-gate-refuse-lib.sh" \
    "$ROOT/bin/fm-hook-host-lib.sh" "$ROOT/bin/fm-session-lock-lib.sh" \
    "$ROOT/bin/fm-digest-read-check.sh" "$fixture/bin/"
  [ ! -f "$ROOT/bin/fm-operational-input.sh" ] || cp "$ROOT/bin/fm-operational-input.sh" "$fixture/bin/"
  cat > "$fixture/bin/fm-session-start.sh" <<'SH'
#!/usr/bin/env bash
printf 'READ CUE: copy=%s\n' "${FM_SESSION_START_DIGEST_COPY:-none}"
# The copy a reader can find must not exist until the digest is complete.
[ -z "${FM_SESSION_START_DIGEST_COPY:-}" ] || [ ! -e "$FM_SESSION_START_DIGEST_COPY" ] \
  || printf 'COPY VISIBLE WHILE WRITING\n'
printf 'SUPERVISION COPY: %s\n' "${FM_SESSION_START_SUPERVISION_COPY:-none}"
printf 'ARGS: %s\n' "$*"
if [ -n "${FM_SESSION_START_SUPERVISION_COPY:-}" ] && [ -n "${FAKE_REAL_SUPERVISION:-}" ]; then
  # The real renderer, asked as bin/fm-session-start.sh asks it: a re-emit's
  # copy is not required.
  required=1
  [ "${1:-}" != --reemit ] || required=0
  "$FAKE_REAL_SUPERVISION" --harness claude --read-only 0 --afk 0 --afk-mode away --x-mode 0 \
    --pointer "$FM_SESSION_START_SUPERVISION_COPY" --pointer-required "$required"
elif [ -n "${FM_SESSION_START_SUPERVISION_COPY:-}" ] && [ -z "${FAKE_NO_SUPERVISION:-}" ]; then
  printf 'supervision rule\n' > "$FM_SESSION_START_SUPERVISION_COPY"
fi
i=0
while [ "$i" -lt "${FAKE_DIGEST_LINES:-400}" ]; do
  printf 'fake digest line %04d padding padding padding padding\n' "$i"
  i=$((i + 1))
done
SH
  chmod +x "$fixture/bin/"*.sh
  copy="$fixture/state/.digest-read/$SID.txt"
  pending="$fixture/state/.digest-read/$SID.pending"

  out=$(printf '{"source":"startup","session_id":"%s"}' "$SID" |
    env -u CLAUDE_ENV_FILE FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" FM_GATE_REFUSE_BYPASS=1 \
      bash "$fixture/bin/fm-sessionstart-run.sh" --claude 2>/dev/null)
  [ -f "$copy" ] || fail "the Claude runner did not save the digest"
  assert_equals "$(cat "$copy")" "$out" "the printed digest differs from its saved copy"
  assert_equals "$(cat "$fixture/state/.digest-read/$SID.full.txt")" "$out" "a full start did not keep its full-start copy"
  assert_contains "$(printf '%s' "$out" | head -n 1)" "copy=$copy" "the digest cue does not name its saved copy"
  [ -f "$pending" ] || fail "the Claude runner did not arm a spilled-size digest"
  assert_not_contains "$out" "COPY VISIBLE WHILE WRITING" "the saved copy was visible before the digest was complete"
  [ -z "$(find "$fixture/state/.digest-read" -name '*.partial')" ] || fail "the runner left its partial digest behind"

  rm -rf "$fixture/state/.digest-read"
  out=$(printf '{"source":"startup","session_id":"%s"}' "$SID" |
    env -u CLAUDE_ENV_FILE FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" FM_GATE_REFUSE_BYPASS=1 \
      bash "$fixture/bin/fm-sessionstart-run.sh" 2>/dev/null)
  assert_contains "$out" "copy=none" "a non-Claude runner exported a digest copy"
  [ ! -e "$fixture/state/.digest-read" ] || fail "a non-Claude runner saved or armed the digest"

  out=$(printf '{"source":"startup","session_id":"%s"}' "$SID" |
    env -u CLAUDE_ENV_FILE FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" FM_GATE_REFUSE_BYPASS=1 \
      FAKE_DIGEST_LINES=5 bash "$fixture/bin/fm-sessionstart-run.sh" --claude 2>/dev/null)
  [ -f "$copy" ] || fail "the Claude runner did not save a small digest"
  [ -f "$pending" ] || fail "a full start did not arm the read of its supervision copy beside a small digest"
  assert_contains "$(cat "$pending")" "doc $fixture/state/.digest-read/$SID.supervision.md" \
    "a full start armed without naming its supervision copy"
  assert_not_contains "$(cat "$pending")" "copy " "a small digest was itself required"

  # A digest that wrote no supervision copy (a read-only start) arms nothing
  # for it, and a stale copy from an earlier digest of the session is removed.
  rm -f "$pending"
  out=$(printf '{"source":"startup","session_id":"%s"}' "$SID" |
    env -u CLAUDE_ENV_FILE FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" FM_GATE_REFUSE_BYPASS=1 \
      FAKE_DIGEST_LINES=5 FAKE_NO_SUPERVISION=1 bash "$fixture/bin/fm-sessionstart-run.sh" --claude 2>/dev/null)
  [ ! -e "$fixture/state/.digest-read/$SID.supervision.md" ] || fail "the runner kept a stale supervision copy"
  [ ! -e "$pending" ] || fail "a digest with no supervision copy armed its read"
  pass "the runner saves and arms the digest only for Claude, only when it would spill, and a full start's supervision copy always"
}

test_runner_reemit_saves_but_does_not_force_the_supervision_copy() {
  local fixture="$TMP_ROOT/runner" out pending
  pending="$fixture/state/.digest-read/$SID.pending"
  # The completion record makes compact a re-emit; the ownership check is
  # replaced because this test runs under no harness.
  printf '%s\n' "$$" > "$fixture/state/.lock"
  printf '%s\n' "$$" > "$fixture/state/.session-start-complete"
  printf '\nfm_session_lock_owned_by_self() { return 0; }\n' >> "$fixture/bin/fm-session-lock-lib.sh"
  rm -rf "$fixture/state/.digest-read"
  out=$(printf '{"source":"compact","session_id":"%s"}' "$SID" |
    env -u CLAUDE_ENV_FILE FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" FM_GATE_REFUSE_BYPASS=1 \
      FAKE_DIGEST_LINES=5 bash "$fixture/bin/fm-sessionstart-run.sh" --claude 2>/dev/null)
  assert_contains "$out" "ARGS: --reemit" "setup: compact with a completion record did not re-emit"
  assert_contains "$out" "SUPERVISION COPY: $fixture/state/.digest-read/$SID.supervision.md" \
    "a re-emit was not handed a supervision copy path"
  [ -s "$fixture/state/.digest-read/$SID.supervision.md" ] || fail "setup: the re-emit wrote no supervision copy"
  [ ! -e "$pending" ] || fail "a small re-emit forced the read of its supervision copy"

  out=$(printf '{"source":"compact","session_id":"%s"}' "$SID" |
    env -u CLAUDE_ENV_FILE FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" FM_GATE_REFUSE_BYPASS=1 \
      FAKE_DIGEST_LINES=400 bash "$fixture/bin/fm-sessionstart-run.sh" --claude 2>/dev/null)
  [ -f "$pending" ] || fail "a spilled re-emit did not arm its digest read"
  assert_not_contains "$(cat "$pending")" "doc " "a re-emit forced the read of its supervision copy"
  printf 'FULL START\n' > "$fixture/state/.digest-read/$SID.full.txt"
  out=$(printf '{"source":"compact","session_id":"%s"}' "$SID" |
    env -u CLAUDE_ENV_FILE FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" FM_GATE_REFUSE_BYPASS=1 \
      FAKE_DIGEST_LINES=5 bash "$fixture/bin/fm-sessionstart-run.sh" --claude 2>/dev/null)
  assert_equals "$(cat "$fixture/state/.digest-read/$SID.full.txt")" "FULL START" "a re-emit overwrote the kept full-start copy"

  # Because a re-emit's copy is not forced, the short form the digest carries
  # must hold the BRANCH OUTCOMES rule itself and leave it off the read-first
  # list, while a full start's forced short form stays as it was
  # (docs/fork-decisions/2026-11-29-reemit-short-form-and-folded-sections.md).
  rm -rf "$fixture/state/.digest-read"
  out=$(printf '{"source":"compact","session_id":"%s"}' "$SID" |
    env -u CLAUDE_ENV_FILE FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" FM_GATE_REFUSE_BYPASS=1 \
      FAKE_DIGEST_LINES=5 FAKE_REAL_SUPERVISION="$ROOT/bin/fm-supervision-instructions.sh" \
      bash "$fixture/bin/fm-sessionstart-run.sh" --claude 2>/dev/null)
  [ ! -e "$pending" ] || fail "a re-emit with the real short form forced the read of its supervision copy"
  assert_contains "$out" "- BRANCH OUTCOMES: process each entry as firstmate from the task's current state, then run the bin/fm-branch-outcome.sh mark-processed command the drain printed" \
    "an unforced re-emit short form left the BRANCH OUTCOMES rule only in the unread copy"
  assert_not_contains "$out" "or a BRANCH OUTCOMES entry" "an unforced re-emit short form still sends BRANCH OUTCOMES to the copy"
  assert_contains "$(cat "$fixture/state/.digest-read/$SID.supervision.md")" "BRANCH OUTCOMES" \
    "the saved copy lost the full BRANCH OUTCOMES protocol"
  rm -f "$fixture/state/.session-start-complete"
  out=$(printf '{"source":"startup","session_id":"%s"}' "$SID" |
    env -u CLAUDE_ENV_FILE FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" FM_GATE_REFUSE_BYPASS=1 \
      FAKE_DIGEST_LINES=5 FAKE_REAL_SUPERVISION="$ROOT/bin/fm-supervision-instructions.sh" \
      bash "$fixture/bin/fm-sessionstart-run.sh" --claude 2>/dev/null)
  assert_contains "$(cat "$pending")" "doc $fixture/state/.digest-read/$SID.supervision.md" "a full start stopped forcing its supervision copy"
  assert_not_contains "$out" "- BRANCH OUTCOMES: process each entry" "a full start's forced short form gained the re-emit's inline rule"
  pass "a re-emit saves the supervision copy and forces only a spilled digest, not the copy, so its short form carries the BRANCH OUTCOMES rule"
}

# Deny on a session whose only requirement is the supervision copy: the
# message names that copy, not the digest.
expect_deny_doc() {  # <label> <payload>
  local label=$1 body=$2 rc=0
  run_check "$body" || rc=$?
  [ "$rc" -eq 2 ] || fail "$label must deny with exit 2, got $rc"
  jq -e --arg doc "$DOC" '.systemMessage | startswith("[digest-read]") and contains($doc) and contains("supervision operating instructions")' "$ERR" >/dev/null 2>&1 \
    || fail "$label deny message does not name the supervision copy: $(cat "$ERR")"
}

test_supervision_copy_is_required_whatever_the_digest_size() {
  # A digest small enough to show inline still arms on the supervision copy.
  rm -rf "$STATE/.digest-read"
  write_digest "$COPY" 20
  write_doc 90
  arm "$DOC"
  [ -f "$PENDING" ] || fail "a required supervision copy did not arm beside a small digest"
  expect_deny_doc "Bash before the supervision copy is read" "$(payload "$SID" Bash)"
  jq -e '.systemMessage | contains("90 lines, still unread: 1-90")' "$ERR" >/dev/null 2>&1 \
    || fail "deny message does not name the supervision copy's unread lines: $(cat "$ERR")"
  expect_allow "Read of the supervision copy" "$(payload "$SID" Read "$DOC")"
  run_record "$(payload "$SID" Read "$DOC" 1 40)"
  [ -f "$PENDING" ] || fail "a partial read of the supervision copy disarmed"
  run_record "$(payload "$SID" Read "$DOC" 41 60)"
  [ ! -e "$PENDING" ] || fail "reading every line of the supervision copy did not disarm"
  expect_allow "Bash after the supervision copy is read" "$(payload "$SID" Bash)"

  # A spilled digest and the supervision copy are each required: covering one
  # never disarms the other.
  rm -rf "$STATE/.digest-read"
  write_digest "$COPY" 1000
  write_doc 90
  arm "$DOC"
  run_check "$(payload "$SID" Bash)" || true
  jq -e --arg copy "$COPY" --arg doc "$DOC" '.systemMessage | contains($copy) and contains($doc)' "$ERR" >/dev/null 2>&1 \
    || fail "deny message does not name both required copies: $(cat "$ERR")"
  run_record "$(payload "$SID" Read "$COPY")"
  [ -f "$PENDING" ] || fail "reading the digest alone disarmed the supervision copy's read"
  expect_deny_doc "Bash with only the digest read" "$(payload "$SID" Bash)"
  jq -e --arg copy "$COPY" '.systemMessage | (contains("cut to a preview") or contains($copy)) | not' "$ERR" >/dev/null 2>&1 \
    || fail "the deny message still asks for a digest already read in full: $(cat "$ERR")"
  run_record "$(payload "$SID" Read "$DOC")"
  [ ! -e "$PENDING" ] || fail "reading both copies did not disarm"

  # A supervision copy that has gone missing drops out of the requirement.
  rm -rf "$STATE/.digest-read"
  write_digest "$COPY" 20
  write_doc 90
  arm "$DOC"
  rm -f "$DOC"
  expect_allow "Bash with the supervision copy gone" "$(payload "$SID" Bash)"
  [ ! -e "$PENDING" ] || fail "a missing supervision copy did not disarm"

  # No supervision copy named: a small digest still arms nothing.
  rm -rf "$STATE/.digest-read"
  write_digest "$COPY" 20
  write_doc 90
  arm
  [ ! -e "$PENDING" ] || fail "a supervision copy that was not named armed the check"
  pass "the supervision copy is required on its own, whatever the digest's size, and fails open when missing"
}

skill_payload() {  # <tool> <tool_input json>
  jq -cn --arg s "$SID" --arg t "$1" --argjson i "$2" \
    '{session_id: $s, hook_event_name: "PreToolUse", tool_name: $t, tool_input: $i}'
}

# The stow guard asks for /stow from a Stop hook, so a session that has not read
# its digest is asked too. Only that exact call passes, and it clears nothing:
# every tool the stow skill then needs stays refused until the digest is read.
test_stow_guard_ask_passes_while_unread() {
  local call
  reset_arm 1000
  for call in '{"skill":"stow"}' '{"skill":"stow","args":""}' '{"skill":"stow","args":"quick"}'; do
    expect_allow "Skill $call while unread" "$(skill_payload Skill "$call")"
    [ -f "$PENDING" ] || fail "Skill $call disarmed the forced read"
  done
  expect_deny "Bash after the stow call" "$(payload "$SID" Bash)"
  for call in '{"skill":"bearings"}' '{"skill":"Stow"}' '{"skill":"plugin:stow"}' '{"skill":"stow "}' \
    '{"skill":"stow","args":"all"}' '{"skill":"stow","args":"quick now"}' '{"skill":"stow","file_path":"x"}' \
    '{"args":"quick"}' '{"skill":["stow"]}' '{}'; do
    expect_deny "Skill $call while unread" "$(skill_payload Skill "$call")"
  done
  expect_deny "Bash carrying the stow input" "$(skill_payload Bash '{"skill":"stow"}')"
  expect_deny "an MCP tool carrying the stow input" "$(skill_payload mcp__x__Skill '{"skill":"stow"}')"
  # The ask is lost the same way when only the supervision copy is unread.
  rm -rf "$STATE/.digest-read"
  write_digest "$COPY" 20
  write_doc 90
  arm "$DOC"
  expect_allow "Skill stow with only the supervision copy unread" "$(skill_payload Skill '{"skill":"stow"}')"
  expect_deny_doc "Bash after it" "$(payload "$SID" Bash)"
  pass "an unread session may run exactly the stow guard's Skill call, and nothing else it asks for"
}

test_small_digest_never_arms
test_spilled_digest_refuses_other_tools_until_read
test_chunked_reads_disarm_only_when_every_line_is_covered
test_spill_file_counts_only_when_it_is_this_digest
test_rearm_requires_a_fresh_read
test_fail_open_paths
test_runner_saves_and_arms_only_for_claude
test_runner_reemit_saves_but_does_not_force_the_supervision_copy
test_supervision_copy_is_required_whatever_the_digest_size
test_stow_guard_ask_passes_while_unread

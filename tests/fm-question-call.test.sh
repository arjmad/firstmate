#!/usr/bin/env bash
# Behavior tests for a helm picker's questions as held captain calls
# (bin/fm-question-call.sh, filed by bin/fm-question-pretool-check.sh on
# allow): one held call per question, an answer on either side resolves that
# one record, and the first answer wins.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-question-call-tests)
CHECK="$ROOT/bin/fm-question-pretool-check.sh"
CALL="$ROOT/bin/fm-question-call.sh"
unset FM_ALLOW_QUESTION_TOOL FM_HOME FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE

# A genuine primary home with an empty markdown backlog and nothing to
# supervise, so the guard allows the picker.
make_primary() {  # <name>
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/bin" "$home/state" "$home/config" "$home/data"
  printf '# fixture\n' > "$home/AGENTS.md"
  git -C "$home" init -q
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  printf '%s\n' "$home"
}

in_home() {  # <home> <command...>
  local home=$1
  shift
  env FM_ROOT_OVERRIDE="$home" FM_HOME="$home" "$@"
}

SHIP_OPTIONS='[{"label":"Ship it (Recommended)","description":"Merge today."},{"label":"Wait","description":"Hold until Monday."}]'
picker_input() {  # <question> [options-json]
  jq -cn --arg q "$1" --argjson opts "${2:-$SHIP_OPTIONS}" \
    '{questions: [{question: $q, header: "Ship", options: $opts, multiSelect: false}]}'
}

# The PreToolUse payload Claude sends the guard for a picker.
open_picker() {  # <home> <tool-use-id> <tool-input-json>
  jq -cn --arg id "$2" --argjson input "$3" \
    '{hook_event_name: "PreToolUse", tool_name: "AskUserQuestion", tool_use_id: $id, tool_input: $input}' \
    | in_home "$1" "$CHECK" --claude
}

# The PostToolUse payload Claude sends when he submits the picker.
answer_picker() {  # <home> <tool-use-id> <tool-input-json> <answer>
  jq -cn --arg id "$2" --argjson input "$3" --arg a "$4" \
    '{hook_event_name: "PostToolUse", tool_name: "AskUserQuestion", tool_use_id: $id, tool_input: $input,
      tool_response: ($input + {answers: {($input.questions[0].question): $a}})}' \
    | in_home "$1" "$CALL" answered
}

row_of() {  # <home> <tool-use-id> [question-index]
  awk -F '\t' -v i="${3:-0}" '$1 == i { print $2 }' "$1/state/question-calls/$2"
}

show_row() {  # <home> <id>
  in_home "$1" "$ROOT/bin/fm-tasks-axi.sh" show "$2" --full
}

field() {  # <show-output> <field>
  printf '%s\n' "$1" | sed -n "s/^  $2: //p" | head -n 1
}

launchpad_answers() {  # <home> <id> <answer>
  printf '%s\t%s\t%s\n' "$2" "$3" "$3" | in_home "$1" "$ROOT/bin/fm-captain-hold.sh" answers --source launchpad
}

test_a_picker_question_is_one_held_call() {
  local home input row show reason rc=0
  home=$(make_primary filed)
  input=$(picker_input "Ship the calls mirror today?")
  open_picker "$home" toolu_filed1 "$input" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err" || rc=$?
  [ "$rc" -eq 0 ] || fail "the guard must still allow the picker, got exit $rc: $(cat "$TMP_ROOT/err")"
  [ ! -s "$TMP_ROOT/out" ] && [ ! -s "$TMP_ROOT/err" ] || fail "an allow that files a call must stay silent"
  row=$(row_of "$home" toolu_filed1)
  case "$row" in helm-q-[0-9a-f]*) ;; *) fail "the picker's question was not filed as a held call: '$row'" ;; esac
  show=$(show_row "$home" "$row")
  [ "$(field "$show" hold_kind)" = captain ] || fail "the filed row is not held for the captain: $show"
  reason=$(field "$show" hold_reason)
  assert_contains "$reason" "options: Ship it|Wait; recommended: Ship it; ask: Ship the calls mirror today?" \
    "the call must carry the picker's options, its recommended one and its question"
  assert_contains "$reason" "Wait - Hold until Monday." "the reason must keep each option's description"
  [ "$(grep -c '^- \[ \] helm-q-' "$home/data/backlog.md")" -eq 1 ] || fail "one question must file exactly one row"

  # The same question asked again while its call is open is the same record.
  open_picker "$home" toolu_filed2 "$input" >/dev/null 2>&1 || fail "the re-asked picker must be allowed"
  [ "$(row_of "$home" toolu_filed2)" = "$row" ] || fail "a re-asked open question must reuse its call"
  [ "$(grep -c '^- \[ \] helm-q-' "$home/data/backlog.md")" -eq 1 ] || fail "a re-ask must not file a second row"
  # After an Escape cancel, main finds the open call by the question it asked.
  [ "$(in_home "$home" "$CALL" find "Ship the calls mirror today?")" = "$row" ] \
    || fail "find must print the open call the question was filed as"
  in_home "$home" "$CALL" find "Never asked?" >/dev/null 2>&1 && fail "find must fail for a question with no open call"

  # A re-ask under another header is still that call, with its first title.
  open_picker "$home" toolu_filed3 "$(printf '%s' "$input" | jq -c '.questions[0].header = "Release"')" >/dev/null 2>&1 \
    || fail "the re-asked picker must be allowed"
  [ "$(row_of "$home" toolu_filed3)" = "$row" ] || fail "a re-ask under a new header must still be filed on its call"
  pass "an allowed picker files each question as one held call with the same options, and a re-ask reuses it"
}

test_a_denied_picker_files_nothing() {
  local home rc=0
  home=$(make_primary denied)
  printf 'window=fixture\n' > "$home/state/fixture-task.meta"
  open_picker "$home" toolu_denied "$(picker_input "Ship it?")" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "with work under way and no captain present the picker must be denied, got $rc"
  [ ! -e "$home/state/question-calls/toolu_denied" ] || fail "a denied picker must file nothing"
  ! grep -q 'helm-q-' "$home/data/backlog.md" || fail "a denied picker must add no row"
  pass "a denied picker files no held call"
}

test_a_picker_the_digest_read_refuses_files_nothing() {
  local home rc=0
  home=$(make_primary digest)
  # A session whose start digest spilled and is still unread: the forced digest
  # read refuses every tool, the picker included, though this guard allows it.
  printf 'line\n%.0s' $(seq 1 40) > "$TMP_ROOT/digest.txt"
  in_home "$home" env FM_DIGEST_SPILL_BYTES=10 "$ROOT/bin/fm-digest-read-check.sh" arm sess-unread "$TMP_ROOT/digest.txt"
  jq -cn --argjson input "$(picker_input "Ship before the digest?")" \
    '{hook_event_name: "PreToolUse", session_id: "sess-unread", tool_name: "AskUserQuestion", tool_use_id: "toolu_digest", tool_input: $input}' \
    | in_home "$home" "$ROOT/bin/fm-digest-read-check.sh" check --claude >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "fixture: the unread digest must refuse the picker, got $rc"
  jq -cn --argjson input "$(picker_input "Ship before the digest?")" \
    '{hook_event_name: "PreToolUse", session_id: "sess-unread", tool_name: "AskUserQuestion", tool_use_id: "toolu_digest", tool_input: $input}' \
    | in_home "$home" "$CHECK" --claude >/dev/null 2>&1 || fail "this guard must still allow the picker in an idle home"
  [ ! -e "$home/state/question-calls/toolu_digest" ] || fail "a picker the digest read refuses must file nothing"
  ! grep -q 'helm-q-' "$home/data/backlog.md" || fail "a picker the digest read refuses must add no row"
  pass "a picker the forced digest read refuses files no held call"
}

test_answering_the_picker_resolves_the_held_call() {
  local home input row out show rc=0
  home=$(make_primary helm-first)
  input=$(picker_input "Merge the calls mirror?")
  open_picker "$home" toolu_helm "$input" >/dev/null 2>&1 || fail "picker must be allowed"
  row=$(row_of "$home" toolu_helm)
  out=$(answer_picker "$home" toolu_helm "$input" "Ship it (Recommended)") || fail "the answered hook must exit 0"
  assert_contains "$(jq -r '.hookSpecificOutput.additionalContext' <<< "$out")" "closed their held calls ($row)" \
    "main must learn the picker's answer closed the call"
  show=$(show_row "$home" "$row")
  [ "$(field "$show" state)" = "done" ] || fail "the picker's answer must close the held call: $show"
  assert_contains "$show" "Captain answered this call through the helm picker." "the record must name the helm picker"
  assert_contains "$show" "Answer: Ship it" "the record must hold the picked label without its marker"
  [ ! -e "$home/state/question-calls/toolu_helm" ] || fail "the answered picker's record must be removed"

  # Launchpad's later tap on the same call is refused as already answered.
  out=$(launchpad_answers "$home" "$row" Wait 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a second answer from Launchpad must be refused"
  assert_contains "$out" "skipped: $row (already closed)" "the second answer must be refused as already answered"
  assert_contains "$(show_row "$home" "$row")" "Answer: Ship it" "the first answer must stand"

  # A picker label that is the intake's reserved word is still his answer.
  input=$(picker_input "Ship now or later?" '[{"label":"now"},{"label":"later"}]')
  open_picker "$home" toolu_later "$input" >/dev/null 2>&1 || fail "picker must be allowed"
  row=$(row_of "$home" toolu_later)
  answer_picker "$home" toolu_later "$input" later >/dev/null || fail "the answered hook must exit 0"
  show=$(show_row "$home" "$row")
  [ "$(field "$show" state)" = "done" ] || fail "a picked 'later' label must close its call: $show"
  assert_contains "$show" "Answer: later (picked in the helm picker)" "the reserved label must be recorded as his pick"
  pass "answering the picker closes its held call, and a later Launchpad answer is refused"
}

test_answering_on_launchpad_wins_over_the_open_picker() {
  local home input row out ctx show first
  home=$(make_primary launchpad-first)
  input=$(picker_input "Pick the release day?")
  open_picker "$home" toolu_lp "$input" >/dev/null 2>&1 || fail "picker must be allowed"
  row=$(row_of "$home" toolu_lp)
  first=$row
  launchpad_answers "$home" "$row" Wait >/dev/null || fail "Launchpad's answer must close the call"
  [ "$(field "$(show_row "$home" "$row")" state)" = "done" ] || fail "the Launchpad answer must close the picker's record"

  out=$(answer_picker "$home" toolu_lp "$input" "Ship it (Recommended)") || fail "the answered hook must exit 0"
  ctx=$(jq -r '.hookSpecificOutput.additionalContext' <<< "$out")
  assert_contains "$ctx" "answered held call $row first, through launchpad: \"Wait\"" "main must hear the first answer and where"
  assert_contains "$ctx" "the picker's \"Ship it\" was refused as already answered" "main must hear the picker's answer was refused"
  assert_contains "$ctx" "Act on \"Wait\"" "main must act on the first answer"
  show=$(show_row "$home" "$row")
  assert_contains "$show" "Answer: Wait" "the first answer must stand on the row"
  assert_not_contains "$show" "through the helm picker" "the refused picker answer must record nothing"

  # The same answer on both sides is not a conflict.
  input=$(picker_input "Pick the launch day?")
  open_picker "$home" toolu_same "$input" >/dev/null 2>&1 || fail "picker must be allowed"
  row=$(row_of "$home" toolu_same)
  launchpad_answers "$home" "$row" "Ship it" >/dev/null || fail "Launchpad's answer must close the call"
  ctx=$(answer_picker "$home" toolu_same "$input" "Ship it (Recommended)" | jq -r '.hookSpecificOutput.additionalContext')
  assert_contains "$ctx" "already answered \"Ship it\" through launchpad, the same as the picker" "a matching answer must read as agreement"

  # An answered question asked again is a new call, not the closed one.
  open_picker "$home" toolu_again "$(picker_input "Pick the release day?")" >/dev/null 2>&1 || fail "picker must be allowed"
  [ "$(row_of "$home" toolu_again)" = "$first-2" ] \
    || fail "a re-asked answered question must get its own call $first-2, got '$(row_of "$home" toolu_again)'"
  [ "$(field "$(show_row "$home" "$first-2")" state)" = queued ] || fail "the new call must be open"
  # A call taken off his list another way is no earlier answer: the picker's
  # answer is reported as not recorded, never as refused by a first answer.
  input=$(picker_input "Pick the unheld day?")
  open_picker "$home" toolu_unheld "$input" >/dev/null 2>&1 || fail "picker must be allowed"
  row=$(row_of "$home" toolu_unheld)
  # Lifted the way a script that owns captain holds lifts one; the wrapper
  # refuses an unsanctioned unhold of a captain-held row.
  in_home "$home" env FM_TASKS_AXI_CALLER=fm-captain-hold "$ROOT/bin/fm-tasks-axi.sh" unhold "$row" >/dev/null 2>&1 \
    || fail "fixture: could not unhold $row"
  ctx=$(answer_picker "$home" toolu_unheld "$input" Wait | jq -r '.hookSpecificOutput.additionalContext')
  assert_contains "$ctx" "could not be recorded on held call $row" "an unheld call must be reported as not recorded"
  assert_not_contains "$ctx" "first" "an unheld call must not be reported as answered elsewhere"

  pass "a Launchpad answer closes the picker's call first, and the picker's later answer is refused with the first one named"
}

test_a_question_that_does_not_fit_is_held_with_its_ask() {
  local home input row reason
  home=$(make_primary unfit)
  input=$(jq -cn '{questions: [
      {question: "Which sizes?", header: "Sizes", multiSelect: true,
       options: [{label: "Small", description: "the 2x3"}, {label: "Large", description: "the 4x6"}]},
      {question: "Which colour?", header: "Colour", multiSelect: false,
       options: [{label: "Red"}, {label: "Green"}, {label: "Blue"}, {label: "Grey"}]}]}')
  open_picker "$home" toolu_unfit "$input" >/dev/null 2>&1 || fail "picker must be allowed"
  row=$(row_of "$home" toolu_unfit 0)
  reason=$(field "$(show_row "$home" "$row")" hold_reason)
  assert_contains "$reason" "[reversible; ask: Which sizes?]" "a multi-select question is held with its ask alone"
  assert_contains "$reason" "Options (pick any): Small - the 2x3 | Large - the 4x6" "its options must be listed in the reason"
  row=$(row_of "$home" toolu_unfit 1)
  reason=$(field "$(show_row "$home" "$row")" hold_reason)
  assert_contains "$reason" "[reversible; ask: Which colour?]" "a four-option question is held with its ask alone"
  assert_contains "$reason" "Red | Green | Blue | Grey" "all four options must be listed in the reason"
  pass "a multi-select or four-option question is one held call with its ask and its options in the reason"
}

test_a_question_never_filed_is_reported() {
  local home input ctx
  home=$(make_primary unfiled)
  # A backlog that cannot be read: the hold cannot file the call.
  rm -f "$home/data/backlog.md"
  mkdir "$home/data/backlog.md"
  input=$(picker_input "Ship without a backlog?")
  open_picker "$home" toolu_unfiled "$input" >/dev/null 2>&1 || fail "a failed filing must still allow the picker"
  [ "$(row_of "$home" toolu_unfiled)" = - ] || fail "a failed filing must be recorded as '-'"
  ctx=$(answer_picker "$home" toolu_unfiled "$input" Wait | jq -r '.hookSpecificOutput.additionalContext')
  assert_contains "$ctx" "was never filed as a held call" "main must hear the question was never mirrored"
  pass "a question the hold could not file still opens, and its answer reports it was never mirrored"
}

fm_test_run \
  test_a_picker_question_is_one_held_call \
  test_a_denied_picker_files_nothing \
  test_a_picker_the_digest_read_refuses_files_nothing \
  test_answering_the_picker_resolves_the_held_call \
  test_answering_on_launchpad_wins_over_the_open_picker \
  test_a_question_that_does_not_fit_is_held_with_its_ask \
  test_a_question_never_filed_is_reported

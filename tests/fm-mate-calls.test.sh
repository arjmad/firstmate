#!/usr/bin/env bash
# bin/fm-mate-calls.sh against a real main home and a real secondmate home:
# a secondmate's captain call is held once in the main backlog, his answer
# there reaches the secondmate's own hold exactly once, and every stale,
# retried or repeated answer leaves both records agreeing.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-mate-calls)
STORE_STUB_PID=
trap '[ -z "$STORE_STUB_PID" ] || kill "$STORE_STUB_PID" 2>/dev/null; fm_test_cleanup' EXIT
TASKS_AXI_BIN=$(command -v tasks-axi || true)
SYNC="$ROOT/bin/fm-mate-calls.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

# shellcheck source=tests/captain-hold-helpers.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-helpers.sh"
# shellcheck source=bin/fm-backlog-row-lib.sh disable=SC1091
. "$ROOT/bin/fm-backlog-row-lib.sh"

# A main home and a seeded local secondmate home `<name>-mate` registered in it,
# whose parent channel is the main home's state/<name>-mate.status.
make_pair() {  # <name>; prints "<main> <mate-home>"
  local main mate id=$1-mate
  main=$(make_home "$1-main")
  mate="$TMP_ROOT/$1-mate-home"
  mkdir -p "$mate/data" "$mate/state" "$mate/config" "$mate/projects" "$mate/bin"
  fm_test_tasks_toml "$mate/.tasks.toml"
  printf '# Synthetic secondmate home\n' > "$mate/AGENTS.md"
  printf '%s\n' "$id" > "$mate/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$main" > "$mate/.fm-secondmate-parent"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$mate/data/backlog.md"
  fm_fake_exit0 "$(fm_fakebin "$mate")" tmux treehouse no-mistakes gh gh-axi
  printf -- '- %s - synthetic scope (home: %s; scope: sample calls; projects: sample; added 2026-12-01)\n' \
    "$id" "$mate" > "$main/data/secondmates.md"
  fm_write_secondmate_meta "$main/state/$id.meta" "$mate" "firstmate:fm-$id" sample
  printf '%s %s\n' "$main" "$mate"
}

run_sync() {  # <main> [extra env assignments...]
  local main=$1
  shift
  env PATH="$main/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" FM_HOME="$main" \
    FM_STATE_OVERRIDE="$main/state" FM_DATA_OVERRIDE="$main/data" FM_CONFIG_OVERRIDE="$main/config" \
    "$@" "$SYNC" sync
}

show_in() {  # <home> <id>
  tasks_in "$1" show "$2" --full
}

field_of() {  # <show-output> <field>
  printf '%s\n' "$1" | sed -n "s/^  $2: //p" | head -n 1
}

body_of() {  # <home> <id>
  local body
  body=$(field_of "$(show_in "$1" "$2")" body)
  case "$body" in \"*\") printf '%s' "$body" | jq -r . ;; *) printf '%s' "$body" ;; esac
}

launchpad_answer() {  # <main> <id> <answer>
  printf '%s\t%s\t%s\n' "$2" "$3" "$3" | run_captain "$1" answers --source launchpad
}

test_a_call_is_mirrored_once_and_answered_once() {
  local pair main mate out body digest show
  pair=$(make_pair one); main=${pair% *}; mate=${pair#* }
  run_captain "$mate" hold pack-call --title "Merge the label PR?" --reason "PR needs his word" \
    --kind reversible --options 'Merge it|Hold it' --recommend 'Merge it' --ask 'Merge the label PR now?' \
    --repo sample >/dev/null || fail "the secondmate could not hold its call"

  out=$(run_sync "$main") || fail "the first sync did not converge: $out"
  assert_equals "mirrored: pack-call (secondmate one-mate, captain-hold-pack-call-1)" "$out" "the call was not mirrored"
  show=$(show_in "$main" pack-call)
  assert_equals captain "$(field_of "$show" hold_kind)" "the mirror is not held for the captain"
  assert_contains "$(field_of "$show" title)" "Merge the label PR now?" "the mirror's title is not the call's question"
  assert_contains "$(fm_hold_reason_decode_stream_for "$show")" \
    "[reversible; options: Merge it|Hold it; recommended: Merge it; ask: Merge the label PR now?] PR needs his word" \
    "the mirror lost the call's kind, choices or question"
  body=$(body_of "$main" pack-call)
  assert_contains "$body" "Secondmate call: one-mate captain-hold-pack-call-1" "the mirror does not name its secondmate call"
  assert_contains "$body" "Owner: arjun" "the mirror is not his"
  out=$(run_sync "$main") || fail "a quiet sync failed: $out"
  assert_equals "" "$out" "a second sync changed something: $out"
  assert_equals 1 "$(grep -c '^- \[.\] pack-call ' "$main/data/backlog.md")" "the call was mirrored twice"

  # The secondmate changes the choices under the same key: the mirror asks the new question.
  run_captain "$mate" choices pack-call --options 'Merge it|Hold it|Close it' --recommend 'Hold it' >/dev/null \
    || fail "the secondmate could not change its choices"
  out=$(run_sync "$main") || fail "the changed choices did not sync: $out"
  assert_equals "mirrored: pack-call (secondmate one-mate, captain-hold-pack-call-1)" "$out" "the changed choices were not mirrored"
  assert_contains "$(fm_hold_reason_decode_stream_for "$(show_in "$main" pack-call)")" "options: Merge it|Hold it|Close it; recommended: Hold it" \
    "the mirror still asks the old question"
  out=$(run_sync "$main") || fail "a quiet sync after the refresh failed: $out"
  assert_equals "" "$out" "a refreshed mirror kept changing: $out"
  # A key a status line only quotes in its prose is no call of the secondmate's.
  printf 'working [at=%s]: compared with [key=captain-hold-pack-call-9] in an old note\n' "$(date +%s)" >> "$main/state/one-mate.status"
  printf 'working [at=%s]: still waiting on [key=captain-hold-pack-call-1] from him\n' "$(date +%s)" >> "$main/state/one-mate.status"
  out=$(run_sync "$main") || fail "a status line quoting the call failed the sync: $out"
  assert_equals "" "$out" "a status line quoting the call changed the mirror's question"

  launchpad_answer "$main" pack-call 'Merge it' >/dev/null || fail "Launchpad's keyed answer was refused"
  out=$(run_sync "$main") || fail "the delivering sync failed: $out"
  assert_equals "delivered: pack-call (secondmate one-mate, captain-hold-pack-call-1)" "$out" "the answer was not delivered"
  assert_equals "done" "$(field_of "$(show_in "$mate" pack-call)" state)" "the secondmate's hold did not close"
  digest=$(body_of "$main" pack-call | sed -n 's/^Decision digest: //p' | head -n 1)
  assert_contains "$(body_of "$mate" pack-call)" "Decision digest: $digest" "the secondmate recorded other words than his"
  assert_contains "$(body_of "$mate" pack-call)" "Captain answered this call through launchpad." "the words lost their source"
  assert_equals 1 "$(grep -cF 'resolved [key=captain-hold-pack-call-1]' "$main/state/one-mate.status")" \
    "the secondmate did not report the answer on its channel exactly once"
  grep -qF 'captain-answer:pack-call:captain-hold-pack-call-1' "$mate/state/.wake-queue" 2>/dev/null \
    || grep -rqF 'captain-answer:pack-call' "$mate/state" \
    || fail "the secondmate home was not woken for the answer"

  out=$(run_sync "$main") || fail "a sync after the receipt failed: $out"
  assert_equals "" "$out" "the receipt was not a no-op on the answered mirror: $out"
  assert_equals "done" "$(field_of "$(show_in "$main" pack-call)" state)" "the receipt reopened the mirror"
  pass "a secondmate's call is held once in the main backlog and his Launchpad answer reaches its hold once"
}

test_retries_and_second_answers_keep_the_first() {
  local pair main mate out rc
  pair=$(make_pair two); main=${pair% *}; mate=${pair#* }
  run_captain "$mate" hold retry-call --title "Pick a carrier" --reason "carrier choice pending" --repo sample >/dev/null \
    || fail "the secondmate could not hold its call"
  run_sync "$main" >/dev/null || fail "the call was not mirrored"
  launchpad_answer "$main" retry-call 'Use UPS' >/dev/null || fail "the first answer was refused"

  # The secondmate cannot be reached: the answer waits, recorded once here.
  mv "$mate/.fm-secondmate-home" "$mate/.fm-secondmate-home.away"
  out=$(run_sync "$main") && fail "an unreachable secondmate converged: $out"
  assert_contains "$out" "pending: retry-call" "an unreachable secondmate was not reported pending"
  assert_equals queued "$(field_of "$(show_in "$mate" retry-call)" state)" "the answer landed while unreachable"
  mv "$mate/.fm-secondmate-home.away" "$mate/.fm-secondmate-home"
  out=$(run_sync "$main") || fail "the retry did not converge: $out"
  assert_equals "delivered: retry-call (secondmate two-mate, captain-hold-retry-call-1)" "$out" "the retry did not deliver"

  # The same answer delivered again is a no-op there, and says so.
  run_captain "$main" mate-answer retry-call | tail -n +2 > "$TMP_ROOT/two-words"
  out=$(run_captain "$mate" deliver retry-call --key captain-hold-retry-call-1 < "$TMP_ROOT/two-words") \
    || fail "an exact replay was refused: $out"
  assert_equals "already: retry-call" "$out" "an exact replay was not a no-op"
  assert_equals 1 "$(grep -cF 'resolved [key=captain-hold-retry-call-1]' "$main/state/two-mate.status")" \
    "a replay reported the answer twice"

  # A second, different answer: the first stands on both sides.
  out=$(launchpad_answer "$main" retry-call 'Use FedEx' 2>&1) && fail "a second answer was recorded here: $out"
  assert_contains "$out" "skipped: retry-call (already closed)" "the second answer was not refused here"
  printf 'Captain answered this call through launchpad.\nTask: retry-call\nAnswer: Use FedEx\n' > "$TMP_ROOT/two-other"
  rc=0
  out=$(run_captain "$mate" deliver retry-call --key captain-hold-retry-call-1 < "$TMP_ROOT/two-other") || rc=$?
  assert_equals 3 "$rc" "a different answer to an answered call was not final: $out"
  assert_contains "$out" "stale: retry-call" "a different answer was not reported stale"
  assert_contains "$(body_of "$mate" retry-call)" "Answer: Use UPS" "the first answer did not stand"
  assert_no_grep "Use FedEx" "$mate/data/backlog.md" "the second answer reached the secondmate"
  pass "a retried answer lands once, a replay is a no-op, and a second answer never replaces the first"
}

test_stale_state_is_reported_and_settles() {
  local pair main mate out rc
  pair=$(make_pair three); main=${pair% *}; mate=${pair#* }

  # The secondmate's hold closed outside its script (its row closed by hand,
  # no resolved line): the answer here can never land.
  run_captain "$mate" hold gone-call --title "Approve the refund" --reason "refund pending" --repo sample >/dev/null \
    || fail "the secondmate could not hold gone-call"
  run_sync "$main" >/dev/null || fail "gone-call was not mirrored"
  tasks_in "$mate" unhold gone-call >/dev/null || fail "could not unhold gone-call by hand"
  launchpad_answer "$main" gone-call 'Approve' >/dev/null || fail "the answer to gone-call was refused"
  out=$(run_sync "$main") && fail "an undeliverable answer converged: $out"
  assert_contains "$out" "stale: gone-call (secondmate three-mate, captain-hold-gone-call-1)" "the stale call was not reported"
  assert_contains "$(body_of "$main" gone-call)" "Secondmate call stale: captain-hold-gone-call-1" \
    "the stale delivery was not recorded on the mirror"
  out=$(run_sync "$main") || fail "a recorded stale call kept failing the sync: $out"
  assert_equals "" "$out" "a recorded stale call was reported again"

  # The secondmate's row closed as Done by hand, its captain annotations kept:
  # the answer is not recorded there after the fact.
  run_captain "$mate" hold shut-call --title "Approve the rebate" --reason "rebate pending" --repo sample >/dev/null \
    || fail "the secondmate could not hold shut-call"
  run_sync "$main" >/dev/null || fail "shut-call was not mirrored"
  tasks_in "$mate" "done" shut-call >/dev/null || fail "could not close shut-call by hand"
  launchpad_answer "$main" shut-call 'Approve' >/dev/null || fail "the answer to shut-call was refused"
  out=$(run_sync "$main") && fail "an answer to a call closed by hand converged: $out"
  assert_contains "$out" "stale: shut-call (secondmate three-mate, captain-hold-shut-call-1): (closed in this home without his answer)" \
    "a call closed by hand was not reported stale"
  case "$(body_of "$mate" shut-call)" in *"Resolution mode"*) fail "the answer was recorded on a call closed by hand" ;; esac
  printf 'Approve\n' > "$TMP_ROOT/three-shut"
  out=$(FM_CAPTAIN_HOLD_EXPECT_OCCURRENCE=1 run_captain "$mate" answer shut-call --decision-file "$TMP_ROOT/three-shut" 2>&1) \
    && fail "a keyed answer repaired a call closed by hand: $out"
  assert_contains "$out" "closed in this home without his answer" "the answer path itself let a keyed answer repair the call"

  # The mirror closed here without his words: nothing is delivered, and
  # firstmate hears of it once.
  run_captain "$mate" hold closed-call --title "Approve the swap" --reason "swap pending" --repo sample >/dev/null \
    || fail "the secondmate could not hold closed-call"
  run_sync "$main" >/dev/null || fail "closed-call was not mirrored"
  tasks_in "$main" "done" closed-call >/dev/null || fail "could not close the mirror by hand"
  out=$(run_sync "$main") && fail "a mirror closed without his words converged: $out"
  assert_contains "$out" "stale: closed-call (secondmate three-mate, captain-hold-closed-call-1): closed-call closed with no recorded answer" \
    "a mirror closed without his words was not reported"
  assert_equals captain "$(field_of "$(show_in "$mate" closed-call)" hold_kind)" "a close with no words reached the secondmate"
  out=$(run_sync "$main") || fail "a reported closed mirror kept failing the sync: $out"
  assert_equals "" "$out" "a closed mirror was reported again"

  # The call moved on: an answer for occurrence 1 never lands on occurrence 2.
  run_captain "$mate" hold moved-call --title "Choose a box size" --reason "box size pending" --repo sample >/dev/null \
    || fail "the secondmate could not hold moved-call"
  printf 'Small box\n' > "$TMP_ROOT/three-first"
  run_captain "$mate" answer moved-call --decision-file "$TMP_ROOT/three-first" >/dev/null || fail "moved-call answer failed"
  tasks_in "$mate" reopen moved-call >/dev/null || fail "could not reopen moved-call"
  # (held again later than the first call's record, as a re-hold on another day is)
  FM_CAPTAIN_HOLD_NOW=2099-01-01T00:00:00Z run_captain "$mate" hold moved-call --reason "box size asked again" >/dev/null \
    || fail "moved-call re-hold failed"
  assert_grep 'needs-decision [key=captain-hold-moved-call-2]' "$main/state/three-mate.status" "the re-hold did not open occurrence 2"
  printf 'Large box\n' > "$TMP_ROOT/three-late"
  rc=0
  out=$(run_captain "$mate" deliver moved-call --key captain-hold-moved-call-1 < "$TMP_ROOT/three-late") || rc=$?
  assert_equals 3 "$rc" "a late answer for an earlier call was not final: $out"
  assert_contains "$out" "moved on" "a late answer was not refused as moved on"
  assert_equals captain "$(field_of "$(show_in "$mate" moved-call)" hold_kind)" "the late answer touched the new call"
  # The earlier call's own words, delivered late, are no interrupted close of it.
  rc=0
  out=$(run_captain "$mate" deliver moved-call --key captain-hold-moved-call-1 < "$TMP_ROOT/three-first") || rc=$?
  assert_equals 3 "$rc" "a late same-words answer for an earlier call was not final: $out"
  assert_equals captain "$(field_of "$(show_in "$mate" moved-call)" hold_kind)" "a late same-words answer closed the new call"

  # The owning task torn down: the hold row, not the task, is the record, so
  # the answer still lands with no task record or status file left.
  run_captain "$mate" hold torn-call --title "Ship the torn task?" --reason "ship pending" --repo sample >/dev/null \
    || fail "the secondmate could not hold torn-call"
  rm -f "$mate/state/torn-call.meta" "$mate/state/torn-call.status"
  out=$(run_sync "$main") || true
  launchpad_answer "$main" torn-call 'Ship it' >/dev/null || fail "the answer to torn-call was refused"
  out=$(run_sync "$main")
  assert_contains "$out" "delivered: torn-call" "an answer to a torn-down task's call did not land: $out"

  # Done retention moved the answered mirror out before the secondmate could
  # take it: he is not asked again, and his answer is delivered from the archive.
  run_captain "$mate" hold kept-call --title "Pick the ink" --reason "ink pending" --repo sample >/dev/null \
    || fail "the secondmate could not hold kept-call"
  run_sync "$main" >/dev/null || fail "kept-call was not mirrored"
  launchpad_answer "$main" kept-call 'Black ink' >/dev/null || fail "the answer to kept-call was refused"
  mv "$mate/.fm-secondmate-home" "$mate/.fm-secondmate-home.away"
  for n in 1 2 3 4 5 6 7 8 9 10 11; do
    tasks_in "$main" add "filler-$n" "Filler $n" --kind ship --repo sample >/dev/null || fail "could not add filler row $n"
    tasks_in "$main" "done" "filler-$n" >/dev/null || fail "could not close filler row $n"
  done
  show_in "$main" kept-call >/dev/null 2>&1 && fail "retention kept the answered mirror"
  mv "$mate/.fm-secondmate-home.away" "$mate/.fm-secondmate-home"
  out=$(run_sync "$main") || fail "an archived mirror's answer did not converge: $out"
  assert_equals "delivered: kept-call (secondmate three-mate, captain-hold-kept-call-1)" "$out" \
    "an archived mirror's answer was not delivered"
  ! grep -q '^- \[ \] kept-call ' "$main/data/backlog.md" || fail "an archived mirror was asked again"
  assert_contains "$(body_of "$mate" kept-call)" "Answer: Black ink" "the archived answer reached the secondmate as other words"
  out=$(run_sync "$main") || fail "a delivered archived call kept failing the sync: $out"
  assert_equals "" "$out" "a delivered archived call was still reported"
  pass "stale, moved-on and torn-down calls settle without a wrong answer landing"
}

# A page answers a mirror with the call it showed (`call=<key>`, as Launchpad
# sends it): words a stale page gives to an older call never land on the newer
# call the mirror moved on to.
test_a_stale_page_answer_never_lands_on_a_newer_call() {
  local pair main mate out rc
  pair=$(make_pair five); main=${pair% *}; mate=${pair#* }
  run_captain "$mate" hold tab-call --title "Order boxes?" --reason "box order pending" --repo sample >/dev/null \
    || fail "the secondmate could not hold tab-call"
  run_sync "$main" >/dev/null || fail "tab-call was not mirrored"
  printf 'tab-call\tOrder now\tOrder now\tcall=captain-hold-tab-call-1\n' | run_captain "$main" answers --source launchpad >/dev/null \
    || fail "an answer naming the shown call was refused"
  out=$(run_sync "$main") || fail "the first tab-call answer did not converge: $out"
  assert_equals "delivered: tab-call (secondmate five-mate, captain-hold-tab-call-1)" "$out" "the first answer did not land"
  tasks_in "$mate" reopen tab-call >/dev/null || fail "could not reopen tab-call"
  run_captain "$mate" hold tab-call --reason "box order asked again" >/dev/null || fail "tab-call re-hold failed"
  out=$(run_sync "$main") || fail "the new call was not mirrored: $out"
  assert_equals "mirrored: tab-call (secondmate five-mate, captain-hold-tab-call-2)" "$out" "the mirror did not move on"

  # A page still showing call 1: neither its answer nor its deferral lands.
  rc=0
  out=$(printf 'tab-call\tWait\tWait\tcall=captain-hold-tab-call-1\n' | run_captain "$main" answers --source launchpad) || rc=$?
  assert_equals 1 "$rc" "a stale page's answer was not refused: $out"
  assert_contains "$out" "skipped: tab-call (task tab-call moved on: its call is captain-hold-tab-call-2, and this answer was for captain-hold-tab-call-1)" \
    "a stale page's answer was not refused as moved on"
  rc=0
  out=$(printf 'tab-call\tRemind me\tRemind me\tuntil=2099-02-01 call=captain-hold-tab-call-1\n' \
    | run_captain "$main" answers --source launchpad) || rc=$?
  assert_equals 1 "$rc" "a stale page's deferral was not refused: $out"
  assert_contains "$out" "moved on" "a stale page's deferral was not refused as moved on"
  assert_equals captain "$(field_of "$(show_in "$main" tab-call)" hold_kind)" "a stale page closed the newer call"
  assert_equals - "$(field_of "$(show_in "$main" tab-call)" hold_until | tr -d '"')" "a stale page deferred the newer call"
  case "$(body_of "$main" tab-call)" in *"Answer: Wait"*) fail "a stale page's words were recorded" ;; esac
  out=$(run_sync "$main") || fail "the refused answers broke the sync: $out"
  assert_equals "" "$out" "a refused answer reached the secondmate: $out"

  # A token that names another task's call, or nothing, is skipped.
  out=$(printf 'tab-call\tWait\tWait\tcall=captain-hold-other-call-2\n' | run_captain "$main" answers --source launchpad) \
    && fail "another task's call was accepted: $out"
  assert_contains "$out" "skipped: tab-call (call captain-hold-other-call-2 is not one of its calls)" "another task's call was not refused"
  out=$(printf 'tab-call\tWait\tWait\tcall=\n' | run_captain "$main" answers --source launchpad) \
    && fail "an empty call was accepted: $out"
  assert_contains "$out" "skipped: tab-call (unknown close mode" "an empty call was not refused"

  # The page showing call 2 answers it, and its replay is a no-op.
  printf 'tab-call\tWait\tWait\tcall=captain-hold-tab-call-2\n' > "$TMP_ROOT/five-fresh"
  out=$(run_captain "$main" answers --source launchpad < "$TMP_ROOT/five-fresh") || fail "the fresh page's answer was refused: $out"
  assert_contains "$out" "closed: tab-call" "the fresh page's answer did not close the call"
  out=$(run_captain "$main" answers --source launchpad < "$TMP_ROOT/five-fresh") || fail "the fresh page's replay was refused: $out"
  assert_contains "$out" "closed: tab-call" "the fresh page's replay was not a no-op"
  out=$(run_sync "$main") || fail "the second tab-call answer did not converge: $out"
  assert_equals "delivered: tab-call (secondmate five-mate, captain-hold-tab-call-2)" "$out" "the fresh answer did not land"
  assert_contains "$(body_of "$mate" tab-call)" "Answer: Wait" "the fresh answer reached the secondmate as other words"

  # A row that mirrors no call refuses a line naming one.
  run_captain "$main" hold plain-call --title "Plain call" --reason "plain pending" --repo sample >/dev/null \
    || fail "could not hold plain-call"
  out=$(printf 'plain-call\tYes\tYes\tcall=captain-hold-plain-call-1\n' | run_captain "$main" answers --source launchpad) \
    && fail "a row with no mirrored call took a call's answer: $out"
  assert_contains "$out" "no longer mirrors a secondmate call" "a row with no mirrored call was not refused"
  pass "a stale page's answer or deferral for an older call never lands on the newer call"
}

# A backlog read that fails (a backend error, or a read past its bound) says
# nothing about the call: the sync retries it as `pending:`, never as a final
# `stale:` or a `conflict:` that wakes firstmate.
test_a_failed_backlog_read_is_retried_not_final() {
  local pair main mate out
  pair=$(make_pair six); main=${pair% *}; mate=${pair#* }
  run_captain "$mate" hold slow-call --title "Send the order?" --reason "order pending" --repo sample >/dev/null \
    || fail "the secondmate could not hold slow-call"
  run_sync "$main" >/dev/null || fail "slow-call was not mirrored"
  launchpad_answer "$main" slow-call 'Send it' >/dev/null || fail "the slow-call answer was refused"
  # `show slow-call` errs while slow-error exists, and sleeps past the bound
  # after slow-after's count of reads.
  cat > "$main/fakebin/tasks-axi" <<EOF
#!/usr/bin/env bash
if [ "\$1" = show ] && [ "\$2" = slow-call ]; then
  [ ! -e "$main/slow-error" ] || { echo "backend exploded"; exit 1; }
  if [ -e "$main/slow-after" ]; then
    n=\$((\$(cat "$main/slow-count" 2>/dev/null || echo 0) + 1)); echo "\$n" > "$main/slow-count"
    [ "\$n" -le "\$(cat "$main/slow-after")" ] || sleep 3
  fi
fi
exec "$TASKS_AXI_BIN" "\$@"
EOF
  chmod +x "$main/fakebin/tasks-axi"
  touch "$main/slow-error"
  out=$(run_sync "$main") && fail "a failed read converged: $out"
  assert_contains "$out" "pending: slow-call (secondmate six-mate, captain-hold-slow-call-1): unreadable" "a failed row read was not retried"
  case "$out" in *conflict:*|*stale:*) fail "a failed row read was reported as final: $out" ;; esac
  rm -f "$main/slow-error"
  # The row reads, then reading its answer times out.
  echo 1 > "$main/slow-after"
  out=$(run_sync "$main" FM_BACKLOG_ROW_TIMEOUT_SECS=1) && fail "a timed-out answer read converged: $out"
  assert_contains "$out" "pending: slow-call (secondmate six-mate, captain-hold-slow-call-1): exit 124" "a timed-out answer read was not retried"
  case "$out" in *stale:*) fail "a timed-out answer read was reported stale: $out" ;; esac
  case "$(body_of "$main" slow-call)" in *"Secondmate call stale:"*) fail "a timed-out read marked the call stale" ;; esac
  rm -f "$main/slow-after" "$main/fakebin/tasks-axi"
  out=$(run_sync "$main") || fail "the retried delivery did not converge: $out"
  assert_equals "delivered: slow-call (secondmate six-mate, captain-hold-slow-call-1)" "$out" "the retried delivery did not land"
  pass "a failed or timed-out backlog read is retried as pending, never reported final"
}

test_secondmate_side_settlement_and_new_calls() {
  local pair main mate out
  pair=$(make_pair four); main=${pair% *}; mate=${pair#* }

  # Answered in the secondmate home first: the mirror retires as evidence, never as his words.
  run_captain "$mate" hold local-call --title "Pick the paper" --reason "paper choice pending" --repo sample >/dev/null \
    || fail "the secondmate could not hold local-call"
  run_sync "$main" >/dev/null || fail "local-call was not mirrored"
  printf 'Matte paper\n' > "$TMP_ROOT/four-local"
  run_captain "$mate" answer local-call --decision-file "$TMP_ROOT/four-local" >/dev/null || fail "local answer failed"
  out=$(run_sync "$main") || fail "the retiring sync failed: $out"
  assert_equals "retired: local-call (secondmate four-mate, captain-hold-local-call-1)" "$out" "the mirror did not retire"
  assert_equals "done" "$(field_of "$(show_in "$main" local-call)" state)" "the retired mirror stays open"
  assert_contains "$(body_of "$main" local-call)" "Resolution mode: reconciled" "the mirror closed as his answer"
  assert_contains "$(body_of "$main" local-call)" "Reconciliation evidence:" "the mirror's close carries no evidence"
  out=$(launchpad_answer "$main" local-call 'Gloss paper' 2>&1) && fail "a later Launchpad answer was recorded: $out"
  assert_no_grep "Gloss paper" "$mate/data/backlog.md" "a later answer reached the secondmate"

  # A hand-written resolve that hands the call up leaves the mirror standing.
  run_captain "$mate" hold handed-call --title "Keep the old SKU?" --reason "SKU choice pending" --repo sample >/dev/null \
    || fail "the secondmate could not hold handed-call"
  run_sync "$main" >/dev/null || fail "handed-call was not mirrored"
  printf 'resolved [key=captain-hold-handed-call-1] [at=%s]: moved to your list: the main home holds the call\n' \
    "$(date +%s)" >> "$main/state/four-mate.status"
  out=$(run_sync "$main") || fail "the sync after a hand-written resolve failed: $out"
  assert_equals "" "$out" "a hand-written resolve changed the mirror"
  assert_equals captain "$(field_of "$(show_in "$main" handed-call)" hold_kind)" "a handed-up call left his list"

  # A new call on a task whose mirror was answered reopens that mirror.
  run_captain "$mate" hold again-call --title "Restock now?" --reason "restock pending" --repo sample >/dev/null \
    || fail "the secondmate could not hold again-call"
  run_sync "$main" >/dev/null || fail "again-call was not mirrored"
  launchpad_answer "$main" again-call 'Not yet' >/dev/null || fail "the first again-call answer was refused"
  run_sync "$main" >/dev/null || fail "the first again-call answer was not delivered"
  tasks_in "$mate" reopen again-call >/dev/null || fail "could not reopen again-call"
  run_captain "$mate" hold again-call --reason "restock asked again" >/dev/null || fail "again-call re-hold failed"
  out=$(run_sync "$main") || fail "the new call was not mirrored: $out"
  assert_equals "mirrored: again-call (secondmate four-mate, captain-hold-again-call-2)" "$out" "the new call did not reuse its mirror"
  assert_equals captain "$(field_of "$(show_in "$main" again-call)" hold_kind)" "the reopened mirror is not his call"
  launchpad_answer "$main" again-call 'Restock now' >/dev/null || fail "the second again-call answer was refused"
  out=$(run_sync "$main") || fail "the second answer was not delivered: $out"
  assert_equals "delivered: again-call (secondmate four-mate, captain-hold-again-call-2)" "$out" "the second call's answer did not land"
  assert_contains "$(body_of "$mate" again-call)" "Answer: Restock now" "the second call recorded the wrong words"

  # A third call answered with the same words as the second is its own answer.
  tasks_in "$mate" reopen again-call >/dev/null || fail "could not reopen again-call for its third call"
  run_captain "$mate" hold again-call --reason "restock asked a third time" >/dev/null || fail "again-call third hold failed"
  run_sync "$main" >/dev/null || fail "the third call was not mirrored"
  launchpad_answer "$main" again-call 'Restock now' >/dev/null || fail "the third again-call answer was refused"
  out=$(run_sync "$main") || fail "the same words for the third call were not delivered: $out"
  assert_equals "delivered: again-call (secondmate four-mate, captain-hold-again-call-3)" "$out" "a recurring answer was not delivered"
  assert_equals "done" "$(field_of "$(show_in "$mate" again-call)" state)" "the third call stayed open"
  assert_grep 'resolved [key=captain-hold-again-call-3]' "$main/state/four-mate.status" "the third call was not settled"

  # An older key reappearing open never takes the mirror back.
  printf 'needs-decision [key=captain-hold-again-call-1] [at=%s]: captain hold again-call: restock pending\n' \
    "$(date +%s)" >> "$main/state/four-mate.status"
  out=$(run_sync "$main") || fail "an older open key failed the sync: $out"
  assert_equals "" "$out" "an older open key changed the mirror"
  assert_contains "$(body_of "$main" again-call)" "Secondmate call: four-mate captain-hold-again-call-3" "the mirror lost its newest call"
  out=$(run_captain "$main" hold again-call --reason "restock pending" --secondmate four-mate \
    --secondmate-key captain-hold-again-call-1 2>&1) && fail "an older key rebound the mirror: $out"
  assert_contains "$out" "is behind it" "an older key was not refused as behind"

  # A reopened mirror closed here by hand never sends the last call's words.
  tasks_in "$mate" reopen again-call >/dev/null || fail "could not reopen again-call for its fourth call"
  run_captain "$mate" hold again-call --reason "restock asked a fourth time" >/dev/null || fail "again-call fourth hold failed"
  run_sync "$main" >/dev/null || fail "the fourth call was not mirrored"
  tasks_in "$main" "done" again-call >/dev/null || fail "could not close the fourth mirror by hand"
  out=$(run_sync "$main") && fail "a mirror closed by hand converged: $out"
  assert_contains "$out" "stale: again-call (secondmate four-mate, captain-hold-again-call-4)" "the hand-closed mirror was not reported"
  assert_equals captain "$(field_of "$(show_in "$mate" again-call)" hold_kind)" "the last call's words answered the fourth call"

  # A lost receipt: a newer call settled in the secondmate home still retires
  # a mirror bound to the older call.
  run_captain "$mate" hold lost-call --title "Pick the tape" --reason "tape pending" --repo sample >/dev/null \
    || fail "the secondmate could not hold lost-call"
  run_sync "$main" >/dev/null || fail "lost-call was not mirrored"
  printf 'Clear tape\n' > "$TMP_ROOT/four-lost"
  run_captain "$mate" answer lost-call --decision-file "$TMP_ROOT/four-lost" >/dev/null || fail "lost-call answer failed"
  grep -vF 'resolved [key=captain-hold-lost-call-1]' "$main/state/four-mate.status" > "$TMP_ROOT/four-status" \
    && cat "$TMP_ROOT/four-status" > "$main/state/four-mate.status"
  tasks_in "$mate" reopen lost-call >/dev/null || fail "could not reopen lost-call"
  run_captain "$mate" hold lost-call --reason "tape asked again" >/dev/null || fail "lost-call re-hold failed"
  printf 'Brown tape\n' > "$TMP_ROOT/four-lost-2"
  run_captain "$mate" answer lost-call --decision-file "$TMP_ROOT/four-lost-2" >/dev/null || fail "lost-call second answer failed"
  out=$(run_sync "$main")
  assert_contains "$out" "retired: lost-call (secondmate four-mate, captain-hold-lost-call-2)" "the superseded mirror stayed open"
  assert_equals "done" "$(field_of "$(show_in "$main" lost-call)" state)" "the superseded mirror is still answerable"
  # His "Remind me" date on a mirror survives the secondmate changing its choices.
  run_captain "$mate" hold later-call --title "Order labels?" --reason "label order pending" --kind reversible --repo sample >/dev/null \
    || fail "the secondmate could not hold later-call"
  run_sync "$main" >/dev/null || fail "later-call was not mirrored"
  printf 'later-call\tRemind me\tRemind me\tuntil=2099-01-05\n' | run_captain "$main" answers --source launchpad >/dev/null \
    || fail "Launchpad's deferral was refused"
  assert_equals 2099-01-05 "$(field_of "$(show_in "$main" later-call)" hold_until | tr -d '"')" "the deferral did not land"
  out=$(run_sync "$main") || fail "a deferred mirror failed the sync: $out"
  assert_equals "" "$out" "a deferred mirror changed: $out"
  run_captain "$mate" choices later-call --options 'Order now|Wait' --recommend 'Wait' >/dev/null \
    || fail "the secondmate could not change later-call's choices"
  out=$(run_sync "$main") || fail "the changed choices on a deferred mirror did not sync: $out"
  assert_equals "mirrored: later-call (secondmate four-mate, captain-hold-later-call-1)" "$out" "the deferred mirror was not refreshed"
  assert_equals 2099-01-05 "$(field_of "$(show_in "$main" later-call)" hold_until | tr -d '"')" "the refresh cleared his date"
  launchpad_answer "$main" later-call 'Wait' >/dev/null || fail "the later-call answer was refused"
  out=$(run_sync "$main") || fail "the later-call answer did not converge: $out"
  assert_equals "delivered: later-call (secondmate four-mate, captain-hold-later-call-1)" "$out" "the deferred call's answer did not land"
  # A call held before `--default` retired: the mirror keeps the default as its
  # recommendation, and later syncs leave it alone.
  printf 'needs-decision [key=captain-hold-old-call-1] [at=%s]: captain hold old-call: [reversible; default: Ship it; releases 2026-12-01T00:00:00Z] old ship pending\n' \
    "$(date +%s)" >> "$main/state/four-mate.status"
  out=$(run_sync "$main") || fail "an older hold was not mirrored: $out"
  assert_equals "mirrored: old-call (secondmate four-mate, captain-hold-old-call-1)" "$out" "an older hold was not mirrored once"
  assert_contains "$(fm_hold_reason_decode_stream_for "$(show_in "$main" old-call)")" "[reversible] old ship pending (recommended: Ship it)" \
    "the mirror lost the older hold's default"
  out=$(run_sync "$main") || fail "an older hold's mirror failed the sync: $out"
  assert_equals "" "$out" "an older hold's mirror was held again"
  pass "a call settled in the secondmate home retires its mirror, a handed-up call stays, and a new call reuses its mirror"
}

test_collisions_and_the_remote_route() {
  local pair main mate out stub
  pair=$(make_pair five); main=${pair% *}; mate=${pair#* }

  # A forwarding row for the same row becomes its mirror; any other row under the id is a conflict.
  tasks_in "$main" add fwd-call "Handed off to secondmate five-mate: label work" --kind ship --repo sample \
    --body $'Handed off to: five-mate\n\nOwner: fleet' >/dev/null || fail "could not add the forwarding row"
  tasks_in "$main" hold fwd-call --kind external --reason "handed off to secondmate five-mate" >/dev/null \
    || fail "could not hold the forwarding row"
  run_captain "$mate" hold fwd-call --title "Label work" --reason "label choice pending" --repo sample >/dev/null \
    || fail "the secondmate could not hold fwd-call"
  tasks_in "$main" add own-call "Main's own work" --kind ship --repo sample >/dev/null || fail "could not add own-call"
  run_captain "$mate" hold own-call --title "Own call" --reason "own choice pending" --repo sample >/dev/null \
    || fail "the secondmate could not hold own-call"
  out=$(run_sync "$main") && fail "an id conflict converged: $out"
  assert_contains "$out" "mirrored: fwd-call" "the forwarding row did not become the mirror"
  assert_contains "$out" "conflict: own-call" "an unrelated row under the id was not a conflict"
  assert_equals captain "$(field_of "$(show_in "$main" fwd-call)" hold_kind)" "the forwarding row is not his call"
  show_in "$main" own-call > "$TMP_ROOT/five-own"
  assert_no_grep "Secondmate call:" "$TMP_ROOT/five-own" "the conflicting row was bound to the call"
  assert_no_grep "captain" "$TMP_ROOT/five-own" "the conflicting row was held for the captain"

  # The remote route: an unreachable host waits, then the answer lands through fm-on.
  printf -- '- five-mate - synthetic scope (host: five-host; root: /nonexistent/firstmate; home: %s; scope: sample calls; projects: sample; added 2026-12-01)\n' \
    "$mate" > "$main/data/secondmates.md"
  printf 'Go ahead\n' > "$TMP_ROOT/five-release"
  out=$(run_captain "$main" answer fwd-call --decision-file "$TMP_ROOT/five-release" --release 2>&1) \
    && fail "a release on a mirror left work runnable here: $out"
  assert_contains "$out" "answer it without --release" "a release on a mirror was not refused"
  assert_equals captain "$(field_of "$(show_in "$main" fwd-call)" hold_kind)" "a refused release changed the mirror"
  launchpad_answer "$main" fwd-call 'Label it' >/dev/null || fail "the fwd-call answer was refused"
  # His answer never closes the forwarding row: it waits on the work's outcome again at once.
  assert_equals "five-mate open held" "$(fm_backlog_forwarding_row "$main/data/backlog.md" fwd-call)" \
    "his answer closed the forwarding row"
  assert_equals external "$(field_of "$(show_in "$main" fwd-call)" hold_kind)" "the answered forwarding row is not on its outcome"
  stub="$TMP_ROOT/five-on"
  printf '#!/usr/bin/env bash\nexit 255\n' > "$stub"
  chmod +x "$stub"
  out=$(run_sync "$main" FM_MATE_CALLS_ON="$stub") && fail "an unreachable remote secondmate converged: $out"
  assert_contains "$out" "pending: fwd-call" "an unreachable remote was not pending"
  cat > "$stub" <<SH
#!/usr/bin/env bash
# fm-on.sh --stdin <mate> fm-captain-hold.sh <args>: run it in the mate home.
[ "\$1" = --stdin ] && [ "\$2" = five-mate ] && [ "\$3" = fm-captain-hold.sh ] || exit 64
shift 3
PATH="$mate/fakebin:\$PATH" FM_HOME="$mate" FM_STATE_OVERRIDE="$mate/state" FM_DATA_OVERRIDE="$mate/data" \\
  FM_CONFIG_OVERRIDE="$mate/config" "$ROOT/bin/fm-captain-hold.sh" "\$@"
SH
  out=$(run_sync "$main" FM_MATE_CALLS_ON="$stub")
  assert_contains "$out" "delivered: fwd-call" "the remote route did not deliver: $out"
  assert_contains "$(body_of "$mate" fwd-call)" "Answer: Label it" "the remote secondmate recorded other words"
  # Once the call settles, the forwarding row waits on the secondmate's outcome again.
  # (own-call's conflict stays reported until firstmate settles it.)
  out=$(run_sync "$main" FM_MATE_CALLS_ON="$stub")
  assert_contains "$out" "handed-back: fwd-call (secondmate five-mate, captain-hold-fwd-call-1)" "the forwarding row was not handed back"
  assert_equals "five-mate open held" "$(fm_backlog_forwarding_row "$main/data/backlog.md" fwd-call)" \
    "the forwarding row is not open on the secondmate's outcome"
  assert_equals external "$(field_of "$(show_in "$main" fwd-call)" hold_kind)" "the forwarding row is not an external hold again"
  assert_contains "$(body_of "$main" fwd-call)" "Owner: fleet" "the handed-back forwarding row still waits on him"
  out=$(run_sync "$main" FM_MATE_CALLS_ON="$stub")
  case "$out" in *fwd-call*) fail "a handed-back forwarding row changed again: $out" ;; esac
  # The work's outcome closes it (close-handed-off), and no later sync reopens it.
  tasks_in "$main" unhold fwd-call >/dev/null || fail "could not lift the forwarding row's hold"
  tasks_in "$main" "done" fwd-call >/dev/null || fail "could not close the forwarding row on its outcome"
  out=$(run_sync "$main" FM_MATE_CALLS_ON="$stub")
  case "$out" in *fwd-call*) fail "a finished forwarding row was taken back: $out" ;; esac
  assert_equals "done" "$(field_of "$(show_in "$main" fwd-call)" state)" "a finished forwarding row was reopened"

  # The other order: the outcome closes the forwarding row before the receipt is read.
  tasks_in "$main" add fwd-two "Handed off to secondmate five-mate: box work" --kind ship --repo sample \
    --body $'Handed off to: five-mate\n\nOwner: fleet' >/dev/null || fail "could not add fwd-two"
  tasks_in "$main" hold fwd-two --kind external --reason "handed off to secondmate five-mate" >/dev/null \
    || fail "could not hold fwd-two"
  run_captain "$mate" hold fwd-two --title "Box work" --reason "box choice pending" --repo sample >/dev/null \
    || fail "the secondmate could not hold fwd-two"
  run_sync "$main" FM_MATE_CALLS_ON="$stub" >/dev/null
  launchpad_answer "$main" fwd-two 'Small box' >/dev/null || fail "the fwd-two answer was refused"
  out=$(run_sync "$main" FM_MATE_CALLS_ON="$stub")
  assert_contains "$out" "delivered: fwd-two" "the fwd-two answer was not delivered: $out"
  tasks_in "$main" unhold fwd-two >/dev/null || fail "could not lift fwd-two's hold"
  tasks_in "$main" "done" fwd-two >/dev/null || fail "could not close fwd-two on its outcome"
  out=$(run_sync "$main" FM_MATE_CALLS_ON="$stub")
  assert_contains "$out" "handed-back: fwd-two" "the receipt after the outcome did not settle fwd-two: $out"
  assert_equals "done" "$(field_of "$(show_in "$main" fwd-two)" state)" "the receipt reopened a finished forwarding row"
  out=$(run_sync "$main" FM_MATE_CALLS_ON="$stub")
  case "$out" in *fwd-two*) fail "a settled forwarding row changed again: $out" ;; esac
  pass "a forwarding row becomes the mirror, another row is a conflict, and the remote route retries until it lands"
}

# A secondmate home on the same Fleet Tasks store holds its call as its own row
# (its `home`), which Launchpad shows once as the secondmate's: the sync holds
# no mirror, writes nothing and reports nothing. A row a third home holds
# under a call's id is a conflict. Needs the tasks-axi fork with its home
# scope.
test_a_store_mates_own_call_stands_aside() {
  local pair main mate out store i=0 url before line
  if ! tasks-axi list --help 2>&1 | grep -q TASKS_AXI_FLEET_TASKS_HOME || ! command -v python3 >/dev/null 2>&1; then
    echo "skip: this tasks-axi has no home scope; the store-mate call case needs the fleet-tasks-v6 build"
    return 0
  fi
  pair=$(make_pair homes); main=${pair% *}; mate=${pair#* }
  printf 'fleet-tasks\n' > "$main/config/tasks-axi-backend"
  printf 'fleet-tasks\n' > "$mate/config/tasks-axi-backend"
  store="$TMP_ROOT/homes-store"
  mkdir -p "$store"
  jq -cn '{tasks: [{id: "elsewhere-call", legacy_id: null, title: "A third home call", body: "Owner: arjun",
    lane: "captain", kind: "captain", repo: "sample", domain: "fleet", priority: "p1", owner: "arjun",
    options_json: {ask: "Which?", hold_kind: "captain"}, home: "design", created_by: "operator",
    created_at: "2026-12-10T12:00:00.000Z", updated_at: "2026-12-10T12:00:00.000Z", wake_at: null,
    due_at: null, asked_person: null, batch_tag: null, claim: null}]}' > "$store/tasks.json"
  : > "$store/requests.log"
  python3 -I "$ROOT/tests/assets/fleet-tasks-stub.py" "$store/tasks.json" "$store/port" "$store/requests.log" &
  STORE_STUB_PID=$!
  while [ ! -s "$store/port" ]; do
    i=$((i + 1))
    [ "$i" -le 200 ] || fail "the Fleet Tasks stub did not start"
    sleep 0.05
  done
  url="http://127.0.0.1:$(cat "$store/port")"

  FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url" run_captain "$mate" hold homes-call \
    --title "Ship the homes PR?" --reason "PR needs his word" --kind reversible --options 'Ship it|Hold it' \
    --recommend 'Ship it' --ask 'Ship the homes PR now?' --repo sample >/dev/null \
    || fail "the store mate could not hold its call"
  [ "$(jq -c '.tasks[] | select(.id == "homes-call") | [.home, .lane]' "$store/tasks.json")" = '["homes-mate","captain"]' ] \
    || fail "the store mate's call is not its own captain row: $(jq -c '.tasks[] | select(.id == "homes-call")' "$store/tasks.json")"
  before=$(wc -l < "$store/requests.log")
  out=$(run_sync "$main" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url") \
    || fail "a store mate's own call failed the sync: $out"
  assert_equals "" "$out" "the sync acted on a store mate's own call"
  ! tail -n +"$((before + 1))" "$store/requests.log" | jq -e 'select(.method == "POST")' >/dev/null \
    || fail "the sync wrote to the store for a store mate's own call"

  line=$(grep -F '[key=captain-hold-homes-call-1]' "$main/state/homes-mate.status" | tail -n 1)
  [ -n "$line" ] || fail "the store mate's call reached no channel line"

  # Firstmate relays his words to the mate the way the sync delivers a
  # mirror's answer: the mate's own `fm-captain-hold.sh deliver`, keyed from
  # its channel line (docs/secondmate-parent-channel.md).
  out=$(printf 'Ship it' | FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url" \
    run_captain "$mate" deliver homes-call --key captain-hold-homes-call-1) \
    || fail "the relayed words did not reach the store mate's call: $out"
  assert_contains "$out" "delivered: homes-call" "the relay did not deliver: $out"
  [ "$(jq -r '.tasks[] | select(.id == "homes-call") | .lane' "$store/tasks.json")" = "done" ] \
    || fail "the relayed answer did not close the store mate's call: $(jq -c '.tasks[] | select(.id == "homes-call")' "$store/tasks.json")"
  jq -e 'select(.method == "POST" and (.path | endswith("/homes-call/answer"))) | .body | fromjson | .captain_words | test("Ship it")' \
    "$store/requests.log" >/dev/null || fail "the store mate's call was not answered with his words: $(grep homes-call/answer "$store/requests.log")"
  out=$(run_sync "$main" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url") \
    || fail "the sync after the relay failed: $out"
  assert_equals "" "$out" "the sync acted on a store mate's answered call"

  printf '%s\n' "${line//homes-call/elsewhere-call}" >> "$main/state/homes-mate.status"
  out=$(run_sync "$main" FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="$url") \
    && fail "a third home's row under a call's id converged: $out"
  assert_contains "$out" "conflict: elsewhere-call (secondmate homes-mate, captain-hold-elsewhere-call-1): home design holds the row" \
    "a third home's row was not a conflict: $out"
  assert_equals '"design"' "$(jq -c '.tasks[] | select(.id == "elsewhere-call") | .home' "$store/tasks.json")" \
    "the conflict moved the third home's row"
  kill "$STORE_STUB_PID" 2>/dev/null || true
  STORE_STUB_PID=
  pass "a store mate's own call stands aside in the sync, takes his relayed words through its own deliver, and a third home's row under its id is a conflict"
}

test_a_call_is_mirrored_once_and_answered_once
test_a_store_mates_own_call_stands_aside
test_retries_and_second_answers_keep_the_first
test_stale_state_is_reported_and_settles
test_a_stale_page_answer_never_lands_on_a_newer_call
test_a_failed_backlog_read_is_retried_not_final
test_secondmate_side_settlement_and_new_calls
test_collisions_and_the_remote_route

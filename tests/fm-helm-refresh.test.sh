#!/usr/bin/env bash
# Behavior tests for bin/fm-helm-refresh.sh: when a request is refused, and
# that a granted request's detached owner gives up without typing anything
# when the pane never proves idle or the session changes under it.
#
# The session that holds the lock is a bash symlinked as `claude`, so the
# script's lock-ownership proof sees a real harness ancestor. tmux is pointed
# at an empty socket directory, so no pane on any real server is ever read or
# typed into; the live proof of the /clear path is in
# docs/verification/supervision.md "Helm refresh by /clear".
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SCRIPT="$ROOT/bin/fm-helm-refresh.sh"
GUARD="$ROOT/bin/fm-stow-guard.sh"
TMP_ROOT=$(fm_test_tmproot fm-helm-refresh)
FAKEBIN=$(fm_fakebin "$TMP_ROOT/fakebin")
ln -s /bin/bash "$FAKEBIN/claude"
FAKE_CLAUDE="$FAKEBIN/claude"
EMPTY_TMUX="$TMP_ROOT/tmux"
mkdir -p "$EMPTY_TMUX"
OUT="$TMP_ROOT/out"
ERR="$TMP_ROOT/err"
SID=11111111-2222-3333-4444-555555555555
# A primary checkout for the stow guard's hooks, whose scope check refuses a
# linked worktree such as a task checkout of this repository.
GUARD_ROOT="$TMP_ROOT/guard-root"
mkdir -p "$GUARD_ROOT/bin"
git -C "$GUARD_ROOT" init -q
: > "$GUARD_ROOT/AGENTS.md"

prepare_case() {  # <name>
  CASE_HOME="$TMP_ROOT/cases/$1"
  CASE_STATE="$CASE_HOME/state"
  CASE_CONFIG="$CASE_HOME/config"
  mkdir -p "$CASE_STATE" "$CASE_CONFIG"
  printf 'tokens=1000\nrestart=1\n' > "$CASE_CONFIG/stow-guard"
  printf '%s\n' "$SID" > "$CASE_STATE/.lock-session"
  write_offer "$SID" "$(date +%s)"
}

write_offer() {  # <sid> <at>
  jq -n --arg sid "$1" --argjson at "$2" \
    '{asked:$at, fired:{}, offer:{sid:$sid, at:$at}}' > "$CASE_STATE/.stow-guard.json"
}

SESSIONS=()
# shellcheck disable=SC2329 # EXIT trap.
stop_sessions() {
  local pid
  for pid in "${SESSIONS[@]:-}"; do
    [ -n "$pid" ] || continue
    kill -- "-$pid" 2>/dev/null || true
  done
}
trap stop_sessions EXIT

# run_as_session <subcommand> [env assignments...]
# The fake harness records its own pid as the lock holder, first feeds
# PROMPT_PAYLOAD, when one is passed, to the stow guard's prompt hook, runs the script as
# its child inside a pretend tmux pane unless TMUX_PANE= is passed, publishes
# the exit status, and then stays alive as the session the lock names, in its
# own process group so the EXIT trap can stop it and its sleep together.
run_as_session() {
  local sub=$1 rc_file="$CASE_HOME/request.rc" pid
  shift
  : > "$OUT"
  : > "$ERR"
  rm -f "$rc_file"
  set -m
  # The trailing `:` keeps bash from exec'ing sleep as the -c string's last
  # command, which would change the lock pid's process identity mid-test.
  # shellcheck disable=SC2016 # the session script expands its own arguments.
  env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u TMUX \
    TMUX_PANE=%424242 TMUX_TMPDIR="$EMPTY_TMUX" \
    FM_HOME="$CASE_HOME" FM_STATE_OVERRIDE="$CASE_STATE" FM_CONFIG_OVERRIDE="$CASE_CONFIG" \
    "$@" \
    "$FAKE_CLAUDE" -c 'printf "%s\n" "$$" > "$1/.lock"; [ -z "${PROMPT_PAYLOAD:-}" ] || printf "%s" "$PROMPT_PAYLOAD" | "$7" prompt; "$2" "$3" >"$5" 2>"$6"; printf "%s\n" "$?" > "$4.tmp"; mv "$4.tmp" "$4"; sleep 120; :' _ \
    "$CASE_STATE" "$SCRIPT" "$sub" "$rc_file" "$OUT" "$ERR" "$GUARD" </dev/null >/dev/null 2>&1 &
  pid=$!
  set +m
  SESSIONS+=("$pid")
  wait_until 30 test -f "$rc_file" || fail "the fake session never finished its $sub"
  return "$(cat "$rc_file")"
}

assert_refused() {  # <label> <needle>
  local label=$1 needle=$2 rc=0
  shift 2
  run_as_session request "$@" || rc=$?
  [ "$rc" -eq 1 ] || fail "$label: expected refusal exit 1, got $rc: $(cat "$OUT") $(cat "$ERR")"
  grep -qF "$needle" "$ERR" || fail "$label: refusal did not say '$needle': $(cat "$ERR")"
  [ ! -e "$CASE_STATE/.helm-refresh-pending" ] || fail "$label: a refused request left a pending record"
}

wait_until() {  # <seconds> <command...>
  local deadline=$((SECONDS + $1))
  shift
  until "$@"; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 0.2
  done
}

# owner_finished: the detached owner wrote a final log line.
owner_finished() {
  grep -Eq $'\t(gave-up|failed|finished)\t' "$CASE_STATE/.helm-refresh.log" 2>/dev/null
}

# The detached owner records itself only after its startup checks have read
# the pending request, so a case that then changes the request is testing the
# running owner, not one that has not started yet.
owner_recorded() {
  [ -s "$CASE_STATE/.helm-refresh-owner" ] || owner_finished
}

test_refusals() {
  prepare_case no-opt-in
  : > "$CASE_CONFIG/stow-guard"
  assert_refused "no opt-in" "config/stow-guard does not hold restart=1"

  prepare_case no-offer
  rm -f "$CASE_STATE/.stow-guard.json"
  assert_refused "no offer" "no /stow the captain typed made a restart offer to this session"

  prepare_case other-session
  write_offer other-session "$(date +%s)"
  assert_refused "offer to another session" "no /stow the captain typed made a restart offer to this session"

  prepare_case stale-offer
  write_offer "$SID" "$(( $(date +%s) - 7300 ))"
  assert_refused "stale offer" "is older than 7200s"

  prepare_case no-pane
  assert_refused "no pane" "runs in no tmux or Herdr pane" TMUX_PANE=

  prepare_case afk
  : > "$CASE_STATE/.afk"
  assert_refused "away mode" "away mode is on"

  prepare_case afk-contract
  : > "$CASE_STATE/.afk-contract"
  assert_refused "away mode starting" "away mode is on"

  prepare_case cooldown
  printf '%s\tcleared\ttoken=x\n' "$(( $(date +%s) - 60 ))" > "$CASE_STATE/.helm-refresh.log"
  assert_refused "recent clear" "less than 3600s ago"

  # A /clear whose re-key came too late logs only `typed`, and still counts.
  prepare_case cooldown-typed
  printf '%s\ttyped\ttoken=x\n' "$(( $(date +%s) - 60 ))" > "$CASE_STATE/.helm-refresh.log"
  assert_refused "recent typed clear" "less than 3600s ago"

  prepare_case foreign-lock
  local rc=0
  : > "$OUT"
  : > "$ERR"
  # The lock names this test's own shell, which is not a harness.
  printf '%s\n' "$$" > "$CASE_STATE/.lock"
  env -u HERDR_ENV -u TMUX TMUX_PANE=%424242 TMUX_TMPDIR="$EMPTY_TMUX" \
    FM_HOME="$CASE_HOME" FM_STATE_OVERRIDE="$CASE_STATE" FM_CONFIG_OVERRIDE="$CASE_CONFIG" \
    "$SCRIPT" request >"$OUT" 2>"$ERR" || rc=$?
  [ "$rc" -eq 1 ] || fail "foreign lock: expected refusal, got $rc"
  grep -qF "not in the session that holds the firstmate session lock" "$ERR" \
    || fail "foreign lock: wrong refusal: $(cat "$ERR")"
  pass "request refuses without the opt-in, a matching fresh offer, a pane, the lock, outside away mode, and inside the cooldown"
}

test_granted_request_gives_up_without_typing() {
  local rc=0
  prepare_case granted
  run_as_session request FM_HELM_REFRESH_WAIT=2 FM_HELM_REFRESH_POLL=1 || rc=$?
  [ "$rc" -eq 0 ] || fail "granted request must exit 0, got $rc: $(cat "$ERR")"
  grep -qF "requested; end the turn now" "$OUT" || fail "granted request did not say so: $(cat "$OUT")"
  grep -q $'\trequested\t.*transport=tmux' "$CASE_STATE/.helm-refresh.log" \
    || fail "granted request was not logged: $(cat "$CASE_STATE/.helm-refresh.log")"
  wait_until 30 owner_finished || fail "the owner never finished: $(cat "$CASE_STATE/.helm-refresh.log")"
  grep -q $'\tgave-up\t.*did not end within 2s; nothing was typed' "$CASE_STATE/.helm-refresh.log" \
    || fail "an unprovable pane did not end in a clean give-up: $(cat "$CASE_STATE/.helm-refresh.log")"
  ! grep -q $'\tcleared\t' "$CASE_STATE/.helm-refresh.log" || fail "an unprovable pane was cleared"
  # finish() logs its line first, then removes the records, so wait for them.
  wait_until 10 test ! -e "$CASE_STATE/.helm-refresh-pending" || fail "the give-up left its pending record"
  wait_until 10 test ! -e "$CASE_STATE/.helm-refresh-owner" || fail "the give-up left its owner record"
  pass "a granted request starts a detached owner that gives up untouched when the pane never proves idle"
}

test_typed_stow_offer_is_accepted() {
  local rc=0 primary="$TMP_ROOT/primary" payload
  mkdir -p "$primary/bin"
  git -C "$primary" init -q
  : > "$primary/AGENTS.md"
  payload=$(jq -nc --arg sid "$SID" '{hook_event_name:"UserPromptSubmit", session_id:$sid, prompt:"/stow"}')

  prepare_case typed-stow
  rm -f "$CASE_STATE/.stow-guard.json"
  run_as_session request FM_ROOT_OVERRIDE="$primary" PROMPT_PAYLOAD="$payload" \
    FM_HELM_REFRESH_WAIT=2 FM_HELM_REFRESH_POLL=1 || rc=$?
  [ "$rc" -eq 0 ] || fail "a request after a typed /stow must exit 0, got $rc: $(cat "$ERR")"
  jq -e --arg sid "$SID" '.offer.sid == $sid' "$CASE_STATE/.stow-guard.json" >/dev/null \
    || fail "the typed /stow recorded no offer: $(cat "$CASE_STATE/.stow-guard.json" 2>/dev/null)"
  grep -qF "requested; end the turn now" "$OUT" || fail "the request after a typed /stow did not say so: $(cat "$OUT")"
  wait_until 30 owner_finished || fail "the owner never finished: $(cat "$CASE_STATE/.helm-refresh.log")"

  # The same request with a marked /stow from the fleet finds no offer.
  prepare_case marked-stow
  rm -f "$CASE_STATE/.stow-guard.json"
  payload=$(jq -nc --arg sid "$SID" '{hook_event_name:"UserPromptSubmit", session_id:$sid, prompt:"[fm-from-firstmate]/stow"}')
  assert_refused "a marked /stow" "no /stow the captain typed made a restart offer to this session" \
    FM_ROOT_OVERRIDE="$primary" PROMPT_PAYLOAD="$payload"

  # The guard's own ask records no offer, so its /stow is refused.
  prepare_case guard-asked-stow
  rm -f "$CASE_STATE/.stow-guard.json"
  jq -nc '{message:{usage:{input_tokens:5000}}}' > "$CASE_HOME/transcript.jsonl"
  jq -nc --arg sid "$SID" --arg t "$CASE_HOME/transcript.jsonl" '{session_id:$sid, transcript_path:$t}' \
    | env -u GROK_AGENT -u GROK_HOOK_EVENT TMUX_PANE=%424242 FM_ROOT_OVERRIDE="$primary" FM_HOME="$primary" \
      FM_STATE_OVERRIDE="$CASE_STATE" FM_CONFIG_OVERRIDE="$CASE_CONFIG" "$GUARD" > "$CASE_HOME/ask.out"
  jq -e '.decision == "block"' "$CASE_HOME/ask.out" >/dev/null || fail "the guard did not ask: $(cat "$CASE_HOME/ask.out")"
  assert_refused "a guard-asked /stow" "no /stow the captain typed made a restart offer to this session"
  pass "a typed /stow's offer lets the request through within the TTL, and a marked or guard-asked one leaves it refused"
}

test_session_change_stops_the_owner() {
  local rc=0
  prepare_case session-change
  run_as_session request FM_HELM_REFRESH_WAIT=60 FM_HELM_REFRESH_POLL=1 || rc=$?
  [ "$rc" -eq 0 ] || fail "request must exit 0, got $rc: $(cat "$ERR")"
  printf 'another-session\n' > "$CASE_STATE/.lock-session"
  wait_until 30 owner_finished || fail "the owner never finished: $(cat "$CASE_STATE/.helm-refresh.log")"
  grep -q $'\tgave-up\t.*the session changed before the clear; nothing was typed' "$CASE_STATE/.helm-refresh.log" \
    || fail "a changed session did not stop the owner: $(cat "$CASE_STATE/.helm-refresh.log")"

  prepare_case removed
  rc=0
  run_as_session request FM_HELM_REFRESH_WAIT=60 FM_HELM_REFRESH_POLL=1 || rc=$?
  [ "$rc" -eq 0 ] || fail "request must exit 0, got $rc: $(cat "$ERR")"
  wait_until 30 owner_recorded || fail "the owner never recorded itself: $(cat "$CASE_STATE/.helm-refresh.log")"
  rm -f "$CASE_STATE/.helm-refresh-pending"
  wait_until 30 owner_finished || fail "the owner never finished: $(cat "$CASE_STATE/.helm-refresh.log")"
  grep -q $'\tgave-up\t.*the request was replaced or removed; nothing was typed' "$CASE_STATE/.helm-refresh.log" \
    || fail "a removed request did not stop the owner: $(cat "$CASE_STATE/.helm-refresh.log")"

  prepare_case opt-out
  rc=0
  run_as_session request FM_HELM_REFRESH_WAIT=60 FM_HELM_REFRESH_POLL=1 || rc=$?
  [ "$rc" -eq 0 ] || fail "request must exit 0, got $rc: $(cat "$ERR")"
  printf 'tokens=1000\n' > "$CASE_CONFIG/stow-guard"
  wait_until 30 owner_finished || fail "the owner never finished: $(cat "$CASE_STATE/.helm-refresh.log")"
  grep -q $'\tgave-up\t.*no longer holds restart=1; nothing was typed' "$CASE_STATE/.helm-refresh.log" \
    || fail "a withdrawn opt-in did not stop the owner: $(cat "$CASE_STATE/.helm-refresh.log")"
  pass "the owner stops without typing when the session changes, the request is removed, or the opt-in is withdrawn"
}

# A pane probe for FM_HELM_REFRESH_PANE_PROBE: each call takes the next line of
# $PROBE_SEQ. idle passes; busy fails; busy-captain fails and first writes the
# stow guard's captain prompt record for SID, as the prompt hook does when the
# captain submits a prompt. fleet-prompt submits a from-firstmate message
# through the real stow guard's prompt hook and fails, as the turn it starts is
# busy; end:<text> ends a turn through the real stow guard's Stop hook with
# <text> as its final message and passes; quick:<text> is a fleet-prompt and
# its end:<text> between two polls, and passes. An empty sequence reads busy.
PROBE="$FAKEBIN/pane-probe"
cat > "$PROBE" <<'PROBE_EOF'
#!/usr/bin/env bash
line=$(head -n 1 "$PROBE_SEQ" 2>/dev/null)
tail -n +2 "$PROBE_SEQ" > "$PROBE_SEQ.tmp" 2>/dev/null && mv -f "$PROBE_SEQ.tmp" "$PROBE_SEQ"
fleet_prompt() {
  jq -nc --arg sid "$PROBE_SID" --arg p "[fm-from-firstmate]"$'\xE2\x81\xA3'"check the board" \
    '{hook_event_name:"UserPromptSubmit", session_id:$sid, prompt:$p}' \
    | env -u GROK_AGENT -u GROK_HOOK_EVENT FM_ROOT_OVERRIDE="$PROBE_GUARD_ROOT" "$PROBE_GUARD" prompt >/dev/null 2>&1
}
turn_end() {  # <final message>
  jq -nc --arg sid "$PROBE_SID" --arg m "$1" \
    '{hook_event_name:"Stop", session_id:$sid, stop_hook_active:false, last_assistant_message:$m}' \
    | env -u GROK_AGENT -u GROK_HOOK_EVENT FM_ROOT_OVERRIDE="$PROBE_GUARD_ROOT" "$PROBE_GUARD" >/dev/null 2>&1
}
case "$line" in
  idle) exit 0 ;;
  fleet-prompt) fleet_prompt; exit 1 ;;
  end:*) turn_end "${line#end:}"; exit 0 ;;
  quick:*) fleet_prompt; turn_end "${line#quick:}"; exit 0 ;;
  busy-captain)
    printf '%s\t%s\t%s\n' "$(date +%s)" captain "$PROBE_SID" > "$PROBE_STATE/.helm-refresh-last-prompt" ;;
esac
exit 1
PROBE_EOF
chmod +x "$PROBE"

# run_probed <name> <sequence...>: a granted request whose pane reads the
# sequence; the fake send below takes its /clear, which does not re-key.
run_probed() {
  local name=$1 rc=0
  shift
  prepare_case "$name"
  printf '%s\n' "$@" > "$CASE_HOME/seq"
  run_as_session request FM_HELM_REFRESH_WAIT="${PROBED_WAIT:-30}" FM_HELM_REFRESH_POLL=1 FM_HELM_REFRESH_CLEAR_WAIT=1 \
    FM_HELM_REFRESH_PANE_PROBE="$PROBE" PROBE_SEQ="$CASE_HOME/seq" PROBE_STATE="$CASE_STATE" PROBE_SID="$SID" \
    PROBE_GUARD="$GUARD" PROBE_GUARD_ROOT="$GUARD_ROOT" FM_HELM_REFRESH_SEND="$SEND" SEND_LOG="$CASE_HOME/sent" SEND_NO_REKEY=1 || rc=$?
  [ "$rc" -eq 0 ] || fail "$name: request must exit 0, got $rc: $(cat "$ERR")"
  wait_until 40 owner_finished || fail "$name: the owner never finished: $(cat "$CASE_STATE/.helm-refresh.log")"
}

test_fleet_wake_after_proof_retries() {
  run_probed fleet-wake idle fleet-prompt busy busy "end:Captain, shipshape." idle idle idle
  local log="$CASE_STATE/.helm-refresh.log"
  grep -q $'\tretry\t.*a fleet wake started a turn' "$log" || fail "a fleet wake did not log a retry: $(cat "$log")"
  grep -q $'\ttyped\t' "$log" || fail "the owner did not go on to /clear after the fleet turn ended: $(cat "$log")"
  ! grep -q $'\tgave-up\t' "$log" || fail "a fleet wake made the owner give up: $(cat "$log")"
  wait_until 10 test ! -e "$CASE_STATE/.helm-refresh-last-prompt" || fail "the owner left the prompt record behind"
  wait_until 10 test ! -e "$CASE_STATE/.helm-refresh-last-reply" || fail "the owner left the reply record behind"

  # A fleet turn that starts and ends between two polls leaves the pane idle;
  # its record still starts the proofs over.
  run_probed quick-fleet idle "quick:Captain, shipshape." idle idle idle
  log="$CASE_STATE/.helm-refresh.log"
  grep -q $'\tretry\t' "$log" || fail "a fleet turn between polls did not retry: $(cat "$log")"
  grep -q $'\ttyped\t' "$log" || fail "the owner did not go on to /clear after a quick fleet turn: $(cat "$log")"

  # The other no-op reply repeats the first line of the reply before it, here
  # the stow turn's own.
  run_probed repeat-fleet "end:Receipt: reset-safe; starting fresh." idle fleet-prompt \
    "end:Receipt: reset-safe; starting fresh." idle idle idle
  log="$CASE_STATE/.helm-refresh.log"
  grep -q $'\tretry\t' "$log" || fail "a repeating fleet turn did not retry: $(cat "$log")"
  grep -q $'\ttyped\t' "$log" || fail "the owner did not go on to /clear after a repeating fleet turn: $(cat "$log")"
  pass "a fleet wake that ends with a no-op reply resets the proof, logs a retry, and the clear goes on"
}

# A fleet turn whose final message is not a no-op reply may hold an ask the
# captain sees only in chat, so the owner keeps the session: it gives up with
# nothing typed, whether that turn started after the idle proof or before it.
ASK="end:Captain, PR ready: https://github.com/example/repo/pull/9 - merge it?"

assert_kept_for_the_captain() {  # <label>
  local log="$CASE_STATE/.helm-refresh.log"
  ! grep -q $'\ttyped\t' "$log" || fail "$1: /clear was typed over a fleet turn's reply to the captain: $(cat "$log")"
  grep -q $'\tgave-up\t.*turn ended with a message for the captain; nothing was typed' "$log" \
    || fail "$1: the owner did not give up on the fleet turn's reply: $(cat "$log")"
}

test_fleet_turn_reply_for_the_captain_keeps_the_session() {
  run_probed reply-after-proof idle fleet-prompt busy "$ASK" idle idle idle
  assert_kept_for_the_captain "after the proof"
  run_probed reply-before-proof fleet-prompt busy "$ASK" idle idle idle
  assert_kept_for_the_captain "before any proof"
  # A retried turn whose reply is recorded during the last probe before /clear.
  run_probed reply-at-last-probe idle fleet-prompt idle idle "$ASK" idle idle
  assert_kept_for_the_captain "at the last probe"

  # A fleet turn whose end the Stop hook never recorded is never cleared over.
  local log
  PROBED_WAIT=5 run_probed unjudged idle fleet-prompt idle idle idle idle idle idle idle idle idle idle
  log="$CASE_STATE/.helm-refresh.log"
  ! grep -q $'\ttyped\t' "$log" || fail "/clear was typed over a fleet turn with no recorded end: $(cat "$log")"
  grep -q $'\tgave-up\t.*did not end within 5s; nothing was typed' "$log" \
    || fail "a fleet turn with no recorded end did not run out the wait: $(cat "$log")"
  pass "a fleet turn that ends with a message for the captain, or with no recorded end, keeps the session"
}

test_captain_prompt_or_draft_gives_up() {
  run_probed captain-prompt idle busy-captain busy idle idle
  grep -q $'\tgave-up\t.*the captain sent a new prompt after the request; nothing was typed' "$CASE_STATE/.helm-refresh.log" \
    || fail "a captain prompt did not stop the owner: $(cat "$CASE_STATE/.helm-refresh.log")"
  ! grep -q $'\ttyped\t' "$CASE_STATE/.helm-refresh.log" || fail "a captain prompt was cleared"

  run_probed draft idle busy idle idle
  grep -q $'\tgave-up\t.*the pane left idle after the stow.s turn ended; nothing was typed' "$CASE_STATE/.helm-refresh.log" \
    || fail "a busy pane with no prompt record did not give up: $(cat "$CASE_STATE/.helm-refresh.log")"
  ! grep -q $'\tretry\t' "$CASE_STATE/.helm-refresh.log" || fail "a draft was retried"

  # A fleet record older than the proof does not explain a new busy pane.
  run_probed stale-fleet idle fleet-prompt busy "end:Captain, shipshape." busy idle idle
  grep -q $'\tretry\t' "$CASE_STATE/.helm-refresh.log" || fail "stale-fleet: the first fleet wake did not retry"
  grep -q $'\tgave-up\t.*the pane left idle' "$CASE_STATE/.helm-refresh.log" \
    || fail "a later busy pane with only an older fleet record did not give up: $(cat "$CASE_STATE/.helm-refresh.log")"
  pass "a captain prompt, a draft, or a busy pane with no new fleet record still gives up without typing"
}

# prepare_daily_case <name>: a daily=1 home whose stow guard just made its
# daily ask to SID.
prepare_daily_case() {
  prepare_case "$1"
  printf 'tokens=1000\ndaily=1\n' > "$CASE_CONFIG/stow-guard"
  write_daily "$SID" "$(date +%s)"
}

write_daily() {  # <sid> <at>
  jq -n --arg sid "$1" --argjson at "$2" \
    '{asked:$at, fired:{}, daily:{sid:$sid, at:$at}}' > "$CASE_STATE/.stow-guard.json"
}

assert_daily_refused() {  # <label> <needle> [env assignments...]
  local label=$1 needle=$2 rc=0
  shift 2
  run_as_session daily "$@" || rc=$?
  [ "$rc" -eq 1 ] || fail "$label: expected refusal exit 1, got $rc: $(cat "$OUT") $(cat "$ERR")"
  grep -qF "$needle" "$ERR" || fail "$label: refusal did not say '$needle': $(cat "$ERR")"
  [ ! -e "$CASE_STATE/.helm-refresh-pending" ] || fail "$label: a refused daily request left a pending record"
}

queue_wake() {  # one durable row the main actor has not acknowledged
  printf 'w\t7\tcheck\tprobe\tcheck: probe\n' >> "$CASE_STATE/.wake-queue"
}

test_daily_refusals() {
  local now
  now=$(date +%s)
  prepare_daily_case daily-no-opt-in
  printf 'tokens=1000\nrestart=1\n' > "$CASE_CONFIG/stow-guard"
  assert_daily_refused "restart=1 without daily=1" "config/stow-guard does not hold daily=1"

  prepare_daily_case daily-no-record
  write_offer "$SID" "$now"
  assert_daily_refused "a typed offer only" "the stow guard made no daily /stow ask to this session"

  prepare_daily_case daily-other-session
  write_daily other-session "$now"
  assert_daily_refused "a daily ask to another session" "the stow guard made no daily /stow ask to this session"

  prepare_daily_case daily-stale
  write_daily "$SID" "$((now - 7300))"
  assert_daily_refused "a stale daily ask" "the daily /stow ask is older than 7200s"

  prepare_daily_case daily-question
  : > "$CASE_STATE/.question-open"
  assert_daily_refused "an open question" "a captain question is open"

  prepare_daily_case daily-captain-after
  write_daily "$SID" "$now"
  printf '%s\t%s\n' "$((now + 1))" "$SID" > "$CASE_STATE/.helm-refresh-last-captain"
  assert_daily_refused "a captain prompt after the ask" "so it may be unanswered"

  prepare_daily_case daily-captain-recent
  printf '%s\t%s\n' "$((now - 100))" "$SID" > "$CASE_STATE/.helm-refresh-last-captain"
  assert_daily_refused "a recent captain prompt" "less than 1800s ago"

  prepare_daily_case daily-once-a-day
  printf '%s\ttyped\ttoken=x sid=y mode=daily submit=empty\n' "$((now - 7200))" > "$CASE_STATE/.helm-refresh.log"
  assert_daily_refused "a daily clear two hours ago" "less than 72000s ago"

  prepare_daily_case daily-afk
  : > "$CASE_STATE/.afk"
  assert_daily_refused "away mode" "away mode is on"

  # The daily record never stands in for a typed offer.
  prepare_daily_case daily-not-typed
  printf 'tokens=1000\nrestart=1\ndaily=1\n' > "$CASE_CONFIG/stow-guard"
  assert_refused "a daily ask to request" "no /stow the captain typed made a restart offer to this session"
  pass "daily refuses without daily=1, its own fresh ask, outside away mode, and while a question, a captain prompt or today's clear stands"
}

# A send for FM_HELM_REFRESH_SEND that plays the session: /clear re-keys
# state/.lock-session to NEW_SID unless SEND_NO_REKEY is set, and the doorbell
# runs the drain record as the fresh session would unless SEND_NO_DRAIN is
# set. SEND_FAIL_CLEAR makes /clear read send-failed, as when no Enter went in;
# SEND_FAIL_CLEAR=draft also leaves the pane reading busy, as a typed /clear would. Every text it gets is appended to SEND_LOG.
SEND="$FAKEBIN/fake-send"
cat > "$SEND" <<'SEND_EOF'
#!/usr/bin/env bash
printf '%s\n' "$3" >> "$SEND_LOG"
case "$3" in
  /clear)
    if [ -e "$PROBE_STATE/.wake-queue.lock" ]; then echo queue-locked >> "$SEND_LOG"; fi
    if [ -n "${SEND_FAIL_CLEAR:-}" ]; then
      # draft: the text stayed in the composer, so the pane reads busy from here.
      [ "$SEND_FAIL_CLEAR" != draft ] || : > "$PROBE_SEQ"
      echo send-failed
      exit 0
    fi
    [ -n "${SEND_NO_REKEY:-}" ] || printf '%s\n' "$NEW_SID" > "$PROBE_STATE/.lock-session" ;;
  *) [ -n "${SEND_NO_DRAIN:-}" ] || printf '%s\t%s\n' "$(date +%s)" "$NEW_SID" > "$PROBE_STATE/.helm-refresh-drained" ;;
esac
echo empty
SEND_EOF
chmod +x "$SEND"
NOTIFY="$FAKEBIN/fake-notify"
cat > "$NOTIFY" <<'NOTIFY_EOF'
#!/usr/bin/env bash
printf '%s\n' "${*: -1}" >> "$NOTIFY_LOG"
NOTIFY_EOF
chmod +x "$NOTIFY"
NEW_SID=99999999-8888-7777-6666-555555555555

# run_daily <name> [env assignments...]: a granted daily request whose pane
# always reads idle, played by the fake send. DAILY_NO_NOTIFY=1 leaves the
# notify_command line out; DAILY_QUEUE_FIRST=1 queues a wake before the request.
run_daily() {
  local name=$1 rc=0
  shift
  prepare_daily_case "$name"
  [ -z "${DAILY_QUEUE_FIRST:-}" ] || queue_wake
  # DAILY_LOCK_HOLDER=<pid>: the wake queue lock is held by that live process.
  if [ -n "${DAILY_LOCK_HOLDER:-}" ]; then
    mkdir "$CASE_STATE/.wake-queue.lock" && printf '%s\n' "$DAILY_LOCK_HOLDER" > "$CASE_STATE/.wake-queue.lock/pid"
  fi
  [ -n "${DAILY_NO_NOTIFY:-}" ] || printf 'notify_command=%s --subject helm\n' "$NOTIFY" >> "$CASE_CONFIG/stow-guard"
  yes idle | head -n 400 > "$CASE_HOME/seq"
  run_as_session daily FM_HELM_REFRESH_WAIT=30 FM_HELM_REFRESH_POLL=1 FM_HELM_REFRESH_CLEAR_WAIT=2 \
    FM_HELM_REFRESH_KICK_WAIT=10 FM_HELM_REFRESH_DRAIN_WAIT=3 \
    FM_HELM_REFRESH_PANE_PROBE="$PROBE" PROBE_SEQ="$CASE_HOME/seq" PROBE_STATE="$CASE_STATE" PROBE_SID="$SID" \
    PROBE_GUARD="$GUARD" PROBE_GUARD_ROOT="$GUARD_ROOT" FM_HELM_REFRESH_SEND="$SEND" SEND_LOG="$CASE_HOME/sent" NEW_SID="$NEW_SID" NOTIFY_LOG="$CASE_HOME/notified" \
    "$@" || rc=$?
  [ "$rc" -eq 0 ] || fail "$name: daily must exit 0, got $rc: $(cat "$ERR")"
}

test_daily_clears_drains_and_finishes() {
  local log
  run_daily daily-ok
  log="$CASE_STATE/.helm-refresh.log"
  wait_until 40 owner_finished || fail "the daily owner never finished: $(cat "$log")"
  grep -q $'\trequested\t.*mode=daily' "$log" || fail "the daily request was not logged as daily: $(cat "$log")"
  grep -q $'\ttyped\t.*mode=daily' "$log" || fail "the daily /clear was not logged as daily: $(cat "$log")"
  grep -q $'\tfinished\t.*new_sid='"$NEW_SID"'.*drained=' "$log" \
    || fail "the daily refresh did not finish on the fresh session's drain: $(cat "$log")"
  grep -qx /clear "$CASE_HOME/sent" || fail "no /clear was sent: $(cat "$CASE_HOME/sent")"
  grep -qx queue-locked "$CASE_HOME/sent" || fail "the daily /clear was sent without the wake queue lock held"
  [ ! -e "$CASE_STATE/.wake-queue.lock" ] || fail "the owner left the wake queue lock behind"
  grep -rqF 'bin/fm-helm-refresh.sh drain' "$CASE_STATE/operational-inbox" \
    || fail "the doorbell's record did not ask for the drain: $(cat "$CASE_STATE"/operational-inbox/*.msg 2>/dev/null)"
  [ ! -e "$CASE_HOME/notified" ] || fail "a good refresh alerted: $(cat "$CASE_HOME/notified")"
  pass "daily clears an idle helm under the wake queue lock, rings the doorbell, and finishes once the fresh session drained, with no alert"
}

test_daily_waits_for_a_queued_wake() {
  local log
  run_daily daily-wake-wait FM_HELM_REFRESH_WAIT=60
  log="$CASE_STATE/.helm-refresh.log"
  queue_wake
  sleep 4
  ! grep -q $'\ttyped\t' "$log" || fail "daily typed /clear over a queued wake: $(cat "$log")"
  : > "$CASE_STATE/.wake-queue"
  wait_until 40 owner_finished || fail "the owner never finished after the wake cleared: $(cat "$log")"
  grep -q $'\tfinished\t' "$log" || fail "the daily refresh did not go on once the wake was acknowledged: $(cat "$log")"

  # A wake already queued when the daily request runs is waited for, too.
  DAILY_QUEUE_FIRST=1 run_daily daily-wake-first FM_HELM_REFRESH_WAIT=60
  log="$CASE_STATE/.helm-refresh.log"
  grep -q $'\trequested\t' "$log" || fail "a queued wake refused the daily request: $(cat "$ERR")"
  sleep 4
  ! grep -q $'\ttyped\t' "$log" || fail "daily typed /clear over a wake queued before the request: $(cat "$log")"
  : > "$CASE_STATE/.wake-queue"
  wait_until 40 owner_finished || fail "the owner never finished after the earlier wake cleared: $(cat "$log")"
  grep -q $'\tfinished\t' "$log" || fail "the daily refresh did not go on once the earlier wake was acknowledged: $(cat "$log")"

  # A wake that is never acknowledged ends in a give-up with nothing typed.
  DAILY_QUEUE_FIRST=1 run_daily daily-wake-stuck FM_HELM_REFRESH_WAIT=4
  log="$CASE_STATE/.helm-refresh.log"
  wait_until 40 owner_finished || fail "the owner never finished with a stuck wake: $(cat "$log")"
  grep -q $'\tgave-up\t.*did not end within 4s; nothing was typed' "$log" || fail "a stuck wake did not end in a give-up: $(cat "$log")"
  ! grep -q $'\ttyped\t' "$log" || fail "daily typed /clear over a stuck wake: $(cat "$log")"
  pass "daily never types /clear while a wake is queued, before or after the request, and clears once it is acknowledged"
}

# guard_turn <final message>: one fleet turn in the case's session, through the
# real stow guard's prompt and Stop hooks.
guard_turn() {
  local mark=$'\xE2\x81\xA3'
  jq -nc --arg sid "$SID" --arg p "[fm-from-firstmate]${mark}check the board" \
    '{hook_event_name:"UserPromptSubmit", session_id:$sid, prompt:$p}' \
    | env -u GROK_AGENT -u GROK_HOOK_EVENT FM_ROOT_OVERRIDE="$GUARD_ROOT" FM_HOME="$CASE_HOME" FM_STATE_OVERRIDE="$CASE_STATE" \
      FM_CONFIG_OVERRIDE="$CASE_CONFIG" "$GUARD" prompt >/dev/null 2>&1
  jq -nc --arg sid "$SID" --arg m "$1" \
    '{hook_event_name:"Stop", session_id:$sid, stop_hook_active:false, last_assistant_message:$m}' \
    | env -u GROK_AGENT -u GROK_HOOK_EVENT FM_ROOT_OVERRIDE="$GUARD_ROOT" FM_HOME="$CASE_HOME" FM_STATE_OVERRIDE="$CASE_STATE" \
      FM_CONFIG_OVERRIDE="$CASE_CONFIG" "$GUARD" >/dev/null 2>&1
}

test_daily_keeps_a_queued_wakes_reply_for_the_captain() {
  local log
  # The queued wake's turn ends with a message for the captain, and then the
  # wake is acknowledged: the daily owner, which waited for it, keeps the session.
  DAILY_QUEUE_FIRST=1 run_daily daily-wake-reply FM_HELM_REFRESH_WAIT=60
  log="$CASE_STATE/.helm-refresh.log"
  wait_until 30 owner_recorded || fail "the daily owner never recorded itself: $(cat "$log")"
  guard_turn "${ASK#end:}"
  : > "$CASE_STATE/.wake-queue"
  wait_until 40 owner_finished || fail "the daily owner never finished: $(cat "$log")"
  assert_kept_for_the_captain "daily queued wake"
  pass "daily keeps the session when the queued wake it waited for ends with a message for the captain"
}

test_daily_gives_up_before_clear() {
  local log
  # A captain prompt stamped after the daily ask, here while a wake holds the
  # owner, stops it with nothing typed.
  DAILY_QUEUE_FIRST=1 run_daily daily-captain-late FM_HELM_REFRESH_WAIT=60
  log="$CASE_STATE/.helm-refresh.log"
  printf '%s\t%s\n' "$(date +%s)" "$SID" > "$CASE_STATE/.helm-refresh-last-captain"
  wait_until 40 owner_finished || fail "the owner never finished after a late captain prompt: $(cat "$log")"
  grep -q $'\tgave-up\t.*the captain sent a prompt after the daily /stow began; nothing was typed' "$log" \
    || fail "a late captain prompt did not stop the owner: $(cat "$log")"

  # A captain prompt that lands while the owner waits for the wake queue lock
  # is seen once it holds the lock.
  sleep 60 &
  SESSIONS+=("$!")
  DAILY_LOCK_HOLDER=$! run_daily daily-captain-during-lock FM_HELM_REFRESH_WAIT=60
  log="$CASE_STATE/.helm-refresh.log"
  sleep 3
  printf '%s\t%s\n' "$(date +%s)" "$SID" > "$CASE_STATE/.helm-refresh-last-captain"
  rm -rf "$CASE_STATE/.wake-queue.lock"
  wait_until 40 owner_finished || fail "the owner never finished after the lock freed: $(cat "$log")"
  grep -q $'\tgave-up\t.*the captain sent a prompt after the daily /stow began; nothing was typed' "$log" \
    || fail "a captain prompt during the lock wait did not stop the owner: $(cat "$log")"
  ! grep -qx /clear "$CASE_HOME/sent" 2>/dev/null || fail "the owner sent /clear after a captain prompt during the lock wait"

  # A /clear the backend never submitted is a give-up, with no typed line and no alert.
  run_daily daily-send-failed SEND_FAIL_CLEAR=1
  log="$CASE_STATE/.helm-refresh.log"
  wait_until 40 owner_finished || fail "the owner never finished after send-failed: $(cat "$log")"
  grep -q $'\tgave-up\t.*read send-failed and the composer is empty; nothing was submitted' "$log" \
    || fail "send-failed did not give up: $(cat "$log")"
  ! grep -q $'\ttyped\t' "$log" || fail "send-failed was logged as typed: $(cat "$log")"
  [ ! -e "$CASE_HOME/notified" ] || fail "send-failed alerted: $(cat "$CASE_HOME/notified")"
  pass "daily gives up with nothing submitted on a captain prompt after the ask or a /clear that read send-failed"
}

test_failure_after_clear_keeps_the_session_and_alerts_once() {
  local log lock_pid
  run_daily daily-no-drain SEND_NO_DRAIN=1
  log="$CASE_STATE/.helm-refresh.log"
  lock_pid=$(head -n 1 "$CASE_STATE/.lock")
  wait_until 40 owner_finished || fail "the owner never finished: $(cat "$log")"
  grep -q $'\tfailed\t.*did not drain within 3s' "$log" || fail "a fresh session that never drained did not fail: $(cat "$log")"
  grep -q $'\talerted\t' "$log" || fail "no alert was logged: $(cat "$log")"
  [ "$(wc -l < "$CASE_HOME/notified")" -eq 1 ] || fail "expected exactly one alert, got: $(cat "$CASE_HOME/notified")"
  grep -q 'did not drain' "$CASE_HOME/notified" || fail "the alert did not say what failed: $(cat "$CASE_HOME/notified")"
  kill -0 "$lock_pid" 2>/dev/null && [ "$(head -n 1 "$CASE_STATE/.lock")" = "$lock_pid" ] \
    || fail "the helm process did not stay as the lock holder"

  run_daily daily-no-rekey SEND_NO_REKEY=1
  log="$CASE_STATE/.helm-refresh.log"
  wait_until 40 owner_finished || fail "the owner never finished: $(cat "$log")"
  grep -q $'\tfailed\t.*no new session took the lock within 2s' "$log" || fail "a /clear with no re-key did not fail: $(cat "$log")"
  [ "$(wc -l < "$CASE_HOME/notified")" -eq 1 ] || fail "expected exactly one alert, got: $(cat "$CASE_HOME/notified" 2>/dev/null)"

  # With no notify_command the log says no alert went out.
  DAILY_NO_NOTIFY=1 run_daily daily-no-notify SEND_NO_DRAIN=1
  log="$CASE_STATE/.helm-refresh.log"
  wait_until 40 owner_finished || fail "the owner never finished: $(cat "$log")"
  grep -q $'\talert\t.*no notify_command is configured' "$log" || fail "a missing notify_command was not logged: $(cat "$log")"

  # A send-failed /clear that may still sit in the composer alerts once.
  run_daily daily-send-failed-draft SEND_FAIL_CLEAR=draft
  log="$CASE_STATE/.helm-refresh.log"
  wait_until 40 owner_finished || fail "the owner never finished: $(cat "$log")"
  grep -q $'\tfailed\t.*composer is not proven empty' "$log" || fail "a send-failed draft did not fail: $(cat "$log")"
  [ "$(wc -l < "$CASE_HOME/notified")" -eq 1 ] || fail "expected exactly one alert, got: $(cat "$CASE_HOME/notified" 2>/dev/null)"

  # A signal that stops the owner after /clear alerts once.
  local owner
  run_daily daily-signal SEND_NO_DRAIN=1 FM_HELM_REFRESH_DRAIN_WAIT=60
  log="$CASE_STATE/.helm-refresh.log"
  wait_until 30 grep -q $'\tdoorbell\t' "$log" || fail "the owner never rang the doorbell: $(cat "$log")"
  owner=$(sed -n 's/.* owner=\([0-9]*\).*/\1/p' "$log" | head -n 1)
  [ -n "$owner" ] || fail "the requested line named no owner: $(cat "$log")"
  kill -TERM "$owner"
  wait_until 30 owner_finished || fail "the owner never finished after TERM: $(cat "$log")"
  grep -q $'\tfailed\t.*stopped by a signal after /clear was typed' "$log" || fail "a signal after /clear did not fail: $(cat "$log")"
  [ "$(wc -l < "$CASE_HOME/notified")" -eq 1 ] || fail "expected exactly one alert, got: $(cat "$CASE_HOME/notified" 2>/dev/null)"
  pass "a failure after /clear, including a send-failed draft or a signal, keeps the same helm process holding the lock and sends exactly one alert, or logs that none is configured"
}

test_drain_records_only_inside_the_lock_holder() {
  local rc=0
  prepare_daily_case drain-holder
  run_as_session drain || rc=$?
  [ "$rc" -eq 0 ] || fail "drain inside the lock holder must exit with the wake drain's 0, got $rc: $(cat "$ERR")"
  grep -q $'\t'"$SID"'$' "$CASE_STATE/.helm-refresh-drained" \
    || fail "drain did not record this session: $(cat "$CASE_STATE/.helm-refresh-drained" 2>/dev/null)"

  prepare_daily_case drain-outsider
  # The lock names a live process that is not this test's ancestor.
  sleep 60 &
  printf '%s\n' "$!" > "$CASE_STATE/.lock"
  SESSIONS+=("$!")
  rc=0
  env -u HERDR_ENV -u TMUX FM_HOME="$CASE_HOME" FM_STATE_OVERRIDE="$CASE_STATE" FM_CONFIG_OVERRIDE="$CASE_CONFIG" \
    "$SCRIPT" drain >"$OUT" 2>"$ERR" || rc=$?
  [ ! -e "$CASE_STATE/.helm-refresh-drained" ] || fail "a drain outside the lock holder wrote the record"

  # A drain skipped on a busy queue lock is no proof; one that presented the
  # queue but failed a later section, and exits 1, still is.
  cat > "$FAKEBIN/drain-skipped" <<'EOF'
#!/usr/bin/env bash
echo 'WAKE DRAIN SKIPPED: queue lock remains held by live pid 1 after 5s; retry on the next drain.'
EOF
  cat > "$FAKEBIN/drain-late-error" <<'EOF'
#!/usr/bin/env bash
echo 'WAKE_ACK_REQUIRED: after handling completes run bin/fm-wake-drain.sh --ack-through 0'
exit 1
EOF
  chmod +x "$FAKEBIN/drain-skipped" "$FAKEBIN/drain-late-error"
  prepare_daily_case drain-skipped
  rc=0
  FM_HELM_REFRESH_WAKE_DRAIN="$FAKEBIN/drain-skipped" run_as_session drain || rc=$?
  [ "$rc" -eq 0 ] || fail "a skipped drain must exit with the wake drain's 0, got $rc"
  [ ! -e "$CASE_STATE/.helm-refresh-drained" ] || fail "a skipped drain wrote the record"
  prepare_daily_case drain-late-error
  rc=0
  FM_HELM_REFRESH_WAKE_DRAIN="$FAKEBIN/drain-late-error" run_as_session drain || rc=$?
  [ "$rc" -eq 1 ] || fail "drain must pass the wake drain's exit 1 through, got $rc"
  grep -q $'\t'"$SID"'$' "$CASE_STATE/.helm-refresh-drained" \
    || fail "a drain that presented the queue but exited 1 wrote no record"
  pass "drain records the fresh session only when it runs inside the session that holds the lock and the wake drain was not skipped"
}

test_status_and_usage() {
  local rc=0
  prepare_case status
  FM_HOME="$CASE_HOME" FM_STATE_OVERRIDE="$CASE_STATE" "$SCRIPT" status >"$OUT" 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "status must exit 0, got $rc"
  grep -qx 'pending: none' "$OUT" || fail "status without a request: $(cat "$OUT")"
  rc=0
  "$SCRIPT" bogus >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "an unknown subcommand must exit 2, got $rc"
  "$SCRIPT" --help | grep -q 'fm-helm-refresh.sh request' || fail "--help does not show usage"
  pass "status reports no request, --help prints usage, and an unknown subcommand is a usage error"
}

fm_test_run \
  test_refusals \
  test_granted_request_gives_up_without_typing \
  test_typed_stow_offer_is_accepted \
  test_session_change_stops_the_owner \
  test_fleet_wake_after_proof_retries \
  test_fleet_turn_reply_for_the_captain_keeps_the_session \
  test_captain_prompt_or_draft_gives_up \
  test_daily_refusals \
  test_daily_clears_drains_and_finishes \
  test_daily_waits_for_a_queued_wake \
  test_daily_keeps_a_queued_wakes_reply_for_the_captain \
  test_daily_gives_up_before_clear \
  test_failure_after_clear_keeps_the_session_and_alerts_once \
  test_drain_records_only_inside_the_lock_holder \
  test_status_and_usage

#!/usr/bin/env bash
# Behavior tests for bin/fm-backlog-read-lib.sh, the read seam between this
# home's backlog readers and its tasks-axi backend, on both backends: a
# markdown home reads data/backlog.md exactly as before and writes no
# snapshot; a fleet-tasks home reads a markdown snapshot of the store that
# the markdown grammar parses back to the same rows, with a captain call's
# options_json rebuilt as the reason prefix bin/fm-captain-hold.sh parses and
# the client identity headers sent; an unreachable store removes the stale
# snapshot and fails; the options_json and reason translations round-trip;
# and the wrapper's `due` verb sets the Fleet Tasks due_at column beside its
# body line; and a home that keeps the tracked markdown .tasks.toml but
# names fleet-tasks in its local config/tasks-axi-backend reads and writes the
# store, never data/backlog.md. The fleet-tasks cases run against the Python stub written
# below on an ephemeral loopback port, never a real Fleet Tasks service.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-backlog-read-lib)
# The Fleet Tasks stand-in the store cases serve (its header says what it serves).
STUB="$ROOT/tests/assets/fleet-tasks-stub.py"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found"; exit 0; }

unset FLEET_TASKS_TOKEN TASKS_AXI_FILE TASKS_AXI_BACKEND TASKS_AXI_FLEET_TASKS_URL \
  TASKS_AXI_FLEET_TASKS_TOKEN TASKS_AXI_FLEET_TASKS_ACTOR TASKS_AXI_FLEET_TASKS_SESSION \
  TASKS_AXI_FLEET_TASKS_HARNESS TASKS_AXI_FLEET_TASKS_HOST CLAUDE_CODE_SESSION_ID \
  FM_ROOT_OVERRIDE FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE

# The seam's fleet-tasks path needs a tasks-axi with `list --json`,
# `update --meta`, `answer` and the home scope, since every fleet-tasks call
# refuses a build without it (fm_backlog_fleet_tasks_scoped); an older pinned
# build skips those cases, the claim cases also need `renew`
# (fleet-tasks-v4), and the evidence-close cases `evidence-close`
# (fleet-tasks-v7).
FLEET_CAPABLE=1
tasks-axi update --help 2>&1 | grep -q -- '--meta' || FLEET_CAPABLE=0
tasks-axi answer --help 2>&1 | grep -q -- '--words-file' || FLEET_CAPABLE=0
RENEW_CAPABLE=$FLEET_CAPABLE
tasks-axi renew --help 2>&1 | grep -q -- 'usage: tasks-axi renew' || RENEW_CAPABLE=0
HOME_CAPABLE=$FLEET_CAPABLE
tasks-axi show --help 2>&1 | grep -q -- --any-home || HOME_CAPABLE=0
EVIDENCE_CAPABLE=$FLEET_CAPABLE
tasks-axi --help 2>&1 | grep -q -- 'evidence-close' || EVIDENCE_CAPABLE=0

STUB_PIDS=()
stop_stubs() {
  local pid
  for pid in "${STUB_PIDS[@]:-}"; do
    [ -n "$pid" ] && kill "$pid" 2>/dev/null
  done
  return 0
}
trap 'stop_stubs; fm_test_cleanup' EXIT

# A Fleet Tasks URL is refused in a project .tasks.toml, so a fleet-tasks
# fixture home names only its backend and every call passes the stub's URL.
make_home() {  # <name> <markdown|fleet-tasks>
  local home="$TMP_ROOT/$1" fakebin
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects"
  if [ "$2" = fleet-tasks ]; then
    printf 'backend = "fleet-tasks"\n' > "$home/.tasks.toml"
  else
    fm_test_tasks_toml "$home/.tasks.toml"
  fi
  printf '## In flight\n\n## Queued\n\n- [ ] md-1 - A markdown row (kind: task)\n\n## Done\n' > "$home/data/backlog.md"
  fakebin=$(fm_fakebin "$home")
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  printf '%s\n' "$home"
}

# start_stub <tasks-json>: serves the rows, sets STUB_URL and STUB_DIR.
start_stub() {
  local i=0
  STUB_DIR=$(mktemp -d "$TMP_ROOT/stub.XXXXXX")
  printf '%s\n' "$1" > "$STUB_DIR/tasks.json"
  : > "$STUB_DIR/requests.log"
  python3 -I "$STUB" "$STUB_DIR/tasks.json" "$STUB_DIR/port" "$STUB_DIR/requests.log" &
  STUB_PIDS+=("$!")
  while [ ! -s "$STUB_DIR/port" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$STUB_DIR/port" ] || fail "the Fleet Tasks stub did not start"
  STUB_URL="http://127.0.0.1:$(cat "$STUB_DIR/port")"
}

# read_file <home>: the seam's printed path on stdout, its stderr in
# $home/read.err, its status in READ_STATUS.
read_file() {
  local home=$1
  READ_STATUS=0
  READ_OUT=$(cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FLEET_TASKS_TOKEN=test-operator-token \
    TASKS_AXI_FLEET_TASKS_URL="${STUB_URL:-}" bash -c '
    . "$1/bin/fm-tasks-axi-lib.sh" && . "$1/bin/fm-backlog-transition-lib.sh" \
      && . "$1/bin/fm-backlog-read-lib.sh" \
      && fm_backlog_read_file "$2/data" "$2/state" "$2/data/backlog.md"' _ "$ROOT" "$home" 2>"$home/read.err") \
    || READ_STATUS=$?
}

translate() {  # <function> <args...>
  bash -c '. "$1/bin/fm-hold-reason-lib.sh" && . "$1/bin/fm-backlog-read-lib.sh" && shift && "$@"' _ "$ROOT" "$@"
}

row() {  # <id> <lane> <kind> [extra-json]
  jq -cn --arg id "$1" --arg lane "$2" --arg kind "$3" --argjson extra "${4:-{\}}" \
    '{id: $id, legacy_id: null, title: "Row \($id)", body: "First line.\nSecond line.",
      lane: $lane, kind: $kind, repo: "firstmate", domain: "fleet", priority: "p1", owner: "fleet",
      options_json: null, created_by: "operator", created_at: "2026-12-10T12:00:00.000Z",
      updated_at: "2026-12-10T12:00:00.000Z", wake_at: null, due_at: null, asked_person: null,
      batch_tag: null, claim: null} + $extra'
}

test_markdown_home_reads_its_file() {
  local home
  home=$(make_home md markdown)
  read_file "$home"
  [ "$READ_STATUS" -eq 0 ] || fail "markdown read failed: $(cat "$home/read.err")"
  [ "$READ_OUT" = "$home/data/backlog.md" ] || fail "markdown read printed $READ_OUT, not data/backlog.md"
  [ ! -e "$home/state/backlog.fleet-tasks.md" ] || fail "a markdown home wrote a Fleet Tasks snapshot"
  pass "a markdown home reads data/backlog.md and writes no snapshot"
}

test_markdown_home_missing_file_is_printed_verbatim() {
  local home
  home=$(make_home md-missing markdown)
  rm -f "$home/data/backlog.md"
  read_file "$home"
  [ "$READ_STATUS" -eq 0 ] && [ "$READ_OUT" = "$home/data/backlog.md" ] \
    || fail "an absent markdown backlog did not come back verbatim: $READ_STATUS $READ_OUT"
  pass "a markdown home with no backlog gets its own path back"
}

test_fleet_home_snapshot_parses_to_the_store_rows() {
  local home snap ids_md ids_ft captain options reason headers
  options='{"tier":"reversible","default":"Keep","releases":"2026-12-12T09:00:00Z","options":["Keep","Drop"],"recommended":"Keep","ask":"Keep the row?","note":"From the sweep"}'
  start_stub "{\"tasks\": [$(row ft-0001 running task), $(row ft-0002 ready task '{"priority":"p0"}'),
    $(row ft-0003 needs_you captain "{\"owner\":\"arjun\",\"options_json\":$options}"),
    $(row ft-0004 parked task '{"options_json":{"note":"waiting on a vendor (Nora)","hold_kind":"external"}}'),
    $(row ft-0005 "done" task '{"closed_at":"2026-12-10T13:00:00.000Z"}')]}"
  home=$(make_home ft fleet-tasks)
  read_file "$home"
  [ "$READ_STATUS" -eq 0 ] || fail "fleet-tasks read failed: $(cat "$home/read.err")"
  snap="$home/state/backlog.fleet-tasks.md"
  [ "$READ_OUT" = "$snap" ] && [ -f "$snap" ] || fail "fleet-tasks read printed $READ_OUT, not the snapshot"
  cmp -s "$home/data/backlog.md" <(printf '## In flight\n\n## Queued\n\n- [ ] md-1 - A markdown row (kind: task)\n\n## Done\n') \
    || fail "the fleet-tasks read touched data/backlog.md"

  ids_md=$(cd "$TMP_ROOT" && tasks-axi list --backend markdown --file "$snap" --json | jq -r '.tasks[].id' | sort)
  ids_ft=$(cd "$home" && TASKS_AXI_FLEET_TASKS_URL="$STUB_URL" TASKS_AXI_FLEET_TASKS_TOKEN=x tasks-axi list --json | jq -r '.tasks[].id' | sort)
  [ -n "$ids_ft" ] && [ "$ids_md" = "$ids_ft" ] || fail "snapshot rows ($ids_md) differ from the store's ($ids_ft)"
  grep -q '^## In flight' "$snap" || fail "the snapshot has no In flight section: $(cat "$snap")"
  grep -q '^- \[ \] ft-0001 - Row ft-0001' "$snap" \
    || fail "the active row is not in flight: $(cat "$snap")"
  grep -q '^  First line\.$' "$snap" || fail "the row body is not indented under its row: $(cat "$snap")"
  # A bare list reads the closed lanes too, so a done row reaches ## Done.
  sed -n '/^## Done/,$p' "$snap" | grep -q '^- \[x\] ft-0005 - Row ft-0005' \
    || fail "the done row is not under Done: $(cat "$snap")"

  captain=$(cd "$TMP_ROOT" && tasks-axi show ft-0003 --backend markdown --file "$snap" --json)
  [ "$(printf '%s' "$captain" | jq -r '.task.hold.kind')" = captain ] || fail "the captain row lost its hold kind: $captain"
  reason=$(translate fm_hold_reason_decode "$(printf '%s' "$captain" | jq -r '.task.hold.reason')")
  [ "$reason" = '[reversible; default: Keep; releases 2026-12-12T09:00:00Z; options: Keep|Drop; recommended: Keep; ask: Keep the row?] From the sweep' ] \
    || fail "the captain call's options_json was not rebuilt as its reason: $reason"
  reason=$(cd "$TMP_ROOT" && tasks-axi show ft-0004 --backend markdown --file "$snap" --json | jq -r '.task.hold.reason')
  [ "$(translate fm_hold_reason_decode "$reason")" = 'waiting on a vendor (Nora)' ] \
    || fail "a reason with parentheses did not round-trip: $reason"

  headers=$(jq -s -c 'map(select(.method == "GET"))[0].headers' "$STUB_DIR/requests.log")
  [ "$(printf '%s' "$headers" | jq -r '.authorization')" = 'Bearer test-operator-token' ] \
    || fail "the shared operator token was not sent: $headers"
  [ "$(printf '%s' "$headers" | jq -r '."x-fleet-harness"')" = firstmate ] || fail "harness header: $headers"
  [ "$(printf '%s' "$headers" | jq -r '."x-fleet-actor"')" = ft ] || fail "actor header (the home's name): $headers"
  pass "a fleet-tasks home reads a snapshot that parses back to the store's rows"
}

test_fleet_home_unreachable_fails_the_read() {
  local home
  home=$(make_home ft-down fleet-tasks)
  STUB_URL=http://127.0.0.1:9
  printf '## In flight\n\n## Queued\n\n- [ ] stale-1 - Stale\n\n## Done\n' > "$home/state/backlog.fleet-tasks.md"
  read_file "$home"
  [ "$READ_STATUS" -ne 0 ] || fail "an unreachable store read succeeded"
  [ -z "$READ_OUT" ] || fail "a failed read handed out a path: $READ_OUT"
  [ -s "$home/read.err" ] || fail "a failed read named no reason"
  pass "an unreachable store fails the read and hands out no snapshot"
}

test_translations_round_trip() {
  local reason json back
  reason='[reversible; default: Ship; releases 2026-12-11T09:00:00Z; options: Ship|Wait; recommended: Ship; ask: Ship now?] Built and green'
  json=$(translate fm_ft_options_from_reason "$reason" '{"domain_note":"kept"}') || fail "options_from_reason failed"
  [ "$(printf '%s' "$json" | jq -c '[.tier, .default, .releases, .options, .recommended, .ask, .note, .domain_note]')" \
    = '["reversible","Ship","2026-12-11T09:00:00Z",["Ship","Wait"],"Ship","Ship now?","Built and green","kept"]' ] \
    || fail "the reason did not translate to options_json: $json"
  back=$(translate fm_ft_reason_from_options "$json") || fail "reason_from_options failed"
  [ "$back" = "$reason" ] || fail "the reason did not round-trip: $back"
  json=$(translate fm_ft_options_from_reason 'just a note' '{"options":["A"]}')
  [ "$(printf '%s' "$json" | jq -c .)" = '{"note":"just a note"}' ] || fail "a plain reason kept stale keys: $json"
  # A plain call (no tier, choices or question) reads back as its note.
  back=$(translate fm_ft_reason_from_options '{"note":"Need your call on the vendor"}') \
    || fail "a plain call's options did not translate back"
  [ "$back" = "Need your call on the vendor" ] || fail "a plain call read back as: $back"
  pass "options_json and the reason prefix translate both ways"
}

test_wrapper_due_sets_the_column() {
  local home patch
  start_stub "{\"tasks\": [$(row ft-0010 ready task)]}"
  home=$(make_home ft-due fleet-tasks)
  (cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token \
    TASKS_AXI_FLEET_TASKS_URL="$STUB_URL" \
    "$ROOT/bin/fm-tasks-axi.sh" due ft-0010 2026-12-20 >"$home/due.out" 2>&1) \
    || fail "due on a fleet-tasks row failed: $(cat "$home/due.out")"
  patch=$(jq -s -c 'map(select(.path | endswith("/edit")))[-1].body | fromjson' "$STUB_DIR/requests.log")
  [ "$(printf '%s' "$patch" | jq -r '.due_at')" = 2026-12-20 ] || fail "due_at was not sent: $patch"
  printf '%s' "$patch" | jq -r '.body' | grep -q '^Due: 2026-12-20$' || fail "the Due body line was not kept: $patch"
  pass "the wrapper's due verb sets the Fleet Tasks due_at column"
}

test_captain_hold_writes_structured_options() {
  local home out opts shown
  start_stub "{\"tasks\": [$(row ft-0020 ready task)]}"
  home=$(make_home ft-hold fleet-tasks)
  out=$(cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" FLEET_TASKS_TOKEN=test-operator-token \
    TASKS_AXI_FLEET_TASKS_URL="$STUB_URL" "$ROOT/bin/fm-captain-hold.sh" hold ft-0020 \
    --reason "Pick the build host" --kind arjun-only --options 'Fafnir|Heimdall' --recommend Fafnir --ask 'Which host builds it?' 2>&1) \
    || fail "captain hold on a fleet-tasks row failed: $out"
  opts=$(jq -c '.tasks[0] | [.lane, .owner, .options_json.tier, .options_json.options, .options_json.recommended, .options_json.ask, .options_json.note]' "$STUB_DIR/tasks.json")
  [ "$opts" = '["needs_you","arjun","arjun-only",["Fafnir","Heimdall"],"Fafnir","Which host builds it?","Pick the build host"]' ] \
    || fail "the captain call was not stored as structured options_json: $opts ($out)"
  shown=$(cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token \
    TASKS_AXI_FLEET_TASKS_URL="$STUB_URL" "$ROOT/bin/fm-captain-hold.sh" open ft-0020 2>&1) \
    || fail "the held fleet-tasks row does not read as open: $shown"
  pass "a captain hold on a fleet-tasks home stores its choices as options_json"
}

# hold_run <home> <fm-captain-hold args...>: one fm-captain-hold.sh run in a
# fleet-tasks fixture home against the stub; its output in HOLD_OUT.
hold_run() {
  local home=$1
  shift
  HOLD_OUT=$(cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" FLEET_TASKS_TOKEN=test-operator-token \
    TASKS_AXI_FLEET_TASKS_URL="$STUB_URL" "$ROOT/bin/fm-captain-hold.sh" "$@" 2>&1)
}

stub_row() {  # <id> <jq path>
  jq -c --arg id "$1" ".tasks[] | select(.id == \$id) | $2" "$STUB_DIR/tasks.json"
}

test_captain_answers_relay_his_words() {
  local home
  start_stub "{\"tasks\": [$(row ft-0030 ready task), $(row ft-0031 ready task), $(row ft-0032 ready task)]}"
  home=$(make_home ft-answer fleet-tasks)
  for id in ft-0030 ft-0031 ft-0032; do
    hold_run "$home" hold "$id" --reason "Call $id" --kind arjun-only --ask "Go ahead?" || fail "hold $id failed: $HOLD_OUT"
  done
  printf 'Answer: Yes\nShip it this week.\n' > "$home/close.txt"
  printf 'The fleet can do this one.\n' > "$home/release.txt"
  printf 'Ask me after the holidays.\n' > "$home/defer.txt"

  CLAUDE_CODE_SESSION_ID=claude-sess-1 hold_run "$home" answer ft-0030 --decision-file "$home/close.txt" \
    || fail "answer failed: $HOLD_OUT"
  [ "$(stub_row ft-0030 '[.lane, .proof_json.captain_decision, .proof_json.captain_words]')" \
    = '["done","Yes","Answer: Yes\nShip it this week."]' ] || fail "the close did not relay his words: $(stub_row ft-0030 .)"
  stub_row ft-0030 .body | grep -q 'Resolution mode: answered' || fail "the resolution record was not written: $(stub_row ft-0030 .body)"

  hold_run "$home" answer ft-0031 --decision-file "$home/release.txt" --release || fail "release failed: $HOLD_OUT"
  [ "$(stub_row ft-0031 '[.lane, .owner, .proof_json.captain_words]')" = '["ready","fleet","The fleet can do this one."]' ] \
    || fail "the release did not relay his words: $(stub_row ft-0031 .)"

  hold_run "$home" defer ft-0032 --until 2026-12-28 --decision-file "$home/defer.txt" || fail "defer failed: $HOLD_OUT"
  [ "$(stub_row ft-0032 '[.lane, .owner, .proof_json.captain_words, .options_json.ask]')" \
    = '["scheduled","arjun","Ask me after the holidays.","Go ahead?"]' ] || fail "the defer did not relay his words: $(stub_row ft-0032 .)"
  hold_run "$home" choices ft-0032 --options 'Now|After New Year' --recommend Now || fail "choices on a deferred call failed: $HOLD_OUT"
  [ "$(stub_row ft-0032 '[.lane, .options_json.options]')" = '["scheduled",["Now","After New Year"]]' ] \
    || fail "new choices moved the deferred call: $(stub_row ft-0032 .)"
  # Fleet Tasks grants the operator token superuser rights (these answers) only
  # to a request naming its session, actor and harness, so every call sends all
  # three: the session is the home plus the harness session id, else a pid.
  jq -e -s 'length > 0 and all(.[]; .headers["x-fleet-actor"] == "ft-answer" and .headers["x-fleet-harness"] == "firstmate"
      and (.headers["x-fleet-session"] // "" | test("^ft-answer:(pid-[0-9]+|claude-sess-1)$")))' \
    "$STUB_DIR/requests.log" >/dev/null || fail "a call did not name its session, actor and harness: $(jq -c .headers "$STUB_DIR/requests.log")"
  jq -e -s 'any(.[]; .headers["x-fleet-session"] == "ft-answer:claude-sess-1") and any(.[]; .headers["x-fleet-session"] | test(":pid-"))' \
    "$STUB_DIR/requests.log" >/dev/null || fail "the session did not follow the harness session id: $(jq -c .headers "$STUB_DIR/requests.log")"
  pass "answer, release and defer relay his words to a Fleet Tasks captain call, naming session, actor and harness"
}

# posts_since <line> <path suffix>: each logged POST body to a path ending in
# that suffix ('' for every POST) after request-log line <line>, one per line.
posts_since() {
  tail -n +"$(($1 + 1))" "$STUB_DIR/requests.log" \
    | jq -c --arg suffix "$2" 'select(.method == "POST" and (.path | endswith($suffix))) | .body'
}

# forge_record <home> <task-id> <url> <merged|closed>: the forge record
# settle-pr reads, observing the PR in that state.
forge_record() {
  mkdir -p "$1/data/$2"
  jq -n --arg task "$2" --arg url "$3" --arg state "$4" '{schema: "fm-contributions.v1", task: $task,
    records: [{url: $url, kind: "pr", pending: [], seen: [], error: null, retired: null,
      checked_at: "2026-12-12T10:00:00Z",
      observation: {state: $state, checks: [], reviews: [], events: [],
        head: "0123456789abcdef0123456789abcdef01234567", draft: false, mergeable: "unknown",
        can_merge: false, review_decision: ""}}]}' > "$1/data/$2/contributions.json"
}

test_captain_call_closes_on_recorded_evidence() {
  local home before pair id pr=https://github.com/o/r/pull/8
  start_stub "{\"tasks\": [$(row ft-0040 ready task), $(row ft-0041 ready task), $(row ft-0042 ready task),
    $(row ft-0043 ready task), $(row ft-0044 ready task)]}"
  home=$(make_home ft-evidence fleet-tasks)
  printf 'Secondmate call: five-mate captain-hold-ft-0041-1\n\nOwner: fleet\n' > "$home/mate-body.txt"
  printf 'Secondmate call: five-mate captain-hold-ft-0042-1\nHanded off to: five-mate\n\nOwner: fleet\n' > "$home/mirror-body.txt"
  for pair in ft-0041:mate-body ft-0042:mirror-body; do
    (cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token \
      TASKS_AXI_FLEET_TASKS_URL="$STUB_URL" "$ROOT/bin/fm-tasks-axi.sh" update "${pair%%:*}" --body-file "$home/${pair#*:}.txt" >/dev/null) \
      || fail "could not write the ${pair#*:} of ${pair%%:*}"
  done
  for id in ft-0040 ft-0041 ft-0042 ft-0043 ft-0044; do
    hold_run "$home" hold "$id" --reason "Call $id" --kind arjun-only --ask "Go?" || fail "hold $id failed: $HOLD_OUT"
  done

  # reconcile close: his recorded answer was `reconcile`, and the evidence made the call moot.
  hold_run "$home" bind board-1 || fail "the board source was not bound: $HOLD_OUT"
  printf 'ft-0040\nft-0041\n' | hold_run "$home" reconcile-requests --source-id board-1 --source test-board \
    || fail "the reconcile requests were not filed: $HOLD_OUT"
  printf 'The PR merged, so the call is moot.\nSee its checks.\n' > "$home/evidence.txt"
  before=$(wc -l < "$STUB_DIR/requests.log")
  hold_run "$home" reconcile close ft-0040 --evidence-file "$home/evidence.txt" || fail "the reconcile close failed: $HOLD_OUT"
  [ "$HOLD_OUT" = "reconciled: ft-0040" ] || fail "the reconcile close printed: $HOLD_OUT"
  [ "$(stub_row ft-0040 '[.lane, .proof_json.evidence.kind, .proof_json.captain_words]')" = '["done","recorded-answer",null]' ] \
    || fail "the reconcile close did not close on recorded-answer evidence: $(stub_row ft-0040 .)"
  stub_row ft-0040 .proof_json.evidence.source | grep -q '^"reconcile request (test-board, [0-9T:Z-]*): The PR merged, so the call is moot."$' \
    || fail "the reconcile evidence source is not the request and the evidence's first line: $(stub_row ft-0040 .proof_json.evidence.source)"
  stub_row ft-0040 .body | grep -q 'Resolution mode: reconciled' || fail "the reconciled record was not written: $(stub_row ft-0040 .body)"
  ! posts_since "$before" '' | grep -q captain_words || fail "the evidence was sent as his words: $(posts_since "$before" '')"
  [ -z "$(posts_since "$before" /answer)" ] || fail "the reconcile close used the answer route: $(posts_since "$before" /answer)"

  # mate-resolved: a secondmate settled the call this row mirrors.
  printf 'Secondmate five-mate settled it: ship.\n' > "$home/mate-evidence.txt"
  hold_run "$home" mate-resolved ft-0041 --secondmate five-mate --key captain-hold-ft-0041-1 --evidence-file "$home/mate-evidence.txt" \
    || fail "mate-resolved failed: $HOLD_OUT"
  [ "$HOLD_OUT" = "retired: ft-0041" ] || fail "mate-resolved printed: $HOLD_OUT"
  [ "$(stub_row ft-0041 '[.lane, .proof_json.evidence.kind, .proof_json.evidence.source]')" \
    = '["done","mate-answer","secondmate five-mate call captain-hold-ft-0041-1"]' ] \
    || fail "mate-resolved did not close on mate-answer evidence: $(stub_row ft-0041 .)"
  # The settled call leaves no board reconcile request behind on its mirror.
  hold_run "$home" reconcile list || fail "reconcile list failed: $HOLD_OUT"
  ! printf '%s\n' "$HOLD_OUT" | grep -q ft-0041 || fail "mate-resolved left the reconcile request: $HOLD_OUT"

  # A handoff's forwarding mirror must go back on its handoff hold, which a close cannot do.
  before=$(wc -l < "$STUB_DIR/requests.log")
  hold_run "$home" mate-resolved ft-0042 --secondmate five-mate --key captain-hold-ft-0042-1 --evidence-file "$home/mate-evidence.txt" \
    && fail "evidence closed a handed-off call: $HOLD_OUT"
  printf '%s\n' "$HOLD_OUT" | grep -q 'evidence cannot put it back on its handoff hold' || fail "the mirror refusal said: $HOLD_OUT"
  [ "$(stub_row ft-0042 .lane)" = '"needs_you"' ] && [ -z "$(posts_since "$before" '')" ] \
    || fail "the refused mirror close wrote to the store: $(posts_since "$before" '') $(stub_row ft-0042 .)"

  # A forge policy closes on a merged PR; a PR closed unmerged is not evidence.
  touch "$home/config/hold-pr-settle"
  for id in ft-0043 ft-0044; do
    hold_run "$home" pr-policy "$id" "$pr" terminal close || fail "pr-policy $id failed: $HOLD_OUT"
  done
  forge_record "$home" ft-0043 "$pr" merged
  cp "$home/data/ft-0043/hold-pr-policy.json" "$home/policy-0043.json"
  hold_run "$home" settle-pr ft-0043 "$pr" || fail "the merged settlement failed: $HOLD_OUT"
  [ "$HOLD_OUT" = "pr-settled: ft-0043 $pr merged close" ] || fail "the merged settlement printed: $HOLD_OUT"
  [ "$(stub_row ft-0043 '[.lane, .proof_json.evidence.kind, .proof_json.evidence.source]')" = "[\"done\",\"pr-merged\",\"$pr\"]" ] \
    || fail "the merged settlement did not close on pr-merged evidence: $(stub_row ft-0043 .)"
  # Cut short after the store closed it, before the policy went: the next poll finishes, writing nothing new.
  cp "$home/policy-0043.json" "$home/data/ft-0043/hold-pr-policy.json"
  before=$(wc -l < "$STUB_DIR/requests.log")
  hold_run "$home" settle-pr ft-0043 "$pr" || fail "the resumed settlement failed: $HOLD_OUT"
  [ "$HOLD_OUT" = "pr-settled: ft-0043 $pr merged close" ] && [ ! -e "$home/data/ft-0043/hold-pr-policy.json" ] \
    || fail "the resumed settlement did not finish: $HOLD_OUT"
  [ -z "$(posts_since "$before" /evidence-close)" ] || fail "the resumed settlement closed the row again: $(posts_since "$before" /evidence-close)"
  forge_record "$home" ft-0044 "$pr" closed
  before=$(wc -l < "$STUB_DIR/requests.log")
  hold_run "$home" settle-pr ft-0044 "$pr" && fail "an unmerged PR closed a captain call: $HOLD_OUT"
  printf '%s\n' "$HOLD_OUT" | grep -q 'only his own words or recorded evidence resolve it' || fail "the unmerged refusal said: $HOLD_OUT"
  [ "$(stub_row ft-0044 .lane)" = '"needs_you"' ] && [ -z "$(posts_since "$before" '')" ] \
    || fail "the refused unmerged close wrote to the store: $(posts_since "$before" '') $(stub_row ft-0044 .)"
  pass "a Fleet Tasks captain call closes on recorded evidence (reconcile, a settled secondmate call, a merged PR) and on nothing less"
}

# old_build <home> <real tasks-axi>: the same tasks-axi with evidence-close
# left off its help, as a fleet-tasks-v6 build lists it.
old_build() {
  cat > "$1/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\$#" -eq 1 ] && [ "\$1" = --help ]; then
  "$2" --help | sed 's/, evidence-close//'
  exit 0
fi
exec "$2" "\$@"
SH
  chmod +x "$1/fakebin/tasks-axi"
}

test_evidence_close_needs_the_verb() {
  local home real before id
  real=$(command -v tasks-axi)
  start_stub "{\"tasks\": [$(row ft-0045 ready task), $(row ft-0046 ready idea), $(row ft-0047 ready task)]}"
  home=$(make_home ft-noverb fleet-tasks)
  for id in ft-0045 ft-0046 ft-0047; do
    hold_run "$home" hold "$id" --reason "Call $id" --kind arjun-only --ask "Go?" || fail "hold $id failed: $HOLD_OUT"
  done
  hold_run "$home" bind board-1 || fail "the board source was not bound: $HOLD_OUT"
  printf 'ft-0045\nft-0046\nft-0047\n' | hold_run "$home" reconcile-requests --source-id board-1 --source test-board \
    || fail "the reconcile requests were not filed: $HOLD_OUT"
  printf 'Moot.\n' > "$home/evidence.txt"
  printf ' \n' > "$home/blank.txt"
  before=$(wc -l < "$STUB_DIR/requests.log")
  # An idea stays his build or skip, and blank evidence is no evidence.
  hold_run "$home" reconcile close ft-0046 --evidence-file "$home/evidence.txt" && fail "evidence closed an idea: $HOLD_OUT"
  printf '%s\n' "$HOLD_OUT" | grep -q 'it is an idea' || fail "the idea refusal said: $HOLD_OUT"
  hold_run "$home" reconcile close ft-0047 --evidence-file "$home/blank.txt" && fail "blank evidence closed a call: $HOLD_OUT"
  printf '%s\n' "$HOLD_OUT" | grep -q 'its evidence is blank' || fail "the blank-evidence refusal said: $HOLD_OUT"
  [ -z "$(posts_since "$before" '')" ] || fail "a refused evidence close wrote to the store: $(posts_since "$before" '')"
  old_build "$home" "$real"
  hold_run "$home" reconcile close ft-0045 --evidence-file "$home/evidence.txt" && fail "a build without evidence-close closed the call: $HOLD_OUT"
  printf '%s\n' "$HOLD_OUT" | grep -q 'cannot close one on evidence' || fail "the old-build refusal said: $HOLD_OUT"
  [ "$(stub_row ft-0045 .lane)" = '"needs_you"' ] && [ -z "$(posts_since "$before" '')" ] \
    || fail "the old-build refusal wrote to the store: $(posts_since "$before" '')"

  # A close cut short after its record was written: the same evidence finishes it.
  cat > "$home/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = evidence-close ] && [ ! -e "$home/cut-once" ]; then
  : > "$home/cut-once"
  echo "error: connection reset" >&2
  exit 1
fi
exec "$real" "\$@"
SH
  hold_run "$home" reconcile close ft-0045 --evidence-file "$home/evidence.txt" && fail "a cut-short close reported success: $HOLD_OUT"
  [ "$(stub_row ft-0045 .lane)" = '"needs_you"' ] || fail "the cut-short close moved the call: $(stub_row ft-0045 .)"
  stub_row ft-0045 .body | grep -q 'Resolution mode: reconciled' || fail "the cut-short close left no record: $(stub_row ft-0045 .body)"
  # A retry that reuses the record on an older build refuses before it changes the row.
  old_build "$home" "$real"
  before=$(wc -l < "$STUB_DIR/requests.log")
  hold_run "$home" reconcile close ft-0045 --evidence-file "$home/evidence.txt" && fail "an older build finished the close: $HOLD_OUT"
  printf '%s\n' "$HOLD_OUT" | grep -q 'cannot close one on evidence' || fail "the old-build retry refusal said: $HOLD_OUT"
  [ -z "$(posts_since "$before" '')" ] || fail "the old-build retry wrote to the store: $(posts_since "$before" '')"
  rm -f "$home/fakebin/tasks-axi"
  hold_run "$home" reconcile close ft-0045 --evidence-file "$home/evidence.txt" || fail "the retry did not finish the close: $HOLD_OUT"
  [ "$HOLD_OUT" = "reconciled: ft-0045" ] && [ "$(stub_row ft-0045 '[.lane, .proof_json.evidence.kind]')" = '["done","recorded-answer"]' ] \
    || fail "the retry did not close on the evidence: $HOLD_OUT $(stub_row ft-0045 .)"
  [ "$(stub_row ft-0045 .body | grep -o 'Resolution mode: reconciled' | wc -l)" -eq 1 ] \
    || fail "the retry wrote a second record: $(stub_row ft-0045 .body)"
  pass "an evidence close refuses an idea, blank evidence and a tasks-axi without evidence-close before any write, and a cut-short one finishes on retry"
}

test_evidence_close_retry_matches_the_asked_question() {
  local home real before id
  real=$(command -v tasks-axi)
  start_stub "{\"tasks\": [$(row ft-0048 ready task), $(row ft-0049 ready task), $(row ft-0050 ready task)]}"
  home=$(make_home ft-retry-question fleet-tasks)
  for id in ft-0048 ft-0049 ft-0050; do
    hold_run "$home" hold "$id" --reason "Call $id" --kind arjun-only --ask "Go?" || fail "hold $id failed: $HOLD_OUT"
  done
  hold_run "$home" bind board-1 || fail "the board source was not bound: $HOLD_OUT"
  printf 'ft-0048\nft-0049\nft-0050\n' | hold_run "$home" reconcile-requests --source-id board-1 --source test-board \
    || fail "the reconcile requests were not filed: $HOLD_OUT"
  printf 'Moot.\n' > "$home/evidence.txt"
  printf 'Moot, re-checked.\n' > "$home/refreshed.txt"
  # The first close of ft-0048 also loses its first JSON read, which leaves the
  # shown reason without its options_json; its question must still read the same.
  cat > "$home/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = evidence-close ] && [ ! -e "$home/cut-\$2" ]; then
  : > "$home/cut-\$2"
  echo "error: connection reset" >&2
  exit 1
fi
if [ "\${1:-}" = show ] && [ "\${2:-}" = ft-0048 ] && [[ " \$* " == *" --json "* ]] && [ ! -e "$home/json-cut" ]; then
  : > "$home/json-cut"
  echo "error: read timed out" >&2
  exit 1
fi
exec "$real" "\$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  for id in ft-0048 ft-0049 ft-0050; do
    hold_run "$home" reconcile close "$id" --evidence-file "$home/evidence.txt" && fail "the cut-short close of $id reported success: $HOLD_OUT"
    stub_row "$id" .body | grep -q 'Resolution mode: reconciled' || fail "the cut-short close of $id left no record: $(stub_row "$id" .body)"
  done

  # The question changed after the record: the old evidence must not close the new question.
  hold_run "$home" hold ft-0049 --reason "Call ft-0049, now about the hotfix" --kind arjun-only --ask "Go?" \
    || fail "could not change the held question: $HOLD_OUT"
  before=$(wc -l < "$STUB_DIR/requests.log")
  hold_run "$home" reconcile close ft-0049 --evidence-file "$home/evidence.txt" && fail "a retry closed the changed question: $HOLD_OUT"
  printf '%s\n' "$HOLD_OUT" | grep -q 'question changed' || fail "the changed-question refusal said: $HOLD_OUT"
  [ "$(stub_row ft-0049 .lane)" = '"needs_you"' ] && [ -z "$(posts_since "$before" '')" ] \
    || fail "the changed-question retry wrote to the store: $(posts_since "$before" '') $(stub_row ft-0049 .)"

  # Refreshed evidence for the same question is a second answer to it, not a retry.
  before=$(wc -l < "$STUB_DIR/requests.log")
  hold_run "$home" reconcile close ft-0050 --evidence-file "$home/refreshed.txt" && fail "refreshed evidence closed the call: $HOLD_OUT"
  printf '%s\n' "$HOLD_OUT" | grep -q 'original evidence' || fail "the refreshed-evidence refusal said: $HOLD_OUT"
  [ "$(stub_row ft-0050 .lane)" = '"needs_you"' ] && [ -z "$(posts_since "$before" '')" ] \
    || fail "the refreshed-evidence retry wrote to the store: $(posts_since "$before" '') $(stub_row ft-0050 .)"

  # The same question and evidence finish the close, once.
  hold_run "$home" reconcile close ft-0048 --evidence-file "$home/evidence.txt" || fail "the plain retry failed: $HOLD_OUT"
  [ "$HOLD_OUT" = "reconciled: ft-0048" ] && [ "$(stub_row ft-0048 '[.lane, .proof_json.evidence.kind]')" = '["done","recorded-answer"]' ] \
    || fail "the plain retry did not close on the evidence: $HOLD_OUT $(stub_row ft-0048 .)"
  [ "$(stub_row ft-0048 .body | grep -o 'Resolution recorded by fm-captain-hold' | wc -l)" -eq 1 ] \
    || fail "the plain retry wrote a second record: $(stub_row ft-0048 .body)"
  pass "a reconcile close retry on a Fleet Tasks call reuses its record only for the same question and evidence"
}

test_pr_settlement_retry_matches_the_asked_question() {
  local home real before id pr=https://github.com/o/r/pull/8
  real=$(command -v tasks-axi)
  start_stub "{\"tasks\": [$(row ft-0060 ready task), $(row ft-0061 ready task)]}"
  home=$(make_home ft-pr-retry-question fleet-tasks)
  touch "$home/config/hold-pr-settle"
  for id in ft-0060 ft-0061; do
    hold_run "$home" hold "$id" --reason "Call $id" --kind arjun-only --ask "Go?" || fail "hold $id failed: $HOLD_OUT"
    hold_run "$home" pr-policy "$id" "$pr" merged close || fail "pr-policy $id failed: $HOLD_OUT"
    forge_record "$home" "$id" "$pr" merged
  done
  cat > "$home/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = evidence-close ] && [ ! -e "$home/cut-\$2" ]; then
  : > "$home/cut-\$2"
  echo "error: connection reset" >&2
  exit 1
fi
exec "$real" "\$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  for id in ft-0060 ft-0061; do
    hold_run "$home" settle-pr "$id" "$pr" && fail "the cut-short settlement of $id reported success: $HOLD_OUT"
    stub_row "$id" .body | grep -q 'Resolution mode: forge-closed' || fail "the cut-short settlement of $id left no record: $(stub_row "$id" .body)"
  done

  # The question changed after the record: the merged PR must not close the new question.
  (cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token \
    TASKS_AXI_FLEET_TASKS_URL="$STUB_URL" "$ROOT/bin/fm-tasks-axi.sh" update ft-0060 --title 'A different question' >/dev/null) \
    || fail "could not change the held question"
  before=$(wc -l < "$STUB_DIR/requests.log")
  hold_run "$home" settle-pr ft-0060 "$pr" && fail "a retry settled the changed question: $HOLD_OUT"
  printf '%s\n' "$HOLD_OUT" | grep -q 'question changed' || fail "the changed-question refusal said: $HOLD_OUT"
  [ "$(stub_row ft-0060 .lane)" = '"needs_you"' ] && [ -z "$(posts_since "$before" '')" ] \
    || fail "the changed-question retry wrote to the store: $(posts_since "$before" '') $(stub_row ft-0060 .)"

  # The same question finishes the settlement, once.
  hold_run "$home" settle-pr ft-0061 "$pr" || fail "the plain retry failed: $HOLD_OUT"
  [ "$HOLD_OUT" = "pr-settled: ft-0061 $pr merged close" ] && [ "$(stub_row ft-0061 '[.lane, .proof_json.evidence.kind]')" = '["done","pr-merged"]' ] \
    || fail "the plain retry did not close on the merged PR: $HOLD_OUT $(stub_row ft-0061 .)"
  [ "$(stub_row ft-0061 .body | grep -o 'Resolution recorded by fm-captain-hold' | wc -l)" -eq 1 ] \
    || fail "the plain retry wrote a second record: $(stub_row ft-0061 .body)"
  pass "a PR settlement retry on a Fleet Tasks call reuses its record only for the question its policy was declared against"
}

test_mirror_handoff_answer_relays_his_words_and_reparks() {
  local home out
  start_stub "{\"tasks\": [$(row ft-0050 ready task)]}"
  home=$(make_home ft-mirror fleet-tasks)
  printf 'Secondmate call: five-mate captain-hold-ft-0050-1\nHanded off to: five-mate\n\nOwner: fleet\n' > "$home/mirror-body.txt"
  (cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token \
    TASKS_AXI_FLEET_TASKS_URL="$STUB_URL" "$ROOT/bin/fm-tasks-axi.sh" update ft-0050 --body-file "$home/mirror-body.txt" >/dev/null) \
    || fail "could not write the mirror body"
  hold_run "$home" hold ft-0050 --reason "Mirror call" --kind arjun-only --ask "Go?" || fail "hold failed: $HOLD_OUT"
  printf 'Answer: Go\nHand it to five-mate.\n' > "$home/mirror.txt"
  hold_run "$home" answer ft-0050 --decision-file "$home/mirror.txt" || fail "the hand-off answer failed: $HOLD_OUT"
  [ "$HOLD_OUT" = "answered: ft-0050" ] || fail "the hand-off answer printed: $HOLD_OUT"
  [ "$(stub_row ft-0050 '[.lane, .owner, .options_json.hold_kind, .proof_json.captain_words]')" \
    = '["parked","fleet","external","Answer: Go\nHand it to five-mate."]' ] \
    || fail "the answered mirror is not back on its handoff hold with his words: $(stub_row ft-0050 .)"
  stub_row ft-0050 .body | grep -q 'Resolution mode: answered' || fail "the resolution record was not written: $(stub_row ft-0050 .body)"
  hold_run "$home" mate-answer ft-0050 || fail "mate-answer found nothing to deliver: $HOLD_OUT"
  [ "$(printf '%s\n' "$HOLD_OUT" | head -1)" = "answered five-mate captain-hold-ft-0050-1" ] \
    || fail "mate-answer did not hand on his answer: $HOLD_OUT"

  # The answer landed but the re-park was cut short, before the lane move
  # (ready) or after it but before the external kind (parked): the same words
  # finish it, and mate-answer waits until they have.
  # Back on the external hold, but the owner line not yet back to fleet:
  # mate-answer still waits.
  out=$(jq '(.tasks[] | select(.id == "ft-0050")) |= (.body |= sub("Owner: fleet"; "Owner: arjun"))' \
    "$STUB_DIR/tasks.json") && printf '%s\n' "$out" > "$STUB_DIR/tasks.json"
  hold_run "$home" mate-answer ft-0050 && fail "mate-answer delivered before the owner line went back to fleet: $HOLD_OUT"
  hold_run "$home" answer ft-0050 --decision-file "$home/mirror.txt" || fail "the answer cut before its owner line did not finish: $HOLD_OUT"
  hold_run "$home" mate-answer ft-0050 || fail "mate-answer did not deliver after the finished re-park: $HOLD_OUT"
  for lane in ready parked; do
    out=$(jq --arg lane "$lane" '(.tasks[] | select(.id == "ft-0050")) |= (.lane = $lane | .options_json = (.options_json | del(.hold_kind, .note)))' \
      "$STUB_DIR/tasks.json") && printf '%s\n' "$out" > "$STUB_DIR/tasks.json"
    hold_run "$home" mate-answer ft-0050 && fail "mate-answer delivered from $lane before the handoff hold: $HOLD_OUT"
    case "$HOLD_OUT" in *"not back on its handoff hold"*) ;; *) fail "mate-answer did not say why it waits in $lane: $HOLD_OUT" ;; esac
    hold_run "$home" answer ft-0050 --decision-file "$home/mirror.txt" || fail "the hand-off answer cut short in $lane did not finish: $HOLD_OUT"
    [ "$HOLD_OUT" = "answered: ft-0050" ] && [ "$(stub_row ft-0050 '[.lane, .options_json.hold_kind]')" = '["parked","external"]' ] \
      || fail "the hand-off answer cut short in $lane did not re-park the row: $HOLD_OUT $(stub_row ft-0050 .)"
  done
  printf 'Answer: Stop\nSomething else.\n' > "$home/other.txt"
  hold_run "$home" answer ft-0050 --decision-file "$home/other.txt" && fail "other words landed on an answered mirror: $HOLD_OUT"

  # A keyed answer (Launchpad's route for a mirrored call) cut short the same
  # way is finished by its replay.
  out=$(jq '.tasks += [.tasks[] | select(.id == "ft-0050") | .id = "ft-0051" | .lane = "ready" | .options_json = null | .proof_json = null
    | .body = "Secondmate call: five-mate captain-hold-ft-0051-1\nHanded off to: five-mate\n\nOwner: fleet\n"]' \
    "$STUB_DIR/tasks.json") && printf '%s\n' "$out" > "$STUB_DIR/tasks.json"
  hold_run "$home" hold ft-0051 --reason "Mirror call" --kind arjun-only --ask "Go?" || fail "hold ft-0051 failed: $HOLD_OUT"
  printf 'ft-0051\tGo\tGo\tcall=captain-hold-ft-0051-1\n' > "$home/keyed.txt"
  hold_run "$home" answers --source test-board < "$home/keyed.txt" || fail "the keyed hand-off answer failed: $HOLD_OUT"
  out=$(jq '(.tasks[] | select(.id == "ft-0051")) |= (.lane = "ready" | .options_json = (.options_json | del(.hold_kind, .note)))' \
    "$STUB_DIR/tasks.json") && printf '%s\n' "$out" > "$STUB_DIR/tasks.json"
  hold_run "$home" answers --source test-board < "$home/keyed.txt" || fail "the keyed replay did not finish the re-park: $HOLD_OUT"
  [ "$(stub_row ft-0051 '[.lane, .options_json.hold_kind]')" = '["parked","external"]' ] \
    || fail "the keyed replay did not re-park the row: $HOLD_OUT $(stub_row ft-0051 .)"
  # A finished re-park is not held again by a later replay.
  before=$(stub_row ft-0051 .)
  hold_run "$home" answers --source test-board < "$home/keyed.txt"
  case "$HOLD_OUT" in *"skipped: ft-0051 (not held for the captain)"*) ;; *) fail "a replay re-held a finished re-park: $HOLD_OUT" ;; esac
  [ "$(stub_row ft-0051 .)" = "$before" ] || fail "a replay changed a finished re-park: $(stub_row ft-0051 .)"
  pass "a Fleet Tasks home relays his answer to a handed-off call and puts it back on its handoff hold"
}

test_carried_closes_a_released_store_call() {
  local home
  start_stub "{\"tasks\": [$(row ft-0060 ready task), $(row ft-0061 ready task)]}"
  home=$(make_home ft-carried fleet-tasks)
  hold_run "$home" hold ft-0060 --reason "Call ft-0060" --kind arjun-only --ask "Go?" || fail "hold failed: $HOLD_OUT"
  printf 'The fleet can do this one.\n' > "$home/release.txt"
  hold_run "$home" answer ft-0060 --decision-file "$home/release.txt" --release || fail "the release failed: $HOLD_OUT"
  hold_run "$home" carried ft-0061 --by ft-0099
  [ "$HOLD_OUT" = "left: ft-0061 (its newest resolution is not a release)" ] || fail "an unanswered row was carried: $HOLD_OUT"
  hold_run "$home" carried ft-0060 --by ft-0060
  [ "$HOLD_OUT" = "left: ft-0060 (it is the follow-up's own row)" ] || fail "the follow-up's own row was carried: $HOLD_OUT"
  hold_run "$home" carried ft-0060 --by ft-0099 || fail "the released call was not carried: $HOLD_OUT"
  [ "$HOLD_OUT" = "closed: ft-0060" ] || fail "carried printed: $HOLD_OUT"
  [ "$(stub_row ft-0060 .lane)" = '"done"' ] || fail "the carried call is still open: $(stub_row ft-0060 .)"
  stub_row ft-0060 .body | grep -q 'Carried out by ft-0099 on ' || fail "the carried line is missing: $(stub_row ft-0060 .body)"
  pass "carried closes a released Fleet Tasks call by the store's answer record, and leaves a row never answered"
}

# early_capable: whether the installed tasks-axi brings a deferred captain call
# back before its date (fleet-tasks-v5), probed on a throwaway stub row since
# no help text names it.
early_capable() {
  local probe
  start_stub "{\"tasks\": [$(row ft-probe scheduled captain '{"owner": "arjun", "wake_at": "2099-01-01T12:00:00.000Z"}')]}"
  probe=$(make_home ft-early-probe fleet-tasks)
  (cd "$probe" && TASKS_AXI_BACKEND=fleet-tasks FLEET_TASKS_TOKEN=test-operator-token \
    TASKS_AXI_FLEET_TASKS_URL="$STUB_URL" tasks-axi hold ft-probe --reason probe --kind captain >/dev/null 2>&1) \
    && [ "$(stub_row ft-probe .lane)" = '"needs_you"' ]
}

test_deferred_call_comes_back_early() {
  local home before lanes
  start_stub "{\"tasks\": [$(row ft-0070 ready task)]}"
  home=$(make_home ft-early fleet-tasks)
  FM_CAPTAIN_HOLD_NOW=2026-11-01T12:00:00Z hold_run "$home" hold ft-0070 --reason "Call ft-0070" --kind arjun-only \
    --ask "Go ahead?" || fail "hold failed: $HOLD_OUT"
  printf 'Ask me after the holidays.\n' > "$home/defer.txt"
  hold_run "$home" defer ft-0070 --until 2026-12-28 --decision-file "$home/defer.txt" || fail "defer failed: $HOLD_OUT"
  [ "$(stub_row ft-0070 '[.lane, .owner]')" = '["scheduled","arjun"]' ] || fail "the defer did not schedule the call: $(stub_row ft-0070 .)"
  before=$(wc -l < "$STUB_DIR/requests.log")
  hold_run "$home" hold ft-0070 --reason "Call ft-0070" --kind arjun-only --ask "Go ahead?" \
    || fail "an undated hold did not bring the deferred call back: $HOLD_OUT"
  [ "$(stub_row ft-0070 '[.lane, .owner, .options_json.ask]')" = '["needs_you","arjun","Go ahead?"]' ] \
    || fail "the deferred call is not live again: $(stub_row ft-0070 .)"
  # One wordless move from scheduled into captain, and no answer in his name.
  lanes=$(tail -n +"$((before + 1))" "$STUB_DIR/requests.log" \
    | jq -c -s 'map(select(.method == "POST" and (.path | test("/(lane|answer)$"))) | [.path, (.body | fromjson | [.lane, .expected_lane, has("captain_words")])])')
  [ "$lanes" = '[["/api/tasks/ft-0070/lane",["needs_you","scheduled",false]]]' ] \
    || fail "the bring-back was not one wordless lane move: $lanes"
  # The bring-back retires the deferral it undid, so a late replay of it does
  # not defer the call again.
  stub_row ft-0070 .body | grep -q 'Captain deferrals replaced: until 2026-12-28 #' \
    || fail "the bring-back did not retire its deferral: $(stub_row ft-0070 .body)"
  ! stub_row ft-0070 .body | grep -q 'Captain deferred:' || fail "the undone deferral is still current: $(stub_row ft-0070 .body)"
  # It is held afresh, so Bearings does not age it out by its first hold.
  ! stub_row ft-0070 .body | grep -q 'Captain hold set: 2026-11-01T12:00:00Z' \
    || fail "the bring-back kept the first hold-set stamp: $(stub_row ft-0070 .body)"
  hold_run "$home" defer ft-0070 --until 2026-12-28 --decision-file "$home/defer.txt" || fail "the defer replay failed: $HOLD_OUT"
  [ "$(stub_row ft-0070 .lane)" = '"needs_you"' ] || fail "a defer replay deferred the call again: $(stub_row ft-0070 .)"
  # A `choices` edit read before a deferral never brings the call back early.
  hold_run "$home" defer ft-0070 --until 2026-12-30 --decision-file "$home/defer.txt" || fail "the second defer failed: $HOLD_OUT"
  FM_CAPTAIN_HOLD_EXPECT_REASON="[arjun-only; ask: Go ahead?] Call ft-0070" FM_CAPTAIN_HOLD_EXPECT_UNTIL='' \
    hold_run "$home" hold ft-0070 --reason "Call ft-0070" --kind arjun-only --ask "Go now?" \
    && fail "a choices re-hold read before the deferral was not refused: $HOLD_OUT"
  case "$HOLD_OUT" in *"re-held since it was read"*) ;; *) fail "the stale choices re-hold failed for another reason: $HOLD_OUT" ;; esac
  [ "$(stub_row ft-0070 .lane)" = '"scheduled"' ] || fail "a stale choices re-hold moved the deferred call: $(stub_row ft-0070 .)"
  # The same read naming the date it saw goes through, so the refusal above was the date's.
  FM_CAPTAIN_HOLD_EXPECT_REASON="[arjun-only; ask: Go ahead?] Call ft-0070" FM_CAPTAIN_HOLD_EXPECT_UNTIL=2026-12-30 \
    hold_run "$home" hold ft-0070 --reason "Call ft-0070" --kind arjun-only --ask "Go now?" --until 2026-12-30 \
    || fail "a current choices re-hold was refused: $HOLD_OUT"
  [ "$(stub_row ft-0070 '[.lane, .options_json.ask]')" = '["scheduled","Go now?"]' ] \
    || fail "a current choices re-hold did not keep the deferral: $(stub_row ft-0070 .)"
  pass "an undated hold brings a deferred Fleet Tasks captain call back before its date without his words, and neither a defer replay nor a stale choices edit undoes either"
}

resolve_backend() {  # <home> -> the resolved backend, or its diagnostic
  bash -c '. "$1/bin/fm-tasks-axi-lib.sh" && fm_tasks_axi_backend_resolve "$2"' _ "$ROOT" "$1" 2>&1
}

test_home_local_backend_precedence() {
  local home out status
  home=$(make_home local-precedence markdown)
  [ "$(resolve_backend "$home")" = markdown ] || fail "the tracked default did not resolve markdown"
  printf '# this home only\n\nfleet-tasks\n' > "$home/config/tasks-axi-backend"
  [ "$(resolve_backend "$home")" = fleet-tasks ] \
    || fail "config/tasks-axi-backend did not outrank the tracked .tasks.toml: $(resolve_backend "$home")"
  [ "$(TASKS_AXI_BACKEND=markdown resolve_backend "$home")" = markdown ] \
    || fail "TASKS_AXI_BACKEND did not outrank config/tasks-axi-backend"
  printf '# names nothing\n\n' > "$home/config/tasks-axi-backend"
  [ "$(resolve_backend "$home")" = markdown ] || fail "an override naming nothing did not fall through to .tasks.toml"
  printf 'markdown\n' > "$home/config/tasks-axi-backend"
  status=0
  out=$(resolve_backend "$home") || status=$?
  { [ "$status" -eq 2 ] && printf '%s\n' "$out" | grep -q 'config/tasks-axi-backend must name fleet-tasks, or be removed'; } \
    || fail "an override naming an adapter tasks-axi would not follow was accepted: $status $out"
  rm -f "$home/config/tasks-axi-backend"
  ln -s "$home/config/absent" "$home/config/tasks-axi-backend"
  status=0
  out=$(resolve_backend "$home") || status=$?
  { [ "$status" -eq 2 ] && printf '%s\n' "$out" | grep -q 'cannot be read at .*config/tasks-axi-backend'; } \
    || fail "a dangling override was not refused: $status $out"
  pass "config/tasks-axi-backend ranks below TASKS_AXI_BACKEND and above .tasks.toml, and fails closed"
}

# A home that keeps the tracked .tasks.toml markdown default but selects
# fleet-tasks in its local config/tasks-axi-backend: every reader and writer
# reaches the store, tasks-axi included, and data/backlog.md never changes.
test_home_local_backend_reaches_the_store() {
  local home sum out status
  start_stub "{\"tasks\": [$(row ft-0060 ready task), $(row ft-0061 ready task)]}"
  home=$(make_home ft-local markdown)
  printf 'fleet-tasks\n' > "$home/config/tasks-axi-backend"
  grep -qx 'backend = "markdown"' "$home/.tasks.toml" || fail "the fixture's .tasks.toml is not the markdown default"
  sum=$(cksum < "$home/data/backlog.md")

  read_file "$home"
  [ "$READ_STATUS" -eq 0 ] && [ "$READ_OUT" = "$home/state/backlog.fleet-tasks.md" ] \
    || fail "the read seam did not read the store: $READ_STATUS $READ_OUT $(cat "$home/read.err")"
  grep -q '^- \[ \] ft-0060 - Row ft-0060' "$READ_OUT" || fail "the snapshot lacks the store's row: $(cat "$READ_OUT")"

  (cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token \
    TASKS_AXI_FLEET_TASKS_URL="$STUB_URL" \
    "$ROOT/bin/fm-tasks-axi.sh" due ft-0060 2026-12-20 >"$home/due.out" 2>&1) \
    || fail "due through the wrapper failed: $(cat "$home/due.out")"
  [ "$(stub_row ft-0060 .due_at)" = '"2026-12-20"' ] || fail "the wrapper's write did not reach the store: $(stub_row ft-0060 .)"

  hold_run "$home" hold ft-0061 --reason "Pick one" --kind arjun-only --ask "Which?" \
    || fail "captain hold failed: $HOLD_OUT"
  [ "$(stub_row ft-0061 '[.lane, .options_json.ask]')" = '["needs_you","Which?"]' ] \
    || fail "the captain hold did not reach the store: $(stub_row ft-0061 .)"

  status=0
  out=$(cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token \
    TASKS_AXI_FLEET_TASKS_URL="$STUB_URL" "$ROOT/bin/fm-tasks-axi.sh" add md-2 "Past the switch" --backend markdown 2>&1) \
    || status=$?
  { [ "$status" -eq 2 ] && printf '%s\n' "$out" | grep -q 'is read-only: the tasks-axi backend switch'; } \
    || fail "a --backend markdown write was not refused: $status $out"
  [ "$(cksum < "$home/data/backlog.md")" = "$sum" ] || fail "a fleet-tasks write changed data/backlog.md"

  (cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" TASKS_AXI_BACKEND=markdown \
    "$ROOT/bin/fm-tasks-axi.sh" add md-3 "Switch set back" >"$home/back.out" 2>&1) \
    || fail "TASKS_AXI_BACKEND=markdown did not write the file: $(cat "$home/back.out")"
  grep -q '^- \[ \] md-3 - Switch set back' "$home/data/backlog.md" \
    || fail "the switch set back did not write data/backlog.md: $(cat "$home/data/backlog.md")"
  pass "a home-local fleet-tasks override reaches the store from every writer and leaves data/backlog.md alone"
}

# A caller with no token in its environment (a launchd job) authenticates with
# the key FM_FLEET_TASKS_TOKEN_CMD prints; tests/lib.sh turns that fallback off.
test_fleet_tasks_token_fallback() {
  local home headers
  start_stub "{\"tasks\": [$(row ft-0070 ready task)]}"
  home=$(make_home ft-token markdown)
  printf 'fleet-tasks\n' > "$home/config/tasks-axi-backend"
  (cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_FLEET_TASKS_TOKEN_CMD='printf fallback-token' \
    TASKS_AXI_FLEET_TASKS_URL="$STUB_URL" "$ROOT/bin/fm-tasks-axi.sh" list >"$home/list.out" 2>&1) \
    || fail "a list with the token fallback failed: $(cat "$home/list.out")"
  headers=$(jq -s -c 'map(select(.method == "GET"))[-1].headers' "$STUB_DIR/requests.log")
  [ "$(printf '%s' "$headers" | jq -r '.authorization')" = 'Bearer fallback-token' ] \
    || fail "the fallback token was not sent: $headers"
  : > "$STUB_DIR/requests.log"
  (cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    TASKS_AXI_FLEET_TASKS_URL="$STUB_URL" "$ROOT/bin/fm-tasks-axi.sh" list >"$home/list.out" 2>&1) || true
  headers=$(jq -s -c 'map(select(.method == "GET"))[-1].headers // {}' "$STUB_DIR/requests.log")
  [ "$(printf '%s' "$headers" | jq -r '.authorization // "none"')" = none ] \
    || fail "tests/lib.sh did not turn the token fallback off: $headers"
  pass "a fleet-tasks call with no token in its environment uses FM_FLEET_TASKS_TOKEN_CMD, which tests turn off"
}

# The default token command reads ~/nix's fleet-api-key cache, and one shell
# runs it at most once, a failed run included, its subshells reusing the
# result; a child process tries again. A recording stub stands in for
# fleet-api-key, so nothing reaches Bitwarden.
# shellcheck disable=SC2016 # The client calls run in the child shell.
test_fleet_tasks_token_once_per_process() {
  local home out calls
  home=$(make_home ft-token-once markdown)
  cat > "$home/fakebin/fleet-api-key" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_KEY_LOG"
cat >> "$FAKE_KEY_LOG.stdin"
[ -z "${FAKE_KEY_FAIL:-}" ] || exit 1
printf stub-token
STUB
  chmod +x "$home/fakebin/fleet-api-key"
  local script='
    . "$1/bin/fm-tasks-axi-lib.sh" && . "$1/bin/fm-backlog-transition-lib.sh" || exit 9
    fm_backlog_fleet_tasks_client "$2"
    (fm_backlog_fleet_tasks_client "$2"; printf "sub=%s\n" "${TASKS_AXI_FLEET_TASKS_TOKEN:-none}")
    fm_backlog_fleet_tasks_client "$2"
    printf "token=%s\n" "${TASKS_AXI_FLEET_TASKS_TOKEN:-none}"
    bash -c ". \"\$1/bin/fm-tasks-axi-lib.sh\" && . \"\$1/bin/fm-backlog-transition-lib.sh\" && unset TASKS_AXI_FLEET_TASKS_TOKEN && fm_backlog_fleet_tasks_client \"\$2\"" _ "$1" "$2"'
  # The caller's stdin never reaches the token command: under Launchpad it is
  # a socket, which makes a nix bash reset PATH.
  out=$(cd "$TMP_ROOT" && printf 'caller-payload' | env -u FM_FLEET_TASKS_TOKEN_CMD PATH="$home/fakebin:$PATH" \
    FAKE_KEY_LOG="$home/key.log" bash -c "$script" _ "$ROOT" "$home" 2>&1) || fail "the client calls failed: $out"
  [ ! -s "$home/key.log.stdin" ] || fail "the token command read the caller's stdin: $(cat "$home/key.log.stdin")"
  calls=$(cat "$home/key.log")
  [ "$calls" = $'fleet-tasks --raw --cache 10m\nfleet-tasks --raw --cache 10m' ] \
    || fail "the default token command ran other than once in the shell and once in its child: $calls"
  case "$out" in *sub=stub-token*token=stub-token*) ;; *) fail "the token was not reused: $out" ;; esac
  : > "$home/key.log"
  out=$(cd "$TMP_ROOT" && env -u FM_FLEET_TASKS_TOKEN_CMD PATH="$home/fakebin:$PATH" FAKE_KEY_LOG="$home/key.log" \
    FAKE_KEY_FAIL=1 bash -c "$script" _ "$ROOT" "$home" 2>&1) || fail "the client calls failed: $out"
  [ "$(wc -l < "$home/key.log" | tr -d ' ')" = 2 ] \
    || fail "a failed token fetch was retried in the same shell: $(cat "$home/key.log")"
  [ "$(printf '%s\n' "$out" | grep -c 'no Fleet Tasks token')" = 2 ] \
    || fail "a failed token fetch did not warn once per process: $out"
  case "$out" in *sub=none*token=none*) ;; *) fail "a failed fetch left a token behind: $out" ;; esac
  pass "the default token command reads the fleet-api-key cache, once per process, a failed fetch included"
}

# lib_run <home> <commands>: run <commands> in bash with the backlog libraries
# sourced, $H as the home, against the stub; status in LIB_STATUS, output in
# LIB_OUT.
lib_run() {
  local home=$1
  LIB_STATUS=0
  LIB_OUT=$(cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token \
    TASKS_AXI_FLEET_TASKS_URL="${STUB_URL:-}" bash -c '
    . "$1/bin/fm-tasks-axi-lib.sh" && . "$1/bin/fm-backlog-transition-lib.sh" || exit 9
    H=$2
    eval "$3"' _ "$ROOT" "$home" "$2" 2>&1) || LIB_STATUS=$?
}

wrapper_run() {  # <home> <bin/fm-tasks-axi.sh args...> -> its output
  local home=$1
  shift
  (cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token \
    TASKS_AXI_FLEET_TASKS_URL="$STUB_URL" "$ROOT/bin/fm-tasks-axi.sh" "$@" 2>&1)
}

stub_bodies() {  # <path suffix> -> each logged POST body to it, one per line
  jq -r --arg suffix "$1" 'select(.method == "POST" and (.path | endswith($suffix))) | .body' "$STUB_DIR/requests.log"
}

# Each firstmate home on the one store is its own `home` (fork patch,
# docs/fork-decisions/2026-12-11-fleet-tasks-homes.md): the main home, with no
# .fm-secondmate-home marker, reads and files `main` rows, and a secondmate
# home the rows its marker's id names, whatever home the caller's environment
# named. A marker that names no usable id (`main`, a bad id, a symlink) leaves
# the home blank, which tasks-axi refuses before any request, so a home never
# falls back to reading every home's rows.
# shellcheck disable=SC2016 # lib_run evaluates its script in the library's shell.
test_each_home_reads_and_files_only_its_own_rows() {
  local main mate bad
  start_stub "{\"tasks\": [$(row hm-main ready task), $(row hm-mate ready task '{"home":"ios"}'), $(row hm-other ready task '{"home":"design"}')]}"
  main=$(make_home homes-main fleet-tasks)
  mate=$(make_home homes-mate fleet-tasks)
  printf 'ios\n' > "$mate/.fm-secondmate-home"
  out=$(TASKS_AXI_FLEET_TASKS_HOME=design wrapper_run "$main" list) || fail "the main home could not list: $out"
  assert_contains "$out" 'hm-main' "the main home does not list its own row: $out"
  assert_not_contains "$out" 'hm-mate' "the main home lists a secondmate's row: $out"
  assert_not_contains "$out" 'hm-other' "the caller's home reached the main home's list: $out"
  out=$(wrapper_run "$mate" list) || fail "the secondmate home could not list: $out"
  assert_contains "$out" 'hm-mate' "the secondmate home does not list its own row: $out"
  assert_not_contains "$out" 'hm-main' "the secondmate home lists the main home's row: $out"
  out=$(wrapper_run "$mate" add hm-new "A new row" --repo firstmate --kind task) || fail "the secondmate home could not file a row: $out"
  [ "$(jq -c '.tasks[] | select(.id == "hm-new") | .home' "$STUB_DIR/tasks.json")" = '"ios"' ] \
    || fail "a row the secondmate home filed is not its own: $(jq -c '.tasks[] | select(.id == "hm-new")' "$STUB_DIR/tasks.json")"
  for bad in main 'not an id' link; do
    rm -f "$mate/.fm-secondmate-home"
    if [ "$bad" = link ]; then
      printf 'ios\n' > "$mate/marker-target"
      ln -s "$mate/marker-target" "$mate/.fm-secondmate-home"
    else
      printf '%s\n' "$bad" > "$mate/.fm-secondmate-home"
    fi
    : > "$STUB_DIR/requests.log"
    lib_run "$mate" 'fm_backlog_fleet_tasks_home "$H"'
    [ "$LIB_STATUS" -ne 0 ] && [ -z "$LIB_OUT" ] || fail "a $bad marker named a home: $LIB_STATUS $LIB_OUT"
    out=$(wrapper_run "$mate" list) && fail "a home with a $bad marker listed rows: $out"
    # a by-id write refuses too, before it reaches the store
    out=$(wrapper_run "$mate" update hm-mate --title 'Renamed') && fail "a home with a $bad marker wrote a row: $out"
    [ ! -s "$STUB_DIR/requests.log" ] || fail "a home with a $bad marker reached the store: $(cat "$STUB_DIR/requests.log")"
  done
  [ "$(jq -r '.tasks[] | select(.id == "hm-mate") | .title' "$STUB_DIR/tasks.json")" != Renamed ] \
    || fail "a home with no usable id renamed a row"
  pass "each home reads and files only its own rows, and a marker with no usable id refuses before any request"
}

# A home reads and writes by id only its own rows (fork patch,
# docs/fork-decisions/2026-12-11-fleet-tasks-homes.md): a row a handoff moved
# into a secondmate's home is not found from the main home, so a dispatch
# (queued or in flight) and every wrapper verb refuses it before any write,
# whichever script holds the id, and the secondmate that holds it starts it.
# shellcheck disable=SC2016 # lib_run evaluates its script in the library's shell.
test_by_id_refuses_another_homes_row() {
  local main mate verb out posts
  start_stub "{\"tasks\": [$(row hs-mate ready task '{"home":"ios"}')]}"
  main=$(make_home start-main fleet-tasks)
  mate=$(make_home start-mate fleet-tasks)
  printf 'ios\n' > "$mate/.fm-secondmate-home"
  : > "$main/state/hs-mate.meta"
  lib_run "$main" 'fm_backlog_atomic_transition dispatch "$H/state/hs-mate.meta" "$H/data" hs-mate "$H/state" || { echo "$FM_BACKLOG_TRANSITION_ERROR"; exit 1; }'
  [ "$LIB_STATUS" -ne 0 ] || fail "the main home dispatched a secondmate's row: $LIB_OUT"
  : > "$STUB_DIR/requests.log"
  for verb in 'show hs-mate' 'start hs-mate' 'claim hs-mate --by cade' 'done hs-mate' \
    'update hs-mate --title Renamed' 'hold hs-mate --reason wait --kind parked --until 2099-01-01' 'unhold hs-mate'; do
    # shellcheck disable=SC2086 # each verb is its own word list
    out=$(wrapper_run "$main" $verb) && fail "the main home ran '$verb' on a secondmate's row: $out"
    case "$out" in
      *NOT_FOUND* | *'no backlog row hs-mate in this home'*) ;;
      *) fail "'$verb' from the main home did not answer not found: $out" ;;
    esac
  done
  posts=$(jq -c 'select(.method == "POST")' "$STUB_DIR/requests.log")
  [ -z "$posts" ] || fail "the main home wrote a secondmate's row: $posts"
  [ "$(jq -r '.tasks[] | select(.id == "hs-mate") | "\(.lane) \(.title)"' "$STUB_DIR/tasks.json")" = 'ready Row hs-mate' ] \
    || fail "the refused verbs changed the row: $(jq -c '.tasks[] | select(.id == "hs-mate")' "$STUB_DIR/tasks.json")"
  lib_run "$mate" 'fm_backlog_start "$H/data" hs-mate "$H/state" || { echo "$FM_BACKLOG_TRANSITION_ERROR"; exit 1; }'
  [ "$LIB_STATUS" -eq 0 ] || fail "the secondmate could not start its own row: $LIB_OUT"
  [ -n "$(stub_bodies /hs-mate/claim)" ] || fail "the secondmate's start did not claim its row"
  # Now in flight in the secondmate's home, the row is no main-home relaunch
  # either: a dispatch that finds it in flight refuses it too.
  lib_run "$main" 'fm_backlog_atomic_transition dispatch "$H/state/hs-mate.meta" "$H/data" hs-mate "$H/state" || { echo "$FM_BACKLOG_TRANSITION_ERROR"; exit 1; }'
  [ "$LIB_STATUS" -ne 0 ] || fail "the main home dispatched a row in flight in a secondmate's home: $LIB_OUT"
  pass "the main home's dispatch and every wrapper verb answer a secondmate's row not found, queued or in flight, before any write, and the holding home starts it"
}

# The stub refuses a lane name the cutover retired wherever the store does: as a
# list filter, a lane to write and an expected_lane. A caller that still speaks
# one fails here rather than reading an empty list as "no work".
test_the_store_refuses_a_retired_lane_name() {
  local code body
  start_stub "{\"tasks\": [$(row ft-0090 ready task)]}"
  store_answer() {  # <curl args...>; sets code and body
    code=$(curl -s -o "$STUB_DIR/answer" -w '%{http_code}' "$@")
    body=$(jq -c '[.error, .lane, .renamed_to]' "$STUB_DIR/answer")
  }
  store_answer "$STUB_URL/api/tasks?lane=inbox"
  assert_equals '400 ["lane_renamed","inbox",["intake","noticed","ideas"]]' "$code $body" "a legacy list filter was not refused"
  store_answer -d '{"lane":"captain"}' "$STUB_URL/api/tasks/ft-0090/lane"
  assert_equals '400 ["lane_renamed","captain",["needs_you"]]' "$code $body" "a legacy lane move was not refused"
  store_answer -d '{"title":"New","expected_lane":"active"}' "$STUB_URL/api/tasks/ft-0090/edit"
  assert_equals '400 ["lane_renamed","active",["running"]]' "$code $body" "a legacy expected_lane was not refused"
  assert_equals '["ready","Row ft-0090"]' "$(stub_row ft-0090 '[.lane, .title]')" "a refused request changed the row"
  store_answer "$STUB_URL/api/tasks?lane=needs_you"
  assert_equals 200 "$code" "a v2 list filter was refused"
  pass "the store answers a retired lane name lane_renamed on a list, a move and an expected_lane"
}

# Every fleet-tasks call refuses a tasks-axi whose `show --help` lists no
# --any-home before it runs any other tasks-axi command, since that build
# would read and write every home's rows as this one's, and one below
# FM_TASKS_AXI_MIN, which would list this store's captain calls and running
# rows as ready. A pass is kept per build and floor, so a build swapped in at
# the same path, or a raised floor, is probed again. Runs with a fake
# tasks-axi, on any host.
test_an_unscoped_tasks_axi_is_refused_before_any_call() {
  local home fake out log stamp STUB_URL=http://127.0.0.1:9
  home=$(make_home unscoped fleet-tasks)
  fake="$home/fakebin/tasks-axi"
  log="$home/axi-calls.log"
  write_fake() {  # <help text> [<version>]
    rm -f "$fake"
    # shellcheck disable=SC2016  # The fake's own script, expanded when it runs.
    printf '#!/usr/bin/env bash\nif [ "$1 $2" = "show --help" ]; then echo %q; exit 0; fi\nif [ "$1" = --version ]; then echo %q; exit 0; fi\necho "$*" >> %q\necho "count: 0"\n' \
      "$1" "${2:-99.0.0}" "$log" > "$fake"
    chmod +x "$fake"
  }
  write_fake 'usage: tasks-axi show <id> [--full] [--json]'
  out=$(wrapper_run "$home" list) && fail "a tasks-axi without the home scope listed a fleet-tasks home: $out"
  assert_contains "$out" 'cannot keep to one firstmate home' "the refusal did not say why: $out"
  [ ! -s "$log" ] || fail "an unscoped tasks-axi ran a command: $(cat "$log")"
  assert_absent "$home/state/.tasks-axi-home-scope" "a refused build was cached"
  # A command naming the markdown backend never reaches the store: a write to
  # the frozen file is still refused for that, and a read of it still runs.
  out=$(wrapper_run "$home" add md-2 "A write" --backend markdown) && fail "a frozen markdown write ran: $out"
  assert_contains "$out" 'is read-only' "the frozen markdown refusal did not come first: $out"
  out=$(wrapper_run "$home" list --backend markdown) || fail "a read of the frozen file was refused: $out"
  [ "$(cut -d' ' -f1-3 "$log")" = 'list --backend markdown' ] || fail "the frozen read did not run as a markdown read: $(cat "$log")"
  : > "$log"
  # A build with the home scope at the same path is probed again and runs.
  write_fake 'usage: tasks-axi show <id> [--full] [--json] [--any-home]'
  out=$(wrapper_run "$home" list) || fail "a scoped tasks-axi was refused: $out"
  [ "$(cut -d' ' -f1 "$log")" = list ] || fail "the scoped build did not run the list: $(cat "$log")"
  [ "$(wc -l < "$home/state/.tasks-axi-home-scope")" -eq 1 ] || fail "the scoped build's pass was not kept"
  # An older build swapped back in is refused again, though a pass is cached.
  : > "$log"
  write_fake 'usage: tasks-axi show <id> [--full]'
  out=$(wrapper_run "$home" list) && fail "a swapped-in unscoped build used the cached pass: $out"
  [ ! -s "$log" ] || fail "a swapped-in unscoped build ran a command: $(cat "$log")"
  # A scoped build below the floor (fleet-tasks-v9 says 0.2.6) does not know the
  # store's lanes, so it runs nothing, even where a checkout with a lower floor
  # kept a pass for that same build.
  write_fake 'usage: tasks-axi show <id> [--full] [--json] [--any-home]' 0.2.6
  if [ "$(uname)" = Darwin ]; then stamp=$(/usr/bin/stat -L -f '%z:%c' "$fake"); else stamp=$(stat -L -c '%s:%Z' "$fake"); fi
  printf '%s:%s\n' "$fake" "$stamp" >> "$home/state/.tasks-axi-home-scope"
  out=$(wrapper_run "$home" ready) && fail "a tasks-axi below the floor listed a fleet-tasks home's ready rows: $out"
  assert_contains "$out" 'is older than' "the stale-build refusal did not say why: $out"
  [ ! -s "$log" ] || fail "a tasks-axi below the floor ran a command: $(cat "$log")"
  # A markdown home whose command names fleet-tasks reaches the same store, and
  # a receiver asked which backlog it keeps must not take a row it cannot read.
  out=$(wrapper_run "$home" ready --backend markdown) || fail "a stale build's read of the frozen file was refused: $out"
  : > "$log"
  fm_test_tasks_toml "$home/.tasks.toml"
  out=$(wrapper_run "$home" ready --backend fleet-tasks) && fail "a stale build read the store from a markdown home: $out"
  assert_contains "$out" 'is older than' "the named-backend refusal did not say why: $out"
  [ ! -s "$log" ] || fail "a stale build ran a named fleet-tasks command: $(cat "$log")"
  printf 'backend = "fleet-tasks"\n' > "$home/.tasks.toml"
  printf 'ios\n' > "$home/.fm-secondmate-home"
  out=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" "$ROOT/bin/fm-backlog-receive.sh" --backend 2>&1) \
    && fail "a receiver with a stale build offered to take a handoff: $out"
  assert_contains "$out" 'is older than' "the receiver's refusal did not say why: $out"
  pass "every fleet-tasks call refuses a tasks-axi without the home scope or below the floor, and probes a swapped build again"
}

# A build whose probe hangs costs one bound, not one per row: the timeout's own
# status reaches the row probe, which latches it for the rest of the sweep.
# shellcheck disable=SC2016 # lib_run evaluates its script in the library's shell.
test_a_hung_probe_latches_the_sweep() {
  local home fake STUB_URL=http://127.0.0.1:9
  home=$(make_home hung-probe fleet-tasks)
  fake="$home/fakebin/tasks-axi"
  printf '#!/usr/bin/env bash\necho "$*" >> %q\nexec sleep 60\n' "$home/axi-calls.log" > "$fake"
  chmod +x "$fake"
  lib_run "$home" 'fm_backlog_row_probe "$H/data" a-1; fm_backlog_row_probe "$H/data" a-2; echo "latched=$FM_BACKLOG_ROW_SHOW_WEDGED"'
  assert_contains "$LIB_OUT" 'latched=1' "a hung probe did not latch the sweep: $LIB_OUT"
  assert_equals 'show --help' "$(cat "$home/axi-calls.log")" "a second row probed the hung build again"
  pass "a hung tasks-axi probe is bounded once for a whole sweep"
}

# Gate G3 of the Fleet Tasks cutover: a dispatch claims with a one-day lease and
# keeps the generation the store prints once; completion closes with it and
# retires the record; a retained row releases with it; a generation the store
# reports lost is dropped and the close retried without it; and a markdown home
# keeps no record.
# shellcheck disable=SC2016 # lib_run evaluates its script in the library's shell.
test_fleet_tasks_claim_lifecycle() {
  local home record gen mode out
  start_stub "{\"tasks\": [$(row ft-0080 ready ship), $(row ft-0081 ready task), $(row ft-0082 ready ship), $(row ft-0083 ready ship), $(row ft-0084 ready task), $(row ft-0085 ready ship)]}"
  home=$(make_home ft-claims fleet-tasks)
  record="$home/state/ft-0080.ft-claim"
  : > "$home/state/ft-0080.meta"
  lib_run "$home" 'fm_backlog_atomic_transition dispatch "$H/state/ft-0080.meta" "$H/data" ft-0080 "$H/state" || { echo "$FM_BACKLOG_TRANSITION_ERROR"; exit 1; }'
  [ "$LIB_STATUS" -eq 0 ] || fail "the dispatch did not claim: $LIB_OUT"
  [ "$(stub_bodies /ft-0080/claim | jq -r .lease_minutes)" = 1440 ] \
    || fail "the claim did not ask for a one-day lease: $(stub_bodies /ft-0080/claim)"
  gen=$(jq -r '.generations["ft-0080"]' "$STUB_DIR/tasks.json")
  [ -f "$record" ] && [ "$(cat "$record")" = "$gen" ] || fail "the claim's generation was not kept: $(cat "$record" 2>&1) vs $gen"
  mode=$(stat -c %a "$record" 2>/dev/null || stat -f %Lp "$record")
  [ "$mode" = 600 ] || fail "the claim record is mode $mode, not 600"
  printf '%s\n' "$LIB_OUT" | grep -qF "$gen" && fail "the dispatch printed the generation: $LIB_OUT"

  # A relaunch finds the row in flight: it claims nothing and keeps the record.
  lib_run "$home" 'fm_backlog_start "$H/data" ft-0080 "$H/state" || { echo "$FM_BACKLOG_TRANSITION_ERROR"; exit 1; }'
  [ "$LIB_STATUS" -eq 0 ] && [ "$(cat "$record")" = "$gen" ] || fail "an in-flight start lost the record: $LIB_OUT"

  rm -f "$home/state/ft-0080.meta"
  lib_run "$home" 'fm_backlog_atomic_transition close "" "$H/state/ft-0080.backlog-close" "$H/data" ft-0080 "$H/state" --pr https://github.com/o/r/pull/1 || { echo "$FM_BACKLOG_TRANSITION_ERROR"; exit 1; }'
  [ "$LIB_STATUS" -eq 0 ] || fail "the close with the kept generation failed: $LIB_OUT"
  [ "$(stub_bodies /ft-0080/done | jq -r .generation)" = "$gen" ] || fail "the close did not carry the generation: $(stub_bodies /ft-0080/done)"
  [ "$(stub_row ft-0080 .lane)" = '"done"' ] && [ ! -e "$record" ] || fail "the close did not land and retire the record: $(stub_row ft-0080 .lane)"

  # A retained row releases its claim with the generation.
  lib_run "$home" 'fm_backlog_start "$H/data" ft-0081 "$H/state" && fm_backlog_atomic_transition retain "" "$H/state/ft-0081.backlog-close" "$H/data" ft-0081 "$H/state" || { echo "$FM_BACKLOG_TRANSITION_ERROR"; exit 1; }'
  [ "$LIB_STATUS" -eq 0 ] || fail "the retain did not release: $LIB_OUT"
  [ "$(stub_bodies /ft-0081/release | jq -r .generation)" = gen2 ] \
    || fail "the release did not carry the generation: $(stub_bodies /ft-0081/release)"
  [ "$(stub_row ft-0081 .lane)" = '"ready"' ] && [ ! -e "$home/state/ft-0081.ft-claim" ] || fail "the release did not land and retire the record"

  # The gardener reaped this claim: the kept generation is lost, so the close
  # drops it and lands without one.
  lib_run "$home" 'fm_backlog_start "$H/data" ft-0082 "$H/state"'
  jq '(.tasks[] | select(.id == "ft-0082")) |= (.lane = "ready" | .claim = null) | del(.generations["ft-0082"])' \
    "$STUB_DIR/tasks.json" > "$STUB_DIR/tasks.next" && mv "$STUB_DIR/tasks.next" "$STUB_DIR/tasks.json"
  lib_run "$home" 'fm_backlog_atomic_transition close "" "$H/state/ft-0082.backlog-close" "$H/data" ft-0082 "$H/state" --pr https://github.com/o/r/pull/2 || { echo "$FM_BACKLOG_TRANSITION_ERROR"; exit 1; }'
  [ "$LIB_STATUS" -eq 0 ] && [ "$(stub_row ft-0082 .lane)" = '"done"' ] || fail "a close after the reap did not land: $LIB_OUT"
  [ "$(stub_bodies /ft-0082/done | jq -s -c 'map(.generation)')" = '["gen3",null]' ] \
    || fail "the close was not retried without the lost generation: $(stub_bodies /ft-0082/done)"
  [ ! -e "$home/state/ft-0082.ft-claim" ] || fail "the lost generation's record was kept"

  # A row started through the wrapper (bin/fm-capture-land.sh, or by hand)
  # keeps its generation too, and the wrapper still prints the confirmation.
  out=$(wrapper_run "$home" start ft-0083) || fail "a wrapper start failed: $out"
  printf '%s\n' "$out" | grep -q '^ok: start ft-0083 -> In flight (claim gen4)$' || fail "the wrapper hid the start's confirmation: $out"
  [ "$(cat "$home/state/ft-0083.ft-claim" 2>&1)" = gen4 ] || fail "a wrapper start kept no claim record"
  wrapper_run "$home" 'done' ft-0083 --help >/dev/null || fail "a close's help failed"
  [ -f "$home/state/ft-0083.ft-claim" ] || fail "a close's help retired the claim record"
  # Its close and release through the wrapper carry that generation and retire it.
  out=$(wrapper_run "$home" 'done' ft-0083 --pr https://github.com/example/repo/pull/7) || fail "a wrapper close failed: $out"
  [ "$(stub_bodies /ft-0083/done | jq -r .generation)" = gen4 ] || fail "a wrapper close did not carry the generation: $(stub_bodies /ft-0083/done)"
  [ ! -e "$home/state/ft-0083.ft-claim" ] || fail "a wrapper close kept the claim record"
  out=$(wrapper_run "$home" start ft-0084) || fail "a wrapper start failed: $out"
  out=$(wrapper_run "$home" reopen ft-0084) || fail "a wrapper release failed: $out"
  [ "$(stub_bodies /ft-0084/release | jq -r .generation)" = gen5 ] || fail "a wrapper release did not carry the generation: $(stub_bodies /ft-0084/release)"
  [ ! -e "$home/state/ft-0084.ft-claim" ] || fail "a wrapper release kept the claim record"
  # A --json start keeps its generation; a reaped claim's close through the
  # wrapper drops it, lands without it, and prints only the landed close.
  out=$(wrapper_run "$home" start ft-0085 --json) || fail "a wrapper --json start failed: $out"
  [ "$(cat "$home/state/ft-0085.ft-claim" 2>&1)" = gen6 ] || fail "a wrapper --json start kept no claim record: $out"
  jq '(.tasks[] | select(.id == "ft-0085")) |= (.lane = "ready" | .claim = null) | del(.generations["ft-0085"])' \
    "$STUB_DIR/tasks.json" > "$STUB_DIR/tasks.next" && mv "$STUB_DIR/tasks.next" "$STUB_DIR/tasks.json"
  out=$(wrapper_run "$home" 'done' ft-0085 --pr https://github.com/example/repo/pull/8) || fail "a wrapper close after the reap failed: $out"
  [ "$(stub_bodies /ft-0085/done | jq -s -c 'map(.generation)')" = '["gen6",null]' ] \
    || fail "a wrapper close was not retried without the lost generation: $(stub_bodies /ft-0085/done)"
  printf '%s\n' "$out" | grep -q claim_lost && fail "a wrapper close printed the refusal it recovered from: $out"
  [ ! -e "$home/state/ft-0085.ft-claim" ] || fail "a wrapper close kept the lost generation's record"

  home=$(make_home md-claims markdown)
  lib_run "$home" 'fm_backlog_start "$H/data" md-1 "$H/state" || { echo "$FM_BACKLOG_TRANSITION_ERROR"; exit 1; }'
  [ "$LIB_STATUS" -eq 0 ] || fail "a markdown start failed: $LIB_OUT"
  [ -z "$(find "$home/state" -name '*.ft-claim')" ] || fail "a markdown home kept a claim record"
  pass "a fleet-tasks dispatch claims a one-day lease and keeps its generation for the close or release, and drops one the store lost"
}

# The watcher's heartbeat renews each kept claim, retires one the store reports
# gone, keeps one it could not reach, and never prints a generation.
# shellcheck disable=SC2016 # lib_run evaluates its script in the library's shell.
test_fleet_tasks_lease_renewal() {
  local home out holder
  start_stub "{\"tasks\": [$(row ft-0090 ready task), $(row ft-0091 ready task)]}"
  home=$(make_home ft-renew fleet-tasks)
  lib_run "$home" 'fm_backlog_start "$H/data" ft-0090 "$H/state" && fm_backlog_start "$H/data" ft-0091 "$H/state"'
  [ "$LIB_STATUS" -eq 0 ] || fail "the claims failed: $LIB_OUT"
  jq '(.tasks[] | select(.id == "ft-0091") | .claim) |= (.gone = true)' \
    "$STUB_DIR/tasks.json" > "$STUB_DIR/tasks.next" && mv "$STUB_DIR/tasks.next" "$STUB_DIR/tasks.json"
  printf 'gen7\n' > "$home/state/ft-0099.ft-claim"  # a row since deleted from the store
  # A steer or teardown holding ft-0090's meta lock does not stop its renewal.
  sleep 300 &
  holder=$!
  mkdir "$home/state/.meta-ft-0090.lock" && printf '%s\n' "$holder" > "$home/state/.meta-ft-0090.lock/pid"
  out=$(cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token \
    TASKS_AXI_FLEET_TASKS_URL="$STUB_URL" "$ROOT/bin/fm-ft-lease-renew.sh" 2>&1) || fail "the renewal failed: $out"
  kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
  rm -rf "$home/state/.meta-ft-0090.lock"
  [ "$(stub_bodies /ft-0090/heartbeat | jq -c .)" = '{"generation":"gen1","lease_minutes":1440}' ] \
    || fail "the live claim was not renewed for a day: $(stub_bodies /ft-0090/heartbeat)"
  [ -f "$home/state/ft-0090.ft-claim" ] || fail "a renewed claim's record was retired"
  printf '%s\n' "$out" | grep -q '^FT_LEASE: ft-0091: its Fleet Tasks claim is gone' \
    || fail "the gone claim was not reported: $out"
  [ ! -e "$home/state/ft-0091.ft-claim" ] || fail "the gone claim's record was kept"
  [ ! -e "$home/state/ft-0099.ft-claim" ] || fail "a deleted row's record was kept: $out"
  # A record rewritten meanwhile by a fresh claim is not retired for the old one.
  printf 'gen8\n' > "$home/state/ft-0098.ft-claim"
  lib_run "$home" 'fm_backlog_ft_claim_retire "$H/state" ft-0098 gen7'
  [ "$(cat "$home/state/ft-0098.ft-claim" 2>&1)" = gen8 ] || fail "a stale retire removed a fresh claim's record"
  rm -f "$home/state/ft-0098.ft-claim"
  printf '%s\n' "$out" | grep -q 'ft-0090' && fail "a renewed claim was reported: $out"
  printf '%s\n' "$out" | grep -q 'gen[0-9]' && fail "the renewal printed a generation: $out"

  out=$(cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token \
    TASKS_AXI_FLEET_TASKS_URL=http://127.0.0.1:9 "$ROOT/bin/fm-ft-lease-renew.sh" 2>&1) || fail "an unreachable renewal failed: $out"
  printf '%s\n' "$out" | grep -q '^FT_LEASE: ft-0090: the claim was not renewed .*the next heartbeat retries' \
    || fail "an unreachable store was not reported as a retry: $out"
  [ -f "$home/state/ft-0090.ft-claim" ] || fail "an unreachable store retired the record"

  home=$(make_home md-renew markdown)
  printf 'gen9\n' > "$home/state/md-1.ft-claim"
  out=$(cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" "$ROOT/bin/fm-ft-lease-renew.sh" 2>&1) \
    || fail "a markdown renewal failed: $out"
  [ -z "$out" ] && [ -f "$home/state/md-1.ft-claim" ] || fail "a markdown home renewed or retired a claim: $out"
  pass "each heartbeat renews kept Fleet Tasks claims for a day, retires a gone one, and keeps one it could not reach"
}

test_markdown_home_reads_its_file
test_markdown_home_missing_file_is_printed_verbatim
test_an_unscoped_tasks_axi_is_refused_before_any_call
test_a_hung_probe_latches_the_sweep
if command -v python3 >/dev/null 2>&1; then
  test_the_store_refuses_a_retired_lane_name
fi
test_translations_round_trip
test_home_local_backend_precedence
if [ "$HOME_CAPABLE" = 1 ]; then
  test_home_local_backend_reaches_the_store
  test_fleet_tasks_token_fallback
  test_fleet_tasks_token_once_per_process
  test_fleet_home_snapshot_parses_to_the_store_rows
  test_fleet_home_unreachable_fails_the_read
  test_wrapper_due_sets_the_column
  test_captain_hold_writes_structured_options
  test_captain_answers_relay_his_words
  if [ "$EVIDENCE_CAPABLE" = 1 ]; then
    test_captain_call_closes_on_recorded_evidence
    test_evidence_close_needs_the_verb
    test_evidence_close_retry_matches_the_asked_question
    test_pr_settlement_retry_matches_the_asked_question
  else
    echo "skip: this tasks-axi has no evidence-close; the evidence-close cases need the fleet-tasks-v7 build"
  fi
  test_mirror_handoff_answer_relays_his_words_and_reparks
  test_carried_closes_a_released_store_call
  if early_capable; then
    test_deferred_call_comes_back_early
  else
    echo "skip: this tasks-axi cannot bring a deferred call back early; that case needs the fleet-tasks-v5 build"
  fi
  if [ "$RENEW_CAPABLE" = 1 ]; then
    test_fleet_tasks_claim_lifecycle
    test_fleet_tasks_lease_renewal
  else
    echo "skip: this tasks-axi has no renew; the claim cases need the fleet-tasks-v4 build"
  fi
  test_each_home_reads_and_files_only_its_own_rows
  test_by_id_refuses_another_homes_row
else
  echo "skip: this tasks-axi has no home scope, which every fleet-tasks call needs; the fleet-tasks cases need the fleet-tasks-v6 build"
fi

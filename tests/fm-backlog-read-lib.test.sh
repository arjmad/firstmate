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
STUB="$TMP_ROOT/fleet-tasks-stub.py"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found"; exit 0; }

unset FLEET_TASKS_TOKEN TASKS_AXI_FILE TASKS_AXI_BACKEND TASKS_AXI_FLEET_TASKS_URL \
  TASKS_AXI_FLEET_TASKS_TOKEN TASKS_AXI_FLEET_TASKS_ACTOR TASKS_AXI_FLEET_TASKS_SESSION \
  TASKS_AXI_FLEET_TASKS_HARNESS TASKS_AXI_FLEET_TASKS_HOST CLAUDE_CODE_SESSION_ID \
  FM_ROOT_OVERRIDE FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE

# The seam's fleet-tasks path needs a tasks-axi with `list --json`,
# `update --meta` and `answer`; an older pinned build skips those cases.
FLEET_CAPABLE=1
tasks-axi update --help 2>&1 | grep -q -- '--meta' || FLEET_CAPABLE=0
tasks-axi answer --help 2>&1 | grep -q -- '--words-file' || FLEET_CAPABLE=0

# A stand-in for Fleet Tasks' HTTP API (apps/tasks) as a superuser token
# sees it, run as `python3 -I "$STUB" <tasks.json> <port-file> <request-log>`.
# It serves GET /api/tasks (rows filtered by ?lane=) and GET /api/tasks/<id>
# as {task, claim, deps, events}, and the superuser writes the store's rules
# allow: POST /api/tasks/<id>/edit merges the editable fields; /lane moves a
# row (409 lane_mismatch off its expected_lane; the captain lane sets owner
# arjun); /answer closes, releases or defers a captain call. A captain call
# (captain lane, kind captain or owner arjun) leaves the captain lane, or is
# answered, only with captain_words (400 captain_words_required), as rule (c)
# says. Every request is logged as one JSON line with its method, path, body
# and x-fleet-* and Authorization headers.
cat > "$STUB" <<'PY'
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse

TASKS, PORT_FILE, LOG = sys.argv[1], sys.argv[2], sys.argv[3]
EDITABLE = ("title", "body", "priority", "repo", "owner", "due_at", "batch_tag",
            "asked_person", "options_json")


def load():
    with open(TASKS, encoding="utf-8") as fh:
        return json.load(fh)


def save(data):
    with open(TASKS, "w", encoding="utf-8") as fh:
        json.dump(data, fh)


def captain_call(row):
    return row["lane"] == "captain" or row["kind"] == "captain" or row.get("owner") == "arjun"


def has_words(body):
    return isinstance(body.get("captain_words"), str) and body["captain_words"].strip() != ""


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def reply(self, status, obj):
        body = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def record(self, body=""):
        headers = {k.lower(): v for k, v in self.headers.items()
                   if k.lower().startswith("x-fleet-") or k.lower() == "authorization"}
        with open(LOG, "a", encoding="utf-8") as fh:
            fh.write(json.dumps({"method": self.command, "path": self.path,
                                 "body": body, "headers": headers}) + "\n")

    def row(self, tid):
        return next((t for t in load()["tasks"] if t["id"] == tid), None)

    def do_GET(self):
        self.record()
        url = urlparse(self.path)
        if url.path == "/api/tasks":
            lane = parse_qs(url.query).get("lane", [None])[0]
            rows = [t for t in load()["tasks"]
                    if (t["lane"] == lane if lane else t["lane"] not in ("done", "dropped"))]
            self.reply(200, {"count": len(rows), "tasks": rows})
            return
        parts = url.path.split("/")
        if len(parts) == 4 and parts[1:3] == ["api", "tasks"]:
            row = self.row(parts[3])
            if row is None:
                self.reply(404, {"error": "not_found", "message": "task not found"})
                return
            self.reply(200, {"task": row, "claim": row.get("claim"), "deps": [], "events": []})
            return
        self.reply(404, {"error": "not_found", "message": "no route"})

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length).decode() if length else ""
        self.record(raw)
        parts = urlparse(self.path).path.split("/")
        if len(parts) != 5 or parts[1:3] != ["api", "tasks"] or parts[4] not in ("edit", "lane", "answer"):
            self.reply(404, {"error": "not_found", "message": "no route"})
            return
        data = load()
        row = next((t for t in data["tasks"] if t["id"] == parts[3]), None)
        if row is None:
            self.reply(404, {"error": "not_found", "message": "task not found"})
            return
        body = json.loads(raw or "{}")
        words_needed = {"error": "captain_words_required", "message": "captain_words required"}
        if parts[4] == "edit":
            if "owner" in body and row.get("owner") == "arjun" and body["owner"] != "arjun" and not has_words(body):
                self.reply(400, words_needed)
                return
            for key in EDITABLE:
                if key in body:
                    row[key] = body[key]
        elif parts[4] == "lane":
            if body.get("expected_lane") and body["expected_lane"] != row["lane"]:
                self.reply(409, {"error": "lane_mismatch", "message": "lane moved"})
                return
            if captain_call(row) and body["lane"] != "captain" and not has_words(body):
                self.reply(400, words_needed)
                return
            row["lane"] = body["lane"]
            row["wake_at"] = body.get("wake_at")
            if body["lane"] == "captain":
                row["owner"] = "arjun"
        else:
            if not captain_call(row):
                self.reply(409, {"error": "not_captain_call", "message": "not a captain call"})
                return
            if not has_words(body):
                self.reply(400, words_needed)
                return
            action = body.get("action", "close")
            if action == "defer":
                row.update(lane="scheduled", owner="arjun", wake_at=body["wake_at"])
            elif action == "release":
                row.update(lane="ready", owner="fleet")
                if row["kind"] == "captain":
                    row["kind"] = "task"
            else:
                row.update(lane="done", closed_at="2026-12-10T12:00:00.000Z")
            row["proof_json"] = {"captain_decision": body.get("decision"),
                                 "captain_words": body["captain_words"]}
        save(data)
        self.reply(200, {"task": row})


server = HTTPServer(("127.0.0.1", 0), Handler)
with open(PORT_FILE, "w", encoding="utf-8") as fh:
    fh.write(str(server.server_address[1]))
server.serve_forever()
PY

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
  start_stub "{\"tasks\": [$(row ft-0001 active task), $(row ft-0002 ready task '{"priority":"p0"}'),
    $(row ft-0003 captain captain "{\"owner\":\"arjun\",\"options_json\":$options}"),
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
  [ "$opts" = '["captain","arjun","arjun-only",["Fafnir","Heimdall"],"Fafnir","Which host builds it?","Pick the build host"]' ] \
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

test_captain_call_closes_only_with_his_words() {
  local home before
  start_stub "{\"tasks\": [$(row ft-0040 ready task)]}"
  home=$(make_home ft-nowords fleet-tasks)
  hold_run "$home" hold ft-0040 --reason "Call ft-0040" --kind arjun-only --ask "Go?" || fail "hold failed: $HOLD_OUT"
  hold_run "$home" bind board-1 || fail "the board source was not bound: $HOLD_OUT"
  printf 'ft-0040\n' | hold_run "$home" reconcile-requests --source-id board-1 --source test-board \
    || fail "the reconcile request was not filed: $HOLD_OUT"
  printf 'The PR merged, so the call is moot.\n' > "$home/evidence.txt"
  before=$(wc -l < "$STUB_DIR/requests.log")
  hold_run "$home" reconcile close ft-0040 --evidence-file "$home/evidence.txt" \
    && fail "evidence closed a captain call without his words: $HOLD_OUT"
  printf '%s\n' "$HOLD_OUT" | grep -q 'only his own words resolve it' \
    || fail "the reconcile close failed for another reason: $HOLD_OUT"
  [ "$(stub_row ft-0040 .lane)" = '"captain"' ] || fail "the refused close moved the call: $(stub_row ft-0040 .)"
  ! tail -n +"$((before + 1))" "$STUB_DIR/requests.log" | jq -e 'select(.method == "POST")' >/dev/null \
    || fail "the refused close wrote to the store: $(tail -n +"$((before + 1))" "$STUB_DIR/requests.log")"
  pass "evidence alone does not resolve a Fleet Tasks captain call"
}

test_mirror_handoff_is_refused_before_any_write() {
  local home before
  start_stub "{\"tasks\": [$(row ft-0050 ready task)]}"
  home=$(make_home ft-mirror fleet-tasks)
  printf 'Secondmate call: five-mate captain-hold-ft-0050-1\nHanded off to: five-mate\n\nOwner: fleet\n' > "$home/mirror-body.txt"
  (cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token \
    TASKS_AXI_FLEET_TASKS_URL="$STUB_URL" "$ROOT/bin/fm-tasks-axi.sh" update ft-0050 --body-file "$home/mirror-body.txt" >/dev/null) \
    || fail "could not write the mirror body"
  hold_run "$home" hold ft-0050 --reason "Mirror call" --kind arjun-only --ask "Go?" || fail "hold failed: $HOLD_OUT"
  printf 'Answer: Go\nHand it to five-mate.\n' > "$home/mirror.txt"
  before=$(wc -l < "$STUB_DIR/requests.log")
  hold_run "$home" answer ft-0050 --decision-file "$home/mirror.txt" \
    && fail "a Fleet Tasks home handed a call off: $HOLD_OUT"
  printf '%s\n' "$HOLD_OUT" | grep -q 'does not hand calls off yet' || fail "the answer failed for another reason: $HOLD_OUT"
  [ "$(stub_row ft-0050 .lane)" = '"captain"' ] || fail "the refused hand-off moved the call: $(stub_row ft-0050 .)"
  ! tail -n +"$((before + 1))" "$STUB_DIR/requests.log" | jq -e 'select(.method == "POST")' >/dev/null \
    || fail "the refused hand-off wrote to the store"
  pass "a Fleet Tasks home refuses a hand-off answer before any write"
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
  printf 'beads\n' > "$home/config/tasks-axi-backend"
  status=0
  out=$(resolve_backend "$home") || status=$?
  [ "$status" -eq 2 ] || fail "an override naming an adapter tasks-axi would not follow was accepted: $status $out"
  printf 'fleet tasks\n' > "$home/config/tasks-axi-backend"
  status=0
  out=$(resolve_backend "$home") || status=$?
  { [ "$status" -eq 2 ] && printf '%s\n' "$out" | grep -q 'config/tasks-axi-backend must name fleet-tasks or markdown'; } \
    || fail "an override naming two words was not refused: $status $out"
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
  [ "$(stub_row ft-0061 '[.lane, .options_json.ask]')" = '["captain","Which?"]' ] \
    || fail "the captain hold did not reach the store: $(stub_row ft-0061 .)"

  status=0
  out=$(cd "$TMP_ROOT" && PATH="$home/fakebin:$PATH" FM_HOME="$home" FLEET_TASKS_TOKEN=test-operator-token \
    TASKS_AXI_FLEET_TASKS_URL="$STUB_URL" "$ROOT/bin/fm-tasks-axi.sh" add md-2 "Past the switch" --backend markdown 2>&1) \
    || status=$?
  { [ "$status" -eq 2 ] && printf '%s\n' "$out" | grep -q 'is read-only: the tasks-axi backend switch'; } \
    || fail "a --backend markdown write was not refused: $status $out"
  [ "$(cksum < "$home/data/backlog.md")" = "$sum" ] || fail "a fleet-tasks write changed data/backlog.md"

  status=0
  out=$(cd "$TMP_ROOT" && FM_HOME="$home" "$ROOT/bin/fm-backlog-handoff.sh" some-mate md-1 2>&1) || status=$?
  { [ "$status" -eq 1 ] && printf '%s\n' "$out" | grep -q 'handoffs run between markdown homes only'; } \
    || fail "a handoff from the fleet-tasks home was not refused: $status $out"
  [ "$(cksum < "$home/data/backlog.md")" = "$sum" ] || fail "the refused handoff changed data/backlog.md"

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

test_markdown_home_reads_its_file
test_markdown_home_missing_file_is_printed_verbatim
test_translations_round_trip
test_home_local_backend_precedence
if [ "$FLEET_CAPABLE" = 1 ]; then
  test_home_local_backend_reaches_the_store
  test_fleet_tasks_token_fallback
  test_fleet_home_snapshot_parses_to_the_store_rows
  test_fleet_home_unreachable_fails_the_read
  test_wrapper_due_sets_the_column
  test_captain_hold_writes_structured_options
  test_captain_answers_relay_his_words
  test_captain_call_closes_only_with_his_words
  test_mirror_handoff_is_refused_before_any_write
else
  echo "skip: this tasks-axi has no update --meta; the fleet-tasks cases need the step 2 build"
fi

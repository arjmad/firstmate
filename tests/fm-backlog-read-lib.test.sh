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
# body line. The fleet-tasks cases run against the Python stub written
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
  TASKS_AXI_FLEET_TASKS_HARNESS TASKS_AXI_FLEET_TASKS_HOST \
  FM_ROOT_OVERRIDE FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE

# The seam's fleet-tasks path needs a tasks-axi with `list --json` and
# `update --meta`; an older pinned build skips those cases.
FLEET_CAPABLE=1
tasks-axi update --help 2>&1 | grep -q -- '--meta' || FLEET_CAPABLE=0

# A stand-in for Fleet Tasks' HTTP API (apps/tasks), run as
# `python3 -I "$STUB" <tasks.json> <port-file> <request-log>`. It serves
# GET /api/tasks (rows filtered by ?lane=), GET /api/tasks/<id> as
# {task, claim, deps, events}, PATCH /api/tasks/<id> merging the sent
# fields into the row, and POST /api/tasks/<id>/lane moving the row the way
# the store does for a superuser (a lane other than expected_lane is 409
# lane_mismatch; the captain lane sets owner arjun). Every request is logged as one JSON line with its
# method, path, body and x-fleet-* and Authorization headers.
cat > "$STUB" <<'PY'
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse

TASKS, PORT_FILE, LOG = sys.argv[1], sys.argv[2], sys.argv[3]


def load():
    with open(TASKS, encoding="utf-8") as fh:
        return json.load(fh)


def save(data):
    with open(TASKS, "w", encoding="utf-8") as fh:
        json.dump(data, fh)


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

    def do_PATCH(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length).decode() if length else ""
        self.record(raw)
        parts = urlparse(self.path).path.split("/")
        data = load()
        row = next((t for t in data["tasks"] if len(parts) == 4 and t["id"] == parts[3]), None)
        if row is None:
            self.reply(404, {"error": "not_found", "message": "task not found"})
            return
        row.update(json.loads(raw or "{}"))
        save(data)
        self.reply(200, {"task": row})

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length).decode() if length else ""
        self.record(raw)
        parts = urlparse(self.path).path.split("/")
        if len(parts) != 5 or parts[1:3] != ["api", "tasks"] or parts[4] != "lane":
            self.reply(404, {"error": "not_found", "message": "no route"})
            return
        data = load()
        row = next((t for t in data["tasks"] if t["id"] == parts[3]), None)
        if row is None:
            self.reply(404, {"error": "not_found", "message": "task not found"})
            return
        move = json.loads(raw or "{}")
        if move.get("expected_lane") and move["expected_lane"] != row["lane"]:
            self.reply(409, {"error": "lane_mismatch", "message": "lane moved"})
            return
        row["lane"] = move["lane"]
        row["wake_at"] = move.get("wake_at")
        if move["lane"] == "captain":
            row["owner"] = "arjun"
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
    $(row ft-0004 parked task '{"options_json":{"note":"waiting on a vendor (Nora)","hold_kind":"external"}}')]}"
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
  grep -q '^## In flight' "$snap" && grep -q '^- \[ \] ft-0001 - Row ft-0001' "$snap" \
    || fail "the active row is not in flight: $(cat "$snap")"
  grep -q '^  First line\.$' "$snap" || fail "the row body is not indented under its row: $(cat "$snap")"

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

test_fleet_home_unreachable_removes_the_snapshot() {
  local home
  home=$(make_home ft-down fleet-tasks)
  STUB_URL=http://127.0.0.1:9
  printf '## In flight\n\n## Queued\n\n- [ ] stale-1 - Stale\n\n## Done\n' > "$home/state/backlog.fleet-tasks.md"
  read_file "$home"
  [ "$READ_STATUS" -ne 0 ] || fail "an unreachable store read succeeded"
  [ ! -e "$home/state/backlog.fleet-tasks.md" ] || fail "the stale snapshot survived a failed read"
  [ -s "$home/read.err" ] || fail "a failed read named no reason"
  [ "$READ_OUT" = "$home/state/backlog.fleet-tasks.md" ] || fail "a failed read printed $READ_OUT"
  pass "an unreachable store removes the stale snapshot and fails"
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
  translate fm_ft_reason_from_options '{"note":"n"}' >/dev/null && fail "a note-only object made a prefix"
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
  patch=$(jq -s -c 'map(select(.method == "PATCH"))[-1].body | fromjson' "$STUB_DIR/requests.log")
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

test_markdown_home_reads_its_file
test_markdown_home_missing_file_is_printed_verbatim
test_translations_round_trip
if [ "$FLEET_CAPABLE" = 1 ]; then
  test_fleet_home_snapshot_parses_to_the_store_rows
  test_fleet_home_unreachable_removes_the_snapshot
  test_wrapper_due_sets_the_column
  test_captain_hold_writes_structured_options
else
  echo "skip: this tasks-axi has no update --meta; the fleet-tasks cases need the step 2 build"
fi

#!/usr/bin/env bash
# Behavior tests for bin/fm-ft-orphans.sh against a stand-in Fleet Tasks API
# (the Python stub written below) and an isolated fixture home: a native
# row is filed once and marked, an imported or already-filed row is skipped, a
# captain row with options is filed as a captain hold keeping its choices, a
# read-only run writes nothing, a live claim and a Sapna row are not filed,
# an unreachable API warns (exit 3) and files nothing, and a home whose backlog
# is the Fleet Tasks store skips the check. Every case pins FM_HOME
# and FM_FT_URL to its own fixture, so no case can reach a real backlog or the
# live Fleet Tasks service.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-ft-orphans)
SCRIPT="$ROOT/bin/fm-ft-orphans.sh"
STUB="$TMP_ROOT/fleet-tasks-stub.py"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found"; exit 0; }
command -v curl >/dev/null 2>&1 || { echo "skip: curl not found"; exit 0; }

unset FLEET_TASKS_TOKEN FM_FT_URL FM_FT_AUTH_CMD TASKS_AXI_FILE TASKS_AXI_BACKEND \
  FM_ROOT_OVERRIDE FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE

# A stand-in for Fleet Tasks' HTTP API (apps/tasks), run as
# `python3 -I "$STUB" <tasks.json> <port-file> <request-log>`. It serves
# GET /api/tasks from the open rows of <tasks.json> (only the rows of the
# ?home= it names, where `main` is the rows with no home), GET /api/tasks/<id> as
# {task, claim, deps} (a row's _claim_on_show field is a claim taken after the
# list was read, and its _home_on_show a handoff made then), and answers
# POST /api/tasks/<id>/done the way the real store answers an operator: a
# row in a home other than the x-fleet-expected-home it names is refused 409
# home_mismatch (a row's _home_on_done is a handoff made after the re-read),
# a captain row 403 captain_only, a lane other than expected_lane 409
# lane_mismatch, and an accepted close moves the row to lane done. Every
# request is logged as "<METHOD> <path> <body>"; it listens on an ephemeral
# loopback port and writes the port to <port-file>.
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
        with open(LOG, "a", encoding="utf-8") as fh:
            fh.write(f"{self.command} {self.path} {body}\n")

    def authorized(self):
        if self.headers.get("Authorization") == "Bearer test-operator-token":
            return True
        self.reply(401, {"error": "unauthorized", "message": "valid bearer token required"})
        return False

    def do_GET(self):
        self.record()
        if not self.authorized():
            return
        if self.path.startswith("/api/tasks?"):
            home = parse_qs(urlparse(self.path).query).get("home", [None])[0]
            want = None if home in (None, "main") else home
            rows = [t for t in load()["tasks"] if t["lane"] not in ("done", "dropped")
                    and (home is None or t.get("home") == want)]
            self.reply(200, {"count": len(rows), "tasks": rows})
            return
        if self.path.startswith("/api/tasks/"):
            row = next((t for t in load()["tasks"] if t["id"] == self.path.split("/")[3]), None)
            if row is None:
                self.reply(404, {"error": "not_found", "message": "task not found"})
                return
            # _claim_on_show and _home_on_show stand for a claim or a handoff made
            # after the list was read.
            claim = row.get("_claim_on_show") or row.get("claim")
            task = dict(row, home=row["_home_on_show"]) if "_home_on_show" in row else row
            self.reply(200, {"task": task, "claim": claim, "deps": [], "events": []})
            return
        self.reply(404, {"error": "not_found", "message": "no route"})

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length).decode() if length else ""
        self.record(raw)
        if not self.authorized():
            return
        parts = self.path.split("/")
        if len(parts) != 5 or parts[1:3] != ["api", "tasks"] or parts[4] != "done":
            self.reply(404, {"error": "not_found", "message": "no route"})
            return
        data = load()
        row = next((t for t in data["tasks"] if t["id"] == parts[3]), None)
        if row is None:
            self.reply(404, {"error": "not_found", "message": f"task not found: {parts[3]}"})
            return
        opts = json.loads(raw or "{}")
        if "_home_on_done" in row:
            row["home"] = row.pop("_home_on_done")
            save(data)
        expected = self.headers.get("x-fleet-expected-home")
        if expected is not None and (None if expected == "main" else expected) != row.get("home"):
            self.reply(409, {"error": "home_mismatch", "message": "task is not in the caller's home"})
            return
        if row["lane"] == "captain" or row["kind"] == "captain" or row.get("owner") == "arjun":
            self.reply(403, {"error": "captain_only", "message": f"task {row['id']} is a captain call"})
            return
        if opts.get("expected_lane") and opts["expected_lane"] != row["lane"]:
            self.reply(409, {"error": "lane_mismatch", "message": "lane moved"})
            return
        row["lane"] = "done"
        row["proof_json"] = {"reason": opts.get("reason")}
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

make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  fakebin=$(fm_fakebin "$home")
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  printf '%s\n' "$home"
}

# start_stub <home> <tasks-json>: serves the rows, sets STUB_URL.
start_stub() {
  local home=$1 i=0
  printf '%s\n' "$2" > "$home/ft-tasks.json"
  rm -f "$home/ft-port"
  : > "$home/ft-requests.log"
  python3 -I "$STUB" "$home/ft-tasks.json" "$home/ft-port" "$home/ft-requests.log" &
  STUB_PIDS+=("$!")
  while [ ! -s "$home/ft-port" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$home/ft-port" ] || fail "the Fleet Tasks stub did not start"
  STUB_URL="http://127.0.0.1:$(cat "$home/ft-port")"
}

run_orphans() {  # <home> [args...]
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_FT_URL="$STUB_URL" FLEET_TASKS_TOKEN=test-operator-token TZ=UTC \
    "$SCRIPT" "$@"
}

show_task() {  # <home> <id>
  FM_HOME="$1" "$ROOT/bin/fm-tasks-axi.sh" show "$2" --full 2>&1
}

posts() { grep -c '^POST ' "$1/ft-requests.log" || true; }

row() {  # <id> <lane> <kind> [extra-json]
  jq -cn --arg id "$1" --arg lane "$2" --arg kind "$3" --argjson extra "${4:-{\}}" \
    '{id: $id, legacy_id: null, title: "Native row \($id)", body: "Filed natively.\nSecond line.",
      lane: $lane, kind: $kind, repo: "firstmate", domain: "fleet", priority: "p1", owner: "fleet",
      options_json: null, created_by: "operator", created_at: "2026-12-10T12:00:00.000Z",
      wake_at: null, due_at: null, asked_person: null, claim: null} + $extra'
}

test_new_orphan_filed_once_and_marked() {
  local home out
  home=$(make_home orphan-once)
  start_stub "$home" "{\"tasks\": [$(row ft-aaaa0001 inbox task)]}"

  out=$(run_orphans "$home" --file) || fail "first --file run failed: $out"
  printf '%s\n' "$out" | grep -qx 'filed: ft-aaaa0001 as task ft-aaaa0001' || fail "row not filed: $out"
  printf '%s\n' "$out" | grep -q '^marked: ft-aaaa0001 done in Fleet Tasks' || fail "row not marked: $out"
  show_task "$home" ft-aaaa0001 | grep -q 'Fleet Tasks row: ft-aaaa0001' || fail "filed body lacks the Fleet Tasks line"
  show_task "$home" ft-aaaa0001 | grep -q 'Filed natively' || fail "filed body lost the row's own body"
  jq -e '.tasks[0].lane == "done" and (.tasks[0].proof_json.reason | test("ft-aaaa0001"))' "$home/ft-tasks.json" >/dev/null \
    || fail "the Fleet Tasks row was not closed with a reason naming the firstmate row"

  assert_equals 1 "$(posts "$home")" "exactly one Fleet Tasks write"
  assert_equals 1 "$(grep -c '^- \[.\] ft-aaaa0001 ' "$home/data/backlog.md")" "the row appears once in the backlog"
  pass "a new native row is filed once, named, and marked done in Fleet Tasks"
}

# Each firstmate home on the one store files only its own rows (fork patch,
# docs/fork-decisions/2026-12-11-fleet-tasks-homes.md): another home's native
# row is that home's, never an orphan here. The scan still reads every home,
# so a row of this home that another home's open work depends on keeps its
# dependency link in Fleet Tasks. A markdown secondmate home files the rows
# its .fm-secondmate-home marker names, and a marker with no usable id checks
# nothing.
test_another_homes_rows_are_not_orphans() {
  local home out
  home=$(make_home orphan-homes)
  start_stub "$home" "{\"tasks\": [$(row ft-main0001 inbox task), $(row ft-mate0001 inbox task '{"home": "ios"}'),
    $(row ft-main0002 inbox task), $(row ft-dsgn0001 inbox task '{"home": "design", "blocked_by": ["ft-main0002"]}')]}"
  out=$(run_orphans "$home") || fail "the main home's run failed: $out"
  printf '%s\n' "$out" | grep -q '^would-file: ft-main0001' || fail "the main home's own row was not found: $out"
  printf '%s\n' "$out" | grep -q 'ft-mate0001' && fail "the main home took a secondmate's row for an orphan: $out"
  printf '%s\n' "$out" | grep -q 'ft-dsgn0001' && fail "the main home took another home's dependent row for an orphan: $out"
  printf '%s\n' "$out" | grep -q '^skipped: ft-main0002 (it has Fleet Tasks dependency links' \
    || fail "a row another home's work depends on was not left in Fleet Tasks: $out"
  grep -q '^GET /api/tasks?limit=2000 ' "$home/ft-requests.log" \
    || fail "the scan did not read every home's rows: $(cat "$home/ft-requests.log")"
  printf 'ios\n' > "$home/.fm-secondmate-home"
  out=$(run_orphans "$home") || fail "the secondmate home's run failed: $out"
  printf '%s\n' "$out" | grep -q '^would-file: ft-mate0001' || fail "the secondmate home's own row was not found: $out"
  printf '%s\n' "$out" | grep -q 'ft-main0001' && fail "the secondmate home took the main home's row for an orphan: $out"
  printf 'main\n' > "$home/.fm-secondmate-home"
  : > "$home/ft-requests.log"
  out=$(run_orphans "$home") && fail "a marker with no usable id checked rows: $out"
  assert_contains "$out" 'holds no secondmate id' "the unusable marker was not named: $out"
  [ ! -s "$home/ft-requests.log" ] || fail "a marker with no usable id reached the store: $(cat "$home/ft-requests.log")"
  pass "each home files only its own rows, a row another home depends on stays in Fleet Tasks, and an unusable marker checks nothing"
}

test_present_rows_skipped() {
  local home out imported
  home=$(make_home present)
  FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" add ft-bbbb0002 "Already here" --kind task \
    --body "Fleet Tasks row: ft-bbbb0002" >/dev/null || fail "seed add failed"
  FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" add ft-cccc0003 "Same id, other row" --kind task \
    --body "Unrelated." >/dev/null || fail "seed add failed"
  imported=$(row legacy-row inbox task '{"legacy_id": "legacy-row", "created_by": "legacy-import"}')
  start_stub "$home" "{\"tasks\": [$imported, $(row ft-bbbb0002 inbox task), $(row ft-cccc0003 inbox task)]}"

  out=$(run_orphans "$home") || fail "read-only run failed: $out"
  printf '%s\n' "$out" | grep -q 'legacy-row' && fail "an imported row was reported: $out"
  printf '%s\n' "$out" | grep -qx 'already-filed: ft-bbbb0002 (firstmate ft-bbbb0002)' || fail "filed row not recognised: $out"
  printf '%s\n' "$out" | grep -q '^skipped: ft-cccc0003 (firstmate already has a row' || fail "id collision not skipped: $out"
  printf '%s\n' "$out" | grep -q '^would-file:' && fail "a present row would be filed: $out"
  assert_equals 0 "$(posts "$home")" "a read-only run writes nothing to Fleet Tasks"

  out=$(run_orphans "$home" --file) || fail "--file run failed: $out"
  printf '%s\n' "$out" | grep -q '^marked: ft-bbbb0002' || fail "an already-filed row was not marked: $out"
  printf '%s\n' "$out" | grep -q 'marked: ft-cccc0003' && fail "a colliding row was marked: $out"
  assert_equals 1 "$(grep -c '^- \[.\] ft-bbbb0002 ' "$home/data/backlog.md")" "an already-filed row is not added twice"
  pass "imported and already-filed rows are skipped; only a row carrying the marker is marked"
}

test_captain_row_filed_as_hold_with_options() {
  local home out shown extra
  home=$(make_home captain)
  extra='{"owner": "arjun", "options_json": {"tier": "reversible", "options": ["Ship it", "Hold it"], "recommended": "Hold it", "ask": "Ship the widget now?", "note": "Widget launch call"}}'
  start_stub "$home" "{\"tasks\": [$(row ft-dddd0004 captain captain "$extra")]}"

  out=$(run_orphans "$home" --file) || fail "--file run failed: $out"
  printf '%s\n' "$out" | grep -qx 'filed: ft-dddd0004 as captain ft-dddd0004' || fail "captain row not filed: $out"
  printf '%s\n' "$out" | grep -q '^left-open: ft-dddd0004 (captain call' || fail "captain row not reported left open: $out"
  shown=$(show_task "$home" ft-dddd0004)
  printf '%s\n' "$shown" | grep -q 'hold_kind: captain' || fail "not held for the captain: $shown"
  printf '%s\n' "$shown" | grep -q 'reversible; options: Ship it|Hold it; recommended: Hold it; ask: Ship the widget now?' \
    || fail "hold lost its choices: $shown"
  printf '%s\n' "$shown" | grep -q 'Fleet Tasks row: ft-dddd0004' || fail "hold body lacks the Fleet Tasks line: $shown"
  jq -e '.tasks[0].lane == "captain"' "$home/ft-tasks.json" >/dev/null || fail "the captain row changed in Fleet Tasks"

  out=$(run_orphans "$home" --file) || fail "second --file run failed: $out"
  printf '%s\n' "$out" | grep -qx 'already-filed: ft-dddd0004 (firstmate ft-dddd0004)' || fail "second run did not see the hold: $out"
  printf '%s\n' "$out" | grep -q '^filed:' && fail "second run filed the captain call again: $out"
  pass "a captain row with options is filed once as a captain hold keeping its choices"
}

test_noticed_and_untouchable_rows() {
  local home out claimed sapna
  home=$(make_home noticed)
  claimed=$(row ft-ffff0006 active task '{"claim": {"claimed_by": "operator", "lease_expires_at": "2099-01-01T00:00:00.000Z"}}')
  sapna=$(row ft-0000a007 inbox task '{"domain": "sapna"}')
  start_stub "$home" "{\"tasks\": [$(row ft-eeee0005 inbox noticed), $claimed, $sapna]}"

  out=$(run_orphans "$home") || fail "read-only run failed: $out"
  printf '%s\n' "$out" | grep -qx 'would-file: ft-eeee0005 as noticed noticed-ft-eeee0005 - Native row ft-eeee0005' \
    || fail "noticed row not routed: $out"
  show_task "$home" noticed-ft-eeee0005 | grep -q 'Fleet Tasks row' && fail "a read-only run filed a row"

  out=$(run_orphans "$home" --file) || fail "--file run failed: $out"
  printf '%s\n' "$out" | grep -qx 'filed: ft-eeee0005 as noticed noticed-ft-eeee0005' || fail "noticed row not filed: $out"
  printf '%s\n' "$out" | grep -q '^skipped: ft-ffff0006 (claimed by operator' || fail "claimed row not skipped: $out"
  printf '%s\n' "$out" | grep -q "^skipped: ft-0000a007 (Sapna's domain" || fail "Sapna row not skipped: $out"
  show_task "$home" ft-ffff0006 | grep -q 'Fleet Tasks row' && fail "a claimed row was filed"
  show_task "$home" ft-0000a007 | grep -q 'Fleet Tasks row' && fail "a Sapna row was filed"
  pass "a noticed row files through the noticed queue; claimed and Sapna rows are only reported"
}

test_deferred_rows_stay_out_of_dispatch() {
  local home out shown blocker dependent
  home=$(make_home deferred)
  blocker=$(row ft-1111a009 inbox task)
  dependent=$(row ft-2222a010 inbox task '{"blocked_by": ["ft-1111a009"]}')
  start_stub "$home" "{\"tasks\": [$(row ft-3333a011 scheduled task '{"wake_at": "2099-03-04T09:00:00.000Z"}'),
    $(row ft-4444a012 captain captain '{"owner": "arjun", "options_json": {"options": ["Yes", "No"]}}'),
    $(row ft-6666a014 captain captain '{"owner": "arjun", "options_json": {"options": ["Later", "Now"], "recommended": "Now"}}'),
    $(row ft-7777a015 captain captain '{"owner": "arjun", "options_json": {"options": ["Approve | wait", "Reject"], "recommended": "Reject"}}'),
    $blocker, $dependent]}"

  out=$(run_orphans "$home" --file) || fail "--file run failed: $out"
  shown=$(show_task "$home" ft-3333a011)
  printf '%s\n' "$shown" | grep -q 'hold_until: 2099-03-05' || fail "a scheduled row was not held until the day after its wake date: $shown"
  shown=$(show_task "$home" ft-4444a012)
  printf '%s\n' "$shown" | grep -q 'hold_kind: captain' || fail "captain row without a recommendation not held: $shown"
  printf '%s\n' "$shown" | grep -q 'options: Yes|No' && fail "a recommendation was invented for the choices: $shown"
  printf '%s\n' "$shown" | grep -q 'Fleet Tasks options:' || fail "the options were not kept in the body: $shown"
  printf '%s\n' "$out" | grep -q '^note: ft-6666a014 choices did not fit a captain hold' || fail "refused choices not reported: $out"
  show_task "$home" ft-6666a014 | grep -q 'hold_kind: captain' || fail "a call with refused choices was not held"
  show_task "$home" ft-7777a015 | grep -q '^  hold_reason: .*options: ' && fail "a label holding | was split into extra choices"
  printf '%s\n' "$out" | grep -q '^skipped: ft-1111a009 (it has Fleet Tasks dependency links' || fail "blocker not left in Fleet Tasks: $out"
  printf '%s\n' "$out" | grep -q '^skipped: ft-2222a010 (it has Fleet Tasks dependency links' || fail "dependent not left in Fleet Tasks: $out"
  pass "scheduled rows and captain calls stay out of dispatch, and dependency links stay in Fleet Tasks"
}

test_interrupted_deferred_filing_is_held_next_run() {
  local home out shown
  home=$(make_home interrupted)
  # What a run cut off between its add and its deferral hold leaves behind.
  FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" add ft-5555a013 "Native row ft-5555a013" --kind task \
    --body "Fleet Tasks row: ft-5555a013 (lane parked)" >/dev/null || fail "seed add failed"
  start_stub "$home" "{\"tasks\": [$(row ft-5555a013 parked task)]}"

  out=$(run_orphans "$home" --file) || fail "--file run failed: $out"
  printf '%s\n' "$out" | grep -q '^held: ft-5555a013' || fail "the unheld filing was not held: $out"
  shown=$(show_task "$home" ft-5555a013)
  printf '%s\n' "$shown" | grep -q 'hold_kind: parked' || fail "not parked: $shown"
  printf '%s\n' "$out" | grep -q '^marked: ft-5555a013' || fail "not marked once held: $out"
  pass "a parked filing cut off before its hold is held, then marked, on the next run"
}

test_interrupted_captain_filing_is_finished_next_run() {
  local home out shown
  home=$(make_home interrupted-captain)
  # A run cut off after the add (which places the generic filing hold) and
  # before the call's own hold.
  FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" add ft-8888a016 "Native row ft-8888a016" --kind captain \
    --body "$(printf 'Fleet Tasks row: ft-8888a016 (lane captain)\n\nOwner: arjun')" >/dev/null || fail "seed add failed"
  start_stub "$home" "{\"tasks\": [$(row ft-8888a016 captain captain '{"owner": "arjun", "options_json": {"tier": "reversible", "note": "Pick the vendor"}}')]}"

  out=$(run_orphans "$home" --file) || fail "--file run failed: $out"
  printf '%s\n' "$out" | grep -q '^held: ft-8888a016' || fail "the unfinished hold was not retried: $out"
  shown=$(show_task "$home" ft-8888a016)
  printf '%s\n' "$shown" | grep -q 'reversible\] Pick the vendor' || fail "the call's own hold was not recorded: $shown"
  out=$(run_orphans "$home" --file) || fail "second --file run failed: $out"
  printf '%s\n' "$out" | grep -q '^held:' && fail "a finished hold was retried again: $out"
  pass "a captain filing cut off before its own hold is finished on the next run, once"
}

test_awkward_rows_still_file() {
  local home out shown raced
  home=$(make_home awkward)
  raced=$(row ft-9999a017 inbox task '{"_claim_on_show": {"claimed_by": "operator", "lease_expires_at": "2099-01-01T00:00:00.000Z"}}')
  start_stub "$home" "{\"tasks\": [$(row ft-aaaa0018 inbox task '{"title": "[2026-12-15] renew the cert", "due_at": "2026-12-15"}'),
    $(row noticed-Launchpad_cutover inbox noticed), $raced]}"

  out=$(run_orphans "$home" --file) || fail "--file run failed: $out"
  shown=$(show_task "$home" ft-aaaa0018)
  printf '%s\n' "$shown" | grep -q '^  title: renew the cert$' || fail "a dated title was not cleaned: $shown"
  printf '%s\n' "$shown" | grep -q 'Fleet Tasks title: \[2026-12-15\] renew the cert' || fail "the original title was lost: $shown"
  [ "$(FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" due ft-aaaa0018)" = 2026-12-15 ] || fail "the due date was not recorded: $shown"
  printf '%s\n' "$out" | grep -qx 'filed: noticed-Launchpad_cutover as noticed noticed-launchpad-cutover' \
    || fail "an id the noticed queue refuses was not mapped to a slug: $out"
  printf '%s\n' "$out" | grep -q '^skipped: ft-9999a017 (claimed by operator since the list was read)' \
    || fail "a row claimed after the list was read was filed: $out"
  show_task "$home" ft-9999a017 | grep -q 'Fleet Tasks row' && fail "the raced row was filed"
  pass "dated titles, due dates and odd ids file cleanly, and a row claimed mid-run is left alone"
}

# A row a handoff gives another home after the list was read is left alone
# when the re-read sees it, and when the handoff lands after the re-read the
# store refuses the close, since every request names this home, so the mate's
# row is never closed as filed here.
test_a_row_handed_off_mid_run_is_not_closed_here() {
  local home out
  home=$(make_home handed-mid-run)
  start_stub "$home" "{\"tasks\": [$(row ft-bbbb0019 inbox task '{"_home_on_show": "mate"}'),
    $(row ft-bbbb0020 inbox task '{"_home_on_done": "mate"}')]}"
  out=$(run_orphans "$home" --file) && fail "a run whose close was refused reported success: $out"
  printf '%s\n' "$out" | grep -q '^skipped: ft-bbbb0019 (it moved to home mate since the list was read)' \
    || fail "a row handed off before the re-read was filed: $out"
  show_task "$home" ft-bbbb0019 | grep -q 'Fleet Tasks row' && fail "the row handed off before the re-read was filed"
  printf '%s\n' "$out" | grep -q 'ft-bbbb0020 mark refused by Fleet Tasks (HTTP 409' \
    || fail "the close of a row handed off after the re-read was not refused: $out"
  [ "$(jq -r '.tasks[] | select(.id == "ft-bbbb0020") | [.lane, .home] | join(" ")' "$home/ft-tasks.json")" = 'inbox mate' ] \
    || fail "the mate's row was closed as filed here: $(jq -c '.tasks' "$home/ft-tasks.json")"
  pass "a row handed off mid-run is not closed as filed here"
}

# A transfer is not delivery. The backlog.md re-import never reopens a closed
# row (apps/tasks policy.js normalizeImportUpdate holds it `closed_in_store`),
# so a ship the bridge closed on transfer would stay closed as if delivered.
# Neither close site may write: not the fresh filing, not a later run that
# finds the row already filed, and not a resumed run after either.
test_a_transfer_never_closes_the_fleet_tasks_row() {
  local home out
  home=$(make_home transfer-open)
  FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" add ft-5a1p0022 "Native row ft-5a1p0022" --kind ship \
    --body "Fleet Tasks row: ft-5a1p0022 (lane ready)" >/dev/null || fail "seed add failed"
  start_stub "$home" "{\"tasks\": [$(row ft-5a1p0021 ready ship), $(row ft-5a1p0022 ready ship)]}"

  out=$(run_orphans "$home" --file) || fail "--file run failed: $out"
  printf '%s\n' "$out" | grep -qx 'filed: ft-5a1p0021 as task ft-5a1p0021' || fail "the native ship was not filed: $out"
  printf '%s\n' "$out" | grep -qx 'already-filed: ft-5a1p0022 (firstmate ft-5a1p0022)' || fail "the filed ship was not recognised: $out"
  [ "$(jq -r '[.tasks[] | .lane] | join(" ")' "$home/ft-tasks.json")" = 'ready ready' ] \
    || fail "a transferred ship was closed in Fleet Tasks: $(jq -c '[.tasks[] | {id, lane, proof_json}]' "$home/ft-tasks.json")"
  out=$(run_orphans "$home" --file) || fail "the resumed --file run failed: $out"
  printf '%s\n' "$out" | grep -qx 'already-filed: ft-5a1p0021 (firstmate ft-5a1p0021)' || fail "the resumed run did not see the transfer: $out"
  show_task "$home" ft-5a1p0021 | grep -q 'Fleet Tasks row: ft-5a1p0021' || fail "the transfer does not read back in firstmate"
  assert_equals 0 "$(posts "$home")" "a transfer writes nothing to Fleet Tasks"
  pass "a transferred ship stays open in Fleet Tasks across filing, an already-filed run and a resume"
}

test_api_down_warns_and_files_nothing() {
  local home out rc=0
  home=$(make_home down)
  STUB_URL="http://127.0.0.1:9"
  out=$(run_orphans "$home" --file) || rc=$?
  assert_equals 3 "$rc" "an unreachable Fleet Tasks exits 3"
  printf '%s\n' "$out" | grep -q '^FT_ORPHANS: Fleet Tasks at http://127.0.0.1:9 is unreachable' || fail "no outage warning: $out"
  assert_equals "$(printf '## In flight\n\n## Queued\n\n## Done')" "$(cat "$home/data/backlog.md")" "the backlog is untouched"
  pass "an unreachable Fleet Tasks warns and files nothing"
}

# The deferred half of session start (bin/fm-bootstrap.sh run as
# bin/fm-startup-network.sh runs it) files orphans only when the home opted in,
# and an outage there is a warning line, never a failed bootstrap.
run_bootstrap_deferred() {  # <home>
  local home=$1
  PATH="$home/fakebin:$PATH" TMUX='' HERDR_ENV='' FM_HOME="$home" FM_BOOTSTRAP_NETWORK=only \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_FT_URL="$STUB_URL" FLEET_TASKS_TOKEN=test-operator-token \
    "$ROOT/bin/fm-bootstrap.sh" 2>&1
}

test_session_start_hook() {
  local home out rc=0
  home=$(make_home hook)
  start_stub "$home" "{\"tasks\": [$(row ft-9999a008 inbox task)]}"

  out=$(run_bootstrap_deferred "$home") || fail "bootstrap failed without opt-in: $out"
  printf '%s\n' "$out" | grep -q 'ft-9999a008' && fail "bootstrap ran the check without config/fleet-tasks-orphans: $out"
  assert_equals 0 "$(grep -c . "$home/ft-requests.log")" "no opt-in, no Fleet Tasks request"

  : > "$home/config/fleet-tasks-orphans"
  out=$(run_bootstrap_deferred "$home") || fail "bootstrap failed with opt-in: $out"
  printf '%s\n' "$out" | grep -qx 'FT_ORPHANS: filed: ft-9999a008 as task ft-9999a008' || fail "hook did not file: $out"
  printf '%s\n' "$out" | grep -q '^BOOTSTRAP_INFO: ft-orphans: marked: ft-9999a008' || fail "mark not reported as info: $out"
  show_task "$home" ft-9999a008 | grep -q 'Fleet Tasks row: ft-9999a008' || fail "hook did not file the row"

  out=$(run_bootstrap_deferred "$home") || fail "second bootstrap failed: $out"
  printf '%s\n' "$out" | grep '^FT_ORPHANS:' && fail "a clean second run printed an actionable line: $out"

  STUB_URL="http://127.0.0.1:9"
  out=$(run_bootstrap_deferred "$home") || rc=$?
  assert_equals 0 "$rc" "an unreachable Fleet Tasks does not fail session start"
  printf '%s\n' "$out" | grep -q '^FT_ORPHANS: Fleet Tasks at http://127.0.0.1:9 is unreachable' || fail "no outage warning: $out"
  pass "session start's deferred half files orphans only when opted in and only warns on an outage"
}

# A home whose backlog is the Fleet Tasks store has no orphans: the script
# stands aside without a request, and session start does not run it.
test_fleet_tasks_home_needs_no_orphan_check() {
  local home out
  home=$(make_home fleet-home)
  printf 'fleet-tasks\n' > "$home/config/tasks-axi-backend"
  : > "$home/config/fleet-tasks-orphans"
  start_stub "$home" "{\"tasks\": [$(row ft-9999a009 inbox task)]}"
  out=$(run_orphans "$home" --file) || fail "the orphan check failed on a fleet-tasks home: $out"
  assert_equals "FT_ORPHANS: not needed: this home's backlog is the Fleet Tasks store, so no row there is an orphan" \
    "$out" "a fleet-tasks home is told the check is not needed"
  out=$(run_bootstrap_deferred "$home") || fail "bootstrap failed on a fleet-tasks home: $out"
  printf '%s\n' "$out" | grep -q 'FT_ORPHANS\|ft-orphans' && fail "session start ran the orphan check on a fleet-tasks home: $out"
  assert_equals 0 "$(grep -c . "$home/ft-requests.log")" "no Fleet Tasks request from the orphan check"
  printf 'nonsense\n' > "$home/config/tasks-axi-backend"
  out=$(run_orphans "$home" --file) && fail "an unresolvable backend ran the check: $out"
  printf '%s\n' "$out" | grep -q '^FT_ORPHANS: this home.s backlog backend cannot be resolved' || fail "no backend warning: $out"
  pass "a fleet-tasks home skips the orphan check, and an unresolvable backend checks nothing"
}

fm_test_run \
  test_new_orphan_filed_once_and_marked \
  test_present_rows_skipped \
  test_another_homes_rows_are_not_orphans \
  test_a_row_handed_off_mid_run_is_not_closed_here \
  test_captain_row_filed_as_hold_with_options \
  test_noticed_and_untouchable_rows \
  test_deferred_rows_stay_out_of_dispatch \
  test_interrupted_deferred_filing_is_held_next_run \
  test_interrupted_captain_filing_is_finished_next_run \
  test_awkward_rows_still_file \
  test_a_transfer_never_closes_the_fleet_tasks_row \
  test_api_down_warns_and_files_nothing \
  test_session_start_hook \
  test_fleet_tasks_home_needs_no_orphan_check

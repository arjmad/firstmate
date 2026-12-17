#!/usr/bin/env bash
# Behavior tests for bin/fm-ft-orphans.sh against a stand-in Fleet Tasks API
# (the Python stub written below) and an isolated fixture home: the report
# names each native row and writes nothing, an imported or already-filed row is
# not an orphan, another home's rows are not this home's, the retired --file
# files nothing and never closes a Fleet Tasks row, session start never runs
# the check, an unreachable API warns (exit 3), and a home whose backlog is the
# Fleet Tasks store skips the check. Every case pins FM_HOME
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
# POST /api/tasks/<id>/done the way the real store answers an operator, so a
# close the script must never send would show in the rows: a row in a home
# other than the x-fleet-expected-home it names is refused 409 home_mismatch,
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
        expected = self.headers.get("x-fleet-expected-home")
        if expected is not None and (None if expected == "main" else expected) != row.get("home"):
            self.reply(409, {"error": "home_mismatch", "message": "task is not in the caller's home"})
            return
        if row["lane"] == "needs_you" or row["kind"] == "captain" or row.get("owner") == "arjun":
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

backlog_untouched() {  # <home>
  assert_equals "$(printf '## In flight\n\n## Queued\n\n## Done')" "$(cat "$1/data/backlog.md")" "the backlog is untouched"
}

test_report_lists_native_rows_read_only() {
  local home out
  home=$(make_home report)
  start_stub "$home" "{\"tasks\": [$(row ft-aaaa0001 intake task), $(row ft-eeee0005 noticed noticed),
    $(row ft-dddd0004 needs_you captain '{"owner": "arjun"}'), $(row noticed-Launchpad_cutover noticed noticed),
    $(row ft-0000a007 intake task '{"domain": "sapna"}')]}"

  out=$(run_orphans "$home") || fail "the report failed: $out"
  printf '%s\n' "$out" | grep -qx 'orphan: ft-aaaa0001 as task ft-aaaa0001 - Native row ft-aaaa0001' || fail "task row not reported: $out"
  printf '%s\n' "$out" | grep -qx 'orphan: ft-eeee0005 as noticed noticed-ft-eeee0005 - Native row ft-eeee0005' || fail "noticed row not routed: $out"
  printf '%s\n' "$out" | grep -qx 'orphan: ft-dddd0004 as captain ft-dddd0004 - Native row ft-dddd0004' || fail "captain row not routed: $out"
  printf '%s\n' "$out" | grep -q '^orphan: noticed-Launchpad_cutover as noticed noticed-launchpad-cutover ' \
    || fail "an id the backlog refuses was not mapped to a slug: $out"
  printf '%s\n' "$out" | grep -q "^skipped: ft-0000a007 (Sapna's domain" || fail "Sapna row not skipped: $out"
  printf '%s\n' "$out" | grep -qx 'FT_ORPHANS: 4 native Fleet Tasks row(s) this backlog lacks, 0 already filed, 1 skipped (read-only; filing is retired)' \
    || fail "wrong summary: $out"
  assert_equals 0 "$(posts "$home")" "the report writes nothing to Fleet Tasks"
  backlog_untouched "$home"
  pass "the report routes and names each native row, skips Sapna's, and writes nothing"
}

test_present_rows_skipped() {
  local home out imported
  home=$(make_home present)
  FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" add ft-bbbb0002 "Already here" --kind task \
    --body "Fleet Tasks row: ft-bbbb0002" >/dev/null || fail "seed add failed"
  FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" add ft-cccc0003 "Same id, other row" --kind task \
    --body "Unrelated." >/dev/null || fail "seed add failed"
  imported=$(row legacy-row intake task '{"legacy_id": "legacy-row", "created_by": "legacy-import"}')
  start_stub "$home" "{\"tasks\": [$imported, $(row ft-bbbb0002 intake task), $(row ft-cccc0003 intake task)]}"

  out=$(run_orphans "$home") || fail "the report failed: $out"
  printf '%s\n' "$out" | grep -q 'legacy-row' && fail "an imported row was reported: $out"
  printf '%s\n' "$out" | grep -qx 'already-filed: ft-bbbb0002 (firstmate ft-bbbb0002)' || fail "filed row not recognised: $out"
  printf '%s\n' "$out" | grep -q '^skipped: ft-cccc0003 (firstmate already has a row' || fail "id collision not skipped: $out"
  printf '%s\n' "$out" | grep -q '^orphan:' && fail "a present row was reported as an orphan: $out"
  assert_equals 0 "$(posts "$home")" "the report writes nothing to Fleet Tasks"
  pass "imported and already-filed rows are not orphans, and an id collision is left for the helm"
}

# Each firstmate home on the one store reports only its own rows (fork patch,
# docs/fork-decisions/2026-12-11-fleet-tasks-homes.md): another home's native
# row is that home's, never an orphan here. A markdown secondmate home reports
# the rows its .fm-secondmate-home marker names, and a marker with no usable id
# checks nothing.
test_another_homes_rows_are_not_orphans() {
  local home out
  home=$(make_home orphan-homes)
  start_stub "$home" "{\"tasks\": [$(row ft-main0001 intake task), $(row ft-mate0001 intake task '{"home": "ios"}')]}"
  out=$(run_orphans "$home") || fail "the main home's run failed: $out"
  printf '%s\n' "$out" | grep -q '^orphan: ft-main0001' || fail "the main home's own row was not found: $out"
  printf '%s\n' "$out" | grep -q 'ft-mate0001' && fail "the main home took a secondmate's row for an orphan: $out"
  grep -q '^GET /api/tasks?limit=2000 ' "$home/ft-requests.log" \
    || fail "the scan did not read every home's rows: $(cat "$home/ft-requests.log")"
  printf 'ios\n' > "$home/.fm-secondmate-home"
  out=$(run_orphans "$home") || fail "the secondmate home's run failed: $out"
  printf '%s\n' "$out" | grep -q '^orphan: ft-mate0001' || fail "the secondmate home's own row was not found: $out"
  printf '%s\n' "$out" | grep -q 'ft-main0001' && fail "the secondmate home took the main home's row for an orphan: $out"
  printf 'main\n' > "$home/.fm-secondmate-home"
  : > "$home/ft-requests.log"
  out=$(run_orphans "$home") && fail "a marker with no usable id checked rows: $out"
  assert_contains "$out" 'holds no secondmate id' "the unusable marker was not named: $out"
  [ ! -s "$home/ft-requests.log" ] || fail "a marker with no usable id reached the store: $(cat "$home/ft-requests.log")"
  pass "each home reports only its own rows, and an unusable marker checks nothing"
}

# A transfer is not delivery. The backlog.md re-import never reopens a closed
# row (apps/tasks policy.js normalizeImportUpdate holds it `closed_in_store`),
# so a ship the bridge closed on transfer stayed closed as if delivered; and a
# copy left open beside its store row would be a second dispatchable copy. So
# --file is retired: it files nothing and writes nothing, neither for a fresh
# native ship nor for one an earlier filing carried here, on any run.
test_a_transfer_never_closes_the_fleet_tasks_row() {
  local home out rc
  home=$(make_home transfer-open)
  FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" add ft-5a1p0022 "Native row ft-5a1p0022" --kind ship \
    --body "Fleet Tasks row: ft-5a1p0022 (lane ready)" >/dev/null || fail "seed add failed"
  cp "$home/data/backlog.md" "$home/backlog.before"
  start_stub "$home" "{\"tasks\": [$(row ft-5a1p0021 ready ship), $(row ft-5a1p0022 ready ship)]}"

  for _ in 1 2; do
    rc=0
    out=$(run_orphans "$home" --file) || rc=$?
    assert_equals 2 "$rc" "--file is refused"
    assert_contains "$out" 'FT_ORPHANS: --file is retired' "the refusal does not say filing is retired: $out"
  done
  [ "$(jq -r '[.tasks[] | .lane] | join(" ")' "$home/ft-tasks.json")" = 'ready ready' ] \
    || fail "a transferred ship was closed in Fleet Tasks: $(jq -c '[.tasks[] | {id, lane, proof_json}]' "$home/ft-tasks.json")"
  assert_equals 0 "$(grep -c . "$home/ft-requests.log")" "--file sends no request to Fleet Tasks"
  assert_equals "$(cat "$home/backlog.before")" "$(cat "$home/data/backlog.md")" "--file files nothing"
  pass "--file is retired: a native ship stays open in Fleet Tasks and nothing is filed or closed"
}

test_api_down_warns() {
  local home out rc=0
  home=$(make_home down)
  STUB_URL="http://127.0.0.1:9"
  out=$(run_orphans "$home") || rc=$?
  assert_equals 3 "$rc" "an unreachable Fleet Tasks exits 3"
  printf '%s\n' "$out" | grep -q '^FT_ORPHANS: Fleet Tasks at http://127.0.0.1:9 is unreachable' || fail "no outage warning: $out"
  backlog_untouched "$home"
  pass "an unreachable Fleet Tasks warns"
}

# The deferred half of session start (bin/fm-bootstrap.sh run as
# bin/fm-startup-network.sh runs it) never runs the check, even on a markdown
# home that still has the old config/fleet-tasks-orphans opt-in.
run_bootstrap_deferred() {  # <home>
  local home=$1
  PATH="$home/fakebin:$PATH" TMUX='' HERDR_ENV='' FM_HOME="$home" FM_BOOTSTRAP_NETWORK=only \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_FT_URL="$STUB_URL" FLEET_TASKS_TOKEN=test-operator-token \
    "$ROOT/bin/fm-bootstrap.sh" 2>&1
}

test_session_start_never_files_or_closes() {
  local home out
  home=$(make_home hook)
  : > "$home/config/fleet-tasks-orphans"
  start_stub "$home" "{\"tasks\": [$(row ft-9999a008 ready ship)]}"
  out=$(run_bootstrap_deferred "$home") || fail "bootstrap failed: $out"
  printf '%s\n' "$out" | grep -q 'FT_ORPHANS\|ft-orphans\|ft-9999a008' && fail "session start ran the orphan check: $out"
  assert_equals 0 "$(grep -c . "$home/ft-requests.log")" "session start sends no request to Fleet Tasks"
  jq -e '.tasks[0].lane == "ready"' "$home/ft-tasks.json" >/dev/null || fail "session start closed the Fleet Tasks row"
  backlog_untouched "$home"
  pass "session start never files a Fleet Tasks row here or closes it there"
}

# A home whose backlog is the Fleet Tasks store has no orphans: the script
# stands aside without a request.
test_fleet_tasks_home_needs_no_orphan_check() {
  local home out
  home=$(make_home fleet-home)
  printf 'fleet-tasks\n' > "$home/config/tasks-axi-backend"
  start_stub "$home" "{\"tasks\": [$(row ft-9999a009 intake task)]}"
  out=$(run_orphans "$home") || fail "the orphan check failed on a fleet-tasks home: $out"
  assert_equals "FT_ORPHANS: not needed: this home's backlog is the Fleet Tasks store, so no row there is an orphan" \
    "$out" "a fleet-tasks home is told the check is not needed"
  assert_equals 0 "$(grep -c . "$home/ft-requests.log")" "no Fleet Tasks request from the orphan check"
  printf 'nonsense\n' > "$home/config/tasks-axi-backend"
  out=$(run_orphans "$home") && fail "an unresolvable backend ran the check: $out"
  printf '%s\n' "$out" | grep -q '^FT_ORPHANS: this home.s backlog backend cannot be resolved' || fail "no backend warning: $out"
  pass "a fleet-tasks home skips the orphan check, and an unresolvable backend checks nothing"
}

fm_test_run \
  test_report_lists_native_rows_read_only \
  test_present_rows_skipped \
  test_another_homes_rows_are_not_orphans \
  test_a_transfer_never_closes_the_fleet_tasks_row \
  test_api_down_warns \
  test_session_start_never_files_or_closes \
  test_fleet_tasks_home_needs_no_orphan_check

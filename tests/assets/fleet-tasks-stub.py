# A stand-in for Fleet Tasks' HTTP API (apps/tasks) as a superuser token
# sees it, for the tests that drive a fleet-tasks home through the real
# tasks-axi fork. Run as `python3 -I tests/assets/fleet-tasks-stub.py <tasks.json>
# <port-file> <request-log>`; it serves on an ephemeral loopback port, which
# it writes to <port-file>, and never reaches a real Fleet Tasks service.
# It knows only the 11 v2 lanes (LANES), as the store's lane check does: a
# legacy name is 400 lane_renamed, naming what replaced it, and any other
# unknown name 400 invalid_lane, as a ?lane= filter, a lane to write or an
# expected_lane, and it refuses to start on a fixture row in any other lane.
# It serves GET /api/tasks (rows filtered by ?lane= and ?home=, where `main`
# reads the rows with no home and a blank one is 400 invalid_home) and GET /api/tasks/<id>
# as {task, claim, deps, events}, and the superuser writes the store's rules
# allow: POST /api/tasks files a new row in the lane apps/tasks gives it (409
# conflict on a taken id, its `home` stored as below); POST /api/tasks/<id>/edit merges the editable fields (a `home` of
# `main` or none is stored as null, as apps/tasks stores it; 409 lane_mismatch
# off its expected_lane); /lane moves a row (409 lane_mismatch off its
# expected_lane, 409 use_claim into running; the needs_you lane sets owner
# arjun and an action_type; an idea he has not approved is closed or readied
# only with captain_words); /answer closes, releases or defers a captain call; /evidence-close
# closes an open captain call that is not an idea on typed evidence (kind
# recorded-answer, mate-answer or pr-merged, else 400 invalid_evidence_kind;
# a blank source is 400 evidence_source_required; 409 already_closed or
# not_captain_call), recorded as proof_json.evidence; /done closes an
# open row as the store's assertCanClose allows (409 already_closed or
# lane_mismatch; a captain call or an idea needs captain_words; a ship row
# needs a PR, commit or reason, and a scout row a report or reason). A
# captain call (needs_you lane, kind captain or owner arjun) leaves the needs_you
# lane, or is answered, only with captain_words (400 captain_words_required),
# as rule (c) says. Every request is logged as one JSON line with its method,
# path, body and x-fleet-* and Authorization headers. Claims follow the
# store's lease rules: /claim takes a ready row (lease_minutes, else 60), and
# its generation, printed only by the claim and the heartbeat, is required by
# /heartbeat (which extends the lease), /release and /done on a claimed row
# (409 claim_generation_mismatch); /done naming a generation on a row with no
# claim is 409 claim_lost, and a claim the fixture marks "gone" answers
# /heartbeat with 409 not_claimed. /pause marks a live claim with the open
# needs_you row it waits on (`paused_on`; 404 not_found, 400 self_pause, 409
# not_needs_you or home_mismatch for a target the store refuses) and /resume
# takes the mark off, each naming the generation like /heartbeat; a write that
# takes a call out of the needs_you lane clears the mark on every claim paused
# on it, and the lease is untouched by all three. A row the fixture lists under
# `lose_answer` has its next edit applied and then answered 500, once, as a
# store that committed an edit and lost its answer would, and one listed
# under `fail_edit` has every edit answered 500 unapplied. A by-id write whose
# x-fleet-expected-home header names a home that does not hold the row is 409
# home_mismatch, and a blank one is 400 invalid_home, as apps/tasks refuses
# a write from the wrong home.
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse

TASKS, PORT_FILE, LOG = sys.argv[1], sys.argv[2], sys.argv[3]
LANES = ("intake", "ready", "running", "needs_you", "waiting", "scheduled",
         "parked", "noticed", "ideas", "done", "dropped")
RENAMED = {"inbox": ["intake", "noticed", "ideas"], "active": ["running"], "captain": ["needs_you"]}
EDITABLE = ("title", "body", "priority", "repo", "owner", "due_at", "batch_tag",
            "asked_person", "options_json", "home")


def stored_home(value):
    return value if isinstance(value, str) and value and value != "main" else None


def load():
    with open(TASKS, encoding="utf-8") as fh:
        return json.load(fh)


def save(data):
    with open(TASKS, "w", encoding="utf-8") as fh:
        json.dump(data, fh)


def lane_error(lane):
    """The 400 body the store answers a lane it does not have, or None."""
    if lane in RENAMED:
        return {"error": "lane_renamed", "lane": lane, "renamed_to": RENAMED[lane],
                "message": "the %s lane was renamed; use %s" % (lane, ", ".join(RENAMED[lane]))}
    if lane and lane not in LANES:
        return {"error": "invalid_lane", "message": "unknown lane: %s" % lane}
    return None


def captain_call(row):
    return row["lane"] == "needs_you" or row["kind"] == "captain" or row.get("owner") == "arjun"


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

    def create(self, body):
        data = load()
        if any(t["id"] == body.get("id") for t in data["tasks"]):
            self.reply(409, {"error": "conflict", "message": "task exists"})
            return
        stamp = "2026-12-10T12:00:00.000Z"
        # apps/tasks normalizeNewTask: a superuser files into ready, a noticed
        # or idea row enters intake whatever lane or owner it names, and a
        # captain row (kind captain or owner arjun) enters the needs_you lane,
        # owned by arjun.
        kind = body.get("kind") or ("captain" if body.get("lane") == "needs_you" else "task")
        owner = body.get("owner") or ("arjun" if kind == "captain" or body.get("lane") == "needs_you" else "fleet")
        lane = body.get("lane") or "ready"
        if lane == "running":
            self.reply(400, {"error": "use_start_active", "message": "cannot create a task in running"})
            return
        if (kind == "captain" or owner == "arjun") and lane in ("ready", "intake", "noticed", "ideas"):
            lane = "needs_you"
        if lane == "needs_you":
            owner = "arjun"
        if kind in ("noticed", "idea"):
            lane, owner = "intake", "fleet"
        row = {"id": body.get("id"), "legacy_id": None, "title": body.get("title"),
               "body": body.get("body") or "", "lane": lane,
               "kind": kind, "repo": body.get("repo"),
               "domain": body.get("domain") or "fleet", "priority": body.get("priority") or "p2",
               "owner": owner, "action_type": "decision" if lane == "needs_you" else None,
               "options_json": body.get("options_json"),
               "created_by": "operator", "created_at": stamp, "updated_at": stamp, "wake_at": None,
               "due_at": body.get("due_at"), "asked_person": body.get("asked_person"),
               "batch_tag": body.get("batch_tag"), "claim": None, "home": stored_home(body.get("home"))}
        data["tasks"].append(row)
        save(data)
        self.reply(201, {"task": row, "claim": None})

    def row(self, tid):
        return next((t for t in load()["tasks"] if t["id"] == tid), None)

    def do_GET(self):
        self.record()
        url = urlparse(self.path)
        if url.path == "/api/tasks":
            query = parse_qs(url.query, keep_blank_values=True)
            lane = query.get("lane", [None])[0]
            home = query.get("home", [None])[0]
            if home is not None and not home.strip():
                self.reply(400, {"error": "invalid_home", "message": "home filter must not be blank"})
                return
            if lane_error(lane):
                self.reply(400, lane_error(lane))
                return
            rows = [t for t in load()["tasks"]
                    if (t["lane"] == lane if lane else t["lane"] not in ("done", "dropped"))
                    and (home is None or t.get("home") == stored_home(home))]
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
        body = json.loads(raw or "{}")
        refused = lane_error(body.get("lane")) or lane_error(body.get("expected_lane"))
        if refused:
            self.reply(400, refused)
            return
        if urlparse(self.path).path == "/api/tasks":
            self.create(body)
            return
        parts = urlparse(self.path).path.split("/")
        if len(parts) != 5 or parts[1:3] != ["api", "tasks"] or parts[4] not in (
                "edit", "lane", "answer", "evidence-close", "claim", "heartbeat", "pause", "resume",
                "done", "release"):
            self.reply(404, {"error": "not_found", "message": "no route"})
            return
        data = load()
        row = next((t for t in data["tasks"] if t["id"] == parts[3]), None)
        if row is None:
            self.reply(404, {"error": "not_found", "message": "task not found"})
            return
        expected = self.headers.get("x-fleet-expected-home")
        if expected is not None and not expected.strip():
            self.reply(400, {"error": "invalid_home", "message": "x-fleet-expected-home must not be blank"})
            return
        if expected is not None and stored_home(expected) != row.get("home"):
            self.reply(409, {"error": "home_mismatch", "message": "task is not in the caller's home"})
            return
        if parts[4] == "edit" and row["id"] in (data.get("fail_edit") or []):
            self.reply(500, {"error": "internal", "message": "the edit failed"})
            return
        words_needed = {"error": "captain_words_required", "message": "captain_words required"}
        if parts[4] in ("claim", "heartbeat", "pause", "resume", "release"):
            self.claims(data, row, parts[4], body)
            return
        was_call = row["lane"] == "needs_you"
        if parts[4] == "done" and not self.claim_closes(data, row, body):
            return
        if parts[4] == "edit":
            if body.get("expected_lane") and body["expected_lane"] != row["lane"]:
                self.reply(409, {"error": "lane_mismatch", "message": "lane moved"})
                return
            if "owner" in body and row.get("owner") == "arjun" and body["owner"] != "arjun" and not has_words(body):
                self.reply(400, words_needed)
                return
            for key in EDITABLE:
                if key in body:
                    row[key] = stored_home(body[key]) if key == "home" else body[key]
        elif parts[4] == "done":
            if row["lane"] in ("done", "dropped"):
                self.reply(409, {"error": "already_closed", "message": "already closed"})
                return
            if body.get("expected_lane") and body["expected_lane"] != row["lane"]:
                self.reply(409, {"error": "lane_mismatch", "message": "lane moved"})
                return
            if (captain_call(row) or row["kind"] == "idea") and not has_words(body):
                self.reply(400, words_needed)
                return
            proof = body.get("proof") or {}
            if (row["kind"] == "ship" and not (proof.get("pr_url") or proof.get("commit") or body.get("reason"))) \
                    or (row["kind"] == "scout" and not (proof.get("report_path") or body.get("reason"))):
                self.reply(400, {"error": "proof_required", "message": "proof required"})
                return
            if body.get("reason"):
                proof["reason"] = body["reason"]
            if has_words(body):
                proof["captain_words"] = body["captain_words"]
            row.update(lane="done", closed_at="2026-12-10T12:00:00.000Z",
                       proof_json={**(row.get("proof_json") or {}), **proof})
        elif parts[4] == "evidence-close":
            if row["lane"] in ("done", "dropped"):
                self.reply(409, {"error": "already_closed", "message": "already closed"})
                return
            if not captain_call(row) or row["kind"] == "idea":
                self.reply(409, {"error": "not_captain_call", "message": "not an open captain call"})
                return
            evidence = body.get("evidence") if isinstance(body.get("evidence"), dict) else {}
            if evidence.get("kind") not in ("recorded-answer", "mate-answer", "pr-merged"):
                self.reply(400, {"error": "invalid_evidence_kind", "message": "unknown evidence kind"})
                return
            source = evidence.get("source").strip() if isinstance(evidence.get("source"), str) else ""
            if not source:
                self.reply(400, {"error": "evidence_source_required", "message": "evidence.source required"})
                return
            row.update(lane="done", closed_at="2026-12-10T12:00:00.000Z",
                       proof_json={**(row.get("proof_json") or {}),
                                   "evidence": {"kind": evidence["kind"], "source": source,
                                                "recorded_by": self.headers.get("x-fleet-actor")}})
        elif parts[4] == "lane":
            if body.get("expected_lane") and body["expected_lane"] != row["lane"]:
                self.reply(409, {"error": "lane_mismatch", "message": "lane moved"})
                return
            if body["lane"] == "running":
                self.reply(409, {"error": "use_claim", "message": "use claim to enter running lane"})
                return
            his_idea = row["kind"] == "idea" and (
                body["lane"] in ("done", "dropped") or (body["lane"] == "ready" and not row.get("idea_approved")))
            if ((captain_call(row) and body["lane"] != "needs_you") or his_idea) and not has_words(body):
                self.reply(400, words_needed)
                return
            if his_idea and body["lane"] == "ready":
                row["idea_approved"] = True
            row["lane"] = body["lane"]
            row["wake_at"] = body.get("wake_at")
            if body["lane"] == "needs_you":
                row["owner"] = "arjun"
                row["action_type"] = row.get("action_type") or "decision"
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
        if was_call and row["lane"] != "needs_you":
            for other in data["tasks"]:
                if (other.get("claim") or {}).get("paused_on") == row["id"]:
                    other["claim"]["paused_on"] = None
        lost = data.get("lose_answer") or []
        if parts[4] == "edit" and row["id"] in lost:
            lost.remove(row["id"])
            save(data)
            self.reply(500, {"error": "internal", "message": "the answer was lost"})
            return
        save(data)
        self.reply(200, {"task": row})

    def claims(self, data, row, action, body):
        gens = data.setdefault("generations", {})
        gen = gens.get(row["id"])
        claim = row.get("claim")

        def lease():
            minutes = int(body.get("lease_minutes") or 60)
            return time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(time.time() + minutes * 60))

        def conflict(code):
            self.reply(409, {"error": code, "message": code.replace("_", " ")})

        if action == "claim":
            if claim or row["lane"] != "ready":
                conflict("already_claimed" if claim else "not_claimable")
                return
            data["seq"] = data.get("seq", 0) + 1
            gen = "gen%d" % data["seq"]
            gens[row["id"]] = gen
            row["lane"] = "running"
            row["claim"] = {"claimed_by": self.headers.get("x-fleet-actor"), "lease_expires_at": lease()}
            save(data)
            self.reply(200, {"task": row, "claim": dict(row["claim"], generation=gen)})
            return
        if action == "heartbeat":
            if not claim or claim.get("gone"):
                conflict("not_claimed")
            elif body.get("generation") != gen:
                conflict("claim_generation_mismatch")
            else:
                claim["lease_expires_at"] = lease()
                save(data)
                self.reply(200, {"claim": dict(claim, generation=gen, session_ref="s")})
            return
        if action in ("pause", "resume"):
            if not claim or claim.get("gone"):
                conflict("not_claimed")
                return
            if body.get("generation") != gen:
                conflict("claim_generation_mismatch")
                return
            if action == "pause":
                target = next((t for t in data["tasks"] if t["id"] == body.get("paused_on")), None)
                if target is None:
                    self.reply(404, {"error": "not_found", "message": "pause target not found"})
                    return
                if target["id"] == row["id"]:
                    self.reply(400, {"error": "self_pause", "message": "a task cannot pause on itself"})
                    return
                if target["lane"] != "needs_you":
                    conflict("not_needs_you")
                    return
                if target.get("home") != row.get("home"):
                    conflict("home_mismatch")
                    return
                claim["paused_on"] = target["id"]
            else:
                claim["paused_on"] = None
            save(data)
            self.reply(200, {"claim": dict(claim, generation=gen, session_ref="s")})
            return
        # release
        if not claim:
            conflict("not_claimed")
            return
        if body.get("generation") != gen:
            conflict("claim_generation_mismatch")
            return
        row["lane"] = "ready"
        row["claim"] = None
        gens.pop(row["id"], None)
        save(data)
        self.reply(200, {"task": row})

    def claim_closes(self, data, row, body):
        """Whether a /done may go on to the close rules; ends the claim if so."""
        gens = data.setdefault("generations", {})
        if row.get("claim"):
            if body.get("generation") != gens.get(row["id"]):
                self.reply(409, {"error": "claim_generation_mismatch", "message": "claim generation mismatch"})
                return False
            row["claim"] = None
            gens.pop(row["id"], None)
        elif body.get("generation"):
            self.reply(409, {"error": "claim_lost", "message": "claim lost"})
            return False
        return True


unknown = ["%s in %s" % (t["id"], t["lane"]) for t in load()["tasks"] if t["lane"] not in LANES]
if unknown:
    sys.exit("fleet-tasks-stub: the store has no such lane: " + ", ".join(unknown))
server = HTTPServer(("127.0.0.1", 0), Handler)
with open(PORT_FILE, "w", encoding="utf-8") as fh:
    fh.write(str(server.server_address[1]))
server.serve_forever()

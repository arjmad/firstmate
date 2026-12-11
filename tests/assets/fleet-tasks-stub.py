# A stand-in for Fleet Tasks' HTTP API (apps/tasks) as a superuser token
# sees it, for the tests that drive a fleet-tasks home through the real
# tasks-axi fork. Run as `python3 -I tests/assets/fleet-tasks-stub.py <tasks.json>
# <port-file> <request-log>`; it serves on an ephemeral loopback port, which
# it writes to <port-file>, and never reaches a real Fleet Tasks service.
# It serves GET /api/tasks (rows filtered by ?lane=) and GET /api/tasks/<id>
# as {task, claim, deps, events}, and the superuser writes the store's rules
# allow: POST /api/tasks/<id>/edit merges the editable fields; /lane moves a
# row (409 lane_mismatch off its expected_lane; the captain lane sets owner
# arjun); /answer closes, releases or defers a captain call; /done closes an
# open row as the store's assertCanClose allows (409 already_closed or
# lane_mismatch; a captain call or an idea needs captain_words; a ship row
# needs a PR, commit or reason, and a scout row a report or reason). A
# captain call (captain lane, kind captain or owner arjun) leaves the captain
# lane, or is answered, only with captain_words (400 captain_words_required),
# as rule (c) says. Every request is logged as one JSON line with its method,
# path, body and x-fleet-* and Authorization headers. Claims follow the
# store's lease rules: /claim takes a ready row (lease_minutes, else 60), and
# its generation, printed only by the claim and the heartbeat, is required by
# /heartbeat (which extends the lease), /release and /done on a claimed row
# (409 claim_generation_mismatch); /done naming a generation on a row with no
# claim is 409 claim_lost, and a claim the fixture marks "gone" answers
# /heartbeat with 409 not_claimed.
import json
import sys
import time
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
        if len(parts) != 5 or parts[1:3] != ["api", "tasks"] or parts[4] not in (
                "edit", "lane", "answer", "claim", "heartbeat", "done", "release"):
            self.reply(404, {"error": "not_found", "message": "no route"})
            return
        data = load()
        row = next((t for t in data["tasks"] if t["id"] == parts[3]), None)
        if row is None:
            self.reply(404, {"error": "not_found", "message": "task not found"})
            return
        body = json.loads(raw or "{}")
        words_needed = {"error": "captain_words_required", "message": "captain_words required"}
        if parts[4] in ("claim", "heartbeat", "release"):
            self.claims(data, row, parts[4], body)
            return
        if parts[4] == "done" and not self.claim_closes(data, row, body):
            return
        if parts[4] == "edit":
            if "owner" in body and row.get("owner") == "arjun" and body["owner"] != "arjun" and not has_words(body):
                self.reply(400, words_needed)
                return
            for key in EDITABLE:
                if key in body:
                    row[key] = body[key]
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
            row.update(lane="done", closed_at="2026-12-10T12:00:00.000Z",
                       proof_json={**(row.get("proof_json") or {}), **proof})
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
            row["lane"] = "active"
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


server = HTTPServer(("127.0.0.1", 0), Handler)
with open(PORT_FILE, "w", encoding="utf-8") as fh:
    fh.write(str(server.server_address[1]))
server.serve_forever()

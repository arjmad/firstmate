#!/usr/bin/env bash
# tests/fm-voice-live.test.sh - the relay's GPT-Live model end, against a stand-in.
#
# Every case runs offline. GPT-Live is a paid service and no test holds a key for
# it, so the model is stood in for at the import boundary bin/fm_voice_live.py
# uses, the websockets client. The stand-in speaks GPT-Live's documented events,
# composes its spoken answers out of the records the relay hands it, and records
# what each session was opened with and sent. Everything else is real: the client,
# the frame format, the relay, the records reader and bin/fm-inbox.sh.
#
# The stand-in is a model of the protocol, not proof of it. It follows what the
# first live call showed (docs/voice-relay.md): zero audio between answers, and
# start_ms and offset_ms on session time.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-voice-live)

# Invented for this fixture. NEVER_TOKEN sits only in finished work and a note
# body, DENY_TOKEN in an open title the deny list names, and LIVE_KEY is the
# stand-in API key the relay must never show anyone.
NEVER_TOKEN=NEVERLEAVESTHISHOST
DENY_TOKEN=DENYMEPLEASE
LIVE_KEY=sk-desktop-only-fake-0123456789
LIVE_MODEL=gpt-live-1.1
REQUEST="take the flaky sign-in test on alpha and open a pull request for it"

# --- the stand-in for GPT-Live ------------------------------------------------

FAKE="$TMP_ROOT/fakews"
mkdir -p "$FAKE/websockets/asyncio"
: > "$FAKE/websockets/__init__.py"
: > "$FAKE/websockets/asyncio/__init__.py"
cat > "$FAKE/websockets/asyncio/client.py" <<'PY'
"""A scripted stand-in for one GPT-Live WebSocket session per connect().

It listens the way a full-duplex model does: speech is any loud audio, and an
utterance ends after half a second of silence. Each utterance takes the next turn
kind from FM_FAKE_SCRIPT, which lives on disk so it survives a reconnect:

  status    hear a status question, answer it from the newest records
  long      the same answer, spoken for FM_FAKE_LONG_SECONDS
  handover  hear FM_FAKE_REQUEST, say it is handing over, delegate to the client,
            and speak what the client's commentary says

A later commentary on a delegation already answered, which is how the first
mate's answer reaches the voice, is spoken when it lands, or refused as one
failed command when FM_FAKE_REFUSE_LATE is set. Whether the live service speaks
it is for the live check, not this stand-in, to show.

Speech arriving while it is answering stops the answer, as GPT-Live yields when
talked over. Between answers it streams all-zero audio chunks at real time, as
the live service was measured to on 2026-12-04. One JSON line per session goes
to FM_FAKE_LOG when it closes.
"""

import asyncio
import base64
import json
import math
import os
import struct
import time

RATE = 24000
CHUNK_S = 0.1
THINK = float(os.environ.get("FM_FAKE_THINK", "0.3"))
REPLY_SECONDS = float(os.environ.get("FM_FAKE_REPLY_SECONDS", "0.4"))
LONG_SECONDS = float(os.environ.get("FM_FAKE_LONG_SECONDS", "4"))
SCRIPT = [s.strip() for s in os.environ.get("FM_FAKE_SCRIPT", "status").split(",")
          if s.strip()]
STATE = os.environ.get("FM_FAKE_STATE", "")
LOG = os.environ.get("FM_FAKE_LOG", "")
REQUEST = os.environ.get("FM_FAKE_REQUEST", "open a pull request for the retry")
# FM_FAKE_START_ERROR sends one error event between session.start and
# session.started. missing_scope is the notice the live service sent on the first
# call (2026-12-04) to a key with Live Write and no Responses Write; the session
# went on. model_not_found stands for a real refusal: the error, then the socket
# closes with no session.started.
START_ERROR = os.environ.get("FM_FAKE_START_ERROR", "")
START_ERRORS = {
    "missing_scope": {
        "type": "invalid_request_error", "code": "missing_scope",
        "message": "History compaction is disabled for this session because the "
                   "API key is missing api.responses.write. The session will "
                   "continue using recent conversation history within its context "
                   "limit. Enable Responses write permission on the API key and "
                   "start a new session to enable history compaction."},
    "model_not_found": {
        "type": "invalid_request_error", "code": "model_not_found",
        "message": "The model does not exist or you do not have access to it.",
        "param": "session.model", "client_event_id": "start"},
    "insufficient_quota": {
        "type": "insufficient_quota", "code": "insufficient_quota",
        "message": "You exceeded your current quota."},
}
# model_not_found closes the socket; insufficient_quota sends session.closed
# and leaves the socket open for the client to close, as the guide's close
# sequence does.
START_REFUSALS = {"model_not_found"}
HEARD = {"status": "how is the fleet doing right now",
         "long": "tell me everything about the fleet", "handover": REQUEST}
SESSIONS = [0]


def _next_kind():
    index = 0
    if STATE:
        try:
            with open(STATE, encoding="utf-8") as handle:
                index = int(handle.read().strip() or "0")
        except (OSError, ValueError):
            index = 0
        with open(STATE, "w", encoding="utf-8") as handle:
            handle.write(str(index + 1))
    return SCRIPT[index % len(SCRIPT)] if SCRIPT else "status"


def _tone(seconds):
    out = bytearray()
    for n in range(int(RATE * seconds)):
        out += struct.pack("<h", int(6000 * math.sin(2 * math.pi * 220 * n / RATE)))
    return bytes(out)


def _records(thinking):
    for text in reversed(thinking):
        if text.startswith("Fleet records") and "{" in text:
            return json.loads(text[text.index("{"):])
    return {}


def _status_sentence(found):
    said = "Right now, {} in flight, {} waiting on you, {} open pull requests.".format(
        found.get("in_flight"), found.get("awaiting_captain"),
        found.get("open_pull_requests"))
    names = [row.get("id") for row in found.get("in_flight_detail", [])][:2]
    if names:
        said += " The ones moving are {}.".format(" and ".join(names))
    return said


class Connection:
    def __init__(self, uri, headers):
        SESSIONS[0] += 1
        self.out = asyncio.Queue()
        self.began = time.monotonic()
        self.speaking = None
        self.in_speech = False
        self.silent = 0
        # Transcript start_ms and delegation offset_ms are on session time, in
        # ms since the connection opened, as measured live, not audio received.
        self.spoke_at = 0.0
        self.closed = False
        self.voicing = False
        self.idle_audio = None
        self.waiting = {}
        self.record = {
            "uri": uri, "authorization": (headers or {}).get("Authorization"),
            "start": None, "thinking": [], "commentary": [], "turns": [],
            "said": [], "interrupted": 0, "audio_bytes_in": 0,
            "audio_bytes_out": 0, "first_message": None,
        }

    # ------------------------------------------------------------ transport

    async def send(self, text):
        event = json.loads(text)
        kind = event.get("type")
        if self.record["first_message"] is None:
            self.record["first_message"] = kind
        if kind == "session.start":
            self.record["start"] = event.get("session")
            if START_ERROR in START_ERRORS:
                await self._emit({"type": "error", "event_id": "event_start_error",
                                  "error": dict(START_ERRORS[START_ERROR])})
            if START_ERROR == "scope_then_expired":
                # The live key's notice, then a close for another reason.
                await self._emit({"type": "error", "event_id": "event_start_error",
                                  "error": dict(START_ERRORS["missing_scope"])})
                self.closed = True
                await self._emit({"type": "session.closed", "reason": "expired",
                                  "usage": {"seconds": 0}})
                return
            if START_ERROR == "insufficient_quota":
                self.closed = True
                await self._emit({"type": "session.closed", "reason": "expired",
                                  "usage": {"seconds": 0}})
                return
            if START_ERROR in START_REFUSALS:
                # A refused start: the service says why, then the socket closes
                # without a session.started.
                await self.out.put(None)
                return
            await self._emit({"type": "session.started", "event_id": "e1",
                              "session": {"id": "sess_fake_%d" % SESSIONS[0],
                                          "expires_at": int(time.time()) + 3600}})
            self.idle_audio = asyncio.get_running_loop().create_task(self._silence())
        elif kind == "session.thinking.append":
            self.record["thinking"].append(event.get("content"))
            await self._emit({"type": "session.thinking.appended",
                              "client_event_id": event.get("event_id")})
        elif kind == "session.commentary.append":
            if os.environ.get("FM_FAKE_REFUSE_LATE") and \
                    event.get("delegation_id") not in self.waiting:
                # A late commentary on a delegation already answered, refused
                # as one failed command, as an error naming the command does.
                await self._emit({"type": "error", "error": {
                    "type": "invalid_request_error", "code": "invalid_value",
                    "message": "the delegation is already complete",
                    "client_event_id": event.get("event_id")}})
                return
            self.record["commentary"].append(
                {"delegation_id": event.get("delegation_id"),
                 "content": event.get("content")})
            waiter = self.waiting.pop(event.get("delegation_id"), None)
            if waiter is not None:
                waiter.set_result(event.get("content"))
            else:
                # A commentary that arrives after the handover was answered is
                # spoken when it lands, as the model would say news it is given.
                self.speaking = asyncio.get_running_loop().create_task(
                    self._say("The first mate says: " + event.get("content", ""),
                              REPLY_SECONDS))
        elif kind == "session.input_audio.append":
            self._hear(base64.b64decode(event.get("audio") or ""))
        elif kind == "session.close":
            await self._close("close_requested")

    async def _emit(self, obj):
        await self.out.put(json.dumps(obj))

    def __aiter__(self):
        return self

    async def __anext__(self):
        item = await self.out.get()
        if item is None:
            raise StopAsyncIteration
        return item

    async def close(self):
        if not self.closed:
            await self._close("close_requested", emit=False)
        else:
            await self.out.put(None)

    async def _close(self, reason, emit=True):
        if self.closed:
            return
        self.closed = True
        if self.speaking is not None:
            self.speaking.cancel()
        if self.idle_audio is not None:
            self.idle_audio.cancel()
        seconds = round(time.monotonic() - self.began, 1)
        if emit:
            await self._emit({"type": "session.closed", "reason": reason,
                              "usage": {"seconds": seconds}})
        await self.out.put(None)
        if LOG:
            with open(LOG, "a", encoding="utf-8") as handle:
                handle.write(json.dumps(self.record) + "\n")

    # ------------------------------------------------------------- listening

    def _clock_ms(self):
        return (time.monotonic() - self.began) * 1000.0

    def _hear(self, pcm):
        self.record["audio_bytes_in"] += len(pcm)
        samples = struct.unpack("<%dh" % (len(pcm) // 2), pcm[: len(pcm) // 2 * 2])
        loud = any(abs(s) > 1000 for s in samples)
        if loud:
            self.silent = 0
            if not self.in_speech:
                self.in_speech = True
                self.spoke_at = self._clock_ms()
                if self.speaking is not None and not self.speaking.done():
                    self.speaking.cancel()
                    self.record["interrupted"] += 1
            return
        if self.in_speech:
            self.silent += len(samples)
            if self.silent >= RATE // 2:
                self.in_speech = False
                self.speaking = asyncio.get_running_loop().create_task(
                    self._answer(_next_kind(), self.spoke_at))

    async def _answer(self, kind, spoke_at):
        self.record["turns"].append(kind)
        await self._emit({"type": "session.input_transcript.delta",
                          "delta": HEARD[kind], "start_ms": int(spoke_at),
                          "end_ms": int(self._clock_ms())})
        await asyncio.sleep(THINK)
        if kind == "handover":
            await self._say("I will hand that to the first mate.", REPLY_SECONDS)
            delegation = "item_fake_%d" % len(self.record["turns"])
            told = asyncio.get_running_loop().create_future()
            self.waiting[delegation] = told
            await self._emit({"type": "session.delegation.created",
                              "offset_ms": int(self._clock_ms()),
                              "delegation": {"id": delegation, "type": "delegation",
                                             "target": "client"}})
            content = await asyncio.wait_for(told, timeout=10)
            await self._say(content.split(" It is not done")[0] + " It is not done.",
                            REPLY_SECONDS)
            return
        seconds = LONG_SECONDS if kind == "long" else REPLY_SECONDS
        await self._say(_status_sentence(_records(self.record["thinking"])), seconds)

    async def _silence(self):
        quiet = base64.b64encode(b"\x00" * int(RATE * 2 * CHUNK_S)).decode()
        while not self.closed:
            await asyncio.sleep(CHUNK_S)
            if not self.voicing and not self.closed:
                await self._emit({"type": "session.output_audio.delta",
                                  "delta": quiet})

    async def _say(self, sentence, seconds):
        self.record["said"].append(sentence)
        await self._emit({"type": "session.output_transcript.delta", "delta": sentence,
                          "start_ms": 0, "end_ms": int(seconds * 1000)})
        tone = _tone(seconds)
        step = int(RATE * 2 * CHUNK_S)
        self.voicing = True
        try:
            for at in range(0, len(tone), step):
                chunk = tone[at:at + step]
                self.record["audio_bytes_out"] += len(chunk)
                await self._emit({"type": "session.output_audio.delta",
                                  "delta": base64.b64encode(chunk).decode()})
                await asyncio.sleep(CHUNK_S)
        finally:
            self.voicing = False


async def connect(uri, additional_headers=None, max_size=None, open_timeout=None):
    del max_size, open_timeout
    if os.environ.get("FM_FAKE_REFUSE_CONNECT"):
        raise OSError("connection refused by the stand-in")
    return Connection(uri, additional_headers)
PY

# The key command the relay is configured with. It prints the key only to a pipe,
# as fleet-api-key --raw does, and counts its own runs.
KEYBIN="$TMP_ROOT/keybin"
mkdir -p "$KEYBIN"
cat > "$KEYBIN/fake-api-key" <<SH
#!/usr/bin/env bash
set -eu
printf 'x\n' >> "$TMP_ROOT/key-reads"
if [ -t 1 ]; then echo "refusing to print a key to a terminal" >&2; exit 2; fi
printf '%s\n' "$LIVE_KEY"
SH
chmod +x "$KEYBIN/fake-api-key"
cat > "$KEYBIN/broken-api-key" <<SH
#!/usr/bin/env bash
printf '%s\n' "$LIVE_KEY"
echo "the vault is locked, key was $LIVE_KEY" >&2
exit 4
SH
chmod +x "$KEYBIN/broken-api-key"

seed_home() {  # <home>
  local home=$1
  mkdir -p "$home/data" "$home/state" "$home/config"
  cat > "$home/data/backlog.md" <<EOF
# Backlog

## In flight
- [ ] alpha-one - Fix the sign-in redirect (repo: alpha) (kind: ship) (priority: 0)
  A note body, which is never assembled: $NEVER_TOKEN and the rate we agreed.
- [ ] beta-two - Decide the storage shape (repo: beta) (kind: captain)
- [ ] gamma-three - Migrate the $DENY_TOKEN account onto the new plan (repo: gamma) (kind: ship)

## Queued
- [ ] delta-four - Add the retry (repo: delta) (kind: ship) (hold-kind: captain)

## Done
- [x] old-six - Shipped the $NEVER_TOKEN integration (repo: alpha) (done 2026-07-01)
EOF
  fm_write_meta "$home/state/alpha-one.meta" kind=ship mode=no-mistakes \
    pr=https://github.com/example/alpha/pull/7
  printf 'working: reading the failing test\n' > "$home/state/alpha-one.status"
  printf 'gpt-live\n' > "$home/config/voice-engine"
  printf '%s\n' "$LIVE_MODEL" > "$home/config/voice-live-model"
  printf '%s\n' "$KEYBIN/fake-api-key" > "$home/config/voice-live-key-command"
  printf 'full\n' > "$home/config/voice-read-scope"
  printf '%s\n' "$DENY_TOKEN" > "$home/config/voice-read-deny"
}

# A spoken clip: loud audio that ends on speech, at the client's 16 kHz.
clip() {  # <path> <seconds>
  python3 - "$1" "$2" <<'PY'
import math, struct, sys
out = bytearray()
for n in range(int(16000 * float(sys.argv[2]))):
    swell = 0.5 + 0.5 * math.sin(2 * math.pi * 2.5 * n / 16000)
    out += struct.pack("<h", int(9000 * (0.3 + 0.7 * swell)
                                 * math.sin(2 * math.pi * 190 * n / 16000)))
open(sys.argv[1], "wb").write(bytes(out))
PY
}

live_env=(PATH="$PATH" HOME="$TMP_ROOT" PYTHONPATH="$FAKE" PYTHONDONTWRITEBYTECODE=1)

# --- whose account, whose model ------------------------------------------------
#
# The model id and the key name somebody's account, so neither has a default. A
# home that chose gpt-live and configured nothing else is told which file to write.

CFG="$TMP_ROOT/config-home"
mkdir -p "$CFG/data" "$CFG/state" "$CFG/config"
printf 'gpt-live\n' > "$CFG/config/voice-engine"
set +e
out=$(env -i "${live_env[@]}" python3 "$ROOT/bin/fm-voice-relay.py" --self-test /dev/null \
  --home "$CFG" 2>&1)
code=$?
set -e
expect_code 2 "$code" "an unconfigured gpt-live home should refuse"
assert_contains "$out" "$CFG/config/voice-live-model" "the refusal should name the model file"

printf '%s\n' "$LIVE_MODEL" > "$CFG/config/voice-live-model"
set +e
out=$(env -i "${live_env[@]}" python3 "$ROOT/bin/fm-voice-relay.py" --self-test /dev/null \
  --home "$CFG" 2>&1)
code=$?
set -e
expect_code 2 "$code" "a gpt-live home with no key command should refuse"
assert_contains "$out" "$CFG/config/voice-live-key-command" \
  "the refusal should name the key command file"

printf 'gpt-lve\n' > "$CFG/config/voice-engine"
set +e
out=$(env -i "${live_env[@]}" python3 "$ROOT/bin/fm-voice-relay.py" --self-test /dev/null \
  --home "$CFG" 2>&1)
code=$?
set -e
expect_code 2 "$code" "a misspelled engine should refuse"
assert_contains "$out" "voice-engine" "the refusal should name the engine file"
pass "the gpt-live end refuses until its model, key command and engine are configured"

# A key command that fails is named by its command and exit status only: its
# stdout is the key, and a helper failing part way can echo the key on stderr.
printf 'gpt-live\n' > "$CFG/config/voice-engine"
printf '%s\n' "$KEYBIN/broken-api-key" > "$CFG/config/voice-live-key-command"
clip "$TMP_ROOT/short.pcm" 1
set +e
out=$(env -i "${live_env[@]}" python3 "$ROOT/bin/fm-voice-relay.py" \
  --self-test "$TMP_ROOT/short.pcm" --home "$CFG" 2>&1)
code=$?
set -e
expect_code 2 "$code" "a failing key command should refuse"
assert_contains "$out" "broken-api-key exited 4" "the refusal should name the command and its status"
assert_not_contains "$out" "$LIVE_KEY" "a failing key command must not echo the key"
pass "a failing key command is named without printing what it printed"

# --- what the session is told ---------------------------------------------------

python3 - "$ROOT/bin" "$TMP_ROOT" "$NEVER_TOKEN" "$DENY_TOKEN" <<'PY' || fail "context and audio"
import array, math, os, struct, sys
sys.path.insert(0, sys.argv[1])
import fm_voice_live as live
import fm_voice_records as records

tmp, never, deny = sys.argv[2:5]


def check(cond, label):
    if not cond:
        sys.exit("context and audio: " + label)


# The captain's 16 kHz capture becomes the session's 24 kHz, three samples for
# every two, with no click where one chunk meets the next.
up = live.Upsampler()
src = b"".join(struct.pack("<h", int(12000 * math.sin(2 * math.pi * 300 * n / 16000)))
               for n in range(16000))
out = b"".join(up.feed(src[at:at + 3201]) for at in range(0, len(src), 3201))
samples = array.array("h")
samples.frombytes(out)
check(abs(len(samples) - 24000) <= 2, "one second became %d samples" % len(samples))
step = max(abs(samples[i + 1] - samples[i]) for i in range(len(samples) - 1))
check(step < 1200, "the resampled tone jumps by %d between samples" % step)

# A big backlog at full scope is cut to fit one thinking append, and cutting it
# only removes: the deny list and the never-read records hold all the way down.
home = os.path.join(tmp, "big-home")
os.makedirs(os.path.join(home, "data"))
os.makedirs(os.path.join(home, "state"))
os.makedirs(os.path.join(home, "config"))
rows = ["# Backlog", "", "## In flight"]
for n in range(40):
    rows.append("- [ ] task-%02d - A long and very descriptive title for open job "
                "number %d in the fleet (repo: r%d) (kind: captain)" % (n, n, n))
rows.append("- [ ] secret-one - Move the %s account (repo: x) (kind: ship)" % deny)
rows += ["", "## Done", "- [x] old - %s shipped (done 2026-07-01)" % never]
open(os.path.join(home, "data", "backlog.md"), "w").write("\n".join(rows) + "\n")
open(os.path.join(home, "config", "voice-read-deny"), "w").write(deny + "\n")
text = live.records_context(home, records.SCOPE_FULL)
check(text.startswith("Fleet records"), "the context has no lead: %r" % text[:40])
check(len(text) <= live.CONTEXT_LIMIT, "the context is %d characters" % len(text))
check(deny not in text and never not in text, "withheld text reached the context")
check('"in_flight":41' in text, "the counts did not survive the cut: %r" % text)

# The instructions carry the trial rule by default and drop it on the switch, and
# the first model version gets its own delegation wording.
check("not confirmed" in live.instructions("gpt-live-1.1", False).lower()
      or "never the captain's word" in live.instructions("gpt-live-1.1", False),
      "the default instructions do not carry the trial rule")
check("never the captain's word" not in live.instructions("gpt-live-1.1", True),
      "the switch did not drop the trial rule")
check("SpawnThinking" in live.instructions("gpt-live-1", False),
      "gpt-live-1 did not get its own delegation wording")
check("Delegate to the backend" in live.instructions("gpt-live-1.1", False),
      "gpt-live-1.1 did not get the documented delegation wording")
PY
pass "the session gets 24 kHz audio and records cut to fit, with withheld text kept out"

# --- which words a handover queues ------------------------------------------------
#
# The delegation event carries no task text, so the relay ties each handover to
# the words the model had heard by the delegation's offset_ms, on the session
# clock the transcript's start_ms uses, one slot per talk key. That clock is
# session time, not audio sent (measured live 2026-12-04), so the keys here are
# pressed on a session clock while no audio flows at all. A question spoken
# over the acknowledgement must not become the request, a delegation that lands
# while the key is still held or before its words are transcribed must still
# queue them, and a handover must not take words spoken after it.

BIND="$TMP_ROOT/bind-home"
seed_home "$BIND"
env -i "${live_env[@]}" python3 - "$ROOT/bin" "$BIND" <<'PY' || fail "handover binding"
import asyncio, sys, time, types
sys.path.insert(0, sys.argv[1])
import fm_voice_live as live
import fm_voice_records as records


def check(cond, label):
    if not cond:
        sys.exit("handover binding: " + label)


class Down:
    def send(self, kind, payload=b""):
        pass

    def send_json(self, kind, obj):
        pass

    def arm_turn(self):
        pass

    def first_audio(self):
        return None


queued = []


refuse_next = []


def fake_queue(text, home, root, request_id):
    if refuse_next:
        refuse_next.pop()
        time.sleep(0.3)
        raise records.RecordError("the inbox lock timed out")
    queued.append(text)
    return {"note_id": "n%d" % len(queued)}


records.queue_request = fake_queue
live.HANDOVER_WAIT_S = 0.6


async def main():
    options = types.SimpleNamespace(verbose=False, home=sys.argv[2], scope=None,
                                    reply_quiet_ms=900)
    session = live.LiveSession(options, Down(), None)
    # The session clock, in seconds since the session opened, moved by key().
    now = [0.0]
    live.time = types.SimpleNamespace(monotonic=lambda: now[0])
    session.opened_at = 0.0

    async def no_send(obj):
        pass

    session._send = no_send

    def hear(words, start):
        session._handle({"type": "session.input_transcript.delta", "delta": words,
                         "start_ms": start, "end_ms": start + 800})

    def delegate(name, offset):
        session._handle({"type": "session.delegation.created", "offset_ms": offset,
                         "delegation": {"id": name, "target": "client"}})

    async def key(at_ms):
        now[0] = at_ms / 1000.0
        await session.talk_start()

    # The captain asks for work, and talks over the acknowledgement with a status
    # question before the delegation lands.
    await key(0)
    hear("file the expense report", 100)
    await session.talk_end()
    await key(2000)
    hear("what is in flight", 2100)
    delegate("d1", 1500)
    await asyncio.sleep(0.9)
    check(queued == ["file the expense report"], "the first handover queued %r" % queued)

    # A later request carries the status question only as earlier context.
    await session.talk_end()
    await key(5000)
    hear("now book the courier", 5100)
    await session.talk_end()
    delegate("d2", 6000)
    await asyncio.sleep(0.9)
    check(len(queued) == 2 and queued[1].startswith("now book the courier"),
          "the second handover queued %r" % queued)
    check("Earlier in the call: what is in flight" in queued[1],
          "the second handover lost its context: %r" % queued[1])
    check("expense" not in queued[1], "the first request leaked: %r" % queued[1])

    # A delegation that lands while the key is still held, before its words are
    # transcribed, still queues them, whole, including words said under that key
    # after the model delegated: not the earlier question no note took, which
    # only gives context, nor the next key press's words.
    await key(7000)
    hear("is the build green", 7100)
    await session.talk_end()
    await key(8000)
    delegate("d3", 8900)
    await asyncio.sleep(0.5)
    hear("send the invoice", 8100)
    hear(" and then wait", 9000)
    await session.talk_end()
    await key(9400)
    hear("and what about the tests", 9500)
    await asyncio.sleep(0.8)
    check(queued[2:] == ["send the invoice and then wait\n"
                         "Earlier in the call: is the build green"],
          "the held-key handover queued %r" % queued[2:])

    # A delegation whose words never arrive queues nothing rather than a guess.
    await session.talk_end()
    await key(11000)
    delegate("d4", 11500)
    await asyncio.sleep(0.9)
    check(len(queued) == 3, "a wordless handover queued %r" % queued[3:])

    # Two delegations for the same words queue one note.
    await session.talk_end()
    await key(13000)
    hear("restart the queue", 13100)
    await session.talk_end()
    delegate("d5", 14000)
    delegate("d6", 14100)
    await asyncio.sleep(0.9)
    check(len(queued) == 4 and queued[3].startswith("restart the queue"),
          "a doubled handover queued %r" % queued[3:])

    # A delegation with no offset cannot be tied to a talk key, so it queues
    # nothing and the model is told to ask for a repeat.
    told = []

    async def keep(obj):
        if obj.get("type") == "session.commentary.append":
            told.append(obj["content"])

    session._send = keep
    await key(15000)
    hear("archive the logs", 15100)
    await session.talk_end()
    await key(16000)
    hear("is it raining", 16100)
    session._handle({"type": "session.delegation.created",
                     "delegation": {"id": "d7", "target": "client"}})
    await asyncio.sleep(0.9)
    check(len(queued) == 4, "an untimed delegation queued %r" % queued[4:])
    check(told and "say it again" in told[-1], "no repeat asked for: %r" % told)

    # Once a transcript arrives with no start_ms, no later handover is guessed.
    await session.talk_end()
    await key(18000)
    session._handle({"type": "session.input_transcript.delta",
                     "delta": "delete the old branch"})
    await session.talk_end()
    delegate("d8", 18900)
    await asyncio.sleep(0.9)
    check(len(queued) == 4, "an untimed transcript queued %r" % queued[4:])
    check("say it again" in told[-1], "no repeat asked for: %r" % told)

    # A second delegation for words whose first write failed is never told they
    # were queued: it waits for that write, then queues them itself.
    session.untimed = False
    del told[:]
    refuse_next.append(True)
    await key(20000)
    hear("rotate the backups", 20100)
    await session.talk_end()
    delegate("d9", 20900)
    delegate("d10", 21000)
    await asyncio.sleep(1.5)
    check(len(queued) == 5 and queued[4].startswith("rotate the backups"),
          "the retried handover queued %r" % queued[4:])
    check(not any("already handed" in t for t in told),
          "a failed write was reported as queued: %r" % told)
    check(any("refused" in t for t in told) and any("Queued for" in t for t in told),
          "the two handovers said %r" % told)

    # The service floors start_ms to a 200 ms grid, so the first word under a
    # key can be stamped just before the key went down: live, " This" came at
    # 18400 ms under a key pressed at 18454 ms. It is still that key's word.
    await key(23000)
    hear("is anything waiting", 23100)
    await session.talk_end()
    await key(26054)
    hear("This", 26000)
    hear(" is a voice test, queue a note", 26200)
    await session.talk_end()
    delegate("d11", 28000)
    await asyncio.sleep(0.9)
    check(len(queued) == 6 and queued[5].startswith("This is a voice test"),
          "a word stamped on the grid before its key queued %r" % queued[5:])

    # The slack is for a word stamped between keys, never for one stamped
    # while the earlier key was still held: a quick second press must not take
    # the end of the first request.
    await key(30000)
    hear("archive the logs", 30100)
    hear(" after Friday", 30800)
    now[0] = 30.9
    await session.talk_end()
    await key(31000)
    hear("is it raining", 31100)
    await session.talk_end()
    delegate("d12", 30950)
    await asyncio.sleep(0.9)
    check(len(queued) == 7 and queued[6].startswith("archive the logs after Friday"),
          "a quick second key took the end of the request: %r" % queued[6:])


asyncio.run(main())
PY
pass "a handover queues the words the model heard, not words spoken over it"

# --- the trial rule ---------------------------------------------------------------
#
# Speech never counts as the captain's word on an ask-first item, so every spoken
# note says it was spoken and not confirmed. One switch turns that clause off, and
# a typo in it refuses rather than loosening the rule.

RULE="$TMP_ROOT/rule-home"
seed_home "$RULE"
python3 "$ROOT/bin/fm_voice_records.py" queue "buy the new label printer" --home "$RULE" \
  >/dev/null || fail "the default handover failed"
note=$(find "$RULE/state/inbox" -maxdepth 1 -name '*.note' | head -1)
# The words follow a short mark on the first line, because fm-inbox summarises a
# note by its first 100 characters and that summary must tell notes apart.
assert_grep '[voice: spoken, not confirmed] buy the new label printer' "$note" \
  "a spoken note should be marked not confirmed, ahead of the captain's words"
rm -f "$note"
printf 'yes\n' > "$RULE/config/voice-spoken-confirms"
python3 "$ROOT/bin/fm_voice_records.py" queue "buy the new label printer" --home "$RULE" \
  >/dev/null || fail "the switched handover failed"
note=$(find "$RULE/state/inbox" -maxdepth 1 -name '*.note' | head -1)
assert_grep '[voice: spoken] buy the new label printer' "$note" \
  "a switched note should still say it was spoken"
assert_no_grep 'not confirmed' "$note" "the switch should drop the not-confirmed clause"
printf 'maybe\n' > "$RULE/config/voice-spoken-confirms"
set +e
out=$(python3 "$ROOT/bin/fm_voice_records.py" queue "anything" --home "$RULE" 2>&1)
code=$?
set -e
expect_code 2 "$code" "a misspelled switch should refuse"
assert_contains "$out" "voice-spoken-confirms" "the refusal should name the switch file"
pass "spoken notes are marked not confirmed, behind one switch that refuses a typo"

# --- the whole conversation -------------------------------------------------------
#
# What the captain experiences, in one session held open across three turns:
#   1. a question whose long answer comes from the records,
#   2. a second question spoken while that answer is still playing, which
#      interrupts it and is answered from the records,
#   3. a request for real work, which lands as a note in firstmate's inbox, and
#      which the voice says is queued and not done,
#   4. a second request, whose note carries only its own words.
# The client reaches the relay through a stand-in ssh whose desktop side holds the
# key command, and the laptop side holds no key at all.

E2E="$TMP_ROOT/e2e"
mkdir -p "$E2E/bin" "$E2E/laptop" "$E2E/laptop-home"
seed_home "$E2E/home"
cp "$ROOT/bin/fm-voice-client.py" "$ROOT/bin/fm_voice_frame.py" "$E2E/laptop/"
clip "$E2E/q1.pcm" 1.5
clip "$E2E/q2.pcm" 1.2
clip "$E2E/q3.pcm" 1.5
clip "$E2E/q4.pcm" 1.2
printf '0\n' > "$E2E/turn-counter"
: > "$E2E/model-sessions.jsonl"
rm -f "$TMP_ROOT/key-reads"

cat > "$E2E/bin/desktop.env" <<EOF
PATH=$PATH
HOME=$E2E/desktop-home
PYTHONPATH=$FAKE
PYTHONDONTWRITEBYTECODE=1
FM_HOME=$E2E/home
FM_FAKE_STATE=$E2E/turn-counter
FM_FAKE_LOG=$E2E/model-sessions.jsonl
FM_FAKE_SCRIPT=long,status,handover,handover
FM_FAKE_REQUEST=$REQUEST
EOF
cat > "$E2E/bin/ssh" <<'SH'
#!/usr/bin/env bash
set -eu
DIR="$(cd "$(dirname "$0")" && pwd)"
if [ "${1:-}" = "-T" ]; then shift; fi
shift
desktop_env=()
while IFS= read -r line; do desktop_env+=("$line"); done < "$DIR/desktop.env"
exec env -i "${desktop_env[@]}" "$@"
SH
chmod +x "$E2E/bin/ssh"

# --interrupt-after cuts every reply but the last that would still be playing at
# 1.5 s. Only the 4 s answer is that long: a handover turn's two short sentences
# hold 0.8 s of audio, however soon the note is queued between them.
set +e
env -i PATH="$E2E/bin:$PATH" HOME="$E2E/laptop-home" PYTHONDONTWRITEBYTECODE=1 \
  python3 "$E2E/laptop/fm-voice-client.py" \
    --host desktop.example \
    --relay "$ROOT/bin/fm-voice-relay.py" --relay-python python3 \
    --relay-arg=--reply-quiet-ms=500 \
    --in-file "$E2E/q1.pcm" --in-file "$E2E/q2.pcm" --in-file "$E2E/q3.pcm" \
    --in-file "$E2E/q4.pcm" \
    --out-file "$E2E/reply.pcm" --interrupt-after 1.5 \
    --runs 4 > "$E2E/runs.jsonl" 2> "$E2E/session.log"
e2e_code=$?
set -e
[ "$e2e_code" = 0 ] || {
  cat "$E2E/session.log" >&2
  fail "the GPT-Live conversation exited $e2e_code"
}

independent=$(python3 "$ROOT/bin/fm_voice_records.py" status --home "$E2E/home" \
  --scope full) || fail "independent status read failed"
printf '%s' "$independent" > "$E2E/independent.json"

python3 - "$E2E" "$LIVE_KEY" "$LIVE_MODEL" "$REQUEST" "$NEVER_TOKEN" "$DENY_TOKEN" \
  "$TMP_ROOT/key-reads" <<'PY' || { cat "$E2E/session.log" "$E2E/runs.jsonl" >&2; fail "the conversation did not hold"; }
import json, os, sys

root, key, model, request, never, deny, key_reads = sys.argv[1:8]


def check(cond, label):
    if not cond:
        sys.exit("conversation: " + label)


def read(name):
    with open(os.path.join(root, name), encoding="utf-8") as handle:
        return [json.loads(line) for line in handle if line.strip()]


runs = read("runs.jsonl")
sessions = read("model-sessions.jsonl")
records = json.load(open(os.path.join(root, "independent.json"), encoding="utf-8"))
transcript = open(os.path.join(root, "session.log"), encoding="utf-8").read()

# ONE session for the whole conversation. That is what lets a reply be talked
# over, and what Nova Sonic's per-turn reconnect gives up.
check(len(runs) == 4, "expected four turn records, got %d" % len(runs))
check(len(sessions) == 1, "expected one held session, got %d" % len(sessions))
session = sessions[0]
check(session["turns"] == ["long", "status", "handover", "handover"],
      "the model heard %r" % session["turns"])

# Whose account and which model: the home's configuration, the documented
# endpoint, the key only the desktop side holds, read once.
check(session["uri"] == "wss://api.openai.com/v1/live/sessions",
      "the session opened at %r" % session["uri"])
check(session["authorization"] == "Bearer " + key, "the session was not opened with the key")
check(session["first_message"] == "session.start",
      "the first message was %r" % session["first_message"])
start = session["start"]
check(start["model"] == model, "the model was %r" % start["model"])
check(start["audio"]["format"] == {"type": "audio/pcm", "rate": 24000},
      "the audio format was %r" % start["audio"])
check(start["delegation"] == {"type": "client"}, "delegation was %r" % start["delegation"])
check("never the captain's word" in start["instructions"],
      "the instructions do not carry the trial rule")
check(len(open(key_reads).read().split()) == 1, "the key command did not run exactly once")
for name in ("runs.jsonl", "session.log"):
    check(key not in open(os.path.join(root, name)).read(), "the key reached %s" % name)

# Turn 1: answered from the records, then talked over. The model stopped, and
# the captain heard less than the long answer it was giving.
first = runs[0]
check(first["answered"] and first["interrupted_by_captain"],
      "turn 1 was not answered then interrupted: %r" % first)
check(first["reply_audio_seconds"] < 2.5,
      "turn 1 played %.2fs of a 4s answer it was talked over in"
      % first["reply_audio_seconds"])
check(session["interrupted"] == 1, "the model was interrupted %d times" % session["interrupted"])

# Turn 2: the interrupting question, answered from the records. Every figure the
# voice said is the reader's own, checked against a separate read.
second = runs[1]
check(second["answered"] and not second["interrupted_by_captain"],
      "turn 2 was not answered: %r" % second)
said = " ".join(session["said"])
check("{} in flight".format(records["in_flight"]) in said, "no in-flight count in %r" % said)
check("{} waiting on you".format(records["awaiting_captain"]) in said,
      "no waiting count in %r" % said)
check(records["in_flight_detail"][0]["id"] in said, "no open work named in %r" % said)
told = " ".join(session["thinking"])
check(never not in told and deny not in told, "withheld text reached the model")
check(len(session["thinking"]) >= 4,
      "the records were not refreshed at each talk key: %d appends" % len(session["thinking"]))

# Turn 3: real work becomes a note in firstmate's inbox, through fm-inbox with a
# request id, marked as spoken and not confirmed, and the voice says the note id
# it was given and that the work is not done.
third = runs[2]
note_id = third["queued_note"]
check(bool(note_id), "the client was not told of a queued note: %r" % third)
note_path = os.path.join(root, "home", "state", "inbox", note_id + ".note")
check(os.path.exists(note_path), "no note at %s" % note_path)
note = open(note_path, encoding="utf-8").read()
check("request_id=voice:item_fake_3" in note, "the note has no voice request id: %r" % note)
check("[voice: spoken, not confirmed] " + request in note,
      "the note is not marked ahead of the words: %r" % note)
check(request in note, "the note does not carry the captain's words: %r" % note)
check("Earlier in the call: tell me everything" in note,
      "the first request lost the question before it: %r" % note)
check(len(session["commentary"]) == 2, "commentary was %r" % session["commentary"])
told = session["commentary"][0]
check(told["delegation_id"] == "item_fake_3", "commentary went to %r" % told["delegation_id"])
check(note_id in told["content"] and "not done" in told["content"],
      "the commentary did not carry the note id and 'not done': %r" % told["content"])
check(any(note_id in line for line in session["said"]),
      "the voice never said the note id: %r" % session["said"])
check("handed to the first mate" in transcript, "the captain was not told it was handed over")
wakes = open(os.path.join(root, "home", "state", ".wake-queue")).read().count("inbox:")
check(wakes == 2, "two handovers appended %d wakes" % wakes)

# Turn 4: a second request. Its note carries its own words and nothing from the
# first request, which was already handed over.
fourth = runs[3]
check(fourth["queued_note"] and fourth["queued_note"] != note_id,
      "turn 4 queued %r" % fourth["queued_note"])
again = open(os.path.join(root, "home", "state", "inbox",
                          fourth["queued_note"] + ".note"), encoding="utf-8").read()
check("request_id=voice:item_fake_4" in again, "the second note: %r" % again)
check("Earlier in the call" not in again,
      "the first request leaked into the second note: %r" % again)

# The relay streamed audio the whole time, silence between key presses, so the
# model's clock kept running; and the ledger holds the session's seconds.
check(session["audio_bytes_in"] > 3 * 48000,
      "the uplink carried only %d bytes" % session["audio_bytes_in"])
ledger = [json.loads(l) for l in open(os.path.join(root, "home", "state",
                                                   "voice-live-usage.jsonl"))]
check(len(ledger) == 1 and ledger[0]["seconds"] > 0 and ledger[0]["model"] == model,
      "the usage ledger is %r" % ledger)
check(ledger[0]["seconds_from"] == "server", "the ledger used %r" % ledger[0]["seconds_from"])
for alarming in ("connection lost", "stopped without being asked", "no reply within",
                 "could not handle"):
    check(alarming not in transcript, "a clean conversation said %r" % alarming)
check(all(run["relay_error"] is None for run in runs), "a turn recorded an error")
PY
pass "one held session: answered from records, interrupted mid-answer, real work queued"

# --- the keyboard path the captain uses ---------------------------------------------
#
# The case above drives turns from files. At the desk the turns come from the
# Enter key, read on its own thread, and the reply plays through the speaker. This
# drives that path with typed lines on stdin and a stand-in sounddevice that opens
# no real device: Enter, speak, Enter; Enter again while the long answer plays,
# which interrupts it; speak, Enter; then q at once, before the answer's first
# audio, which lets that answer play and then ends the session cleanly.

KEYS="$TMP_ROOT/keys"
mkdir -p "$KEYS/sd"
seed_home "$KEYS/home"
printf '0\n' > "$KEYS/turn-counter"
: > "$KEYS/model-sessions.jsonl"
cat > "$KEYS/sd/sounddevice.py" <<'PY'
"""A stand-in for sounddevice that opens no device.

The output stream drains the client's buffer at real time and counts the audible
samples it was handed; the input stream delivers loud audio at real time.
"""
import json, math, os, struct, threading, time

LOG = os.environ.get("FM_FAKE_SD_LOG", "")


class _Stream:
    def __init__(self, samplerate, channels, dtype, blocksize, device, latency,
                 callback):
        del channels, dtype, device, latency
        self.rate, self.blocksize, self.callback = samplerate, blocksize, callback
        self.latency = 0.01
        self.running = False

    def start(self):
        self.running = True
        threading.Thread(target=self._loop, daemon=True).start()

    def stop(self):
        self.running = False

    def close(self):
        pass


class RawOutputStream(_Stream):
    audible = 0

    def _loop(self):
        while self.running:
            block = bytearray(self.blocksize * 2)
            self.callback(block, self.blocksize, None, None)
            samples = struct.unpack("<%dh" % self.blocksize, bytes(block))
            RawOutputStream.audible += sum(1 for v in samples if v)
            time.sleep(self.blocksize / float(self.rate))

    def stop(self):
        self.running = False
        if LOG:
            with open(LOG, "w") as handle:
                json.dump({"audible_samples": RawOutputStream.audible, "rate": self.rate},
                          handle)


class RawInputStream(_Stream):
    def _loop(self):
        loud = b"".join(struct.pack("<h", int(9000 * math.sin(2 * math.pi * 190 * n / 16000)))
                        for n in range(self.blocksize))
        while self.running:
            self.callback(loud, self.blocksize, None, None)
            time.sleep(self.blocksize / float(self.rate))
PY

set +e
{ sleep 1; echo; sleep 1.5; echo; sleep 2; echo; sleep 1.2; echo; sleep 0.1; echo q; } | \
  env -i "${live_env[@]}" PYTHONPATH="$FAKE:$KEYS/sd" FM_HOME="$KEYS/home" \
    FM_FAKE_STATE="$KEYS/turn-counter" FM_FAKE_LOG="$KEYS/model-sessions.jsonl" \
    FM_FAKE_SCRIPT=long,status FM_FAKE_SD_LOG="$KEYS/speaker.json" \
    python3 "$ROOT/bin/fm-voice-client.py" --local \
      --relay "$ROOT/bin/fm-voice-relay.py" --relay-python python3 \
      --relay-arg=--reply-quiet-ms=500 --runs 0 \
      > "$KEYS/runs.jsonl" 2> "$KEYS/session.log"
keys_code=$?
set -e
[ "$keys_code" = 0 ] || { cat "$KEYS/session.log" >&2; fail "the keyboard session exited $keys_code"; }
python3 - "$KEYS" <<'PY' || { cat "$KEYS/session.log" >&2; fail "the keyboard path did not hold"; }
import json, os, sys

root = sys.argv[1]


def check(cond, label):
    if not cond:
        sys.exit("keyboard: " + label)


runs = [json.loads(l) for l in open(os.path.join(root, "runs.jsonl")) if l.strip()]
sessions = [json.loads(l) for l in open(os.path.join(root, "model-sessions.jsonl"))
            if l.strip()]
speaker = json.load(open(os.path.join(root, "speaker.json")))
log = open(os.path.join(root, "session.log")).read()
check(len(runs) == 2, "expected two turns before q, got %d" % len(runs))
check(runs[0]["interrupted_by_captain"] and runs[0]["answered"],
      "the Enter key did not interrupt the first answer: %r" % runs[0])
check(runs[1]["answered"] and not runs[1]["interrupted_by_captain"]
      and runs[1]["reply_audio_seconds"] > 0,
      "the second question, with q typed behind it, was not answered: %r" % runs[1])
check(len(sessions) == 1 and sessions[0]["interrupted"] == 1,
      "the model was not interrupted in one session: %r" % sessions)
check(speaker["audible_samples"] < 3.0 * speaker["rate"],
      "the speaker played %d samples of a 4.4s reply it was talked over in"
      % speaker["audible_samples"])
check("press Enter while it is talking to interrupt it" in log, "no barge-in hint")
check("client: stopping." in log, "q did not stop the session")
PY
pass "at the desk, Enter interrupts a reply and q ends the session cleanly"

# --- an idle session closes, and the next talk key opens a new one ----------------
#
# GPT-Live bills every second a session is open, talking or not, so a quiet relay
# must not hold one. The close costs the turn nothing: the next talk key builds a
# fresh session the same way a failed one is replaced.

#
# Every session here opens with the missing_scope notice, as each live one does,
# and the relay reports it once, not once per session.

IDLE="$TMP_ROOT/idle"
seed_home "$IDLE/home"
: > "$IDLE/model-sessions.jsonl"
env -i "${live_env[@]}" FM_FAKE_LOG="$IDLE/model-sessions.jsonl" \
  FM_FAKE_START_ERROR=missing_scope \
  python3 - "$ROOT/bin" "$IDLE/home" 2> "$IDLE/stderr" <<'PY' \
  || fail "idle close: $(cat "$IDLE/stderr")"
import asyncio, importlib.util, pathlib, sys
sys.path.insert(0, sys.argv[1])
spec = importlib.util.spec_from_file_location(
    "relay", str(pathlib.Path(sys.argv[1]) / "fm-voice-relay.py"))
relay = importlib.util.module_from_spec(spec)
spec.loader.exec_module(relay)
import fm_voice_frame as frame


def check(cond, label):
    if not cond:
        sys.exit("idle close: " + label)


class Down:
    def __init__(self):
        self.notices = []

    def send(self, kind, payload=b""):
        pass

    def send_json(self, kind, obj):
        if kind == frame.NOTICE:
            self.notices.append(obj)

    def arm_turn(self):
        pass

    def first_audio(self):
        return None


async def main():
    options = relay.resolve_settings(relay.parse_args(
        ["--serve", "--home", sys.argv[2], "--idle-close", "0.6"]))
    down = Down()
    session = relay.new_session(options, down)
    await session.start()
    await asyncio.sleep(1.5)
    check(session.ended.is_set(), "the idle session is still open")
    check([n["event"] for n in down.notices] == ["model-error", "idle-closed"],
          "notices were %r" % down.notices)
    fresh, serving = await relay.handle_uplink_frame(
        frame.TALK_START, b"", session, options, down)
    check(serving and fresh is not session, "the next talk key did not open a new session")
    check(not fresh.ended.is_set(), "the new session is not open")
    await fresh.close()
    check([n["event"] for n in down.notices].count("model-error") == 1,
          "the renewed session repeated the notice: %r" % down.notices)


asyncio.run(main())
PY
sessions=$(wc -l < "$IDLE/model-sessions.jsonl" | tr -d '[:space:]')
[ "$sessions" = 2 ] || fail "idle close: expected two sessions, found $sessions"
rows=$(wc -l < "$IDLE/home/state/voice-live-usage.jsonl" | tr -d '[:space:]')
[ "$rows" = 2 ] || fail "idle close: expected two ledger rows, found $rows"
notices=$(grep -c "missing_scope" "$IDLE/stderr" || true)
[ "$notices" = 1 ] || fail "idle close: the notice was logged $notices times: $(cat "$IDLE/stderr")"
pass "an idle session closes and the next talk key opens a fresh one, with a notice told once"

# --- the minute budget ------------------------------------------------------------

BUDGET="$TMP_ROOT/budget"
seed_home "$BUDGET/home"
printf '5\n' > "$BUDGET/home/config/voice-live-max-minutes"
printf '{"seconds": 301, "model": "gpt-live-1.1"}\n' > "$BUDGET/home/state/voice-live-usage.jsonl"
: > "$BUDGET/model-sessions.jsonl"
set +e
out=$(env -i "${live_env[@]}" FM_FAKE_LOG="$BUDGET/model-sessions.jsonl" \
  python3 "$ROOT/bin/fm-voice-relay.py" --self-test "$TMP_ROOT/short.pcm" \
  --home "$BUDGET/home" 2>&1)
code=$?
set -e
expect_code 2 "$code" "a spent budget should refuse"
assert_contains "$out" "budget is spent" "the refusal should say the budget is spent"
[ ! -s "$BUDGET/model-sessions.jsonl" ] || fail "a spent budget still opened a session"
pass "a spent minute budget refuses before a session is opened"

# --- the desktop's own check ------------------------------------------------------
#
# --self-test is the one command the first live call runs, so its record carries
# the order of every non-audio event the service sent.

SELF="$TMP_ROOT/self"
seed_home "$SELF/home"
printf '0\n' > "$SELF/turn-counter"
out=$(env -i "${live_env[@]}" FM_FAKE_STATE="$SELF/turn-counter" \
  FM_FAKE_SCRIPT=status FM_FAKE_LOG="$SELF/model-sessions.jsonl" \
  python3 "$ROOT/bin/fm-voice-relay.py" --self-test "$TMP_ROOT/short.pcm" \
  --home "$SELF/home" --reply-quiet-ms 400) || fail "the gpt-live self-test failed: $out"
python3 - "$out" "$LIVE_KEY" <<'PY' || fail "self-test record"
import json, sys
record = json.loads(sys.argv[1])
key = sys.argv[2]
assert record["engine"] == "gpt-live", record
assert record["answered"] is True, record
assert record["first_audio_s"] is not None and record["first_audio_s"] > 0, record
# The stand-in streams zeros between answers, as the live service does, and
# none of that is reply: the reply ends on its own quiet, not the turn timeout,
# and only the spoken answer counts as reply audio.
assert record["timed_out"] is False and record["reply_end_s"] is not None, record
assert record["reply_audio_seconds"] <= 0.6, record
assert "in flight" in record["said"], record
events = [e["event"] for e in record["events"]]
assert events[0] == "session.started", events
assert "session.closed" in events, events
assert record["session_seconds"] > 0, record
assert key not in sys.argv[1]
PY
pass "the gpt-live self-test answers and records the order of the service's events"

# --- an error that does not end the session ----------------------------------------
#
# GPT-Live sends `error` for a rejected command or a notice, and a session ends
# only with session.closed or the socket closing. The first live call got this
# notice before session.started, from a key with Live Write and no Responses
# Write, and the relay took it for a refusal. A notice is logged once, without the
# key, and the session goes on; a start the service really refuses still exits 2
# and names why.

NOTICE="$TMP_ROOT/notice"
seed_home "$NOTICE/home"
set +e
out=$(env -i "${live_env[@]}" FM_FAKE_START_ERROR=missing_scope FM_FAKE_SCRIPT=status \
  python3 "$ROOT/bin/fm-voice-relay.py" --self-test "$TMP_ROOT/short.pcm" \
  --home "$NOTICE/home" --reply-quiet-ms 400 2> "$NOTICE/stderr")
code=$?
set -e
expect_code 0 "$code" "a start notice should not refuse the session: $(cat "$NOTICE/stderr")"
python3 - "$out" "$LIVE_KEY" <<'PY' || fail "start notice record"
import json, sys
record = json.loads(sys.argv[1])
assert record["answered"] is True, record
assert record["relay_error"] is None, record
events = [e["event"] for e in record["events"]]
assert events[:2] == ["error", "session.started"], events
errors = [e for e in record["events"] if e["event"] == "error"]
assert errors[0].get("code") == "missing_scope", errors
assert [n["event"] for n in record["notices"]] == ["model-error"], record["notices"]
assert sys.argv[2] not in sys.argv[1]
PY
logged=$(grep -c "missing_scope" "$NOTICE/stderr" || true)
[ "$logged" = 1 ] || fail "the start notice was logged $logged times: $(cat "$NOTICE/stderr")"
assert_not_contains "$(cat "$NOTICE/stderr")" "$LIVE_KEY" "the notice log must not carry the key"
assert_not_contains "$(cat "$NOTICE/stderr")" "refused" "a notice is not a refusal"

set +e
out=$(env -i "${live_env[@]}" FM_FAKE_START_ERROR=model_not_found \
  python3 "$ROOT/bin/fm-voice-relay.py" --self-test "$TMP_ROOT/short.pcm" \
  --home "$NOTICE/home" 2>&1)
code=$?
set -e
expect_code 2 "$code" "a refused start should exit 2"
assert_contains "$out" "GPT-Live refused the session: the connection closed before session.started" \
  "the refusal should lead with why the start ended"
assert_contains "$out" "model_not_found" "the refusal should name the service's error"
assert_not_contains "$out" "$LIVE_KEY" "a refusal must not carry the key"

# A refusal that ends with session.closed and leaves the socket open is over at
# once: the relay closes the socket rather than asking a closed session to close.
began=$(date +%s)
set +e
out=$(env -i "${live_env[@]}" FM_FAKE_START_ERROR=insufficient_quota \
  python3 "$ROOT/bin/fm-voice-relay.py" --self-test "$TMP_ROOT/short.pcm" \
  --home "$NOTICE/home" 2>&1)
code=$?
set -e
took=$(( $(date +%s) - began ))
expect_code 2 "$code" "a start closed by the service should exit 2"
assert_contains "$out" "GPT-Live refused the session: the session closed (expired)" \
  "the refusal should lead with why the start ended"
assert_contains "$out" "insufficient_quota" "the refusal should name the service's error"
[ "$took" -le 3 ] || fail "a start closed by the service took ${took}s to refuse"

# Every live session opens with the missing_scope notice, so a start that then
# ends for another reason must lead with that reason, not with the notice.
set +e
out=$(env -i "${live_env[@]}" FM_FAKE_START_ERROR=scope_then_expired \
  python3 "$ROOT/bin/fm-voice-relay.py" --self-test "$TMP_ROOT/short.pcm" \
  --home "$NOTICE/home" 2>&1)
code=$?
set -e
expect_code 2 "$code" "a start closed after the notice should exit 2"
assert_contains "$out" "GPT-Live refused the session: the session closed (expired)" \
  "a start closed after the notice should lead with its close reason"

# Once per relay is for notices, the errors that answer no command. An error
# that answers a command is reported every time that command fails.
env -i "${live_env[@]}" python3 - "$ROOT/bin" "$NOTICE/home" <<'PY' || fail "error reporting"
import sys, types
sys.path.insert(0, sys.argv[1])
import fm_voice_frame as frame
import fm_voice_live as live


class Down:
    def __init__(self):
        self.notices = []

    def send_json(self, kind, obj):
        if kind == frame.NOTICE:
            self.notices.append(obj["event"])


down = Down()
options = types.SimpleNamespace(verbose=False, home=sys.argv[2], scope=None,
                                reply_quiet_ms=900)
session = live.LiveSession(options, down, None)
refused = {"type": "error", "error": {"code": "invalid_value", "message": "too long",
                                      "client_event_id": "mute-1"}}
notice = {"type": "error", "error": {"code": "missing_scope", "message": "no compaction"}}
for event in (refused, refused, notice, notice):
    session._handle(event)
if down.notices != ["model-error"] * 3:
    sys.exit("error reporting: notices were %r" % down.notices)
PY
pass "an error notice before session.started is logged once and the session goes on"

# --- the first mate's answer, in the same call ---------------------------------------
#
# A spoken request is queued as an fm-inbox note with request id
# voice:<delegation id>. When the first mate answers that note with
# `fm-inbox.sh reply`, the relay finds the answer in `fm-inbox.sh receipts` and
# passes it to the voice on the same delegation id, so it is said in the same
# call. Waiting for it must not hold an idle session open or open a new one, and
# the client's line is the record whether or not the voice said it. The inbox
# here is the real bin/fm-inbox.sh in a scratch home; the first mate is this test.

ANSWER="the sign-in test is fixed in alpha pull request seven"
ANSWER_TWO="the retry is queued behind the storage decision"
clip "$TMP_ROOT/ask.pcm" 1.2
cat > "$TMP_ROOT/answer-case.py" <<'PY'
import asyncio, importlib.util, json, os, pathlib, subprocess, sys, time

bindir, home, case, clip_path, answer, answer_two, deny = sys.argv[1:8]
sys.path.insert(0, bindir)
spec = importlib.util.spec_from_file_location(
    "relay", str(pathlib.Path(bindir) / "fm-voice-relay.py"))
relay = importlib.util.module_from_spec(spec)
spec.loader.exec_module(relay)
import fm_voice_frame as frame
import fm_voice_live as live
import fm_voice_records as records

live.HANDOVER_WAIT_S = 0.3
PCM = open(clip_path, "rb").read()
reads = [0]
real_read = records.read_answers


def counted(*args, **kwargs):
    reads[0] += 1
    return real_read(*args, **kwargs)


records.read_answers = counted


def check(cond, label):
    if not cond:
        sys.exit("answer %s: %s; notices %r" % (case, label, down.notices))


class Down:
    def __init__(self):
        self.notices = []
        self.audio = 0

    def send(self, kind, payload=b""):
        if kind == frame.AUDIO:
            self.audio += len(payload)

    def send_json(self, kind, obj):
        if kind == frame.NOTICE:
            self.notices.append(dict(obj, _at=time.monotonic()))

    def arm_turn(self):
        pass

    def first_audio(self):
        return None

    def of(self, event):
        return [n for n in self.notices if n["event"] == event]


down = Down()


async def until(cond, timeout, label):
    deadline = time.monotonic() + timeout
    while not cond():
        check(time.monotonic() < deadline, "timed out waiting for " + label)
        await asyncio.sleep(0.05)


def reply(note_id, text):
    subprocess.run([os.path.join(bindir, "fm-inbox.sh"), "reply", note_id, text],
                   env=dict(os.environ, FM_HOME=home), stdin=subprocess.DEVNULL,
                   stdout=subprocess.DEVNULL, check=True)


async def main():
    idle = {"after-close": "1.5", "no-answer": "1.5"}.get(case, "30")
    argv = ["--serve", "--home", home, "--idle-close", idle, "--answer-poll", "0.2",
            "--reply-quiet-ms", "300"]
    if case == "no-answer":
        argv += ["--answer-wait", "2.5"]
    options = relay.resolve_settings(relay.parse_args(argv))
    session = relay.new_session(options, down)
    await session.start()
    state = {"session": session}

    async def ask():
        for kind in (frame.TALK_START, None, frame.TALK_END):
            if kind is None:
                for at in range(0, len(PCM), 3200):
                    await relay.handle_uplink_frame(
                        frame.AUDIO, PCM[at:at + 3200], state["session"], options, down)
                    await asyncio.sleep(0.1)
                continue
            state["session"], _ = await relay.handle_uplink_frame(
                kind, b"", state["session"], options, down)

    await ask()
    await until(lambda: down.of("queued"), 10, "the request to be queued")
    first = down.of("queued")[0]
    note = first["note_id"]
    check(note, "the queued notice carried no note id")

    if case == "in-call":
        reply(note, answer)
        await until(lambda: down.of("answered"), 10, "the answer")
        told = down.of("answered")[0]
        check(told["note_id"] == note and told["answer"] == answer,
              "the answered notice was %r" % told)
        await until(lambda: down.of("answer-spoken"), 10, "the answer to be passed on")
        check(down.of("answer-spoken")[0]["note_id"] == note,
              "the answer passed on was %r" % down.of("answer-spoken"))
        heard = down.audio
        await until(lambda: down.audio > heard, 5, "the voice to say the answer")
    elif case == "after-close":
        await until(lambda: session.ended.is_set(), 6, "the idle close")
        check(down.of("idle-closed"), "no idle-closed notice")
        held = down.of("idle-closed")[0]["_at"] - first["_at"]
        check(held < 1.5 + 1.5, "a waiting answer held the idle session %.1fs" % held)
        reply(note, answer)
        await until(lambda: down.of("answer-not-spoken"), 10, "the answer")
        told = down.of("answered")[0]
        check(told["answer"] == answer, "an answer after the close was %r" % told)
        check(not down.of("answer-spoken"), "an answer after the close was spoken")
        await asyncio.sleep(0.6)
        check(state["session"] is session, "the answer opened a new session")
    elif case == "no-answer":
        await until(lambda: down.of("answer-wait-over"), 8, "the wait to end")
        over = down.of("answer-wait-over")[0]
        check(over["note_id"] == note, "the wait that ended was %r" % over)
        check(session.ended.is_set(), "the idle session was held open by the wait")
        polls = reads[0]
        await asyncio.sleep(1.0)
        check(reads[0] == polls, "receipts were still read after the wait ended")
        check(not down.of("answered"), "an answer nobody gave was reported")
    elif case == "two":
        await until(lambda: "reply_end" in session.turn, 10, "the first reply to end")
        await ask()
        await until(lambda: len(down.of("queued")) == 2, 10, "the second request")
        second = down.of("queued")[1]["note_id"]
        check(second and second != note, "the second note was %r" % second)
        reply(second, answer_two)
        # The deny list names "pull request seven"; this answer splits it
        # across two lines, which the voice would be sent as one.
        reply(note, answer.replace(" request", "\nrequest"))
        await until(lambda: len(down.of("answer-spoken")) == 2, 10, "both answers")
        got = {n["note_id"]: n for n in down.of("answered")}
        check(got[second]["answer"] == answer_two, "note two got %r" % got[second])
        check(got[note]["answer"] == answer.replace(" request", "\nrequest"),
              "the screen lost a withheld answer: %r" % got[note])
        heard = down.audio
        await until(lambda: down.audio > heard, 5, "the voice to say an answer")
        await asyncio.sleep(1.0)
    elif case == "refused":
        reply(note, answer)
        await until(lambda: down.of("answer-refused"), 10, "the refusal")
        check(down.of("answered")[0]["answer"] == answer,
              "the screen did not get the refused answer")
        check(down.of("answer-refused")[0]["note_id"] == note,
              "the refusal named %r" % down.of("answer-refused")[0])
    await state["session"].close()
    state["session"].watch.stop()


asyncio.run(main())
PY

answer_case() {  # <case> [env...]
  local case=$1 dir="$TMP_ROOT/answer-$1"
  shift
  seed_home "$dir/home"
  if [ "$case" = two ]; then
    printf 'pull request seven\n' >> "$dir/home/config/voice-read-deny"
  fi
  : > "$dir/model-sessions.jsonl"
  printf '0\n' > "$dir/turns"
  env -i "${live_env[@]}" FM_FAKE_LOG="$dir/model-sessions.jsonl" \
    FM_FAKE_STATE="$dir/turns" FM_FAKE_SCRIPT=handover FM_FAKE_REQUEST="$REQUEST" "$@" \
    python3 "$TMP_ROOT/answer-case.py" "$ROOT/bin" "$dir/home" "$case" \
    "$TMP_ROOT/ask.pcm" "$ANSWER" "$ANSWER_TWO" "$DENY_TOKEN" 2> "$dir/stderr" \
    || fail "answer $case: $(cat "$dir/stderr")"
}

# What the model was sent and said, from the stand-in's one line per session.
answer_sessions() {  # <case> <check...>
  python3 - "$TMP_ROOT/answer-$1/model-sessions.jsonl" "$ANSWER" "$ANSWER_TWO" \
    "$DENY_TOKEN" "$1" <<'PY'
import json, sys
path, answer, answer_two, deny, case = sys.argv[1:6]
sessions = [json.loads(line) for line in open(path) if line.strip()]


def check(cond, label):
    if not cond:
        sys.exit("answer %s: %s: %r" % (case, label, sessions))


check(len(sessions) == 1, "expected one session, got %d" % len(sessions))
said = " ".join(sessions[0]["said"])
by_id = {}
for c in sessions[0]["commentary"]:
    by_id.setdefault(c["delegation_id"], []).append(c["content"])
if case == "in-call":
    check(list(by_id) == ["item_fake_1"], "commentary went to %r" % list(by_id))
    queued, told = by_id["item_fake_1"]
    check("not done" in queued and "while this call is open" in queued,
          "the queued commentary does not say an answer may follow")
    check(answer in told, "the answer did not reach the voice")
    check("The first mate says" in said and answer in said, "the voice did not say it")
elif case in ("after-close", "no-answer", "refused"):
    check(len(sessions[0]["commentary"]) == 1,
          "the voice was sent more than the queued line")
    check(answer not in said, "the voice said an answer it was not given")
elif case == "two":
    check(len(by_id["item_fake_1"]) == 2 and len(by_id["item_fake_2"]) == 2,
          "each delegation did not get its queued line and its answer")
    check(answer_two in by_id["item_fake_2"][1], "the second answer went astray")
    check(answer not in by_id["item_fake_2"][1], "the first answer went to note two")
    check("request seven" not in by_id["item_fake_1"][1]
          and "screen" in by_id["item_fake_1"][1],
          "a withheld answer was not replaced by a pointer to the screen")
PY
}

answer_case in-call
answer_sessions in-call || fail "answer in-call: what the model was sent"
pass "an answer that comes while the call is open is said on the same delegation"

answer_case after-close
answer_sessions after-close || fail "answer after-close: what the model was sent"
rows=$(wc -l < "$TMP_ROOT/answer-after-close/home/state/voice-live-usage.jsonl" | tr -d '[:space:]')
[ "$rows" = 1 ] || fail "answer after-close: expected one billed session, found $rows"
pass "an answer after the idle close goes to the client's screen and opens no session"

answer_case no-answer
answer_sessions no-answer || fail "answer no-answer: what the model was sent"
pass "with no answer the idle close still happens and the wait ends at its bound"

answer_case two
answer_sessions two || fail "answer two: what the model was sent"
pass "two requests in one call each get their own answer, and a denied answer stays off the voice"

answer_case refused FM_FAKE_REFUSE_LATE=1
answer_sessions refused || fail "answer refused: what the model was sent"
pass "an answer the service refuses is still on the client's screen"

# The client prints the answer as its record, and --wait-answers keeps a recorded
# run open after its last turn until every queued request is answered.
answer_client() {  # <name> [env...]: one recorded handover turn, answered by the test
  WAITC="$TMP_ROOT/answer-client-$1"
  shift
  seed_home "$WAITC/home"
  : > "$WAITC/model-sessions.jsonl"
  (
    for _ in $(seq 1 300); do
      note=$(find "$WAITC/home/state/inbox" -maxdepth 1 -name '*.note' 2>/dev/null | head -n 1)
      if [ -n "$note" ]; then
        FM_HOME="$WAITC/home" "$ROOT/bin/fm-inbox.sh" reply "$(basename "$note" .note)" \
          "$ANSWER" >/dev/null </dev/null
        exit 0
      fi
      sleep 0.1
    done
  ) &
  local replier=$! code began=$SECONDS
  set +e
  env -i "${live_env[@]}" FM_HOME="$WAITC/home" FM_FAKE_LOG="$WAITC/model-sessions.jsonl" \
    FM_FAKE_SCRIPT=handover FM_FAKE_REQUEST="$REQUEST" "$@" \
    python3 "$ROOT/bin/fm-voice-client.py" --local \
      --relay "$ROOT/bin/fm-voice-relay.py" --relay-python python3 \
      --relay-arg=--reply-quiet-ms=500 --relay-arg=--answer-poll=0.2 \
      --in-file "$TMP_ROOT/ask.pcm" --out-file "$WAITC/reply.pcm" \
      --runs 1 --wait-answers 20 > "$WAITC/runs.jsonl" 2> "$WAITC/session.log"
  code=$?
  set -e
  WAITC_SECONDS=$((SECONDS - began))
  wait "$replier" || true
  [ "$code" = 0 ] || { cat "$WAITC/session.log" >&2; fail "answer client: the client exited $code"; }
  log=$(cat "$WAITC/session.log")
  assert_contains "$log" "the first mate answered" "the client should print the answer"
  assert_contains "$log" "$ANSWER" "the client's line should carry the answer"
}

answer_client spoken
said=$(cat "$WAITC/model-sessions.jsonl")
assert_contains "$said" "The first mate says: " "the voice should say the answer"
# Three spoken sentences of 0.4 s at 24 kHz: the handover, the queued line and
# the answer, so the recording holds the answer's audio too.
bytes=$(wc -c < "$WAITC/reply.pcm" | tr -d '[:space:]')
[ "$bytes" -ge 57600 ] || fail "answer client: the recording holds $bytes bytes, not the answer"
pass "the client prints the first mate's answer and waits for it after the last turn"

# A refused answer has no audio to wait for, so the call ends well inside the
# 20 seconds the client would otherwise give a spoken answer to finish.
answer_client refused FM_FAKE_REFUSE_LATE=1
assert_contains "$log" "could not take the first mate's answer" "the refusal should be printed"
[ "$WAITC_SECONDS" -lt 15 ] || fail "answer client: a refused answer held the call ${WAITC_SECONDS}s"
pass "a refused answer does not hold the recorded call open"

# The refusal can reach the client before or after the relay says the answer
# was passed on, and in either order no audio is waited for.
python3 - "$ROOT/bin" <<'PY' || fail "answer refusal order"
import importlib.util, os, pathlib, sys, threading, time
sys.path.insert(0, sys.argv[1])
import fm_voice_frame as frame
spec = importlib.util.spec_from_file_location(
    "client", str(pathlib.Path(sys.argv[1]) / "fm-voice-client.py"))
client = importlib.util.module_from_spec(spec)
spec.loader.exec_module(client)
client.say = lambda message: None


class Playback:
    turn_bytes = 0

    def write(self, pcm, turn):
        pass

    def drain(self):
        pass


for order in (("answer-spoken", "answer-refused"), ("answer-refused", "answer-spoken")):
    read_end, write_end = os.pipe()
    c = client.Client(client.parse_args(["--local", "--relay", "x", "--wait-answers", "30"]))
    c.reader = frame.Reader(os.fdopen(read_end, "rb"))
    c.playback = Playback()
    threading.Thread(target=c._downlink, daemon=True).start()
    writer = frame.Writer(os.fdopen(write_end, "wb"))
    writer.send_json(frame.NOTICE, {"event": "ready", "answers": True})
    for event in ("queued", "answered") + order:
        writer.send_json(frame.NOTICE, {"event": event, "note_id": "n1", "answer": "a"})
    # Fixture: every notice has been read before the wait starts, so the wait
    # is not ended early by a call that has queued nothing yet.
    deadline = time.monotonic() + 5
    while not ("n1" in c.refused and "n1" in c.settled):
        if time.monotonic() > deadline:
            sys.exit("answer refusal order: the notices were not read")
        time.sleep(0.02)
    began = time.monotonic()
    c._wait_answers()
    took = time.monotonic() - began
    if took > 3:
        sys.exit("answer refusal order: %s then %s held the call %.1fs" % (order + (took,)))

# A relay with no answer watch, the Nova Sonic end, is not waited on at all.
read_end, write_end = os.pipe()
c = client.Client(client.parse_args(["--local", "--relay", "x", "--wait-answers", "30"]))
c.reader = frame.Reader(os.fdopen(read_end, "rb"))
c.playback = Playback()
threading.Thread(target=c._downlink, daemon=True).start()
writer = frame.Writer(os.fdopen(write_end, "wb"))
writer.send_json(frame.NOTICE, {"event": "ready", "engine": "nova-sonic"})
writer.send_json(frame.NOTICE, {"event": "queued", "note_id": "n1", "request": "r"})
writer.send_json(frame.NOTICE, {"event": "answer-wait-over", "note_id": "fixture"})
deadline = time.monotonic() + 5
while "fixture" not in c.settled:
    if time.monotonic() > deadline:
        sys.exit("answer refusal order: the nova-sonic notices were not read")
    time.sleep(0.02)
began = time.monotonic()
c._wait_answers()
if time.monotonic() - began > 1:
    sys.exit("a relay with no answer watch held the call for an answer")
PY
pass "a refused answer holds nothing whichever notice comes first, and nova-sonic is not waited on"

# An answer ends a turn the model never answered before it is said, so its audio
# is not taken for that turn's reply; a send that fails says why, not "closed".
python3 - "$ROOT/bin" "$TMP_ROOT/answer-unit" <<'PY' || fail "answer unit"
import asyncio, os, sys, time, types
sys.path.insert(0, sys.argv[1])
os.makedirs(os.path.join(sys.argv[2], "config"), exist_ok=True)
import fm_voice_frame as frame
import fm_voice_live as live


class Down:
    def __init__(self):
        self.sent = []

    def send(self, kind, payload=b""):
        pass

    def send_json(self, kind, obj):
        self.sent.append((kind, obj))


async def main():
    down = Down()
    options = types.SimpleNamespace(verbose=False, home=sys.argv[2], scope=None,
                                    reply_quiet_ms=300)
    session = live.LiveSession(options, down, None)
    sent = []

    async def send(obj):
        sent.append(obj)

    session._send = send
    session.opened_at = time.monotonic() - 30
    session.turn = {"began": time.monotonic() - 20, "talk_end": time.monotonic() - 16}
    if not session.can_answer():
        sys.exit("answer unit: an unanswered turn past the settle time still held it")
    if await session.answer("d1", "n1", "done") is not None:
        sys.exit("answer unit: the answer was not sent")
    marks = [o.get("mark") for k, o in down.sent if k == frame.MARK]
    if marks != ["reply_end"] or "reply_end" not in session.turn:
        sys.exit("answer unit: the unanswered turn was not ended first: %r" % marks)
    if sent[-1]["type"] != "session.commentary.append" or sent[-1]["delegation_id"] != "d1":
        sys.exit("answer unit: the answer went out as %r" % sent[-1])

    async def broken(obj):
        raise ConnectionError("socket gone")

    session._send = broken
    session.answer_at = None
    why = await session.answer("d2", "n2", "done")
    if not why or "socket gone" not in why:
        sys.exit("answer unit: a failed send said %r" % why)


asyncio.run(main())
PY
pass "an answer ends an unanswered turn before it is said, and a failed send names its cause"

printf 'all GPT-Live voice cases passed\n'

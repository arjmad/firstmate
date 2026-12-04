"""fm_voice_live.py - the relay's GPT-Live model end, one session held open across turns.

bin/fm-voice-relay.py has two model ends. Nova Sonic on AWS Bedrock reconnects on
every turn, which is why it cannot be interrupted; docs/voice-relay.md says why.
This one holds a single OpenAI GPT-Live session (a full-duplex speech model) open
for the whole conversation, so the captain can talk over a reply and the model
keeps the earlier turns in mind. config/voice-engine chooses between the two, and
this module owns everything the GPT-Live end does differently. The relay keeps the
frame transport, the turn boundary and the Nova Sonic end.

WHAT STAYS THE SAME. The records reader, the read scope, the deny list and the
handover all belong to bin/fm_voice_records.py and are used unchanged. The voice
is not the first mate. Real work is queued only through bin/fm-inbox.sh note, and
the voice never claims the work is done.

HOW THE PROTOCOL IS USED. These are OpenAI's documented GPT-Live events over a
server-to-server WebSocket, checked against the live service on 2026-12-04;
docs/voice-relay.md says what that first live call showed.

  Transport   wss://api.openai.com/v1/live/sessions, Authorization: Bearer.
              The first message is session.start; nothing else is sent until
              session.started arrives. An error event ends nothing by itself:
              a session ends with session.closed or the socket closing.
  Audio       One format for both directions, fixed at start: 24 kHz mono 16-bit
              PCM. The captain's 16 kHz capture is resampled here, so the client
              and the frame format stay the same for both model ends.
  Records     GPT-Live has no function tools of its own. The fleet status the
              reader allows is appended as silent context with
              session.thinking.append, once at start and again at every talk key,
              so each question is answered from records read at that moment.
  Handover    Client delegation. When the model decides the captain asked for
              real work, it emits session.delegation.created. That event carries
              no task text, so the request queued is the captain's own transcribed
              speech under the talk key in force at the delegation's offset_ms.
              The outcome goes back to the model with session.commentary.append
              on the same delegation id, and the model says it is queued in its
              own words; it does not read the note id out. No backend text model
              is involved, so there is no second bill. A key with no Responses
              permission gets a missing_scope notice at every start, because
              history compaction is off, and the session goes on.
  Answer      The note is queued with request id voice:<delegation id>, and
              AnswerWatch looks for the first mate's reply on it in
              bin/fm-inbox.sh receipts. A reply that comes while the session is
              open is passed to the model with a second
              session.commentary.append on the same delegation id, once the
              captain's key is up and the voice is quiet, so the voice says it in
              the same call. The client is told every answer, in the call or not,
              and its line is the record. The watch never opens a session and
              never counts as activity, so an idle session still closes on time.
  Barge-in    Push to talk stays the default. A talk key pressed while the model
              is speaking is an interruption: the client drops what it has not
              played yet, this end drops model audio while the key is held, and
              the model, which listens while it speaks, hears the captain and
              yields. Outside a key press this end streams silence paced at real
              time, so the model's clock keeps running and it can tell the
              captain has stopped.
  Reply end   The WebSocket sends no event that says a reply finished. The
              service streams output audio all session long, all zeros while
              the model is silent, and those chunks are dropped here. A reply
              ends when no other audio has come for --reply-quiet-ms, and never
              while a handover is still being queued.
  Billing     Per session second, talking or not. An idle session closes after
              --idle-close seconds and the next talk key opens a fresh one, and a
              talk key held past MAX_TALK_S is released for the captain. Every
              session's seconds go to state/voice-live-usage.jsonl, and
              config/voice-live-max-minutes refuses a new session once the
              ledger reaches it and closes an open one when it would pass it.

THE TRIAL RULE. Speech is never the captain's word on an ask-first item, such as
spending money, sending anything outside the fleet, changing prices or listings,
deleting, changing credentials or taking a service down. The voice may discuss and
queue such a request. bin/fm_voice_records.py marks every queued note as spoken and
not confirmed, and the instructions below tell the voice to say so. One switch,
config/voice-spoken-confirms, turns that off; fm_voice_records.py owns it.

CONFIGURATION. Each value is read from the home's gitignored config/ directory, or
from the matching environment variable. Neither the model nor the key has a
default, because both name somebody's account.

  config/voice-live-model        FM_VOICE_LIVE_MODEL        required
  config/voice-live-key-command  FM_VOICE_LIVE_KEY_COMMAND  required
  config/voice-live-voice        FM_VOICE_LIVE_VOICE        optional
  config/voice-live-max-minutes  FM_VOICE_LIVE_MAX_MINUTES  optional

The key command prints the API key on stdout, for example
`fleet-api-key openai-voice --raw`. It runs once per relay, its stdout is a pipe,
and the key lives only in this process's memory: never in argv, a log line, a
notice or the ledger.
"""

import array
import asyncio
import bisect
import base64
import datetime
import json
import os
import re
import shlex
import subprocess
import sys
import time
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import fm_voice_frame as frame              # noqa: E402
import fm_voice_records as records          # noqa: E402

ENGINE = "gpt-live"
URL = "wss://api.openai.com/v1/live/sessions"

LIVE_RATE = 24000
IN_RATE = 16000
CHUNK_S = 0.1
SILENCE = b"\x00" * int(LIVE_RATE * 2 * CHUNK_S)

REPLY_QUIET_MS = 900
# How long a reply stays open after a handover result is handed back, waiting for
# the model to start saying it.
COMMENTARY_GRACE_S = 3.0
# How often the first mate's answers are looked for while one is awaited, and
# how long one is awaited after its request was queued. Each look runs
# bin/fm-inbox.sh receipts once, which reads the inbox and nothing else.
ANSWER_POLL_S = 3.0
ANSWER_WAIT_S = 1800
# An answer is held while a turn is still waiting for its reply, for at most
# this long after the key came up, so it does not talk across that reply.
ANSWER_SETTLE_S = 15.0
# The most of an answer the voice is given; the client's line has it whole.
ANSWER_LIMIT = 800
IDLE_CLOSE_S = 180
# How long a handover waits for the words it acted on to be transcribed.
HANDOVER_WAIT_S = 2.0
# Transcript start_ms is floored to a 200 ms grid, and this end's session clock
# starts a little before the service's, so the first word under a talk key can
# be stamped up to this much before the key went down. A word stamped that
# close before a key, and after the key before it came up, is that key's;
# delegation offsets get no slack, so a handover never moves forward.
TRANSCRIPT_SLACK_MS = 250
START_TIMEOUT_S = 20

# session.thinking.append takes at most 500 tokens. JSON costs roughly one token
# for every three characters, so the records are cut to fit under this before
# they are sent rather than refused by the model.
CONTEXT_LIMIT = 1000

# One key press longer than this is a key nobody released. The turn is ended for
# them, because a session streaming the room bills every second it is open.
MAX_TALK_S = 90

LEDGER = "voice-live-usage.jsonl"

# Each distinct service error this relay has already reported. A notice can come
# with every session, such as missing_scope at every start, and an idle close
# opens a new session, so it is told once per relay, not once per session.
TOLD = set()

SETTINGS = {
    "model": ("voice-live-model", "FM_VOICE_LIVE_MODEL", "GPT-Live model id"),
    "key_command": ("voice-live-key-command", "FM_VOICE_LIVE_KEY_COMMAND",
                    "command that prints the OpenAI API key"),
    "voice": ("voice-live-voice", "FM_VOICE_LIVE_VOICE", "GPT-Live voice"),
    "max_minutes": ("voice-live-max-minutes", "FM_VOICE_LIVE_MAX_MINUTES",
                    "GPT-Live minute budget"),
}

# The prompting guide words delegation differently for the first model version.
DELEGATE = {"gpt-live-1": "Generate <|SpawnThinking|>"}
DELEGATE_DEFAULT = "Delegate to the backend"
NO_DELEGATE = {"gpt-live-1": "Do not generate <|SpawnThinking|>"}
NO_DELEGATE_DEFAULT = "Do not delegate"


def log(enabled, message):
    if enabled:
        sys.stderr.write("relay: {}\n".format(message))
        sys.stderr.flush()


# ------------------------------------------------------------------ settings


def resolve_settings(options, home):
    """Fill in the GPT-Live settings, refusing rather than guessing."""
    if not options.live_model:
        options.live_model = records.require_setting(home, *SETTINGS["model"])
    options.key_command = records.require_setting(home, *SETTINGS["key_command"])
    if not options.live_voice:
        options.live_voice = records.read_setting(home, *SETTINGS["voice"][:2])
    raw = records.read_setting(home, *SETTINGS["max_minutes"][:2])
    options.max_minutes = None
    if raw is not None:
        try:
            options.max_minutes = float(raw)
        except ValueError:
            raise records.RecordError(
                "config/voice-live-max-minutes says {!r}; it must be a number of "
                "minutes".format(raw))
    # The Nova Sonic settings are not this end's, and the ready notice and the
    # self-test record read them, so they say plainly that they do not apply.
    options.model = options.live_model
    options.region = None
    return options


def read_api_key(command, verbose=False):
    """Run the configured key command once and return what it printed.

    Its stdout is a pipe, which is what `fleet-api-key --raw` requires before it
    prints a raw key. A failure names the command and its exit status and
    nothing it printed: the stdout is the key, and a helper that fails part way
    can put the key on its stderr too. Running the command by hand shows why.
    """
    try:
        argv = shlex.split(command)
    except ValueError as exc:
        raise records.RecordError("config/voice-live-key-command cannot be "
                                  "parsed: {}".format(exc))
    if not argv:
        raise records.RecordError("config/voice-live-key-command is empty")
    # `ssh host command` gets no login shell, so the places a fleet or Nix
    # profile puts its commands are added here, as the relay does for aws.
    user = os.environ.get("USER") or os.environ.get("LOGNAME") or ""
    widen = [os.path.expanduser(p) for p in (
        "~/.local/bin", "~/.nix-profile/bin", "/etc/profiles/per-user/" + user + "/bin",
        "/run/current-system/sw/bin")]
    env = dict(os.environ)
    env["PATH"] = os.pathsep.join(
        [p for p in widen if os.path.isdir(p)] + [env.get("PATH", "")])
    log(verbose, "reading the API key with {}".format(argv[0]))
    try:
        done = subprocess.run(
            argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, env=env, timeout=60, check=False)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise records.RecordError("the key command {} did not run: {}".format(
            argv[0], exc))
    if done.returncode != 0:
        raise records.RecordError(
            "the key command {} exited {}; run it by hand to see why".format(
                argv[0], done.returncode))
    key = done.stdout.decode("utf-8", "replace").strip()
    if not key or any(c.isspace() for c in key):
        raise records.RecordError(
            "the key command {} did not print one key on its stdout".format(argv[0]))
    return key


class ApiKey:
    """The API key, read once per relay and shared by every session it opens."""

    def __init__(self, command, verbose=False):
        self.command = command
        self.verbose = verbose
        self._key = None
        self._lock = asyncio.Lock()

    async def get(self):
        async with self._lock:
            if self._key is None:
                self._key = await asyncio.to_thread(
                    read_api_key, self.command, self.verbose)
            return self._key


# ---------------------------------------------------------------- the ledger


def ledger_path(home):
    return os.path.join(records.state_dir(home), LEDGER)


def ledger_seconds(home):
    """Return the session seconds every recorded GPT-Live session has used."""
    total = 0.0
    try:
        with open(ledger_path(home), encoding="utf-8") as handle:
            for line in handle:
                try:
                    total += float(json.loads(line).get("seconds") or 0)
                except (ValueError, AttributeError):
                    continue
    except FileNotFoundError:
        pass
    return total


def ledger_append(home, row):
    path = ledger_path(home)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "a", encoding="utf-8") as handle:
        handle.write(json.dumps(row, sort_keys=True) + "\n")


# ------------------------------------------------------------------ the audio


class Upsampler:
    """Turn 16 kHz capture into the 24 kHz the session was opened with.

    Linear interpolation, three output samples for every two input samples,
    carried across chunk boundaries so a chunk edge is not a click. Positions are
    kept in thirds of an input sample, so the arithmetic is exact and cannot
    drift over a long session.
    """

    def __init__(self):
        self._held = array.array("h")
        self._pos3 = 0
        self._odd = b""

    def feed(self, pcm):
        pcm = self._odd + pcm
        cut = len(pcm) - (len(pcm) % 2)
        self._odd = pcm[cut:]
        incoming = array.array("h")
        incoming.frombytes(pcm[:cut])
        if sys.byteorder != "little":
            incoming.byteswap()
        held = self._held
        held.extend(incoming)
        out = array.array("h")
        pos3 = self._pos3
        last = len(held) - 1
        while pos3 // 3 < last:
            i, frac = divmod(pos3, 3)
            a, b = held[i], held[i + 1]
            out.append((a * (3 - frac) + b * frac) // 3)
            pos3 += 2
        drop = pos3 // 3
        del held[:drop]
        self._pos3 = pos3 - drop * 3
        if sys.byteorder != "little":
            out.byteswap()
        return out.tobytes()


# ------------------------------------------------------------- what it is told


def instructions(model, spoken_confirms):
    delegate = DELEGATE.get(model, DELEGATE_DEFAULT)
    no_delegate = NO_DELEGATE.get(model, NO_DELEGATE_DEFAULT)
    text = [
        "# Role",
        "You are the captain's voice assistant. You are NOT the first mate, and "
        "you must never claim to be. You stand in front of the first mate and you "
        "are the captain's spoken way of reaching it.",
        "",
        "# Fleet records",
        "The app adds the first mate's records to your context as thinking that "
        "starts with 'Fleet records'. The newest one replaces every earlier one. "
        "When the captain asks how things are going, what is in flight, what is "
        "waiting on them, or whether anything is ready to review, answer only "
        "from the newest records. Give counts and at most a couple of names. "
        "Never invent a number, a name or a pull request. If the records say "
        "detail is withheld, say the detail is not available by voice. {} for a "
        "question the records answer.".format(no_delegate),
        "",
        "# Delegation policy",
        "When the captain asks for real work, anything that would change code, "
        "open a pull request, investigate a bug, start a job, send a message, "
        "buy something or change anything, you do not do it and you do not "
        "pretend to. Say out loud that you are handing it to the first mate. "
        "{}. When the app tells you the request is queued, say it is queued for "
        "the first mate and that it is not done. Never say you have done, "
        "started, fixed, sent or built anything yourself.".format(delegate),
        "",
        "# The first mate's answers",
        "The first mate may answer a request while the call is still open. The "
        "app then passes you its answer on that request. Tell the captain at "
        "once, in one or two sentences of your own words, and say it is the "
        "first mate's answer. Never say the first mate has answered, or what it "
        "said, unless the app passed you its answer.",
    ]
    if not spoken_confirms:
        text += [
            "",
            "# Spoken requests are not confirmed",
            "Speech is never the captain's word on spending money, sending "
            "anything outside the fleet, changing prices or listings, deleting "
            "anything, changing credentials or taking a service down. You may "
            "discuss such a request and hand it over, and then you say that the "
            "first mate will ask the captain to confirm it on screen.",
        ]
    text += [
        "",
        "# Privacy",
        "Never say a customer's name, address, phone number or tracking number, "
        "even when the captain says one.",
        "",
        "# Interruption policy",
        "The captain may talk over you. Stop, listen and answer the new question.",
        "",
        "# Style",
        "Speak in one or two short sentences. You are being listened to, not read.",
    ]
    return "\n".join(text)


def records_context(home, scope):
    """Return the status answer as one thinking append, cut to fit its limit.

    The reader decides what may be said. This only shortens it: first the named
    lists lose rows, then the named lists go, and last only the counts are left.
    Each step only removes, so nothing the reader withheld can reappear.
    """
    answer = records.fleet_status(home, scope)
    lead = "Fleet records, read {} (these replace any earlier fleet records): ".format(
        datetime.datetime.now().strftime("%H:%M:%S"))

    def render(obj):
        return lead + json.dumps(obj, separators=(",", ":"), sort_keys=True)

    text = render(answer)
    lists = [k for k in answer if k.endswith("_detail") and isinstance(answer[k], list)]
    for rows in (2, 1, 0):
        if len(text) <= CONTEXT_LIMIT:
            break
        trimmed = dict(answer)
        for key in lists:
            if len(trimmed[key]) > rows:
                trimmed[key + "_not_listed"] = (
                    trimmed.get(key + "_not_listed", 0) + len(trimmed[key]) - rows)
                trimmed[key] = trimmed[key][:rows]
        text = render(trimmed)
    if len(text) > CONTEXT_LIMIT:
        counts = records.fleet_status(home, records.SCOPE_COUNTS)
        text = render(counts)
    return text[:CONTEXT_LIMIT]


def request_id_for(delegation_id):
    """Return an fm-inbox request id for one delegation, in the shape it accepts."""
    clean = re.sub(r"[^A-Za-z0-9._:-]", "-", delegation_id or "")[:100]
    return "voice:" + (clean or uuid.uuid4().hex)


def answer_content(note_id, body, withheld):
    """Return what the model is told when the first mate answers a request."""
    if withheld:
        return ("The first mate answered the captain's request (note {}), but its "
                "answer is withheld from voice. Tell the captain the answer is on "
                "their screen.".format(note_id))
    text = " ".join((body or "").split())
    if len(text) > ANSWER_LIMIT:
        text = (text[:ANSWER_LIMIT].rstrip()
                + " (cut short; the whole answer is on the captain's screen)")
    return ("The first mate answered the captain's request (note {}): \"{}\" Tell "
            "the captain now, briefly and in your own words, that this is the "
            "first mate's answer. Do not add to it.".format(note_id, text))


# ------------------------------------------------------------- the answers


class AnswerWatch:
    """Wait for the first mate's answers to the notes this relay queued.

    One per relay, shared by every session it opens, because an answer can come
    after the session that queued its note closed for being idle. It reads
    bin/fm-inbox.sh receipts, which owns the reply record, from a cursor taken
    before the first note was queued, so each look reads only newer replies, and
    it looks only while an answer is awaited, each for at most --answer-wait
    seconds. It never opens a session and never counts as activity, so it cannot
    keep an idle session open or start a new one.

    A reply on an awaited note goes to the client as an answered notice, which
    is the record. While the session that queued the note is open, the answer is
    also passed to the model on the note's delegation id once that session can
    speak it; after that session closed, the notice says it was not spoken.
    """

    def __init__(self, options, down):
        self.down = down
        self.verbose = options.verbose
        self.home = options.home or records.default_home()
        self.root = os.path.dirname(os.path.abspath(__file__))
        self.poll = getattr(options, "answer_poll", None) or ANSWER_POLL_S
        self.wait = getattr(options, "answer_wait", None) or ANSWER_WAIT_S
        self.cursor = None
        self.primed = False
        self.waiting = {}
        self.ready = []
        self.task = None

    async def prime(self):
        """Take the newest reply cursor before a note is queued, once per relay.

        A reply recorded before this is never one to a note queued after it, so
        later looks read only from here. If the read fails, the first look reads
        every reply instead, which only costs more reading.
        """
        if self.primed:
            return
        try:
            _, self.cursor = await asyncio.to_thread(
                records.read_answers, self.home, self.root, None)
            self.primed = True
        except records.RecordError as exc:
            log(self.verbose, "answers: no starting cursor: {}".format(exc))

    def expect(self, note_id, delegation_id, session):
        self.waiting[note_id] = {
            "delegation_id": delegation_id, "session": session,
            "until": time.monotonic() + self.wait}
        if self.task is None or self.task.done():
            self.task = asyncio.get_running_loop().create_task(self._run())

    def stop(self):
        if self.task is not None:
            self.task.cancel()

    async def _run(self):
        due = 0.0
        while self.waiting or self.ready:
            now = time.monotonic()
            try:
                if self.waiting and now >= due:
                    due = now + self.poll
                    await self._look()
                for note_id, entry in list(self.waiting.items()):
                    if now >= entry["until"]:
                        del self.waiting[note_id]
                        self.down.send_json(frame.NOTICE, {
                            "event": "answer-wait-over", "note_id": note_id,
                            "after_seconds": self.wait})
                await self._deliver()
            except Exception as exc:                   # noqa: BLE001
                # One bad pass must not end the wait for every answer.
                log(True, "answers: {}: {}".format(type(exc).__name__, exc))
            if self.waiting or self.ready:
                await asyncio.sleep(0.1)

    async def _look(self):
        try:
            replies, self.cursor = await asyncio.to_thread(
                records.read_answers, self.home, self.root, self.cursor)
        except records.RecordError as exc:
            log(self.verbose, "answers: {}".format(exc))
            return
        for reply in replies:
            entry = self.waiting.pop(reply.get("id"), None)
            if entry is not None:
                self.ready.append((reply["id"], entry, reply.get("body") or ""))

    async def _deliver(self):
        """Hand on at most one answer per pass, so each is spoken on its own."""
        for item in list(self.ready):
            note_id, entry, body = item
            session = entry["session"]
            if session.gone():
                in_call = False
            elif session.can_answer():
                in_call = await session.answer(entry["delegation_id"], note_id, body)
            else:
                continue
            self.ready.remove(item)
            self.down.send_json(frame.NOTICE, {
                "event": "answered", "note_id": note_id, "answer": body,
                "request_id": request_id_for(entry["delegation_id"]),
                "in_call": in_call})
            return


# ------------------------------------------------------------------ a session


class LiveSession:
    """One GPT-Live session, held open across turns, with the relay's turn bookkeeping.

    It offers the relay the same surface the Nova Sonic Session does: start,
    close, talk_start, audio, talk_end, and the failed, replies, ended and
    turn_done fields bin/fm-voice-relay.py reads. RENEWS_PER_TURN is False, so the
    relay replaces it only when it failed, ended or closed for being idle.
    """

    RENEWS_PER_TURN = False

    def __init__(self, options, down, credentials, watch=None):
        self.options = options
        self.down = down
        self.credentials = credentials
        self.verbose = options.verbose
        self.home = options.home or records.default_home()
        self.scope = options.scope or records.read_scope(self.home)
        self.root = os.path.dirname(os.path.abspath(__file__))
        self.spoken_confirms = records.spoken_confirms(self.home)
        self.ws = None
        self.session_id = None
        self.connect_seconds = None
        self.tasks = []
        self.handovers = set()
        self.send_lock = asyncio.Lock()
        self.upsampler = Upsampler()
        self.started = asyncio.Event()
        self.start_error = None
        # The newest service error, which names the cause when a start fails.
        self.last_error = None
        self.ended = asyncio.Event()
        self.turn_done = asyncio.Event()
        self.turn = {}
        self.tool_calls = 0
        self.tool_names = []
        self.replies = 0
        self.failed = False
        self.closing = False
        self.talking = False
        self.pending = set()
        self.last_audio = None
        self.last_activity = time.monotonic()
        self.opened_at = None
        self.usage_seconds = None
        self.closed_reason = None
        self.ledgered = False
        self.closer = None
        self.commentary_at = None
        self.ledger_before = 0.0
        self.heard_now = ""
        self.said_now = ""
        # Transcript start_ms and delegation offset_ms are on session time, in
        # milliseconds since the session opened, whether or not audio was
        # flowing (measured live, 2026-12-04). Each talk key opens a slot at
        # that clock's reading, and each transcribed fragment belongs to the
        # slot its start_ms falls in, so a handover can be tied to the words the
        # model had heard rather than to whatever was said most recently.
        # consumed is the first slot no handover has taken.
        self.slots = []
        # When each slot's key came up, on the same clock; None while held.
        self.releases = []
        self.heard = []
        self.consumed = 0
        # Slots a handover is writing to the inbox right now, so a second
        # delegation for the same words does not queue them twice.
        self.claimed = set()
        # Set once a transcript arrives with no start_ms: from then on no
        # handover can be tied to its words, so each asks for a repeat.
        self.untimed = False
        self.teardown = None
        # Set when this session is about to close itself, before it says so,
        # so a talk key arriving in between gets a new session.
        self.retiring = False
        self.trace = []
        self.event_counts = {}
        # Bytes of model audio dropped under the current talk key.
        self.dropped = 0
        # The relay passes its one AnswerWatch to every session it opens; a
        # session opened on its own, as --self-test does, keeps its own.
        self.owns_watch = watch is None
        self.watch = watch or AnswerWatch(options, down)
        # When the last answer was passed to the model, and which note each
        # answer's event id carried, so a refused one can be named.
        self.answer_at = None
        self.answers = {}

    # ------------------------------------------------------------- protocol

    async def _send(self, obj):
        async with self.send_lock:
            await self.ws.send(json.dumps(obj, separators=(",", ":")))

    async def start(self):
        try:
            from websockets.asyncio.client import connect     # noqa: PLC0415
        except ImportError as exc:
            raise records.RecordError(
                "the gpt-live engine needs the websockets package, version 13 or "
                "later, in the relay's Python ({}): {}".format(sys.executable, exc))

        if self.options.max_minutes is not None:
            self.ledger_before = ledger_seconds(self.home)
            used = self.ledger_before / 60.0
            if used >= self.options.max_minutes:
                raise records.RecordError(
                    "the GPT-Live budget is spent: {:.1f} of the {:g} minutes in "
                    "config/voice-live-max-minutes are used, per {}".format(
                        used, self.options.max_minutes, ledger_path(self.home)))
        key = await self.credentials.get()
        began = time.monotonic()
        self.ws = await connect(
            URL, additional_headers={"Authorization": "Bearer " + key},
            max_size=None, open_timeout=START_TIMEOUT_S)
        self.opened_at = time.monotonic()
        try:
            await self._open(began)
        except BaseException:
            # The socket is open and billing, so a start that fails after this
            # point closes it and records its seconds like any other session.
            await self.close()
            raise

    async def _open(self, began):
        self.tasks.append(asyncio.create_task(self._read_model()))
        session = {
            "model": self.options.live_model,
            "instructions": instructions(self.options.live_model,
                                         self.spoken_confirms),
            "audio": {"format": {"type": "audio/pcm", "rate": LIVE_RATE}},
            "delegation": {"type": "client"},
        }
        if self.options.live_voice:
            session["audio"]["output"] = {"voice": self.options.live_voice}
        await self._send({"type": "session.start", "event_id": "start",
                          "session": session})
        try:
            await asyncio.wait_for(self.started.wait(), timeout=START_TIMEOUT_S)
        except asyncio.TimeoutError:
            raise records.RecordError(self._start_refusal(
                "GPT-Live did not answer session.start within {}s".format(
                    START_TIMEOUT_S)))
        if self.start_error is not None:
            raise records.RecordError(
                "GPT-Live refused the session: {}".format(self.start_error))
        self.connect_seconds = round(time.monotonic() - began, 3)
        await self._push_records()
        self.tasks.append(asyncio.create_task(self._pump()))
        self.tasks.append(asyncio.create_task(self._tick()))
        log(self.verbose, "GPT-Live session {} up in {}s, read scope {}".format(
            self.session_id, self.connect_seconds, self.scope))

    async def _push_records(self, counts_only=False):
        """Append the records as context. counts_only is the retry for a refusal."""
        scope = records.SCOPE_COUNTS if counts_only else self.scope
        try:
            text = await asyncio.to_thread(records_context, self.home, scope)
        except records.RecordError as exc:
            text = "Fleet records could not be read: {}".format(exc)
        prefix = "records-counts-" if counts_only else "records-"
        await self._send({"type": "session.thinking.append",
                          "event_id": prefix + uuid.uuid4().hex[:12],
                          "delegation_id": None, "content": text})

    async def close(self):
        """Close the session. Every caller waits for the same teardown to finish.

        The idle and budget closes run in the background while a talk key can
        already be renewing the session, and the renewal's budget check reads
        the ledger, so no caller may return before this session's seconds are in
        it.
        """
        if self.teardown is None:
            self.closing = True
            self.teardown = asyncio.ensure_future(self._teardown())
        await self.teardown

    async def _teardown(self):
        for task in self.tasks[1:]:
            task.cancel()
        if self.ws is not None and not self.ended.is_set():
            try:
                await self._send({"type": "session.close", "event_id": "close"})
            except Exception as exc:                   # noqa: BLE001
                log(self.verbose, "close: {}: {}".format(type(exc).__name__, exc))
            try:
                await asyncio.wait_for(self.ended.wait(), timeout=5)
            except asyncio.TimeoutError:
                pass
        if self.ws is not None:
            try:
                await self.ws.close()
            except Exception:                          # noqa: BLE001
                pass
        await self._finish_tasks()
        if self.owns_watch:
            self.watch.stop()
        self._flush_transcripts()
        self._record_usage()
        self.ended.set()
        self.turn_done.set()

    async def _finish_tasks(self):
        if self.tasks:
            try:
                await asyncio.wait_for(
                    asyncio.gather(*self.tasks, return_exceptions=True), timeout=10)
            except (asyncio.TimeoutError, asyncio.CancelledError):
                pass
        if self.handovers:
            await asyncio.gather(*self.handovers, return_exceptions=True)

    def _record_usage(self):
        if self.ledgered or self.opened_at is None:
            return
        self.ledgered = True
        wall = round(time.monotonic() - self.opened_at, 1)
        seconds = self.usage_seconds if self.usage_seconds is not None else wall
        try:
            ledger_append(self.home, {
                "at": datetime.datetime.now(datetime.timezone.utc).isoformat(
                    timespec="seconds"),
                "engine": ENGINE, "model": self.options.live_model,
                "session_id": self.session_id, "seconds": seconds,
                "seconds_from": "server" if self.usage_seconds is not None else "wall",
                "closed_reason": self.closed_reason,
            })
        except OSError as exc:
            log(True, "could not record GPT-Live usage in {}: {}".format(
                ledger_path(self.home), exc))

    # ---------------------------------------------------------------- uplink

    async def talk_start(self):
        if self.talking:
            return
        self._flush_transcripts()
        self.talking = True
        now = time.monotonic()
        self.last_activity = now
        if self.last_audio is not None and now - self.last_audio < (
                self.options.reply_quiet_ms / 1000.0):
            self.trace.append({"at": "talk_start", "event": "barge-in"})
        self.turn = {"began": now}
        self.dropped = 0
        self.slots.append(self._session_ms(now))
        self.releases.append(None)
        self.commentary_at = None
        self.tool_calls = 0
        self.tool_names = []
        self.turn_done.clear()
        self.down.arm_turn()
        await self._push_records()
        log(self.verbose, "talk start at {:.0f} ms".format(self.slots[-1]))

    def _start_refusal(self, cause):
        """Say why a start ended, then the service's last error, which every
        live session's missing_scope notice makes a poor cause on its own."""
        if self.last_error is None:
            return cause
        return "{}; the service's last error was {}".format(cause, self.last_error)

    def _session_ms(self, at):
        """Return a monotonic instant on the service's session clock."""
        return (at - self.opened_at) * 1000.0

    async def audio(self, pcm):
        if not self.talking:
            log(self.verbose, "dropping {} bytes of audio that arrived with no "
                              "turn open".format(len(pcm)))
            return
        self.last_activity = time.monotonic()
        out = self.upsampler.feed(pcm)
        if out:
            await self._send({"type": "session.input_audio.append",
                              "audio": base64.b64encode(out).decode()})

    async def talk_end(self):
        if not self.talking:
            return
        self.talking = False
        self.turn["talk_end"] = time.monotonic()
        self.releases[-1] = self._session_ms(self.turn["talk_end"])
        self.last_activity = self.turn["talk_end"]
        log(self.verbose, "talk end at {:.0f} ms".format(
            self._session_ms(self.turn["talk_end"])))
        # How much the model said under this key, none of it played: the
        # talked-over end of a reply, or the start of an answer begun before
        # the key came up.
        dropped_s = round(self.dropped / (LIVE_RATE * 2.0), 2)
        self.trace.append({"at": "talk_end", "event": "talk-end",
                           "dropped_s": dropped_s})
        log(self.verbose, "talk end, {}s of model audio dropped under the key".format(
            dropped_s))

    async def _pump(self):
        """Stream silence at real time whenever the talk key is up."""
        loop = asyncio.get_running_loop()
        due = loop.time()
        while not self.ended.is_set():
            due += CHUNK_S
            await asyncio.sleep(max(0.0, due - loop.time()))
            if self.talking:
                continue
            try:
                await self._send({"type": "session.input_audio.append",
                                  "audio": base64.b64encode(SILENCE).decode()})
            except Exception as exc:                   # noqa: BLE001
                log(self.verbose, "silence pump stopped: {}: {}".format(
                    type(exc).__name__, exc))
                return

    # -------------------------------------------------------------- downlink

    def _mark(self, name, at=None):
        now = at if at is not None else time.monotonic()
        self.turn.setdefault(name, now)
        base = self.turn.get("talk_end")
        if base is None:
            return
        self.down.send_json(frame.MARK, {
            "mark": name, "since_talk_end": round(now - base, 3),
            "tool_calls": self.tool_calls})

    def _flush_transcripts(self):
        heard = self.heard_now.strip()
        said = self.said_now.strip()
        self.heard_now = ""
        self.said_now = ""
        if heard:
            self.down.send_json(frame.TEXT, {"role": "USER", "text": heard})
        if said:
            self.down.send_json(frame.TEXT, {"role": "ASSISTANT", "text": said})

    async def _read_model(self):
        broke = None
        try:
            async for raw in self.ws:
                try:
                    event = json.loads(raw)
                except (TypeError, ValueError):
                    continue
                try:
                    self._handle(event)
                except Exception as exc:               # noqa: BLE001
                    broke = exc
                    break
                if event.get("type") == "session.closed":
                    # The session is over even if the socket stays open, so a
                    # teardown closes the socket rather than asking it to close.
                    break
        except Exception as exc:                       # noqa: BLE001
            log(self.verbose, "model stream dropped: {}: {}".format(
                type(exc).__name__, exc))
            broke = exc
        finally:
            if not self.started.is_set():
                self.start_error = self._start_refusal(
                    "the connection closed before session.started")
            self.ended.set()
            self.started.set()
            if not self.closing and not self.failed:
                if broke is not None:
                    reason = "{}: {}".format(type(broke).__name__, broke)
                    self.failed = True
                    self.turn["failed"] = reason
                    self.down.send_json(frame.NOTICE, {"event": "turn-failed",
                                                       "error": reason})
                else:
                    self.down.send_json(frame.NOTICE, {
                        "event": "session-ended", "reason": self.closed_reason})
                self._record_usage()
            self.turn_done.set()

    def _handle(self, event):
        kind = event.get("type", "")
        self.event_counts[kind] = self.event_counts.get(kind, 0) + 1
        if not kind.endswith(".delta") and len(self.trace) < 200:
            base = self.turn.get("talk_end")
            entry = {"event": kind,
                     "since_talk_end": None if base is None else round(
                         time.monotonic() - base, 3)}
            if kind == "error":
                # Which error, and which command it answered, without its
                # message, so the record shows the live shape of each error.
                error = event.get("error") or {}
                entry.update({k: error.get(k) for k in (
                    "type", "code", "param", "client_event_id")})
            self.trace.append(entry)
            log(self.verbose, "event {}".format(kind))

        if kind == "session.started":
            self.session_id = (event.get("session") or {}).get("id")
            self.started.set()
        elif kind == "session.output_audio.delta":
            pcm = base64.b64decode(event.get("delta") or "")
            if not pcm.strip(b"\x00"):
                # The service streams output audio all session long, and a chunk
                # the model is not speaking in is all zeros. That is not reply
                # audio: counted, a reply never goes quiet and the first audio
                # is silence. A pause inside a reply is never all zeros.
                return
            now = time.monotonic()
            self.last_audio = now
            self.last_activity = now
            if self.talking:
                # The captain is talking over it. What the model said before it
                # heard them is not worth playing into their question.
                self.dropped += len(pcm)
                return
            if "talk_end" in self.turn and "first_audio" not in self.turn:
                self._mark("first_audio")
            self.down.send(frame.AUDIO, pcm)
        elif kind == "session.output_transcript.delta":
            self.said_now += event.get("delta") or ""
            log(self.verbose, "said {!r} at {} ms".format(
                event.get("delta") or "", event.get("start_ms")))
        elif kind == "session.input_transcript.delta":
            words = event.get("delta") or ""
            log(self.verbose, "heard {!r} at {} ms".format(words, event.get("start_ms")))
            self.heard_now += words
            start = event.get("start_ms")
            if isinstance(start, (int, float)):
                self.heard.append((start, words))
            elif words.strip():
                # Words with no time cannot be placed under a talk key, so no
                # handover is guessed from them for the rest of the session.
                self.untimed = True
        elif kind == "session.delegation.created":
            delegation = event.get("delegation") or {}
            if delegation.get("target") == "client" and delegation.get("id"):
                self.pending.add(delegation["id"])
                self._mark("tool_use")
                # The request is what was said under the talk key in force at
                # offset_ms, so it is bound to that key now, before the captain
                # can say anything else. With no offset it cannot be bound.
                offset = event.get("offset_ms")
                log(self.verbose, "delegation {} at {} ms".format(
                    delegation["id"], offset))
                slot = self._slot(offset) if isinstance(offset, (int, float)) else None
                task = asyncio.create_task(self._hand_over(delegation["id"], slot))
                self.handovers.add(task)
                task.add_done_callback(self.handovers.discard)
        elif kind == "session.usage.updated":
            seconds = (event.get("usage") or {}).get("seconds")
            if isinstance(seconds, (int, float)):
                self.usage_seconds = seconds
        elif kind == "session.closed":
            self.closed_reason = event.get("reason")
            seconds = (event.get("usage") or {}).get("seconds")
            if isinstance(seconds, (int, float)):
                self.usage_seconds = seconds
            if not self.started.is_set():
                self.start_error = self._start_refusal(
                    "the session closed ({}) before session.started".format(
                        self.closed_reason))
                self.started.set()
        elif kind == "error":
            # An error event ends nothing by itself. It answers one command that
            # failed, or it is a notice the session goes on after, such as the
            # missing_scope one a key with no Responses Write gets at every
            # start. A session ends with session.closed or the socket closing
            # (OpenAI's "Handle errors and end the session"), and a start that
            # never reaches session.started is refused there, naming this error.
            error = event.get("error") or {}
            detail = "{}: {}".format(error.get("code") or error.get("type") or "error",
                                     error.get("message") or "")
            self.last_error = detail
            refused = str(event.get("client_event_id") or error.get("client_event_id")
                          or "")
            if refused.startswith("answer-"):
                # The answer stays on the client's screen, where its notice
                # already put it; only the voice did not get it.
                self.down.send_json(frame.NOTICE, {
                    "event": "answer-refused", "error": detail,
                    "note_id": self.answers.get(refused)})
            if refused.startswith("records-") and not refused.startswith(
                    "records-counts-"):
                # The records were refused, most likely for length, and a voice
                # with no records answers from nothing. Counts always fit.
                task = asyncio.create_task(self._push_records(counts_only=True))
                self.handovers.add(task)
                task.add_done_callback(self.handovers.discard)
            # A notice answers no command and can come with every session, so
            # it is told once per relay; a failed command is told every time.
            if refused or detail not in TOLD:
                if not refused:
                    TOLD.add(detail)
                log(True, "GPT-Live error {}".format(detail))
                self.down.send_json(frame.NOTICE, {"event": "model-error",
                                                   "error": detail})

    # ------------------------------------------------------------- handover

    def _slot(self, at_ms):
        return max(0, bisect.bisect_right(self.slots, at_ms) - 1)

    def _word_slot(self, at_ms):
        """Return the slot of a word stamped at_ms, allowing for the grid."""
        after = bisect.bisect_right(self.slots, at_ms)
        if (0 < after < len(self.slots)
                and self.slots[after] - at_ms <= TRANSCRIPT_SLACK_MS
                and self.releases[after - 1] is not None
                and at_ms >= self.releases[after - 1]):
            return after
        return max(0, after - 1)

    def _words_in(self, slot):
        return "".join(w for s, w in self.heard if self._word_slot(s) == slot).strip()

    def _request_text(self, slot):
        """Return the request for a delegation bound to a talk-key slot.

        The delegation event carries no task text. The request is every word
        spoken under that talk key, including any said after the model
        delegated, so a request is never cut short, and nothing a handover has
        already taken. What the captain said in the untaken slots before it
        follows, marked as such, because "yes, do that" means nothing to the
        first mate without the question before it. A slot with no words, or one
        already taken, means no request, which is said rather than guessed.
        """
        if slot < self.consumed:
            return ""
        text = self._words_in(slot)[:1000]
        if not text:
            return ""
        earlier = " / ".join(
            t for t in (self._words_in(i) for i in range(self.consumed, slot)) if t)
        if earlier:
            text += "\nEarlier in the call: " + earlier[-600:].strip()
        return text

    async def _hand_over(self, delegation_id, slot):
        """Queue the captain's spoken request, then tell the model what happened."""
        try:
            # The delegation can land before the words it acted on are
            # transcribed, and nothing marks a transcript complete, so the
            # words are read after a fixed wait the model's acknowledgement
            # covers.
            await asyncio.sleep(HANDOVER_WAIT_S)
            # A handover already writing these words to the inbox decides what
            # this one says: queued if it succeeds, a fresh try if it fails.
            for _ in range(300):
                if slot not in self.claimed:
                    break
                await asyncio.sleep(0.1)
            note_id = ""
            if slot is None or self.untimed:
                text = ""
                content = ("Nothing was queued: the service sent no timing for "
                           "the captain's words, so which words were the request "
                           "could not be told. Ask them to say it again.")
            elif slot in self.claimed or slot < self.consumed:
                text = ""
                content = ("Nothing new was queued: that request was already "
                           "handed to the first mate in this call.")
            elif not self._request_text(slot):
                text = ""
                content = ("Nothing was queued: the words of the captain's request "
                           "could not be told apart. Ask them to say it again.")
            else:
                text = self._request_text(slot)
                self.claimed.add(slot)
                try:
                    # Before the note exists, so its reply cannot predate the
                    # cursor the answers are read from.
                    await self.watch.prime()
                    result = await asyncio.to_thread(
                        records.queue_request, text, self.home, self.root,
                        request_id_for(delegation_id))
                    note_id = result.get("note_id", "")
                    # Only what this note took is marked taken, so the next
                    # handover neither repeats it nor loses newer words.
                    self.consumed = max(self.consumed, slot + 1)
                    self.down.send_json(frame.NOTICE, {
                        "event": "queued", "request": text, "note_id": note_id})
                    content = ("Queued for the first mate as note {}. It is not "
                               "done and nothing has started; the first mate picks "
                               "it up at its next check. If the first mate answers "
                               "while this call is open, the app passes you its "
                               "answer on this request; until then, do not guess "
                               "what it will say.".format(note_id or "(no id)"))
                    if note_id:
                        self.watch.expect(note_id, delegation_id, self)
                    if not self.spoken_confirms:
                        content += (" Spoken requests are not confirmed: if it "
                                    "spends money, sends outside the fleet, changes "
                                    "prices or listings, deletes, touches "
                                    "credentials or takes a service down, the first "
                                    "mate asks the captain to confirm on screen.")
                except records.RecordError as exc:
                    content = ("Nothing was queued: the first mate's queue refused "
                               "it ({}). Say so.".format(str(exc)[:200]))
                finally:
                    self.claimed.discard(slot)
            self.tool_calls += 1
            self.tool_names.append("hand_over_to_firstmate")
            if not self.ended.is_set():
                await self._send({"type": "session.commentary.append",
                                  "event_id": "handover-" + uuid.uuid4().hex[:12],
                                  "delegation_id": delegation_id,
                                  "content": content})
            self.commentary_at = time.monotonic()
            self._mark("tool_answered")
        except Exception as exc:                       # noqa: BLE001
            log(True, "handover failed: {}: {}".format(type(exc).__name__, exc))
        finally:
            self.pending.discard(delegation_id)
            self.last_activity = time.monotonic()

    # ----------------------------------------------------------- an answer

    def gone(self):
        """Whether this session can no longer say anything."""
        return (self.ended.is_set() or self.closing or self.retiring
                or self.failed)

    def can_answer(self):
        """Whether the first mate's answer can be said now without talking
        over the captain, a reply in progress, or a reply still to come."""
        if self.gone() or self.talking or self.pending:
            return False
        now = time.monotonic()
        turn = self.turn
        if ("talk_end" in turn and "reply_end" not in turn
                and now - turn["talk_end"] < ANSWER_SETTLE_S):
            return False
        for told in (self.commentary_at, self.answer_at):
            if (told is not None and (self.last_audio or 0) <= told
                    and now - told < COMMENTARY_GRACE_S):
                return False
        quiet = self.options.reply_quiet_ms / 1000.0
        return self.last_audio is None or now - self.last_audio >= quiet

    async def answer(self, delegation_id, note_id, body):
        """Pass the first mate's answer to the model on its request's delegation.

        Returns whether it was sent. The deny list applies to an answer as it
        does to the records: a matching answer is not sent, and the model is
        told it is on the captain's screen instead.
        """
        try:
            withheld = records._denied(records.deny_list(self.home), body)
        except (records.RecordError, OSError, ValueError):
            # A deny list that cannot be read withholds rather than guesses.
            withheld = True
        event_id = "answer-" + uuid.uuid4().hex[:12]
        self.answers[event_id] = note_id
        try:
            await self._send({"type": "session.commentary.append",
                              "event_id": event_id, "delegation_id": delegation_id,
                              "content": answer_content(note_id, body, withheld)})
        except Exception as exc:                       # noqa: BLE001
            log(self.verbose, "answer for {} not sent: {}: {}".format(
                note_id, type(exc).__name__, exc))
            return False
        self.answer_at = time.monotonic()
        self.trace.append({"at": "answer", "event": "answer-sent",
                           "note_id": note_id, "withheld": withheld})
        log(self.verbose, "passed the first mate's answer to note {} to the "
                          "voice".format(note_id))
        return True

    # ------------------------------------------------------------ the clock

    async def _tick(self):
        """End replies by their quiet, and close a session nobody is using."""
        quiet = self.options.reply_quiet_ms / 1000.0
        while not self.ended.is_set():
            await asyncio.sleep(0.05)
            now = time.monotonic()
            turn = self.turn
            # After a handover the model still has to say what the app told it,
            # and the quiet before it starts is not the end of its reply.
            told = self.commentary_at
            spoken_since = told is None or (self.last_audio or 0) > told
            if ("talk_end" in turn and "first_audio" in turn
                    and "reply_end" not in turn and not self.pending
                    and not self.talking
                    and (spoken_since or now - told >= COMMENTARY_GRACE_S)
                    and now - max(self.last_audio or 0, self.last_activity) >= quiet):
                self._mark("reply_end", self.last_audio)
                wire = self.down.first_audio()
                if wire is not None:
                    self._mark("first_audio_wire", wire)
                self._flush_transcripts()
                self.replies += 1
                self.turn_done.set()
            if self.talking and now - turn.get("began", now) >= MAX_TALK_S:
                log(True, "ending a talk key held for {}s".format(MAX_TALK_S))
                self.down.send_json(frame.NOTICE, {"event": "talk-capped",
                                                   "after_seconds": MAX_TALK_S})
                self.talking = False
                turn["talk_end"] = now
                self.releases[-1] = self._session_ms(now)
                self.last_activity = now
            idle = self.options.idle_close
            if (idle and not self.talking and not self.pending
                    and now - self.last_activity >= idle):
                log(self.verbose, "closing the idle session after {}s".format(idle))
                self.retiring = True
                self.down.send_json(frame.NOTICE, {"event": "idle-closed",
                                                   "after_seconds": idle})
                self.closer = asyncio.get_running_loop().create_task(self.close())
                return
            budget = self.options.max_minutes
            if (budget is not None and self.opened_at is not None
                    and self.ledger_before + now - self.opened_at >= budget * 60):
                log(True, "closing the session: the GPT-Live minute budget is spent")
                self.retiring = True
                self.down.send_json(frame.NOTICE, {"event": "budget-spent",
                                                   "max_minutes": budget})
                self.closer = asyncio.get_running_loop().create_task(self.close())
                return


# ------------------------------------------------------------------ self-test


class Sink:
    """Stands in for the client in --self-test: counts audio, keeps the words."""

    def __init__(self):
        self.first = None
        self.bytes = 0
        self.heard = []
        self.said = []
        self.notices = []

    def send(self, kind, payload=b""):
        if kind == frame.AUDIO:
            if self.first is None:
                self.first = time.monotonic()
            self.bytes += len(payload)

    def send_json(self, kind, obj):
        if kind == frame.TEXT:
            text = (obj.get("text") or "").strip()
            if obj.get("role") == "USER":
                self.heard.append(text)
            else:
                self.said.append(text)
        elif kind == frame.NOTICE:
            self.notices.append(obj)

    def arm_turn(self):
        self.first = None

    def first_audio(self):
        return self.first


async def self_test(options):
    """Speak one clip into a real session, print what happened as JSON, and close.

    The record carries the order of every non-audio event the service sent, so
    one run rechecks the protocol facts docs/voice-relay.md lists from the
    first live call.
    """
    with open(options.self_test, "rb") as handle:
        pcm = handle.read()
    sink = Sink()
    session = LiveSession(options, sink, ApiKey(options.key_command, options.verbose))
    await session.start()
    await asyncio.sleep(0.5)
    await session.talk_start()
    step = int(IN_RATE * 2 * CHUNK_S)
    for at in range(0, len(pcm), step):
        await session.audio(pcm[at:at + step])
        await asyncio.sleep(CHUNK_S)
    await session.talk_end()
    try:
        await asyncio.wait_for(session.turn_done.wait(),
                               timeout=options.turn_timeout)
    except asyncio.TimeoutError:
        session.turn["timeout"] = True
    await session.close()
    base = session.turn.get("talk_end")

    def since(name):
        at = session.turn.get(name)
        return None if at is None or base is None else round(at - base, 3)

    print(json.dumps({
        "mode": "self-test",
        "engine": ENGINE,
        "model": options.live_model,
        "read_scope": session.scope,
        "session_id": session.session_id,
        "input_seconds": round(len(pcm) / float(IN_RATE * 2), 3),
        "connect_seconds": session.connect_seconds,
        "tool_calls": session.tool_calls,
        "tool_names": session.tool_names,
        "tool_use_s": since("tool_use"),
        "first_audio_s": since("first_audio"),
        "reply_end_s": since("reply_end"),
        "reply_audio_seconds": round(sink.bytes / float(LIVE_RATE * 2), 3),
        "answered": sink.bytes > 0,
        "timed_out": bool(session.turn.get("timeout")),
        "relay_error": session.turn.get("failed"),
        "heard": " ".join(sink.heard),
        "said": " ".join(sink.said),
        "notices": sink.notices,
        "session_seconds": session.usage_seconds,
        "closed_reason": session.closed_reason,
        "event_counts": session.event_counts,
        "events": session.trace,
    }))
    return 0 if sink.bytes > 0 else 1

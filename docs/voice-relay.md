# The spoken interface

Talk to a voice agent that sits in front of the first mate. It answers questions
about what is happening from the first mate's own records, and when you ask for
real work it says so out loud and queues the request rather than pretending to
do it.

This is step one of three: a spoken round trip that works. Interrupting the agent
mid-sentence and carrying context from one question to the next are step three,
and [what this build does not do](#what-this-build-does-not-do) is explicit about
where the edge is.

The relay has two model ends, and `config/voice-engine` chooses one.
`nova-sonic`, what an absent file means, is the Bedrock session most of this page describes.
`gpt-live` holds one OpenAI GPT-Live session open for the whole conversation, so it can be interrupted and remembers earlier turns; [the GPT-Live model end](#the-gpt-live-model-end) covers what differs.

## The shape

Your laptop captures the audio and plays the reply. This desktop holds the
conversation with the model. Nothing in between needs AWS credentials on the
laptop, which is the whole reason for this shape.

```
laptop                          this desktop                      AWS
------                          ------------                      ---
microphone --> fm-voice-client.py --(ssh)--> fm-voice-relay.py --> Nova Sonic 2
speaker    <-------------------------------------------------      (your region)
                                        |
                                        +--> the first mate's records (read)
                                        +--> fm-inbox.sh note (queue real work)
```

The two ends share one bidirectional byte stream over an SSH exec channel, so
audio and control travel together and need framing. `bin/fm_voice_frame.py` is
the owner of that format and is the only file both machines run.

The relay reads records and queues work. It never changes a project, and the
queueing half is `bin/fm-inbox.sh note`, the same surface the captain's own
out-of-band capture already uses, rather than a second queue.
`bin/fm-inbox.sh` remains the single owner of that queue, including request-id deduplication, receipts JSON, and the primary reply record.

## What it costs in time

Measured on 2026-08-21 against the reviewed relay code, `amazon.nova-2-sonic-v1:0` in `eu-north-1`, on a spoken question that makes the agent read the records before it can answer, which is the slowest ordinary case.
Six runs each, all six answered each way.

| Path | First audio out, seconds | Median |
| --- | --- | --- |
| Direct from this desktop, no relay | 1.165 1.190 1.215 1.250 1.281 1.352 | 1.232 |
| Over the relay, real client and framing | 1.138 1.165 1.171 1.174 1.177 1.283 | 1.172 |

The clock starts the instant the captain stops speaking and stops when the first byte of reply audio arrives.
An earlier measurement of the same question, on the same model and region and also reading the records, put the direct path at 1.164 seconds median over five runs, and this control reproduces it to within the noise floor below.
That measurement is not published here, so read it as corroboration rather than as something to open: the direct column stands as a control on its own, because it was taken in the same pass, on the same clip, model, region and read scope, with only the relay removed.

**The relay's own cost is smaller than this measurement can resolve.**
The relay median lands below the direct control, which does not mean the relay is faster: two direct-control passes twenty minutes apart differ by 0.070 seconds of median, so that is the floor, and framing and the extra process hop are both under it.
The earlier measurement above independently agrees on that floor, spreading 0.087 seconds across its own five runs, and two measurements agreeing on the noise are worth more than one asserting it.
Read the two rows as the same number.

The first pass, on the relay as first written, put it 0.22 seconds behind the control, and that gap read as framing, the process hop and the per-turn reconnect.
It was none of them, and the difference is worth keeping, because a wrong number invites a re-measurement while a wrong cause invites a fix to the wrong part of the relay.
Each relay run is six turns in one session, so a per-turn defect shows up as a step: that pass stepped from 1.229 on turn one to a 1.447 median across turns two to six, and the same step appeared independently on the talk-end-to-tool-request mark, 0.599 rising to 0.730.
The re-measured passes are flat, stepping 0.009 and 0.021.
The 0.22 seconds was the relay resolving AWS credentials again for every turn's session, which review found and fixed: `Credentials` in `bin/fm-voice-relay.py` resolves once, and every later session reuses that answer, so a reconnect costs a reconnect.
This is the second time credential resolution has dominated a voice path's latency on a host like this one, because earlier prototype work measured the local credential helper at about a second per call and found that fixed per-call overhead exceeded the model's own cost.
So it is the first thing to suspect when a spoken path is slower than the model, and it is worth checking that anything new doing per-turn work resolves credentials once rather than once per session.

What the relay figure does NOT include, and could not be measured from here:

- **The SSH hop itself.**
  These runs drove the relay as a local child process, which is the identical relay command with only the `ssh -T <host>` prefix omitted, so the client, the framing, the uplink ordering, the relay, the records read and the handover are all real and only the SSH subprocess is absent.
  Two facts bound what its absence can be hiding.
  A constant transport cost cannot produce the turn-by-turn step that the credential defect produced, and the first pass, which did run over `ssh localhost`, put its own first turn 0.009 seconds above its own direct control.
  Neither of those is a measurement of the SSH path on this code, and neither is offered as one.
- **Your laptop's round trip to this desktop.**
  Add roughly your own round trip time: the audio goes up and the reply comes back, so it lands about once.
- **Microphone capture and speaker output latency.**
  This desktop has no microphone and no speaker, so every measurement used audio files.
  The client reports both device figures in its own output, so your first live run measures them rather than guessing.

So your number is about 1.15 to 1.3 seconds plus your round trip time plus your audio devices.
It is worth saying plainly that this came in under the bottom of the 1.5 to 2.5 second estimate the relay shape was given before it was built.
The safer shape, with no credentials on the laptop, is not the slower one.

## Setting up this desktop

The model is only reachable over HTTP/2 bidirectional streaming, which the AWS
CLI cannot drive and `boto3` cannot either. It needs the experimental SDK, in a
virtual environment of its own:

```
python3 -m venv ~/.fm-voice-venv
~/.fm-voice-venv/bin/pip install aws-sdk-bedrock-runtime
```

Then tell this home which account and model to use.
The relay carries no default for any of these, because a region, a model id and an AWS profile name somebody's account and somebody's choices, and inheriting those from whoever wrote the code is not a sensible way to start talking to a paid API.
Each value is one line in your gitignored `config/` directory, and each has an environment variable that overrides it for a single run.

| File | Environment | Holds |
| --- | --- | --- |
| `config/voice-region` | `FM_VOICE_REGION` | The Bedrock region to open the session in, required. |
| `config/voice-model` | `FM_VOICE_MODEL` | The Nova Sonic model id, required. |
| `config/voice-profile` | `FM_VOICE_PROFILE` | The AWS profile to export credentials from, optional: with no profile the relay uses only credentials that are already in its environment. |
| `config/voice-id` | `FM_VOICE_ID` | The output voice, optional and `matthew` when unset. |

A missing required value refuses with the path to write, so an unconfigured home cannot start the relay by accident, and that configuration is the whole opt-in.
`docs/configuration.md` is the registry for these files.

Check it end to end without a microphone, using a recorded question:

```
cd <your firstmate home>
~/.fm-voice-venv/bin/python bin/fm-voice-relay.py --self-test <clip.pcm>
```

The clip is headerless 16000 Hz mono signed 16-bit little-endian PCM and must end
on speech, not silence. It prints one JSON line: what it heard, what it said, how
long each stage took, whether it answered at all, and, in `relay_error`, what
broke when a turn broke rather than merely going unanswered, so an
infrastructure failure is not read as a slow answer. Feed it a clip that
already ends in silence and it will tell you the timings are measured from the
wrong instant rather than printing a number that looks fast.

## Setting up the laptop

**The audio devices are not verified.** No worker can reach the captain's laptop, so neither the microphone nor the speaker has ever been opened.
Treat the first live run as their test, and expect the device setup to be where it fails.
Everything around them is exercised with files.
That includes the speaker's own byte accounting, the arithmetic deciding which turn a chunk of reply audio is credited to and whose first-audio clock it stamps, which runs against a stub stream in the test suite.
Covering that arithmetic says nothing about how a real output device behaves.

Copy the two files the laptop needs, and install the one dependency:

```
scp <desktop>:<firstmate home>/bin/fm-voice-client.py .
scp <desktop>:<firstmate home>/bin/fm_voice_frame.py .
python3 -m pip install sounddevice
```

`sounddevice` needs PortAudio, which on macOS is `brew install portaudio`. macOS
will ask for microphone permission for whichever terminal you run this from, once.

Then talk:

```
python3 fm-voice-client.py --host <desktop> \
  --relay <firstmate home>/bin/fm-voice-relay.py \
  --relay-python ~/.fm-voice-venv/bin/python
```

The client has no built-in idea of where the relay lives on your desktop, so `--relay` is required and `FM_VOICE_RELAY` sets it once for a shell.

Press Enter to start talking, press Enter again when you have finished. It prints
the timings for each turn as JSON on stdout and everything human on stderr, so
`--runs 5 > runs.jsonl` gives you your own spread to compare against the table
above.

Every record carries `relay_error`, which is null when nothing broke and otherwise names what did.
Where this end is left to infer what happened, it tells the two mid-turn failures apart, because they are not the same fault: a turn that got no reply audio at all says the connection ended, or was lost, or the relay stopped, or the session ended, before that turn was answered, while a turn whose answer had already started playing says the same thing happened before the reply finished.
The second still reads `answered: true`, because sound did reach you and `first_audio_s` is a real measurement of when.
Two other shapes carry neither clause, so do not read the pair above as the whole list: a fault the relay names itself arrives as the relay's own words, which point at the desktop and are kept unaltered because it knows what this end can only guess at.
A reason opening `this end could not handle the relay's reply` is the one that points at your laptop instead, so a healthy relay is not where to look for it.

The exit code is non-zero if any turn went unanswered, if any record carries a `relay_error`, or if the session stopped before it had taken the runs you asked for.
A truncated answer therefore fails the run rather than passing it, so a spread computed from `runs.jsonl` cannot quietly average an infrastructure failure into a latency figure.

If the audio devices are not the ones you want, `--input-device` and `--output-device` take a name or an index.
Neither the client nor this guide can yet tell you which device it resolved, so an unexpected device is diagnosed by trying the other name or index rather than by reading a log line.
If it fails before any audio, add `--verbose` and look for the handshake: a chatty login shell on the desktop printing to stdout is the one failure that looks like a protocol error and is not.

## What it may read

An unconfigured home gets the narrow scope: counts of what is in flight, what is waiting on the captain and what is open for review, with no identifier, title or link assembled at all.
Widening that is one line the captain of those records writes into `config/voice-read-scope` themselves.
Two whole classes of record are excluded at every scope, and excluded by construction rather than filtered on the way out:

- **Finished work in the backlog's done history**, because a spoken "what is
  happening" answer is about open work, and old engagements accumulate there.
- **Free-form note bodies**, because they are written for someone with the whole
  file in front of them, and they are where commercial detail gets quoted.

Only open work and this home's own runtime records are ever assembled.
A task keeps its runtime record until teardown, so the count of workers on deck
and the states beside it still include one whose item is already done; both are a
number and a state word, never anything written in a record.
Verified against the captain's live records on 2026-08-21: every occurrence of
the one customer identifier those records contain sits in finished work or a note
body, so nothing a status answer can say names a customer.
`tests/fm-voice-relay.test.sh` holds that boundary as an executable check, so
widening the reader later fails a test instead of quietly widening what is sent.

Two settings control it, both optional and both in `config/`:

| File | Effect |
| --- | --- |
| `voice-read-scope` | `counts` (the default, and what an absent file means) sends counts only, with no record free text assembled at all. `full` sends counts plus the names, titles and pull request links of open work. |
| `voice-read-deny` | One plain case-insensitive substring per line; `#` comments. Each open item is matched once, against its identifier, its title, its tag values and its pull request link together, and a match is withheld from every list it could have appeared in and reduced to a count, so the agent still says how much is waiting without saying what it is. An absent file means an empty list. |

`voice-read-deny` exists so that one future open item carrying a customer name
can be excluded in a single line rather than by turning the feature off.

On the GPT-Live end, one other text reaches the model: the first mate's reply to a request the captain queued in the call, which is written for the captain and passed on so the voice can say it.
The read scope does not govern it, because it is not read from the records, but the deny list does: a reply that matches is not sent, and the voice is told the answer is on the captain's screen.
[The GPT-Live model end](#the-gpt-live-model-end) says when a reply is passed on.

The wider scope is not free. Measured on 2026-08-21 on the same question, on the
relay as first written, so compare the two sides with each other rather than with
the table above: the wide answer is 2872 bytes against 445, and it costs both time
and consistency, at 1.348, 1.866 and 2.273 seconds against 1.351, 1.299 and 1.376.
If the spoken answer only ever needs to be "three jobs running, two decisions
waiting", `counts` is faster and steadier as well as narrower.

An unreadable or misspelled `voice-read-scope` refuses rather than falling back
to the wider setting, because falling back would widen what is sent on the
strength of a typo.

## Push to talk, and the setting that refuses

Push to talk is the default: the microphone is closed until you ask for it. That
is `$0.0101` per minute against `$0.0151` for an open microphone, and it is the
setting nobody has decided yet, so this build does not choose the expensive one
on the captain's behalf.

`--listen open-mic` exists as a setting and refuses at startup today.
An open microphone needs something to decide when you stopped speaking, and the client has no end-of-speech detection, so the mode would open a turn, stream audio forever and never mark a boundary, which leaves the relay appending to a session that has already answered.
That detection belongs with carrying context across turns, which is step three, so the flag refuses before it opens an SSH connection or spends anything rather than half working.
The setting stays where it is so that turning it on later is a small change rather than a new flag.

## One turn per session, and what that gives up

The relay reconnects to the model at the start of each turn. That is not
tidiness, it is a measured requirement.

A second question inside a session that has already answered one is treated as an
interruption, unconditionally: the model raises it the instant the audio block
opens. Waiting does not help. Six consecutive turns were tried with no wait, with
a wait until all the reply audio had arrived, and with a wait of the reply's full
spoken duration on top of that. Every one interrupted every second turn. Worse,
an interrupted turn that needs to read the records is lost outright: the model
asks for the records, takes them, and then never answers at all.

Reconnecting costs 0.02 seconds and happens while the captain is pressing the
talk key rather than while they are waiting for a reply, so it is invisible. With
it, six turns in a row all answered.

The same path covers a session the model ends on its own, mid-conversation: that
costs the turn it was in and not the relay, and the next talk key builds a
replacement. Either way the client hears about it at once rather than waiting out
the whole reply timeout in silence.
A turn still waiting for its answer when either happens names why in its own `relay_error`, and [setting up the laptop](#setting-up-the-laptop) describes those reasons.

**What it gives up is memory.** Every question starts fresh, so "and what about
that one" will not work. Carrying context across turns means handling
interruption properly, which is step three.

## Two traps worth keeping

Both cost real time to find the first time. The code comments own the detail;
these are the shapes.

1. **The end of a reply is not the event that says the reply ended.** The obvious
   completion event never arrives on its own. The real end is the content-end
   event carrying an end-of-turn reason.
2. **A clip with no trailing silence is never answered.** The model truncates it
   and waits forever. The relay appends 400 ms of silence. Measured, this is a
   content requirement and not a timing one: 0 ms and 100 ms were never answered,
   while 200, 300, 400 and 800 ms all answered inside the same spread, because the
   padding is sent as fast as the socket takes it. 400 ms is free margin above the
   floor where answers start.

## What this build does not do

- **Interrupting the agent mid-sentence.** Nova Sonic supports it, measured, on
  both model versions, so the capability is there when it is wanted. The concrete
  thing step three has to solve is the interruption finding above: today any
  second question in a session is treated as an interruption, and an interrupted
  turn that reads the records produces no answer at all.
- **Remembering the last question.** See above.
- **Doing any project work.** Real work is queued for the first mate and the
  agent says so out loud. It has no tool that changes a project.

The first two hold for the Nova Sonic end only: the GPT-Live end below does both.

## The GPT-Live model end

`config/voice-engine` set to `gpt-live` puts OpenAI's full-duplex speech model behind the same relay, client, records reader and handover.
`bin/fm_voice_live.py` owns it, and its header holds the protocol detail.

**What differs from Nova Sonic.**

- **One session for the whole conversation:** the model keeps earlier turns in mind, and nothing reconnects per turn.
- **Interrupting works:** press Enter while it is talking: the client drops the reply it has not played yet, and the relay opens your turn at once.
  While the talk key is held the relay drops the model's audio, and the model, which listens while it speaks, hears you and stops.
  Push to talk stays the only mode, because an open microphone near desk speakers lets the model hear itself.
- **Records arrive as context, not a tool call:** GPT-Live has no function tools of its own, so the relay appends the same status answer the reader allows as silent context (`session.thinking.append`) when the session starts and again at every talk key.
  The read scope and the deny list apply unchanged.
- **Handover is client delegation:** when the model decides you asked for real work it delegates to the relay, which queues the words you spoke under that talk key with `bin/fm-inbox.sh note --request-id voice:<delegation id>` and tells the model the note is queued.
  The model says so in its own words and does not read the note id out; the client's `handed to the first mate:` line shows the words queued, and the turn record's `queued_note` carries the note id.
  No backend text model is involved, so there is no second bill, and the key needs Live access only.
  A key without Responses access gets a `missing_scope` notice at every session start, because GPT-Live's history compaction needs that access; the session goes on, the relay reports the notice once, and a session that closes after 180 idle seconds does not need compaction.
- **The first mate's answer, in the same call:** when the first mate answers a spoken request with `bin/fm-inbox.sh reply`, the relay finds the reply in `bin/fm-inbox.sh receipts` and passes it to the model with a second `session.commentary.append` on the request's delegation id, so the voice says it in the same call.
  It waits for the captain's key to be up and the voice to be quiet, so the answer does not talk over a question or a reply.
  The relay looks every `--answer-poll` seconds, 3 by default, and only while an answer is awaited, for at most `--answer-wait` seconds, 1800 by default, after the request was queued.
  While it waits, the voice has been told the request is queued and not done, and not to guess the answer.
  Waiting never counts as activity and never opens a session, so an idle session still closes after `--idle-close` seconds.
  The client prints every answer on a `the first mate answered` line, and that line, not the voice, is the record, as the `handed to the first mate:` line is for the request.
  An answer that comes after the session that queued its request closed is printed only, marked as not spoken, and a later session does not say it, because it was not told of the request.
  A turn the model has still not answered 15 seconds after the key came up is ended, unanswered, before an answer is said, so the answer is not counted as that turn's reply.
  An answer that comes after the client disconnected stays in the note's reply record, where `bin/fm-inbox.sh receipts` shows it.
  For a recorded run, `--wait-answers <seconds>` keeps the client's call open after its last turn until each queued request is answered or its wait ends; typing `q` stops without waiting, and the Nova Sonic end, which has no answer watch, is never waited on.
  The client copy on the laptop needs this version for the answer lines.
  Offline tests cover all of this against the stand-in; whether GPT-Live speaks a second commentary on a delegation it already answered is shown only by a live call.
- **The trial rule:** every spoken note opens with "[voice: spoken, not confirmed]" ahead of your words: speech is never your word on an ask-first item, such as spending money, a send outside the fleet, prices, listings, a delete, credentials or taking a service down.
  The voice may discuss and queue one, and it says the first mate will ask you to confirm on screen.
  `config/voice-spoken-confirms` set to `yes` is the one switch that drops the clause, and it applies to both model ends.
- **Billing is per session second**, talking or not, at the rate on OpenAI's pricing page.
  A session with nobody talking closes after `--idle-close` seconds, 180 by default, and the next talk key opens a fresh one.
  A talk key held for 90 seconds is released for you, so a forgotten key cannot stream the room.
  Each session's seconds are appended to `state/voice-live-usage.jsonl`, and `config/voice-live-max-minutes` refuses a new session once that ledger reaches it and closes an open one when it would pass it.

**Setting it up on the relay host.**
The relay needs a Python with `websockets` 13 or later.
On a host whose packages `~/nix` owns, use a Nix Python, `python3.withPackages (ps: [ ps.websockets ])`, and pass its `bin/python` wherever this page says `~/.fm-voice-venv/bin/python`; do not create a venv or run pip there.
On any other host:

```
python3 -m venv ~/.fm-voice-venv
~/.fm-voice-venv/bin/pip install 'websockets>=13'
```

Then write the settings into the home's `config/`; [`docs/configuration.md`](configuration.md) is their registry.
`voice-live-model` and `voice-live-key-command` are required and have no default, because both name somebody's account.
The key command prints the API key on its stdout, runs once per relay with that stdout a pipe, and the key stays in the relay's memory: never in argv, a log line, a notice or the ledger.

Check it without a microphone, from the home, with a recorded question:

```
~/.fm-voice-venv/bin/python bin/fm-voice-relay.py --self-test <clip.pcm>
```

On this end the record also carries `events`, the order of every non-audio event the service sent with each error's `type`, `code`, `param` and `client_event_id`, how much model audio was dropped under each talk key, and `session_seconds`.
`--verbose` also logs each talk key, each transcribed word and each delegation on the session clock.

**Talking to it:** the client is the one in [setting up the laptop](#setting-up-the-laptop), and the ready line says when the talk key can interrupt.
`--runs 0` takes turns until you type `q` and Enter, and its per-turn JSON records belong in a file, as in `--runs 0 > voice-runs.jsonl`.

**What the first live call showed** (2026-12-04, `gpt-live-1.1`, three recorded questions through the real client and relay):

- The session starts with `session.start` and answers `session.started` before the relay sends anything else.
  An `error` event can come first, and it is not a refusal: OpenAI's session guide says an error answers one failed command or is a notice, and a session ends only with `session.closed` or the socket closing.
  The relay refuses a start only when the session ends or times out before `session.started`, and says why it ended before the service's last error, because every session on a key without Responses access opens with the `missing_scope` notice.
  A notice is reported once per relay, and an error that answers a failed command is reported every time.
- The service streams output audio all session long, in 100 ms chunks that are all zeros while the model is silent; a pause inside a reply is never all zeros.
  The relay drops the zero chunks, so a reply ends when no other audio has come for `--reply-quiet-ms`, 900 by default, the first-audio time is the first spoken sound, and an unused session reaches its idle close.
- Silence streamed between key presses lets the model tell you have stopped: every question was answered, with first audio 0.45 to 1.0 seconds after the key came up.
- The model stops speaking when you talk over it: an interrupted answer said nothing after the next key went down, and after each key came up the first words played were the new answer.
- The model delegated for the request and not for the status questions.
- `session.input_transcript.delta` carries `start_ms` and `session.delegation.created` carries `offset_ms`, both on session time, in milliseconds since the session opened, not on input audio sent.
  `start_ms` is floored to a 200 ms grid, so the first word under a key can be stamped just before the key went down.
  The relay places each talk key on the session clock, gives a word stamped up to 250 ms before a key went down to that key when the key before it had already come up, and still queues nothing but asks for a repeat when either field is missing.
- `session.commentary.append` on the delegation id makes the model say the request is queued and not done, in its own words and without the note id.
- `session.usage.updated` and `session.closed` carry `usage.seconds`, and the ledger records the server's figure.
- With clips fed at true speed, the voice said a request was queued only after a real delegation.
  Once, when the clips reached it at under half speed, the model said a request was queued without delegating, so nothing was queued: the client's `handed to the first mate:` line, not the voice, is the record of what was queued.

The client feeds a recorded clip on a deadline, because on a host whose sleeps wake late, one sleep per 100 ms chunk fed the clips at under half speed and the model answered into the gaps.
The microphone and speaker are still unverified; [setting up the laptop](#setting-up-the-laptop) says why.

## Cost

`$0.00293` per exchange, derived from the first pass's token counts and session seconds, which is roughly a dollar for three hundred and forty questions.
The re-measured exchange is about a quarter of a second shorter, worth about `$0.00004` at the session rate below, so the figure is unchanged at the precision it is quoted to.
Push to talk is `$0.0101` per minute of session against `$0.0151` with an open microphone.

Text in and out is materially dearer on this model version than the one it
replaces, so a long system prompt or a large record answer is a real cost as well
as a real delay. That is the second reason the reader caps its lists rather than
sending every row.

## Owners

| Concern | Owner |
| --- | --- |
| Wire format between the two machines | `bin/fm_voice_frame.py` |
| The relay, the model session, the tools | `bin/fm-voice-relay.py` |
| The laptop end, capture and playback | `bin/fm-voice-client.py` |
| The GPT-Live model end | `bin/fm_voice_live.py` |
| What may be read, and queueing real work | `bin/fm_voice_records.py` |
| The queue the handover writes to | `bin/fm-inbox.sh` |
| The boundary as an executable check | `tests/fm-voice-relay.test.sh` |
| The GPT-Live end against a stand-in | `tests/fm-voice-live.test.sh` |

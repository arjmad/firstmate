2026-11-28: Arjun picked "All six (Recommended)" on the helm context selector, whose fifth item lets the background supervision side acknowledge captain inbox notes that need no action, because each such note cost the helm a full turn.
He set two limits in the same spec: a note is silent only when its producer set an explicit machine-readable marker in the note header, never inferred from its prose, since the 11-28 mail digest looked routine and carried a card charge he had to hear about; and a repeat alert is silent only when its key matches an alert already acknowledged and still open.
Decision: `bin/fm-inbox.sh note` acknowledges such a note deterministically when it saves it, with no wake and no model turn, and records one visible routine outcome in the supervision outcome store so the helm's next drain lists it.
Why not an engine turn: the supervision host's offer rule keeps every `check:` wake main's, and routing marked notes to the engine would put a model in front of the prose the spec forbids judging; the deterministic path needs no offer-rule change.
The silent path runs only where that routine row reaches main (a live session-lock holder whose ancestry names a non-Pi harness, on a home that runs the supervision host); everywhere else, and on any failed step, the note is announced as before.
"Still open" means firstmate acknowledged a note with the key through `drain --ack` less than a day ago and no clear note for the key arrived since, so a still-firing alert reaches the helm at least once a day.
The producers live in the jobs repository, which sets the markers in a companion change; until it does, every note reaches the helm as today.
No upstream proposal: the producers and their markers are this fleet's.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| `fm-inbox.sh note --no-action`, `--alert-key`, `--alert-clear` acknowledge a marked note or a repeat of an open alert without a wake and record a visible routine outcome; `drain --ack` opens a keyed alert | `bin/fm-inbox.sh` (header, `silent_ack_note`, `silent_ack_presented`, alert helpers, `finish_note_result`, `cmd_note`, `cmd_drain`), `tests/fm-inbox.test.sh`, `docs/scripts.md` | `bin/fm-inbox.sh` (header, `finish_note_result`, `cmd_note`, `cmd_drain`), `tests/fm-inbox.test.sh`, `docs/scripts.md` | carried | 7db22176 |

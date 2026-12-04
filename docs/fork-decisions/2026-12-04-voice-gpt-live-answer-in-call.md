2026-12-03: The captain, trying a voice chat with the helm over GPT-Live, wanted the helm's reply spoken back; the trial plan's slice 3 does that through the fm-inbox reply record rather than a second channel.
The relay waits for the first mate's `bin/fm-inbox.sh reply` on the note it queued, read through `bin/fm-inbox.sh receipts`, and passes it to the model on the same delegation id while the session is open; the client's printed line stays the record, so an answer after the session closed is printed, not spoken, and opens no session.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The GPT-Live end waits for the first mate's answer to each queued request and passes it to the voice on the same delegation, bounded in time and never counted as activity | `bin/fm_voice_live.py` (`AnswerWatch`, `answer_content`, `instructions`, `LiveSession.__init__`, `_hand_over`, `_handle`, `_teardown`, `gone`, `can_answer`, `answer`) | none | carried | 01ad11c8 |
| The relay shares one answer watch across its sessions, stops it when the client goes, and takes `--answer-poll` and `--answer-wait` | `bin/fm-voice-relay.py` (`new_session`, `renew`, `serve`, `parse_args`) | `bin/fm-voice-relay.py` | carried | 01ad11c8 |
| The fm-inbox reply records are read through receipts and matched by note id | `bin/fm_voice_records.py` (`read_answers`) | `bin/fm_voice_records.py` | carried | 01ad11c8 |
| The client prints each answer and can wait for answers after its last turn | `bin/fm-voice-client.py` (`_downlink`, `_settle`, `_wait_answers`, `run`, `parse_args`) | `bin/fm-voice-client.py` | carried | 01ad11c8 |
| The stand-in speaks or refuses a later commentary, and the answer path is tested offline | `tests/fm-voice-live.test.sh` | none | carried | 01ad11c8 |
| The doc says how an answer reaches the call and that the deny list applies to it | `docs/voice-relay.md` (What it may read, The GPT-Live model end) | `docs/voice-relay.md` | carried | 01ad11c8 |

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The GPT-Live end follows what the first live call showed: an error event is not a refusal, all-zero output audio is not reply audio, talk keys sit on the session clock with slack for the 200 ms transcript grid, and the reader ends on `session.closed` | `bin/fm_voice_live.py` (`LiveSession._handle`, `_read_model`, `_open`, `talk_start`, `talk_end`, `_word_slot`, `_start_refusal`, `_tick`) | none | carried | 5091e530 |
| The client feeds a recorded clip on a deadline, so sleeps that wake late do not slow it | `bin/fm-voice-client.py` (`FileCapture.begin_turn`) | `bin/fm-voice-client.py` | carried | 5091e530 |
| The stand-in and the client tests follow the live protocol and the late-sleep host | `tests/fm-voice-live.test.sh`, `tests/fm-voice-relay.test.sh` (file capture pacing) | `tests/fm-voice-relay.test.sh` | carried | 5091e530 |
| The doc records what the first live call showed and the Nix Python for a `~/nix` host | `docs/voice-relay.md` (The GPT-Live model end) | `docs/voice-relay.md` | carried | 5091e530 |

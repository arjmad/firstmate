| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| A real-Herdr suite drops an inherited `FM_HOME` with the pane identity, so a run from a secondmate's agent pane still labels its primary workspace `firstmate` | `tests/herdr-test-safety.sh` (`herdr_forget_inherited_pane`), `tests/fm-backend-herdr.test.sh` (`test_forget_inherited_pane_drops_an_inherited_secondmate_home`) | `tests/herdr-test-safety.sh`, `tests/fm-backend-herdr.test.sh` | carried | f6e4915f |

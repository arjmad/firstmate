2026-12-12: Codex, working under Arjun's direction to improve the fleet's context and ecosystem, found transfer gaps in Fleet Tasks, and firstmate dispatched the fix.
Decision: the orphan check never writes to Fleet Tasks; a row it files stays open there in its own lane, under its one id.
Why: the orphan check used to close each row it filed as done, and the backlog.md re-import never reopens a closed row (apps/tasks `policy.js` `normalizeImportUpdate` holds it `closed_in_store`), so the migration left five ship rows closed as if delivered.
A transfer proves only the handoff, so a row's outcome is set only where its work runs: verified (done with its proof) or declined (dropped) by firstmate's own close; until then it stays unresolved.
This supersedes the "marked done there" part of [2026-12-10-fleet-tasks-orphan-filing](2026-12-10-fleet-tasks-orphan-filing.md).
It also supersedes the close refusal in [2026-12-11-fleet-tasks-homes](2026-12-11-fleet-tasks-homes.md): with no close to refuse, the check no longer sends `x-fleet-expected-home`.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The orphan check only reads Fleet Tasks: neither a fresh filing nor a later run that finds the row already filed closes the store row, and the run summary says filed rows stay open | `bin/fm-ft-orphans.sh` (`get`, main loop; `mark` removed), `tests/fm-ft-orphans.test.sh` (`test_a_transfer_never_closes_the_fleet_tasks_row`, `test_new_orphan_filed_once_and_left_open`, `test_a_row_handed_off_mid_run_is_left_alone`, `test_session_start_hook`) | none | carried | 5091e530 |
| Session start's comment and the configuration and scripts pages say the check only reads Fleet Tasks | `bin/fm-bootstrap.sh` (deferred network half comment), `docs/configuration.md` ("Fleet Tasks orphan filing"), `docs/scripts.md` | `bin/fm-bootstrap.sh`, `docs/configuration.md`, `docs/scripts.md` | carried | 5091e530 |

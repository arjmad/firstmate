2026-12-10: Arjun, in the T3 backlog thread, chose to push the Fleet Tasks cutover now ("Push the cutover now") rather than make the Fleet Tasks MCP read-only or remove it from the kits.
Until the fresh re-import makes `data/backlog.md` read-only, a row an agent files only in Fleet Tasks must still reach this backlog, so session start carries such rows here.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| Rows agents filed only in Fleet Tasks are filed into this backlog and marked done there, by an opt-in check | `bin/fm-ft-orphans.sh` (new), `tests/fm-ft-orphans.test.sh` (new) | none | superseded by #441 | 5091e530 |
| Session start's deferred half runs that check when `config/fleet-tasks-orphans` exists, printing filings, failures and outages as `FT_ORPHANS:` lines and the rest as `BOOTSTRAP_INFO` | `bin/fm-bootstrap.sh` (deferred network half, before the state archive) | `bin/fm-bootstrap.sh` | superseded by #441 | 5091e530 |
| The opt-in file, the script's row and the helm's handling of its lines are documented | `docs/configuration.md` ("Fleet Tasks orphan filing"), `docs/scripts.md`, `.agents/skills/bootstrap-diagnostics/SKILL.md` (trigger list, `FT_ORPHANS` entry) | `docs/configuration.md`, `docs/scripts.md`, `.agents/skills/bootstrap-diagnostics/SKILL.md` | superseded by #441 | 5091e530 |

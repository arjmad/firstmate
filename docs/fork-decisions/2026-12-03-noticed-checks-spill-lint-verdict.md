2026-12-03: three noticed rows, each fixed in its owner.
Decision: the checks step says a just-readied PR's watch can exit 0 on the draft run's results, so it is green only once the runs the ready event started have finished, and a blocked `merge_state` is waited on instead of re-watched, because the watch returns at once while nothing is pending.
Decision: `pi` and `pi-signed` work never spills to a remote secondmate, as the 2026-12-01 record already keeps it home under a first rule; the intake rule now passes the launch harness on every placement check.
Decision: `bin/fm-lint.sh` ends its stdout with a PASS or FAIL line, because a pipe through `tail` drops the exit status and left a passing workflow line last.
No upstream proposal yet: the spill and the fork's draft gate are fork-only, and the lint line is small enough to offer upstream with the next batch.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The checks step guards a just-readied PR's skipped runs and waits out a blocked `merge_state` | `.agents/skills/crewmate-delivery-protocol/SKILL.md` ("Checks"), `tests/fm-dod-lib.test.sh` | `tests/fm-dod-lib.test.sh` | carried | f6e4915f |
| A Pi harness never spills to a remote secondmate, and the intake rule passes the harness | `bin/fm-intake-spill.sh` (header, spill verdict), `tests/fm-intake-spill.test.sh`, `docs/task-lifecycle.md` (Intake and authority), `docs/configuration.md` "Intake spill" | `docs/task-lifecycle.md`, `docs/configuration.md` | carried | f6e4915f |
| `bin/fm-lint.sh` ends its stdout with a PASS or FAIL line | `bin/fm-lint.sh` (header, final verdict), `tests/fm-lint.test.sh`, `.agents/skills/firstmate-coding-guidelines/SKILL.md` (Repo style rules) | `bin/fm-lint.sh`, `tests/fm-lint.test.sh`, `.agents/skills/firstmate-coding-guidelines/SKILL.md` | carried | f6e4915f |

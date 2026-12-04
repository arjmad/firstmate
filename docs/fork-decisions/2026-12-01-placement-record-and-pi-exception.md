2026-12-01: Arjun approved deep-audit items a1-74, x-19 and a5-100 at his helm walk of the 2026-12-01 audit: where a task ran was deleted with its task record at teardown, an override skipped the worker cap without showing it, and the first rule sent Pi work to a secondmate with no Pi sign-in.
Decision: teardown keeps a recorded placement or override as one line in `state/placement.log`, because nothing counted done-archive rows and the pending-close replay record allows no free-text note.
`--placement-override` prints the home's live worker count against `workers` and warns past it, refusing nothing.
A `pi` or `pi-signed` launch stays in the main home under a first rule with no probe and records `placement=harness`, until Pi is set up on the first-rule secondmate.
No upstream proposal yet: the `first` placement rule is itself fork-only.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| Teardown appends a task's recorded placement and override to `state/placement.log`, once per incarnation | `bin/fm-teardown.sh` (header, `teardown_log_placement`), `tests/fm-teardown.test.sh` (placement log case), `docs/configuration.md` (state listing, Intake spill), `.agents/skills/operational-home-layout/SKILL.md` (state listing) | `bin/fm-teardown.sh`, `tests/fm-teardown.test.sh`, `docs/configuration.md`, `.agents/skills/operational-home-layout/SKILL.md` | carried | 01ad11c8 |
| `--placement-override` prints the live worker count against `workers` and warns past it | `bin/fm-spawn.sh` (header, override cap line), `tests/fm-spawn-placement.test.sh` | `bin/fm-spawn.sh` (header) | carried | 01ad11c8 |
| A Pi or pi-signed launch stays in the main home under a first rule and records `placement=harness` | `bin/fm-intake-spill.sh` (header, `--harness`, harness exception), `bin/fm-spawn.sh` (header, placement gate, task record), `tests/fm-intake-spill.test.sh`, `tests/fm-spawn-placement.test.sh`, `docs/configuration.md` "Intake spill", `docs/task-lifecycle.md` (Intake and authority) | `bin/fm-spawn.sh` (header, task record), `docs/configuration.md`, `docs/task-lifecycle.md` | carried | 01ad11c8 |

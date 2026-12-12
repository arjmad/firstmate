2026-12-05: Arjun approved deep-audit item a7-52 ("close hermes-desktop-fafnir-restore-1204; build released-call auto-close").
That row was a released captain call the helm carried out on 2026-12-04 with no row of its own, left unheld in the ready list after the restore was checked; the 2026-12-01 audit's a7-41 found three such calls, and that audit's picks held its code half "only on recurrence, per his 11-22 rule", so a7-52 is that recurrence.
Decision: when a landed task's row names a released captain call on its `Covers:` line and the teardown proved the task's own PR merged, teardown closes that call through `bin/fm-captain-hold.sh carried` instead of only naming it, and prints a `covered-closed:` line.
`carried` closes the call only while it is queued, of kind captain, holds nothing, its newest resolution is a release, its owner is `fleet`, and it is not the task's own row; any other covered row keeps today's `covers:` line, so a call he took back keeps his step.
The link is the `Covers:` line, which the helm writes on the follow-up's row when the released call's work runs under another id; a call carried out under its own id already closes with its own teardown.
Not built: a call the helm carries out with no follow-up row of its own, as the 12-04 hermes restore was, and a follow-up a secondmate lands, whose merged line the main home's `close-handed-off` reads; both still close by hand.
This extends [2026-11-26-landing-covers.md](2026-11-26-landing-covers.md), whose teardown closed no covered row itself.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| `carried` closes a released captain call a landed follow-up carried out | `bin/fm-captain-hold.sh` (header, `command_carried`) | none (fork file) | carried | 5091e530 |
| Teardown closes a covered released call and names the rest | `bin/fm-teardown.sh` (`teardown_covers_report`), `bin/fm-backlog-row-lib.sh` (header), `tests/fm-teardown.test.sh` (`test_teardown_closes_a_released_call_its_row_covers`) | `bin/fm-teardown.sh` | carried | 5091e530 |
| A released call's follow-up row names the call it carries | `.agents/skills/captain-hold-lifecycle/SKILL.md`, `.agents/skills/ship-landing/SKILL.md`, `docs/task-lifecycle.md` "Backlog contract" | `.agents/skills/ship-landing/SKILL.md` | carried | 5091e530 |

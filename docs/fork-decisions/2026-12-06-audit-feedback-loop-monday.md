2026-12-06: Arjun chose on 2026-12-05 to replace the full deep-audit sweep with a feedback loop after deep audit 5 (cade's `skills/fleet-audit/references/procedure.md`, "Shape after deep audit 5"), and left its cap values, day and inputs to firstmate.
Decision: the Monday open-items sweep runs the weekly health review as one more duty, every review opens with a scorecard line against the 2026-12-05 baseline, and a deep sweep starts only when the last one's rows are closed and the queued backlog is under a cap of 250 rows.
A finished task's closing `Noticed:` line becomes a backlog row only on its second sighting: `bin/fm-noticed.sh collect` records the first one, and filing its slug again files the row carrying it.
This changes [2026-12-04-teardown-files-noticed-lines.md](2026-12-04-teardown-files-noticed-lines.md) for the `Noticed:` line only; its `Idea:` line, and teardown's kept-checkout and home-patch rows, still file at once.
Why: about 40% of each audit board repeated an older finding, and 332 rows were queued on 2026-12-05.
No upstream proposal: the noticed queue is this fork's own patch.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| `collect` records a `Noticed:` line as a first sighting, `file` carries it into the row on the second, and `sightings` lists or drops them | `bin/fm-noticed.sh` (header, `first_sighting`, `cmd_file`, `cmd_collect`, `cmd_sightings`), `tests/fm-noticed.test.sh`, `tests/fm-teardown.test.sh` (`test_scout_teardown_files_what_it_noticed`, `test_scout_teardown_names_a_line_it_could_not_file`) | none (fork files) | carried | 649502a4 |
| The scorecard line | `bin/fm-scorecard.sh`, `tests/fm-scorecard.test.sh` | none (fork files) | carried | 649502a4 |
| The health review, scorecard, baseline and drain before discover | `.agents/skills/noticed-queue/SKILL.md`, `.agents/skills/noticed-queue/references/feedback-loop.md` | none (fork files) | carried | 649502a4 |

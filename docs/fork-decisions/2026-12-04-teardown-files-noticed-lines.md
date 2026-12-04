2026-12-04: deep-audit item a1-77, a routine noticed item firstmate fixes on its own, found that a finished task's closing `Noticed:` and `Idea:` lines could vanish at teardown.
Teardown printed them for whoever ran it to file, but the supervision branch reports only `covers:` lines and park's detached cleanup forwards only those, so the lines of every task those paths closed reached no row; on Fafnir, six 11-26 and 12-01 audit tasks the branch tore down left lines no row names as its source.
Decision: `bin/fm-noticed.sh collect` files each line itself, as the routine noticed row `noticed-left-by-<task>` or the held idea `idea-left-by-<task>`, and teardown prints each outcome as a `noticed-queue:` line; firstmate still folds a duplicate or adds `--now` or `--call` when it reads one.
A line that cannot be filed is printed `noticed-queue: unfiled:` with a warning, and the branch prompt and park's land outcome carry that line on, so a loss is visible; the teardown still succeeds.
This extends [2026-10-27-noticed-queue.md](2026-10-27-noticed-queue.md) the way [2026-11-20-teardown-files-kept-checkouts.md](2026-11-20-teardown-files-kept-checkouts.md) did: teardown is firstmate's own step, so firstmate stays the only writer.
No upstream proposal: the noticed queue is this fork's own patch.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| `collect` files a finished task's lines and names each outcome, or the line it could not file | `bin/fm-noticed.sh` (header, `short_title`, `cmd_collect`), `tests/fm-noticed.test.sh` (`test_collect_reads_the_report_then_notes`, `test_collect_names_a_line_it_could_not_file`) | none (fork files) | carried | 01ad11c8 |
| Teardown prints each filed or unfiled line and warns on a line it could not file | `bin/fm-teardown.sh` (noticed block), `tests/fm-teardown.test.sh` (`test_scout_teardown_files_what_it_noticed`, `test_scout_teardown_names_a_line_it_could_not_file`) | teardown's final report | carried | 01ad11c8 |
| An unfiled line rides the branch's cleanup report and park's land outcome | `bin/fm-branch-prompt.sh` (landed-PR and completed-scout cleanup), `bin/fm-park.sh` (`cmd_land`), `tests/fm-branch-supervision.test.sh`, `tests/fm-park.test.sh` (`test_land_outcome_carries_open_covered_rows`) | none (fork files) | carried | 01ad11c8 |
| The noticed queue says how firstmate checks a row teardown filed | `.agents/skills/noticed-queue/SKILL.md` (Filing) | none (fork file) | carried | 01ad11c8 |

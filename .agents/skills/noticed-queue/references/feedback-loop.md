# Audit feedback loop: health review, scorecard, drain before discover

Arjun chose on 2026-12-05 to replace the full deep-audit sweep with a feedback loop after deep audit 5, whose walk ended that day.
Cade's `skills/fleet-audit/references/procedure.md` "Shape after deep audit 5" owns the loop's five steps and why.
This file owns firstmate's three parts of it: the weekly health review (step 2), the scorecard (step 3), and drain before discover (step 5).
The ruling-copy step (step 1) lives in the skills store's `fleet-memory`, and the monthly deep sweep (step 4) in cade's procedure.

## Weekly health review

The Monday open-items sweep scout runs it as one duty (the noticed-queue skill's Monday list names it).
It finds the classes of problem the continuous checks (the daily canary, the two reviews on every PR, the noticed queue) let through this week, and turns each into a check.

Inputs, all for the 7 days before the sweep:

- **Merged PRs** of each project `bin/fm-effort-split.sh` reads, over the same week it reads, the last full Monday-to-Sunday UTC week (`gh pr list --repo <owner>/<repo> --state merged --limit 1000 --search "merged:<monday>..<sunday>"`, naming a repository that returns 1,000 as cut short), read for fixes that patch one instance of a problem seen before.
- **Canary reds**: the `FAIL` and `failing` lines of each day's daily canary log on Heimdall (`~/Library/Logs/daily-canary/canary-<date>.log`), grouped by check.
- **Rows that came back**: rows with a `Seen again` or `Back` line dated in the week, rows filed in the week that carry a `First seen` line (a second sighting) or came back from the Done archive, the waiting first sightings (`bin/fm-noticed.sh sightings`), and the newest audit board's rows with a `prior_id`.
- **Calls waiting on Arjun**: the queued `captain` rows and `bin/fm-noticed.sh waiting`, read for calls that wait on the same missing rule.

Output: at most 10 items, ranked by what each would stop recurring.
Each item fixes a class, never one instance: a check (a test, a lint, a canary check or a gate), a deletion (of a part, a copy or a rule), or one owner for a rule that has several copies.
Each names its class, at least two dated instances as evidence, the fix, and whether it is routine or a ruling under the noticed-queue skill's Acting first.
An item that is one instance is not an item: it goes to the noticed re-check instead.
Firstmate files each routine item as fleet work and ships it under Acting first, and lists it in the triage's "Handled for you" once it lands.
Each ruling goes on his Monday list in that week's `open-items-sweep-MMDD` row, with a recommendation and a one-tap answer.

## Scorecard

One scorecard line opens every review: that week's `open-items-sweep-MMDD` row each Monday, and each deep sweep's board.
`bin/fm-scorecard.sh` prints the numbers this home's records hold (its header owns how each is counted): the queued backlog against its cap, rows filed in 7 days and older than 30, the calls on Arjun, the rows that came back and the first sightings waiting, and the newest audit board's recurrence and retire against machinery counts.
The sweep adds two numbers from their owners:

- **Always-loaded bytes per agent**: the skills store's `scripts/agent-load --sessions` (audit item cap-46), one figure per agent.
- **Money paths with a working monitor**: the money-path table of deep audit 5's area 9 (`data/deep-audit-1205-a9/report.md` on Heimdall), each path re-checked against the canary and mail-poll checks that watch it.

When the helper fails, the line reads `scorecard unavailable: <reason>`, and a number its owner could not give reads `n/a`.
Compare each number with the baseline and with last week's line, and say which moved.

### Baseline, 2026-12-05

Measured on the main home when Arjun chose the loop; the first scorecard compares against these.

- **Recurrence**: about 40% of each audit board repeated an older finding: `prior_id` on 52 of 138 rows (11-24), 33 of 72 (11-26), 28 of 67 (12-01).
  Deep audit 5's board (12-05) has 29 of 92 (32%).
- **Mechanisms**: retire against new-machinery rows 5/11 (11-24), 1/14 (11-26), 0/11 (12-01); 2/26 on the 12-05 board.
- **Money and customers**: about 3 of the 67 rows of 12-01 touched Ecomills or Kempf money or customers.
- **Backlog**: 332 queued rows, 162 of them created 12-01 to 12-05.
- **Calls on Arjun**: 37 captain rows waited on him, the oldest from 11-04.
- **Money paths**: area 9 listed 5 money paths (stock against listings, unshipped orders, ad spend against cap, cases and account health, customer mail), each with a monitor and named misses; Kempf Wayfair POs have none (a9-09, which Arjun kept as is).

The helper's own read of the main home on 2026-12-06 gave 391 queued rows and 39 captain rows (oldest 11-04), so its series starts there; the 12-05 backlog count came from another read.

## Drain before discover

A deep sweep starts only when both hold:

- every row the last deep sweep filed is closed, as that sweep's `decisions.json` and the backlog show (cade's procedure step 0 reads them);
- the queued backlog is under the scorecard's cap (`bin/fm-scorecard.sh` owns the number, which starts at 250 queued rows) and the scorecard line says `under`.

Otherwise firstmate drains first, through the health review and the Monday triage, and names the sweep's wait on the scorecard line.

A noticed line becomes a backlog row only on its second sighting.
Teardown's `collect` records a task's closing `Noticed:` line as a first sighting and prints `recorded: <id>` (`bin/fm-noticed.sh --help` owns the mechanics); an `Idea:` line, a `--now` or `--call` filing, and teardown's own kept-checkout and home-patch rows still file at once.
On a `recorded:` line, check the open rows and `bin/fm-noticed.sh sightings` for the same problem:

- it repeats an open row: file that row's slug with the line as evidence, then drop the sighting with `bin/fm-noticed.sh sightings --drop <id>`;
- it repeats another first sighting: file the earlier sighting's slug with this line as evidence, which files the row carrying both, then drop the newer sighting;
- otherwise it stays recorded until a second sighting comes.

The Monday noticed re-check reads the waiting sightings too: it pairs those that repeat each other or an open row as above, and drops one whose problem was fixed or is not an item.
It is also the match for a `recorded:` line no one read, such as one a supervision branch or a park cleanup printed, which carry only `unfiled:` lines on.
A secondmate's first sightings stay in its own home, so its pairs are its own to make.

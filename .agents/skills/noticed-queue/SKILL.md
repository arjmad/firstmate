---
name: noticed-queue
description: Load when teardown prints a `noticed-queue:` line, a secondmate's status shows a `needs-decision [key=noticed-queue-...]` line, an inbox note is a fleet-handoff notice, the wake drain prints NOTICED, you notice a problem outside the task at hand, the Monday `[open-items]` note arrives, a deep audit sweep is about to start, or you write Atlas's ideas.
user-invocable: false
metadata:
  internal: true
---

# Noticed queue and idea capture

Arjun's design of 2026-10-27 ([`docs/fork-decisions/2026-10-27-noticed-queue.md`](../../../docs/fork-decisions/2026-10-27-noticed-queue.md); brain fact 9064 on `systems/platform/firstmate`), funnelled on 2026-11-08: agents stay on task, what they notice is kept, and only what needs him reaches him.
A **noticed** item is something broken outside the task that noticed it.
An **idea** is something that could make the ecosystem better.
A noticed item is the fleet's own work from the start unless it needs his decision or review (see Acting first); that item, and every idea, waits in the intake lane (Arjun, 2026-12-10 weekly triage, "Approve"; [`docs/fork-decisions/2026-12-10-noticed-intake-lane.md`](../../../docs/fork-decisions/2026-12-10-noticed-intake-lane.md)).
Intake is no captain hold: filing never dispatches it, it stays off his call list, the digest's live calls and Launchpad's Work page, and only the Monday triage brings it to him.
Every idea stays his build or skip (his "Keep as is", 2026-12-10), so firstmate never builds or drops one itself; work on an intake item starts only from his answer.
`bin/fm-noticed.sh --help` owns the mechanics; this file owns the judgment.

One funnel: workers, Cade, Codex and the second mate hand what they notice to firstmate, never to Arjun directly; an agent already in a live chat with him may add one line at the end of that reply.

## Filing

Firstmate is the only writer.
Teardown, which firstmate runs, files two kinds itself, so nothing waits on someone reading its output: a row, or a recorded first sighting the Monday re-check reads.
A task's closing `Idea:` line becomes an intake `idea-left-by-<task>` row, and its closing `Noticed:` line a routine `noticed-left-by-<task>` row only on its second sighting (`bin/fm-noticed.sh collect`), each named in a `noticed-queue: filed:` (or `recorded:`, `matched:`, `handed-up:`) line.
On a `recorded:` line, a first sighting with no row yet, match it as [`references/feedback-loop.md`](references/feedback-loop.md#drain-before-discover) says.
On a `filed:` or `matched:` line, check the row as steps 1 and 2 below check an item: when it repeats an open item, file that item's slug with the row's line as evidence and close the row with `bin/fm-noticed.sh close <row> --evidence "same as <id>"`; refile it under its own slug with `--now` or `--call` when it needs one.
A `noticed-queue: unfiled:` line, which a supervision branch or park outcome carries on, is one teardown could not file: file an `Idea:` line by hand, match a `Noticed:` line as a `recorded:` one and, with no match, file it by hand under its own slug, passing the `[repo=<name>]` it opens with as `--repo`, because no sighting holds it, or file again the idea row it names as added but not put in intake.
The other kind is `noticed-kept-checkout-<task>`, a scratch checkout it kept in `data/<task>/`.
Settle that row by proving each checkout landed, deleting only those and any whose discard the captain himself recorded, and holding the rest for the captain as one `--call ask-first` discard list, because deleting unlanded work is ask-first.
Items arrive five ways: a teardown's `noticed-queue:` lines, a fleet-handoff notice in the inbox (`[<agent>] notice: ...`), a secondmate's `needs-decision [key=noticed-queue-<id>]: noticed-queue <kind> <id> ...` parent-channel line, a scout report's findings (its closing `Noticed:` and `Idea:` lines are teardown's, above), and what firstmate itself notices.
File a secondmate's line here from its fields, then close its key with `bin/fm-send.sh <mate-id> --resolve-key noticed-queue-<id> "filed in the main home as <id>"`.
Each task yields at most one noticed and one idea; `none` and an empty section are normal.

1. Run `bin/fm-noticed.sh list` and look for an open item about the same broken thing or the same idea.
   Reuse its slug when one matches, so `file` attaches the new evidence instead of filing a duplicate.
   A `similar:` hint after a new `filed:` line names rows citing the same file path or quoted case: open here, closed here in the last 7 days, or queued in a remote secondmate's cached summary, and each line says how to fold into it; when one is the same problem, fold the new row as the hint says.
2. File with `bin/fm-noticed.sh file noticed|idea <slug> --title <one line> --why <why it may matter> --from <task or agent> [--repo <repo>] [--evidence <pointer>] [--now] [--call ask-first|ruling|retire|machinery]`.
   A noticed item files as routine; add `--call` with its kind only to one Acting first keeps for him, and filing an open routine item's slug again with `--call` puts it in intake unless its record shows his hold or answer (`bin/fm-noticed.sh`'s header owns which records do).
   A `reopened` line that says it lifted an earlier captain or intake hold means the item was his call before it closed; if it still needs him, file it again with `--call`, and when `file` says his earlier answer stands, act on that answer rather than holding it again.
   Capture the observation and why it may matter; leave value unknown until the triage.
   In a secondmate home, `file` hands each idea and each `--call` item to the main home on the parent channel itself, prints `handed-up: <id>`, and keeps no local row, because the main home's answer and defer tools work only its own backlog ([`docs/secondmate-parent-channel.md`](../../../docs/secondmate-parent-channel.md#ideas-and-captain-calls-belong-to-the-main-home)); routine noticed items still file locally, and the main home's Monday sweep triages them (Mate queues, below).
   Add `--now` only to a noticed item that is urgent or doing harm now: money, customers, account health or security; filing an open item's slug again with `--now` makes it urgent.
3. Acknowledge a fleet-handoff notice with `bin/fm-inbox.sh drain --ack <id>` and nothing more: a notice has no read-back, so a reply to it reaches nobody.

Done when every collected line is filed, matched, or judged not an item.
Sapna's agents never file here: a Nova notice is refused.
Mining transcripts for items is out of scope.

## Acting first

Firstmate settles what it can before anything reaches Arjun (Arjun, 2026-11-11, rule 1 of the calls-grouping board).
A noticed item waits in intake for him only when it needs his decision or review, and its `--call` kind names which: `ask-first` (an ask-first item), `ruling` (a rule or ruling), `retire` (retiring a part), or `machinery` (an addition of new machinery).
An item with no `--call` is routine, so every call filed since 2026-11-17 names the call it needs (Arjun, 2026-11-17); an older noticed hold names no kind and is still his call.
A captain hold an older filing left moves to intake through `bin/fm-noticed-intake-migrate.sh`, whose `--help` owns which rows move and how `--reverse` restores them.

- **Routine.** Every other noticed item is the fleet's to fix or drop, provided the change can be undone and stays inside firstmate's authority (a broken test, a stale doc, a small bug, a finding that turns out moot).
  File it without `--call`, so it is fleet work rather than a call, and either dispatch that row as its fix or drop it.
  A routine row can be urgent: `--now` still reaches him this turn, and his ask-first rules still bind its fix.
  Once the fix lands, close it with `bin/fm-noticed.sh close <id> --evidence <what changed> --fixed --pr <PR URL>` (the PR is required); to drop it, close it with `--dropped` and the reason.
  Both record it for the Monday "Handled for you" list (Arjun, 2026-11-08: "i want to be made aware of noticed changes you make").
- **Duplicate.** A repeat sighting is matched to its open item at filing and never becomes a second one.
- **Below the bar.** An idea that fails the idea bar stays in intake, unshown.

## What reaches him

Only two things reach Arjun from this queue.

- **NOW.** A noticed item filed with `--now`, urgent or doing harm (money, customers, account health, security), is the only thing the wake drain's NOTICED section prints.
  Tell him this turn, leading the turn's final captain-facing message with it rather than burying it in other news, then run `bin/fm-noticed.sh shown <id>...`.
- **WEEKLY.** Everything else waits for the Monday triage below, which lists what firstmate fixed or dropped on its own and brings only the few items that need his call.

Do not mention a filed item in your next reply, unless it is a NOW item or bears on the topic at hand.

## Monday: sweep and triage

The jobs launcher's Monday `[open-items]` note dispatches the open-items sweep scout.
Add nine duties to that scout's brief:

- **Noticed re-check.** Re-check every open noticed item (`bin/fm-noticed.sh list noticed`) against live state.
  Firstmate closes one fixed elsewhere with `bin/fm-noticed.sh close <id> --evidence <what fixed it>`, fixes a routine one under Acting first, and carries to the triage any item still broken 7 days or more after its `created` date that needs his call, with the recommended fix.
  Re-check the waiting first sightings (`bin/fm-noticed.sh sightings`) the same way, returning each pair to file and each sighting to drop ([`references/feedback-loop.md`](references/feedback-loop.md#drain-before-discover)).
- **Health review.** Run the weekly health review and its scorecard line as [`references/feedback-loop.md`](references/feedback-loop.md) says: at most 10 class fixes from the week's merged PRs, canary reds, rows that came back and calls waiting on Arjun, each marked routine or ruling, and one scorecard line from `bin/fm-scorecard.sh` plus the two numbers it names, against the 2026-12-05 baseline there.
- **Mate queues.** The main home owns the triage of every secondmate's routine noticed rows, which the mate files locally and no other sweep reads (Arjun, 2026-12-01, audit item a7-45).
  Read each mate's queued noticed rows from the `secondmate_current` records of `bin/fm-fleet-snapshot.sh --json` (a local mate's own summary, a remote mate's live or cached copy; a summary carries up to 100 queued rows since cap-49), and re-check them as the noticed re-check does, against both homes' rows.
  Return one list per mate of `fold <id> into <id>` (the same problem, in either home), `close <id> --evidence <what fixed it>`, and `hand <id>` (it needs his call, so the main home files it with `--call` under the same slug and the mate closes its row with `--evidence "handed to the main home as <id>"`).
  A fold keeps the older row: the home that keeps it files the sighting under its slug, and the other home closes its duplicate with `--evidence "same as <id> in <home>"`.
  Firstmate does the main home's half and sends each mate its half with `bin/fm-send.sh <mate-id>`, which the mate runs with its own `bin/fm-noticed.sh`.
  Name in one line a registered mate with no summary, or one more than 7 days old or whose `omitted` has a `queued` entry, instead of treating its queue as whole.
- **Dependabot.** List the open Dependabot alerts of each repository with alerts on (`gh api --paginate "repos/arjmad/<repo>/dependabot/alerts?state=open&per_page=100"`; on 2026-12-01 apps, sites, jobs, firstmate, skills, fleet, sapna, nova and cade; an HTTP 403 "disabled" answer means alerts are off there).
  Return one noticed line per repository and package with a runtime-scope alert (`dependency.scope` is `runtime`), slug `dependabot-<repo>-<package>` with the package name lowercased, each run of other characters turned into one `-`, and a leading or trailing `-` dropped, naming the package as written, its alert numbers, advisories and highest severity, so next week's run matches the open row; list each development-scope alert in one line only.
  This only reads the alerts Arjun turned on on 2026-11-27 (audit item a4-20); it builds nothing new and does not reopen his 2026-11-12 "drop these followups".
- **Ideas.** Check every intake idea (`bin/fm-noticed.sh intake`) that no triage has brought yet against the idea bar below, whatever its age, since an idea the migration moved in may be months old. Return each one that passes as one line, plus each one an earlier triage brought (its row records a snooze or a keep), which passed already.
- **Corrections as fields.** Return each correction to a row's title, batch, hold, back-on date or ask as an entry in one list for `bin/fm-tasks-axi.sh apply <file>` (its header owns the format), never as a body note, so firstmate lands them with `apply <file> --check` and then `apply <file>`.
- **Usage.** Run `node ~/code/apps/apps/launchpad-v2/server/usage-summary.js --json --days 7` (Arjun, 2026-11-25, a4-02): per kind, its `never` lists the desk's fixed surfaces with no use that week and its `quiet` lists those used before the week but not in it.
  Check each page or whole feature among them against the idea bar below as a "landed but unused" idea candidate, never one idea per tap, and return one triage line: the week's events and active days, the never and quiet counts, and at most five page-level names.
  When the script fails or is missing, return that line as `usage summary unavailable: <reason>` instead.
- **Brain inbox.** Check that the brain's `inbox/` holds only `README.md` and `attachments/`, and return one line naming each note still there; firstmate files every such note that Monday in one brain PR beside the Drive 00.01 Inbox proposal, under the owner rule in the brain's `inbox/README.md` Triage (https://github.com/arjmad/brain/pull/84).
- **Effort split.** Run this home's `bin/fm-effort-split.sh` by its absolute path (Arjun, 2026-11-27, `docs/fork-decisions/2026-11-27-effort-class-split.md`) and return the one line it prints, last week's shipped work by `Class:` line against the target; when it fails, return `effort split unavailable: <reason>` instead.

Two more duties belong to each Monday sweep, and firstmate owns both.
For the lean backlog only, add one read to that scout's brief, which gives it no write to the backlog: it compares the ready and noticed rows and returns the rows to close or fold, and firstmate makes every close and fold itself and takes the held and ready counts before and after.

- **Old P1 mail.** Each Monday sweep also works the P1 mail items older than three days by hand, oldest first (added 2026-11-10; Arjun, 2026-11-10, audit board card "Give P1 mail a clock?": "Leave it"; P1 keeps no clock).
- **Lean backlog.** Each Monday sweep also keeps the backlog lean so the startup digest stays small (added 2026-11-22; Arjun, helm context discussion, "Lean backlog, no code"): close stale or duplicate ready and noticed rows whose fact no longer holds, fold repeated `rk-canary-*` rows into one per check, and report the held and ready counts before and after.

That week's finite `open-items-sweep-MMDD` backlog row is where the result reaches him; no standing row carries the triage from one Monday to the next ([`docs/fork-decisions/2026-12-18-monday-triage-finite-row.md`](../../../docs/fork-decisions/2026-12-18-monday-triage-finite-row.md)).
Open it with the health review's scorecard line, then a "Handled for you" list: one line per `fixed` or `dropped` row of `bin/fm-noticed.sh unseen`, naming the item, what changed or why it was dropped, and the PR URL of a fix, followed by the sweep's usage and effort split lines.
Then bring only the items from `unseen` and the sweep that need his call, the health review's rulings among them, each with a recommendation and a one-tap answer and each passing idea in one line, and park everything else.
An intake item (`bin/fm-noticed.sh intake`) comes inside this one call, never as a call of its own: each passing idea and each `--call` item still needing him as build or skip, and each row whose ask reads `keep-or-drop` as its one keep-or-drop question instead.
Then add a "Waiting 2+ weeks" section (Arjun, 2026-11-11, rule 3): one line per call `bin/fm-noticed.sh waiting` prints, a call held 14 days with no date, each with Keep, Drop or a date.
No call is re-asked or closed by itself: Keep leaves it in its group, Drop closes it through `bin/fm-captain-hold.sh answer`, and a date defers it through `defer`, each only on his answer.
Close each triage in this order, so each item shows there once (added 2026-11-27, audit 11-26 a7-10):

1. Send the triage: Handled for you, the calls that need him, Waiting 2+ weeks.
2. Run `bin/fm-noticed.sh shown <id>...` for every unseen item the triage covered, brought or parked.
3. Run `bin/fm-noticed.sh waiting --shown <id>...` for every waiting call it listed.
4. Read back `bin/fm-noticed.sh unseen`: it lists nothing the triage covered.
   Only then is that week's `open-items-sweep-MMDD` row finished: close it, or leave it closed when the sweep scout's teardown closed it at report time.

After the triage is sent, record each answer he gives on an intake item with `bin/fm-noticed.sh answer <id> build|skip|keep|drop --words "<his words>"`, and each brought intake item he left unanswered with `bin/fm-noticed.sh snooze <id>...`, whose `keep-or-drop:` line names the item next week asks keep or drop (`--help` owns the count).

The Atlas board itself still builds only when he asks.

Before a deep audit sweep starts, check drain before discover in [`references/feedback-loop.md`](references/feedback-loop.md#drain-before-discover): the last sweep's rows closed and the scorecard under its cap.

## The idea bar

An idea reaches Arjun, as an Atlas card or in the Monday triage, only when it passes all six tests below; when you write Atlas's ideas, apply them before you rank, and carry only those that pass, up to seven.
They come from his verdicts: he dropped all seven Atlas ideas of 2026-10-26 on quality ("Didn't like the ideas [it] came up with", 2026-10-28), and on the 2026-10-30 ecosystem board he kept 22 of the 39 ideas built on tools the fleet already runs and 1 of the 10 that brought a new platform.

1. **One concrete change with a named payoff.** Name the smallest change and what it removes or gains.
   It may answer a friction already seen (give the dated instance) or one not seen yet: a foreseen risk or an opportunity, with the reasoning for why it would pay off.
   A broad new system, loop, standing rule or guide with no specific payoff is still not an idea: "a weekly profit decision loop" and "a taste guide per area" were dropped, while "one alert per Nova skill capture, not seven" and "instant 'got it' for every scan and print" were kept.
2. **Not already there.** Search the backlog, open captain holds, the noticed list, the skills store and the business stack's commands first.
   An idea a filed task or an existing skill already covers is evidence for that task, not a new idea: the 2026-10-26 disk-retention idea was the filed `task-media-retention`, and the FBA stock guard repeated what `inventory-worksheet` plans.
3. **No standing ruling against it.** Read the rulings in `data/captain.md` and the latest ecosystem review; an idea that reopens one needs new evidence that answers the reason he gave, and leads with it.
   The capped ad-budget rule ran into his no-standing-autonomy line for ad spend, and on the 2026-10-30 board the verdicts he skipped with a note mostly kept a setup he had already ruled on.
4. **Not his goal read back to him.** His standing goals in `data/captain.md` are the yardstick ideas are ranked by, not ideas themselves; "one daily ask list" restated a goal he had already set.
5. **His units, honestly counted.** The estimate is Ecomills or Kempf contribution profit per week, or his own hours per week, with the arithmetic in the evidence.
   Sales moved, agent hours and queue time are not his units: "$4,292/week moved", "~$1,900/week sales" and "~61 h/week of agent queue time" were all dropped.
6. **Built on what the fleet runs.** Prefer an upstream feature or a tool already in use; a new platform, device or vendor needs a payoff that clears its cost and upkeep.

An idea that fails a test stays filed and unshown; its next sighting may bring the evidence that passes it.

## Weekly exploration scout

The same Monday note dispatches one read-only exploration scout.
Its area rotates by ISO week number (`date -u +%V`) modulo 4:

| Week mod 4 | Area |
| --- | --- |
| 0 | Amazon and Walmart program, fee, policy and seller-API changes |
| 1 | Upstream features of tools the fleet uses (Claude Code, Codex, Hermes, GBrain, Shopify, Nix tools), favouring what replaces custom code |
| 2 | Business-data blind spots: slow movers, margin leaks, returns, ad spend not paying back |
| 3 | Code audit, one repository per turn |

Competitors are not on the rotation.
The code audit loads the `improve` skill from the skills store (`skills/improve`) and runs it at the `quick` level on one repository; its report carries the findings table and the rejected claims, it sends no notice, and firstmate files the findings as one batch.
Its repository is the first registered project in `data/projects.md` order with no earlier audit, else the one audited longest ago; an audit is a `data/explore-audit-*/report.md`, which names its repository and commit, plus `business` at `05a4200` on 2026-11-09, audited before the rotation.
Scaffold it with `bin/fm-brief.sh explore-<area>-<mmdd> <repo> --scout` and dispatch it like any scout on the worker account, which is the Ecomills Claude account; its budget is that one scout's share of the account's week.
Skip the week rather than add a second scout or a paid tier, and say so once.
The brief is read-only everywhere: no spend, no store or listing change, nothing customer-visible.
Its findings reach Arjun only through idea capture and the Monday triage, never as a message of their own.
Put the idea bar in its brief, so its ideas arrive already shaped to pass it.

## Review

Four weeks after launch, review from the captured examples, the picks, the value shown, and any distraction or triage cost seen; add no instrumentation, and remove nothing automatically.

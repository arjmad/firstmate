---
name: noticed-queue
description: Load when teardown prints a `noticed-queue:` line, a secondmate's status shows a `needs-decision [key=noticed-queue-...]` line, an inbox note is a fleet-handoff notice, the wake drain prints NOTICED, you notice a problem outside the task at hand, a deep audit sweep is about to start, or you write Atlas's ideas.
user-invocable: false
metadata:
  internal: true
---

# Noticed queue and idea capture

Arjun's design of 2026-10-27 ([`docs/fork-decisions/2026-10-27-noticed-queue.md`](../../../docs/fork-decisions/2026-10-27-noticed-queue.md); brain fact 9064 on `systems/platform/firstmate`), funnelled on 2026-11-08: agents stay on task, what they notice is kept, and only what needs him reaches him.
A **noticed** item is something broken outside the task that noticed it.
An **idea** is something that could make the ecosystem better.
A noticed item is the fleet's own work from the start unless it needs his decision or review (see Acting first); that item, and every idea, waits in the intake lane (Arjun, 2026-12-10 weekly triage, "Approve"; [`docs/fork-decisions/2026-12-10-noticed-intake-lane.md`](../../../docs/fork-decisions/2026-12-10-noticed-intake-lane.md)).
Intake is no captain hold: filing never dispatches it, it stays off his call list, the digest's live calls and Launchpad's Work page, and only the T3 Gardener and Monday review bring it to him (Who reads the queue, below).
Every idea stays his build or skip (his "Keep as is", 2026-12-10), so firstmate never builds or drops one itself; work on an intake item starts only from his answer.
`bin/fm-noticed.sh --help` owns the mechanics; this file owns the judgment.

One funnel: workers, Cade, Codex and the second mate hand what they notice to firstmate, never to Arjun directly; an agent already in a live chat with him may add one line at the end of that reply.

## Filing

Firstmate is the only writer.
Teardown, which firstmate runs, files two kinds itself, so nothing waits on someone reading its output: a row, or a recorded first sighting the T3 Monday review reads.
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
   Capture the observation and why it may matter; leave value unknown.
   In a secondmate home, `file` hands each idea and each `--call` item to the main home on the parent channel itself, prints `handed-up: <id>`, and keeps no local row, because the main home's answer and defer tools work only its own backlog ([`docs/secondmate-parent-channel.md`](../../../docs/secondmate-parent-channel.md#ideas-and-captain-calls-belong-to-the-main-home)); routine noticed items still file locally, and the T3 Gardener reads the rows of both homes.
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
  Both record it, and the T3 Monday review lists the week's fixed and dropped ones for him under "Handled for you" (Arjun, 2026-11-08: "i want to be made aware of noticed changes you make").
- **Duplicate.** A repeat sighting is matched to its open item at filing and never becomes a second one.
- **Below the bar.** An idea that fails the idea bar stays in intake, unshown.

## What reaches him

Only two things reach Arjun from this queue.

- **NOW.** A noticed item filed with `--now`, urgent or doing harm (money, customers, account health, security), is the only thing the wake drain's NOTICED section prints.
  Tell him this turn, leading the turn's final captain-facing message with it rather than burying it in other news, then run `bin/fm-noticed.sh shown <id>...`.
- **IN T3.** Everything else reaches him through the T3 schedules below, never from firstmate.

Do not mention a filed item in your next reply, unless it is a NOW item or bears on the topic at hand.

## Who reads the queue

Firstmate's Monday open-items sweep, its `[open-items]` note and its `triage-weekly` row retired on 2026-12-25 (Arjun, "Yes turn off firstmate Monday cleanup"; [`docs/fork-decisions/2026-12-25-retire-monday-sweep.md`](../../../docs/fork-decisions/2026-12-25-retire-monday-sweep.md)).
Dispatch no sweep scout and send no triage.
Where a script's text or an intake hold still says "the Monday triage", it means these T3 schedules, whose instructions live in `~/code/jobs/schedules/`:

- **Gardener**, daily: re-checks, corrects, merges and closes the rows of both homes, ranks notices and ideas, and brings him the ideas to skip.
- **Monday review**: first sightings, old priority mail, the brain inbox, runtime Dependabot alerts, the Drive batch, new decisions, his calls that have waited two weeks with no date (Keep, Drop or a date), and the "Handled for you" list, fixed and dropped alike; it marks both lists with `bin/fm-noticed.sh waiting --shown <id>...` and `shown <id>...`, so each item shows once.
- **Friday note**: the weekly health review of repeated failures.
- **Docs check**, every two weeks: the outdated-guidance audit.

The Gardener's one skip-list question takes the place of the snooze count and its keep-or-drop question, so nothing runs `bin/fm-noticed.sh snooze` any more, and an idea he kept is not offered again without a new fact.
The T3 thread he answers in records his answer on the row with his exact words.
When he answers firstmate directly instead, record it with `bin/fm-noticed.sh answer <id> build|skip|keep|drop --words "<his words>"` for an intake item, and for a call that waited, through `bin/fm-captain-hold.sh`: Drop with `answer`, a date with `defer`, and Keep with neither, which leaves the call held.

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

## Weekly idea search

The T3 schedule "Monday ideas · one search, best three" owns the weekly search and its rotation since 2026-12-22 (Arjun), so dispatch no exploration scout.
It files what passes the bar in Fleet Tasks and brings it to Arjun in its own T3 report, where he answers.
Those rows carry no intake hold, so the Monday triage does not list them and `fm-noticed.sh answer` does not apply.
That T3 thread applies his answer the same turn with the Fleet Tasks tool `backlog_move_lane`, his exact words in `captain_words`: build moves the row to ready, skip to dropped, and it adds the dated answer to the row body.
When a new sighting matches one of these rows, in any lane, never run `fm-noticed.sh file` on it; read the row fresh, append `Seen again YYYY-MM-DD: <evidence>` to its body with `backlog_edit` and `expected_lane`, and change nothing else.

## Review

Four weeks after launch, review from the captured examples, the picks, the value shown, and any distraction or triage cost seen; add no instrumentation, and remove nothing automatically.

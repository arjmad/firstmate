2026-12-18: Arjun's Fleet Tasks rule since the lanes redesign ([2026-12-16 lanes v2](2026-12-16-fleet-tasks-lanes-v2.md)) is that the task list holds only work that finishes, and a T3 session working for him applied it to the Monday triage.
Decision: the Monday triage reaches him through that week's finite `open-items-sweep-MMDD` row, which closes once the triage is sent and marked shown, and no standing `triage-weekly` row is re-held from one Monday to the next.
The standing row's rules move into the `noticed-queue` skill unchanged in meaning: the Monday sweep works old P1 mail items by hand (added 2026-11-10) and keeps the backlog lean (added 2026-11-22), and the close order (added 2026-11-27) now ends by closing the week's row instead of re-holding the standing one.
The standing `triage-weekly` row is retired after one Monday has run the new way: sweep, triage sent, items marked shown, and that week's row closed.
This changes where the [2026-11-08 noticed funnel](2026-11-08-noticed-funnel.md) and the [2026-11-10 retired top 3 step](2026-11-10-retire-monday-top3.md) say the triage reaches him; what reaches him is unchanged.
Why: the standing row never finished, so it broke the one rule the task list keeps, and its body was the only home of three standing rules; the weekly job already files one finite row per sweep.
No script reads the standing row's id, so no behavior changes.
No upstream proposal: the noticed queue is this fork's own patch.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The Monday triage is named by the week's `open-items-sweep-MMDD` row; the skill gains the old P1 mail and lean backlog duties, which firstmate applies from the scout's returned lists, and the close order, which reopens the week's row when a step did not finish | `.agents/skills/noticed-queue/SKILL.md` (Monday: sweep and triage), `.agents/skills/noticed-queue/references/feedback-loop.md` (Weekly health review, Scorecard), `bin/fm-noticed.sh` (header comment) | none (fork-only script and skill) | carried | 35a1b8e6 |

2026-12-03: a noticed merge-gate row, after https://github.com/arjmad/firstmate/pull/362 was refused with its whole suite green.
That pull request was marked ready and given the `full-ci` label 5 s later, both events share one concurrency group, and the label's run cancelled the ready run before its `CI plan` job finished.
GitHub expands a job's `name` only once the jobs it needs finish, so the cancelled lanes reported their unexpanded names, which no later run repeats and by-name supersession can never clear.
Decision: `bin/fm-pr-merge.sh` sets aside the cancelled checks of a run that itself concluded cancelled, only when a newer run of the same workflow and event for the same pull request at the same head concluded success with a passing `Full suite` job in its current attempt; runs are matched by id, names take no part, runs that cannot be read set nothing aside, and a required check only the cancelled run reported counts as never reported.
Why not the workflow alone: an unexpanded matrix name has no expanded twin whatever the expression, a static name would let a draft or label run's skipped check mask a real failure, a queued label run would let the gate pass on the first run's checks before the label run reports, and a separate group would run two suites whose same-named checks race.
What it loosens: those cancelled checks, and nothing else; a failed, pending, or unlinked check, a rerun started after the green run, and a newer run that failed, skipped its jobs, or is still running all refuse as before.
A repository without a `Full suite` check, and a pull request from a fork, whose runs list no pull request, get no exception.
The `full-ci` guidance now says to add the label while the pull request is a draft, which avoids the second run in the first place.
No upstream proposal yet: upstream's gate has the same gap, but the draft gate and the planning job that expose it are fork patches.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| A cancelled run's checks yield to a newer fully green run of the same workflow at the same head, matched by run id | `bin/fm-pr-merge.sh` (header, `github_drop_superseded_cancellations`, `github_verify_mergeable`), `tests/fm-pr-merge-gates.test.sh` | `bin/fm-pr-merge.sh`, `tests/fm-pr-merge.test.sh` | conflicted | 01ad11c8 |
| The `full-ci` label is added while the pull request is a draft | `.agents/skills/firstmate-coding-guidelines/SKILL.md` (Repo style rules) | `.agents/skills/firstmate-coding-guidelines/SKILL.md` | carried | 01ad11c8 |

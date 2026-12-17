2026-12-17: Arjun approved fix B6 of the 2026-12-14 bad-pattern review ("build the six alerts fixes").
His 2026-11-10 rule says a missed place day moves the whole errand list to his next day there with `defer-batch` and no question, but nothing called it, so the missed Home Assistant days of 2026-12-05 and 2026-12-12 stayed put and the daily canary and the jobs gate went red.
Decision: the watcher's hourly overdue scan moves a missed place day itself, to the next weekday `config/place-days` declares for the place, with the rule as the decision text.
Only a row whose own day passed moves: one place holds rows he dated apart (2026-12-18 and 2027-01-04 under `place:heimdall`), and a whole-tag move would replace his later dates.
A place's day is never guessed, because his places' days were recorded nowhere before this file.
The day of each place row is noted in `state/place-days/`, because Fleet Tasks clears a row's date when its day arrives.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The hourly scan moves each missed place day's rows to the next declared day, and tells firstmate once of a place with no declared day, a row whose `Due:` date comes first, or a failed move | `bin/fm-backlog-overdue.sh` (`place_day_plan`, `move_missed_place_days`, `place_day_tell`, `PLACE_DAY_PLAN`), `tests/fm-backlog-overdue.test.sh`, `docs/configuration.md`, `docs/task-lifecycle.md`, `docs/scripts.md`, `.agents/skills/operational-home-layout/SKILL.md` | `docs/configuration.md`, `docs/scripts.md`, `.agents/skills/operational-home-layout/SKILL.md` | carried | 35a1b8e6 |
| `defer-batch --only <task-id>` defers only the named members, `--missed-by <today>` leaves a call whose date or deadline changed since the scan read it and gives up on a busy row before it writes, and on a Fleet Tasks home `defer-batch` reads the store's `batch_tag` column before the body line; `answer-batch` still reads the body line alone | `bin/fm-captain-hold.sh` (`acquire_task_control_lock`, `row_tag_or_due`, `batch_member_ids`, `command_defer`, `command_defer_batch`) | `bin/fm-captain-hold.sh` | carried | 35a1b8e6 |

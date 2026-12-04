2026-12-04: Arjun's D5 rule for task folders, recorded in the [task text record](2026-11-21-task-text-kept-media-swept.md), is to keep the text of every task forever.
Decision: the record export no longer prunes committed `archive/<task>/<spawn_gen>/` generations, which hold a torn-down task's metadata, status, and inbox messages, at any age.
It diverges from upstream, which prunes them 30 days after their manifest mtime, because that prune deleted task text before the off-site text backup could keep it.
It extends the [status-log keep-forever patch](2026-11-21-status-log-keep-forever.md), which fixed only the status-archive prune.
Superseded live generations are still pruned after 30 days, because each holds only copies: teardown removes a task's metadata, status, and inbox only after its archive generation commits.
No keep switch was added, for the same reason as the status-log patch: no upstream contract depends on the archive being pruned.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| Keep committed record export archive generations at every age; drop the 30-day archive prune | `bin/fm-record-export.py` (`archive_task`, `prune_archives` (removed)), `tests/fm-record-export.test.sh` (`test_archive_retention_keeps_committed_generations_at_every_age`), `docs/configuration.md` (Record export) | `bin/fm-record-export.py`, `tests/fm-record-export.test.sh`, `docs/configuration.md` | carried | 01ad11c8 |

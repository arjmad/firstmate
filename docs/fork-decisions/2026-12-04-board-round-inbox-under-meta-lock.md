2026-12-04: Arjun's D5 rule for task folders, recorded in the [task text record](2026-11-21-task-text-kept-media-swept.md), is to keep the text of every task forever.
Decision: a task-owned board round enters its task's steering inbox only under that task's metadata lock, so a round captured during teardown cannot land in the inbox after the record export archive commits and be deleted unarchived.
It diverges from upstream, whose `publish_result` takes only the source lock, because teardown holds the metadata lock from the archive until the record is gone and a round written in that window was lost.
It extends the [record export archive keep-forever patch](2026-12-04-record-export-archive-keep-forever.md), which kept committed archives but could not cover text written after the commit.
The metadata lock is kept only while the source lock is free at once, so a busy source lock never makes a steer through `bin/fm-send.sh` time out on the metadata lock; a round that cannot take both within the inbox lock wait stays unacknowledged and is republished by the next reconcile, to firstmate once the record is gone.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| Deliver a task-owned board round to its inbox only under the task's metadata lock | `bin/fm-procevent.sh` (`publish_result`, `publish_result_lock_owned`, `publish_result_unlock`, retire-task header), `bin/fm-teardown.sh` (second inbox removal comment), `tests/fm-teardown.test.sh` (`test_record_export_keeps_a_round_published_after_the_archive_commit`), `docs/configuration.md` (Record export) | `bin/fm-procevent.sh`, `bin/fm-teardown.sh`, `tests/fm-teardown.test.sh`, `docs/configuration.md` | conflicted | ac3e1a56 |

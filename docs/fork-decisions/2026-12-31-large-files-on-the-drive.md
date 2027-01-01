2026-12-31: Arjun, in T3 Code, answered "do 1, 2, 5", where 1 read "I'd have large work files go straight to the external drive".
Why: the booth print task put 21.5 GB under its `data/<task>/` folder in two days and Heimdall fell to 5.4 GB free; a nearly full disk had come before its December 18 crash.
Moving a task's files only once it was torn down 30 days ([2026-11-21](2026-11-21-task-text-kept-media-swept.md)) came too late for a live one.
Decision: in a home with `config/data-archive-dir`, on a host with the fleet's `bulk-work` command, every ship and scout starts with `data/<task>/big`, a link to its folder on that drive, and its brief sends large files there.
While the drive is away the brief is still written, and the worker stops at its first large file instead of saving it on the internal disk.
Clones, checkouts and builds stay where the brief's other rules put them: teardown and the scratch retention do not follow the link, so work that had not landed would go unnoticed behind it.
The 30-day move of what a finished task left beside `big` is unchanged, and it never follows the link.
No upstream proposal: the command and the drive are this fleet's own.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| A task's large files start on the archive drive, through `data/<task>/big` | `bin/fm-brief.sh` (the large-files rule after the shared rules), `tests/fm-brief.test.sh`, `docs/configuration.md` | same files | carried | ed7ea46a |

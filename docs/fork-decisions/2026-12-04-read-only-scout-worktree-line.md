| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| A `--read-only` scout brief says the worktree is for reading and running only (no tracked-file changes, no commits; install, build, and test output allowed), while an ordinary scout keeps the laboratory line | `bin/fm-brief.sh` (`SCOUT_WORKTREE_LINE`) | `bin/fm-brief.sh` | carried | 01ad11c8 |
| The brief test asserts both worktree-line variants | `tests/fm-brief.test.sh` (`test_scout_completion_write_exception_is_task_scoped`, `test_read_only_scout_files_and_attests_nothing`) | `tests/fm-brief.test.sh` | carried | 01ad11c8 |

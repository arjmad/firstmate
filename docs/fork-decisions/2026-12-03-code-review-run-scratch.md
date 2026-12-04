2026-12-03: the scratch half of a noticed merge-gate row, run under the main firstmate's standing request to run ready rows.
Decision: a `bin/fm-code-review.sh review` run keeps everything it writes in one directory under the caller's TMPDIR, and removes it when the run exits, fails, or is stopped by HUP, INT or TERM, because the reviewer's own scratch and a failed run's output file were left under /tmp, where nothing reaps them.
The reviewer gets a TMPDIR and GOTMPDIR inside that directory, and the prompt names it, since Claude Code puts its own session scratch and its shell commands' temporary files under TMPDIR, and a ship worker's GOTMPDIR would otherwise send a reviewer's go build scratch outside it.
Each of those signals is trapped, so the directory is removed only once the reviewer has exited and can write no more.
A failed run no longer keeps its output file; the output is still printed as the run goes.
What the reviewer may run, its permission mode and its sandbox are unchanged; that half of the row is decided separately.
No upstream proposal: the review is fork machinery.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| A review run's scratch, the reviewer's included, lives in one directory the run removes at exit | `bin/fm-code-review.sh` (header, `code_review_run_dir`, `code_review_checkout`, `code_review_run`), `tests/fm-code-review.test.sh` | none (fork-only script) | carried | 01ad11c8 |

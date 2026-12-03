2026-12-03: two noticed merge-gate rows.
Decision: a pull request whose diff GitHub refuses to serve for its size is reviewed from the review's throwaway clone, as one run over its whole diff, because `/code-review` stops when `gh pr diff` is refused and such a pull request could land only on a waiver.
The record stays keyed by the head commit, as before; the run refuses a fetched ref that is not that head, fails when the head moves, and posts nothing unless the reviewer returns the random key at the end of every piece the diff is written in, in order, on its completion line.
Decision, same day: that reply has one fixed shape, the completion line and then one findings block, with no other text before, between or after them, and no finding names the diff (its file path excepted) or a piece, so no sentence of it can take the read back; a reply in another shape is refused naming the line or field and the rule, and the review is run again.
The findings block is parsed once, must hold exactly one array, and that parsed array is what the caller posts.
Accepted limits, because the reviewer is our own model making an honest admission and `main` accepted the same replies: a `file` value without spaces is not read for a piece or markup, a tag after punctuation or an autolink or shortcut reference link can split a word, the key line is compared with `*` and backticks taken out, and a finding can name a piece by its key.
Firstmate's ruling the same day: one session reads the whole diff, a partial read never counts as reviewed, and there are no batches; measured live, one session read a 2.5 MB diff whole and left a 3.9 MB one partial, so a larger pull request is split or waits for the captain's explicit word.
Decision: each red check an accepted merge used `--allow-red` for is logged; repeating the flag itself landed in the 2026-12-01 identity batch.
No upstream proposal yet: the review is fork machinery, and the waiver log extends the fork's repeated `--allow-red`.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| `review` reads a diff GitHub refuses for its size whole from its clone, bound to the head its record is keyed by | `bin/fm-code-review.sh` (header, `code_review_served_diff`, `code_review_local_target`, `code_review_run`, `code_review_post_findings`), `tests/fm-code-review.test.sh` | none (fork-only script) | carried | f6e4915f |
| Each red check waived with `--allow-red` is logged once the forge accepts the merge | `bin/fm-pr-merge.sh` (header, `github_verify_mergeable`, `log_allow_red_waivers`), `docs/configuration.md` (operational state list), `tests/fm-pr-merge.test.sh` | upstream's `--allow-red` red-check waiver | carried | f6e4915f |

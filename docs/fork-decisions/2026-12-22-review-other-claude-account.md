2026-12-22: a Claude merge-gate review whose account is at its usage limit runs again on the other signed-in Claude account.
Arjun approved it in T3 on 2026-12-22 ("yes build all three, start with the review account switch").
Why: on 2026-12-21 the main account hit its weekly limit, and five pull requests waited about 24 hours for a review while the other account had 51% of its week left; one session moved its review by hand and landed.
The review runs on the caller's account first, so nothing changes until a limit is hit, and only a usage limit is retried.
The accounts are the `account.<name>` lines of `config/account-drain`, whose schema already named them; no new setting is added.
A review uses the other account's week, so both can reach their limit sooner. The two-stage drain of [2026-11-11](2026-11-11-two-stage-account-drain.md) still decides where the helm and the workers run.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The Claude reviewer moves to each other named account at a usage limit | `bin/fm-code-review.sh` (`code_review_run_claude`, `code_review_claude_once`, `code_review_claude_at_limit`, header), `bin/fm-account-drain.sh` (`other-stores`), `tests/fm-code-review.test.sh`, `tests/fm-account-drain.test.sh` | none (fork-only scripts) | carried | ed7ea46a |
| The `config/account-drain` schema and the script index name that use | `docs/configuration.md`, `docs/scripts.md` | same files | carried | ed7ea46a |

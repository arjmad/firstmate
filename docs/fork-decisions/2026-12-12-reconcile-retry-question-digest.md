2026-12-12: main firstmate settled the reconcile retry gap that the review of https://github.com/arjmad/firstmate/pull/442 raised as a fix to land.
Decision: a `reconcile close` record carries a `Question digest:` of the call it settles, and a retry reuses that record only while both its question and its evidence are unchanged.
Why: the retry matched by evidence digest alone, on every backend, so after the held question changed the old evidence closed the new question, and refreshed evidence for the same question wrote a second record.
The question is the call's reason (on a fleet-tasks home its options_json, read fail-closed), its title without structured links, its hold-set timestamp and the secondmate call it mirrors.
A record written before the pending reconcile request answered an earlier request, so that request writes its own record; only under the same request are a changed question or refreshed evidence refused.
A record written before the digest existed still matches on its evidence alone.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| A reconcile close records the asked question's digest and its retry refuses a changed question or refreshed evidence under the same request instead of closing or writing a second record | `bin/fm-captain-hold.sh` (`resolution_block`, `recorded_header_value`, `hold_question_title`, `hold_question_digest` (named `reconcile_question_digest` until the [PR settlement retry fix](2026-12-12-pr-settle-retry-question-digest.md) shared it), `pr_hold_fingerprint`, `reconcile_record_is_retry`, `reconcile_close`, header), `tests/fm-captain-hold-lifecycle.test.sh` (`test_reconcile_close_retry_matches_the_asked_question`), `tests/fm-backlog-read-lib.test.sh` (`test_evidence_close_retry_matches_the_asked_question`) | `bin/fm-captain-hold.sh`, `tests/fm-captain-hold-lifecycle.test.sh` | carried | 5091e530 |

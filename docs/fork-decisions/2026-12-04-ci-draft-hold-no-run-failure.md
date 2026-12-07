2026-12-04: Arjun asked, through Jade's handoff, that CI failure mail drop back to real failures, after his inbox got 248 "Run failed" emails in a week, 225 from this repository.
Decision: on a draft pull request the `Ready for review` job keeps its failing check but carries `continue-on-error`, so the draft's run concludes success unless one of its quick checks fails; off a draft the job has no such allowance.
Why: GitHub mails the actor of every failed run, and the draft hold the [draft gate](2026-11-24-ci-draft-gate.md) added was the only failure in 163 of the 220 failed CI runs in the week to 2026-12-04, while every one of the 204 failing `Ready for review` jobs that week ran on a draft event.
The check stays red, so the draft gate's guarantee holds: `bin/fm-pr-merge.sh` reads check conclusions, not run conclusions, and its only run-conclusion reader also requires a passing `Full suite`, which a draft run skips.
This amends the 2026-11-24 draft gate record and does not replace it.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| A draft's failing `Ready for review` check no longer fails its run | `.github/workflows/ci.yml` (`ready-for-review` `continue-on-error`, the draft gate header comment), `tests/fm-ci-workflow.test.sh` (`job_results`, `run_conclusion`, `test_a_draft_run_mails_no_failure_but_keeps_its_red_check`, the continue-on-error ban in `test_ci_keeps_the_timecap_safeguards`) | `.github/workflows/ci.yml`, `tests/fm-ci-workflow.test.sh` | carried | ac3e1a56 |
| The contributor guide says a draft's run passes while its `Ready for review` check stays red | `CONTRIBUTING.md` (Development) | `CONTRIBUTING.md` | carried | ac3e1a56 |

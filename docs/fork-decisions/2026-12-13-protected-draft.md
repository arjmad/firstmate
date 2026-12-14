2026-12-13. Stage the transition from a failing draft check to missing required checks.
This extends the [draft hold](2026-12-04-ci-draft-hold-no-run-failure.md).
The default draft hold stays unchanged. Dispatch and push verdicts include their run ID in their names because their comparison base can differ. Keep protection during rollback until every open head has fresh evidence.
Once GitHub requires both verdicts from Actions, a draft can omit the required names.
That preserves a late ready result and avoids reporting an intentional hold as a failure.
A skipped check under a required name would be unsafe.
Keep the setting off until both requirements and the provenance of outstanding checks have been verified. A failed manual comparison still requires a fix or a successful retry of that comparison.
This is a fork-specific rollout.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| Skip the draft hold under a distinct name only after protection | `.github/workflows/ci.yml`, `tests/fm-ci-workflow.test.sh`, `CONTRIBUTING.md` | same files | carried | 35a1b8e6 |

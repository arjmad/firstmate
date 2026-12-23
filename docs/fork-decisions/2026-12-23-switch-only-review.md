2026-12-23: a skills pull request that holds only on and off switches from Launchpad's Skills page merges on its checks, with no review.
Arjun, 2026-12-23, T3 Code thread de73a7c1, on "May Apply merge simple on/off changes without firstmate or a review?", recommended "only for on/off switches that pass every check": "yes to both, build the new skills page".
Decision: `code_review_tier` reads such a pull request as low when all of these hold: the repository is `arjmad/skills`, the head branch is the store's own `fleet/skill-switches-*` and not a fork's, and the live store's `scripts/skills-switch --verify <base> <head>` proves that only `metadata.fleet-consumers` and the README's generated catalog lines changed.
The live checkout's copy of that checker runs, never the pull request's, over a scratch repository that borrows the live store's objects, so the checkout is only read.
The head and target branch it proved must still be the pull request's afterwards.
Anything it cannot prove leaves the pull request on its standard tier, which gets the cross-family review.
Retiring a skill, editing its text and Hermes' hide lists stay reviewed.
So does any change to a skill the fleet's table reads as high by name, today `bitwarden-secrets`; the store's page offers no switch for one.
Why: the page's Apply waited on an agent and a review for a one-line route that the store's gate already checks, and one press of Undo reverses it.
No upstream proposal: the review script is this fork's own.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| A switch-only skills pull request is exempt | `bin/fm-code-review.sh` (header, `code_review_switches_only`, `code_review_switch_proof`, `code_review_tier`), `tests/fm-code-review.test.sh` (`test_status_exempts_a_switch_only_pull_request`) | none (fork files) | carried | ed7ea46a |

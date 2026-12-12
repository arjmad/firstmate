2026-12-11: the merge-gate review reads a review tier set by what a pull request touches, from the fleet's one table for every repository.
Arjun set this in the review redesign spec on 2026-12-10 (item 1, "Three tiers by what it touches"), and the helm dispatched it as phase 3 on 2026-12-11.
Decision: `bin/fm-code-review.sh` asks the fleet's classifier, `risk-tier --review <owner/name> --files <list>` (`$FM_RISK_TIER`, by default `${FLEET_NIX:-$HOME/nix}/bin/risk-tier`), for the tier, giving it each changed file's status, size and old name as GitHub lists them, and keeps no rules of its own.
A low pull request (docs, one machine's config, business records) merges on its checks alone: `status` reads it `exempt`, `publish` posts a `review` success saying so, `record` posts no record, and `review` runs no reviewer unless `--family` asks for one, and prints a zero finding count.
A standard pull request gets the cross-family review of [2026-12-11-cross-family-gate.md](2026-12-11-cross-family-gate.md), and a high one gets both families from the same `review` command.
A path the table does not name is high, and so is every failure to read the tier (no classifier, a file list that cannot be read or reaches GitHub's 3000-file cap, an answer that is not a tier), with a warning, so a failure never skips a review.
A pull request that edits its own gate files, as the gate self-edit check finds them, is high whatever the table says, in every gate self-edit mode, and so is one whose gate files cannot be listed.
`review` reads the tier at the head it then checks out, and a head that moved in between fails the review.
A repository's own `risk-tiers.toml` decides nothing here; business's records-only rule (Arjun, 2026-11-27, audit a3-48) moved into the fleet's table as low.
This supersedes the "no tier exempts a pull request" line of [2026-12-06-one-merge-path.md](2026-12-06-one-merge-path.md) and the per-repository table of [2026-10-19-risk-tiered-review.md](2026-10-19-risk-tiered-review.md); the `inf/` exemption is unchanged.
Not enforced yet: `record` does not check that a high pull request's newest run had both families; enforcement is the redesign's phase 5.
Why: a review spent on a docs or one-machine change finds nothing a revert would not fix, a money, gate or secrets change deserves a second model family, and one table the fleet reviews keeps the tiers in one place.
No upstream proposal: the review script is this fork's own.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The review tier from the fleet's classifier: low exempt, high both families, every failure and a gate edit high | `bin/fm-code-review.sh` (header, `code_review_tomllib_python`, `code_review_gate_scan`, `code_review_gate_check`, `code_review_tier`, `code_review_status`, `code_review_run`, `code_review_post_status`), `tests/fm-code-review.test.sh` (`test_status_reads_the_review_tier`, `test_review_runs_the_other_family`, the gate-off case), `tests/lib.sh` (`fm_fake_risk_tier`) | none (fork files) | carried | ac3e1a56 |
| The merge takes a low tier's exemption and the tests stand in for the classifier | `bin/fm-pr-merge.sh` (header), `tests/pr-merge-helpers.sh` (`make_case`, `run_pr_merge`), `tests/fm-pr-merge-gates.test.sh` (`test_review_tier_decides_whether_a_merge_needs_a_review`) | `bin/fm-pr-merge.sh` (header) | carried | ac3e1a56 |
| The docs of the review tier | `docs/task-lifecycle.md`, `docs/configuration.md`, `docs/scripts.md`, `.agents/skills/crewmate-delivery-protocol/SKILL.md` ("Code review") | same files | carried | ac3e1a56 |

2026-12-01: audit-1201-nova-2 traced the second gateway SIGTERM in audit finding sapna-83 to a post-merge steer.
A live checkout's post-update command deployed the merge and restarted Nova's gateway itself, but its output carried only a `gateway_restart=needed` verdict, which the steer passed on as a restart still owed, so the worker restarted the gateway again by hand outside any maintenance window.
Decision: a merge prints one `post-merge:` receipt for each post-update run that succeeded during its sync, and the steer that resumes a worker after a merge asks only for read-only checks of each named live checkout, never a redeploy or a service restart, and never passes on a post-update verdict as a step owed.
No upstream proposal yet: live-checkout post-update deploys that restart a service are this fleet's practice.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| After a merge's sync, one `post-merge:` receipt per live checkout whose post-update command ran, matched only on the sync's own success line, so a `STUCK:` line quoting one gives none | `bin/fm-pr-merge.sh` (post-merge sync block, header), `tests/fm-pr-merge.test.sh`, `docs/configuration.md` | same files | carried | f6e4915f |
| The post-merge steer passes each receipt on and asks only for read-only checks, overriding a planned redeploy or restart and never relaying a post-update verdict as owed | `.agents/skills/ship-landing/SKILL.md`, `bin/fm-branch-prompt.sh` (Standing merges), `tests/fm-branch-supervision.test.sh` | same files | carried | f6e4915f |

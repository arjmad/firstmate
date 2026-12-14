2026-12-14: Arjun retired away mode and kept ordinary supervision and quiet updates.
A startup notice cannot request quiet mode. Retiring an old session must keep undelivered work available to ordinary supervision.
A shared pull request uses the current task's authority and the normal merge checks. Live holds still apply across owners.
The [review tiers](2026-12-11-review-tiers.md) govern every branch.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| Retire away entry, return summary and prompt routing | `.agents/skills/afk/SKILL.md` (removed), `.agents/skills/away-quiet-supervision/SKILL.md` (removed), `.agents/skills/quiet/SKILL.md`, `bin/fm-afk-return.sh` (removed), `bin/fm-operational-input.sh`, `bin/fm-supervision-instructions.sh` | Primary guidance, operational message recognition and supervision prompts | carried | 35a1b8e6 |
| Keep quiet startup explicit and recover buffered updates once after interruption | `bin/fm-afk-contract.sh`, `bin/fm-afk-launch.sh`, `bin/fm-afk-start.sh`, `bin/fm-session-start.sh`, `bin/fm-supervise-daemon.sh`, `tests/fm-afk-launch.test.sh`, `tests/fm-session-start.test.sh` | Session entry, daemon lifecycle and recovery | carried | 35a1b8e6 |
| Route outstanding outcomes through ordinary supervision and keep Pi as the sole presenter on Pi | `bin/fm-supervision-engine-lib.sh`, `bin/fm-supervision-host.sh`, `bin/fm-wake-drain.sh`, `bin/fm-branch-outcome.sh`, `.pi/extensions/fm-branch-supervision.ts`, `.pi/extensions/fm-primary-pi-watch.ts` | Host outcome store, wake drain and extension dispatch | carried | 35a1b8e6 |
| Respect live holds and current task authority when several tasks share a pull request | `bin/fm-contributions.jq`, `bin/fm-merge-authority-lib.sh`, `bin/fm-pr-merge.sh`, `tests/fm-contributions.test.sh` | Contribution grouping and approval checks | carried | 35a1b8e6 |

2026-12-04: Arjun decided at the helm, in his Launchpad grill (Q2, "Both places (Recommended)"), that every open question to him is also a call Launchpad shows with the same options.
He answers in either place, the first answer wins, and the other place shows it answered; the helm's live picker stays as it is when he is at the helm.
That answer is the source and kind decision the apps vision's "Narrow by name" asks for: Launchpad's calls come from firstmate's captain holds, and a helm picker's question is one of them.
Decision: when `bin/fm-question-pretool-check.sh` allows a Claude `AskUserQuestion` picker in a primary home, each question is held as one captain call through `bin/fm-question-call.sh`, and the picker's answer is fed to `bin/fm-captain-hold.sh answers`, so the one keyed intake every channel feeds decides the first answer.
There is one record per question, the held row; nothing copies it, and Launchpad reads it with no change.
A picker still open when he answers on Launchpad stays on the helm screen, because nothing may drive his live session; whatever he then picks there is refused as already answered, and main's turn is told the first answer stands.
A question that does not fit a hold's choices (multi-select, four options) is held with its ask alone and its options in the reason.
A chat-reply ask stays the existing rule, a hold through `bin/fm-captain-hold.sh` with its choices, which no hook enforces.
No upstream proposal: Launchpad and the captain-hold choices are this fleet's.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| A helm picker's questions are held captain calls, and its answer goes through the keyed intake | `bin/fm-question-call.sh`, `tests/fm-question-call.test.sh`, `tests/fm-question-call-live-e2e.test.sh`, `docs/captain-hold-lifecycle.md` ("Channels that feed the intake"), `docs/verification/runtime-backends.md` ("Claude helm picker as a held call") | `bin/fm-question-pretool-check.sh` (`allow`), `.claude/settings.json` (PostToolUse `AskUserQuestion`), `AGENTS.md` section 9, `docs/scripts.md`, `bin/fm-test-run.sh`, `tests/fm-primary-hook-scope.test.sh`, `tests/fm-question-pretool-check.test.sh`, `.agents/skills/operational-home-layout/SKILL.md`, `.agents/skills/captain-hold-lifecycle/SKILL.md` | carried | 01ad11c8 |

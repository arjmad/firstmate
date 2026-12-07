PR: #292

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The coding guidelines say to run `bin/fm-lint.sh` on the changed shell scripts, not with no arguments, so local lint gets CI's source-following checks (2026-12-03: the example filters to `*.sh`, because an unfiltered list failed a changed `.md` file as shell) | `.agents/skills/firstmate-coding-guidelines/SKILL.md` (the fm-lint rule) | `.agents/skills/firstmate-coding-guidelines/SKILL.md` | carried | ac3e1a56 |

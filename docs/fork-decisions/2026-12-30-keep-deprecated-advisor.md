2026-12-30: Arjun, asked on Launchpad "Claude's second-opinion model turns off on January 5; keep it with Anthropic's temporary switch, or drop it?", answered "Keep it for now".
Decision: every Claude ship, scout or relaunch that passes `--advisor` also sets `CLAUDE_CODE_ENABLE_DEPRECATED_ADVISOR=1`, and a launch with no advisor stays as it was.
Why: Anthropic turns the deprecated advisor off on January 5, 2027 UTC for subscriptions and Console accounts, and documents this variable as keeping it on, with Claude Code 2.1.353 or later.
Anthropic's docs named no end date for the switch on 2026-12-30, so a later release may still remove it.
The switch rides the launch environment because Claude Code ignores it in project and local settings.
This extends the [2026-11-14 advisor decision](2026-11-14-claude-advisor.md); no model, effort or advisor choice changes.
No upstream proposal: the advisor pairing is this fleet's spend choice.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| A Claude launch that passes --advisor also sets `CLAUDE_CODE_ENABLE_DEPRECATED_ADVISOR=1` | `bin/fm-spawn.sh` (header, `launch_template` claude `__CLAUDEADVISORENV__`), `tests/fm-spawn-dispatch-profile.test.sh`, `tests/fm-control-relaunch.test.sh`, `docs/configuration.md` | same files | carried | ed7ea46a |

2026-12-01: Arjun approved idea idea-fix-in-context-at-failing-call-test in the 12-01 helm grill.
In the 11-20 Nova logo slip, one test ruled out every compaction-keyed fix before any replay was spent: would the fix have been in the agent's context at the failing call?
Decision: diagnostic-reasoning asks that test before choosing a guidance or config fix, and rules out a fix that fails it.
No upstream proposal yet.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| One line in "Scope and act on the result": rule out a guidance or config fix that would not have been in context at the failing call | `.agents/skills/diagnostic-reasoning/SKILL.md` | same file | carried | ac3e1a56 |

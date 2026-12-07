2026-11-28: Arjun chose "All six (Recommended)" at the helm for the six helm context savings, after the helm session of 11-27/28 compacted 34 times in 32 hours.
Item 4 splits the big skills into a short core plus references, because Claude Code re-injects every skill invoked earlier in a session after each compaction.
`stow`, `process-event-sources` and `bearings` each keep a `SKILL.md` core that holds the triggers, the hard rules and the common path, and move rarely used detail into `references/` files that the core names at the step that needs them.
The moved text is verbatim, apart from link depth and the few cross-references that had to name their new place, so no rule is rewritten.
Every rule that guards unlanded work, captain calls, memory removal or publication stays in the core, or is enforced by a core rule that the reference only details, and `/stow quick` needs only the core.
`ship-landing` and `updatefirstmate` stay whole: the movable text is about 1.7 KB of 11.5 KB and 1.2 KB of 10.1 KB, because nearly all the rest is merge, teardown and update guards.
A later upstream sync that edits a moved paragraph ports that edit into the reference file that now holds it, and an edit to a stub section keeps the stub's pointer.
No upstream proposal: the split serves this fleet's helm load.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| stow core plus references for the pass horizon, cold-tier format, offload, one-time migration and cascade | `.agents/skills/stow/SKILL.md`, `.agents/skills/stow/references/` (`pass-horizon.md`, `cold-tier.md`, `offload.md`, `migration.md`, `cascade.md`), `docs/documentation-audiences.json` | same files | carried | ac3e1a56 |
| process-event-sources core plus references for recovery, the remote-reply, quota and external adapters with `when` and `quota` wakes, and the runner guarantees | `.agents/skills/process-event-sources/SKILL.md`, `.agents/skills/process-event-sources/references/` (`recovery.md`, `adapters.md`, `guarantees.md`), `docs/documentation-audiences.json` | same files | carried | ac3e1a56 |
| bearings core plus references for the file-mode report and contribution follow-up | `.agents/skills/bearings/SKILL.md`, `.agents/skills/bearings/references/` (`file-report.md`, `contributions.md`), `docs/documentation-audiences.json` | same files | conflicted | ac3e1a56 |

2026-12-03: Arjun ruled in the fleet repository that the helm and fleet Claude Code sessions use native auto-compact with no override (arjmad/fleet pull request 1381, `docs/fleet-policy.md`).
Decision: firstmate's crew compaction window is retired, superseding the [2026-11-12 record](2026-11-12-crew-compact-window.md).
`config/crew-compact-window` is no longer read, inherited, or checked, and a Claude ship or scout launches with no `CLAUDE_CODE_AUTO_COMPACT_WINDOW` and records no `compact_window=`.
A relaunch still drops a stale `compact_window=` from a record written before the retirement.
The helm's own launch settings in `config/primary-harness` are a separate setting and stay as they are.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| A relaunch drops a stale `compact_window=` from a record written before the retirement | `bin/fm-spawn.sh` (`preserve_relaunch_meta` dropped keys and its comment) | same file | carried | 5091e530 |

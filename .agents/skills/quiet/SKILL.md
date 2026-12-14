---
name: quiet
description: Load when the captain asks for /quiet or /quiet off, or the quiet daemon owns supervision.
user-invocable: true
metadata:
  internal: true
---

# Quiet supervision

Batch routine updates. Still surface decisions, findings, failures, credentials
and work ready for review. Keep every ordinary approval and supervision rule.
Ordinary chat continues as usual. Quiet mode never holds work for later.

## Enter or refresh

1. On Pi and pi-signed the supervision branch already handles routine wakes.
   Else run `bin/fm-afk-launch.sh quiet-check`. Exit 0 needs no change.
   If it reports a paused session, tell the captain when it retries.
   On exit 1 continue below. For other errors report the blocker.
2. Run `FM_AFK_MODE=quiet bin/fm-afk-launch.sh enter`. On success use
   `bin/fm-afk-launch.sh start` where a separate terminal is supported.
   On Claude or Grok use `bin/fm-afk-launch.sh start-native` and start
   `FM_AFK_STATE_PREPARED=1 bin/fm-afk-start.sh` in the harness's tracked
   background tool, never shell `&`. T3 Code has no separate daemon terminal.
   If startup fails, run `bin/fm-afk-launch.sh stop` and resume the ordinary
   supervision protocol. Confirm the daemon is running before announcing quiet.
3. While the daemon owns the watcher, never arm another. Treat its
   `away-supervisor` messages as internal escalations. For a record-backed
   doorbell, read it with `bin/fm-operational-input.sh open <path>`.
   A startup notice or a shared message prefix does not select quiet mode.

## Exit

Only an explicit `/quiet off` or request to resume normal updates ends quiet.
If no daemon was needed, leave the ordinary supervision cycle running.
Otherwise run `bin/fm-afk-launch.sh stop`. If it fails, fix the reported
problem and retry before starting another watcher. Run `bin/fm-wake-drain.sh`
and read any pending quiet digest at the path it prints. Check unconfirmed
deliveries against the session before acting. Handle outstanding items once,
acknowledge the drain and resume supervision under section 8 of `AGENTS.md`.

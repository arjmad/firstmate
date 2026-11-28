# process-event-sources: what the runner guarantees, exactly

The `process-event-sources` skill reads this reference before it describes what the runner or an adapter guarantees.

Supported by tests:

- output that reached the runner is stored atomically at mode `0600` **before** any event referencing it is published;
- the remote-reply adapter reads its append-only source non-destructively from an offset plus prefix hash, so a pre-capture retry can derive the same bytes again, while source truncation or replacement is detected rather than silently rebased;
- proactive delivery, adapter-owned terminal retirement, and adapter-owned automatic application follow the operating contract in [`docs/configuration.md`](../../../../docs/configuration.md);
- a durably captured result with no handled acknowledgement remains eligible for bounded re-announcement across any number of drains and restarts, and repeat wakes retain the same source and sequence for deduplication;
- the handled acknowledgement is generation-keyed to the exact source and sequence, private, path-safe, durable, and idempotent, and is the only thing that stops re-announcement;
- one identity-matched owner per canonical source, across homes that share one underlying source store;
- registration and ownership transitions share one per-source boundary, release is generation-bound, and uncertain process identity preserves the source for retry;
- leaderless PID/PGID-reuse ambiguity preserves the claim without signalling or replacement, as owned by the operating contract in [`docs/configuration.md`](../../../../docs/configuration.md#process-to-event-sources-stateprocevent);
- runner lifetime, owner-lease, and launch-pacing guarantees follow the operating contract in [`docs/configuration.md`](../../../../docs/configuration.md#process-to-event-sources-stateprocevent);
- stored argv is executed directly, so an argument containing spaces or shell metacharacters is never re-split or interpreted;
- oversized output is bounded rather than published whole or silently dropped.

The `when` adapter's guarantees are part of the operating contract in [`docs/configuration.md`](../../../../docs/configuration.md#process-to-event-sources-stateprocevent).

**Not true, and never to be claimed:** at-least-once, no-loss, or lossless delivery, and no generic exactly-once effect either - the handled acknowledgement only stops re-announcement, it says nothing about whether a paired external effect performed before the acknowledgement call actually completed, so a crash between that effect and the call can still repeat the effect on the next replay.
Also never claim that a source cannot refresh its owning home's lease: that rule is confused-agent-grade and a deliberately marker-stripping source is out of scope, per the operating contract in [`docs/configuration.md`](../../../../docs/configuration.md#process-to-event-sources-stateprocevent).

The currently published `lavish-axi poll` destructively clears feedback before returning it.
A result lost after that clearing and before the runner reads the process output is unrecoverable, and no firstmate wrapper can close that source-side window.
The remote-reply adapter removes that particular pre-capture window by never consuming its source, but it cannot recover bytes truly lost from the remote log itself.
Say these boundaries plainly wherever the behavior is described.

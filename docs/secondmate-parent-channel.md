# Secondmate parent channel

This note records why a secondmate home's captain-facing outcomes are delivered by scripts instead of by the mate model, and which script delivers each one.
`bin/fm-parent-channel-lib.sh` owns the channel contract: where the channel lives, how a line is appended, and the return codes every publisher shares.
[`remote-secondmates.md`](remote-secondmates.md) owns the transport that carries the remote form of the channel back to the parent.

## The problem

A secondmate is a firstmate in its own home, and nobody reads its chat: the captain and the main firstmate see only what is appended to the parent channel.
On 2026-09-02 four outcomes across two mate homes never reached the captain.
The watcher had delivered the parent's request within a minute each time, the mate did the work, and then the mate addressed "captain" in its own chat instead of appending to the channel.
The cause is structural rather than a one-off lapse: the mate can satisfy the [address rule in `AGENTS.md`](../AGENTS.md#firstmate) in local chat while missing the charter's later return-channel instruction.
The captain's framing of the requirement was: "the root problem is not specific to PRs, right? it looks like any message or outcomes from second mates can miss. we need to make sure our fixes are addressing this in a principled, fundamental way, not surgically treating the symptoms of just this PR update miss."
A PR-ready report was the observed symptom, but a finding, a decision, a blocker, and a failure all fail the same way, because every one of them depended on the mate model remembering to write one line.

The design goal is therefore: the parent channel must not depend on the model remembering to write to it.

## The design

The delivery rule has one sentence: the scripts report facts, the mate reports judgement.
Every captain-facing outcome that leaves durable evidence in the mate home is published on the channel by the script that records that evidence, at record time or on the next supervision poll, and the charter reserves the mate's own appends for judgement.

| Outcome | Durable evidence in the mate home | Published by |
|---|---|---|
| Ship child PR ready | the child's `done:` PR ready line, whose accepted spellings the publisher below owns; `pr=` in the child's record once registered | `bin/fm-inactive-reconcile.sh` on the next poll with the child's line; `bin/fm-pr-check.sh` at registration with the canonical URL, or after the green report when [`config/ready-after-green`](configuration.md#pr-ready-line-after-green-configready-after-green) is set |
| Scout child findings | the child's `done:` line plus `data/<child>/report.md` | `bin/fm-inactive-reconcile.sh` on the next poll, with the report pointer |
| Child failed | the child's `failed:` line | `bin/fm-inactive-reconcile.sh` on the next poll |
| Child decision escalated to the captain | the task held in the mate backlog as its gate's record, until the main home relays the captain's answer (below) | `bin/fm-captain-hold.sh hold`, and its answer by `answer` |
| PR merged | the merge poll or the mate's own merge | `bin/fm-merge-outcome-lib.sh`, whose line carries every `corr=` token the mate's earlier lines keyed to that task hold (`fm_parent_channel_task_corrs`), so it answers those requests too |
| A row the parent handed this home closed | the row's close in the mate backlog, and its `state/inbox/.handed-in/<row-id>` record | `bin/fm-inbox.sh` close-reply, which every close step runs (`fm_backlog_close_reply`, `bin/fm-tasks-axi.sh` done and rm); the watcher poll's `close-handed-off` reports a close that ran no close step |
| Idea or noticed captain call | none in the mate home: the filing itself | `bin/fm-noticed.sh file`, at filing time |
| Child leaving the home | its final ledger line | `bin/fm-teardown.sh`, which refuses to remove the child while that line is undelivered |
| Child ended silently | terminal current state with a silent ledger | the existing inactive-outcome scan in `bin/fm-inactive-reconcile.sh` |
| Answer to a marked request | a correlated line guarded by the pending-reply record | `bin/fm-secondmate-report.sh`, which resolves the parent channel from the mate home; the pending-reply guard repairs a line stranded in the local mate's same-basename status file before recovery or escalation; [opt-in child results](configuration.md#correlated-reply-child-state-configreply-child-state) can accompany the answer |
| An outcome that exists only in the mate's reasoning | none | the charter and the `AGENTS.md` carve-outs only |

The ledger delivery reads files, plus a local git reachability check on a ship `done:` with no delivery record yet (`bin/fm-dod-lib.sh`): it calls no harness, no forge, and no current-state reader, so it is identical for every harness and runtime backend.
Each delivery is keyed with the first eight hexadecimal characters of its receipt fingerprint and uses the shared append contract above, and the ledger path reuses the inactive scan's per-fingerprint receipts, so a replayed poll or restart cannot deliver an event twice while a genuinely new terminal event is delivered again.
A duplicate line is harmless and a missed one is not, so the mate may still append its own judgement about a delivered outcome, and the parent reads the script's line as the fact and the mate's line as commentary.
In the parent home, the report of the mate's close of a row `bin/fm-backlog-handoff.sh` moved to it closes the forwarding row the move left there and answers that row's handoff note; the HANDED-IN ROWS section and `cmd_close_handed_off` in `bin/fm-inbox.sh` own that rule.
For marked replies, the report helper accepts no caller-selected destination and uses the channel resolver for both local and remote homes; its script header owns the exact invocation contract.
The pending-reply guard may restate only the correlated line from a local mate's `state/<mate-id>.status` onto the parent channel, which repairs the common parent-home versus mate-home mixup without accepting arbitrary mate-home sightings as acknowledgement.
Other correlated mate-home status lines remain wrong-home evidence, while a remote home's routed `state/parent-replies.status` is already the parent channel and is not classified as wrong-home.
The mate home's own status scans treat that remote channel the same way: `status_scan_parent_channel_exclude` in `bin/fm-classify-lib.sh` resolves the outbound path through the same `bin/fm-parent-channel-lib.sh` binding, and the watcher's signal scan and heartbeat backstop, the away-mode daemon's catch-all scan, and the fleet-wide folds skip exactly that resolved path, never a file name.
The remote reply adapter already mirrors every channel line into the parent home, so folding the channel again here would only spin spurious wakes and a phantom `parent-replies` task, while a `parent-replies.status` in a main home or in a local mate is an ordinary task log that keeps folding and waking.
A missed-reply escalation includes the complete first sighting path and line number in readable shell-escaped form.
A correlated reply answers the request, not the work behind it.
[Correlated reply child state](configuration.md#correlated-reply-child-state-configreply-child-state) describes the optional record path and its separate parent and secondmate opt-ins.

## Ideas and captain calls belong to the main home

A secondmate hands every idea and every captain call to the main home, by a fleet-handoff notice or a parent-channel line, and never keeps one held in its own backlog (Arjun, 2026-11-20, deep-audit item a7-25).
The main home's Monday idea sweep and its answer and defer tools work only the main home's backlog, so a call or idea held only in a mate home is missed by the sweep and cannot be answered there, even where a bearings board shows it.
A mate's routine noticed rows stay in its own backlog, and the main home's Monday sweep triages them from the mate's home summary (the noticed-queue skill's Mate queues duty).
`bin/fm-noticed.sh file` does this itself in a mate home: an idea or a `--call` item becomes one keyed `needs-decision [key=noticed-queue-<id>]: noticed-queue ...` line on the parent channel, carrying every field the main home files it from, and no local row; its header owns the line's fields.
The main home files that item in its own backlog's intake lane and closes the key with `bin/fm-send.sh <mate-id> --resolve-key noticed-queue-<id> "filed in the main home as <id>"` (the noticed-queue skill).
An open local row filed again with `--call` stays a local row instead, because it tracks the mate's own work: it is held for the captain, not put in the mate's intake lane, which no triage reads, and `bin/fm-captain-hold.sh` publishes that hold to the main home, which mirrors it and returns his answer (`bin/fm-mate-calls.sh sync`, below).
Where the mate's own machinery needs a local record - a child's attested inventory or teardown gate registers its open call in the mate backlog ([captain-hold lifecycle](captain-hold-lifecycle.md)) - `bin/fm-captain-hold.sh` publishes that hold by the row above.
That local row is only the gate's record: the main home holds the call for the captain as one row under the same task id, and his answer there reaches the mate's row once.
`bin/fm-mate-calls.sh sync`, which the main home's watcher runs (`mate_calls_tick`), mirrors each open `captain-hold-<task>-<n>` key into that row, delivers the answer recorded on it to the mate's own `answer` path, retries until the mate's `resolved` line for the key arrives, and retires the row when the mate's script settles the call itself; its header owns each case.
A mate home that keeps its backlog in the same Fleet Tasks store holds its call as its own row (the row's `home` is its id), so the sync holds no mirror for it and delivers nothing ([homes](fork-decisions/2026-12-11-fleet-tasks-homes.md)).
Launchpad shows that row once as the mate's call and takes words only, which reach firstmate.
Firstmate relays them through the delivery the sync uses, keyed from the call's channel line: `printf '%s' '<his words>' | bin/fm-on.sh --stdin <mate-id> fm-captain-hold.sh deliver <task-id> --key captain-hold-<task-id>-<n>`, which closes the call.
When his words send the work back to the mate's queue instead, the same command ends with `--release`.
A local mate runs the same `fm-captain-hold.sh deliver` with its own `FM_HOME` and directory overrides.

## What is deliberately not built

- No mirror of the mate's chat: chat can mix outcomes with other conversation, so choosing which sentence is an outcome would itself be model behavior, and every harness exposes turn text differently.
- No threshold escalation of a child's open decision or blocker: a decision the mate escalates is a captain hold, which is published; a decision the mate neither answers nor escalates is a supervision-quality question, separable from channel delivery.
- No second watcher or standalone scanner: a lightweight ledger pass runs inside the secondmate's [inactive-outcome scan](architecture.md#event-driven-supervision) and reuses its receipts and upstream append.
- No orphan lifecycle: teardown refuses instead of removing an undelivered outcome, the same way it refuses on other unlanded conditions.

## Regression coverage

`tests/fm-inactive-reconcile.test.sh` covers the ledger delivery against real ledgers with no harness: immediate done and failed delivery with note, PR, mode, posture, and report pointer, once-only delivery across polls, a ship `done:` withheld while its named head exists only in the worker copy, a pending one still delivered after teardown removes that copy, a line still being appended, later routine status prose not minting a fresh parent event because the inactive receipt identity binds structured fields only, the remote route, the yield of the inactive path to a terminal ledger, and the real watcher poll driving it.
`tests/fm-captain-hold-lifecycle.test.sh` covers a mate home publishing a hold, its answer, and a distinct occurrence on re-hold, and a main home publishing nothing.
`tests/fm-mate-calls.test.sh` covers a mate's call held once in a real main home and answered once in the mate: a Launchpad answer delivered, an unreachable mate retried, an exact replay, a second answer refused, a call closed outside its script, an answer for an earlier occurrence, a stale page's answer or deferral naming an older call (`call=<key>`), a torn-down task, a call settled in the mate, a hand-written resolve, a new occurrence reusing the row, the same words for a recurring call, an older key left open, changed choices, a mirror archived before delivery, a forwarding row handed back once, an id conflict, the remote route, and a store mate's own call left to the mate and answered by relayed words.
`tests/fm-noticed.test.sh` covers a mate home handing an idea and a `--call` item up with no local row, the line reading as a parent decision that a `resolved` line for its key closes, a routine item still filed locally, and a missing parent binding failing loudly.
`tests/fm-pr-merge.test.sh` covers the PR-ready line at registration and the merge outcome's upward report.
`tests/fm-backlog-handoff.test.sh` closes a handed-off row's copy in a real mate home by every route (merge, covering ship, teardown, forced teardown, refile, remove, a bare `tasks-axi` close) and asserts the parent's forwarding row closes, and covers a report the close could not write, which the mate's poll retries.
`tests/fm-teardown.test.sh` covers teardown delivering a child's final line and refusing when the channel cannot be written.
It also covers the registration-time ready line and its withholding until checks are green under `config/ready-after-green`.
`tests/fm-brief.test.sh` pins the charter's channel rule.
`tests/fm-pending-reply.test.sh` covers helper-selected local routing, remote-channel classification, same-basename restatement before false escalation, readable wrong-home diagnostics, the rule that arbitrary mate-home sightings never acknowledge a reply, default compatibility with existing settings, and the opted-in child result recorded on a correlated reply, including unfinished and finished children, missing or hand-written results, a routine resolution that appends no parent line, and an escalation close note that repeats the recorded child result.
`tests/fm-parent-channel-scan-exclusion.test.sh` covers the home-shape-aware scan exclusion against real remote, main-home, and local-mate fixtures: the watcher signal scan, both heartbeat backstops, the fleet-wide folds, and the real `fm-wake-drain.sh` end to end.

## Live verification

[`verification/secondmate-parent-channel.md`](verification/secondmate-parent-channel.md) records the dated live run: real tmux panes, both real watchers re-armed after each wake, and no model, with every delivered parent line and the parent wake it produced.

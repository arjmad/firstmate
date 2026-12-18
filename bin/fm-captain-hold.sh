#!/usr/bin/env bash
# fm-captain-hold.sh - deterministic mechanics for tasks held for the captain.
#
# The semantic policy is owned once by
# .agents/skills/captain-hold-lifecycle/SKILL.md. This script never reads
# report, visual-review, chat, or terminal prose to guess whether the captain
# owes an answer. The invoking agent decides what is genuinely waiting on the
# captain; this script supplies guarded creation, a durable record of what the
# captain actually said, the investigation completion gate, and the one
# keyed-answer intake every channel feeds.
#
# There is no separate decision type. A captain call is an ordinary backlog
# task held for the captain through this script's mandatory `hold` subcommand,
# and its identity is simply the task id. Older installs created derived
# `<origin>-decision-<key>` identities through bin/fm-decision-hold.sh; those
# rows are already plain task ids, so they keep working here unchanged, and
# the legacy inputs noted below resolve them without a migration.
# All backlog reads and mutations address the active home's configured data
# directory the way bin/fm-backlog-transition-lib.sh does, which keeps main-home
# and secondmate-home ownership aligned with the work that discovered the call.
#
# Usage:
#   fm-captain-hold.sh hold <task-id> --reason <reason> \
#     [--title <title>] [--repo <repo>] [--origin <origin-id>] [--until YYYY-MM-DD] [--due YYYY-MM-DD] \
#     [--pause-origin] [--batch place:<name>|board:<task-id>] [--kind reversible|arjun-only] \
#     [--options '<A>|<B>[|<C>]' [--recommend <option>]] [--ask <question>] [--keep-choices] \
#     [--secondmate <secondmate-id> --secondmate-key captain-hold-<task-id>-<n>]
#   fm-captain-hold.sh choices <task-id> (--options '<A>|<B>[|<C>]' [--recommend <option>] [--ask <question>] | --ask <question>)
#   fm-captain-hold.sh answer <task-id> --decision-file <path> [--release]
#   fm-captain-hold.sh defer <task-id> --until YYYY-MM-DD --decision-file <path> [--reason <reason>]
#   fm-captain-hold.sh defer-batch <tag> --until YYYY-MM-DD --decision-file <path> [--reason <reason>]
#     [--only <task-id>]... [--missed-by YYYY-MM-DD]
#   fm-captain-hold.sh answer-batch <tag> --decision-file <path> [--release | --recommended]
#   fm-captain-hold.sh pr-policy <task-id> <PR-url> <merged|closed|terminal> <close|release>
#   fm-captain-hold.sh settle-pr <task-id> <PR-url>
#   fm-captain-hold.sh answers [<legacy-origin> | --any-origin] --source <provenance>   (keyed answers on stdin)
#   fm-captain-hold.sh reconcile-requests --source-id <source-id> --source <provenance>   (task ids on stdin)
#   fm-captain-hold.sh bind <source-id> [<legacy-origin> | --any-origin]
#   fm-captain-hold.sh unbind <source-id>
#   fm-captain-hold.sh binding <source-id>
#   fm-captain-hold.sh complete <origin-id> (--none | <task-id>...)
#   fm-captain-hold.sh board-link <origin-id> <url>
#   fm-captain-hold.sh inventory-open <origin-id>
#   fm-captain-hold.sh verify <origin-id>
#   fm-captain-hold.sh open <task-id> [--identity] [--distinguish-absent]
#   fm-captain-hold.sh carried <task-id> --by <follow-up-task-id>
#   fm-captain-hold.sh diverged
#   fm-captain-hold.sh reconcile list
#   fm-captain-hold.sh reconcile close <task-id> --evidence-file <path>
#   fm-captain-hold.sh reconcile note <task-id> --note-file <path>
#   fm-captain-hold.sh deliver <task-id> --key captain-hold-<task-id>-<n> [--release]   (his words on stdin)
#   fm-captain-hold.sh mate-answer <task-id>
#   fm-captain-hold.sh mate-resolved <task-id> --secondmate <secondmate-id> --key <key> --evidence-file <path>
#   fm-captain-hold.sh mate-stale <task-id> --key <key> --why <text>
#
# `--secondmate`/`--secondmate-key` on `hold` and the four verbs after
# `reconcile note` hold a secondmate's call once in this home and deliver his
# answer to it; bin/fm-mate-calls.sh runs them (docs/secondmate-parent-channel.md).
# `hold` records the binding as a `Secondmate call: <secondmate-id> <key>` body
# line, takes the call's kind, choices and question from its stored reason
# prefix when no --kind is given, reopens an answered mirror for the
# secondmate's next key, and refuses a key older than the bound one. `answer`
# refuses --release on such a row, since the call's work runs in the
# secondmate's home. FM_CAPTAIN_HOLD_EXPECT_OCCURRENCE=<n> makes `answer`
# refuse, as "moved on", an answer for any call on the task but its <n>th;
# `deliver` sets it from the key.
#
# `-h`/`--help`, alone or as a subcommand's first argument, prints this text
# and changes nothing. Every id is a privacy-safe slug that may not begin with
# `-`, so a mistyped option is refused rather than recorded as an id.
#
# `hold` places an existing task under an active captain hold, or creates the
# task first when no work item exists to hold (--title required to create; the
# optional --origin records provenance in the new task's body and supplies the
# default repo from that origin's metadata). Prefer holding the work item the
# question gates over minting a new row. Creating a missing row uses
# `tasks-axi add --kind captain`: that kind is backlog metadata, and the Beads
# adapter maps it to native issue type `task`. Captain holds have no due
# semantics (`--until` is the optional hold deferral), so the create waives
# Beads `due.required` through `BD_DUE_REQUIRED` rather than inventing a due
# date or registering a `types.custom` captain issue type. The command records
# a UTC `Captain hold set:` timestamp in the task body: repeating an active
# hold preserves the existing timestamp, while re-holding released work starts
# a new lifecycle. A task already closed is refused rather than reopened.
# With FM_CAPTAIN_HOLD_IF_UNHELD_CAPTAIN_ROW=1, the filing hold
# bin/fm-tasks-axi.sh runs, `hold` re-checks an existing row under its control
# lock and prints `skipped: <id>`, changing nothing, unless the row is open, of
# kind captain, owned by arjun, and carries no hold of any kind.
# `--origin` also records the origin on a `Captain hold origin:` body line, which
# `complete` and `verify` check. The reason may hold parentheses and line breaks:
# tasks-axi refuses them, so `hold` escapes them where it writes the reason and
# readers decode them (bin/fm-hold-reason-lib.sh owns the encoding).
# `hold` also records the captain as the row's owner (`Owner: arjun`, the
# record bin/fm-backlog-owner-lib.sh owns): a call held for him is his next
# move. A created row carries the line from its first write. Releasing a hold
# (`answer --release`) hands the row back with `Owner: fleet`, because the
# captain has answered and the work resumes; record arjun again through `fm-tasks-axi.sh owner` when
# steps of his own remain.
# `--until` records the captain's own deferral date through `tasks-axi hold
# --until`, so a "revisit later" answer is stored as a date instead of a live
# card.
# A call filed without `--until` stays live, with no back-on date. A `Due:
# YYYY-MM-DD` body line (bin/fm-backlog-row-lib.sh owns it) means only an
# outside deadline: `--due` records the date it names on any hold, and no date
# is invented for a call that has none (fork patch,
# docs/fork-decisions/2026-11-20-captain-call-due-is-a-real-deadline.md). A
# title opening with a `[YYYY-MM-DD]` date is refused when creating a row.
# `--pause-origin` says the `--origin` worker can do nothing until this call
# is answered: once the call is held, that worker is recorded as paused on it
# and holds no worker slot until `bin/fm-worker-pause.sh resume` gives it one
# back (that script owns the record and the slot rule; fork patch,
# docs/fork-decisions/2026-12-17-paused-workers-free-slot.md). It needs
# `--origin`, is refused with `--until` (a deferred call is not waited on) and
# when the origin is the held task itself (a held work item's worker is torn
# down or works on), each before anything is written.
# `--batch` records the row's `Batch:` tag (the same line `fm-tasks-axi.sh
# batch` writes), which groups a board's members (`board:<task-id>`) or one
# place's errands (`place:<name>`). A call's group comes only from that tag,
# so a new call filed with neither a tag nor `--options` (it would show as
# taking his own hands) prints a warning on stderr naming `--batch`, unless
# its row is an idea or noticed item, which the Monday triage groups, and
# `board-link` warns for each call it links that carries no tag; neither
# refuses, because a call with its own outside deadline stays its own call.
#
# HOLD KINDS (fork patches, docs/fork-decisions.md 2026-10-14 and
# 2026-11-01).
# `--kind` classifies the call. `arjun-only` covers money, credentials,
# deletions, customer-facing changes, external commitments and Sapna's domain;
# `reversible` is every other call. Every hold waits for the captain's answer:
# nothing releases itself, and `--default` and `--no-default` are refused
# because the 72-hour default release they configured was removed. The kind is
# stored as a prefix on the stored reason, so every surface that shows a hold
# reason shows it:
#   [arjun-only] <reason>
#   [reversible] <reason>
# The prefix is the only record of the kind: a hold written without `--kind`
# (including any later re-hold, or a bare tasks-axi hold) carries no prefix, so
# a kind cannot outlive the reason it was given with. A row held before the
# release was removed may still carry `default: <option>; releases <time>`
# after its kind. That default was the call's recommendation, so every re-hold
# (`choices`, `defer`) drops the segment and keeps the
# option: as `--recommend` when the call has options, and otherwise appended to
# the reason as `(recommended: <option>)`.
# A caller's own reason may not begin with a kind prefix.
#
# CHOICES (fork patch, docs/fork-decisions.md 2026-10-31).
# A call held for the captain may carry its own choices, so every surface can
# offer them as buttons instead of a generic Done. `--options` takes two or
# three labels split on `|`; each is one line of at most 60 bytes, holds no
# `]` or `;`, is not the reserved answer `later` or `reconcile` in any case,
# and differs from the others ignoring case. `--recommend` names the
# recommended one and must equal one of them, and every hold with `--options`
# must pass it. `--ask` is the call's question as the captain should read it:
# one line of at most 200 bytes with no `]` or `;`, usable with or without
# options. Choices need `--kind`, because they ride on the
# same reason prefix, after the kind, in this fixed order:
#   [arjun-only; options: A|B; recommended: A; ask: Q] <reason>
#   [reversible; options: A|B; recommended: A] <reason>
# That prefix is the one machine-readable record: tasks-axi `list` and `show`
# expose it in hold_reason, and bin/fm-bearings-snapshot.sh projects it as
# board rows' choices. Like the kind, choices live and die with the reason:
# a re-hold that passes none drops them, unless it passes `--keep-choices`,
# which keeps the recorded kind, choices and question of a captain hold
# (active, or past its back-on date) wherever the re-hold passes none, and an
# unhold clears them. `choices`
# sets or replaces the choices on a call already held for the captain, keeping
# its reason, kind and date, and a retired default stands in for an omitted
# `--recommend`; `choices --ask` alone replaces only the question, keeping the
# recorded choices: it re-holds through `hold`, which refuses when the row was
# answered, released or re-held since it read it.
# `defer` keeps a call's choices through the re-hold.
#
# `carried` closes a released captain call whose work a follow-up task carried
# out and landed (deep audit 5 a7-52, fork patch
# docs/fork-decisions/2026-12-05-released-call-closes-with-its-follow-up.md):
# bin/fm-teardown.sh runs it for each row the landed task's `Covers:` line
# names. Under the task's control lock it closes the row only when it is still
# queued, of kind captain (on Fleet Tasks, whose release turns a call's kind
# captain into task and keeps no record of the kind it had, any task row
# carrying the store's answer record, so a held work row of kind task it
# released qualifies there too), holds nothing, its newest resolution record's mode is
# `released`, its owner is `fleet`, and it is not the follow-up's own row; it
# first adds a dated `Carried out by <follow-up-task-id> on <date>.` line, then
# closes it as an answered call closes. Prints `closed: <task-id>` and exits 0,
# or `left: <task-id> (<why>)` and exits 1 for a row that does not qualify (a
# row given back to arjun keeps his step), and exits 2 on an error.
#
# `answer` records the captain's exact words and resolves the call in the same
# act. It requires a non-empty captain decision file of at most 8192 bytes.
# With config/hold-answer-words present, it also refuses a file holding only
# an option selection (one letter or digit, bare, in parentheses, or followed
# by `.` or `)`, with any surrounding blanks), because the displayed option
# words must be recorded with it. It writes a resolution block while
# preserving the leading hold-set stamp until the close succeeds (the previous
# body is preserved and archived through tasks-axi --archive-body). It closes
# a question with `tasks-axi done` - or, with `--release`, lifts the hold with
# `tasks-axi unhold` so a captain-gated WORK item resumes without closing - and
# restores resolution-first body ordering. `--release` is attended-only: while
# the away-posture record exists (state/.afk-contract, or the daemon flag
# state/.afk, read as away; a quiet record is a present captain) it is refused
# before anything is written, so an unattended supervisor cannot free held work
# with its own words and then steer it; the captain releases the hold in an
# attended session. A closing answer without `--release` is not gated by
# posture. An exact retry also completes unfinished ordering normalization and
# is idempotent only when its requested close mode matches the newest record;
# a changed decision or a mode mismatch is rejected.
# A re-held task may record a new answer on top. On a task already closed outside this script,
# `answer` records the missing resolution block (the old `repair` path) only
# when the task still carries the captain-hold provenance tasks-axi preserves
# through a close, so an ordinary finished task cannot be dressed up as an
# answered captain call. A hold that expired by date (`--until` in the past) is
# still answerable: the surviving hold annotations, not tasks-axi's live
# `held:` bit, prove the captain owned it.
#
# `defer` records the captain's dated deferral of an open captain hold: the
# task is re-held with `hold --until` that date, keeping its kind, choices and
# reason, or with `--reason` replacing the reason while the kind and choices
# stay. The re-hold comes first and the words are recorded once it stands, so
# a call closed in between never carries a deferral it did not get. The exact
# words of the decision file then REPLACE the row's deferral record rather than
# adding to it (fork patch, docs/fork-decisions/2026-11-08-backlog-row-shape.md):
# the body keeps one current `Captain deferred:` block, every earlier block
# leaves the body, and the previous body is archived through tasks-axi
# --archive-body, so the replaced words stay recoverable in the note archive.
# Each replaced deferral leaves only its date and a short digest on one
# `Captain deferrals replaced:` line. A date may be today in the captain's own
# time zone, so only a date before yesterday in UTC (FM_CAPTAIN_HOLD_NOW
# overrides now) is refused. A deferral already recorded is a no-op whatever
# its date - when it is applied, or when a newer deferral has replaced it (its
# entry on that line), so a replayed older answer never rolls the date back.
# An undated `hold` that brings a deferred call back before its date replaces
# its current deferral the same way, so a replay never defers it again.
# It never closes or releases anything.
#
# `defer-batch` defers every open captain call whose body carries `Batch:
# <tag>` (bin/fm-backlog-row-lib.sh owns the line) together, through `defer`
# above with the same date, words and optional reason, and prints each row's
# `deferred:` or `failed:` line and a `defer-batch: <tag> deferred=<n>
# failed=<n>` summary. A row carrying the tag that is not held for the captain
# is left alone, since only his calls are his to defer. It fails when no
# captain call carries the tag or any row fails. On a Fleet Tasks home the
# store's batch_tag column names the tag, since Launchpad writes it without a
# body line, and the body line counts only where the column is empty. Each
# `--only` names a member to defer and leaves every member not named alone.
# `--missed-by <today>`, which `defer` takes too, is for a move nobody just
# asked for (bin/fm-backlog-overdue.sh's missed place days): read again under
# the call's lock, a call back on that day or later, or due before `--until`,
# is left as it is and printed `left: <id> (<why>)`, so the move never undoes a
# date or a deadline set since the caller chose it. It waits 20 seconds for a
# busy row (FM_CAPTAIN_HOLD_LOCK_WAIT), then fails with nothing written.
#
# `answer-batch` is one answer on a whole group (fork patch,
# docs/fork-decisions/2026-11-11-calls-grouped-by-what-it-takes.md): it
# answers every open captain call carrying `Batch: <tag>` through `answer`
# above with the same words, so each member closes (or, with `--release`,
# resumes) under every guard `answer` keeps. `--release` is attended-only
# like `answer --release`, and is refused before any member is touched.
# `--recommended` is the board's Accept all recommended: each member's record
# adds a `Choice picked: <its recommended choice>` line under the words, and
# a member that records no recommended choice is left open and reported
# `left: <id> (no recommended choice)`, because it still needs his own pick.
# It prints each member's `answered:`, `released:`, `left:` or `failed:`
# line and an `answer-batch: <tag> answered=<n> left=<n> failed=<n>`
# summary, and fails when no captain call carries the tag or any member
# fails. A replay is safe: a member already closed by the same words no
# longer carries an open call, so it is not touched again.
#
# ONE KEYED-ANSWER INTAKE, FED BY EVERY CHANNEL.
# "A keyed answer resolves its matching captain-held task" is a single
# capability, owned here and nowhere else. `answers` reads
# `<task-id>\t<answer>\t<label>[\t<mode>]` lines on stdin and resolves each named
# task through the very same `answer` path above, so every guard applies
# identically no matter which channel the answer arrived on. The key IS the
# task id - no identity arithmetic. With config/hold-answer-words present, an
# answer that is only an option selection (surrounding blanks ignored) needs
# the label carrying the option words as the captain saw them; a missing or
# blank label reports the row `skipped:` and
# feeds nothing, because missing words are never inferred. With that same flag,
# blank labels are omitted and a non-reconciled resolution record ends with one
# `Selected answer:` line only when it holds a single-line selection: the
# displayed label when present, else the answer, else a decision that is one
# line long. A multi-line decision with no `Answer:` or `Answer as shown to
# the captain:` line has no `Selected answer:` line.
# The optional fourth field selects the close:
# empty or `done` completes the task, `release` lifts the hold so held work
# resumes, and `until=YYYY-MM-DD` is the captain's deferral, recorded through
# `defer` above (reported `deferred:`) so a "later" answer never closes the
# call; anything else is skipped. A trailing `call=captain-hold-<id>-<n>`
# token, alone or after one of those, binds the line to the secondmate call a
# channel showed on a mirror row: it lands only while the row still mirrors
# that call (expect_mate_call), and a replay matches only that call's record.
# A `release` line while the away-posture
# record exists is reported as `refused:` under the same attended-only rule as
# `answer --release` and feeds nothing. A key that names no task, a task that is
# not held for the captain, or a task already closed is reported as `skipped:`
# and feeds nothing. A replayed delivery whose answer digest and requested
# close mode both match the newest record is reported `closed:` and is a no-op;
# a mode mismatch is skipped. The command exits nonzero when any key was
# skipped. `--source` is provenance text recorded in the
# durable decision, never a behavior switch: this command has no per-channel
# branch and no knowledge of chat, review decks, or any transport.
# Legacy input: an optional positional origin (or a stored concrete-origin
# binding) makes a key that names no task fall back to the old
# `<origin>-decision-<key>` identity, so an in-flight pre-collapse channel
# keeps closing its rows; `--any-origin` and the stored `(any)` marker mean
# what an absent origin means and are accepted for the same reason.
#
# RECONCILE IS RESERVED AT THIS INTAKE, NOT FILTERED IN A CHANNEL.
# The exact answer value `reconcile` means "go re-check reality", never "the
# captain answered". `answers` matches it before it reads the close mode,
# visibly refuses it, and never passes it to `answer`, so no channel and no
# card-declared mode can turn it into a close, release, or request. The exact
# value `later` is the captain's deferral, so without an `until=` mode it is
# refused the same visible way and the call stays held. A separate
# `reconcile-requests` intake verifies a captured source's binding before it
# records a durable request under `state/reconcile-requests/`.
#
# `reconcile` is the verify-then-decide half. Both outcomes require the pending
# request created by the captain's board selection. `close` is the moot outcome:
# it requires the evidence that made the call moot, writes a `reconciled` resolution record
# under a `Reconciliation evidence:` label so it can never read as the
# captain's words, and closes the task. `note` is the still-active outcome: it
# appends one dated `Captain hold reconciled:` note and leaves the hold in
# place. A normal answer also retires the request because the call is settled.
# `list` is the read-only enumeration.
# docs/captain-hold-lifecycle.md owns the semantics.
#
# A channel's ONLY job is to turn whatever it received into those keyed lines
# and pipe them here. It must never map keys to tasks, build decision records,
# choose a close mode beyond what its card declared, or close anything itself.
#
# `bind`, `unbind`, and `binding` record that a captured-answer SOURCE feeds
# this intake, for any channel whose answers arrive detached from their origin
# (a process-event source id, for example). The binding is a private record
# under `state/decision-bindings/`; a source with no binding feeds nothing, so
# this whole path is opt-in per source and an unbound source behaves as if it
# did not exist. `bind` deliberately does not require the source to exist yet,
# so a channel can be bound BEFORE it is armed. The optional second argument
# exists only for legacy pre-collapse records and callers: a concrete origin is
# stored verbatim and used as the composition fallback above, and
# `--any-origin` stores the same `(any)` marker a plain `bind <source-id>`
# stores. `binding` prints the stored value verbatim and `answers` accepts it,
# so the process-event runner's feed seam is unchanged.
#
# `board-link` records a board's new link on every still-open captain call in
# an origin's attested inventory, as one `Captain hold board: <url>` line plus
# the origin and time, once per link. Scout and ship teardown call it with each
# board they hand over to firstmate (bin/fm-procevent.sh `adopt-task`), so the
# link outlives the worker's status log whether or not it changed; a closed call,
# or an entry no longer in the live backlog because Done retention moved it out,
# is skipped, and a call whose state cannot be read fails the command.
#
# `inventory-open` prints `open` when an origin's attested inventory still
# holds an open captain call, resolving each entry as `board-link` does, and
# `closed` when it holds none: no attested inventory, every call answered, or an
# entry that resolves to no live task because Done retention moved it out. Ship
# teardown asks it before handing the ship's boards to firstmate; a call whose
# state cannot be read prints `open`, and any other output means "cannot tell",
# so a caller that must never drop a live call's board treats it as open.
#
# `complete` is the shared investigation and visual-review completion gate.
# It attests, in the origin task's metadata, the reviewed inventory of
# captain-held tasks that carry the origin's unresolved captain calls.
# `--none` is an explicit semantic attestation that the just-reviewed surface
# has no unresolved captain call, and is refused while the origin still has an
# open keyed status decision. With a non-empty inventory, every listed task is
# verified durable (docs/captain-hold-lifecycle.md owns the inventory checks),
# is never the origin itself, and, when `hold --origin` recorded one, was held
# for this origin; a hold with no recorded origin is accepted on durability
# alone and named in the output,
# the inventory is unioned idempotently into the metadata, and every still-open
# keyed status decision is transferred to its durable owner with a
# `captain-held [key=...]` status close naming the inventory. Later review
# passes may add ids. A post-teardown visual review can complete against the
# surviving report and tasks without recreating task state.
# `verify` is read-only and is called by scout teardown, so teardown cannot
# erase a source before this gate has succeeded: every recorded inventory
# entry must still satisfy the same durability and origin checks as `complete`,
# and no keyed status decision may be open.
# `complete` and `verify` also read an entry that markdown Done retention moved
# into the configured Done archive, where it counts only through a recorded
# resolution; no other subcommand reads the archive.
# Metadata compatibility: the attestation keeps the historical
# `decisions_reviewed=1` and `decision_keys=` keys, and an inventory entry that
# names no existing task resolves through the legacy `<origin>-decision-<entry>`
# identity, so pre-collapse metadata written by fm-decision-hold.sh verifies
# unchanged. An entry that exists as a task id is always that task. On the
# Beads backend an attested legacy markdown id that resolves to no task is
# accepted through the migrated row fm-hold-migration produced, found by the
# authoritative evidence first: a row whose notes carry the marker line
# "migrated from data/backlog.md id <legacy id>", alone or followed by
# " on <date>". Only when no row carries that line is the legacy id tried under
# the configured beads prefix, and that name-only guess is accepted solely for
# a single row still held for the captain; two such rows refuse rather than
# attest, and `complete` names each prefix-resolved row beside its attested
# legacy id so the guess stays auditable.
#
# `open` is the read-only predicate a mechanical closer asks before it may
# retire a task's row: is this task still an open captain call? Exit 0 means it
# is (not Done, hold kind captain), 1 means it is not, and 2 means the answer
# could not be established, so a caller that must never close a live call can
# treat "cannot tell" as its own case instead of as a no. With
# `--distinguish-absent`, an absent local task returns 3 instead of 1; a home
# with no backlog file counts as absent, because it records no captain calls.
# It prints nothing on these predicate results and mutates nothing, unless
# `--identity` asks it to print this call's
# LIFECYCLE identity, which it does on an exit 0 only. That identity - the
# hold-set stamp and the count of recorded answers - is what distinguishes two
# successive calls on one task id: re-holding released work starts a new
# lifecycle without necessarily touching the task's status log, so a consumer
# that bounds repeated work per call cannot use the task id alone.
# bin/fm-teardown.sh asks it before its automatic
# backlog close and, on 0, returns the row to Queued with its deliverable
# recorded instead (bin/fm-backlog-transition-lib.sh owns that transition), so
# holding the very work item a question gates is safe; only `answer` with the
# captain's words, evidence-backed `reconcile close`, or the opt-in PR policy
# below settles the call.
# bin/fm-watch.sh asks it when an ordinary
# crew task reaches a due stale alarm - its open backlog hold need not appear in
# the task's last status line - and on a 0 bounds repeated alarms from new pane
# hashes for the decision.
#
# `diverged` is the read-only guard over the seam between the two records of
# one captain call. See "record divergence" beside command_diverged below.
#
# With config/hold-pr-settle present, pr-policy declares which forge events
# answer this particular hold. It adds the structured PR link and atomically
# records data/<task>/hold-pr-policy.json: schema fm-hold-pr.v1, task, url, on,
# action, fingerprint (SHA-256 of the shown reason, title without its structured
# links, hold-set timestamp and resolution count), occurrence, and question (the
# hold_question_digest of the call it was declared against; a policy written
# before the field existed lacks it).
# `close` asserts the task contains only the decision; `release` preserves
# unfinished work. `terminal` accepts either merge or unmerged closure.
# No policy is inferred from links or prose. Re-holding invalidates the policy,
# and editing the reason or title makes it stale; linking another PR does not.
# A policy that can no longer settle is removed: silently once the task is done
# or no longer a captain hold, and with a non-zero exit naming the cause when
# the question changed or the PR ended in the other terminal state.
# A `release` policy waits while the home is away, like `answer --release`, and
# a later settle-pr applies it. Only github.com PRs supported
# by the contribution observer qualify. settle-pr reads that observer's durable,
# validated terminal evidence, never caller-supplied state or a captain answer.
# It records forge-closed/forge-released reconciliation evidence before changing
# the task, and retries interrupted settlement without duplicating the record
# only while the record answers the policy's question and, on a call still
# held, the call still asks it (pr_settle_record_is_retry).
# Successful settlement removes the policy after parent-channel publication.
# Removing the presence flag disables policy registration and settlement.
#
# Resolution records: the block written into the body names this script, the
# decision digest, a `Resolution mode:` of answered, released, repaired,
# reconciled, forge-closed, or forge-released, and a `Resolved at:` UTC
# YYYY-MM-DDTHH:MM:SSZ stamp of when the record was written (fork patch,
# docs/fork-decisions/2026-11-26-captain-answer-resolved-at.md), then a blank
# line and the labelled payload. An exact retry keeps the first record and its
# stamp; a record written before the stamp existed simply lacks the line.
# A `reconcile close` record, and a forge record under a policy that names its
# question, also carries a `Question digest:` of the call it settles (SHA-256
# of its reason, the title without its structured links, the hold-set
# timestamp and the secondmate call it mirrors), so a retry reuses the record
# only while both that question and its evidence are unchanged; a record
# without one matches on its evidence alone, as before (hold_question_digest,
# reconcile_record_is_retry, pr_settle_record_is_retry).
# Records written by the retired fm-decision-hold.sh (routed, declined,
# answered, repaired) and the `defaulted` records of the retired default
# release are recognized everywhere a record is read, so nothing already
# closed needs rewriting.
#
# Parent channel: inside a secondmate home a task held for the captain, and its
# answer, are captain-facing facts the moment they are recorded, so `hold`
# publishes `needs-decision [key=captain-hold-<task>-<n>]` and `answer` (and
# `answers`) the matching `resolved` line on the parent channel through
# bin/fm-parent-channel-lib.sh, whether or not the mate model appends anything.
# <n> is the count of resolution records the body already carries plus one, so
# a released and re-held task opens and closes a distinct parent decision with
# no new persisted state, and an exact retry republishes the same line, which
# the channel deduplicates against that key's latest line, so a hold re-dated
# back to an earlier `--until` is still delivered. A `hold --until` adds the
# structured `[until=YYYY-MM-DD]` field to that line, which the parent watcher's
# open-decision reminders read to keep the relayed key quiet until that date
# (bin/fm-watch.sh open_decision_reminder_tick). A main home has no channel and
# publishes nothing.
# The hold or answer is already durable in the backlog, so a channel that
# cannot be written is reported as `actionable:` on stderr rather than undoing
# the record; bin/fm-inactive-reconcile.sh's diagnostics name a broken binding.
set -eu

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac
# `<subcommand> --help` is answered here too, before anything reads or writes
# state, so it can never be taken as an id (a stray `bind --help` once
# recorded a binding named `--help`).
case "${2:-}" in
  -h|--help) usage; exit 0 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-classify-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-backlog-read-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-backlog-read-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"
# shellcheck source=bin/fm-backlog-owner-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-backlog-owner-lib.sh"
# shellcheck source=bin/fm-backlog-row-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-backlog-row-lib.sh"
# shellcheck source=bin/fm-parent-channel-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-parent-channel-lib.sh"
# shellcheck source=bin/fm-afk-contract.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-afk-contract.sh"

PARENT_HOLD_PUBLISHED=0
publish_parent_hold() {  # <task-id> <occurrence> <verb> <note> [until-date]
  local id=$1 occurrence=$2 verb=$3 note=$4 until=${5:-} head rc=0
  PARENT_HOLD_PUBLISHED=0
  head="$verb [key=captain-hold-$id-$occurrence]"
  [ -z "$until" ] || head="$head [until=$until]"
  fm_parent_channel_report "$FM_HOME" "$STATE" \
    "$head: captain hold $id: $(fm_parent_channel_clean_note "$note")" \
    "captain-hold-$id-$occurrence" || rc=$?
  case "$rc" in
    0|1) PARENT_HOLD_PUBLISHED=1 ;;
    *) printf 'actionable: task %s is held for the captain in this home but that did not reach the parent channel (rc=%s)\n' "$id" "$rc" >&2 ;;
  esac
}

CAPTAIN_META_LOCK=
CAPTAIN_META_LOCK_HELD=0
CAPTAIN_CONTROL_LOCK=
CAPTAIN_CONTROL_LOCK_HELD=0
CAPTAIN_META_TMP=
captain_hold_cleanup() {
  [ -z "$CAPTAIN_META_TMP" ] || rm -f "$CAPTAIN_META_TMP" 2>/dev/null || true
  if [ "$CAPTAIN_META_LOCK_HELD" = 1 ]; then
    fm_lock_release "$CAPTAIN_META_LOCK" || true
    CAPTAIN_META_LOCK_HELD=0
  fi
  if [ "$CAPTAIN_CONTROL_LOCK_HELD" = 1 ]; then
    fm_lock_release "$CAPTAIN_CONTROL_LOCK" || true
    CAPTAIN_CONTROL_LOCK_HELD=0
  fi
  fm_afk_contract_lock_release || true
}
trap captain_hold_cleanup EXIT

# fail's exit status; only `carried` raises it to 2.
FAIL_STATUS=1
fail() {
  printf 'fm-captain-hold: %s\n' "$*" >&2
  exit "$FAIL_STATUS"
}

validate_slug() {  # <label> <value>
  local label=$1 value=$2
  case "$value" in
    ''|*[!A-Za-z0-9._-]*) fail "$label must be a non-empty privacy-safe slug: $value" ;;
    -*) fail "$label must not begin with '-' (an option is not an id): $value" ;;
  esac
}

validate_one_line() {  # <label> <value>
  local label=$1 value=$2
  [ -n "$value" ] || fail "$label must not be empty"
  case "$value" in
    *$'\n'*|*$'\r'*) fail "$label must be one line" ;;
  esac
}

acquire_task_control_lock() {  # <task-id>
  CAPTAIN_CONTROL_LOCK="$STATE/.control-$1.lock"
  # A move nobody waits on (`defer --missed-by`) gives up before it writes.
  if [ -n "${FM_CAPTAIN_HOLD_LOCK_WAIT:-}" ]; then
    fm_lock_acquire_wait_bounded "$CAPTAIN_CONTROL_LOCK" "$FM_CAPTAIN_HOLD_LOCK_WAIT" 2>/dev/null \
      || fail "task $1 stayed locked by another operation for ${FM_CAPTAIN_HOLD_LOCK_WAIT}s"
  else
    fm_lock_acquire_wait "$CAPTAIN_CONTROL_LOCK"
  fi
  CAPTAIN_CONTROL_LOCK_HELD=1
}

release_task_control_lock() {
  [ "$CAPTAIN_CONTROL_LOCK_HELD" = 1 ] || return 0
  fm_lock_release "$CAPTAIN_CONTROL_LOCK"
  CAPTAIN_CONTROL_LOCK_HELD=0
  CAPTAIN_CONTROL_LOCK=
}

sha256_text() {  # <text>
  if command -v shasum >/dev/null 2>&1; then
    printf '%s' "$1" | shasum -a 256 | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | awk '{print $1}'
  else
    fail "shasum or sha256sum is required"
  fi
}

# The legacy derived identity older installs minted for a captain call.
# Kept only to resolve pre-collapse rows, metadata entries, and channel keys.
legacy_hold_id() {  # <origin-id> <key>
  printf '%s-decision-%s' "$1" "$2"
}

# The legacy any-origin binding marker. Slug validation rejects parentheses, so
# no real origin id or task id can collide with it.
BINDING_ANY='(any)'

DECISION_TEXT=''
DECISION_DIGEST=''
# The digest of the captain's own words, set only when load_captain_words reads
# a captain decision file; fleet_tasks_answer relays DECISION_TEXT as his words
# only while it still matches.
CAPTAIN_WORDS_DIGEST=''
# The typed evidence a Fleet Tasks evidence close sends (fleet_tasks_evidence_close):
# its kind (recorded-answer, mate-answer or pr-merged) and where it is recorded.
# Only `reconcile close`, `mate-resolved` and a merged PR's `settle-pr` close set
# it, the three closes whose record is evidence rather than his words.
EVIDENCE_KIND=''
EVIDENCE_SOURCE=''

is_blank() {  # <text>
  case "$1" in *[![:space:]]*) return 1 ;; esac
  return 0
}

# Surrounding blanks never turn a bare option into its displayed words.
is_option_selection() {  # <text>
  local text=$1
  text=${text#"${text%%[![:space:]]*}"}
  text=${text%"${text##*[![:space:]]}"}
  case "$text" in
    [A-Za-z0-9]|\([A-Za-z0-9]\)|[A-Za-z0-9][.\)]) return 0 ;;
  esac
  return 1
}

load_decision() {  # <path>; sets DECISION_TEXT and DECISION_DIGEST
  local path=$1 decision
  [ -n "$path" ] || fail "--decision-file is required"
  [ -f "$path" ] || fail "decision file does not exist: $path"
  decision=$(cat "$path")
  [ -n "$decision" ] || fail "decision file must not be empty"
  [ "$(printf '%s' "$decision" | LC_ALL=C wc -c | tr -d ' ')" -le 8192 ] \
    || fail "decision file exceeds 8192 bytes"
  if [ -f "$CONFIG/hold-answer-words" ] && is_option_selection "$decision"; then
    fail "decision file contains only option $decision; include the displayed option words"
  fi
  DECISION_TEXT=$decision
  DECISION_DIGEST=$(sha256_text "$decision")
}

# load_decision for a file of the captain's own answer (answer, defer and their
# batches), which alone may be relayed to Fleet Tasks as his words. Evidence
# files (reconcile close, mate-resolved) go through load_decision only.
load_captain_words() {  # <path>
  load_decision "$1"
  CAPTAIN_WORDS_DIGEST=$DECISION_DIGEST
}

# Whether DECISION_TEXT is still the captain's own words load_captain_words read.
captain_words_loaded() {
  [ -n "$CAPTAIN_WORDS_DIGEST" ] && ! is_blank "$DECISION_TEXT" \
    && [ "$(sha256_text "$DECISION_TEXT")" = "$CAPTAIN_WORDS_DIGEST" ]
}

# Name the evidence a close rests on (EVIDENCE_KIND, EVIDENCE_SOURCE), its source
# as the store keeps it: one line, blanks collapsed, at most 1000 characters.
set_close_evidence() {  # <kind> <source>
  EVIDENCE_KIND=$1
  EVIDENCE_SOURCE=$(printf '%s' "$2" | tr '\r\n\t' '   ' \
    | perl -CS -0777 -ne 's/ +/ /g; s/^ //; s/ $//; print substr($_, 0, 1000)')
}

# Mutations address the configured data directory's backlog from its root, the
# way bin/fm-backlog-transition-lib.sh addresses every transition, so a home
# with a relocated data directory keeps one backlog. The explicit --file file
# belongs to the markdown backend only; a non-markdown backend is addressed by
# the root's own tasks-axi configuration, exactly like the transition library's
# mutate path. A write that meets another writer's backlog lock is retried
# (fm_tasks_axi_retry_locked), so a recorded answer is not lost to a busy lock.
tasks_axi() {
  local data file root backend
  data=$(fm_backlog_data_absolute "$DATA") || fail "data directory cannot be resolved: $DATA"
  root=$(fm_backlog_root "$data") || fail "$FM_BACKLOG_TRANSITION_ERROR"
  backend=$(fm_tasks_axi_backend "$root") || return 2
  if [ "$backend" = markdown ]; then
    file=$(fm_backlog_file "$data") || fail "$FM_BACKLOG_TRANSITION_ERROR"
    (cd "$root" && fm_tasks_axi_retry_locked tasks-axi "$@" --file "$file")
  elif [ "$backend" = fleet-tasks ]; then
    if [ "${1:-}" = hold ] && fleet_tasks_captain_hold_args "$@"; then
      fleet_tasks_captain_hold "$root"
      return
    fi
    fleet_tasks_axi "$root" "$@"
  else
    (cd "$root" && fm_tasks_axi_retry_locked tasks-axi "$@")
  fi
}

# One tasks-axi call against this home's Fleet Tasks store, with the client
# identity (bin/fm-backlog-transition-lib.sh fm_backlog_fleet_tasks_client).
# Fleet Tasks keeps no note archive, so `update --archive-body` is sent as a
# plain body edit: the store's `edited` event keeps the replaced body, which is
# what the archive keeps on a markdown home.
fleet_tasks_axi() {  # <root> <tasks-axi args...>
  local root=$1 arg
  local -a args=()
  shift
  for arg in "$@"; do
    [ "${1:-}" = update ] && [ "$arg" = --archive-body ] && continue
    args+=("$arg")
  done
  (cd "$root" && fm_backlog_fleet_tasks_client "$root" && fm_tasks_axi_retry_locked tasks-axi "${args[@]}")
}

# Whether this home's backlog is the Fleet Tasks store.
fleet_tasks_home() {
  local data root
  data=$(fm_backlog_data_absolute "$DATA") || return 1
  root=$(fm_backlog_root "$data") || return 1
  [ "$(fm_tasks_axi_backend "$root" 2>/dev/null)" = fleet-tasks ]
}

# The store's row as `show --json` prints it, into FLEET_ROW_JSON, and whether
# it is a captain call there (needs_you lane, kind captain or owner arjun, the
# store's own test), into FLEET_ROW_CAPTAIN (1 or 0).
FLEET_ROW_JSON='' FLEET_ROW_CAPTAIN=0
fleet_tasks_row() {  # <id>
  local data
  data=$(fm_backlog_data_absolute "$DATA") || return 1
  FLEET_ROW_JSON=$(fm_backlog_row_show "$data" "$1" --json) || return 1
  FLEET_ROW_CAPTAIN=$(printf '%s' "$FLEET_ROW_JSON" | jq -r '
    .task as $t | if ($t.meta.lane == "needs_you" or $t.kind == "captain" or $t.meta.owner == "arjun")
    then 1 else 0 end') || return 1
}

# The row's tag or due date: on a Fleet Tasks home the store's column, which
# Launchpad writes without a body line, else the line in <decoded-body>.
row_tag_or_due() {  # <id> <batch|due> <decoded-body>
  local column=batch_tag value=''
  [ "$2" = batch ] || column=due_at
  if fleet_tasks_home; then
    fleet_tasks_row "$1" || return 1
    value=$(printf '%s' "$FLEET_ROW_JSON" | jq -r --arg c "$column" '.task.meta[$c] // empty') || return 1
    [ "$2" = batch ] || value=${value:0:10}
  fi
  [ -n "$value" ] || value=$(fm_backlog_row_field_of_body "$2" "$3")
  printf '%s' "$value"
}

# Relay the captain's answer to a Fleet Tasks captain call through
# `tasks-axi answer`, which sends his quoted words as captain_words: the store
# accepts no answer from this fleet without them (rule c). His words are the
# decision `load_captain_words` read from a captain decision file, and only while
# DECISION_TEXT is still that text (CAPTAIN_WORDS_DIGEST), so a forge policy's
# or a follow-up's own text is never passed off as his words; without them the
# relay fails closed. `defer` re-holds through a child `hold`, so it hands
# that child the words it loaded in a private file named by
# FM_CAPTAIN_HOLD_WORDS_FILE; nothing else sets it. The store records the
# decision as the selected answer, else the first line of his words.
fleet_tasks_answer() {  # <id> <close|release|defer> [<until>]
  local id=$1 action=$2 until=${3:-} data root words decision text status=0
  local -a flags=()
  text=$DECISION_TEXT
  if [ -z "$CAPTAIN_WORDS_DIGEST" ] || [ "$(sha256_text "$text")" != "$CAPTAIN_WORDS_DIGEST" ]; then
    text=''
    [ -z "${FM_CAPTAIN_HOLD_WORDS_FILE:-}" ] || [ ! -f "$FM_CAPTAIN_HOLD_WORDS_FILE" ] \
      || text=$(cat -- "$FM_CAPTAIN_HOLD_WORDS_FILE")
  fi
  if is_blank "$text"; then
    printf 'fm-captain-hold: %s is a Fleet Tasks captain call; only his own words answer it, and this %s carries none\n' \
      "$id" "$action" >&2
    return 1
  fi
  # answer-batch --recommended adds a `Choice picked: <pick>` last line under
  # his words and names the pick in FM_CAPTAIN_HOLD_PICK; that one line is
  # firstmate's, so it is the decision and not his words.
  decision=''
  if [ -n "${FM_CAPTAIN_HOLD_PICK:-}" ] \
    && [ "$(printf '%s\n' "$text" | tail -n 1)" = "Choice picked: $FM_CAPTAIN_HOLD_PICK" ]; then
    decision=$FM_CAPTAIN_HOLD_PICK
    text=$(printf '%s\n' "$text" | sed '$d')
  else
    decision=$(printf '%s\n' "$text" \
      | sed -n -e 's/^Answer as shown to the captain: //p' -e 's/^Answer: //p' | tail -n 1)
  fi
  [ -n "$decision" ] || decision=$(printf '%s\n' "$text" | sed -n '/[^[:space:]]/{p;q;}')
  # 300 characters, not bytes: a byte cut could split one of his letters.
  decision=$(printf '%s' "$decision" | perl -CS -0777 -ne 'print substr($_, 0, 300)')
  case "$action" in
    release) flags+=(--release) ;;
    defer) flags+=(--until "$until") ;;
  esac
  data=$(fm_backlog_data_absolute "$DATA") || return 1
  root=$(fm_backlog_root "$data") || return 1
  words=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-words.XXXXXX") || return 1
  printf '%s\n' "$text" > "$words" || { rm -f -- "$words"; return 1; }
  fleet_tasks_axi "$root" answer "$id" --words-file "$words" --decision "$decision" ${flags[@]+"${flags[@]}"} || status=$?
  rm -f -- "$words"
  return "$status"
}

# Close a Fleet Tasks captain call on the evidence its close rests on
# (EVIDENCE_KIND, EVIDENCE_SOURCE) through `tasks-axi evidence-close`, the
# store's one close of a captain call that takes no words of his (Arjun
# 2026-12-11). The evidence is sent as evidence, never as his words; the
# resolution record on the row already holds its full text.
fleet_tasks_evidence_close() {  # <id>
  local data root
  [ -n "$EVIDENCE_KIND" ] && ! is_blank "$EVIDENCE_SOURCE" || return 1
  data=$(fm_backlog_data_absolute "$DATA") || return 1
  root=$(fm_backlog_root "$data") || return 1
  fleet_tasks_axi "$root" evidence-close "$1" --evidence "$EVIDENCE_KIND" --source "$EVIDENCE_SOURCE"
}

# A Fleet Tasks captain call keeps its kind, choices and question as
# structured options_json, the shape the Fleet Tasks importer writes and
# Launchpad reads, not as the encoded reason string a markdown hold stores.
# So on a fleet-tasks home a captain `hold` places the row, then writes the
# whole options_json built from the decoded reason (bin/fm-backlog-read-lib.sh
# fm_ft_options_from_reason), and task_show puts the rebuilt reason back
# (fleet_tasks_shown_reason). Placing a row that is not yet a captain call is
# the lane move (`tasks-axi hold`, with a placeholder reason the options
# replace). A row that already is one keeps its place when the hold asks for
# the place it has (new choices or a new question), and a new date is his
# deferral, relayed with his words (fleet_tasks_answer defer); any other move
# of a captain call is his answer too, so it fails closed here.
FLEET_HOLD_ID='' FLEET_HOLD_REASON='' FLEET_HOLD_UNTIL=''
fleet_tasks_captain_hold_args() {  # hold <id> [flags]
  local kind=''
  FLEET_HOLD_ID=${2:-} FLEET_HOLD_REASON='' FLEET_HOLD_UNTIL=''
  shift 2 || return 1
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --reason) FLEET_HOLD_REASON=${2:-}; shift ;;
      --kind) kind=${2:-}; shift ;;
      --until) FLEET_HOLD_UNTIL=${2:-}; shift ;;
      *) return 1 ;;
    esac
    shift
  done
  [ "$kind" = captain ] && [ -n "$FLEET_HOLD_ID" ] && [ -n "$FLEET_HOLD_REASON" ]
}

# The Fleet Tasks columns a captain `hold` sets with its options: only the
# --due and --batch this hold was given (command_hold), so a choices change
# never resends an older body line over a newer Launchpad value.
FLEET_HOLD_COLUMNS=()
fleet_tasks_captain_hold() {  # <root>
  local root=$1 current options lane until
  fleet_tasks_row "$FLEET_HOLD_ID" || return 1
  current=$(printf '%s' "$FLEET_ROW_JSON" | jq -c '.task.meta.options_json // {}') || return 1
  options=$(fm_ft_options_from_reason "$(fm_hold_reason_decode "$FLEET_HOLD_REASON")" "$current") || return 1
  lane=$(printf '%s' "$FLEET_ROW_JSON" | jq -r '.task.meta.lane // empty')
  until=$(printf '%s' "$FLEET_ROW_JSON" | jq -r '.task.hold.until // empty')
  if [ "$FLEET_ROW_CAPTAIN" = 1 ]; then
    if [ -n "$FLEET_HOLD_UNTIL" ] && [ -n "${FM_CAPTAIN_HOLD_WORDS_FILE:-}" ]; then
      # A `defer` re-hold is his deferral, relayed even to the date it has.
      fleet_tasks_answer "$FLEET_HOLD_ID" defer "$FLEET_HOLD_UNTIL" >/dev/null || return 1
    elif [ -z "$FLEET_HOLD_UNTIL" ] && [ "$lane" = needs_you ]; then
      :
    elif [ -n "$FLEET_HOLD_UNTIL" ] && [ "$FLEET_HOLD_UNTIL" = "$until" ]; then
      :
    elif [ -n "$FLEET_HOLD_UNTIL" ]; then
      fleet_tasks_answer "$FLEET_HOLD_ID" defer "$FLEET_HOLD_UNTIL" >/dev/null || return 1
    elif [ "$lane" = "done" ] || [ "$lane" = dropped ]; then
      printf 'fm-captain-hold: %s is a closed Fleet Tasks captain call; reopening it is his answer\n' \
        "$FLEET_HOLD_ID" >&2
      return 1
    else
      # A captain row in any other open lane is placed in front of him like
      # any row; a deferred call (scheduled) comes back before its date, which
      # the store allows without his words. The store refuses a lane it cannot
      # leave.
      fleet_tasks_axi "$root" hold "$FLEET_HOLD_ID" --reason "captain call" --kind captain >/dev/null || return 1
    fi
  elif [ -n "$FLEET_HOLD_UNTIL" ]; then
    fleet_tasks_axi "$root" hold "$FLEET_HOLD_ID" --reason "captain call" --kind captain --until "$FLEET_HOLD_UNTIL" >/dev/null || return 1
  else
    fleet_tasks_axi "$root" hold "$FLEET_HOLD_ID" --reason "captain call" --kind captain >/dev/null || return 1
  fi
  fleet_tasks_axi "$root" update "$FLEET_HOLD_ID" --meta "options_json=$options" \
    ${FLEET_HOLD_COLUMNS[@]+"${FLEET_HOLD_COLUMNS[@]}"}
}

# On a fleet-tasks home, show a captain call's reason as its options_json
# stands for (bin/fm-backlog-read-lib.sh fm_ft_show_reason).
fleet_tasks_shown_reason() {  # <resolved-data-dir> <id>
  TASK_SHOW_OUTPUT=$(fm_ft_show_reason "$1" "$2" "$TASK_SHOW_OUTPUT")
}

require_tasks_axi() {
  fm_tasks_axi_compatible || fail "compatible tasks-axi is required"
  tasks-axi hold --help 2>&1 | grep -F -- '--kind captain' >/dev/null \
    || fail "tasks-axi does not expose the captain-hold contract"
}

# Read one row into TASK_SHOW_OUTPUT; a non-zero return means the row is
# absent. A read that could not finish inside its bound is NOT absence, and
# every caller below would otherwise spend it as one - minting a duplicate task,
# skipping a keyed answer, or reporting a task that exists as missing. So the
# bound's own status stops the command instead, loudly and by name, and it
# leaves 124 intact rather than collapsing to fail's 1 so a caller running this
# inside a command substitution can still tell a wedged backend from a
# genuinely unknown id.
TASK_SHOW_OUTPUT=
task_show() {  # <id>; sets TASK_SHOW_OUTPUT
  local data status=0 reason
  data=$(fm_backlog_data_absolute "$DATA") || fail "data directory cannot be resolved: $DATA"
  TASK_SHOW_OUTPUT=$(fm_backlog_row_show "$data" "$1" --full 2>/dev/null) || status=$?
  [ "$status" -ne 0 ] || fleet_tasks_shown_reason "$data" "$1"
  if [ "$status" -eq 124 ]; then
    reason=${TASK_SHOW_OUTPUT%%$'\n'*}
    printf 'fm-captain-hold: %s\n' \
      "${reason:-tasks-axi show $1 exceeded its backlog read bound}" >&2
    exit 124
  fi
  return "$status"
}

# Read one row into `show`, failing with <absence-message> only when the read
# genuinely failed; a read-bound hit (124) stops the command by name instead.
# task_show must be called in THIS shell, not inside a command substitution:
# it carries the row in TASK_SHOW_OUTPUT, which a subshell cannot hand back.
task_show_or_fail() {  # <id> <absence-message>; sets show
  task_show "$1" || {
    [ "$?" -ne 124 ] || fail "the backlog backend exceeded its read bound reading $1"
    fail "$2"
  }
  show=$TASK_SHOW_OUTPUT
}

show_field() {  # <show-output> <field>
  local output=$1 field=$2
  printf '%s\n' "$output" | sed -n "s/^  $field: //p" | head -1
}

# A shown scalar field arrives as a JSON-encoded bare string, which decode_json
# accepts only where the installed JSON::PP defaults allow_nonref on. Older
# libraries default it off and reject the whole value as "must be object or
# array", so ask for it explicitly rather than inheriting the local default.
decode_shown_value() {  # <shown-field>
  local value=$1
  case "$value" in
    \"*\")
      printf '%s' "$value" | perl -MJSON::PP -e '
        local $/;
        my $value = JSON::PP->new->utf8->allow_nonref->decode(<STDIN>);
        binmode STDOUT, ":raw";
        utf8::encode($value) if utf8::is_utf8($value);
        print $value;
      '
      ;;
    *) printf '%s' "$value" ;;
  esac
}

# Decode show-encoded scalar fields and normalize the empty marker.
show_field_value() {  # <show-output> <field>
  local value
  value=$(decode_shown_value "$(show_field "$1" "$2")")
  [ "$value" != '-' ] || value=''
  printf '%s' "$value"
}

origin_exists_here() {  # <origin-id>
  [ -f "$STATE/$1.meta" ] && return 0
  [ -f "$DATA/$1/report.md" ] && return 0
  task_show "$1"
}

list_has_key() {  # <comma-list> <key>
  case ",$1," in
    *",$2,"*) return 0 ;;
    *) return 1 ;;
  esac
}

sorted_key_union() {  # <comma-list> <newline-or-space-separated-new-keys>
  local existing=$1 new=$2
  {
    printf '%s\n' "$existing" | tr ',' '\n'
    printf '%s\n' "$new" | tr ' ' '\n'
  } | sed '/^$/d' | LC_ALL=C sort -u | paste -sd, -
}

meta_value() {  # <meta> <key>
  grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2- || true
}

# A resolution record written by this script or by the retired
# fm-decision-hold.sh. Both carry the same leader-then-captain-decision shape.
body_has_resolution_record() {  # <task-body>
  case "$1" in
    *"Resolution recorded by fm-captain-hold."*"Captain decision:"*) return 0 ;;
    *"Resolution recorded by fm-decision-hold."*"Captain decision:"*) return 0 ;;
    *"Resolution recorded by fm-captain-hold."*"Reconciliation evidence:"*) return 0 ;;
    *"Resolution recorded by fm-captain-hold."*"Default release:"*) return 0 ;;
  esac
  return 1
}

# The recorded decision digest of either record format, from the show-escaped
# body (multi-line bodies print as one quoted line with \n escapes). Records
# are prepended, so the first match is the newest record.
recorded_decision_digest() {  # <task-body>
  local rest=$1
  case "$rest" in
    *"Decision digest: "*) rest=${rest#*"Decision digest: "} ;;
    *) return 1 ;;
  esac
  rest=${rest%%\\n*}
  rest=${rest%%$'\n'*}
  printf '%s' "$rest"
}

# How many resolution records the shown body carries, in either record format.
resolution_record_count() {  # <task-body>
  local body
  body=$(decode_shown_value "$1") || return 1
  printf '%s\n' "$body" \
    | grep -Ec '^Resolution recorded by fm-(captain|decision)-hold\.$' || true
}

# The newest record's `Resolution mode:` value; empty for a record predating it.
recorded_resolution_mode() {  # <task-body>
  local rest=$1
  case "$rest" in
    *"Resolution mode: "*) rest=${rest#*"Resolution mode: "} ;;
    *) return 1 ;;
  esac
  rest=${rest%%\\n*}
  rest=${rest%%$'\n'*}
  printf '%s' "$rest"
}

# The value of the newest record's `<label>:` header line; empty when that
# record has none, never a line from an older record or from quoted evidence.
recorded_header_value() {  # <task-body> <label>
  local body
  body=$(decode_shown_value "$1" 2>/dev/null) || body=$1
  printf '%s\n' "$body" | FM_RECORD_LABEL="$2: " awk '
    /^Resolution recorded by fm-(captain|decision)-hold\.$/ { if (seen) exit; seen = 1; next }
    seen && /^$/ { exit }
    seen && index($0, ENVIRON["FM_RECORD_LABEL"]) == 1 { print substr($0, length(ENVIRON["FM_RECORD_LABEL"]) + 1); exit }'
}

closed_answer_replay_mode_compatible() {  # <mode> <task-body>
  case "$1" in
    answered|repaired|routed) return 0 ;;
  esac
  return 1
}

# The record's label is what keeps an evidence-backed reconciliation from
# reading as the captain's own words. Reconciliation modes carry evidence;
# answer modes carry what the captain said.
resolution_block() {  # <mode>
  local label='Captain decision:' resolved_at
  local selected='' lines
  case "$1" in
    reconciled|forge-closed|forge-released) label='Reconciliation evidence:' ;;
  esac
  resolved_at=${FM_CAPTAIN_HOLD_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
  printf 'Resolution recorded by fm-captain-hold.\nDecision digest: %s\nResolution mode: %s\nResolved at: %s\n' \
    "$DECISION_DIGEST" "$1" "$resolved_at"
  # On a reconcile close or a PR settlement, the question the evidence answers.
  [ -z "${RESOLUTION_QUESTION_DIGEST:-}" ] || printf 'Question digest: %s\n' "$RESOLUTION_QUESTION_DIGEST"
  # On a mirror of a secondmate's call, the call this record settles.
  [ -z "${RESOLUTION_MATE_KEY:-}" ] || printf 'Secondmate call answered: %s\n' "$RESOLUTION_MATE_KEY"
  printf '\n%s\n%s\n' "$label" "$DECISION_TEXT"
  [ -f "$CONFIG/hold-answer-words" ] || return 0
  case "$1" in
    reconciled|forge-closed|forge-released) return 0 ;;
  esac
  # The leading newline lets one pattern find a marker that opens the text.
  lines=$'\n'$DECISION_TEXT
  case "$lines" in
    *$'\nAnswer as shown to the captain: '*)
      selected=${lines##*$'\nAnswer as shown to the captain: '} ;;
    *$'\nAnswer: '*) selected=${lines##*$'\nAnswer: '} ;;
    $'\n'*$'\n'*) ;;
    *) selected=$DECISION_TEXT ;;
  esac
  selected=${selected%%$'\n'*}
  is_blank "$selected" || printf 'Selected answer: %s\n' "$selected"
}

# Durable state of one captain call: an active captain hold (annotations
# surviving even when a date gate has expired) or a recorded captain answer.
# Without captain annotations, an open task's leading stamp can signal an
# incomplete re-hold or unfinished release normalization; the old record alone
# cannot vouch for that state. Done tasks retain their recorded resolution as
# evidence, and verify_entry_durable separately checks the stored origin.
verify_hold_durable() {  # <task-id>
  local id=$1 show state hold_kind body archived_status
  task_show "$id" || {
    [ "$?" -ne 124 ] || fail "the backlog backend exceeded its read bound reading $id"
    task_show_archived "$id" || {
      archived_status=$?
      [ "$archived_status" -ne 124 ] || exit 124
      fail "captain-held task $id is absent from this home's configured backlog (data directory $DATA)"
    }
  }
  show=$TASK_SHOW_OUTPUT
  state=$(show_field "$show" state)
  hold_kind=$(show_field_value "$show" hold_kind)
  body=$(show_field "$show" body)
  if [ "$state" != "done" ] && [ "$hold_kind" = captain ]; then
    return 0
  fi
  if body_has_resolution_record "$body"; then
    if [ "$state" != "done" ] \
      && [ -n "$(body_hold_set_timestamp "$(decode_shown_value "$body")")" ]; then
      fail "captain-held task $id carries a recorded answer from an earlier call, but its newer hold never completed; re-run the hold or answer it again"
    fi
    return 0
  fi
  fail "captain-held task $id is neither held for the captain nor closed with a recorded captain answer"
}

# --- migrated legacy-id resolution on the Beads backend ---------------------
#
# A home that moved its backlog from markdown to Beads no longer carries the
# legacy hold ids a scout report attested: the migration rehomed every held
# row under a prefixed fm- id and recorded its markdown identity in the row's
# notes as "migrated from data/backlog.md id <legacy id>", alone or followed by
# " on <date>" (fm-hold-migration wrote the dated form on 2026-09-04). When an
# attested legacy id resolves to no task, the beads backend accepts the row the
# migration produced, found by scanning the configured graph's notes for either
# form of that marker line, and only when no row carries the marker by
# prepending the configured prefix to the legacy id - a name-only guess, so it
# is accepted solely for a row still held for the captain and only when it is
# the single such row. A markdown home keeps its legacy rows verbatim, so its
# exact-id resolution is unchanged.

CAPTAIN_MIGRATION_SCAN_LOADED=0
CAPTAIN_MIGRATION_SCAN_JSON=
NL_SEP=$'\n'

captain_beads_toml_entries() {  # <toml-file>
  fm_tasks_axi_toml_section_entries "$1" beads 'prefix|path|binary'
}

captain_beads_setting() {  # <entries-output> <setting>
  printf '%s\n' "$1" | sed -n "s/^$2 //p" | head -1
}

# Read the configured beads graph's row listing for a migration-note scan.
# The listing is deliberately re-read per unresolvable key: the cache below
# lives and dies with the command-substitution subshell every resolve_entry
# call site runs in, so it cannot persist across keys - bounded by a scout
# report's handful of attested ids. Returns 0 when the listing loads, and 2
# with the reason on stderr when the graph cannot be read.
captain_migration_scan_load() {  # <resolved-data-dir>
  local data=$1 root entries bd_bin bd_path backend
  [ "$CAPTAIN_MIGRATION_SCAN_LOADED" = 1 ] && return 0
  root=$(fm_backlog_root "$data") || {
    printf 'fm-captain-hold: the configured data directory cannot be resolved for a migration scan: %s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2
    return 2
  }
  backend=$(fm_tasks_axi_backend "$root") || return 2
  if [ "$backend" != beads ]; then
    CAPTAIN_MIGRATION_SCAN_LOADED=1
    return 0
  fi
  entries=$(captain_beads_toml_entries "$root/.tasks.toml")
  bd_bin=$(captain_beads_setting "$entries" binary)
  bd_path=$(captain_beads_setting "$entries" path)
  bd_bin=${bd_bin:-bd}
  if [ -z "$bd_path" ]; then
    printf 'fm-captain-hold: the beads backend carries no graph path in %s, so a migrated hold cannot be found\n' "$root/.tasks.toml" >&2
    return 2
  fi
  # A relative [beads] path resolves against the backlog root, the same rule
  # every other .tasks.toml path consumer uses, never against the process CWD.
  case "$bd_path" in
    /*) ;;
    *) bd_path="$root/$bd_path" ;;
  esac
  command -v "$bd_bin" >/dev/null 2>&1 || {
    printf 'fm-captain-hold: the beads binary %s is not on PATH, so a migrated hold cannot be found\n' "$bd_bin" >&2
    return 2
  }
  command -v jq >/dev/null 2>&1 || {
    printf 'fm-captain-hold: jq is required to scan the beads graph for a migrated hold\n' >&2
    return 2
  }
  local bd_err
  bd_err=$(mktemp "${TMPDIR:-/tmp}/fm-captain-hold-bd.XXXXXX") || {
    printf 'fm-captain-hold: cannot stage the beads graph read diagnostics\n' >&2
    return 2
  }
  if ! CAPTAIN_MIGRATION_SCAN_JSON=$(BEADS_DIR="$bd_path" "$bd_bin" list --all --json 2>"$bd_err"); then
    printf 'fm-captain-hold: reading the beads graph at %s failed (%s), so a migrated hold cannot be found\n' \
      "$bd_path" "$(sanitize_field "$(head -c 200 "$bd_err" | tr '\n' ' ')")" >&2
    rm -f "$bd_err"
    return 2
  fi
  rm -f "$bd_err"
  CAPTAIN_MIGRATION_SCAN_LOADED=1
  return 0
}

# Resolve one attested legacy id to the migrated row that carries it on the
# beads backend. Prints "<row id> <how>" and returns 0 when exactly one
# migration matches, returns 1 when none does, and returns 2 with the reason on
# stderr when the scan itself cannot run or is ambiguous. The marker note is the
# authoritative evidence and is scanned first; the bare configured prefix is a
# guess, so it only runs when no marker line matches any identity and it accepts
# a row solely when that row is itself still held for the captain.
resolve_migrated_entry() {  # <origin-or-empty> <entry>
  local origin=$1 entry=$2 data root entries prefix derived show backend
  local candidate candidate_matches prefixed matches count prefixed_matches prefixed_count
  data=$(fm_backlog_data_absolute "$DATA") || {
    printf 'fm-captain-hold: the migrated hold of %s cannot be resolved: %s\n' \
      "$entry" "${FM_BACKLOG_TRANSITION_ERROR:-the configured data directory $DATA cannot be resolved}" >&2
    return 2
  }
  root=$(fm_backlog_root "$data") || {
    printf 'fm-captain-hold: the migrated hold of %s cannot be resolved: %s\n' \
      "$entry" "${FM_BACKLOG_TRANSITION_ERROR:-the configured data directory $DATA cannot be resolved}" >&2
    return 2
  }
  backend=$(fm_tasks_axi_backend "$root") || return 2
  [ "$backend" = beads ] || return 1
  # Every identity this entry could have been migrated under: the raw entry,
  # and - for a pre-collapse channel key - the derived legacy identity its
  # origin would have minted, because fm-hold-migration recorded the DERIVED
  # id in each migrated row's marker note.
  CAPTAIN_MIGRATION_IDENTITIES=$entry
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    derived=$(legacy_hold_id "$origin" "$entry")
    if [ "$derived" != "$entry" ]; then
      CAPTAIN_MIGRATION_IDENTITIES="$CAPTAIN_MIGRATION_IDENTITIES $derived"
    fi
  fi
  captain_migration_scan_load "$data" || return 2
  matches=
  if [ -n "$CAPTAIN_MIGRATION_SCAN_JSON" ]; then
    for candidate in $CAPTAIN_MIGRATION_IDENTITIES; do
      candidate_matches=$(printf '%s\n' "$CAPTAIN_MIGRATION_SCAN_JSON" | jq -r \
        --arg exact "migrated from data/backlog.md id $candidate" \
        --arg dated "migrated from data/backlog.md id $candidate on " \
        '.[] | select(((.notes // "") | split("\n")) | any(. == $exact or startswith($dated))) | .id' 2>/dev/null) || {
        printf 'fm-captain-hold: the beads graph scan for the migrated hold of %s could not be parsed\n' "$candidate" >&2
        return 2
      }
      matches="${matches}${matches:+$NL_SEP}${candidate_matches}"
    done
    count=$(printf '%s\n' "$matches" | sed '/^$/d' | wc -l | tr -d ' ')
    case "$count" in
      0) : ;;
      1) printf '%s migrated-note' "$(printf '%s\n' "$matches" | sed '/^$/d' | sed -n 1p)"; return 0 ;;
      *)
        printf 'fm-captain-hold: the migrated hold of %s is ambiguous: %s rows carry its marker line (identities tried: %s)\n' \
          "$entry" "$count" "$(printf '%s' "$CAPTAIN_MIGRATION_IDENTITIES" | tr ' ' ',')" >&2
        return 2
        ;;
    esac
  fi
  # No marker line anywhere: a mechanical migration keeps the legacy id under
  # the configured prefix, but that name alone is evidence of nothing, so only
  # a row still held for the captain - and only one of them - is accepted.
  entries=$(captain_beads_toml_entries "$root/.tasks.toml")
  prefix=$(captain_beads_setting "$entries" prefix)
  [ -n "$prefix" ] || return 1
  prefixed_matches=
  for candidate in $CAPTAIN_MIGRATION_IDENTITIES; do
    case "$prefix" in
      *-) prefixed="$prefix$candidate" ;;
      *) prefixed="$prefix-$candidate" ;;
    esac
    # Same shell rule as task_show_or_fail: the row is read out of
    # TASK_SHOW_OUTPUT, so the read cannot sit inside a command substitution.
    task_show "$prefixed" 2>/dev/null || {
      [ "$?" -ne 124 ] || return 124
      continue
    }
    show=$TASK_SHOW_OUTPUT
    [ "$(show_field_value "$show" hold_kind)" = captain ] || continue
    prefixed_matches="${prefixed_matches}${prefixed_matches:+$NL_SEP}$prefixed"
  done
  prefixed_count=$(printf '%s\n' "$prefixed_matches" | sed '/^$/d' | wc -l | tr -d ' ')
  case "$prefixed_count" in
    0) return 1 ;;
    1) printf '%s migrated-prefix' "$prefixed_matches"; return 0 ;;
  esac
  printf 'fm-captain-hold: the migrated hold of %s is ambiguous: %s captain-held rows carry the configured prefix (identities tried: %s)\n' \
    "$entry" "$prefixed_count" "$(printf '%s' "$CAPTAIN_MIGRATION_IDENTITIES" | tr ' ' ',')" >&2
  return 2
}

# Resolve one inventory entry or channel key to the task that carries it: the
# exact task id when it exists, else the legacy derived identity, else - on the
# beads backend - the migrated row the markdown-to-beads hold migration wrote.
# Prints "<resolved id> <how>", where <how> is exact, legacy, migrated-note or
# migrated-prefix, so a caller can record which evidence carried the attestation.
resolve_entry() {  # <origin-or-empty> <entry>; prints "<id> <how>" or fails
  local origin=$1 entry=$2 legacy migrated rc
  if task_show "$entry"; then
    printf '%s exact' "$entry"
    return 0
  fi
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    legacy=$(legacy_hold_id "$origin" "$entry")
    if task_show "$legacy"; then
      printf '%s legacy' "$legacy"
      return 0
    fi
  fi
  rc=0
  migrated=$(resolve_migrated_entry "$origin" "$entry") || rc=$?
  case "$rc" in
    0) printf '%s' "$migrated"; return 0 ;;
    2) return 2 ;;
    124) return 124 ;;
  esac
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    legacy=$(legacy_hold_id "$origin" "$entry")
    fail "no captain-held task $entry and no migrated hold for it in this home's configured backlog (data directory $DATA); the nearest legacy identity $legacy also resolves to nothing"
  fi
  fail "no captain-held task $entry and no migrated hold for it in this home's configured backlog (data directory $DATA)"
}

body_hold_set_timestamp() {  # <decoded-task-body>
  printf '%s\n' "$1" \
    | sed -n \
      -e '1s/^Captain hold set: \([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z\)$/\1/p' \
      -e '1s/^Captain hold set: \([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\)$/\1/p' \
    | head -1
}

write_hold_set_stamp() {  # <task-id> <shown-body> <timestamp> <preserve-existing-0-or-1>
  local id=$1 body=$2 hold_set=$3 preserve=$4 existing new_body tmp
  body=$(decode_shown_value "$body") \
    || fail "could not decode the existing body for $id"
  existing=$(body_hold_set_timestamp "$body")
  if [ "$preserve" = 1 ] && [ -n "$existing" ]; then
    return 0
  fi
  if [ -n "$existing" ]; then
    body=${body#"Captain hold set: $existing"}
    case "$body" in
      $'\n\n'*) body=${body#$'\n\n'} ;;
      $'\n'*) body=${body#$'\n'} ;;
    esac
  fi
  new_body=$(printf 'Captain hold set: %s' "$hold_set")
  if [ -n "$body" ]; then
    new_body=$(printf '%s\n\n%s' "$new_body" "$body")
  fi
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-stamp.XXXXXX") \
    || fail "cannot stage the hold-set stamp"
  if ! printf '%s\n' "$new_body" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot stage the hold-set stamp for $id"
  fi
  if ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
    rm -f -- "$tmp"
    fail "could not record the hold-set stamp on $id"
  fi
  rm -f -- "$tmp"
}

# The origin a hold was recorded for lives in the held task's own body, on a
# line of its own, so `complete` can tell a call held for this origin from one
# held for another. Omitting --origin leaves any existing association intact.
body_hold_origin() {  # <decoded-task-body>
  printf '%s\n' "$1" | sed -n 's/^Captain hold origin: \(.*\)$/\1/p' | head -1
}

task_identity() {
  local id=$1
  if task_show "$id"; then
    id=$(show_field_value "$TASK_SHOW_OUTPUT" id)
    validate_slug backend-task-id "$id"
  elif ! printf '%s\n' "$TASK_SHOW_OUTPUT" | grep -q '^code: NOT_FOUND$'; then
    fail "could not resolve the backend identity of $id"
  fi
  printf '%s' "$id"
}

write_hold_origin() {  # <task-id> <shown-body> <origin>
  local id=$1 body=$2 origin=$3 stamp rest new_body tmp
  body=$(decode_shown_value "$body") \
    || fail "could not decode the existing body for $id"
  stamp=$(printf '%s\n' "$body" | sed -n 1p)
  [ -n "$(body_hold_set_timestamp "$body")" ] \
    || fail "task $id lost its hold-set stamp before its origin was recorded"
  rest=$(printf '%s\n' "$body" | sed 1d | awk '!/^Captain hold origin: /' \
    | awk 'NF || started { started = 1; print }')
  new_body=$(printf '%s\nCaptain hold origin: %s' "$stamp" "$origin")
  if [ -n "$rest" ]; then
    new_body=$(printf '%s\n\n%s' "$new_body" "$rest")
  fi
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-origin.XXXXXX") \
    || fail "cannot stage the hold origin"
  if ! printf '%s\n' "$new_body" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot stage the hold origin for $id"
  fi
  if ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
    rm -f -- "$tmp"
    printf 'fm-captain-hold: could not record the hold origin on %s\n' "$id" >&2
    return 1
  fi
  rm -f -- "$tmp"
}

# Best-effort restoration removes a refused hold attempt's stamp while
# preserving the prior body; the new origin has not been published yet.
# tasks-axi cannot write an empty body, and a task that began empty carries no
# earlier answer for a stale stamp to mislabel, so that case keeps its body.
restore_hold_body() {  # <task-id> <shown-original-body>
  local id=$1 body tmp
  body=$(decode_shown_value "$2") || return 1
  [ -n "$body" ] || return 0
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-restore.XXXXXX") || return 1
  if ! printf '%s\n' "$body" > "$tmp" || ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
    rm -f -- "$tmp"
    printf 'fm-captain-hold: could not restore the body of %s after an incomplete hold\n' "$id" >&2
    return 1
  fi
  rm -f -- "$tmp"
}

refuse_self_inventory() {
  local origin=$1 entry=$2 meta="$STATE/$1.meta"
  if list_has_key "$(meta_value "$meta" decision_keys)" "$entry"; then
    fail "origin $origin cannot be its own captain-call inventory entry; historical decision_keys in $meta still contains $entry; hold a separate captain task with --origin $origin, replace only $entry in the final decision_keys= line with that task id while preserving all other entries, then re-run complete $origin <task-id>"
  fi
  fail "origin $origin cannot be its own captain-call inventory entry; hold a separate captain task for the call and list that task"
}

# --- Done-archive reads on the markdown backend -----------------------------
#
# Done retention moves closed markdown rows into the configured archive, which
# tasks-axi show never reads, so an answered call a scout attested would read as
# absent once retention ran. Only the completion gate consults the archive: an
# archived row is closed, so it can satisfy the gate solely through a recorded
# resolution, and every mutating path keeps seeing it as absent.

# Read an archived row into TASK_SHOW_OUTPUT exactly as tasks-axi shows a live
# one, by replaying its newest archived block under a scratch Done section. A
# reused id can be archived more than once, and retention appends, so the last
# block is the newest. Returns 1 when the row is not archived.
task_show_archived() {  # <id>; sets TASK_SHOW_OUTPUT
  local id=$1 archive dir status=0 secs=${FM_BACKLOG_ROW_TIMEOUT_SECS:-10}
  TASK_SHOW_OUTPUT=
  case "$secs" in ''|*[!0-9]*) secs=10 ;; esac
  [ "$secs" -gt 0 ] 2>/dev/null || secs=10
  archive=$(fm_backlog_markdown_archive "$DATA") || return 1
  [ -f "$archive" ] || return 1
  dir=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-captain-hold-archive.XXXXXX") \
    || fail "cannot stage the Done archive read for $id"
  printf 'backend = "markdown"\n' > "$dir/.tasks.toml"
  {
    printf '## Done\n'
    LC_ALL=C awk -v id="$id" '
      /^- \[.\] / {
        rest = substr($0, 7)
        inrow = (rest == id || index(rest, id " ") == 1)
        if (inrow) block = $0 "\n"
        next
      }
      inrow && ($0 == "" || $0 ~ /^[[:space:]]/) { block = block $0 "\n"; next }
      { inrow = 0 }
      END { printf "%s", block }
    ' "$archive"
  } > "$dir/backlog.md" || status=1
  if [ "$status" -eq 0 ]; then
    # The replayed archive read gets the same bound as a live backlog read, so a
    # wedged tasks-axi cannot hang verify, or complete while it holds the origin
    # metadata lock. A bound hit is not absence, so it stops loudly with 124.
    # The replay is a markdown file whatever the home's backend, so the read
    # pins --backend markdown over a TASKS_AXI_BACKEND a fleet-tasks call exported.
    # shellcheck disable=SC2016  # Expansion is deliberately deferred to the child shell.
    TASK_SHOW_OUTPUT=$(fm_run_timed "$secs" bash -c \
      'cd "$1" 2>/dev/null || exit 1; shift; exec tasks-axi show "$@"' \
      _ "$dir" "$id" --full --file "$dir/backlog.md" --backend markdown 2>/dev/null)
    status=$?
    if [ "$status" -eq 124 ]; then
      printf 'fm-captain-hold: tasks-axi show %s exceeded its %ss Done-archive read bound\n' "$id" "$secs" >&2
    elif [ "$status" -ne 0 ]; then
      status=1
    fi
  fi
  rm -f -- "$dir/backlog.md" "$dir/.tasks.toml"
  rmdir -- "$dir" 2>/dev/null || true
  return "$status"
}

# The archived row an entry names, under its exact id or its legacy identity.
# A read that hit its bound is not absence: it returns 124 so the caller stops
# loudly instead of reading the row as unarchived.
archived_entry() {  # <origin-or-empty> <entry>; prints the archived id
  local origin=$1 entry=$2 legacy status=0
  task_show_archived "$entry" || status=$?
  if [ "$status" -eq 0 ]; then
    printf '%s' "$entry"
    return 0
  fi
  [ "$status" -ne 124 ] || return 124
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    legacy=$(legacy_hold_id "$origin" "$entry")
    status=0
    task_show_archived "$legacy" || status=$?
    if [ "$status" -eq 0 ]; then
      printf '%s' "$legacy"
      return 0
    fi
    [ "$status" -ne 124 ] || return 124
  fi
  return 1
}

# Resolve one entry and verify the row it names is durably captain-held. A
# resolution failure that is not the read bound keeps resolve_entry's own
# status - its stderr already named the entry; 124 means the backend never
# answered, which is not the same as an unknown entry and must not be spent
# as absence. The result carries the attestation evidence and whether an
# origin was recorded, so completion can disclose the legacy fallback.
verify_entry_durable() {  # <origin-or-empty> <entry>; prints "<id> <how> <origin-state>"
  local origin=$1 entry=$2 resolved resolve_status=0 id how stored origin_state=unrecorded origin_id stored_id resolve_err archived archived_status
  # The origin task is never its own captain-call inventory: it is the work the
  # calls were found in, so accepting it would let a refused hold look recorded.
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ] && [ "$entry" = "$origin" ]; then
    refuse_self_inventory "$origin" "$entry"
  fi
  resolve_err=$(mktemp "${TMPDIR:-/tmp}/fm-captain-hold-resolve.XXXXXX") \
    || fail "cannot stage the resolution diagnostics for $entry"
  resolved=$(resolve_entry "$origin" "$entry" 2>"$resolve_err") || resolve_status=$?
  if [ "$resolve_status" -eq 1 ]; then
    archived_status=0
    archived=$(archived_entry "$origin" "$entry") || archived_status=$?
    if [ "$archived_status" -eq 0 ]; then
      resolved="$archived archived"
      resolve_status=0
    elif [ "$archived_status" -eq 124 ]; then
      rm -f -- "$resolve_err"
      exit 124
    else
      cat "$resolve_err" >&2
    fi
  else
    cat "$resolve_err" >&2
  fi
  rm -f -- "$resolve_err"
  if [ "$resolve_status" -ne 0 ]; then
    [ "$resolve_status" -ne 124 ] \
      || fail "the backlog backend exceeded its read bound resolving $entry"
    exit "$resolve_status"
  fi
  id=${resolved%% *}
  how=${resolved##* }
  verify_hold_durable "$id"
  id=$(show_field_value "$TASK_SHOW_OUTPUT" id)
  validate_slug backend-task-id "$id"
  stored=$(body_hold_origin "$(decode_shown_value "$(show_field "$TASK_SHOW_OUTPUT" body)")")
  origin_id=$origin
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    origin_id=$(task_identity "$origin") || exit $?
    [ "$id" != "$origin_id" ] || refuse_self_inventory "$origin" "$entry"
  fi
  if [ -n "$stored" ]; then
    if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
      stored_id=$(task_identity "$stored") || exit $?
      if [ "$stored_id" != "$origin_id" ]; then
        fail "captain-held task $id was held for origin $stored, not $origin; hold a task for $origin or list the right one"
      fi
    fi
    origin_state=recorded
  fi
  printf '%s %s %s\n' "$id" "$how" "$origin_state"
}

# --- hold kinds and choices (see "HOLD KINDS" and "CHOICES") ------------------

HOLD_CHOICE_LABEL_MAX_BYTES=60
HOLD_ASK_MAX_BYTES=200

byte_length() {  # <text>
  printf '%s' "$1" | LC_ALL=C wc -c | tr -d ' '
}

trim_text() {  # <text>
  local text=$1
  text=${text#"${text%%[![:space:]]*}"}
  printf '%s' "${text%"${text##*[![:space:]]}"}"
}

lowercase() {  # <text>
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

# Validate --options/--recommend/--ask (see CHOICES in the header). Sets
# CHOICE_OPTIONS (the trimmed labels joined by |), CHOICE_RECOMMENDED and
# CHOICE_ASK, each empty when absent.
CHOICE_OPTIONS=''
CHOICE_RECOMMENDED=''
CHOICE_ASK=''
validate_hold_choice_args() {  # <kind> <options-given> <options> <recommend-given> <recommend> <ask-given> <ask>
  local kind=$1 options_given=$2 options=$3 recommend_given=$4 recommend=$5 ask_given=$6 ask=$7
  local label lowered seen='|' count=0 found=0
  local -a labels=()
  CHOICE_OPTIONS=''
  CHOICE_RECOMMENDED=''
  CHOICE_ASK=''
  if [ "$options_given" = 1 ] || [ "$recommend_given" = 1 ] || [ "$ask_given" = 1 ]; then
    [ -n "$kind" ] || fail "--options, --recommend and --ask ride on the hold-kind prefix, so they require --kind"
  fi
  [ "$recommend_given" != 1 ] || [ "$options_given" = 1 ] || fail "--recommend requires --options"
  if [ "$options_given" = 1 ]; then
    validate_one_line options "$options"
    IFS='|' read -r -a labels <<< "$options"
    case "$options" in *'|') labels+=('') ;; esac
    for label in "${labels[@]}"; do
      label=$(trim_text "$label")
      [ -n "$label" ] || fail "--options must not hold an empty choice"
      case "$label" in
        *']'*|*';'*) fail "a choice must not contain ] or ;: $label" ;;
      esac
      [ "$(byte_length "$label")" -le "$HOLD_CHOICE_LABEL_MAX_BYTES" ] \
        || fail "a choice must be at most $HOLD_CHOICE_LABEL_MAX_BYTES bytes: $label"
      lowered=$(lowercase "$label")
      case "$lowered" in
        later|reconcile) fail "a choice must not be the reserved answer $lowered" ;;
      esac
      case "$seen" in
        *"|$lowered|"*) fail "--options repeats a choice: $label" ;;
      esac
      seen="$seen$lowered|"
      count=$((count + 1))
      CHOICE_OPTIONS="${CHOICE_OPTIONS:+$CHOICE_OPTIONS|}$label"
    done
    [ "$count" -ge 2 ] && [ "$count" -le 3 ] || fail "--options takes two or three choices split on |"
    [ "$recommend_given" = 1 ] || fail "--options needs --recommend naming the recommended choice"
    recommend=$(trim_text "$recommend")
    for label in "${labels[@]}"; do
      [ "$(trim_text "$label")" != "$recommend" ] || found=1
    done
    [ "$found" = 1 ] || fail "the recommended choice must be one of --options: $recommend"
    CHOICE_RECOMMENDED=$recommend
  fi
  if [ "$ask_given" = 1 ]; then
    ask=$(trim_text "$ask")
    validate_one_line ask "$ask"
    case "$ask" in *']'*|*';'*) fail "--ask must not contain ] or ;" ;; esac
    [ "$(byte_length "$ask")" -le "$HOLD_ASK_MAX_BYTES" ] \
      || fail "--ask must be at most $HOLD_ASK_MAX_BYTES bytes"
    CHOICE_ASK=$ask
  fi
}

# The prefix suffix that records validated choices, empty when there are none.
hold_choice_suffix() {
  local suffix=''
  [ -z "$CHOICE_OPTIONS" ] || suffix="; options: $CHOICE_OPTIONS; recommended: $CHOICE_RECOMMENDED"
  [ -z "$CHOICE_ASK" ] || suffix="$suffix; ask: $CHOICE_ASK"
  printf '%s' "$suffix"
}

validate_hold_kind_args() {  # <kind> <reason>
  local kind=$1 reason=$2
  case "$kind" in
    ''|reversible|arjun-only) : ;;
    *) fail "--kind must be reversible or arjun-only: $kind" ;;
  esac
  case "$reason" in
    '[reversible]'*|'[reversible;'*|'[arjun-only]'*|'[arjun-only;'*)
      fail "the reason must not begin with a hold-kind prefix; pass --kind instead"
      ;;
  esac
}

# Parse the kind prefix of a decoded reason. Sets HOLD_DECISION_KIND
# (reversible, arjun-only, or empty when there is no prefix), HOLD_OPTIONS and
# HOLD_RECOMMENDED (empty unless choices are recorded), HOLD_ASK,
# HOLD_DEFAULT_OPTION (the option of a retired default segment, see "HOLD
# KINDS", else empty), and HOLD_REASON_REST (the reason after the prefix).
# Returns 1 when the reason carries no kind prefix.
HOLD_DECISION_KIND=''
HOLD_DEFAULT_OPTION=''
HOLD_OPTIONS=''
HOLD_RECOMMENDED=''
HOLD_ASK=''
HOLD_REASON_REST=''
parse_hold_kind_prefix() {  # <decoded-reason>
  local reason=$1
  local re='^\[(reversible|arjun-only)(; default: ([^]]+); releases ([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z))?(; options: ([^];]+); recommended: ([^];]+))?(; ask: ([^]]+))?\] '
  HOLD_DECISION_KIND=''
  HOLD_DEFAULT_OPTION=''
  HOLD_OPTIONS=''
  HOLD_RECOMMENDED=''
  HOLD_ASK=''
  HOLD_REASON_REST=$reason
  [[ "$reason" =~ $re ]] || return 1
  # A default only ever rode on a reversible hold.
  [ -z "${BASH_REMATCH[2]}" ] || [ "${BASH_REMATCH[1]}" = reversible ] || return 1
  HOLD_DECISION_KIND=${BASH_REMATCH[1]}
  HOLD_DEFAULT_OPTION=${BASH_REMATCH[3]}
  HOLD_OPTIONS=${BASH_REMATCH[6]}
  HOLD_RECOMMENDED=${BASH_REMATCH[7]}
  HOLD_ASK=${BASH_REMATCH[9]}
  HOLD_REASON_REST=${reason:${#BASH_REMATCH[0]}}
  return 0
}

# Keep a retired default as the recommendation of a call with no options, by
# appending it to HOLD_REASON_REST (see "HOLD KINDS"). A call with options
# already records it as `recommended:`.
carry_retired_default() {
  [ -n "$HOLD_DEFAULT_OPTION" ] && [ -z "$HOLD_OPTIONS" ] || return 0
  HOLD_REASON_REST="$HOLD_REASON_REST (recommended: $HOLD_DEFAULT_OPTION)"
}

epoch_to_utc_iso() {  # <epoch>
  date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null
}

# The wake_at of a Fleet Tasks hold until <date>: local midnight, as tasks-axi
# places one (01:00 where a daylight-saving jump skips midnight).
fleet_tasks_wake_at() {  # <YYYY-MM-DD>
  local at epoch
  for at in 00:00:00 01:00:00; do
    epoch=$(date -j -f '%Y-%m-%d %H:%M:%S' "$1 $at" +%s 2>/dev/null || date -d "$1 $at" +%s 2>/dev/null) \
      && epoch_to_utc_iso "$epoch" && return 0
  done
  return 1
}

command_hold() {
  local id=${1:-} title='' reason='' repo='' origin='' until='' show state existing_title body='' hold_kind hold_set occurrence
  local fleet_wake
  local -a create_meta=()
  local existing_hold_kind='' existing_held='' existing_until='' preserve_hold_set=0 stored_reason original_body='' hold_status=0
  local decision_kind='' existing_reason='' due='' recorded_due batch='' recorded_batch
  local options='' options_given=0 recommend='' recommend_given=0 ask='' ask_given=0 keep_choices=0 claim
  local mate='' mate_key='' bound pause_origin=0 pause_worker=''
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --keep-choices) keep_choices=1 ;;
      --pause-origin) pause_origin=1 ;;
      --secondmate) shift; mate=${1:-} ;;
      --secondmate-key) shift; mate_key=${1:-} ;;
      --title) shift; title=${1:-} ;;
      --reason) shift; reason=${1:-} ;;
      --repo) shift; repo=${1:-} ;;
      --origin) shift; origin=${1:-} ;;
      --until) shift; until=${1:-} ;;
      --due) shift; due=${1:-}; fm_backlog_date_valid "$due" || fail "--due must be a YYYY-MM-DD date: $due" ;;
      --batch) shift; batch=${1:-}; fm_backlog_batch_valid "$batch" || fail "$FM_BACKLOG_BATCH_RULE: $batch" ;;
      --kind) shift; decision_kind=${1:-} ;;
      --default|--no-default)
        fail "$1 was removed: holds no longer release themselves and wait for the captain's answer; give a recommendation with --options and --recommend"
        ;;
      --options) shift; options=${1:-}; options_given=1 ;;
      --recommend) shift; recommend=${1:-}; recommend_given=1 ;;
      --ask) shift; ask=${1:-}; ask_given=1 ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  [ -n "$reason" ] || fail "reason must not be empty"
  if [ -n "$mate$mate_key" ]; then
    validate_slug secondmate-id "$mate"
    mate_call_key_valid "$id" "$mate_key" \
      || fail "--secondmate-key must be captain-hold-$id-<n>: $mate_key"
    # A secondmate's call arrives as the reason its own hold stored, kind and
    # choices prefix included; with no --kind of its own, the mirror keeps them.
    if [ -z "$decision_kind" ] && parse_hold_kind_prefix "$reason"; then
      decision_kind=$HOLD_DECISION_KIND
      # An older hold's retired default stays its recommendation, as
      # --keep-choices keeps it (bin/fm-mate-calls.sh refresh compares so).
      carry_retired_default
      reason=$HOLD_REASON_REST
      if [ -n "$HOLD_OPTIONS" ] && [ "$options_given" = 0 ]; then
        options=$HOLD_OPTIONS options_given=1 recommend=$HOLD_RECOMMENDED recommend_given=1
      fi
      [ -z "$HOLD_ASK" ] || [ "$ask_given" = 1 ] || { ask=$HOLD_ASK ask_given=1; }
    fi
  fi
  validate_hold_kind_args "$decision_kind" "$reason"
  # A kind --keep-choices may carry is known only once the row is read.
  [ "$keep_choices" = 1 ] && [ -z "$decision_kind" ] \
    || validate_hold_choice_args "$decision_kind" "$options_given" "$options" "$recommend_given" "$recommend" \
      "$ask_given" "$ask"
  if [ -n "$origin" ]; then
    validate_slug origin-id "$origin"
  fi
  if [ "$pause_origin" = 1 ]; then
    [ -n "$origin" ] || fail "--pause-origin needs --origin <worker-id>, the worker that waits on this call"
    [ -z "$until" ] || fail "--pause-origin cannot accompany --until: a call deferred to a date is not waited on"
    [ "$origin" != "$id" ] || fail "--pause-origin cannot pause $id on itself: hold a separate task for the call and name the worker with --origin"
    # The worker is named by its record in this home, before the backlog
    # resolves the origin's row identity.
    [ -f "$STATE/$origin.meta" ] || fail "--pause-origin: $origin has no worker record in this home, so there is no worker to pause"
    pause_worker=$origin
  fi
  if [ -n "$until" ]; then
    case "$until" in
      [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) : ;;
      *) fail "--until must be a YYYY-MM-DD date: $until" ;;
    esac
  fi
  hold_set=${FM_CAPTAIN_HOLD_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
  case "$hold_set" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) : ;;
    *) fail "FM_CAPTAIN_HOLD_NOW must be a UTC YYYY-MM-DDTHH:MM:SSZ timestamp" ;;
  esac
  acquire_task_control_lock "$id"
  require_tasks_axi
  if task_show "$id"; then
    show=$TASK_SHOW_OUTPUT
    state=$(show_field "$show" state)
    # bin/fm-tasks-axi.sh's filing hold: decide under the control lock, so a
    # concurrent answer or hold is never overwritten.
    if [ "${FM_CAPTAIN_HOLD_IF_UNHELD_CAPTAIN_ROW:-0}" = 1 ]; then
      if [ "$state" = "done" ] || [ "$(show_field_value "$show" kind)" != captain ] \
        || [ -n "$(show_field_value "$show" hold_kind)$(show_field_value "$show" hold_reason)$(show_field_value "$show" hold_until)" ] \
        || [ "$(fm_backlog_owner_of_body "$(show_field_value "$show" body)")" != arjun ]; then
        release_task_control_lock
        printf 'skipped: %s\n' "$id"
        return 0
      fi
    fi
    # A secondmate's new call on a mirror this home already answered: the
    # mirror names the same secondmate and an earlier key, so it reopens for
    # the new occurrence under this lock instead of minting a second id.
    # A key older than the bound one is a call the secondmate already moved
    # past, so it never rebinds the mirror backwards.
    if [ -n "$mate" ]; then
      bound=$(mate_call_binding "$(show_field_value "$show" body)")
      if [ "${bound%% *}" = "$mate" ] && mate_call_key_valid "$id" "${bound#* }" \
        && [ "${bound##*-}" -gt "${mate_key##*-}" ]; then
        fail "task $id mirrors secondmate $mate's newer call ${bound#* }; $mate_key is behind it"
      fi
    fi
    if [ "$state" = "done" ] && [ -n "$mate" ]; then
      if [ "${bound%% *}" = "$mate" ] && [ "${bound#* }" != "$mate_key" ]; then
        tasks_axi reopen "$id" >/dev/null || fail "could not reopen task $id for secondmate $mate's new call"
        task_show_or_fail "$id" "task $id disappeared while reopening it"
        state=$(show_field "$show" state)
      fi
    fi
    [ "$state" != "done" ] \
      || fail "task $id is already closed; a new captain call needs its own task"
    # An operator's claim (bin/fm-tasks-axi.sh claim) is that operator's work;
    # a captain hold over it would end the claim behind the operator's back.
    if claim=$(fm_backlog_claim_live "$state" "$(show_field_value "$show" hold_kind)" \
      "$(fm_hold_reason_decode "$(show_field_value "$show" hold_reason)")" "$(show_field_value "$show" body)"); then
      fail "task $id is claimed by ${claim%% *}; that operator releases it (bin/fm-tasks-axi.sh release) before it can wait on the captain, or file the question as its own call"
    fi
    existing_hold_kind=$(show_field_value "$show" hold_kind)
    existing_held=$(show_field_value "$show" held)
    # A captain hold's back-on date, passed or not.
    if [ "$existing_hold_kind" = captain ]; then
      existing_until=$(show_field_value "$show" hold_until)
      [ "$existing_until" != - ] || existing_until=''
    fi
    if [ "$existing_hold_kind" = captain ] && [ "$existing_held" = yes ]; then
      preserve_hold_set=1
      existing_reason=$(fm_hold_reason_decode "$(show_field_value "$show" hold_reason)")
    elif [ -n "${FM_CAPTAIN_HOLD_EXPECT_REASON+set}" ]; then
      fail "task $id is no longer held for the captain"
    fi
    [ -z "${FM_CAPTAIN_HOLD_EXPECT_REASON+set}" ] || [ "$existing_reason" = "$FM_CAPTAIN_HOLD_EXPECT_REASON" ] \
      || fail "task $id was re-held since it was read; read it again"
    # `choices` also names the back-on date it read, since a deferral keeps
    # the reason and an undated re-hold would bring the call back early.
    [ -z "${FM_CAPTAIN_HOLD_EXPECT_UNTIL+set}" ] || [ "$existing_until" = "$FM_CAPTAIN_HOLD_EXPECT_UNTIL" ] \
      || fail "task $id was re-held since it was read; read it again"
    # A call brought back from its date starts a new hold-set stamp, so the
    # snapshot does not age it out of the Captain's Call by its first hold.
    [ -n "$until" ] || [ -z "$existing_until" ] || preserve_hold_set=0
    # --keep-choices: a re-hold of a call keeps the kind, choices and question
    # it records wherever the caller passes none (see the header), including
    # a call whose back-on date has passed, which reads unheld.
    if [ "$keep_choices" = 1 ]; then
      if [ "$existing_hold_kind" = captain ] \
        && parse_hold_kind_prefix "$(fm_hold_reason_decode "$(show_field_value "$show" hold_reason)")"; then
        [ -n "$decision_kind" ] || decision_kind=$HOLD_DECISION_KIND
        # A retired default on a call with no options stays its recommendation,
        # as `choices` and `defer` keep it (see "HOLD KINDS").
        if [ "$options_given" = 0 ] && [ -z "$HOLD_OPTIONS" ] && [ -n "$HOLD_DEFAULT_OPTION" ]; then
          case "$reason" in
            *"(recommended: $HOLD_DEFAULT_OPTION)"*) ;;
            *) reason="$reason (recommended: $HOLD_DEFAULT_OPTION)" ;;
          esac
        fi
        if [ "$options_given" = 0 ] && [ "$recommend_given" = 0 ] && [ -n "$HOLD_OPTIONS" ]; then
          options=$HOLD_OPTIONS options_given=1 recommend=$HOLD_RECOMMENDED recommend_given=1
        fi
        if [ "$ask_given" = 0 ] && [ -n "$HOLD_ASK" ]; then
          ask=$HOLD_ASK ask_given=1
        fi
      fi
      validate_hold_choice_args "$decision_kind" "$options_given" "$options" "$recommend_given" "$recommend" \
        "$ask_given" "$ask"
    fi
    if [ -n "$title" ]; then
      existing_title=$(show_field_value "$show" title)
      [ "$existing_title" = "$title" ] || fail "existing task $id has a different title"
    fi
  else
    [ -z "${FM_CAPTAIN_HOLD_EXPECT_REASON+set}" ] || fail "task $id is no longer held for the captain"
    [ "$keep_choices" = 0 ] || validate_hold_choice_args "$decision_kind" "$options_given" "$options" \
      "$recommend_given" "$recommend" "$ask_given" "$ask"
    [ -n "$title" ] || fail "--title is required to create task $id"
    validate_one_line title "$title"
    ! fm_backlog_title_dated "$title" \
      || fail "a title names the next action, not a date: drop the leading date and pass it as --until"
    if [ -z "$repo" ] && [ -n "$origin" ] && [ -f "$STATE/$origin.meta" ]; then
      repo=$(meta_value "$STATE/$origin.meta" project)
      repo=${repo%/}
      repo=${repo##*/}
    fi
    [ -n "$repo" ] || repo=firstmate
    validate_one_line repo "$repo"
    [ -z "$origin" ] || body=$(printf 'Origin: %s' "$origin")
    [ -z "$due" ] || body=$(fm_backlog_row_field_body_with due "$body" "$due")
    [ -z "$batch" ] || body=$(fm_backlog_row_field_body_with batch "$body" "$batch")
    body=$(fm_backlog_owner_body_with "$body" arjun)
    # tasks-axi add never passes --due. Beads due.required would refuse this
    # create, and captain holds have no due semantics, so waive it for this
    # call only. --kind captain stays metadata; Beads native type is task.
    # A Fleet Tasks captain call is created in the needs_you lane; a dated one
    # is created already scheduled, since moving a call out of that lane is
    # his answer.
    if [ -n "$until" ] && fleet_tasks_home; then
      fleet_wake=$(fleet_tasks_wake_at "$until") || fail "cannot place task $id on $until"
      create_meta=(--meta "wake_at=$fleet_wake" --meta owner=arjun)
    fi
    BD_DUE_REQUIRED=false tasks_axi add "$id" "$title" --kind captain --repo "$repo" --body "$body" \
      ${create_meta[@]+"${create_meta[@]}"} >/dev/null \
      || fail "could not create task $id"
  fi
  # A repeated hold may ask a different question even if it keeps its timestamp.
  rm -f -- "$DATA/$id/hold-pr-policy.json"
  # Publish the timestamp before the captain-hold annotation. A concurrent
  # snapshot may see the harmless stamp by itself, but can never see a newly
  # held task without the timestamp that defines this hold lifecycle's age.
  # Resolve the origin identity before stamping or holding. A lookup failure
  # leaves an existing task untouched, but a missing row was already created.
  if [ -n "$origin" ]; then
    origin=$(task_identity "$origin") || exit $?
  fi
  task_show_or_fail "$id" "task $id disappeared before recording its hold-set stamp"
  original_body=$(show_field "$show" body)
  write_hold_set_stamp "$id" "$(show_field "$show" body)" "$hold_set" "$preserve_hold_set"
  task_show_or_fail "$id" "task $id disappeared while recording its hold-set stamp"
  [ -n "$(body_hold_set_timestamp "$(show_field_value "$show" body)")" ] \
    || fail "task $id did not retain its hold-set stamp"
  # The secondmate binding lands before the hold, so a refused hold's body
  # restoration below takes it away again.
  if [ -n "$mate" ] && [ "$(mate_call_binding "$(show_field_value "$show" body)")" != "$mate $mate_key" ]; then
    write_mate_call_binding "$id" "$(show_field_value "$show" body)" "$mate $mate_key" \
      || { restore_hold_body "$id" "$original_body" || true; fail "could not record secondmate $mate's call on $id"; }
    task_show_or_fail "$id" "task $id disappeared while recording its secondmate call"
  fi
  # --due records an outside deadline (see the header).
  recorded_due=$(fm_backlog_row_field_of_body due "$(show_field_value "$show" body)")
  if [ -n "$due" ] && [ "$due" != "$recorded_due" ]; then
    write_row_field due "$id" "$due" "$show" || fail "could not record the due date $due on $id"
    task_show_or_fail "$id" "task $id disappeared while recording its due date"
  fi
  recorded_batch=$(fm_backlog_row_field_of_body batch "$(show_field_value "$show" body)")
  if [ -n "$batch" ] && [ "$batch" != "$recorded_batch" ]; then
    write_row_field batch "$id" "$batch" "$show" || fail "could not record the batch tag $batch on $id"
    task_show_or_fail "$id" "task $id disappeared while recording its batch tag"
    recorded_batch=$batch
  fi
  # Only a call row warns: not a work row a question gates (such as a ship's
  # merge hold), not an idea or noticed item, which group in the Monday triage,
  # and not the wrapper's filing hold, which has no filer to tell. A call whose
  # back-on date passed reads unheld but is still his call. The prefix keeps
  # this advice out of the failure causes teardown collects.
  if [ "$existing_hold_kind" != captain ] && [ -z "$recorded_batch" ] && [ "$options_given" = 0 ] \
    && [ "${FM_CAPTAIN_HOLD_IF_UNHELD_CAPTAIN_ROW:-0}" != 1 ] \
    && printf '%s\n' "$show" | grep -Eq '^  kind: captain$'; then
    printf 'fm-captain-hold warning: %s files as a call that takes his own hands; if answering it takes a board or one place, tag it with --batch board:<task-id> or --batch place:<name> so it shows with its group\n' "$id" >&2
  fi
  # The kind prefix rides on the stored reason (see the header).
  if [ -n "$decision_kind" ]; then
    reason="[$decision_kind$(hold_choice_suffix)] $reason"
  fi
  # bin/fm-hold-reason-lib.sh owns the storage constraint and reversible encoding.
  stored_reason=$(fm_hold_reason_encode "$reason") || fail "could not encode the hold reason"
  [ -z "$due" ] || FLEET_HOLD_COLUMNS+=(--meta "due_at=$due")
  [ -z "$batch" ] || FLEET_HOLD_COLUMNS+=(--meta "batch_tag=$batch")
  if [ -n "$until" ]; then
    tasks_axi hold "$id" --reason "$stored_reason" --kind captain --until "$until" >/dev/null \
      || hold_status=$?
  else
    tasks_axi hold "$id" --reason "$stored_reason" --kind captain >/dev/null \
      || hold_status=$?
  fi
  if [ "$hold_status" -ne 0 ]; then
    # Restore the body without resolving its old origin again. The new origin
    # is still unpublished even if this best-effort restoration fails.
    restore_hold_body "$id" "$original_body" || true
    fail "could not hold task $id for the captain"
  fi
  task_show "$id" || fail "task $id disappeared while holding it"
  show=$TASK_SHOW_OUTPUT
  hold_kind=$(show_field_value "$show" hold_kind)
  [ "$hold_kind" = captain ] || fail "task $id did not retain its captain hold"
  write_owner "$id" arjun "$show" || fail "task $id is held for the captain, but its owner could not be recorded; repeat the hold"
  if [ "$OWNER_WRITTEN" = 1 ]; then
    task_show "$id" || fail "task $id disappeared while recording its owner"
    show=$TASK_SHOW_OUTPUT
  fi
  [ -n "$(body_hold_set_timestamp "$(show_field_value "$show" body)")" ] \
    || fail "task $id lost its hold-set stamp while being held"
  # An undated hold over a dated call brought it back, early or after it
  # woke, so its deferral is done (see `defer`).
  if [ -z "$until" ] && [ -n "$existing_until" ]; then
    retire_current_deferral "$id" "$existing_until" \
      || fail "task $id is back in front of the captain, but its deferral record could not be retired; repeat the hold"
    task_show_or_fail "$id" "task $id disappeared while retiring its deferral record"
  fi
  occurrence=$(( $(resolution_record_count "$(show_field "$show" body)") + 1 ))
  publish_parent_hold "$id" "$occurrence" needs-decision "$reason" "$until"
  if [ -n "$origin" ]; then
    write_hold_origin "$id" "$(show_field "$show" body)" "$origin" || exit $?
  fi
  # --pause-origin: the origin's worker waits on this call and holds no worker
  # slot (bin/fm-worker-pause.sh owns the record and the slot rule). Its line
  # goes to stderr. The call is already held, so a pause that fails is named
  # and the hold still succeeds.
  if [ "$pause_origin" = 1 ]; then
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
      "$SCRIPT_DIR/fm-worker-pause.sh" pause "$pause_worker" --on "$id" </dev/null >&2 \
      || printf 'fm-captain-hold: %s is held, but %s was not paused and keeps its worker slot; see the line above\n' "$id" "$pause_worker" >&2
  fi
  printf '%s\n' "$id"
}

# An open Fleet Tasks captain call takes a resolution only with his own words
# (fleet_tasks_answer) or on typed evidence (fleet_tasks_evidence_close), so a
# record with neither (a forge policy's release or unmerged close, a blank
# resolution) is refused before anything is written, as is an evidence close
# that fleet_evidence_close_blocker names a reason against.
refuse_wordless_fleet_resolution() {  # <task-id> <mode>
  local reason
  captain_words_loaded && return 0
  fleet_tasks_home || return 0
  fleet_tasks_row "$1" || fail "task $1 could not be read from this home's Fleet Tasks store"
  [ "$FLEET_ROW_CAPTAIN" = 1 ] || return 0
  [ "$(printf '%s' "$FLEET_ROW_JSON" | jq -r '.task.state')" != "done" ] || return 0
  [ -n "$EVIDENCE_KIND" ] \
    || fail "task $1 is a Fleet Tasks captain call; only his own words or recorded evidence resolve it, and this $2 resolution carries neither"
  if reason=$(fleet_evidence_close_blocker); then
    fail "task $1 is a Fleet Tasks captain call, and this evidence cannot close it: $reason"
  fi
}

# Why an evidence close cannot close the open Fleet Tasks captain call in
# FLEET_ROW_JSON (status 0, the reason on stdout), or nothing (status 1): the
# evidence is blank; the installed tasks-axi lacks `evidence-close`; the row
# is an idea, which stays his build or skip; or it is a handoff's forwarding
# mirror, whose answer must leave it open on its handoff hold, which a close
# cannot do. A first close checks it before its record, and a retry that
# reuses the record checks it again before it changes the row.
fleet_evidence_close_blocker() {
  local body
  if is_blank "$DECISION_TEXT"; then
    printf 'its evidence is blank'
  elif ! fm_tasks_axi_has_command evidence-close; then
    printf 'this tasks-axi cannot close one on evidence; install %s' "$FM_TASKS_AXI_PACKAGE"
  elif [ "$(printf '%s' "$FLEET_ROW_JSON" | jq -r '.task.kind // ""')" = idea ]; then
    printf 'it is an idea, which stays his build or skip'
  else
    body=$(printf '%s' "$FLEET_ROW_JSON" | jq -r '.task.body // ""') || { printf 'its row could not be read'; return 0; }
    forwarding_mirror_mate_of_body "$body" >/dev/null || return 1
    printf 'it is a handed-off call, and evidence cannot put it back on its handoff hold, so only his own words resolve it'
  fi
}

# Record a resolution block beneath any leading active hold-set stamp,
# preserving the previous body below it and archiving the pristine original.
# Successful closure removes the stamp to restore resolution-first ordering.
write_resolution_record() {  # <task-id> <mode> <shown-body>
  local id=$1 mode=$2 body=$3 new_body tmp hold_set field RESOLUTION_MATE_KEY
  refuse_wordless_fleet_resolution "$id" "$mode"
  body=$(decode_shown_value "$body") \
    || fail "could not decode the existing body for $id"
  RESOLUTION_MATE_KEY=$(mate_call_binding "$body")
  RESOLUTION_MATE_KEY=${RESOLUTION_MATE_KEY#* }
  new_body=$(resolution_block "$mode")
  hold_set=$(body_hold_set_timestamp "$body")
  if [ -n "$hold_set" ]; then
    body=${body#"Captain hold set: $hold_set"}
    case "$body" in
      $'\n\n'*) body=${body#$'\n\n'} ;;
      $'\n'*) body=${body#$'\n'} ;;
    esac
    new_body=$(printf 'Captain hold set: %s\n\n%s' "$hold_set" "$new_body")
  fi
  if [ -n "$body" ]; then
    new_body=$(printf '%s\n\n%s' "$new_body" "$body")
  fi
  # His words sit above the row's own fields; a field the row lacks is written
  # `-` when they quote a line of its shape (bin/fm-backlog-row-lib.sh).
  for field in due batch asked; do
    if [ -z "$(fm_backlog_row_field_of_body "$field" "$body")" ] \
      && [ -n "$(fm_backlog_row_field_of_body "$field" "$new_body")" ]; then
      new_body=$(fm_backlog_row_field_body_append "$field" "$new_body" -)
    fi
  done
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-body.XXXXXX") \
    || fail "cannot stage the resolution record"
  if ! printf '%s\n' "$new_body" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot stage the resolution record for $id"
  fi
  if ! tasks_axi update "$id" --body-file "$tmp" --archive-body >/dev/null; then
    rm -f -- "$tmp"
    fail "could not record the captain decision on $id"
  fi
  rm -f -- "$tmp"
}

report_retained_artifact_failure() {  # <task-id> <marker-path>
  printf 'fm-captain-hold: cannot apply the artifact recorded for %s in %s: %s\n' \
    "$1" "$2" "${FM_BACKLOG_TRANSITION_ERROR:-no reason reported}" >&2
}

apply_pending_retained_artifact() {  # <task-id>
  local id=$1 marker label
  local -a args=()
  RETAINED_CLOSE_ARGS=()
  marker=$(fm_backlog_close_marker_path "$STATE" "$id") || return 1
  [ -e "$marker" ] || [ -L "$marker" ] || return 0
  fm_backlog_close_marker_validate "$marker" "$DATA" "$id" "$STATE" \
    || { report_retained_artifact_failure "$id" "$marker"; return 1; }
  [ "$FM_BACKLOG_CLOSE_VALIDATED_MODE" = retain ] || return 0
  args=("${FM_BACKLOG_CLOSE_VALIDATED_ARGS[@]+"${FM_BACKLOG_CLOSE_VALIDATED_ARGS[@]}"}")
  case "${args[0]-}" in
    --pr|--report)
      if [ "${args[0]}" = --pr ] && label=$(fm_backlog_pr_note_label "${args[1]-}"); then
        RETAINED_CLOSE_ARGS=(--note "$label ${args[1]}")
        return 0
      fi
      fm_backlog_row_artifact_supported "$id" "${args[@]}" || return 0
      fm_backlog_mutate "$DATA" update "$id" "${args[@]}" \
        || { report_retained_artifact_failure "$id" "$marker"; return 1; }
      ;;
  esac
}

# Record <owner> as the row's owner (see the header) unless it already is.
# A caller holding a fresh read of the row passes it to spare a backend read.
# OWNER_WRITTEN says whether the body changed.
OWNER_WRITTEN=0
# Record <value> as the row's Due: or Batch: line, keeping the owner line last.
write_row_field() {  # <due|batch> <task-id> <value> <fresh-show-output>
  local field=$1 id=$2 value=$3 show=$4 body owner tmp
  body=$(show_field_value "$show" body) || return 1
  body=$(fm_backlog_row_field_body_with "$field" "$body" "$value") || return 1
  owner=$(fm_backlog_owner_of_body "$body")
  [ -z "$owner" ] || body=$(fm_backlog_owner_body_with "$body" "$owner")
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-due.XXXXXX") || return 1
  if ! printf '%s\n' "$body" > "$tmp" || ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
    rm -f -- "$tmp"
    return 1
  fi
  rm -f -- "$tmp"
}

write_owner() {  # <task-id> <owner> [<fresh-show-output>]
  local id=$1 owner=$2 show=${3:-} body tmp
  OWNER_WRITTEN=0
  [ -n "$show" ] || task_show_or_fail "$id" "task $id disappeared before recording its owner"
  body=$(show_field_value "$show" body) || return 1
  [ "$(fm_backlog_owner_of_body "$body")" != "$owner" ] || return 0
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-owner.XXXXXX") || return 1
  if ! fm_backlog_owner_body_with "$body" "$owner" > "$tmp" \
    || ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
    rm -f -- "$tmp"
    return 1
  fi
  rm -f -- "$tmp"
  OWNER_WRITTEN=1
}

# A captain hold is released only in an attended session. The away daemon flag
# (state/.afk, bin/fm-wake-lib.sh fm_afk_mode) and the posture record
# (state/.afk-contract, bin/fm-afk-contract.sh mode) are both read: either one
# reading away refuses, a quiet record is a present captain, and no record is
# attended. The check runs before any write, so a refusal leaves the hold and
# the body untouched.
RELEASE_AWAY_REASON='the away-posture record exists, and a captain hold is released only by the captain in an attended session; retry --release after the return archives the record'
release_attended() {
  if [ -e "$STATE/.afk" ] && [ "$(fm_afk_mode "$STATE")" = away ]; then
    return 1
  fi
  ! fm_afk_contract_away_present "$STATE"
}

# Add <line> to row <id>'s body unless the body already has it.
fleet_tasks_add_body_line() {  # <id> <line>
  local body tmp show
  task_show_or_fail "$1" "task $1 disappeared before recording its close note"
  body=$(decode_shown_value "$(show_field "$show" body)") || return 1
  ! printf '%s\n' "$body" | grep -qxF -- "$2" || return 0
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-note.XXXXXX") || return 1
  if ! printf '%s\n%s\n' "$body" "$2" > "$tmp" || ! tasks_axi update "$1" --body-file "$tmp" >/dev/null; then
    rm -f -- "$tmp"
    return 1
  fi
  rm -f -- "$tmp"
}

# A mirror that is the handoff's forwarding row stays open on the secondmate's
# outcome (bin/fm-inbox.sh close-handed-off closes it): once answered it goes
# back on the handoff's external hold, owned by the fleet. On Fleet Tasks the
# row waits in the ready lane between the two steps, so a session can claim it
# there, and a claimed row cannot be held: the failure says how to finish.
rehold_forwarding_row() {  # <task-id> <secondmate-id>
  if ! tasks_axi hold "$1" --kind external --reason "handed off to secondmate $2, closes when it reports the outcome" >/dev/null; then
    ! fleet_tasks_home \
      || printf 'fm-captain-hold: his answer to %s landed, but the row is not back on its handoff hold; if a session claimed it, release that claim, then run the same answer again\n' "$1" >&2
    return 1
  fi
  write_owner "$1" fleet
}

# Whether an answered forwarding mirror's re-park is unfinished: not yet back on
# a hold (tasks-axi moves the lane before it records the external kind, so a
# cut there reads parked), or on the external hold before its owner line went
# back to fleet. A finished one is left to the plain replay rules.
forwarding_repark_unfinished() {  # <hold-kind> <shown-body>
  case "$1" in
    '' | parked) return 0 ;;
    external) [ "$(fm_backlog_owner_of_body "$(decode_shown_value "$2" 2>/dev/null || printf '%s' "$2")")" != fleet ] ;;
    *) return 1 ;;
  esac
}

close_answered() {  # <task-id> <release-0-or-1>
  local mate body reason
  # A Fleet Tasks captain call closes or releases only through his answer,
  # relayed with his words (fleet_tasks_answer), or closes on the typed
  # evidence a reconcile, a secondmate's settled call or a merged PR's policy
  # names (fleet_tasks_evidence_close); his words win when both are loaded.
  # A forwarding mirror's answer is relayed as a release, the store's only
  # answer that leaves the row open, and the row goes straight back on the
  # handoff's hold, as below.
  if fleet_tasks_home; then
    fleet_tasks_row "$1" || return 1
    if [ "$FLEET_ROW_CAPTAIN" = 1 ]; then
      if [ "$2" = 1 ]; then
        fleet_tasks_answer "$1" release >/dev/null || return 1
        write_owner "$1" fleet
        return 0
      fi
      # Read from the row just fetched, so a failed second read never lets
      # the answer close a forwarding row.
      body=$(printf '%s' "$FLEET_ROW_JSON" | jq -r '.task.body // ""') || return 1
      if mate=$(forwarding_mirror_mate_of_body "$body"); then
        fleet_tasks_answer "$1" release >/dev/null || return 1
        rehold_forwarding_row "$1" "$mate"
        return
      fi
      if [ -n "$EVIDENCE_KIND" ] && ! captain_words_loaded && reason=$(fleet_evidence_close_blocker); then
        printf 'fm-captain-hold: task %s is a Fleet Tasks captain call, and this evidence cannot close it: %s\n' "$1" "$reason" >&2
        return 1
      fi
      apply_pending_retained_artifact "$1" || return 1
      # Fleet Tasks closes through the answer, which takes no note, so a
      # retained PR note goes on the row's body first.
      if [ "${RETAINED_CLOSE_ARGS[0]-}" = --note ]; then
        fleet_tasks_add_body_line "$1" "${RETAINED_CLOSE_ARGS[1]-}" || return 1
      fi
      if [ -n "$EVIDENCE_KIND" ] && ! captain_words_loaded; then
        fleet_tasks_evidence_close "$1" >/dev/null || return 1
      else
        fleet_tasks_answer "$1" close >/dev/null || return 1
      fi
      settle_answered_ask "$1"
      return 0
    fi
  fi
  if [ "$2" = 1 ]; then
    tasks_axi unhold "$1" >/dev/null || return 1
    write_owner "$1" fleet
  elif mate=$(forwarding_mirror_mate "$1"); then
    rehold_forwarding_row "$1" "$mate"
  else
    apply_pending_retained_artifact "$1" || return 1
    tasks_axi "done" "$1" "${RETAINED_CLOSE_ARGS[@]+"${RETAINED_CLOSE_ARGS[@]}"}" >/dev/null || return 1
    settle_answered_ask "$1"
  fi
}

# A closed call that waited on an ask to someone outside the fleet (its
# `Asked:` line) is settled through bin/fm-asks.sh, as any close is, with the
# first line of the decision that closed it (the captain's words, or a
# reconciliation's evidence) as the outcome. Its lines go to stderr, and a failure
# only warns: the call is already answered.
settle_answered_ask() {  # <task-id>
  local words note
  [ -x "$SCRIPT_DIR/fm-asks.sh" ] || return 0
  words=$(printf '%s\n' "$DECISION_TEXT" | sed -n '/[^[:space:]]/{p;q;}' | cut -c1-300)
  note="closed as a captain call: ${words:-the decision is on the row}"
  # The close's retained deliverable, when it rode on the done as a note.
  [ "${RETAINED_CLOSE_ARGS[0]-}" != --note ] || note="$note; ${RETAINED_CLOSE_ARGS[1]-}"
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    "$SCRIPT_DIR/fm-asks.sh" settle "$1" "done" --note "$note" >&2 \
    || printf 'fm-captain-hold: %s is answered, but its ask was not settled; see the line above\n' "$1" >&2
  return 0
}

remove_interrupted_answer_stamp() {  # <task-id>
  local id=$1 show body existing tmp
  task_show_or_fail "$id" "task $id disappeared after closing"
  body=$(decode_shown_value "$(show_field "$show" body)") \
    || fail "could not decode the closed body for $id"
  existing=$(body_hold_set_timestamp "$body")
  [ -n "$existing" ] || return 0
  body=${body#"Captain hold set: $existing"}
  case "$body" in
    $'\n\n'*) body=${body#$'\n\n'} ;;
    $'\n'*) body=${body#$'\n'} ;;
  esac
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-normalize.XXXXXX") \
    || fail "cannot stage the closed body for $id"
  if ! printf '%s\n' "$body" > "$tmp" \
    || ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
    rm -f -- "$tmp"
    fail "could not restore the resolution record ordering for $id"
  fi
  rm -f -- "$tmp"
}

# FM_CAPTAIN_HOLD_EXPECT_OCCURRENCE=<n> (set by `deliver`) binds an answer to
# one call of the task: the n of its parent key captain-hold-<task>-<n>. The
# answer path checks it under the task's control lock, so an answer meant for
# an earlier call never lands on a re-held one that asks something new.
expect_occurrence() {  # <task-id> <occurrence-this-answer-would-close>
  local want=${FM_CAPTAIN_HOLD_EXPECT_OCCURRENCE:-}
  [ -n "$want" ] || return 0
  [ "$want" = "$2" ] \
    || fail "task $1 moved on: its call is captain-hold-$1-$2, and this answer was for captain-hold-$1-$want"
}

# FM_CAPTAIN_HOLD_EXPECT_CALL=<key> (set by `answers` from a line's `call=`
# token) binds an answer or deferral to the secondmate call the channel showed
# on a mirror row. Checked under the task's control lock: once the mirror
# moved on to a newer call, or stopped mirroring, words given to the old one
# are refused rather than recorded against the new one.
expect_mate_call() {  # <task-id> <shown-body>
  local want=${FM_CAPTAIN_HOLD_EXPECT_CALL:-} binding
  [ -n "$want" ] || return 0
  binding=$(mate_call_binding "$(decode_shown_value "$2" || true)")
  [ -n "$binding" ] || fail "task $1 no longer mirrors a secondmate call, and this answer was for $want"
  [ "${binding#* }" = "$want" ] \
    || fail "task $1 moved on: its call is ${binding#* }, and this answer was for $want"
}

command_answer() {
  local id=${1:-} decision_file='' release=0 show state hold_kind body outcome recorded_mode occurrence mate
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --decision-file) shift; decision_file=${1:-} ;;
      --release) release=1 ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  if [ "$release" = 1 ] && ! release_attended; then
    fail "task $id stays held: $RELEASE_AWAY_REASON"
  fi
  load_captain_words "$decision_file"
  acquire_task_control_lock "$id"
  if [ "$release" = 1 ]; then
    fm_afk_contract_lock_hold "$STATE" || fail "task $id stays held: the away-posture record is locked"
    release_attended || fail "task $id stays held: $RELEASE_AWAY_REASON"
  fi
  require_tasks_axi
  task_show "$id" || fail "captain-held task $id is absent from this home's configured backlog (data directory $DATA)"
  show=$TASK_SHOW_OUTPUT
  state=$(show_field "$show" state)
  hold_kind=$(show_field_value "$show" hold_kind)
  body=$(show_field "$show" body)
  if [ "$release" = 1 ]; then outcome=released; else outcome=answered; fi
  expect_mate_call "$id" "$body"
  # A mirror of a secondmate's call holds no work here: a release would leave
  # it runnable in this home, so his words go to the secondmate as an answer.
  if [ "$release" = 1 ] && [ -n "$(mate_call_binding "$(decode_shown_value "$body" || true)")" ]; then
    fail "task $id mirrors a secondmate's call, whose work runs in that secondmate's home; answer it without --release"
  fi
  # The occurrence the parent line names: the record about to be written is
  # one past those already in the body, and a retry names the newest one.
  occurrence=$(( $(resolution_record_count "$body") + 1 ))

  if [ "$state" = "done" ]; then
    if body_has_resolution_record "$body"; then
      # An exact compatible retry is an idempotent no-op; drift is rejected.
      [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ] \
        || fail "captain-held task $id records a different captain decision"
      expect_occurrence "$id" $((occurrence - 1))
      recorded_mode=$(recorded_resolution_mode "$body" || true)
      closed_answer_replay_mode_compatible "$recorded_mode" "$body" \
        || fail "task $id records this resolution with mode ${recorded_mode:-unknown}; it is not a captain-answer replay"
      [ "$release" = 0 ] \
        || fail "task $id records this answer with mode ${recorded_mode:-unknown}; --release cannot reopen a closed task"
      remove_interrupted_answer_stamp "$id"
      if [ "$recorded_mode" = repaired ]; then
        publish_parent_resolution_then_retire "$id" $((occurrence - 1)) "answered (repaired)"
      else
        publish_parent_resolution_then_retire "$id" $((occurrence - 1)) answered
      fi
      printf 'answered: %s\n' "$id"
      return 0
    fi
    [ "$release" = 0 ] || fail "task $id is already closed; --release cannot reopen it"
    # A delivered answer (`deliver`) never lands on a call closed without it.
    [ -z "${FM_CAPTAIN_HOLD_EXPECT_OCCURRENCE:-}" ] \
      || fail "task $id closed in this home without his answer"
    # Closed outside this script: record the captain's answer retroactively.
    # tasks-axi keeps hold_kind through a close, so it is the surviving proof
    # this really was the captain's item rather than ordinary finished work.
    [ "$hold_kind" = captain ] \
      || fail "task $id was never held for the captain; nothing to record an answer on"
    expect_occurrence "$id" "$occurrence"
    write_resolution_record "$id" repaired "$body"
    remove_interrupted_answer_stamp "$id"
    task_show "$id" || fail "task $id disappeared while recording the answer"
    show=$TASK_SHOW_OUTPUT
    [ "$(show_field "$show" state)" = "done" ] || fail "recording the answer reopened closed task $id"
    body_has_resolution_record "$(show_field "$show" body)" \
      || fail "captain-held task $id did not retain its durable resolution record"
    publish_parent_resolution_then_retire "$id" "$occurrence" "answered (repaired)"
    printf 'repaired: %s\n' "$id"
    return 0
  fi

  if [ "$hold_kind" = captain ]; then
    # Actively the captain's item (a date-expired hold keeps its annotations
    # and stays answerable). A matching record means an interrupted close to
    # finish; a different digest is a NEW answer on a re-held task and gets
    # its own record on top. Either way the close mode is the caller's flag,
    # checked against an interrupted close's recorded mode so a retry cannot
    # silently flip a release into a close.
    # A delivery that names the next occurrence is a new call answered with
    # the same words as the last one (a recurring choice), not that close
    # interrupted, so it takes its own record below; so is a row held again
    # since that record, where a late delivery for the earlier call is
    # refused as moved on rather than closing the new one.
    if body_has_resolution_record "$body" \
      && [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ] \
      && [ "${FM_CAPTAIN_HOLD_EXPECT_OCCURRENCE:-}" != "$occurrence" ] \
      && ! record_settles_earlier_mate_call "$body" \
      && ! held_again_since_record "$body"; then
      expect_occurrence "$id" $((occurrence - 1))
      recorded_mode=$(recorded_resolution_mode "$body" || true)
      case "$recorded_mode" in
        released) [ "$release" = 1 ] || fail "task $id records this answer as a release; retry with --release" ;;
        answered|routed) [ "$release" = 0 ] || fail "task $id records this answer as a close; retry without --release" ;;
        *) fail "task $id records this resolution with mode ${recorded_mode:-unknown}; it is not a captain-answer replay" ;;
      esac
      if ! close_answered "$id" "$release"; then
        fail "could not close answered captain-held task $id"
      fi
      remove_interrupted_answer_stamp "$id"
      publish_parent_resolution_then_retire "$id" $((occurrence - 1)) "$outcome"
      printf '%s: %s\n' "$outcome" "$id"
      return 0
    fi
    # A mirror whose bound call already has a record (its close interrupted)
    # takes no second answer: only the same words finish that close.
    if [ -n "$(mate_call_binding "$(decode_shown_value "$body" || true)")" ] \
      && body_has_resolution_record "$body" && ! record_settles_earlier_mate_call "$body"; then
      fail "captain-held task $id records a different captain decision"
    fi
    expect_occurrence "$id" "$occurrence"
    write_resolution_record "$id" "$outcome" "$body"
    if ! close_answered "$id" "$release"; then
      fail "could not close answered captain-held task $id"
    fi
    remove_interrupted_answer_stamp "$id"
    task_show "$id" || fail "task $id disappeared after closing"
    show=$TASK_SHOW_OUTPUT
    body_has_resolution_record "$(show_field "$show" body)" \
      || fail "captain-held task $id did not retain its durable resolution record"
    publish_parent_resolution_then_retire "$id" "$occurrence" "$outcome"
    printf '%s: %s\n' "$outcome" "$id"
    return 0
  fi

  # Not held and not closed: only an already-recorded release replays cleanly.
  if body_has_resolution_record "$body"; then
    recorded_mode=$(recorded_resolution_mode "$body" || true)
    [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ] \
      || fail "task $id records a different captain decision with mode ${recorded_mode:-unknown}"
    # On Fleet Tasks his answer to a forwarding mirror lands before the row
    # goes back on the handoff's hold; the same words finish a cut-short one.
    if [ "$recorded_mode" = answered ] && [ "$release" = 0 ] \
      && forwarding_repark_unfinished "$hold_kind" "$body" \
      && fleet_tasks_home && mate=$(forwarding_mirror_mate "$id"); then
      expect_occurrence "$id" $((occurrence - 1))
      rehold_forwarding_row "$id" "$mate" || fail "could not put forwarding row $id back on its handoff hold"
      remove_interrupted_answer_stamp "$id"
      publish_parent_resolution_then_retire "$id" $((occurrence - 1)) answered
      printf 'answered: %s\n' "$id"
      return 0
    fi
    [ "$recorded_mode" = released ] && [ "$release" = 1 ] \
      || fail "task $id records this answer with mode ${recorded_mode:-unknown}; replay requires matching --release"
    expect_occurrence "$id" $((occurrence - 1))
    remove_interrupted_answer_stamp "$id"
    # The unhold may have landed before an interrupted owner write.
    write_owner "$id" fleet || fail "task $id is released, but its owner could not be handed back to the fleet; repeat the answer"
    publish_parent_resolution_then_retire "$id" $((occurrence - 1)) released
    printf 'released: %s\n' "$id"
    return 0
  fi
  fail "task $id is not held for the captain; hold it first or name the right task"
}

# Set or replace the choices on a call already held for the captain. The
# re-hold goes through `hold` with FM_CAPTAIN_HOLD_EXPECT_REASON and
# FM_CAPTAIN_HOLD_EXPECT_UNTIL set to the reason and back-on date read here, so
# it keeps every guard there and refuses, under that path's own lock, a row
# answered, released, closed, re-held or deferred since this read.
command_choices() {
  local id=${1:-} show reason hold_until options_given=0 ask_given=0 recommend_given=0 options='' label
  local -a pass=() keep=() labels=()
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --options|--recommend|--ask)
        [ "$1" != --options ] || { options_given=1; options=${2:-}; }
        [ "$1" != --recommend ] || recommend_given=1
        [ "$1" != --ask ] || ask_given=1
        pass+=("$1" "${2:-}")
        shift
        ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  [ "$options_given" = 1 ] || [ "$ask_given" = 1 ] || fail "choices requires --options, or --ask alone"
  require_tasks_axi
  task_show_or_fail "$id" "no task $id"
  [ "$(show_field "$show" state)" != "done" ] || fail "task $id is already closed"
  [ "$(show_field_value "$show" hold_kind)" = captain ] && [ "$(show_field_value "$show" held)" = yes ] \
    || fail "task $id is not held for the captain"
  reason=$(fm_hold_reason_decode "$(show_field_value "$show" hold_reason)")
  parse_hold_kind_prefix "$reason" \
    || fail "task $id carries no hold kind; re-hold it with --kind and the choices"
  hold_until=$(show_field_value "$show" hold_until)
  [ "$hold_until" != - ] || hold_until=''
  keep=(--kind "$HOLD_DECISION_KIND")
  [ -z "$hold_until" ] || keep+=(--until "$hold_until")
  # An --ask the caller leaves out keeps the recorded one, and a retired
  # default that is still one of the options stands in for a --recommend left
  # out; with no options it stays in the reason, as `defer` keeps it.
  [ "$ask_given" = 1 ] || [ -z "$HOLD_ASK" ] || pass+=(--ask "$HOLD_ASK")
  # An --ask alone replaces only the question, so recorded choices stay.
  if [ "$options_given" = 0 ] && [ -n "$HOLD_OPTIONS" ]; then
    [ "$recommend_given" = 0 ] || fail "--recommend requires --options"
    pass+=(--options "$HOLD_OPTIONS" --recommend "$HOLD_RECOMMENDED")
  elif [ "$recommend_given" = 0 ] && [ -n "$HOLD_DEFAULT_OPTION" ] && [ "$options_given" = 1 ]; then
    IFS='|' read -r -a labels <<< "$options"
    for label in "${labels[@]}"; do
      [ "$(trim_text "$label")" != "$HOLD_DEFAULT_OPTION" ] || { pass+=(--recommend "$HOLD_DEFAULT_OPTION"); break; }
    done
  elif [ "$options_given" = 0 ]; then
    carry_retired_default
  fi
  FM_CAPTAIN_HOLD_EXPECT_REASON=$reason FM_CAPTAIN_HOLD_EXPECT_UNTIL=$hold_until \
    "$0" hold "$id" --reason "$HOLD_REASON_REST" "${keep[@]}" "${pass[@]}"
}

# The deferral record in a decoded body (see `defer` in the header). With
# DEFERRAL_PART=body it prints the body without any `Captain deferred:` block,
# `Captain deferrals replaced:` line or canonical (last) owner line, which the
# writer puts back last; with DEFERRAL_PART=kept it removes only that line and
# the owner line, keeping every block; with DEFERRAL_PART=replaced it prints
# the replaced-deferral entries those carried, one per line, oldest first. A
# block's words end where their text matches the block's decision digest; a
# block whose words were edited since ends at its first blank or row-field line.
deferral_record() {  # <decoded-body>
  printf '%s' "$1" | DEFERRAL_PART=${DEFERRAL_PART:-body} perl -e '
    use strict; use warnings; use Digest::SHA qw(sha256_hex);
    local $/; my $body = <STDIN>; $body = "" unless defined $body;
    my @l = split /\n/, $body, -1;
    my (@keep, @replaced);
    my $owner;
    for my $k (0 .. $#l) { $owner = $k if $l[$k] =~ /^\s*Owner:\s*(arjun|fleet)\s*$/; }
    # A removal leaves at most one blank line where it was.
    my $removed = 0;
    my $i = 0;
    while ($i <= $#l) {
      if (defined $owner && $i == $owner) { $removed = 1; $i++; next; }
      if ($l[$i] =~ /^Captain deferrals replaced: (.*)$/) {
        push @replaced, grep { length } split /; /, $1;
        $removed = 1;
        $i++;
        next;
      }
      if ($ENV{DEFERRAL_PART} ne "kept" && $l[$i] =~ /^Captain deferred: \S+$/ && $i < $#l
        && $l[$i + 1] =~ /^Captain deferral: until (\d{4}-\d{2}-\d{2}) \| decision digest: ([0-9a-f]{64})$/) {
        my ($until, $digest) = ($1, $2);
        my $end;
        for my $j ($i + 2 .. $#l) {
          if (sha256_hex(join("\n", @l[$i + 2 .. $j])) eq $digest) { $end = $j; last; }
        }
        unless (defined $end) {
          $end = $i + 1;
          while ($end < $#l && $l[$end + 1] !~ /^\s*$/ && $l[$end + 1] !~ /^\s*(Owner|Due|Batch):/
            && $l[$end + 1] !~ /^Captain deferr/) { $end++; }
        }
        push @replaced, "until $until #" . substr($digest, 0, 16);
        $removed = 1;
        $i = $end + 1;
        next;
      }
      if ($l[$i] =~ /^\s*$/) {
        push @keep, $l[$i] unless $removed && @keep && $keep[-1] =~ /^\s*$/;
      } else {
        push @keep, $l[$i];
        $removed = 0;
      }
      $i++;
    }
    if ($ENV{DEFERRAL_PART} eq "replaced") {
      print "$_\n" for @replaced;
    } else {
      pop @keep while @keep && $keep[-1] =~ /^\s*$/;
      print join("\n", @keep);
    }
  '
}

# The row body after a deferral: <content> (a deferral_record output), then
# <block> when given, the replaced-deferral line, the row's Due:, Batch: and
# Asked: lines, and the owner line, in that order. The row fields follow the
# captain's verbatim words so a field-looking line inside them never reads as
# the row's own (bin/fm-backlog-row-lib.sh readers take the last line); a field
# the row lacks is written `-` when his words hold a line of its shape.
deferral_body() {  # <content> <block-or-empty> <replaced-entries> <owner-or-empty>
  local body=$1 block=$2 replaced=$3 owner=$4 due batch asked fields='' field
  due=$(fm_backlog_row_field_of_body due "$body")
  batch=$(fm_backlog_row_field_of_body batch "$body")
  asked=$(fm_backlog_row_field_of_body asked "$body")
  for field in due batch asked; do
    if printf '%s\n' "$body" | grep -Eq "$(fm_backlog_row_field_pattern "$field")"; then
      body=$(fm_backlog_row_field_body_without "$field" "$body")
    fi
    # A field the row lacks is written `-` while any line of its shape stays.
    if printf '%s\n%s\n' "$body" "$block" | grep -Eq "$(fm_backlog_row_field_pattern "$field")"; then
      case "$field" in due) due=${due:--} ;; batch) batch=${batch:--} ;; asked) asked=${asked:--} ;; esac
    fi
  done
  body=$(fm_backlog_row_trim_trailing_blank "$body")
  [ -z "$block" ] || body="${body:+$body$'\n\n'}$block"
  [ -z "$replaced" ] || body="${body:+$body$'\n\n'}Captain deferrals replaced: $(printf '%s\n' "$replaced" | paste -sd ';' - | sed 's/;/; /g')"
  [ -z "$due" ] || fields="Due: $due"
  [ -z "$batch" ] || fields="${fields:+$fields$'\n'}Batch: $batch"
  [ -z "$asked" ] || fields="${fields:+$fields$'\n'}Asked: $asked"
  [ -z "$fields" ] || body="${body:+$body$'\n\n'}$fields"
  # The owner line stays last (bin/fm-backlog-owner-lib.sh); it is appended
  # rather than rewritten, so an owner-looking line in the words stays put.
  [ -z "$owner" ] || body="${body:+$body$'\n\n'}$FM_BACKLOG_OWNER_PREFIX$owner"
  printf '%s\n' "$body"
}

# Move a call's current deferral record, when it is the one for <until>, to
# its `Captain deferrals replaced:` line, as a newer deferral would, so a
# replay of it is a no-op (`defer` in the header). Sets show.
retire_current_deferral() {  # <task-id> <until>
  local id=$1 decoded latest tmp
  task_show_or_fail "$id" "task $id disappeared while retiring its deferral record"
  decoded=$(decode_shown_value "$(show_field "$show" body)") || return 1
  latest=$(printf '%s\n' "$decoded" | grep '^Captain deferral: until ' | tail -1)
  case "$latest" in "Captain deferral: until $2 | "*) ;; *) return 0 ;; esac
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-retire.XXXXXX") || return 1
  if ! deferral_body "$(deferral_record "$decoded")" '' "$(DEFERRAL_PART=replaced deferral_record "$decoded")" \
    "$(fm_backlog_owner_of_body "$decoded")" > "$tmp" \
    || ! tasks_axi update "$id" --body-file "$tmp" --archive-body >/dev/null; then
    rm -f -- "$tmp"
    return 1
  fi
  rm -f -- "$tmp"
}

command_defer() {
  local id=${1:-} until='' decision_file='' show decoded hold_kind hold_until reason
  local earliest stamp marker latest tmp kind_flag='' stamp_epoch new_reason='' replaced content block words_file
  local missed_by='' due left=''
  local -a choice_flags=()
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --until) shift; until=${1:-} ;;
      --decision-file) shift; decision_file=${1:-} ;;
      --reason) shift; new_reason=${1:-}; [ -n "$new_reason" ] || fail "--reason must not be empty" ;;
      --missed-by) shift; missed_by=${1:-}; fm_backlog_date_valid "$missed_by" || fail "--missed-by must be a YYYY-MM-DD date: $missed_by" ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  case "$until" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) : ;;
    *) fail "--until must be a YYYY-MM-DD date: $until" ;;
  esac
  [ -n "$decision_file" ] || fail "--decision-file is required; a deferral records the captain's words"
  load_captain_words "$decision_file"
  stamp=${FM_CAPTAIN_HOLD_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
  stamp_epoch=$(fm_utc_iso_to_epoch "$stamp") || fail "cannot read the current time: $stamp"
  earliest=$(epoch_to_utc_iso $((stamp_epoch - 86400)))
  earliest=${earliest%%T*}
  marker="Captain deferral: until $until | decision digest: $DECISION_DIGEST"

  # Decide under the task lock whether this deferral is new, already applied,
  # or superseded by a newer one; only a new one checks its date.
  [ -z "$missed_by" ] || export FM_CAPTAIN_HOLD_LOCK_WAIT=${FM_CAPTAIN_HOLD_LOCK_WAIT:-20}
  acquire_task_control_lock "$id"
  require_tasks_axi
  task_show_or_fail "$id" "task $id is absent from this home's configured backlog (data directory $DATA)"
  [ "$(show_field "$show" state)" != "done" ] || fail "task $id is already closed"
  hold_kind=$(show_field_value "$show" hold_kind)
  hold_until=$(show_field_value "$show" hold_until)
  [ "$hold_kind" = captain ] || fail "task $id is not held for the captain"
  expect_mate_call "$id" "$(show_field "$show" body)"
  decoded=$(decode_shown_value "$(show_field "$show" body)") \
    || fail "could not decode the existing body for $id"
  if [ -n "$missed_by" ]; then
    due=$(row_tag_or_due "$id" due "$decoded") || fail "could not read the due date of $id"
    [ -z "$hold_until" ] || [[ "$hold_until" < "$missed_by" ]] || left="back on $hold_until"
    [ -z "$due" ] || [[ ! "$due" < "$until" ]] || left="due $due"
    if [ -n "$left" ]; then
      printf 'left: %s (%s)\n' "$id" "$left"
      return 0
    fi
    # The re-hold below takes its own lock, and refuses a date set in between.
    export FM_CAPTAIN_HOLD_EXPECT_UNTIL="$hold_until"
  fi
  latest=$(printf '%s\n' "$decoded" | grep '^Captain deferral: until ' | tail -1)
  replaced=$(DEFERRAL_PART=replaced deferral_record "$decoded")
  if [ "$latest" != "$marker" ] && printf '%s\n' "$replaced" | grep -Fxq "until $until #${DECISION_DIGEST:0:16}"; then
    # A newer deferral replaced this one, so a replay never rolls the date back.
    printf 'deferred: %s until %s\n' "$id" "$until"
    return 0
  fi
  case "$decoded" in
    *"$marker"*)
      # Recorded before: a no-op when it is applied or a newer deferral has
      # replaced it, so a replayed older answer never rolls the date back.
      if [ "$latest" != "$marker" ] || [ "$hold_until" = "$until" ]; then
        printf 'deferred: %s until %s\n' "$id" "$until"
        return 0
      fi
      ;;
    *)
      [[ ! "$until" < "$earliest" ]] \
        || fail "the deferral date $until has already passed (earliest accepted: $earliest)"
      ;;
  esac
  reason=$(fm_hold_reason_decode "$(show_field_value "$show" hold_reason)")
  if parse_hold_kind_prefix "$reason"; then
    kind_flag=$HOLD_DECISION_KIND
    carry_retired_default
    reason=$HOLD_REASON_REST
    # The call keeps its choices.
    [ -z "$HOLD_OPTIONS" ] || choice_flags+=(--options "$HOLD_OPTIONS" --recommend "$HOLD_RECOMMENDED")
    [ -z "$HOLD_ASK" ] || choice_flags+=(--ask "$HOLD_ASK")
  fi
  [ -z "$new_reason" ] || reason=$new_reason
  [ -n "$reason" ] || reason="captain decision pending"
  release_task_control_lock

  # Re-hold first, through the owner that takes its own lock, and record the
  # captain's words only once the hold stands, so a call closed in between is
  # never left carrying a deferral it did not get. On a Fleet Tasks home the
  # re-hold is his deferral, relayed with these words (fleet_tasks_answer).
  words_file=''
  drop_words_file() { [ -z "$words_file" ] || rm -f -- "$words_file"; }
  if fleet_tasks_home; then
    words_file=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-words.XXXXXX") \
      || fail "cannot stage the captain's words for $id"
    printf '%s\n' "$DECISION_TEXT" > "$words_file" || { drop_words_file; fail "cannot stage the captain's words for $id"; }
  fi
  if [ -n "$kind_flag" ]; then
    FM_CAPTAIN_HOLD_WORDS_FILE=$words_file "$0" hold "$id" --reason "$reason" --kind "$kind_flag" --until "$until" \
      ${choice_flags[@]+"${choice_flags[@]}"} >/dev/null \
      || { drop_words_file; fail "could not re-hold $id until $until"; }
  else
    FM_CAPTAIN_HOLD_WORDS_FILE=$words_file "$0" hold "$id" --reason "$reason" --until "$until" >/dev/null \
      || { drop_words_file; fail "could not re-hold $id until $until"; }
  fi
  drop_words_file
  # The new date stands now, so its record is worth any wait.
  unset FM_CAPTAIN_HOLD_LOCK_WAIT
  acquire_task_control_lock "$id"
  task_show_or_fail "$id" "task $id disappeared while deferring it"
  [ "$(show_field "$show" state)" != "done" ] || fail "task $id was closed while it was being deferred"
  decoded=$(decode_shown_value "$(show_field "$show" body)") \
    || fail "could not decode the existing body for $id"
  latest=$(printf '%s\n' "$decoded" | grep '^Captain deferral: until ' | tail -1)
  replaced=$(DEFERRAL_PART=replaced deferral_record "$decoded")
  case "$latest" in
    "$marker") : ;;
    *)
      if [ "$(show_field_value "$show" hold_until)" != "$until" ]; then
        # A concurrent deferral re-held the call after this one did, so its
        # date and words stand and this one is recorded as replaced.
        printf '%s\n' "$replaced" | grep -Fxq "until $until #${DECISION_DIGEST:0:16}" && {
          printf 'deferred: %s until %s\n' "$id" "$until"
          return 0
        }
        content=$(DEFERRAL_PART=kept deferral_record "$decoded")
        block=''
        # Only the replaced line's own entries, since the blocks stay.
        replaced=$(printf '%s\n' "$decoded" | sed -n 's/^Captain deferrals replaced: //p' | sed 's/; /\
/g'; printf '%s\n' "until $until #${DECISION_DIGEST:0:16}")
        replaced=$(printf '%s\n' "$replaced" | sed '/^$/d')
      else
        content=$(deferral_record "$decoded")
        block="Captain deferred: $stamp"$'\n'"$marker"$'\n'"$DECISION_TEXT"
      fi
      tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-defer.XXXXXX") \
        || fail "cannot stage the deferral for $id"
      if ! deferral_body "$content" "$block" "$replaced" "$(fm_backlog_owner_of_body "$decoded")" > "$tmp"; then
        rm -f -- "$tmp"
        fail "cannot stage the deferral for $id"
      fi
      if ! tasks_axi update "$id" --body-file "$tmp" --archive-body >/dev/null; then
        rm -f -- "$tmp"
        fail "could not record the deferral on $id"
      fi
      rm -f -- "$tmp"
      ;;
  esac
  printf 'deferred: %s until %s\n' "$id" "$until"
}

# Print the ids of every open captain call whose body carries `Batch: <tag>`,
# one per line; a row whose body cannot be read prints `!<id>`. With `column`,
# a Fleet Tasks row's batch_tag column names its tag before its body does; with
# ids after it, only those rows are read.
batch_member_ids() {  # <tag> [column [<task-id>...]]
  local tag=$1 column=${2:-} listing ids id body member only=''
  [ "$#" -le 2 ] || only=$(printf '%s\n' "${@:3}")
  listing=$(tasks_axi list --fields hold_kind --limit 100000) || fail "could not list this home's backlog"
  ids=$(printf '%s\n' "$listing" | awk -F, '
    /^  [A-Za-z0-9._-]+,/ {
      id = $1
      sub(/^ +/, "", id)
      if ($2 != "done" && $NF == "captain") print id
    }
  ')
  for id in $ids; do
    [ -z "$only" ] || printf '%s\n' "$only" | grep -Fxq -- "$id" || continue
    task_show_or_fail "$id" "task $id disappeared while reading its batch"
    if ! body=$(decode_shown_value "$(show_field "$show" body)"); then
      printf '!%s\n' "$id"
      continue
    fi
    if [ -z "$column" ]; then
      member=$(fm_backlog_row_field_of_body batch "$body")
    elif ! member=$(row_tag_or_due "$id" batch "$body"); then
      printf '!%s\n' "$id"
      continue
    fi
    [ "$member" = "$tag" ] || continue
    printf '%s\n' "$id"
  done
}

# `defer-batch` (see the header).
command_defer_batch() {
  local tag=${1:-} members id deferred=0 failed=0 left=0 out
  local -a pass=() only=()
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  fm_backlog_batch_valid "$tag" || fail "$FM_BACKLOG_BATCH_RULE: $tag"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --until|--decision-file|--reason|--missed-by)
        [ "$#" -ge 2 ] && [ -n "$2" ] || fail "$1 needs a value"
        [ "$1" != --until ] || fm_backlog_date_valid "$2" || fail "--until must be a YYYY-MM-DD date: $2"
        [ "$1" != --decision-file ] || load_captain_words "$2"
        pass+=("$1" "$2")
        shift
        ;;
      --only)
        validate_slug task-id "${2:-}"
        only+=("$2")
        shift
        ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  [ -n "$DECISION_DIGEST" ] || fail "--decision-file is required; a deferral records the captain's words"
  printf '%s\n' "${pass[@]}" | grep -Fxq -- --until || fail "--until is required"
  require_tasks_axi
  members=$(batch_member_ids "$tag" column ${only[@]+"${only[@]}"})
  for id in $members; do
    case "$id" in
      '!'*) failed=$((failed + 1)); printf 'failed: %s (could not read its body)\n' "${id#!}"; continue ;;
    esac
    if out=$("$0" defer "$id" ${pass[@]+"${pass[@]}"} 2>&1); then
      case "$out" in "left: "*) left=$((left + 1)) ;; *) deferred=$((deferred + 1)) ;; esac
      printf '%s\n' "$out"
    else
      failed=$((failed + 1))
      printf 'failed: %s (%s)\n' "$id" "$(printf '%s' "$out" | tr '\n' ' ')"
    fi
  done
  printf 'defer-batch: %s deferred=%s failed=%s\n' "$tag" "$deferred" "$failed"
  [ $((deferred + failed + left)) -gt 0 ] || fail "no open captain call carries batch $tag"
  [ "$failed" = 0 ]
}

# `answer-batch` (see the header).
command_answer_batch() {
  local tag=${1:-} decision_file='' mode='' members id answered=0 left=0 failed=0 out reason pick member_file
  local -a pass=()
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  fm_backlog_batch_valid "$tag" || fail "$FM_BACKLOG_BATCH_RULE: $tag"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --decision-file)
        [ "$#" -ge 2 ] && [ -n "$2" ] || fail "$1 needs a value"
        decision_file=$2
        shift
        ;;
      --release|--recommended)
        [ -z "$mode" ] || [ "$mode" = "$1" ] || fail "--release and --recommended do not combine"
        mode=$1
        ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  load_captain_words "$decision_file"
  if [ "$mode" = --release ]; then
    release_attended || fail "batch $tag stays held: $RELEASE_AWAY_REASON"
    pass=(--release)
  fi
  require_tasks_axi
  members=$(batch_member_ids "$tag")
  for id in $members; do
    case "$id" in
      '!'*) failed=$((failed + 1)); printf 'failed: %s (could not read its body)\n' "${id#!}"; continue ;;
    esac
    member_file=$decision_file
    if [ "$mode" = --recommended ]; then
      task_show_or_fail "$id" "task $id disappeared while reading its choices"
      reason=$(fm_hold_reason_decode "$(show_field_value "$show" hold_reason)")
      pick=''
      if parse_hold_kind_prefix "$reason"; then
        pick=$HOLD_RECOMMENDED
      fi
      if [ -z "$pick" ]; then
        left=$((left + 1))
        printf 'left: %s (no recommended choice)\n' "$id"
        continue
      fi
      member_file=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-batch.XXXXXX") \
        || fail "cannot stage the decision for $id"
      if ! printf '%s\nChoice picked: %s\n' "$DECISION_TEXT" "$pick" > "$member_file"; then
        rm -f -- "$member_file"
        fail "cannot stage the decision for $id"
      fi
    fi
    if out=$(FM_CAPTAIN_HOLD_PICK=${pick:-} "$0" answer "$id" --decision-file "$member_file" ${pass[@]+"${pass[@]}"} 2>&1); then
      answered=$((answered + 1))
      printf '%s\n' "$out"
    else
      failed=$((failed + 1))
      printf 'failed: %s (%s)\n' "$id" "$(printf '%s' "$out" | tr '\n' ' ')"
    fi
    [ "$member_file" = "$decision_file" ] || rm -f -- "$member_file"
  done
  printf 'answer-batch: %s answered=%s left=%s failed=%s\n' "$tag" "$answered" "$left" "$failed"
  [ $((answered + left + failed)) -gt 0 ] || fail "no open captain call carries batch $tag"
  [ "$failed" = 0 ]
}

# --- the one keyed-answer intake, and the source bindings that feed it --------

BINDING_DIR="$STATE/decision-bindings"
BINDING_SCHEMA=fm-decision-binding.v1

validate_source_id() {  # <source-id>
  validate_slug source-id "$1"
  [ "${#1}" -le 64 ] || fail "source-id must be at most 64 characters: $1"
}

binding_path() { printf '%s/%s.origin\n' "$BINDING_DIR" "$1"; }

# The stored binding value, or empty when the source is unbound. An unreadable
# or wrong-schema record is a hard error rather than a silent "unbound":
# feeding nothing is the safe direction only when it is a deliberate choice,
# never when it is a corrupted record.
read_binding() {  # <source-id>
  local path origin schema
  path=$(binding_path "$1")
  [ -e "$path" ] || return 0
  [ -f "$path" ] && [ ! -L "$path" ] || fail "decision binding is unsafe: $path"
  schema=$(sed -n 's/^schema=//p' "$path" | head -1)
  [ "$schema" = "$BINDING_SCHEMA" ] || fail "decision binding has an incompatible schema: $path"
  origin=$(sed -n 's/^origin=//p' "$path" | head -1)
  if [ "$origin" != "$BINDING_ANY" ]; then
    case "$origin" in
      ''|*[!A-Za-z0-9._-]*) fail "decision binding has an invalid origin id: $path" ;;
    esac
  fi
  printf '%s\n' "$origin"
}

command_bind() {
  local source=${1:-} origin=${2:-} dest tmp
  [ "$#" -ge 1 ] && [ "$#" -le 2 ] || { usage >&2; exit 2; }
  validate_source_id "$source"
  if [ -z "$origin" ] || [ "$origin" = --any-origin ]; then
    origin=$BINDING_ANY
  else
    validate_slug legacy-origin "$origin"
  fi
  (umask 077; mkdir -p "$BINDING_DIR") || fail "cannot create $BINDING_DIR"
  [ -d "$BINDING_DIR" ] && [ ! -L "$BINDING_DIR" ] || fail "decision binding dir is unsafe: $BINDING_DIR"
  dest=$(binding_path "$source")
  tmp=$(umask 077; mktemp "$BINDING_DIR/.origin.XXXXXX") || fail "cannot stage the decision binding"
  if ! { printf 'schema=%s\norigin=%s\n' "$BINDING_SCHEMA" "$origin" > "$tmp" \
    && chmod 0600 "$tmp" && mv -f -- "$tmp" "$dest"; }; then
    rm -f -- "$tmp"
    fail "cannot record the decision binding for $source"
  fi
  printf 'bound: %s -> %s\n' "$source" "$origin"
}

command_unbind() {
  local source=${1:-}
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  validate_source_id "$source"
  rm -f -- "$(binding_path "$source")"
  printf 'unbound: %s\n' "$source"
}

command_binding() {
  local source=${1:-} origin
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  validate_source_id "$source"
  origin=$(read_binding "$source") || exit 1
  [ -n "$origin" ] || return 1
  printf '%s\n' "$origin"
}

# The durable captain decision one keyed answer records. Pure function of its
# inputs, so the same answer delivered twice is idempotent rather than a
# conflicting decision.
keyed_decision_text() {  # <source> <task-id> <answer> <label> [<picked-choice>]
  printf 'Captain answered this call through %s.\n' "$1"
  printf 'Task: %s\n' "$2"
  printf 'Answer: %s\n' "$3"
  [ -z "$4" ] || printf 'Answer as shown to the captain: %s\n' "$4"
  [ -z "${5:-}" ] || printf 'Choice picked: %s\n' "$5"
}

# The recorded choice an answer picks, matched by label ignoring case and
# surrounding space, or nothing when the reason records no such choice.
picked_choice() {  # <decoded-reason> <answer>
  local wanted label
  local -a labels=()
  parse_hold_kind_prefix "$1" || return 0
  [ -n "$HOLD_OPTIONS" ] || return 0
  wanted=$(lowercase "$(trim_text "$2")")
  IFS='|' read -r -a labels <<< "$HOLD_OPTIONS"
  for label in "${labels[@]}"; do
    if [ "$(lowercase "$label")" = "$wanted" ]; then
      printf '%s' "$label"
      return 0
    fi
  done
}

legacy_keyed_decision_text() {  # <source> <key> <answer> <label>
  printf 'Captain answered this decision through %s.\n' "$1"
  printf 'Decision key: %s\n' "$2"
  printf 'Answer: %s\n' "$3"
  [ -z "$4" ] || printf 'Answer as shown to the captain: %s\n' "$4"
}

sanitize_field() {  # <text>
  printf '%s' "$1" | tr '\n\r\t' '   ' | LC_ALL=C tr -d '\000-\037\177' | cut -c1-512
}

sanitize_reconcile_provenance() {
  printf '%s' "$1" | tr '\n\r\t' '   ' | LC_ALL=C tr -d '\000-\037\177' | cut -c1-1024
}

command_answers() {
  local origin='' source='' row rest key answer label mode id show state hold_kind body digest legacy_digest legacy_key
  local recorded_digest recorded_mode occurrence tmp err closed=0 skipped=0 reason release_flag tab=$'\t'
  local resolve_rc defer_until deferred=0 picked replay_digest recorded_pick call
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --source) shift; source=${1:-} ;;
      --any-origin) origin=$BINDING_ANY ;;
      --*) usage >&2; exit 2 ;;
      *)
        [ -z "$origin" ] || { usage >&2; exit 2; }
        origin=$1
        ;;
    esac
    shift
  done
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    validate_slug legacy-origin "$origin"
  fi
  [ -n "$source" ] || fail "--source provenance is required so the durable decision records where the answer came from"
  source=$(sanitize_field "$source")
  require_tasks_axi
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-keyed-decision.XXXXXX") || fail "cannot stage the captain decision"
  err=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-keyed-decision-err.XXXXXX") \
    || { rm -f -- "$tmp"; fail "cannot stage the captain decision diagnostics"; }
  while IFS= read -r row; do
    key=${row%%"$tab"*}
    rest=''
    case "$row" in *"$tab"*) rest=${row#*"$tab"} ;; esac
    answer=${rest%%"$tab"*}
    case "$rest" in *"$tab"*) rest=${rest#*"$tab"} ;; *) rest='' ;; esac
    label=${rest%%"$tab"*}
    case "$rest" in *"$tab"*) mode=${rest#*"$tab"} ;; *) mode='' ;; esac
    [ -n "${key:-}" ] || continue
    case "$key" in *[!A-Za-z0-9._-]*) continue ;; esac
    [ "${#key}" -le 128 ] || continue
    answer=$(sanitize_field "${answer:-}")
    [ -n "$answer" ] || continue
    label=$(sanitize_field "${label:-}")
    if [ -f "$CONFIG/hold-answer-words" ]; then
      ! is_blank "$label" || label=''
      if [ -z "$label" ] && is_option_selection "$answer"; then
        printf 'skipped: %s (option %s requires its displayed meaning)\n' "$key" "$answer"
        skipped=$((skipped + 1))
        continue
      fi
    fi
    if [ "$answer" = "$RECONCILE_VALUE" ]; then
      printf 'refused: %s (reconcile requests require a bound captured source)\n' "$key"
      skipped=$((skipped + 1))
      continue
    fi
    release_flag=''
    defer_until=''
    # A trailing `call=<key>` token names the secondmate call the answer was
    # given to (a mirror row, as the channel showed it); the rest is the close.
    call=''
    case "${mode:-}" in
      call=*|*" call="*)
        call=${mode##*call=}
        mode=${mode%call=*}
        mode=${mode% }
        # A malformed call is an unknown mode, so it is skipped below.
        case "$call" in captain-hold-*[0-9]) ;; *) mode="$mode call=$call" ;; esac
        case "$call" in *[!A-Za-z0-9._-]*) mode="$mode call=$call" ;; esac
        ;;
    esac
    case "${mode:-}" in
      ''|done) : ;;
      release) release_flag=--release ;;
      until=[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) defer_until=${mode#until=} ;;
      *)
        printf 'skipped: %s (unknown close mode %s)\n' "$key" "$(sanitize_field "$mode")"
        skipped=$((skipped + 1))
        continue
        ;;
    esac
    if [ "$release_flag" = --release ] && ! release_attended; then
      printf 'refused: %s (%s)\n' "$key" "$RELEASE_AWAY_REASON"
      skipped=$((skipped + 1))
      continue
    fi
    if [ "$answer" = later ] && [ -z "$defer_until" ]; then
      printf 'refused: %s (a later answer defers the call and needs a date; record it with defer --until)\n' "$key"
      skipped=$((skipped + 1))
      continue
    fi
    resolve_rc=0
    id=$(resolve_entry "$origin" "$key" 2>"$err") || resolve_rc=$?
    id=${id%% *}
    if [ "$resolve_rc" = 2 ]; then
      reason=$(tr -d '\n' < "$err")
      printf 'skipped: %s (migrated-hold scan refused%s)\n' "$key" "${reason:+: $reason}"
      skipped=$((skipped + 1))
      continue
    fi
    if [ "$resolve_rc" -ne 0 ]; then
      # resolve_entry runs in a command substitution, so task_show's exit
      # cannot stop this loop; only its status crosses back. 124 means the
      # backend never answered, which is not the same as an unknown key and
      # must not be spent as a skip.
      [ "$resolve_rc" -ne 124 ] \
        || fail "the backlog backend exceeded its read bound resolving $key"
      printf 'skipped: %s (no captain-held task with that id)\n' "$key"
      skipped=$((skipped + 1))
      continue
    fi
    task_show "$id" || { printf 'skipped: %s (absent)\n' "$id"; skipped=$((skipped + 1)); continue; }
    show=$TASK_SHOW_OUTPUT
    if [ -n "$call" ] && ! mate_call_key_valid "$id" "$call"; then
      printf 'skipped: %s (call %s is not one of its calls)\n' "$id" "$call"
      skipped=$((skipped + 1))
      continue
    fi
    # An answer, or the label shown with it (a board option's value is a slug
    # and its label the choice), that names a recorded choice ignoring case is
    # recorded verbatim plus the choice it picked. A closed call keeps its
    # reason; a released one does not, so its replay is matched against the
    # pick its newest resolution recorded.
    reason=$(fm_hold_reason_decode "$(show_field_value "$show" hold_reason)")
    picked=$(picked_choice "$reason" "$answer")
    [ -n "$picked" ] || [ -z "$label" ] || picked=$(picked_choice "$reason" "$label")
    keyed_decision_text "$source" "$id" "$answer" "$label" "$picked" > "$tmp" \
      || fail "cannot stage the captain decision for $id"
    digest=$(sha256_text "$(cat "$tmp")")
    replay_digest=$digest
    if [ -z "$picked" ]; then
      recorded_pick=$(decode_shown_value "$(show_field "$show" body)" 2>/dev/null \
        | sed -n 's/^Choice picked: //p' | head -1)
      [ -z "$recorded_pick" ] \
        || replay_digest=$(sha256_text "$(keyed_decision_text "$source" "$id" "$answer" "$label" "$recorded_pick")")
    fi
    legacy_digest=''
    if [ "$id" != "$key" ]; then
      legacy_key=$key
    elif { [ -z "$origin" ] || [ "$origin" = "$BINDING_ANY" ]; } \
      && [ "${id#*-decision-}" != "$id" ]; then
      legacy_key=${id#*-decision-}
    else
      legacy_key=''
    fi
    if [ -n "$legacy_key" ]; then
      legacy_digest=$(sha256_text "$(legacy_keyed_decision_text "$source" "$legacy_key" "$answer" "$label")")
    fi
    state=$(show_field "$show" state)
    hold_kind=$(show_field_value "$show" hold_kind)
    body=$(show_field "$show" body)
    if [ -n "$defer_until" ]; then
      if [ "$state" = "done" ]; then
        printf 'skipped: %s (already closed)\n' "$id"
        skipped=$((skipped + 1))
      elif FM_CAPTAIN_HOLD_EXPECT_CALL=$call "$0" defer "$id" --until "$defer_until" --decision-file "$tmp" </dev/null >/dev/null 2>"$err"; then
        printf 'deferred: %s until %s\n' "$id" "$defer_until"
        deferred=$((deferred + 1))
      else
        reason=$(tr -d '\n' < "$err" | sed 's/^fm-captain-hold: //')
        printf 'skipped: %s (%s)\n' "$id" "$reason"
        skipped=$((skipped + 1))
      fi
      continue
    fi
    recorded_digest=$(recorded_decision_digest "$body" || true)
    recorded_mode=$(recorded_resolution_mode "$body" || true)
    # A replay given to a mirror's call matches only the record of that call.
    if body_has_resolution_record "$body" \
      && { [ -z "$call" ] || [ "$(recorded_mate_key "$body")" = "$call" ]; } \
      && { [ "$recorded_digest" = "$digest" ] || [ "$recorded_digest" = "$replay_digest" ] \
        || { case "$body" in *"Resolution recorded by fm-decision-hold."*) true ;; *) false ;; esac \
          && [ -n "$legacy_digest" ] && [ "$recorded_digest" = "$legacy_digest" ]; }; }; then
      if { [ -z "$release_flag" ] && [ "$state" = "done" ] \
          && closed_answer_replay_mode_compatible "$recorded_mode" "$body"; } \
        || { [ "$release_flag" = --release ] && [ "$state" != "done" ] \
          && [ "$hold_kind" != captain ] && [ "$recorded_mode" = released ]; }; then
        occurrence=$(resolution_record_count "$body")
        case "$recorded_mode" in
          repaired) publish_parent_resolution_then_retire "$id" "$occurrence" "answered (repaired)" ;;
          released) publish_parent_resolution_then_retire "$id" "$occurrence" released ;;
          *) publish_parent_resolution_then_retire "$id" "$occurrence" answered ;;
        esac
        printf 'closed: %s\n' "$id"
        closed=$((closed + 1))
        continue
      fi
      # On Fleet Tasks his answer to a forwarding mirror lands before the row
      # goes back on the handoff's hold; a replay finishes a cut-short one
      # through `answer`, with the very words recorded.
      if [ -z "$release_flag" ] && [ "$state" != "done" ] && forwarding_repark_unfinished "$hold_kind" "$body" \
        && [ "$recorded_mode" = answered ] && { [ "$recorded_digest" = "$digest" ] || [ "$recorded_digest" = "$replay_digest" ]; } \
        && fleet_tasks_home && forwarding_mirror_mate "$id" >/dev/null; then
        [ "$recorded_digest" = "$digest" ] \
          || keyed_decision_text "$source" "$id" "$answer" "$label" "$recorded_pick" > "$tmp" \
          || fail "cannot stage the captain decision for $id"
        if FM_CAPTAIN_HOLD_EXPECT_CALL=$call "$0" answer "$id" --decision-file "$tmp" </dev/null >/dev/null 2>"$err"; then
          [ ! -s "$err" ] || cat "$err" >&2
          printf 'closed: %s\n' "$id"
          closed=$((closed + 1))
        else
          printf 'skipped: %s (%s)\n' "$id" "$(tr -d '\n' < "$err" | sed 's/^fm-captain-hold: //')"
          skipped=$((skipped + 1))
        fi
        continue
      fi
    fi
    if [ "$state" = "done" ]; then
      printf 'skipped: %s (already closed)\n' "$id"
      skipped=$((skipped + 1))
      continue
    fi
    if [ "$hold_kind" != captain ]; then
      printf 'skipped: %s (not held for the captain)\n' "$id"
      skipped=$((skipped + 1))
      continue
    fi
    # shellcheck disable=SC2086  # release_flag is empty or a single literal flag.
    if FM_CAPTAIN_HOLD_EXPECT_CALL=$call "$0" answer "$id" --decision-file "$tmp" $release_flag </dev/null >/dev/null 2>"$err"; then
      # A parent-channel delivery problem is reported on stderr by the answer
      # path even when the close succeeded; keep it visible.
      [ ! -s "$err" ] || cat "$err" >&2
      printf 'closed: %s\n' "$id"
      closed=$((closed + 1))
    else
      reason=$(tr -d '\n' < "$err" | sed 's/^fm-captain-hold: //')
      printf 'skipped: %s (%s)\n' "$id" "$reason"
      skipped=$((skipped + 1))
    fi
  done
  rm -f -- "$tmp" "$err"
  printf 'answers: closed=%s deferred=%s skipped=%s\n' "$closed" "$deferred" "$skipped"
  [ "$skipped" -eq 0 ]
}

# --- reconcile: verify latest state, then close with evidence or annotate ----
#
# The semantics are owned by docs/captain-hold-lifecycle.md; this section owns
# the durable record and the two terminal operations that retire it. Nothing
# here closes a captain call on the strength of a reconcile alone: `close`
# demands the evidence that made the call moot, and `note` leaves it open.

RECONCILE_DIR="$STATE/reconcile-requests"
RECONCILE_SCHEMA=fm-reconcile-request.v1
RECONCILE_VALUE=reconcile

reconcile_request_path() { printf '%s/%s.request\n' "$RECONCILE_DIR" "$1"; }

# Idempotent per task: a repeated reconcile keeps the one request and its
# original timestamp, so a re-delivered board answer never resets the clock on
# an obligation that is already open.
reconcile_request_record() {  # <task-id> <provenance>
  local id=$1 source=$2 path tmp
  path=$(reconcile_request_path "$id")
  [ ! -e "$path" ] || return 0
  (umask 077; mkdir -p "$RECONCILE_DIR") || return 1
  [ -d "$RECONCILE_DIR" ] && [ ! -L "$RECONCILE_DIR" ] || return 1
  tmp=$(umask 077; mktemp "$RECONCILE_DIR/.request.XXXXXX") || return 1
  if {
    printf 'schema=%s\n' "$RECONCILE_SCHEMA"
    printf 'task=%s\n' "$id"
    printf 'requested=%s\n' "${FM_CAPTAIN_HOLD_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
    printf 'source=%s\n' "$(sanitize_reconcile_provenance "$source")"
  } > "$tmp" && chmod 0600 "$tmp" && mv -f -- "$tmp" "$path"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

reconcile_request_read() {  # <task-id>; sets RECONCILE_REQUESTED/RECONCILE_SOURCE
  local id=$1 path schema task
  path=$(reconcile_request_path "$id")
  [ -f "$path" ] && [ ! -L "$path" ] || return 1
  schema=$(sed -n 's/^schema=//p' "$path" | head -1)
  [ "$schema" = "$RECONCILE_SCHEMA" ] || fail "reconcile request has an incompatible schema: $path"
  task=$(sed -n 's/^task=//p' "$path" | head -1)
  [ "$task" = "$id" ] || fail "reconcile request names a different task: $path"
  RECONCILE_REQUESTED=$(sed -n 's/^requested=//p' "$path" | head -1)
  RECONCILE_SOURCE=$(sed -n 's/^source=//p' "$path" | head -1)
}

reconcile_request_retire() {  # <task-id>
  rm -f -- "$(reconcile_request_path "$1")" \
    || fail "could not retire the pending reconcile request for $1"
}

publish_parent_resolution_then_retire() {  # <task-id> <occurrence> <note>
  local id=$1 occurrence=$2 note=$3 request
  request=$(reconcile_request_path "$id")
  publish_parent_hold "$id" "$occurrence" resolved "$note"
  if [ -e "$request" ] && [ "$PARENT_HOLD_PUBLISHED" != 1 ]; then
    fail "could not publish the answered captain-held task $id to its parent"
  fi
  reconcile_request_retire "$id"
}

command_reconcile_requests() {
  local source_id='' source='' origin row id note provenance show show_status=0 created=0 skipped=0 tab=$'\t'
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --source-id) shift; source_id=${1:-} ;;
      --source) shift; source=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_source_id "$source_id"
  [ -n "$source" ] || fail "--source provenance is required"
  origin=$(read_binding "$source_id") || fail "cannot verify the binding for source $source_id"
  [ -n "$origin" ] || fail "source $source_id is not bound; no reconcile requests were created"
  require_tasks_axi
  while IFS= read -r row; do
    id=${row%%"$tab"*}
    note=''
    case "$row" in *"$tab"*) note=${row#*"$tab"} ;; esac
    [ -n "$id" ] || continue
    case "$id" in
      *[!A-Za-z0-9._-]*) printf 'refused: %s (invalid task id)\n' "$id"; skipped=$((skipped + 1)); continue ;;
    esac
    [ "${#id}" -le 128 ] \
      || { printf 'refused: %s (task id is too long)\n' "$id"; skipped=$((skipped + 1)); continue; }
    acquire_task_control_lock "$id"
    show_status=0
    show=''
    task_show "$id" || show_status=$?
    [ "$show_status" -ne 0 ] || show=$TASK_SHOW_OUTPUT
    if [ "$show_status" -eq 124 ]; then
      fail "the backlog backend exceeded its read bound reading $id"
    fi
    if [ -z "$show" ]; then
      printf 'refused: %s (absent)\n' "$id"
      skipped=$((skipped + 1))
    elif [ "$(show_field "$show" state)" = "done" ]; then
      printf 'refused: %s (already closed)\n' "$id"
      skipped=$((skipped + 1))
    elif [ "$(show_field_value "$show" hold_kind)" != captain ]; then
      printf 'refused: %s (not held for the captain)\n' "$id"
      skipped=$((skipped + 1))
    else
      provenance=$source
      [ -z "$note" ] || provenance="$source; captain note: $(sanitize_field "$note")"
      if reconcile_request_record "$id" "$provenance"; then
        printf 'reconcile: %s\n' "$id"
        created=$((created + 1))
      else
        printf 'refused: %s (cannot record the reconcile request)\n' "$id"
        skipped=$((skipped + 1))
      fi
    fi
    release_task_control_lock || fail "cannot release task control for $id"
  done
  printf 'reconcile-requests: created=%s skipped=%s\n' "$created" "$skipped"
  [ "$skipped" -eq 0 ]
}

# The title a hold asks under. The markdown backend shows structured links
# inside the title, and linking a follow-up PR or a retained report does not
# change the question.
hold_question_title() { # <show-output>
  local links=, word title=''
  local -a words=()
  IFS=, read -r -a words <<< "$(show_field_value "$1" links)"
  for word in ${words[@]+"${words[@]}"}; do links="$links${word#*:},"; done
  read -r -a words <<< "$(show_field_value "$1" title)"
  for word in ${words[@]+"${words[@]}"}; do
    case "$links" in *",$word,"*) ;; *) title="$title $word" ;; esac
  done
  printf '%s' "$title"
}

# The question an open captain call asks: its reason, its title, its hold-set
# timestamp and the secondmate call it mirrors, so editing any of them,
# re-holding or rebinding asks a new one. On a fleet-tasks home the reason is
# the store's options_json, read fail-closed, never the shown fallback a failed
# read leaves (fm_ft_show_reason).
hold_question_digest() { # <task-id> <show-output>
  local reason options body
  reason=$(show_field "$2" hold_reason)
  if fleet_tasks_home; then
    if ! fleet_tasks_row "$1" \
      || ! options=$(printf '%s' "$FLEET_ROW_JSON" | jq -cS '.task.meta.options_json // empty'); then
      fail "the question of task $1 could not be read from this home's Fleet Tasks store"
    fi
    [ -z "$options" ] || reason=$options
  fi
  body=$(decode_shown_value "$(show_field "$2" body)") || fail "could not decode the existing body for $1"
  sha256_text "$reason
$(hold_question_title "$2")
$(body_hold_set_timestamp "$body")
$(mate_call_binding "$body")"
}

pr_hold_fingerprint() { # <show-output>
  sha256_text "$(show_field "$1" hold_reason)
$(hold_question_title "$1")
$(body_hold_set_timestamp "$(show_field_value "$1" body)")
$(resolution_record_count "$(show_field "$1" body)")"
}

command_pr_policy() {
  local id=${1:-} url=${2:-} event=${3:-} action=${4:-} show dir tmp occurrence fingerprint question
  [ "$#" -eq 4 ] || { usage >&2; exit 2; }
  [ -f "$CONFIG/hold-pr-settle" ] || fail 'config/hold-pr-settle is required'
  validate_slug task-id "$id"
  jq -ne --arg url "$url" '$url | test("^https://github[.]com/[A-Za-z0-9-]+/[A-Za-z0-9._-]+/pull/[1-9][0-9]*$")' >/dev/null \
    || fail 'pr-policy requires a canonical github.com PR URL'
  case "$event" in merged|closed|terminal) ;; *) fail 'event must be merged, closed, or terminal' ;; esac
  case "$action" in close|release) ;; *) fail 'action must be close or release' ;; esac
  acquire_task_control_lock "$id"
  require_tasks_axi
  command_open "$id" || fail "task $id is not an open captain hold"
  tasks_axi update "$id" --pr "$url" >/dev/null || fail "could not link the PR on $id"
  task_show_or_fail "$id" "task $id disappeared while declaring its PR policy"
  fingerprint=$(pr_hold_fingerprint "$show")
  question=$(hold_question_digest "$id" "$show") || exit 1
  occurrence=$(( $(resolution_record_count "$(show_field "$show" body)") + 1 ))
  dir="$DATA/$id"
  [ ! -L "$dir" ] || fail 'PR policy directory is a symlink'
  mkdir -p "$dir"
  [ ! -L "$dir/hold-pr-policy.json" ] || fail 'PR policy is a symlink'
  [ ! -e "$dir/hold-pr-policy.json" ] || [ -f "$dir/hold-pr-policy.json" ] || fail 'PR policy is not a regular file'
  tmp=$(umask 077; mktemp "$dir/.hold-pr-policy.XXXXXX")
  jq -n --arg task "$id" --arg url "$url" --arg on "$event" --arg action "$action" \
    --arg fingerprint "$fingerprint" --argjson occurrence "$occurrence" --arg question "$question" \
    '{schema:"fm-hold-pr.v1",task:$task,url:$url,on:$on,action:$action,fingerprint:$fingerprint,occurrence:$occurrence,question:$question}' > "$tmp"
  mv -f -- "$tmp" "$dir/hold-pr-policy.json"
  printf 'pr-policy: %s %s %s %s\n' "$id" "$url" "$event" "$action"
}

# Whether the newest record is this settlement's own, cut short before it
# finished: the same evidence, mode and occurrence and, under a policy that
# names its question, recorded for that question. While the call is still held
# it must still ask that question, or the policy is dropped before anything is
# written; once closed or released, the record alone resumes it. A policy
# written before the question field, or a record written without its digest,
# matches on the evidence alone, as before.
pr_settle_record_is_retry() { # <task-id> <show-output> <policy-file> <mode>
  local id=$1 show=$2 policy=$3 body question recorded current
  body=$(show_field "$show" body)
  [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ] \
    && [ "$(recorded_resolution_mode "$body" || true)" = "$4" ] \
    && [ "$(resolution_record_count "$body")" = "$(jq -r .occurrence "$policy")" ] || return 1
  question=$(jq -r '.question // empty' "$policy")
  recorded=$(recorded_header_value "$body" 'Question digest')
  [ -n "$question" ] && [ -n "$recorded" ] || return 0
  if [ "$(show_field "$show" state)" = "done" ] || [ "$(show_field_value "$show" hold_kind)" != captain ]; then
    [ "$recorded" = "$question" ]
    return
  fi
  current=$(hold_question_digest "$id" "$show") || exit 1
  [ "$recorded" = "$question" ] && [ "$current" = "$question" ] && return 0
  rm -f -- "$policy"
  fail "dropped the PR policy for $id: its question changed after the policy was declared; the hold stays open"
}

command_settle_pr() {
  local id=${1:-} url=${2:-} policy record show body event action mode occurrence observed fingerprint evidence
  local question current RESOLUTION_QUESTION_DIGEST=''
  [ "$#" -eq 2 ] || { usage >&2; exit 2; }
  [ -f "$CONFIG/hold-pr-settle" ] || return 0
  validate_slug task-id "$id"
  policy="$DATA/$id/hold-pr-policy.json"
  [ -f "$policy" ] || return 0
  # An answer can hold this lock for minutes while it waits on the away record;
  # the poll that calls this is cut after 30 seconds, so a busy task defers.
  CAPTAIN_CONTROL_LOCK="$STATE/.control-$id.lock"
  fm_lock_acquire_wait_bounded "$CAPTAIN_CONTROL_LOCK" 1 2>/dev/null || return 0
  CAPTAIN_CONTROL_LOCK_HELD=1
  [ -f "$policy" ] || return 0
  [ ! -L "$DATA/$id" ] && [ ! -L "$policy" ] || fail 'unsafe PR policy path'
  jq -e --arg task "$id" '.schema == "fm-hold-pr.v1" and .task == $task
    and (.on | IN("merged","closed","terminal")) and (.action | IN("close","release"))
    and (.fingerprint | test("^[a-f0-9]{64}$"))
    and (.occurrence | type == "number" and . > 0 and floor == .)
    and ((has("question") | not) or (.question | type == "string" and test("^[a-f0-9]{64}$")))' "$policy" >/dev/null \
    || fail "invalid PR settlement policy for $id"
  [ "$(jq -r .url "$policy")" = "$url" ] || return 0
  record="$DATA/$id/contributions.json"
  [ -f "$record" ] && [ ! -L "$record" ] || return 0
  jq -L "$SCRIPT_DIR" -e --arg task "$id" 'include "fm-contributions"; valid_record and .task == $task' "$record" >/dev/null \
    || fail "invalid forge evidence for $id"
  evidence=$(jq -c --arg url "$url" '[.records[] | select(.url == $url and .kind == "pr" and .error == null
    and .retired == null and .checked_at != null and (.observation.state | IN("merged","closed")))] | first // empty' "$record")
  [ -n "$evidence" ] || return 0
  event=$(printf '%s' "$evidence" | jq -r .observation.state)
  case "$(jq -r .on "$policy")" in
    "$event"|terminal) ;;
    *)
      rm -f -- "$policy"
      fail "dropped the PR policy for $id: the PR is $event and can no longer reach the declared event; the hold stays open"
      ;;
  esac
  observed=$(printf '%s' "$evidence" | jq -r .checked_at)
  action=$(jq -r .action "$policy")
  if [ "$action" = release ]; then
    release_attended && fm_afk_contract_lock_hold "$STATE" 1 2>/dev/null && release_attended || return 0
  fi
  occurrence=$(jq -r .occurrence "$policy")
  fingerprint=$(jq -r .fingerprint "$policy")
  if [ "$action" = close ]; then mode=forge-closed; else mode=forge-released; fi
  DECISION_TEXT="Forge PR $event: $url
Observed at: $observed
Settlement policy: $(jq -r .on "$policy") -> $action"
  DECISION_DIGEST=$(sha256_text "$DECISION_TEXT")
  # Only a merged PR's close is evidence a Fleet Tasks call closes on; a PR
  # closed unmerged, and any release, still needs his words there.
  [ "$action" != close ] || [ "$event" != merged ] || set_close_evidence pr-merged "$url"
  require_tasks_axi
  task_show_or_fail "$id" "task $id is absent while settling its PR hold"
  body=$(show_field "$show" body)
  if pr_settle_record_is_retry "$id" "$show" "$policy" "$mode"; then
    : # Resume an interrupted settlement after its evidence was recorded.
  else
    if [ "$(show_field "$show" state)" = "done" ] || [ "$(show_field_value "$show" hold_kind)" != captain ]; then
      rm -f -- "$policy"
      return 0
    fi
    question=$(jq -r '.question // empty' "$policy")
    current=''
    [ -z "$question" ] || { current=$(hold_question_digest "$id" "$show") || exit 1; }
    if [ "$(pr_hold_fingerprint "$show")" != "$fingerprint" ] || [ "$current" != "$question" ]; then
      rm -f -- "$policy"
      fail "dropped the PR policy for $id: its question changed after the policy was declared; the hold stays open"
    fi
    RESOLUTION_QUESTION_DIGEST=$question
    write_resolution_record "$id" "$mode" "$body"
  fi
  if [ "$action" = close ]; then close_answered "$id" 0
  else tasks_axi unhold "$id" >/dev/null; fi
  remove_interrupted_answer_stamp "$id"
  publish_parent_hold "$id" "$occurrence" resolved "PR $event: $url ($action)"
  [ "$PARENT_HOLD_PUBLISHED" = 1 ] || fail "could not publish PR settlement for $id"
  reconcile_request_retire "$id"
  rm -f -- "$policy"
  printf 'pr-settled: %s %s %s %s\n' "$id" "$url" "$event" "$action"
}

command_reconcile() {
  local action=${1:-}
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  case "$action" in
    list)    reconcile_list "$@" ;;
    close)   reconcile_close "$@" ;;
    note)    reconcile_note "$@" ;;
    *) usage >&2; exit 2 ;;
  esac
}

reconcile_list() {
  local path id count=0
  [ "$#" -eq 0 ] || { usage >&2; exit 2; }
  [ -d "$RECONCILE_DIR" ] || { printf 'reconcile-requests: 0\n'; return 0; }
  for path in "$RECONCILE_DIR"/*.request; do
    [ -e "$path" ] || continue
    id=${path##*/}; id=${id%.request}
    RECONCILE_REQUESTED=''
    RECONCILE_SOURCE=''
    reconcile_request_read "$id" || continue
    printf '%s\trequested=%s\tsource=%s\n' "$id" "$RECONCILE_REQUESTED" "$RECONCILE_SOURCE"
    count=$((count + 1))
  done
  printf 'reconcile-requests: %s\n' "$count"
}

# Whether the newest record on an open call is this close's own, cut short
# before the row closed: it holds this evidence for the question asked now.
# A record without a question digest predates the digest and matches on its
# evidence alone. A record written before the pending request answered an
# earlier one, so the request writes its own. Under this request, a changed
# question with this evidence, or other evidence for this question, is refused
# before anything is written.
reconcile_record_is_retry() {  # <task-id> <shown-body> <question-digest>
  local id=$1 body=$2 question=$3 recorded_digest recorded_question
  body_has_resolution_record "$body" || return 1
  recorded_digest=$(recorded_decision_digest "$body" || true)
  recorded_question=$(recorded_header_value "$body" 'Question digest')
  if [ -z "$recorded_question" ]; then
    [ "$recorded_digest" = "$DECISION_DIGEST" ]
    return
  fi
  [ "$recorded_question" = "$question" ] && [ "$recorded_digest" = "$DECISION_DIGEST" ] && return 0
  [[ "$(recorded_header_value "$body" 'Resolved at')" < "$RECONCILE_REQUESTED" ]] && return 1
  [ "$recorded_question" != "$question" ] \
    || fail "task $id already records different reconciliation evidence for this question; retry with the original evidence, which its resolution record carries"
  [ "$recorded_digest" != "$DECISION_DIGEST" ] \
    || fail "task $id's held question changed after this evidence was recorded for it; re-verify the question it asks now"
  return 1
}

# The moot outcome. The evidence is what closes the call, and the `reconciled`
# resolution mode is what keeps the record from claiming the captain answered.
reconcile_close() {
  local id=${1:-} evidence_file='' show state hold_kind body occurrence recorded_mode
  local RESOLUTION_QUESTION_DIGEST=''
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --evidence-file) shift; evidence_file=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  [ -n "$evidence_file" ] || fail "--evidence-file is required; a moot call closes on evidence, never on assertion"
  load_decision "$evidence_file"
  acquire_task_control_lock "$id"
  reconcile_request_read "$id" \
    || fail "task $id has no pending board-created reconcile request"
  # His recorded answer was `reconcile`; the evidence is what made the call moot.
  set_close_evidence recorded-answer \
    "reconcile request ($RECONCILE_SOURCE, $RECONCILE_REQUESTED): $(printf '%s\n' "$DECISION_TEXT" | sed -n '/[^[:space:]]/{p;q;}')"
  require_tasks_axi
  task_show_or_fail "$id" "captain-held task $id is absent from this home's configured backlog (data directory $DATA)"
  state=$(show_field "$show" state)
  hold_kind=$(show_field_value "$show" hold_kind)
  body=$(show_field "$show" body)
  occurrence=$(( $(resolution_record_count "$body") + 1 ))
  if [ "$state" = "done" ]; then
    # An exact retry finishes an interrupted close and stays idempotent; a
    # different evidence text on an already closed call is refused.
    body_has_resolution_record "$body" \
      || fail "task $id is already closed with no resolution record; use answer to record what closed it"
    [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ] \
      || fail "task $id records a different resolution; it cannot be reconciled again"
    [ "$(recorded_resolution_mode "$body" || true)" = reconciled ] \
      || fail "task $id was not closed by reconciliation"
    occurrence=$(resolution_record_count "$body")
    remove_interrupted_answer_stamp "$id"
    publish_parent_hold "$id" "$occurrence" resolved reconciled
    [ "$PARENT_HOLD_PUBLISHED" = 1 ] \
      || fail "could not publish the reconciled captain-held task $id to its parent"
    reconcile_request_retire "$id"
    printf 'reconciled: %s\n' "$id"
    return 0
  fi
  [ "$hold_kind" = captain ] \
    || fail "task $id is not held for the captain; there is no captain call to reconcile"
  RESOLUTION_QUESTION_DIGEST=$(hold_question_digest "$id" "$show") || exit 1
  if reconcile_record_is_retry "$id" "$body" "$RESOLUTION_QUESTION_DIGEST"; then
    recorded_mode=$(recorded_resolution_mode "$body" || true)
    [ "$recorded_mode" = reconciled ] \
      || fail "task $id records this resolution with mode ${recorded_mode:-unknown}; it is not a reconciliation retry"
    occurrence=$(resolution_record_count "$body")
  else
    write_resolution_record "$id" reconciled "$body"
  fi
  close_answered "$id" 0 || fail "could not close reconciled captain-held task $id"
  remove_interrupted_answer_stamp "$id"
  task_show_or_fail "$id" "task $id disappeared after closing"
  body_has_resolution_record "$(show_field "$show" body)" \
    || fail "captain-held task $id did not retain its durable resolution record"
  publish_parent_hold "$id" "$occurrence" resolved reconciled
  [ "$PARENT_HOLD_PUBLISHED" = 1 ] \
    || fail "could not publish the reconciled captain-held task $id to its parent"
  reconcile_request_retire "$id"
  printf 'reconciled: %s\n' "$id"
}

# The still-active outcome. The hold survives, so the call stays the captain's
# and stays on Captain's Call, now carrying what the re-check found.
reconcile_note() {
  local id=${1:-} note_file='' note show body stamp tmp note_digest marker new_body asked
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --note-file) shift; note_file=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  [ -n "$note_file" ] || fail "--note-file is required; leaving a call open records what the re-check found"
  [ -f "$note_file" ] || fail "note file does not exist: $note_file"
  note=$(cat "$note_file")
  [ -n "$note" ] || fail "note file must not be empty"
  [ "$(printf '%s' "$note" | LC_ALL=C wc -c | tr -d ' ')" -le 8192 ] \
    || fail "note file exceeds 8192 bytes"
  acquire_task_control_lock "$id"
  reconcile_request_read "$id" \
    || fail "task $id has no pending board-created reconcile request"
  require_tasks_axi
  command_open "$id" \
    || fail "task $id is not an open captain call; a note cannot keep a closed call open"
  task_show_or_fail "$id" "captain-held task $id is absent from this home's configured backlog (data directory $DATA)"
  body=$(decode_shown_value "$(show_field "$show" body)") \
    || fail "could not decode the existing body for $id"
  note_digest=$(sha256_text "$note")
  marker="Reconcile request: $RECONCILE_REQUESTED | $RECONCILE_SOURCE | note digest: $note_digest"
  case "$body" in
    *"$marker"*)
      reconcile_request_retire "$id" \
        || fail "could not retire the applied reconcile request for $id"
      command_open "$id" || fail "recording the reconcile note released captain-held task $id"
      printf 'still-open: %s\n' "$id"
      return 0
      ;;
  esac
  stamp=${FM_CAPTAIN_HOLD_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-note.XXXXXX") \
    || fail "cannot stage the reconcile note"
  # The note lands below the row's fields, so a quoted `Asked:` line in it
  # would read as the row's ask and settle the wrong envelope at close: then
  # move the row's own value (or `-`) after it, the one field whose misread
  # sends.
  asked=
  if printf '%s\n' "$note" | grep -Eq "$(fm_backlog_row_field_pattern asked)"; then
    asked=$(fm_backlog_row_field_of_body asked "$body")
    body=$(fm_backlog_row_field_body_without asked "$body")
  fi
  new_body=$(printf '%s\n\nCaptain hold reconciled: %s\n%s\n%s\n' "$body" "$stamp" "$marker" "$note")
  if printf '%s\n' "$note" | grep -Eq "$(fm_backlog_row_field_pattern asked)"; then
    new_body=$(fm_backlog_row_field_body_append asked "$new_body" "${asked:--}")
  fi
  if ! printf '%s\n' "$new_body" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot stage the reconcile note for $id"
  fi
  if ! tasks_axi update "$id" --body-file "$tmp" --archive-body >/dev/null; then
    rm -f -- "$tmp"
    fail "could not record the reconcile note on $id"
  fi
  rm -f -- "$tmp"
  reconcile_request_retire "$id" \
    || fail "could not retire the applied reconcile request for $id"
  command_open "$id" || fail "recording the reconcile note released captain-held task $id"
  printf 'still-open: %s\n' "$id"
}

# Record where a board that carries an origin's captain calls can now be
# reached, on every still-open call of the origin's attested inventory, when a
# finished worker's board is handed over to firstmate; a link already recorded
# on a call is not written again.
command_board_link() {
  local origin=${1:-} url=${2:-} meta keys entry resolved id rc show body stamp tmp line
  [ "$#" -eq 2 ] || { usage >&2; exit 2; }
  validate_slug origin-id "$origin"
  validate_one_line url "$url"
  case "$url" in
    http://*|https://*) ;;
    *) fail "board link must be an http or https URL: $url" ;;
  esac
  [ "${#url}" -le 512 ] || fail "board link exceeds 512 characters"
  meta="$STATE/$origin.meta"
  [ -f "$meta" ] || fail "origin metadata is absent: $meta"
  [ "$(meta_value "$meta" decisions_reviewed)" = 1 ] \
    || fail "origin $origin has no completed captain-call inventory"
  keys=$(meta_value "$meta" decision_keys)
  require_tasks_axi
  line="Captain hold board: $url"
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    rc=0
    resolved=$(resolve_entry "$origin" "$entry" 2>/dev/null) || rc=$?
    case "$rc" in
      0) ;;
      1) printf 'skipped: %s (not in the live backlog)\n' "$entry"; continue ;;
      *) fail "cannot resolve inventory entry $entry of $origin" ;;
    esac
    id=${resolved%% *}
    rc=0
    ( command_open "$id" ) || rc=$?
    case "$rc" in
      0) ;;
      1) printf 'skipped: %s (not an open captain call)\n' "$id"; continue ;;
      *) fail "cannot tell whether $id is an open captain call" ;;
    esac
    acquire_task_control_lock "$id"
    task_show_or_fail "$id" "captain-held task $id is absent from this home's configured backlog (data directory $DATA)"
    body=$(decode_shown_value "$(show_field "$show" body)") \
      || fail "could not decode the existing body for $id"
    [ -n "$(fm_backlog_row_field_of_body batch "$body")" ] \
      || printf 'fm-captain-hold warning: %s is on the board %s carries but has no Batch: tag; tag it with bin/fm-tasks-axi.sh batch %s board:%s so the board shows as one call\n' "$id" "$origin" "$id" "$origin" >&2
    case $'\n'"$body"$'\n' in
      *$'\n'"$line"$'\n'*)
        release_task_control_lock
        printf 'linked: %s %s\n' "$id" "$url"
        continue
        ;;
    esac
    stamp=${FM_CAPTAIN_HOLD_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
    tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-board.XXXXXX") \
      || fail "cannot stage the board link"
    if ! printf '%s\n\n%s\nBoard handed over from %s at %s.\n' "$body" "$line" "$origin" "$stamp" > "$tmp" \
      || ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
      rm -f -- "$tmp"
      fail "could not record the board link on $id"
    fi
    rm -f -- "$tmp"
    release_task_control_lock
    printf 'linked: %s %s\n' "$id" "$url"
  done <<EOF
$(printf '%s\n' "$keys" | tr ',' '\n')
EOF
}

command_inventory_open() {
  local origin=${1:-} meta keys entry resolved rc
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  validate_slug origin-id "$origin"
  meta="$STATE/$origin.meta"
  if [ ! -f "$meta" ] || [ "$(meta_value "$meta" decisions_reviewed)" != 1 ]; then
    printf 'closed\n'
    return 0
  fi
  keys=$(meta_value "$meta" decision_keys)
  require_tasks_axi
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    rc=0
    resolved=$(resolve_entry "$origin" "$entry" 2>/dev/null) || rc=$?
    case "$rc" in
      0) ;;
      1) continue ;;
      *) printf 'open\n'; return 0 ;;
    esac
    rc=0
    ( command_open "${resolved%% *}" ) >/dev/null 2>&1 || rc=$?
    [ "$rc" = 1 ] || { printf 'open\n'; return 0; }
  done <<EOF
$(printf '%s\n' "$keys" | tr ',' '\n')
EOF
  printf 'closed\n'
}

command_complete() {
  local origin=${1:-} meta previous='' supplied='' keys='' entry key status_file open has_meta=0 transfer_rc transfers=() resolved
  local resolved_how attested_by_prefix='' origin_state unrecorded_origin='' tmp
  [ "$#" -ge 2 ] || { usage >&2; exit 2; }
  validate_slug origin-id "$origin"
  shift
  meta="$STATE/$origin.meta"
  [ -f "$meta" ] && has_meta=1
  if [ "$has_meta" = 1 ]; then
    CAPTAIN_META_LOCK=$(fm_meta_lock_path "$meta") || fail "could not resolve task metadata lock"
    fm_lock_acquire_wait "$CAPTAIN_META_LOCK"
    CAPTAIN_META_LOCK_HELD=1
    [ -f "$meta" ] || fail "task metadata disappeared while recording completion"
  fi
  require_tasks_axi
  origin_exists_here "$origin" || fail "origin $origin is not owned by the active home $FM_HOME"
  if [ "$#" -eq 1 ] && [ "$1" = --none ]; then
    supplied=''
  else
    while [ "$#" -gt 0 ]; do
      [ "$1" != --none ] || fail "--none cannot be combined with task ids"
      validate_slug task-id "$1"
      supplied="${supplied}${supplied:+ }$1"
      shift
    done
  fi
  if [ "$has_meta" = 1 ]; then
    previous=$(meta_value "$meta" decision_keys)
  fi
  keys=$(sorted_key_union "$previous" "$supplied")
  if [ -n "$keys" ]; then
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      resolved=$(verify_entry_durable "$origin" "$entry") || exit $?
      origin_state=${resolved##* }
      resolved=${resolved% *}
      resolved_how=${resolved##* }
      resolved=${resolved%% *}
      if [ "$origin_state" = unrecorded ]; then
        unrecorded_origin="${unrecorded_origin}${unrecorded_origin:+ }$resolved"
      fi
      if [ "$resolved_how" = migrated-prefix ]; then
        attested_by_prefix="${attested_by_prefix}${attested_by_prefix:+ }$entry=$resolved"
      fi
    done <<EOF
$(printf '%s\n' "$keys" | tr ',' '\n')
EOF
  fi

  status_file="$STATE/$origin.status"
  open=$(status_open_decisions "$status_file")
  if [ -n "$open" ] && [ -z "$keys" ]; then
    fail "origin $origin still has open captain decisions in its status stream; hold a captain task for what remains, or answer them, before attesting --none"
  fi

  if [ "$has_meta" = 1 ]; then
    if [ "$(meta_value "$meta" decisions_reviewed)" != 1 ] || [ "$previous" != "$keys" ]; then
      # A rewrite rather than an append keeps any pr= identity block last
      # (fm_pr_meta_rewrite); the staged copy is private like the record.
      CAPTAIN_META_TMP="$STATE/.$origin.meta.attest.${BASHPID:-$$}"
      if ! (umask 077 && fm_pr_meta_rewrite "$meta" "decisions_reviewed decision_keys" \
          decisions_reviewed=1 "decision_keys=$keys" > "$CAPTAIN_META_TMP") ||
        ! fm_backlog_atomic_transition publish "$CAPTAIN_META_TMP" "$meta" "task record" "$STATE"; then
        fail "could not record the decision attestation in $meta"
      fi
      CAPTAIN_META_TMP=
    fi
    fm_lock_release "$CAPTAIN_META_LOCK"
    CAPTAIN_META_LOCK_HELD=0

    # Transfer every still-open status decision to the durable captain-held
    # inventory so the live status fold does not duplicate the same Captain's
    # Call item. The transfer lines are this home's own bookkeeping closes,
    # written by the turn that just reviewed the inventory, so they go through
    # ONE guarded self-announced append (bin/fm-wake-lib.sh) and do not wake
    # this same session; an append failure still fails this command loudly.
    if [ -n "$keys" ]; then
      while IFS=$'\t' read -r key _verb _summary; do
        [ -n "$key" ] || continue
        transfers+=("captain-held [key=$key]: tracked by $keys")
      done <<EOF
$open
EOF
      if [ "${#transfers[@]}" -gt 0 ]; then
        transfer_rc=0
        fm_wake_status_append_self_announced "$STATE" "$status_file" "${transfers[@]}" || transfer_rc=$?
        [ "$transfer_rc" -ne 2 ] || fail "cannot append the captain-held transfer for $origin"
      fi
    fi
  fi
  printf 'complete: %s captain-call inventory reviewed%s%s%s\n' "$origin" "${keys:+ ($keys)}" \
    "${attested_by_prefix:+ [attested through the configured prefix: $attested_by_prefix]}" \
    "${unrecorded_origin:+ [no recorded origin on: $unrecorded_origin; not checked against $origin]}"
}

command_verify() {
  local origin=${1:-} meta reviewed keys entry key open resolved
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  validate_slug origin-id "$origin"
  meta="$STATE/$origin.meta"
  [ -f "$meta" ] || fail "origin metadata is absent: $meta"
  require_tasks_axi
  reviewed=$(meta_value "$meta" decisions_reviewed)
  [ "$reviewed" = 1 ] || fail "origin $origin has no completed captain-call inventory"
  keys=$(meta_value "$meta" decision_keys)
  if [ -n "$keys" ]; then
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      verify_entry_durable "$origin" "$entry" >/dev/null
    done <<EOF
$(printf '%s\n' "$keys" | tr ',' '\n')
EOF
  fi
  open=$(status_open_decisions "$STATE/$origin.status")
  while IFS=$'\t' read -r key _verb _summary; do
    [ -n "$key" ] || continue
    fail "open captain decision $origin/$key is not transferred to the captain-held inventory; re-run complete"
  done <<EOF
$open
EOF
  printf 'verified: %s captain-call inventory\n' "$origin"
}

# --- record divergence ------------------------------------------------------
#
# A captain call can be written down twice, and until now nothing said when
# those two records disagreed. A `resolved [key=...]` line closes the status-log
# fold outright; the structured captain-held task is closed by a SEPARATE act
# (`answer` above). Closing only on the status side therefore looks complete
# there while the durable record still says the captain owes an answer and
# keeps resurfacing it. The defect was never the separation; it was the silence.
#
# `diverged` is a read-only report of that contradiction and nothing else. It
# closes NOTHING. A captain call closed wrongly disappears without review, which
# is strictly worse than the noise this prints, so reconciling a divergence stays
# a human-owned act - and it runs in either direction: record what the captain
# actually said with `answer`, or re-open the status decision when that
# resolution was not the captain's word.
#
# What it flags, and only this: a task that is still open and still carries the
# captain-hold annotations, whose key was closed on the status side by the
# RESOLVE verb. The other closing verb is not a divergence: a `captain-held`
# close is the VERIFIED transfer to that very task, written by command_complete
# only after verifying it, so the structured row staying open behind it is the
# correct state. Neither is a still-open status decision - the OPEN DECISIONS
# fold already owns that one.
#
# Routed work is deliberately irrelevant. When the decision IS the deliverable
# there is nothing to route, so the test is only whether the status side already
# declared this task's key resolved.
# Nor does the report interpret why that resolution exists. A call can turn out
# not to be a captain arbitration at all - a premise can dissolve, or a question
# of fact can prove its first reading wrong - so the report says only that the
# two records disagree and names both reconciliation directions above.
#
# Cost stays flat on a healthy home: one `tasks-axi list`, one key scan per
# status log, and the precise per-key fold only for a key that already names a
# still-open task. If tasks-axi is unavailable or its listing cannot be parsed,
# the guard cannot read the structured record and prints nothing.
#
# Output: one `<task-id>\t<origin>\t<key>\t<title>` line per divergence, in
# status-log then key order; nothing when the two records agree.

# Every still-open task id in this home's backlog, one per line. Only the first
# two comma-separated listing fields are read - both are slugs that precede any
# quoted title - so a title containing commas or quotes cannot shift them.
open_task_ids() {
  local data
  data=$(fm_backlog_data_absolute "$DATA") || return 1
  fm_backlog_row_list "$data" 2>/dev/null | awk -F, '
    /^  [A-Za-z0-9._-]+,/ {
      id = $1
      sub(/^ +/, "", id)
      if ($2 != "done") print id
    }
  '
}

# Every key token stated anywhere in a status log. A cheap candidate scan: it
# over-includes tokens that are only prose, and status_key_closing_verb below is
# what actually decides what the stream says about a key.
status_log_key_tokens() {  # <status-file>
  grep -o '\[key=[A-Za-z0-9._-]*\]' "$1" 2>/dev/null |
    sed 's/^\[key=//; s/\]$//' | LC_ALL=C sort -u
}

list_has_line() {  # <newline-separated-list> <value>
  case $'\n'"$1"$'\n' in
    *$'\n'"$2"$'\n'*) return 0 ;;
    *) return 1 ;;
  esac
}

command_diverged() {
  local ids resolve f origin tokens id keys key show title
  [ "$#" -eq 0 ] || { usage >&2; exit 2; }
  # Both records must belong to the SAME home or the comparison is meaningless:
  # tasks-axi reads $FM_HOME's backlog, so a state dir pointed somewhere else
  # would report one home's status logs against another home's tasks. Every
  # production caller pairs the two; a mismatch stays silent rather than
  # inventing a cross-home divergence.
  [ "$STATE" = "$FM_HOME/state" ] || return 0
  # A read-only listing on a per-wake path, so it skips the mutation-oriented
  # compatibility floor and its extra probes: a listing this parser cannot read
  # simply yields no candidates and the report stays silent.
  command -v tasks-axi >/dev/null 2>&1 || return 0
  ids=$(open_task_ids) || return 0
  [ -n "$ids" ] || return 0
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  for f in "$STATE"/*.status; do
    [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || continue
    origin=$(basename "$f"); origin=${origin%.status}
    tokens=$(status_log_key_tokens "$f")
    [ -n "$tokens" ] || continue
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      # The keys that could name this task in THIS log: the collapsed identity
      # (the key IS the task id) and, for a pre-collapse row, the legacy derived
      # one this origin would have minted.
      keys=$id
      case "$id" in
        "$origin-decision-"?*) keys="$keys"$'\n'"${id#"$origin-decision-"}" ;;
      esac
      while IFS= read -r key; do
        list_has_line "$tokens" "$key" || continue
        [ "$(status_key_closing_verb "$f" "$key")" = "$resolve" ] || continue
        task_show "$id" || continue
        show=$TASK_SHOW_OUTPUT
        [ "$(show_field "$show" state)" != "done" ] || continue
        [ "$(show_field_value "$show" hold_kind)" = captain ] || continue
        # The title is the only free-text field here, and the report is
        # TAB-separated, so it goes through the same sanitizer every other
        # emitted field uses rather than being trusted to stay one clean line.
        title=$(sanitize_field "$(show_field_value "$show" title)")
        printf '%s\t%s\t%s\t%s\n' "$id" "$origin" "$key" "$title"
        break
      done <<INNER
$keys
INNER
    done <<EOF
$ids
EOF
  done
}

# Still an open captain call? Exit 0 yes, 1 no, 2 cannot tell (see the header).
# A row this home does not carry is 3 when the caller requests the distinction,
# and so is a home with no backlog file at all, because a backlog that does not
# exist holds nothing. Every read failure over a record that DOES exist is a 2,
# printed to stderr, because a mechanical closer must never read "cannot tell"
# as permission to close.
command_open() {  # <task-id> [--identity] [--distinguish-absent]
  local id='' identity=0 distinguish_absent=0 data state root file backend show shown_body
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --identity) identity=1 ;;
      --distinguish-absent) distinguish_absent=1 ;;
      -*) usage >&2; exit 2 ;;
      *)
        [ -z "$id" ] || { usage >&2; exit 2; }
        id=$1
        ;;
    esac
    shift
  done
  case "$id" in
    ''|*[!A-Za-z0-9._-]*)
      printf 'fm-captain-hold: task id must be a non-empty privacy-safe slug: %s\n' "$id" >&2
      exit 2
      ;;
  esac
  data=$(fm_backlog_data_absolute "$DATA") \
    || { printf 'fm-captain-hold: data directory cannot be resolved: %s\n' "$DATA" >&2; exit 2; }
  root=$(fm_backlog_root "$data") \
    || { printf 'fm-captain-hold: %s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2; exit 2; }
  if ! backend=$(fm_tasks_axi_backend_resolve "$root"); then
    exit 2
  fi
  if [ "$backend" = markdown ]; then
    file=$(fm_backlog_file "$data") \
      || { printf 'fm-captain-hold: %s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2; exit 2; }
    if [ ! -e "$file" ] && [ ! -L "$file" ]; then
      # No backlog file at all: this home records no captain calls, so the task
      # is absent from it rather than held. A record that EXISTS but cannot be
      # read is a different state and still leaves by the exit 2 paths below,
      # because that one may hide a live hold.
      [ "$distinguish_absent" = 0 ] || return 3
      return 1
    fi
  fi
  fm_tasks_axi_compatible || { printf 'fm-captain-hold: compatible tasks-axi is required\n' >&2; exit 2; }
  if fm_backlog_row_probe "$data" "$id"; then
    state=${FM_BACKLOG_ROW_STATE%% *}
    if [ "$state" != "done" ] && [ "$FM_BACKLOG_ROW_HOLD_KIND" = captain ]; then
      if [ "$identity" -eq 1 ]; then
        task_show "$id" || {
          printf 'fm-captain-hold: captain call %s is open but its record could not be read\n' "$id" >&2
          exit 2
        }
        show=$TASK_SHOW_OUTPUT
        shown_body=$(show_field "$show" body)
        printf '%s#%s\n' \
          "$(body_hold_set_timestamp "$(decode_shown_value "$shown_body")")" \
          "$(resolution_record_count "$shown_body")"
      fi
      return 0
    fi
    return 1
  fi
  if [ "$FM_BACKLOG_ROW_RESULT" = not_found ]; then
    [ "$distinguish_absent" = 0 ] || return 3
    return 1
  fi
  printf 'fm-captain-hold: %s\n' "$FM_BACKLOG_ROW_ERROR" >&2
  exit 2
}

command_carried() {  # <task-id> --by <follow-up-task-id>
  local id=${1:-} by='' show state kind body mode owner why='' tmp stamp
  # An error exits 2, so a caller tells it from a row that does not qualify.
  FAIL_STATUS=2
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --by) shift; by=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  validate_slug follow-up "$by"
  acquire_task_control_lock "$id"
  require_tasks_axi
  task_show_or_fail "$id" "task $id is absent from this home's configured backlog (data directory $DATA)"
  state=$(show_field "$show" state)
  kind=$(show_field_value "$show" kind)
  body=$(show_field_value "$show" body)
  # The newest record is the first one in the body (write_resolution_record
  # puts a new one on top). Its mode is read only from the first complete
  # record, as resolution_block writes one: a whole leader line, a header with
  # its digest and mode up to a blank line, then its label line, so prose that
  # quotes a leader or a mode is never read as one.
  mode=$(printf '%s\n' "$body" | awk '
    at == 2 { if (digest && mode != "" && /^(Captain decision|Reconciliation evidence|Default release):$/) { print mode; exit } at = 0 }
    at == 1 && /^[[:space:]]*$/ { at = 2; next }
    /^Resolution recorded by fm-(captain|decision)-hold\.$/ { at = 1; digest = 0; mode = ""; next }
    at == 1 && /^Decision digest: / { digest = 1; next }
    at == 1 && /^Resolution mode: / { mode = substr($0, 18); next }
  ')
  owner=$(fm_backlog_owner_of_body "$body")
  if [ "$id" = "$by" ]; then why="it is the follow-up's own row"
  elif [ "$state" != queued ]; then why="it is $state, not queued"
  elif [ "$kind" != captain ] && [ "$kind" != task ]; then why="it is not a captain call"
  elif [ "$(show_field_value "$show" held)" = yes ] || [ -n "$(show_field_value "$show" hold_kind)" ]; then why="it is still held"
  elif ! body_has_resolution_record "$body" || [ "$mode" != released ]; then why="its newest resolution is not a release"
  elif [ "$owner" != fleet ]; then why="its owner is ${owner:-unrecorded}, not fleet"
  elif [ "$kind" = task ]; then
    # Fleet Tasks turns a released call's kind captain into task, so there the
    # store's own answer record on a task row stands for the kind.
    why="it is not a captain call"
    if fleet_tasks_home; then
      fleet_tasks_row "$id" || fail "task $id could not be read from this home's Fleet Tasks store"
      [ -z "$(printf '%s' "$FLEET_ROW_JSON" | jq -r '.task.meta.proof_json.captain_decision // empty')" ] || why=''
    fi
  fi
  if [ -n "$why" ]; then
    printf 'left: %s (%s)\n' "$id" "$why"
    return 1
  fi
  stamp=${FM_CAPTAIN_HOLD_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-carried.XXXXXX") || fail "could not stage task $id's body"
  # A retry after a failed close finds the line already written. The owner
  # line stays the body's last line.
  case "$body" in
    *"Carried out by $by on "*) ;;
    *)
      if ! fm_backlog_owner_body_with "$(printf '%s\n\nCarried out by %s on %s.' "$body" "$by" "${stamp%%T*}")" "$owner" > "$tmp" \
        || ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
        rm -f -- "$tmp"
        fail "could not record on task $id that $by carried it out"
      fi
      ;;
  esac
  rm -f -- "$tmp"
  # An `Asked:` line the call carries settles with this as its outcome.
  DECISION_TEXT="Carried out by $by."
  close_answered "$id" 0 || fail "could not close released captain call $id"
  printf 'closed: %s\n' "$id"
}

# --- secondmate calls: one main-home row per call, answered once ------------
#
# bin/fm-mate-calls.sh owns the flow; these are the record operations it runs.

# A secondmate call's parent key names its task and the call's occurrence.
mate_call_key_valid() {  # <task-id> <key>
  local n=${2#"captain-hold-$1-"}
  [ "$n" != "$2" ] || return 1
  case "$n" in ''|0*|*[!0-9]*) return 1 ;; esac
  [ "${#n}" -le 9 ]
}

# The `<secondmate-id> <key>` the row's newest `Secondmate call:` line names,
# or nothing.
mate_call_binding() {  # <decoded-body>
  printf '%s\n' "$1" | sed -n 's/^Secondmate call: \([A-Za-z0-9._-]* captain-hold-[A-Za-z0-9._-]*\)$/\1/p' | tail -n 1
}

# The secondmate a mirror of its call was handed off to, when the row is both
# (its `Secondmate call:` and `Handed off to:` lines name the same one).
forwarding_mirror_mate() {  # <task-id>
  local show decoded
  task_show "$1" || return 1
  show=$TASK_SHOW_OUTPUT
  decoded=$(decode_shown_value "$(show_field "$show" body)") || return 1
  forwarding_mirror_mate_of_body "$decoded"
}

forwarding_mirror_mate_of_body() {  # <decoded-body>
  local bound
  bound=$(mate_call_binding "$1")
  [ -n "$bound" ] && printf '%s\n' "$1" | grep -qxF -- "Handed off to: ${bound%% *}" || return 1
  printf '%s' "${bound%% *}"
}

# The key the newest resolution record names as the secondmate call it
# settled (`Secondmate call answered:`), or nothing.
recorded_mate_key() {  # <shown-or-decoded-body>
  local body
  body=$(decode_shown_value "$1" 2>/dev/null) || body=$1
  printf '%s\n' "$body" | awk '
    /^Resolution recorded by fm-(captain|decision)-hold\.$/ { if (seen) exit; seen = 1; next }
    seen && /^$/ { exit }
    seen && /^Secondmate call answered: / { sub(/^Secondmate call answered: /, ""); print; exit }'
}

# True when the row mirrors a secondmate's call and its newest record settled
# an earlier one of that secondmate's calls, not the bound one.
# True when the row was held again after its newest resolution record: its
# `Captain hold set:` stamp is later than that record's `Resolved at:`, so the
# record answered an earlier call and this hold asks a new one.
held_again_since_record() {  # <shown-body>
  local body stamp resolved
  body=$(decode_shown_value "$1" 2>/dev/null) || body=$1
  stamp=$(body_hold_set_timestamp "$body")
  case "$stamp" in *T*Z) ;; *) return 1 ;; esac
  resolved=$(printf '%s\n' "$body" | awk '
    /^Resolution recorded by fm-(captain|decision)-hold\.$/ { if (seen) exit; seen = 1; next }
    seen && /^$/ { exit }
    seen && /^Resolved at: / { sub(/^Resolved at: /, ""); print; exit }')
  [ -n "$resolved" ] && [[ "$stamp" > "$resolved" ]]
}

record_settles_earlier_mate_call() {  # <shown-body>
  local bound
  bound=$(mate_call_binding "$(decode_shown_value "$1" 2>/dev/null || printf '%s' "$1")")
  [ -n "$bound" ] && [ "$(recorded_mate_key "$1")" != "${bound#* }" ]
}

# The body with its owner line, when it has one, moved back to the end.
body_with_owner_last() {  # <decoded-body>
  local owner
  owner=$(fm_backlog_owner_of_body "$1")
  if [ -n "$owner" ]; then
    fm_backlog_owner_body_with "$1" "$owner"
  else
    printf '%s\n' "$1"
  fi
}

# Replace the row's `Secondmate call:` line, keeping the owner line last.
write_mate_call_binding() {  # <task-id> <decoded-body> <secondmate-id key> [<label>]
  local id=$1 body=$2 tmp
  body=$(printf '%s\n' "$body" | awk '!/^Secondmate call: /')
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-mate.XXXXXX") || return 1
  if ! body_with_owner_last "$(printf '%s\n%s: %s' "$body" "${4:-Secondmate call}" "$3")" > "$tmp" \
    || ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
    rm -f -- "$tmp"
    return 1
  fi
  rm -f -- "$tmp"
}

# `deliver` runs in the secondmate home that holds the call. It records the
# captain's words, read on stdin, on the call through the `answer` path, bound
# to the occurrence <key> names (expect_occurrence), and wakes this home once
# when the answer is new here. Prints one line and exits:
#   0 `delivered: <id>` (new here) or `already: <id>` (an exact replay);
#   3 `stale: <id> (<why>)`: it can never land, because the row is absent, is
#     not held for the captain, closed here without his answer, moved on to a
#     later call, or records another answer (the first answer stands);
#   1 anything else, such as an unreadable or busy backlog or a release the
#     away posture refuses, which a later delivery retries.
command_deliver() {  # <task-id> --key <key> [--release]   (decision on stdin)
  local id=${1:-} key='' release='' tmp err reason before before_kind
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --key) shift; key=${1:-} ;;
      --release) release=--release ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  mate_call_key_valid "$id" "$key" || fail "--key must be captain-hold-$id-<n>: $key"
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-deliver.XXXXXX") || fail "cannot stage the delivered answer"
  err=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-deliver-err.XXXXXX") \
    || { rm -f -- "$tmp"; fail "cannot stage the delivery diagnostics"; }
  head -c 8193 > "$tmp" || { rm -f -- "$tmp" "$err"; fail "cannot read the delivered answer"; }
  require_tasks_axi
  if ! task_show "$id"; then
    rm -f -- "$tmp" "$err"
    if printf '%s\n' "$TASK_SHOW_OUTPUT" | grep -q '^code: NOT_FOUND$'; then
      printf 'stale: %s (absent from this home)\n' "$id"
      exit 3
    fi
    printf 'failed: %s (its backlog row could not be read)\n' "$id"
    exit 1
  fi
  before=$(show_field "$TASK_SHOW_OUTPUT" state)
  before_kind=$(show_field_value "$TASK_SHOW_OUTPUT" hold_kind)
  # A call closed here without his answer was settled some other way; record
  # nothing on it, so firstmate hears it never landed.
  if [ "$before" = "done" ] && ! body_has_resolution_record "$(show_field "$TASK_SHOW_OUTPUT" body)"; then
    rm -f -- "$tmp" "$err"
    printf 'stale: %s (closed in this home without his answer)\n' "$id"
    exit 3
  fi
  # shellcheck disable=SC2086  # release is empty or a single literal flag.
  if FM_CAPTAIN_HOLD_EXPECT_OCCURRENCE=${key##*-} "$0" answer "$id" --decision-file "$tmp" $release \
    </dev/null >/dev/null 2>"$err"; then
    [ ! -s "$err" ] || cat "$err" >&2
    rm -f -- "$tmp" "$err"
    if [ "$before" != "done" ] && [ "$before_kind" = captain ]; then
      fm_wake_append check "captain-answer:$id:$key" \
        "check: the captain answered call $id ($key) in the main home: his words are on its row (bin/fm-tasks-axi.sh show $id); act on them under its usual guards" \
        || printf 'actionable: the answer to %s is recorded, but this home could not be woken for it\n' "$id" >&2
      printf 'delivered: %s\n' "$id"
    else
      printf 'already: %s\n' "$id"
    fi
    return 0
  fi
  reason=$(sed 's/^fm-captain-hold: //' "$err" | tr '\n' ' ' | sed 's/ *$//')
  rm -f -- "$tmp" "$err"
  case "$reason" in
    *"moved on: "*|*"records a different captain decision"*|*"not held for the captain"*|*"never held for the captain"*|*"cannot reopen"*|*"without his answer"*)
      printf 'stale: %s (%s)\n' "$id" "$reason"
      exit 3
      ;;
  esac
  printf 'failed: %s (%s)\n' "$id" "${reason:-no reason reported}"
  exit 1
}

# `mate-answer` is read-only, in the home that mirrors a secondmate's call: when
# the row is closed and its newest record is the captain's answer (answered or
# repaired) to the bound call (its `Secondmate call answered:` line), it prints
# `<mode> <secondmate-id> <key>` and then the recorded decision text, byte for
# byte as its digest proves; it exits 1 when the row is open or carries no
# `Secondmate call:` line, 4 when `mate-stale` marked that call's delivery as
# one that can never land, and 5 when the row closed without his words for
# that call (by hand, or a reconciliation), or its words cannot be read back
# by their digest, so there is nothing to deliver.
command_mate_answer() {  # <task-id>
  local id=${1:-} show state hold_kind body decoded binding mode digest text
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  validate_slug task-id "$id"
  # Done retention may move an answered mirror out before its delivery lands.
  task_show "$id" || task_show_archived "$id" || return 1
  show=$TASK_SHOW_OUTPUT
  state=$(show_field "$show" state)
  hold_kind=$(show_field_value "$show" hold_kind)
  body=$(show_field "$show" body)
  decoded=$(decode_shown_value "$body") || return 1
  binding=$(mate_call_binding "$decoded")
  [ -n "$binding" ] || return 1
  ! printf '%s\n' "$decoded" | grep -qF -- "Secondmate call stale: ${binding#* } " || return 4
  mode=''
  ! body_has_resolution_record "$body" || mode=$(recorded_resolution_mode "$body" || true)
  # A record for an earlier call of the secondmate is no answer to this one.
  [ -z "$mode" ] || [ "$(recorded_mate_key "$body")" = "${binding#* }" ] || mode=''
  case "$mode:$state" in
    # Answered: closed, or (a forwarding row) back on its external hold; a
    # row still held for him is a close in progress.
    answered:done|repaired:done) ;;
    # On Fleet Tasks the answer lands before the re-park, so there a
    # forwarding row is answered only once that re-park has finished.
    answered:*|repaired:*)
      [ "$hold_kind" != captain ] || return 1
      if fleet_tasks_home && forwarding_mirror_mate_of_body "$decoded" >/dev/null \
        && ! { [ "$hold_kind" = external ] && ! forwarding_repark_unfinished "$hold_kind" "$decoded"; }; then
        printf 'fm-captain-hold: his answer to %s landed, but the row is not back on its handoff hold; run the same answer again (after releasing any claim on it)\n' "$id" >&2
        return 1
      fi
      ;;
    *:done)
      printf 'fm-captain-hold: %s closed %s, not with his words, so there is nothing to deliver\n' "$id" "${mode:+as $mode}${mode:-with no recorded answer to ${binding#* }}" >&2
      return 5
      ;;
    *) return 1 ;;
  esac
  digest=$(recorded_decision_digest "$body") || return 1
  # The newest record's text runs from its `Captain decision:` line to the
  # first line count whose bytes hash to the recorded digest.
  text=$(printf '%s' "$decoded" | perl -MDigest::SHA=sha256_hex -e '
    binmode STDIN, ":raw"; binmode STDOUT, ":raw";
    local $/; my $b = <STDIN>; my $want = shift;
    my $at = index($b, "Resolution recorded by fm-captain-hold.\n");
    exit 1 if $at < 0;
    my $d = index($b, "\nCaptain decision:\n", $at);
    exit 1 if $d < 0;
    my @l = split /\n/, substr($b, $d + length("\nCaptain decision:\n")), -1;
    for my $k (1 .. @l) {
      my $t = join("\n", @l[0 .. $k - 1]);
      if (sha256_hex($t) eq $want) { print $t; exit 0 }
    }
    exit 1;
  ' "$digest") || { printf 'fm-captain-hold: %s records an answer whose words cannot be read back by their digest\n' "$id" >&2; return 5; }
  printf '%s %s\n%s\n' "$mode" "$binding" "$text"
}

# `mate-resolved` retires the row that mirrors a secondmate's call once that
# secondmate settled the call in its own home (its script's `resolved` line):
# an open row bound to <key> is closed under a `reconciled` record carrying the
# evidence, never as the captain's words. A row absent or bound to another
# call is left alone. A row that is also the handoff's forwarding row (its
# `Handed off to: <secondmate-id>` line) is never closed here: his answer and
# this settlement both put it back on its external hold for the secondmate's
# outcome (close_answered), and the settlement then turns its binding into a
# `Secondmate call handed back:` line, so it is settled once whether the
# outcome closed it first or not. Prints `retired: <id>`, `handed-back: <id>`
# or `left: <id> (<why>)`.
command_mate_resolved() {  # <task-id> --secondmate <id> --key <key> --evidence-file <path>
  local id=${1:-} mate='' key='' evidence='' show state hold_kind body decoded binding handed
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --secondmate) shift; mate=${1:-} ;;
      --key) shift; key=${1:-} ;;
      --evidence-file) shift; evidence=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  validate_slug secondmate-id "$mate"
  mate_call_key_valid "$id" "$key" || fail "--key must be captain-hold-$id-<n>: $key"
  load_decision "$evidence"
  set_close_evidence mate-answer "secondmate $mate call $key"
  acquire_task_control_lock "$id"
  require_tasks_axi
  task_show "$id" || { printf 'left: %s (absent)\n' "$id"; return 0; }
  show=$TASK_SHOW_OUTPUT
  state=$(show_field "$show" state)
  hold_kind=$(show_field_value "$show" hold_kind)
  body=$(show_field "$show" body)
  decoded=$(decode_shown_value "$body") || fail "could not decode the body of $id"
  binding=$(mate_call_binding "$decoded")
  # Bound to this call, or to an earlier one of this secondmate's that the
  # settled <key> superseded (its own receipt lost).
  if [ "$binding" != "$mate $key" ]; then
    if [ "${binding%% *}" != "$mate" ] || ! mate_call_key_valid "$id" "${binding#* }" \
      || [ "${binding##*-}" -ge "${key##*-}" ]; then
      printf 'left: %s (bound to %s)\n' "$id" "${binding:-no secondmate call}"
      return 0
    fi
  fi
  # A mirror that is the handoff's forwarding row is already back on (or
  # past) the secondmate's outcome: close_answered never closes it.
  handed=0
  ! printf '%s\n' "$decoded" | grep -qxF -- "Handed off to: $mate" || handed=1
  if [ "$state" != "done" ] && { [ "$handed" = 0 ] || [ "$hold_kind" = captain ]; }; then
    if [ "$hold_kind" = captain ]; then
      if ! body_has_resolution_record "$body" \
        || [ "$(recorded_decision_digest "$body" || true)" != "$DECISION_DIGEST" ]; then
        write_resolution_record "$id" reconciled "$body"
      fi
    fi
    close_answered "$id" 0 || fail "could not close task $id after secondmate $mate settled its call"
    remove_interrupted_answer_stamp "$id"
  fi
  if [ "$handed" = 1 ]; then
    # Settled once: the row no longer mirrors a call, open on the work's
    # outcome or already closed on it.
    task_show_or_fail "$id" "task $id disappeared while handing it back"
    write_mate_call_binding "$id" "$(decode_shown_value "$(show_field "$show" body)")" "$binding" "Secondmate call handed back" \
      || fail "could not record that forwarding row $id was handed back"
    printf 'handed-back: %s\n' "$id"
    return 0
  fi
  # On Fleet Tasks the secondmate's answer settled the call on evidence, so a
  # board reconcile request still pending on its mirror has nothing left to
  # re-check.
  ! fleet_tasks_home || reconcile_request_retire "$id"
  printf 'retired: %s\n' "$id"
}

# `mate-stale` records, on the row that mirrors a secondmate's call, that the
# answer recorded here can never land there (`deliver` exit 3), as one
# `Secondmate call stale: <key> <why>` line, so delivery stops retrying it and
# firstmate settles it by hand. It changes nothing else; a repeat is a no-op.
command_mate_stale() {  # <task-id> --key <key> --why <text>
  local id=${1:-} key='' why='' show body binding tmp
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --key) shift; key=${1:-} ;;
      --why) shift; why=$(sanitize_field "${1:-}") ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  mate_call_key_valid "$id" "$key" || fail "--key must be captain-hold-$id-<n>: $key"
  [ -n "$why" ] || fail "--why must say why the answer cannot land"
  acquire_task_control_lock "$id"
  require_tasks_axi
  task_show_or_fail "$id" "task $id is absent from this home's configured backlog (data directory $DATA)"
  body=$(show_field_value "$show" body)
  binding=$(mate_call_binding "$body")
  [ -n "$binding" ] && [ "${binding#* }" = "$key" ] || fail "task $id does not mirror secondmate call $key"
  case $'\n'"$body" in *$'\n'"Secondmate call stale: $key "*) printf 'stale: %s\n' "$id"; return 0 ;; esac
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-stale.XXXXXX") || fail "cannot stage the stale note"
  if ! body_with_owner_last "$(printf '%s\nSecondmate call stale: %s %s' "$body" "$key" "$why")" > "$tmp" \
    || ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
    rm -f -- "$tmp"
    fail "could not record on task $id that its answer cannot reach the secondmate"
  fi
  rm -f -- "$tmp"
  printf 'stale: %s\n' "$id"
}

# Reads and writes run in subshells and command substitutions, so a Fleet
# Tasks home's token is fetched once here, in this shell, for all of them;
# the binding commands and usage read no backlog and fetch nothing.
case "${1:-}" in
  bind | unbind | binding | -h | --help | '') ;;
  *) ! fleet_tasks_home || fm_backlog_fleet_tasks_token ;;
esac

case "${1:-}" in
  hold) shift; command_hold "$@" ;;
  mate-stale) shift; command_mate_stale "$@" ;;
  deliver) shift; command_deliver "$@" ;;
  mate-answer) shift; command_mate_answer "$@" ;;
  mate-resolved) shift; command_mate_resolved "$@" ;;
  choices) shift; command_choices "$@" ;;
  answer) shift; command_answer "$@" ;;
  answers) shift; command_answers "$@" ;;
  defer) shift; command_defer "$@" ;;
  defer-batch) shift; command_defer_batch "$@" ;;
  answer-batch) shift; command_answer_batch "$@" ;;
  reconcile-requests) shift; command_reconcile_requests "$@" ;;
  bind) shift; command_bind "$@" ;;
  unbind) shift; command_unbind "$@" ;;
  binding) shift; command_binding "$@" ;;
  complete) shift; command_complete "$@" ;;
  board-link) shift; command_board_link "$@" ;;
  inventory-open) shift; command_inventory_open "$@" ;;
  verify) shift; command_verify "$@" ;;
  open) shift; command_open "$@" ;;
  carried) shift; command_carried "$@" ;;
  diverged) shift; command_diverged "$@" ;;
  reconcile) shift; command_reconcile "$@" ;;
  pr-policy) shift; command_pr_policy "$@" ;;
  settle-pr) shift; command_settle_pr "$@" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac

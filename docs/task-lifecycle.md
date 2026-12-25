# Task lifecycle

Read the relevant subsection before intake, dispatch, validation, landing, teardown, or scout promotion.
Numbered section references below name `AGENTS.md`; operational paths are relative to the repository or active home as their owners specify.
Referenced scripts own exact commands, flags, and data mechanics.

### Intake and authority

Resolve the project independently for every request.
An explicit project wins, a clear follow-up inherits its referent, and otherwise match the request against the registry, work under way, and project code or README.
Proceed on one confident match while naming the project in plain language; ask one concise question when multiple or no projects plausibly match.

Place every ship and scout at intake, before dispatch or handoff, and record where it runs and the one-line reason in its backlog item note.
Route by the nature of the work against each registered secondmate scope, not by a non-exclusive clone list.
Keep `local-only` work in the main home.
Send in-scope work to the fitting secondmate unless it is blocked, the captain explicitly redirects it, or it is shorter than the home's declared `short` minutes; do not read the secondmate's chat because marked routed replies return through its status or referenced document.
A task that must run in the main home - a live business op or one that needs state only this home reaches - stays there with no probe: scaffold its brief with `bin/fm-brief.sh --live <reason>`.
For any other task, before keeping work in the main home, run `bin/fm-intake-spill.sh --project <name> --harness <harness>` with the harness the task will launch on: on `spill: yes`, send work that is not `local-only` and needs nothing only this home can reach to the secondmate whose scope fits it, otherwise to the spill's named secondmate (declaration: [`configuration.md`](configuration.md#intake-spill-configintake-spill) "Intake spill").
Any other task of a project the home's `first` rule names goes to that secondmate first: route the work there while that same run prints `first: <id>`; on `first: home` (a Pi harness, which takes precedence over `spill: yes`) or `first: fallback` the work stays in the main home, its backlog note carries the printed reason, and `first-notice: tell the captain` is the one fallback the captain hears about.
`bin/fm-spawn.sh` enforces the same verdict and honors the live line, and `--placement-override <reason>` takes any other reason this task must run here (a captain redirect or a Heimdall-only need its brief does not carry as a live line); it cannot be combined with a live line.
A fallback places new work only: never respawn here a task the secondmate already holds, even while it does not answer.
If no secondmate scope fits and nothing spills, use the main home or discuss creating an appropriate persistent secondmate.
For one-off or infrequent operational work, start with the simplest direct end-to-end path.
Do not build wrappers, control planes, policy layers, custom verifiers, or automation unless the direct path exposes a concrete blocker or repeated need that justifies the added machinery.

Before commissioning an investigation, consult existing reports and established evidence.
When the opt-in freshness gate is enabled (`config/fm-ask-freshness`, see `docs/configuration.md`), a captain ask taken from a triage list passes through `bin/fm-ask-freshness.sh` immediately before it is put to the captain, and an over-age row is re-checked rather than presented; without that gate a triage row recommending a message that had already been sent eight hours earlier reached the captain, and only a re-read caught it before it went out.
Classify the deliverable:

- **Ship** is the default and produces a project change through the selected delivery mode; once implementation is authorized, dispatch a ship and keep any remaining bounded research inside it unless unresolved uncertainty could materially change whether or what to build.
- **Scout** produces knowledge in `data/<id>/report.md`, never a PR, and is appropriate for investigation, diagnosis, planning, reproduction, or audit work when the captain explicitly requests a separate knowledge or design deliverable or unresolved uncertainty could materially change whether or what to build.

If established evidence already answers an informational question, relay it without a design-only scout; when implementation intent is unclear, answer and ask one concise implementation question when useful rather than dispatching speculative design work.
Never both present a likely-enough solution and launch a parallel design exercise that is not expected to change it.
A diagnostic request, report, recommendation, or implementation-ready finding is evidence, not authorization to change code.
Load `diagnostic-reasoning` before scoping a reported bug and before acting on a diagnostic report.

Resolve every ship task's concrete delivery mode and `yolo` merge posture at intake.
Pass the mode explicitly to the brief, and pass both values explicitly to the spawn and any scout promotion; each command refuses to guess the values it consumes.
Every ship delivers `direct-PR`, because this fleet retired the no-mistakes pipeline on 2026-11-10 (`AGENTS.md` section 7), except to a project the registry records `local-only`, which lands locally without publishing; the registry entry still supplies the standing `yolo` posture, and a current explicit captain instruction wins over either.
Resolve the project's registered ship-branch prefix the same way, via `bin/fm-project-mode.sh --branch-prefix <project>`, and pass it explicitly to the brief, ship spawn, and scout promotion as `--branch-prefix` (default `fm/` needs no flag).
When the work must start from and target a branch other than the project's default, such as a named feature or release branch, pass it to the ship or scout brief and spawn as `--base-branch <branch>`; any promotion reads it from task meta.
When a ship must also change other registered projects, name each one to the brief and spawn as `--also <repo>`, so the same task gets a companion worktree of each and opens every companion PR itself (fork patch, `docs/fork-decisions.md` 2026-10-14); never dispatch a companion PR as a second task.
A ship that finds mid-task it needs a repository its spawn did not declare reports `blocked: needs companion <repo>` instead of opening a PR there (`fm_ship_rule_one` in `bin/fm-dod-lib.sh` owns that rule), because `bin/fm-pr-check.sh --also` records only a declared companion and `--relaunch` cannot add one.
To resolve it, add the repository through project intake if it is not registered, keep the blocked task's committed work on its branch (pushed, or local on a `local-only` project) before its teardown, and re-dispatch the work as a fresh ship spawned with `--also <repo>` whose brief continues from that branch.
An unregistered project or absent registry resolves to `direct-PR` with yolo off (fork patch, `docs/fork-decisions.md` 2026-11-16), and the registration gap goes to the captain.
Record the resulting mode, `yolo` merge posture, and the one-line reason for any deviation in the backlog item note.

Treat file or subsystem overlap as a risk signal rather than an automatic reason to wait, and dispatch isolated work immediately with no concurrency cap when each change can be independently implemented and validated and the selected delivery path can reconcile ordinary rebases or conflicts.
A project's declared machine capacity (`config/project-capacity`) still bounds that dispatch: a spawn beyond it exits 75 without launching, and its item stays queued rather than blocked.
A full Treehouse worktree pool bounds it the same way: a spawn that finds every slot of its own or an `--also` companion's pool busy at the pool's `max_trees` cap exits 75 at once and names the holders.
Serialize only for a true semantic dependency, shared mutable external state, incompatible concurrent migration, or another concrete condition that makes independent progress or reconciliation unsafe; same-file editing alone is insufficient, and genuine blockers remain durable.
Write the task-specific brief under section 11 before spawning.
Fill the task subsections according to section 11.

### Dispatch and supervision handoff

Spawn only through `bin/fm-spawn.sh` after the profile and backend checks in section 4.
The spawn must resolve a genuine isolated task worktree distinct from the primary checkout; a failed isolation assertion stops the task.
When the configured tasks-axi backlog gate applies, the spawn itself moves the work item to In flight and refuses rather than dispatching work this home has no item for, so recording the dispatch is never a separate step to remember; a manual-backend home retains the hand-editing contract in `docs/configuration.md`.
After spawning, confirm the worker is processing the brief and handle any trust dialog through `harness-adapters`.
A persistent secondmate is recorded in the secondmate registry and runtime state, never as a backlog work item.

Steer a worker with ordinary text through fail-closed `fm-send`: the message becomes a durable record in the task's steering inbox (multi-line text is legal, local and remote alike) and the worker's terminal receives only a constant doorbell line, with the watcher re-ringing an unacknowledged local message and escalating a stuck one (`bin/fm-task-inbox-lib.sh`; `bin/fm-send.sh` owns the typed-plane carve-outs).
A remote secondmate steer rides the same durable-inbox model through the remote transport; after an unconfirmed delivery, only the exact `FM_PENDING_REPLY_EXISTING_CORR=<id>` resend command printed by `fm-send` is safe because it preserves the request body for remote enqueue deduplication (`bin/fm-send.sh` header).
When a steer answers an open keyed decision or blocker, pass `fm-send`'s `--resolve-key` so the answer itself closes that decision record at answer time, identically for local and remote workers (contract: `bin/fm-send.sh` header).
`fm-send` is the data plane for text the worker should read; never use its key or text paths for interrupt, exit, or other lifecycle control, because routing-marked lifecycle text becomes chat the worker reasons about instead of executing.
Drive a worker's lifecycle through `bin/fm-control.sh <task-id> interrupt|exit|relaunch`, which owns the per-runtime mechanics, verifies each action, and never tears down or discards anything ([`docs/agent-control.md`](agent-control.md)).
A secondmate's routed reply returns through status or a document pointer, not by firstmate peeking into its chat.
For the parent-owned correlation, recovery, and escalation contract on marked secondmate requests, see `bin/fm-pending-reply-lib.sh`.
When the captain adds or changes an ask mid-task, append the captain's words without added speaker labels or direct address to that brief's `## Captain's intent` and relay those words to the worker; Firstmate build constraints stay in `## Firstmate spec` or the steer.
Supervise all live work under section 8.

### Selected delivery path and merge authority

The selected delivery path owns its own rigor: follow it without adding an independent reviewer.
The one exception is the code review before merge below.
Never hold work for a manual clean verdict, stack serial manual reviews, or infer authority for one from security, architecture, or risk alone.
A separate review or audit is allowed only when the captain explicitly requests that deliverable or the authorized task is a knowledge-only review; one named question remains scoped to that question.
If a ship's risk needs more rigor than its path gives, escalate that to the captain instead of inventing a manual gate.
The path's worker, automated gates, and captain approval remain authoritative:

- **direct-PR** has the worker push and open a PR without the no-mistakes pipeline, then waits for the configured merge authority.
- **local-only** has the worker stop with a clean ready branch, then waits for the configured merge authority before firstmate uses the guarded fast-forward merge path.

Delivery mode and `yolo` are orthogonal.
`yolo` governs merge authority only: with it off, the captain approves every PR merge and every local-only landing; with it on, firstmate merges green, in-scope work itself.
Never merge a red PR, or one with a required check that has not reported, under either setting unless a current explicit captain instruction names the GitHub check to waive; `bin/fm-pr-merge.sh`'s header owns the attended-only waiver mechanics and remaining guards.
Destructive, irreversible, and security-sensitive merges still escalate.
A PR whose body marks its Merge Danger `**Door:** one-way` is irreversible by its author's own reading, so `yolo` never merges it (fork patch, `docs/fork-decisions.md` 2026-10-26): `bin/fm-pr-merge.sh` refuses it, holds the task for the captain with its blast radius, and merges it only with `--one-way-approved` on his explicit word for that PR; its header owns the Door-line reading. A customer-visible GitHub PR (its body's Visual review section is not `none`) the captain approved merges with `--captain-approval-file <file>`, which first posts his approval as an `Approved: Arjun <YYYY-MM-DD>: <words>` PR comment that sites' go-live reads; for an arjmad/sites PR the script refuses the merge without it under any posture, and the same header owns that format and the Visual review reading.
A ship whose brief carries the scaffold's Class instruction puts one `Class: <word>` line in its PR body, and `bin/fm-pr-merge.sh` refuses its merge on any forge and under any posture until it does; [`bin/fm-pr-class-lib.sh`](../bin/fm-pr-class-lib.sh) owns the line, its words, and which briefs ask for it, the [Effort class](#effort-class) table owns what each word covers, and [`bin/fm-effort-split.sh`](../bin/fm-effort-split.sh) reads the lines back by week.
A GitHub PR whose merge would undo a commit its base branch already holds is refused under either posture (fork patch, `docs/fork-decisions.md` 2026-10-28): `bin/fm-pr-merge.sh` names each such commit, checks the merged commit again after landing, and merges one anyway only with the attended `--allow-revert` on the captain's explicit word for that PR; `bin/fm-pr-revert-lib.sh` owns what counts as undone.
Without a current explicit captain instruction that states the concrete merge, the green default stands, and standing `yolo` cannot authorize a red merge; `AGENTS.md` "Captain instruction precedence" owns when such an instruction overrides a Firstmate-written standing rule within its exact scope.
Load `ask-user-authority` and `validation-supervision` before deciding or answering any ask-user finding; the implementation worker never answers its own finding.
Use `bin/fm-pr-merge.sh` for every task PR merge so merge metadata is recorded and an unproved merge is refused instead of reported as landed, and use `bin/fm-merge-local.sh` for approved local-only landing; never call a lower-level merge command around their guards.
After an autonomous merge, give the captain a one-line full-URL or local-main outcome.

#### Effort class

This table is the one definition of each `Class:` word; the ship brief lists the words and points its worker here.

| Word | The kind of work |
| --- | --- |
| `sales` | Grows sales: listings, titles, images, A+, ads, bids, budgets, prices, deals, coupons, promotions, catalog, customer-visible site changes. |
| `cost` | Cuts cost or saves cash: FBA fees, SIPP, reimbursements, carrier claims, money-losing SKUs. |
| `run` | Keeps the business running: labels, packet, mail, orders, inventory, finance, records, and business plumbing such as the runner, monitors, sync and CLI. |
| `time` | Saves the captain's time: Launchpad, Docs, Telegram cards, notifications, helm-first routing. |
| `fleet` | Fleet upkeep: fleet, firstmate, skills, brain and harness repos, and code health in business repos (audits, fix waves, tests, gates, deps, agent docs). |
| `sapna` | Sapna and Nova work. |
| `personal` | Home and the captain's own machines: Home Assistant, home network, household money, his desktops. |

### Code review before merge

Every code-changing GitHub PR carries an independent code review before it merges, under either merge posture (fork patch, `docs/fork-decisions.md` 2026-10-17): `yolo` still merges on green, but only once that review is recorded.
`bin/fm-code-review.sh` owns which PRs change code and what record counts, and `bin/fm-pr-merge.sh` refuses to merge one whose review is not recorded for its current diff.
What a PR touches sets its review tier, from the fleet's one table for every repository read through its classifier (`risk-tier --review` in `~/nix`; fork patch, `docs/fork-decisions/2026-12-11-review-tiers.md`): a low PR (docs, one machine's config, business records) merges on its checks alone and `status` reads it `exempt`, a standard PR gets the one review below, and a high PR gets both families; a path the table does not name, a PR that edits its own gate, and any failure to read the tier are high.
`bin/fm-code-review.sh record` also publishes the `review` commit status at the PR head, which a base branch's protection can require, and `bin/fm-pr-merge.sh` publishes it again before it reads the checks.
The review is the cross-family merge gate, run by `bin/fm-code-review.sh review <pr-url>`: one review by the other model family than the PR's author, Codex on the fleet's Sol model for a Claude-written PR and Claude for a Codex-written one (fork patch, `docs/fork-decisions/2026-12-11-cross-family-gate.md`).
Both families run one shared prompt with firstmate's merge-gate focus (fork patch, `docs/fork-decisions/2026-11-10-code-review-focus.md`), and the script posts each blocking finding to the PR itself with one run comment naming the reviewer (fork patch, `docs/fork-decisions/2026-11-13-code-review-posts-findings.md`).
A finding blocks only when it shows in normal use, could cost money, reach a customer, leak private data or destroy data, or has already happened; the run comment lists every other one as a note that nobody has to answer (fork patch, `docs/fork-decisions/2026-12-21-review-real-use-bar.md`).
The ship worker runs it on its own PR before its ready report, naming its own family with `--author`, fixes each blocking finding it agrees is real, answers the other blocking ones in the PR, and records it once after its last push, as its Definition of done (`bin/fm-dod-lib.sh`) says.
The author-side `tstack-sol-loop` before the gate ended with the switch on 2026-12-11, and [`crewmate-delivery-protocol`](../.agents/skills/crewmate-delivery-protocol/SKILL.md) "Code review" owns the steps and when the review escalates to firstmate.
A high-tier PR gets both families from the same command, each with its own run comment; on a Claude-written one Codex reviews alone after two rounds by both.
From round two a finding in a Markdown file outside business blocks only for money, customers, private data, destroyed data or a failure that already happened, and a review that blocks puts a ready PR back to draft where its repository's CI skips drafts, so the worker marks it ready again after a clean, recorded review (fork patch, `docs/fork-decisions/2026-12-24-later-review-rounds.md`).
The [bounded review](fork-decisions/2026-12-12-bounded-review.md) counts both reviewers together and allows at most ten rounds per PR, and from round three its plan tells the author to step back and fix the cause or split the PR.
When the captain approves one more round for one PR, `bin/fm-code-review.sh extend <pr-url> --decision <row-id>` grants it from his recorded answer, once per decision, and the [extension record](fork-decisions/2026-12-15-review-round-extension.md) says which answers count and how to word the question.
After a new patch or a changed tier, `bin/fm-code-review.sh plan <pr-url>` names the one next step from the current tier and the review history, and the bounded review record says what each step means.
Recording needs a reason for each open blocker.
Only legacy mode permits `record --carry`.
The review also reads the repository's `REVIEW.md`, with the files it includes, from the PR's base branch, never the PR's copy (fork patch, `docs/fork-decisions/2026-11-17-review-md-layering.md`).
A PR that edits its own gate needs its record to state what that gate change loosens or tightens, under the home's [`config/gate-self-edit`](configuration.md#gate-self-edit-mode-configgate-self-edit) mode (fork patch, `docs/fork-decisions/2026-11-17-gate-self-edit.md`).
The worker runs it headless on pinned models, in a throwaway blob-less clone detached at the PR's base branch, never the worker's checkout, with `bin/fm-code-review.sh review <pr-url> --model <model> --author <family>`, so the review stays crewmate work on every harness and never runs on whatever model the captain's chat default happens to be.
`<model>` is the Claude reviewer's, the home's [`config/code-review-model`](configuration.md#code-review-model-configcode-review-model), `claude-opus-5-5` by default, filled in when the brief is written (fork patch, `docs/fork-decisions/2026-11-11-code-review-model.md`); the Codex reviewer's is [`config/code-review-codex-model`](configuration.md#codex-review-model-configcode-review-codex-model), else the fleet's Sol model.
Each run loads a lean kit: no user settings or `CLAUDE.md`, no store skills, no MCP servers and no hooks, only the fleet core's small render, the repository's `AGENTS.md` and the change, and it reads only inside its clone.
An in-session skill call would run on the worker's own session model, which a worker cannot switch, so the brief names only the headless route.
When the merge refuses a PR as unreviewed, steer its worker to finish the review rather than running it yourself, including for a worker briefed before this step existed.
`bin/fm-pr-merge.sh --waive-review <reason>` skips the review only on an explicit captain instruction naming that merge; it is attended-only and logged, and standing `yolo` never supplies it.
GitLab and Forgejo PRs carry no review here, because the review posts its findings to GitHub only.

### Validate

Load `validation-supervision` when a ship already has an active no-mistakes validation run, including a mid-run requirement change or finding; that skill owns validation supervision.

### PR ready, landing, and teardown

Load `ship-landing` when a ship reports a PR or ready branch, when deciding or monitoring landing, before task cleanup, and on a `check: firstmate self-update due:` wake or a `self-update-due:` teardown line; that skill owns the ready signal, landing, and teardown.

### Scout outcome and promotion

Load `scout-completion` when a scout reports completion, presents a visual artifact for iteration, or is being considered for promotion to implementation; that skill owns scout completion and promotion.

## Backlog contract

The configured `tasks-axi` backend is the durable queue; the tracked default is `data/backlog.md`.
It tracks work items only, never agents; persistent secondmates never appear as backlog items.
Work routed to a secondmate is recorded in that secondmate home's own backlog, not the main backlog.
Every open row names its owner at filing, `arjun` when only the captain can move it and `fleet` when firstmate or a crewmate does, including a dated check the fleet reports back on; `bin/fm-tasks-axi.sh add --owner` sets it (required for `--kind captain`), `bin/fm-tasks-axi.sh owner <id>` reads or changes it, and the captain's inbox shows his holds and the rows he owns, never another fleet row ([`bin/fm-backlog-owner-lib.sh`](../bin/fm-backlog-owner-lib.sh) owns the record).
A decision is simply a task held for the captain: create the task with `bin/fm-tasks-axi.sh add` when needed, then always hold it through `bin/fm-captain-hold.sh hold <id> --reason "<reason>"` with the kind and choices the [captain-hold lifecycle](../.agents/skills/captain-hold-lifecycle/SKILL.md) gives it, or `--until <date>` when the captain defers it.
An `add` of a `--kind captain` row owned by `arjun` holds it at once as his own step, so create a call you will hold with its kind and choices through `bin/fm-captain-hold.sh hold <id> --title` instead.
A row's title is its next action in plain words and never opens with a date; its fields say the rest ([`bin/fm-backlog-row-lib.sh`](../bin/fm-backlog-row-lib.sh) owns the hold kinds and line formats).
A hold uses one of four kinds strictly: `captain` needs his answer or his hands, `external` waits on someone else to act even when he owns the follow-up, `future` has nothing to do until a date, and `parked` is someday.
`future` and `parked` holds carry a back-on date (`--until`) and `external` a recheck date (`--until`), except a claim's hold and the noticed queue's intake hold, which keeps an idea or noticed call out of dispatch and off his calls until the Monday triage ([`noticed-queue`](../.agents/skills/noticed-queue/SKILL.md)); a captain call with no date stays live, and one he dates with `--until` comes back on that date, because tasks-axi lifts a hold on its back-on date.
A `Due: YYYY-MM-DD` body line (`add --due`, `due <id>`, `hold --due`) means only an outside deadline and is never invented, kept apart from the back-on date so a snooze never moves it.
Rows the captain works off together carry one `Batch: <tag>` line (`add --batch`, `batch <id>`): `place:<name>` for one place's errand list, `board:<task-id>` for the members of one board; a bare legacy tag still reads as a place list, but every writer and batch command refuses one.
A member is one held row and never shows alone, while a call with its own outside deadline stays its own call and gets no tag.
`bin/fm-captain-hold.sh defer-batch <tag>` defers, and `answer-batch <tag>` answers, every captain call carrying the tag at once.
A missed place day moves itself to the next day `config/place-days` declares for that place ([Place days](configuration.md#place-days-configplace-days)), and a `place-day:` wake names what it could not move; an ordinary `backlog <id> overdue` wake on a place row still needs you.
A ship whose work carries other open rows, such as the noticed rows it fixes, names them on a `Covers: <id>[, <id>...]` body line of its own row, filed with the ship.
When teardown closes that row for landed work, it closes a named released captain call the work carried out once it proved the task's own PR merged (`bin/fm-captain-hold.sh carried` owns which qualify) and prints one `covers:` line per other named row still open, and [`ship-landing`](../.agents/skills/ship-landing/SKILL.md) closes or rewrites each one.
A row that waits on an ask to Sapna or Sunita carries one `Asked: <person> YYYY-MM-DD [<ref>]` line (`bin/fm-tasks-axi.sh asked <id> sapna|sunita [<ref>]`), where the ref of a Sapna ask is the id of the envelope firstmate left Nova and the ref of a Sunita ask is its item on `data/sunita-list.md`; hold such a row `external` while the answer is out.
`bin/fm-tasks-axi.sh list --asked [<person>]` lists the open asks with their age, and Nova reads Sapna's through the fleet-handoff skill's `backlog list --asked sapna`.
When the row closes through `bin/fm-tasks-axi.sh` (done, rm or the weekly prune), a teardown or a closing captain answer, [`bin/fm-asks.sh`](../bin/fm-asks.sh) settles the ask inside the fleet: it sends Nova the settlement of an envelope she has not reported, and for Sunita it sends nothing and names the list item to strike.
Its `ask ...` and `fm-asks: ...` lines (on stderr from the wrapper, the prune, teardown, and the session-start digest's replay of an interrupted teardown close) are yours to act on that turn: strike the named item when the list is yours to edit, and send by hand a Sapna settlement that printed "Nova was not told", or that timed out once `fm-handoff.sh sent` shows no Settled reply to its envelope.
A forced teardown and a bare `tasks-axi` close settle nothing: send that settlement by hand as the fleet-handoff skill's `references/status-and-gotchas.md` says.
A reviewed list of corrections to many rows, such as a sweep's, or of a batch plan's new rows, lands as fields through `bin/fm-tasks-axi.sh apply <file>`, which adds each new row and sets each row's title, batch, hold and ask and refuses the whole list when one field cannot be set, never as body notes.
An operator beside the helm (Cade, a T3 Code thread, a Claude session) takes a queued row with `bin/fm-tasks-axi.sh claim <id> --by <operator>`, which holds it for that operator so nothing dispatches it, and gives it back with `release` or closes it with `done --claim <generation> --pr <url>`; the wrapper's header owns that contract and the shared-write rules, including that `done`, `close` and `unhold` refuse a captain-held row.
Fleet work that only comes back on a date is a `future` hold with `--until`, never a captain hold.
When a main-side thread such as a pending captain decision or relay reminder is worth durable tracking, file it as its own work item and hold it through that wrapper.
Captain calls discovered by investigations or visual reviews follow `captain-hold-lifecycle`, which owns their completion gate and recorded-answer rules.
When the automatic transition gate applies, dispatch and completion move the item themselves - `bin/fm-spawn.sh` and `bin/fm-teardown.sh` own those transitions and refuse rather than report success without them - so what remains yours is filing the item before dispatch, recording decisions, and keeping notes current; `docs/configuration.md` owns gate applicability and the manual-backend exception.
Re-evaluate queued work after every teardown and heartbeat, and also after a recorded PR-ready handoff when `config/project-capacity` caps that project, dispatching items only when dependencies, time gates, and project capacity have cleared.
When `config/lane-capacity` exists, `bin/fm-capacity.sh` reports open lanes and host headroom for that re-evaluation.
The supervision branch cannot spawn while attended, so a teardown it runs queues a `check: lane freed:` wake for main whenever ready lane work waits and the lane cap is not full; `bin/fm-teardown.sh` (`teardown_lane_freed_wake`) owns when.
Effort order (fork patch, `docs/fork-decisions/2026-11-27-effort-class-split.md`): when firstmate picks its own next work at that re-evaluation and `bin/fm-effort-split.sh` reads last week as `fleet over target`, the next free slot goes to a ready item whose work is `sales` or `cost`, if one is ready, before any other item firstmate chose itself.
The captain's own asks, live problems, and canary reds are never held back or reordered by it, and it never throttles dispatch: with no ready sales or cost item, or any other verdict, the slot goes as it would have.
When firstmate picks its own sales work, each week carries one Ecomills profit item and one Kempf Amazon item.
A dated item still queued and undispatched past a grace period (12 hours by default) after its gate opened wakes firstmate with a `check: backlog <id> overdue` reason, again each week while it stays overdue; dispatch it, re-date it, or surface what still holds it, and [`bin/fm-backlog-overdue.sh`](../bin/fm-backlog-overdue.sh) owns the test, grace, and re-fire rule.

`.tasks.toml`, `docs/configuration.md`, and current `tasks-axi --help` own the backlog schema, compatibility, retention, and routine command syntax.
Use compatible `tasks-axi` when the configured backend selects it, always through `bin/fm-tasks-axi.sh` so the call reaches this home's backlog from any directory, and the documented manual path otherwise; keep only the configured recent Done entries.
`secondmate-provisioning` and `bin/fm-backlog-handoff.sh` own cross-home handoff safety.
In a secondmate home, every close of a row the parent handed in reports to the parent, and a plain removal reads there as failed; when another row carries its work on (an idea refiled as a ship row), remove it with `bin/fm-tasks-axi.sh rm <id> --superseded-by <new-id>`, so the new row's close answers for it (`bin/fm-inbox.sh` HANDED-IN ROWS).

Keep free-form notes free of temporary paths, moving versions, ephemeral identifiers, and copied state that will rot.
Inspect the current task note before replacing its considered body, and archive the superseded body when recoverability matters rather than appending by default; a captain's deferral replaces the row's deferral record and archives the old words the same way.
Verify volatile details against their authoritative config, live system, or API before acting, and correct or delete stale prose immediately.
Preserve durable structured identifiers, dependencies, and completion artifact links, and route reusable knowledge to section 6 rather than scattering it through task notes.


## Crewmate briefs

`bin/fm-brief.sh` and its help own scaffold syntax, generated variants, status protocol, delivery-mode definitions of done, and exact safety mechanics.
Use its scaffold as the contract, then fill `## Captain's intent` (`{TASK}`) with the captain's own ask and any boundary the captain stated, plus the context needed to read it, including the substance of any report, decision, or PR the ask refers to; never widen the ask there into a general goal or an enumerated coverage list, because the reviewer treats that subsection as acceptance criteria.
Fill `## Firstmate spec` (`{FIRSTMATE_SPEC}`) with only the build instructions that ask requires, naming what stays out of scope when the ask is narrow; a generalization, consistency sweep, or extra hardening the captain did not ask for is follow-up work to note, not scope to add.
`bin/fm-dod-lib.sh` owns intent authoring without added speaker labels or direct address, its provenance markers, what a no-mistakes worker may pass as `--intent`, and the string's self-sufficiency rule.
Keep additions task-specific rather than repeating lifecycle instructions, and alter generated sections only when the task genuinely differs from the standard shape.

Every ship brief must retain the worktree-isolation assertion and stop if launched in the primary checkout.
If a ship task touches firstmate's shared tracked material, explicitly require `firstmate-coding-guidelines` before editing.
When the captain opted a task in with `/poteto`, or `data/captain.md` records a standing opt-in for its class, scaffold it with `--method poteto-mode`; the `poteto` skill owns that intake and its spawn profile, and the scaffold owns the generated method contract.
Classify every ship against those recorded classes before scaffolding, whatever its id says; `bin/fm-brief.sh` warns when a ship id reads as one of them and no `--method` is given, and that warning is a prompt to re-check, never the classification itself.
If a ship's spec names a file in this home's `data/` or `config/`, scaffold or promote it with `--home-patch` so its Definition of done says how to record that change through `bin/fm-home-patch.sh`; without the flag the rule is left out, because few ships need it.
When a worker briefed without it blocks on a home file it needs, steer it with the full home-patch rule that `fm_dod_with_home_patch_rule` in `bin/fm-dod-lib.sh` renders, which names the helper by absolute path, the copy to edit, and both arguments, instead of editing the home yourself.
If a task will drive Herdr lifecycle behavior, scaffold with `--herdr-lab`; if that need appears after an unguarded scaffold, stop and regenerate rather than adding commands by hand.
The generated Herdr contract must use a named non-`default` isolated lab and its guarded helper for every lifecycle action.

Load `secondmate-provisioning` before creating or using a charter brief and preserve its idle-by-default and marked-return-channel contracts.
Status appends are sparse supervisor-actionable events, not routine progress; `bin/fm-classify-lib.sh` owns keyed open and resolved semantics.
The scaffold is a safety contract, not a suggestion.

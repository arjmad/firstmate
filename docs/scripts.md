# The bin/ toolbelt

The first mate drives these; interactive entrypoints work by hand too, while `*-lib.sh` files are sourced helpers.
Each row is one purpose clause only: the script's own header comment is the authoritative description of its behavior, flags, and contracts, so read the header before first use.
If you have changed away from the firstmate home in an interactive shell, invoke these scripts by absolute path through the repo's `bin/` directory; the scripts self-locate internally after they start.
The shared no-mistakes gate lifecycle boundary is summarized in [architecture.md](architecture.md#no-mistakes-gate-authority-boundary), while `docs/sessionstart-nudge.md` covers the silent session-open hook use; `fm-gate-refuse-lib.sh`'s header owns its exact contract.

| Script                   | Purpose                                                                              |
| ------------------------ | ------------------------------------------------------------------------------------ |
| `fm-session-start.sh`    | Compose lock, bootstrap, and wake drain into the single ordered session-start digest |
| `fm-sessionstart-nudge.sh` | Print the native session-start hook nudge when the primary has not already run the digest |
| `fm-sessionstart-run.sh` | Route a native session-open hook to the full digest, a context re-emit, or the nudge |
| `fm-operational-input.sh` | Construct and parse the canonical cross-language operational-input protocol |
| `fm-bootstrap.sh`        | Detect toolchain and fleet problems, report home-local record inconsistencies when `config/record-hygiene` is present, run the locked session-start sweeps, and install approved tools |
| `fm-startup-network.sh`  | Run session start's network checks and inactive-outcome scan off its blocking path, retaining reports and durable findings |
| `fm-fleet-sync.sh`       | Refresh project clones and configured live checkouts with safe fast-forwards, self-heals, `STUCK:` reports, branch pruning, bounded recovery from an orphaned `.git/packed-refs.lock`, the post-merge `--settle-capture` form, and the watcher's scheduled run |
| `fm-live-post-update-job.sh` | Run one `post-update=detached` live-checkout post-update command for `fm-fleet-sync.sh` outside its process tree, and write the receipt the sync follows |
| [`fm-fleet-snapshot.sh`](../bin/fm-fleet-snapshot.sh) | Print structured fleet snapshots and home summaries |
| `fm-home-summary-refresh.sh` | Atomically publish this home's structured summary ledger                         |
| `fm-fleet-ledger.sh`     | Append the opt-in fleet activity ledger's records ([contract](fleet-ledger.md))      |
| `fm-ft-lease-renew.sh` | Renew this home's Fleet Tasks claim leases at each watcher heartbeat, and retire a claim the store reports gone |
| `fm-ft-orphans.sh` | Report rows filed only in Fleet Tasks that this markdown backlog lacks; read-only, and its retired `--file` refuses |
| `fm-fleet-view.sh`       | Render the fleet snapshot as a human Markdown view; `--compact` prints one line per worker, secondmate child and live captain call |
| `fm-bearings-snapshot.sh` | Project the bounded remote-ledger fleet snapshot to compact TOON; `--include-prs` adds live GitHub enrichment |
| `fm-bearings-board.sh`   | Build and arm the stable interactive `/bearings lavish` fleet board                  |
| `fm-atlas.sh` | Hand an `/atlas` build's ideas (up to seven) to bearings as captain holds, record the captain's picks and their measured results, and print the Atlas keep test |
| `fm-audit-ids.py` | Print each audit-id prefix's next free number past every earlier audit's records, and refuse an audit record whose ids an earlier audit already used, so audit ids stay unique |
| `fm-audit-landed-by.py` | Stamp each audit id a merged PR names into the audit's `decisions.json` (`landed_by` and a `landed` status), and write the next audit's prior-status table from the same search |
| `fm-noticed.sh` | File what an agent noticed outside its task, and its ideas, in the intake lane the Monday triage reads (no captain call) or, for a routine fix, as fleet work; list the intake, record a triage's snoozes and the captain's answers; file the closing idea line a finished task left and its noticed line on a second sighting, record what firstmate fixed or dropped on its own, list the calls waiting two weeks, and keep the not-yet-shown list the Monday triage reads, whose urgent (`--now`) rows the wake drain prints |
| `fm-noticed-intake-migrate.sh` | Move a main home's open idea and noticed captain holds into the intake lane, dry run by default, or restore them with `--reverse` |
| `fm-backlog-prune.sh` | The weekly backlog prune: its Monday slot, the list each board card offered, and the drops (dated reopenable closes) or one-week snooze its answer orders |
| `fm-lavish-link.sh`      | Print a Lavish session URL in its phone-openable form: the tailnet HTTPS origin `tailscale serve` publishes for its port; `--loopback-port` reads the same config the other way |
| `fm-lavish-url.sh`       | Capture a website into an armed Lavish review and route its feedback to a project backlog |
| `fm-lavish-patch.mjs`    | Apply, check, or remove firstmate's local Lavish chrome overlay (house dark colours, resizable Conversation panel, one-line bearings receipts, fullscreen board videos) |
| `fm-secondmate-reconcile.sh` | Queue Bearings reconcile requests for later supervision delivery and ask each mismatched home through its durable inbox with a per-home cooldown |
| `fm-update.sh`           | Guarded self-update of firstmate and local or remote secondmate homes, reconciling redundant divergence and classifying every live mate left on the target commit for restart or fallback nudge |
| `fm-secondmate-restart.sh` | Persist open conversational work, then restart eligible second mates or report the fallback outcome |
| `fm-secondmate-restart-lib.sh` | Shared second-mate restart capability and persistence-request contract |
| `fm-on.sh`               | Execute one tracked Firstmate command in a configured remote secondmate home, using its job worker except for the doctor bootstrap |
| `fm-remote-job-lib.sh`   | Shared bounded remote job queue, worker readiness, LaunchAgent contract, and filesystem-composed PATH |
| `fm-remote-job-worker.sh` | Long-lived remote queue worker for tracked `fm-*.sh` commands in the account runtime |
| `fm-remote-job-reap-orphans.sh` | Stop remote job workers left running by a pruned code root, never one whose checkout still exists |
| `fm-remote-doctor.sh`    | Check, and with `--fix` repair, one remote account's [second-mate readiness](remote-secondmates.md#readiness-repair-and-the-human-steps) |
| [`fm-backlog-handoff.sh`](../bin/fm-backlog-handoff.sh) | Move queued backlog items into a secondmate home; its header owns route-specific wake outcomes and retries |
| `fm-backlog-receive.sh`  | Idempotently ingest one confined remote handoff outbox through tasks-axi             |
| `fm-captain-hold.sh`     | Hold tasks for the captain with a reversible or arjun-only kind, record the captain's answers, gate investigation completion, settle declared holds from forge PR evidence, and report record divergence between the status log and the backlog |
| `fm-mate-calls.sh`       | Hold each secondmate's captain call once in the main backlog under its task id, deliver the answer recorded there to the secondmate's own hold, and retire the row when the secondmate settles the call itself (docs/secondmate-parent-channel.md) |
| `fm-decision-hold.sh`    | One-release compatibility shim mapping the retired decision commands onto fm-captain-hold.sh |
| `fm-ask-freshness.sh`    | Check, when the opt-in freshness gate is enabled, that every triage-report row's timestamp is within the allowed age before the row becomes a captain ask |
| `fm-brief.sh`            | Scaffold ship (explicit `--mode`, plus the project's registered `--forge` and `--pr`), scout (`--read-only` for one that files and attests nothing), secondmate-charter, and Herdr-lab briefs, with Captain's intent and Firstmate spec subsections on ship/scout |
| [`fm-dod-lib.sh`](../bin/fm-dod-lib.sh) | Own ship/scout worker role scope, ship definitions of done, the named-head reachability gate on ship `done:` acceptance, and the no-mistakes `--intent` contract |
| `fm-brief-heading-lib.sh` | Single owner of reading a brief's sections, shared by the `--intent` contract, spawn and promotion validation, and `fm-dispatch-resolve.sh` |
| `fm-herdr-claude-resume.sh` | Claude `SessionStart` hook that reports a Firstmate agent's full launch as its Herdr resume command |
| `fm-herdr-lab.sh`        | Provision and guardedly operate an isolated, never-default Herdr lab session         |
| `fm-herdr-lab-viewer.py` | The pty engine behind `fm-herdr-lab.sh viewer`: one real foreground Herdr client on a non-zero window grid |
| `fm-hc-lab.sh`           | Provision and guardedly operate an isolated, never-default herdr-core (`hc`) lab session with a fleet-state tripwire and a serve/hold daemon sweep |
| `fm-lab-home.sh`         | Mint disposable lab homes and manage their isolated tmux socket directories       |
| `fm-live-lab.sh`         | Build and operate a disposable live supervision lab; see its header for usage and readiness contract |
| `fm-install-herdr.sh`    | Install CI's exact-version Herdr pin with official asset URL, SHA-256, and protocol checks |
| `fm-install-hc.sh`       | Install the pinned, checksum-verified herdr-core (`hc`) build used by the tests-hc lane and operators |
| `fm-install-treehouse.sh`| Install CI's exact-version Treehouse pin for real-Herdr E2E that needs spawn worktrees |
| `fm-herdr-ci-cleanup.sh` | Snapshot and tear down only job-owned `fm-lab-*` sessions in the Herdr CI lane       |
| `fm-hc-ci-cleanup.sh`    | Snapshot and tear down only job-owned `fm-hclab-*` sessions in the herdr-core CI lane |
| `fm-rex-marks.sh`        | Opt-in: turn each Rex task's latest status into one badge and notification on its pane, plus validation progress and an optional tint (`plan`, `sync`, `clear`); the watcher runs `sync` each poll while the option or a cached record exists, and cleanup runs `clear` |
| `fm-osc7501.sh`          | Launch-driven [OSC 7501 worker status bridge](configuration.md#osc-7501-worker-status-reporting); its header owns commands and reporting rules |
| `fm-test-run.sh`         | Behavior-test runner: selection, portable lanes, bounded concurrency, budgets, coverage guard, timing/JSON; refuses to execute in the repository primary checkout when `FM_TASK_ID` marks a task worker |
| `fm-ci-budget-warn.sh`   | Emit a warning-only annotation when a CI lane's measured command time crosses twenty minutes |
| `fm-test-isolation-proof.sh` | Concurrent isolation harness and portable candidate set owner |
| `fm-ensure-agents-md.sh` | Manually initialize project agent-memory files (see the helper's header and help) |
| `fm-capacity.sh`         | Report of open lanes against the optional `config/lane-capacity` target, or a measured `auto` budget, and host headroom for queued-work dispatch; `--publish` writes this home's `state/lane-capacity.json`, and `--spawn-gate` is the opt-in spawn check |
| `fm-lane-vitals-lib.sh`  | Read-only host vitals and per-lane process attribution behind `fm-capacity.sh`'s auto budget (Linux, macOS, the Windows host from WSL2, and native Windows under Git Bash/MSYS) |
| `fm-guard.sh`            | Warn on primary-checkout tangles, main-session pending wakes, and unhealthy supervision |
| `fm-primary-scope-lib.sh` | Shared task-worker exclusion and marker-or-plain-checkout primary-home predicate for tracked hooks |
| `fm-session-lock-lib.sh` | Shared session-lock ownership from harness ancestry, a trusted Claude session id, on Windows/Git Bash a published harness pid, or an agy rewaker's secret-bound delegate in a `config/agy-async` home, for fm-lock.sh and the Claude Stop auto-arm, plus the reclaim verdict recovery callers apply, the ps-free identity fallback behind it, and the read-only lock inspection behind `fm-lock.sh status` and `fm-inbox.sh ready` |
| `fm-procinfo.py`         | Read one pid's ppid, comm, and args through macOS kernel syscalls when the `ps` binary cannot execute |
| `fm-claude-stop-autoarm.sh` | Claude Stop/StopFailure `asyncRewake` hook; see [watcher continuity](watcher-continuity.md#claude-stop-hook) |
| `fm-turnend-guard.sh`    | Shared primary turn-end guard predicate so no turn ends blind (docs/turnend-guard.md) |
| `fm-turnend-guard-grok.sh` | Grok Stop-hook adapter for the primary turn-end guard                              |
| `fm-progress-sweep.sh`   | Read-only predicate naming this home's backlog items that are idle with no typed reason, for the heartbeat's `progress-orphan` wakes in a home with `config/progress-sweep` |
| `fm-kimi-turnend-hook.sh` | Surgically install or remove Kimi's guarded global crew turn-end hook                |
| `fm-arm-pretool-check.sh` | Stable PreToolUse transport for the watcher-arm command policy (docs/arm-pretool-check.md) |
| `fm-arm-command-policy.mjs` | Semantic owner of the watcher-arm PreToolUse policy (docs/arm-pretool-check.md)   |
| `fm-subagent-pretool-check.sh` | Primary-home delegation-shape PreToolUse guard (docs/subagent-guard.md) |
| `fm-digest-read-check.sh` | Claude-only forced read of a session-start digest cut to a preview, and of a full start's saved supervision instructions (docs/sessionstart-nudge.md) |
| `fm-question-pretool-check.sh` | Primary-home PreToolUse guard allowing a blocking question tool while the fleet needs supervision only for a present captain whose keeper can keep supervision running, and refusing a picker that carries a link |
| `fm-question-keeper.sh`  | Claude async PreToolUse hook that keeps the supervision host parked and holds main's closes while a captain question is open (docs/supervision-host.md) |
| `fm-question-call.sh`    | Files each question of an allowed helm picker as one held captain call Launchpad shows, and records the picker's answer on it through the keyed intake, so the first answer wins (docs/captain-hold-lifecycle.md) |
| `fm-question-lib.sh`     | Shared blocking-question names, captain-presence window, and open-question, held-close, and answered records |
| `fm-supervision-instructions.sh` | Render the session-start primary-harness supervision block, its saved copy and short form, or the one-line repair instruction |
| `fm-home-seed.sh`        | Transactionally provision a local secondmate home and maintain `data/secondmates.md` |
| `fm-remote-home-seed.sh` | Register and provision a whole secondmate home on an SSH-reachable host              |
| `fm-remote-readiness-lib.sh` | Shared remote second-mate readiness gate: check and, when needed, repair then re-check through `fm-remote-doctor.sh` |
| [`fm-project-origin-lib.sh`](../bin/fm-project-origin-lib.sh) | Accepted origin-form owner shared by both remote provisioning boundaries |
| `fm-spawn.sh`            | Spawn crewmates, scouts, `id=repo` batches, and secondmates on the resolved harness and runtime backend |
| [`fm-approval-failover.sh`](../bin/fm-approval-failover.sh) | Save a captain-approved managed-approval fallback and recover a worker after observed defeated bypass |
| `fm-git-strip-ai-trailers.sh` | Strip known AI commit trailers at commit-msg time and install that hook, plus any forge=external push guard, for a fleet launch |
| `fm-git-push-guard.sh`  | Refuse a forge=external task's pushes to the shared origin and of task-prefixed branches, and write its per-task guard record ([design](external-review-forge.md)) |
| `fm-backend.sh`          | Runtime-backend selection, meta helpers, selector resolution, and operation dispatch |
| `fm-backend-hometag-lib.sh` | Shared per-installation home-tag derivation for zellij tab, cmux workspace, and tern session titles |
| `fm-composer-lib.sh`     | Single fleet-wide owner of composer shapes, capability-aware screen classification, and verdicts |
| `fm-agent-process-lib.sh` | Backend-neutral harness-process name classifier shared by recovery-grade adapters |
| `fm-agy-process-lib.sh` | agy (Antigravity CLI) process identity shared by harness detection, the session-lock ancestry walk, and agent liveness |
| `fm-abacusai-lib.sh` | Abacus AI CLI worker adapter: per-task hook settings, the launch screen gate, and the version-pinned interrupt screen read (crewmate and scout only) |
| `fm-abacusai-exec.sh` | Launch boundary for an Abacus AI CLI worker, run in the worker's pane before it replaces itself with `abacusai` |
| `backends/tmux.sh`       | Verified tmux session-provider adapter                                               |
| `backends/herdr.sh`      | Herdr session-provider adapter with its own required CI lane                         |
| `backends/zellij.sh`     | Experimental zellij session-provider adapter                                         |
| `backends/orca.sh`       | Experimental Orca backend adapter owning both worktree and terminal                  |
| `backends/cmux.sh`       | Experimental cmux session-provider adapter                                           |
| `backends/paseo.sh`      | Experimental Paseo session-provider adapter                                          |
| `backends/rex.sh`        | Experimental Rex session-provider adapter                                            |
| `backends/t3code.sh`     | Experimental T3 Code adapter driving the agent session through `fm-t3-mcp.mjs`       |
| `backends/tern.sh`       | Experimental tern session-provider adapter                                           |
| `backends/hc.sh` | Experimental herdr-core (`hc`) session-provider adapter |
| `backends/herdr-agent-view.py` | Set or clear Firstmate's project-group agent view on a Herdr control socket |
| `backends/rex-eventwait.lua` | The Rex adapter's bounded event reader, run inside `rex do` |
| `fm-config-push.sh`      | Push declared inherited local material to live local or remote secondmates and send the placement-specific config reread when changed |
| `fm-project-mode.sh`     | Resolve a project's registered delivery posture, forge binding, PR-text binding, draft-until-ready token, or ship-branch prefix from `data/projects.md` for fleet sync, home seeding, the Definition of done's draft wording, and the forge and PR-text agreements a ship spawn or scout promotion applies, or list every project's bracket tokens for session start's cross-home posture-drift check |
| `fm-forge-detect.sh`     | Propose a clone's forge binding from its origin remote for project-add intake, never recording it |
| [`fm-merge-local.sh`](../bin/fm-merge-local.sh) | Fast-forward a `local-only` task's local landing branch (its recorded base branch, else the default branch) to the approved recorded commit |
| `fm-review-diff.sh`      | Review a crewmate branch or resolved PR head against the authoritative base          |
| `fm-marker-lib.sh`       | Compatibility entry point for the from-firstmate carrier owned by `fm-operational-input.sh` |
| `fm-task-inbox-lib.sh`   | Single owner of durable steering-inbox records, acknowledgement, doorbells, and the delivery-attempt ladder |
| `fm-pending-reply-lib.sh` | Parent-owned secondmate pending-reply expectations, recovery, and keyed escalation lifecycle |
| `fm-secondmate-report.sh` | Optional helper that resolves the parent channel itself and appends a correlated status or document-pointer report, with opt-in child results ([configuration](configuration.md#correlated-reply-child-state-configreply-child-state)) |
| `fm-extension.mjs`       | Bind, inspect, verify, and strictly invoke trusted external process-event adapter packages |
| `fm-extension-launch-barrier.mjs` | Publish one exact static core-owned invocation group before package code runs |
| `fm-t3-mcp.mjs`          | T3 Code `/mcp` client: captain-run sign-in, capability gate, and the thread verbs the t3code adapter calls (docs/t3code-backend.md) |
| `fm-t3-answer.sh`        | Read or answer a recorded T3 worker's pending questions                              |
| `fm-t3code-codex-env.sh` | Manage the T3 environment overlay on tracked Codex project configuration              |
| `fm-extension.sh`        | Expose extension binding commands through the tracked shell and remote-home command boundary |
| `fm-procevent.sh`        | Register, supervise, capture, classify, acknowledge, and safely retire built-in or explicitly bound process-event sources |
| `fm-procevent-remote-reply.sh` | Relay the remote-secondmate status stream through non-destructive process-event deltas |
| `fm-procevent-quota.sh`  | Wake Firstmate when tracked quota drops below a threshold, is exhausted, or cannot be polled |
| `fm-procevent-when.sh`   | Fire a trust-bound deterministic action at most once when its registered condition holds, then wake with the outcome; `wait` is the one foreground in-turn wait |
| `fm-gate-refuse-lib.sh`  | Shared gate-context lifecycle boundary for real and lab homes                      |
| `fm-watch-arm.sh`        | Verified home-scoped watcher arm wrapper with loud cycle endings and bounded lifecycle ledger |
| `fm-codex-stop-park.sh`  | Register native Codex sessions under the [Stop park configuration](configuration.md#codex-native-stop-park-configcodex-stop-park) and park supervision in the asynchronous Stop hook, delivering wakes through the native thread queue |
| `fm-watch-checkpoint.sh` | Run one bounded foreground watcher checkpoint for Codex-style supervision            |
| `fm-watch.sh`            | Singleton-safe watcher: absorb benign wakes, detect stalled local-secondmate wake queues, and exit on actionable ones |
| `fm-watch-doorbell.sh`   | Shared producer helper for [fast watcher wake](configuration.md#fast-watcher-wake-configwatch-fast-wake) |
| `fm-watch-key-lib.sh`    | Shared per-window watcher marker identity for the watcher and away daemon             |
| `fm-inactive-reconcile.sh` | Reconcile long-inactive direct crewmate terminal outcomes without forge access |
| `fm-account-drain.sh`    | Opt-in two-account Claude drain: the helm account-move check and self-handover, the both-accounts-low spawn answer, and the other accounts a review at its usage limit moves to |
| `fm-afk-contract.sh`     | Own the away-or-quiet record's posture, schema, entry, read-back, archive, and cross-subsystem authority lock |
| `fm-afk-start.sh`        | Run the common sourceable away-mode daemon entry in the foreground                      |
| `fm-afk-launch.sh`       | Own away/quiet entry (same-turn record write, then read-back), exit, rollback, and any backend terminal lifecycle |
| `fm-afk-return.sh`       | Own deterministic return shutdown, the return brief, catch-up evidence, and the firstmate-actionable blocker gate |
| `fm-supervisor-target-lib.sh` | Resolve the shared supervisor target and backend for the daemon and launcher       |
| `fm-supervise-daemon.sh` | Presence-gated away-mode sub-supervisor: self-handle routine wakes, guard injection by the detected primary harness, escalate batched digests, alert on failed delivery |
| `fm-crew-state.sh`       | Print one deterministic current-state line for a crew                                |
| `fm-progress.sh`         | Print a fast read-only progress projection of the helm and its direct reports (phase, time in phase, busy, step n/m, and a secondmate's children from its cached summary) for a polling display |
| `fm-nm-run-lib.sh`       | Single owner of shared no-mistakes run-attribution primitives and rules             |
| `fm-pipeline-spend.sh`   | Attribute a task's no-mistakes pipeline spend to the task and keep it in the private spend ledger |
| `fm-tangle-lib.sh`       | Shared default-branch resolution and primary-checkout tangle classification          |
| `fm-timeout-lib.sh`      | Single owner of hard-bounded command execution and its fallback watchdog |
| `fm-timing-lib.sh`       | Single owner of the deferred network stage's per-step elapsed-time records, inert unless a run asks for them |
| `fm-supervision-lib.sh`  | Shared in-flight-work-without-fresh-watcher-beacon predicate                         |
| `fm-ff-lib.sh`           | Shared guarded fast-forward/reconcile helper for origin pulls and secondmate syncs, with durable divergence markers |
| `fm-lock-lib.sh`         | Shared "is this git lock provably abandoned?" proof used by teardown and fleet-sync   |
| `fm-config-inherit-lib.sh` | Shared primary-to-secondmate inherited local-material propagation and config-reread delivery |
| `fm-tasks-axi.sh`        | Run `tasks-axi` against this home's backlog from any working directory               |
| `fm-tasks-axi-lib.sh`    | Shared backlog-backend selector and `tasks-axi` compatibility probe                  |
| `fm-backlog-owner-lib.sh` | Single owner of a backlog row's `Owner:` record (arjun or fleet): values, kind default, read and rewrite |
| `fm-backlog-read-lib.sh` | The one read seam for scripts that parse the backlog file: `data/backlog.md`, or a fleet-tasks home's markdown snapshot of the store; and the translation between a captain call's `options_json` and its hold-reason prefix |
| `fm-backlog-row-lib.sh` | Single owner of a backlog row's shape: the four hold kinds and their dates, undated titles, and the `Due:`, `Batch:`, `Asked:` and `Covers:` lines |
| `fm-asks.sh`             | List the asks open with Sapna or Sunita with their age, and settle one when its row closes: tell Nova for Sapna's, send nothing for Sunita's |
| `fm-backlog-prune-lib.sh` | Single owner of which backlog rows the weekly prune proposes and of the drop note a pruned row carries |
| `fm-backlog-transition-lib.sh` | Pair task-record changes with their backlog transitions and replay interrupted closes |
| `fm-quota-axi-lib.sh`    | Shared `quota-axi` compatibility floor and quota snapshot schema validation           |
| `fm-credential-source-lib.sh` | Single owner of the declared credential-source schema and its adapters, read by `fm-dispatch-resolve.sh` and checked by `fm-bootstrap.sh` |
| `fm-quota-choose.sh`     | Choose the first candidate with known positive quota from an ordered harness:model list |
| `fm-quota-snapshot.sh`   | Dispatch quota read from the pinned Claude worker account, falling back to `claude -p /usage` when quota-axi cannot measure it |
| `fm-vendor-auth-probe.sh`| Run one hard-bounded, non-destructive authentication probe of a named vendor CLI and report the fact |
| `fm-wake-drain.sh`       | Present and acknowledge the current actor's claimed wake rows alongside status, outcome-backstop, decision, divergence, supervision-host outcome, recovery, and supervision checks |
| `fm-wake-grant.sh`       | Serialize Pi supervision-branch wake-row claim activation, publication, release, and deactivation |
| `fm-wake-lib.sh`         | Shared durable wake queue, recovery generations, portable locks, and watcher identity/health helpers |
| `fm-path-lib.sh`         | Fork-free `dirname`/`basename` equivalents with no source-time side effects             |
| `fm-trap-lib.sh`         | The bash 5.2 stop-trap close line, `FM_TRAP_SUBST_CLOSE`, with no source-time side effects |
| `fm-treehouse-storage-lib.sh` | Resolve the user's shared Treehouse pool storage for the live lab and real-Treehouse test helpers |
| `fm-classify-lib.sh`     | Shared wake classification, durable keyed-decision folds and scans, unread status selection, home-owned status-append ranges, and bounded latest-event snapshots |
| `fm-send.sh`             | Steer a task via a durable inbox record plus doorbell, or send a supported key or typed harness invocation through the recorded backend |
| `fm-branch-prompt.sh`    | Emit the shared supervision branch's byte-stable system prompt ([pi-supervision-branch.md](pi-supervision-branch.md), [supervision-host.md](supervision-host.md)) |
| `fm-branch-outcome.sh`   | Own the supervision branch's append-only outcome store, cursors, bounded status-coverage indexes, and session-start replay |
| `fm-lease.sh`            | Claim, release, inspect, and sweep per-task supervision leases                       |
| `fm-lease-lib.sh`        | One owner of the supervision lease contract and the main-only role-partition guards  |
| `fm-control.sh`          | Agent lifecycle control plane: allowlisted `interrupt`, `exit`, and transactional `relaunch` verbs for an exact task id ([agent-control.md](agent-control.md)) |
| `fm-control-lib.sh`      | One executable owner of the control-plane verb allowlist, per-harness interrupt/exit mechanics, per-backend capability, and the endpoint-absence proof both `exit` and `relaunch` read |
| `fm-busy-lib.sh`         | Single owner of the semantic busy-state contract: verdicts, source attribution, per-harness sources, and the optional Pi model-stream evidence and ordering contract |
| `fm-busy-event.sh`       | The only writer of task busy and progress evidence under the contract in `fm-busy-lib.sh`; its header and help own lifecycle and optional stream operations |
| `fm-inbox-posttool-hook.sh` | A Claude ship or scout's PostToolUse hook: announce each waiting steering-inbox record once as context on the next tool result, so a busy worker sees a steer mid-turn |
| `fm-tmux-lib.sh`         | Shared tmux pane primitives for composer capture, verified submit, and the submit-time busy check |
| `fm-peek.sh`             | Print a bounded tail of a crewmate endpoint                                          |
| `fm-check-register.sh`   | Bind an intentional custom watcher check to its current bytes                       |
| `fm-check-unregister.sh` | Retire a custom watcher check and its trust binding by validated task id            |
| `fm-check-lib.sh`        | Validate custom-check registrations and prepare private execution snapshots          |
| `fm-tool-update-check.sh` | Report watched tooling with an update available, and updates installed but left inert by PATH order |
| `fm-startup-growth-check.sh` | Daily metadata-only growth check for startup memory and tracked startup/instruction surfaces |
| `fm-usage-warner.sh`     | Opt-in macOS threshold warner that notifies once when a configured Claude usage window crosses its percentage |
| `fm-pr-lib.sh`           | Own canonical task and PR validation, the branch-to-PR lookup shared by teardown and the PR health monitor, plus private atomic PR-poll publication, merge-notification identity, and retirement |
| `fm-pr-poll.sh`          | Provide the byte-static watcher program for validated pull-request, merge-request, and Gerrit-change poll sidecars; reports merged or post-ready degradation for GitHub checks, GitLab head pipelines, and merge-train drops (see [GitLab merge watch](gitlab-merge-watch.md)) |
| `fm-contributions.sh`    | Observe owned contributions, retain exact-head judgments, measure required actors, and wake on maintainer signals plus opted-in issue replies or configured review-bot signals |
| `fm-pr-health.sh`        | Opt-in: enroll owned PRs; wake once per latest commit for conflicts, failing checks, and author actions; record maintainer-gated CI and missing required reviews without waking the task, using GitHub notifications plus a fallback sweep. Each further report needs its own config file (see [configuration.md](configuration.md#pr-health-monitor-configpr-health-monitor)) |
| `fm-pr-follow.sh`        | Opt-in: record PRs and merge requests the captain explicitly asked to follow, then write each state change as one direct transcript line without a model turn (see [configuration.md](configuration.md#explicit-pr-follows-configpr-follow)) |
| `fm-park.sh`             | Park a ship lane whose PR or MR only awaits human review from a verified clean state, relaunch a fresh worker on review activity, and clean it up on merge (see [configuration.md](configuration.md#park-on-review)) |
| `fm-pr-check.sh`         | Record validated task `pr=` and `pr_head=` values, then atomically arm a static merge poll that also wakes on degraded ready PR/MR states (GitHub checks, GitLab pipelines, and merge-train drops) when `config/pr-degraded-watch` is present, or with `--also <repo>` record a companion PR alone; refuses GitHub drafts and persistent secondmate records (see [architecture.md](architecture.md)); `scan`, run by the watcher's check sweep when `config/pr-register-scan` is present, records the PR of a task's ready `done:` line, including one ending in a captain step, when no `pr=` exists, its matching poll is missing, or it replaces one its status log named |
| `fm-review-check.sh`    | Record a forge=external task's validated `review=` and `review_head=` without arming a merge watch ([design](external-review-forge.md)) |
| `fm-external-review-lib.sh` | Shared readers for the forge=external review tool adapter, ready-URL pattern, backup remote, and remote URLs |
| `fm-pr-merge.sh`         | Record PR metadata, merge a task's canonical full GitHub, GitLab, or Forgejo URL, or a URL alone from a direct session no task records, through the same live gates, ending a GitHub direct run with what the forge reads back and how the change goes live, refuse a Gerrit change because firstmate never submits one, refuse a code-changing GitHub PR without a recorded code review, refuse a GitHub PR whose merge would undo a commit its base already holds and check the merged commit for the same, refuse a PR whose scaffold brief asks for a `Class:` line its body lacks (while away, `--add-class` adds that one line), hold a PR marked a one-way door for the captain's word, update a GitHub PR that is only behind its base from that base and re-check it before merging, admit the attended supervision branch only for its standing merge class, then refuse an outcome it cannot prove landed or queued |
| `fm-later-rulings.sh`    | List the captain rulings dated on or after a ship's recorded approval, as an advisory read beside its landing |
| `fm-home-patch.sh`       | Record a ship's home-file change as one diff in `data/<id>/home-patch.md`, show it with a verdict, and apply it once to the home's `data/` or `config/` after the ship's PR lands |
| `fm-pr-close.sh`         | Close a GitHub PR firstmate retires unmerged and delete its head branch on GitHub only when it is firstmate's own, in the base repository, and still at the PR's head; never touches a local branch |
| `fm-capture-land.sh`     | Land one skill-capture PR of a `capture=` live checkout's project: refuse any other PR or a stale one, record a minimal task, give an unreviewed PR its code review and record, merge through `fm-pr-merge.sh`, settle and fast-forward the live checkout, and close the record |
| `fm-capture-autoland.sh` | Land a green skill-capture inbox note whose subject tag `config/capture-autoland` opts in, through `fm-capture-land.sh`, acknowledging it on success and announcing it with the failure otherwise |
| `fm-code-review.sh`      | Tell whether a GitHub PR is exempt (a low review tier from the fleet's `risk-tier --review`), run the headless cross-family gate review (the other model family than the PR's author, both families on a high tier, with the merge-gate focus and the base branch's `REVIEW.md`) and post its findings to the PR, report whether its current diff carries a code review record (stating any gate change it makes), post that record, publish the `review` commit status at its head, and grant one round past the cap on a recorded captain decision |
| `fm_review_loop.py` | Plan a [bounded review](fork-decisions/2026-12-12-bounded-review.md) from trusted run and extension comments, current risk and patch identity. Used by `fm-code-review.sh`. |
| `fm-pr-state.sh`         | Read-only: print one line per GitHub pull-request blocker it can see, reporting on checks that have reported rather than verdicting merge-readiness |
| `fm-pr-reviewers.sh`     | Read-only: suggest reviewers from GitHub's own author mapping of recent commits on a pull request's changed files, never requesting one |
| `fm-merge-outcome-lib.sh` | Publish a confirmed merge's durable, role-routed supervision outcome                 |
| `fm-pr-revert-lib.sh` | Decide, through GitHub's REST API, whether a merge or a merged commit undoes a commit its base branch already holds |
| `fm-pr-class-lib.sh` | Single owner of a ship PR body's `Class: <word>` effort line: its words and what each covers, its reading, and the brief marker that makes the merge require it |
| `fm-effort-split.sh` | Read one ISO week's merged PRs across the registered projects by `Class:` line, by count and capped lines against the effort target, and print the Monday sweep's one line |
| `fm-scorecard.sh` | Read-only: print the audit feedback loop's scorecard line from this home's backlog, first sightings and newest audit board, with the queued backlog against the deep-sweep cap |
| `fm-merge-authority-lib.sh` | Resolve merge authority at the gate, persist it against the accepted canonical PR, and identity-check its later poll consumption |
| `fm-parent-channel-lib.sh` | Resolve a secondmate home's parent channel and append a captain-facing outcome line to it at most once |
| `fm-promote.sh`          | Promote a scout task in place to a protected ship task with an explicit delivery mode, write the ship instructions carrying that mode's definition of done, and supersede the task's brief so a later relaunch cannot revive stale scout delivery text |
| `fm-teardown.sh`         | Fail-closed teardown: return landed ship worktrees, require completed scout deliverables, retire secondmate homes |
| `fm-claude-rc-archive.sh` | Find a Claude task's Remote Control session entries and archive them after teardown closes its endpoint, best effort |
| `fm-harness.sh`          | Detect the running harness, resolve crew or secondmate harness, model, and effort, and validate the native-only `ultra` effort |
| `fm-lock.sh`             | Per-home firstmate session lock                                                      |
| `fm-x-lib.sh`            | Shared Relay config, relay, and reply-threading helpers                              |
| `fm-x-poll.sh`           | One bounded Relay poll: stash newly offered mentions, emit their once-only wake, and raise queued public-followup rejection wakes at least once |
| `fm-x-reply.sh`          | Post or dry-run preview a composed Relay reply or follow-up                          |
| `fm-x-dismiss.sh`        | Dismiss a skipped Relay mention at the relay without replying                        |
| `fm-x-link.sh`           | Link a spawned task to its originating Relay mention in task meta                    |
| `fm-x-followup.sh`       | Detect, post, and cap completion follow-ups for a Relay-linked task                  |
| `fm-public-followup-lib.sh` | Shared Relay gate, mirrored deliverable validation, open-loop state, locking, and private transport paths |
| `fm-public-followup.sh`  | Brief, reconcile, and deliver typed public commitments, surface refusals, then rechain or retire retained loops |
| `fm-public-followup-emit.sh` | Validate and report one typed terminal work result into its owning home, or stage it when that home is remote |
| `fm-public-followup-collect.sh` | Read and retire the typed terminal results a remote work home staged for the home that owes the public reply |
| `fm-google-workspace.sh` | Operate Arjun's per-account Google Workspace instances: paths, consent, verification, runtime wiring, revocation ([google-workspace-access.md](google-workspace-access.md)) |
| `fm-google-workspace-auth.py` | Drive one Google consent ceremony or verifying read, reporting the account that actually signed in |
| `fm-google-workspace-wizard.sh` | Walk the captain through the attended Google Cloud, consent, and per-account sign-in steps |
| `fm-inbox.sh`            | The captain's out-of-band capture surface: queue a note (optionally idempotent by request id), acknowledge a producer-marked no-action note or open-alert repeat without a wake, announce or repair its wake, record a durable primary reply, list unacknowledged notes oldest first, re-wake firstmate daily for each, and emit bounded receipts and primary-readiness JSON |
| `fm-mail.sh`             | General-purpose mail plane: read unseen IMAP mail, send one SMTP message, or surface new mail as a `check` wake via `poll` (configuration in the home's gitignored `.env`) |
| `fm-mail.py`             | The IMAP/SMTP engine behind `fm-mail.sh` |
| `fm-mail-check.sh`       | Standing received-mail poll: `arm` registers a watcher check that runs `fm-mail.sh poll` on the watcher cadence (new mail still wakes via the poll; the check's own line also wakes unless the poll is a proven no-op), `disarm` removes it |
| `fm-voice-relay.py`      | Hold the spoken conversation on this host, answer from the records, and hand real work to `fm-inbox.sh` ([voice-relay.md](voice-relay.md)) |
| `fm-voice-client.py`     | The laptop end of the spoken interface: capture, playback, and turn timing over SSH; audio devices unverified |
| `fm_voice_frame.py`      | The wire format both machines share, copied to the laptop beside the client          |
| `fm_voice_records.py`    | What a spoken answer may read, and the handover that queues real work                |
| `fm_voice_live.py`       | The relay's GPT-Live model end: one session held across turns, interruptible ([voice-relay.md](voice-relay.md)) |
| `backends/herdr-eventwait.py` | Subscribe to a Herdr session's native agent-status stream and print one projected line per event |
| `backends/herdr-workspace-move.py` | Send one presentation-only `workspace.move` request to a Herdr control socket |
| `fm-agents-md-budget.sh` | Fail when the non-ignored `AGENTS.md` chain (root plus every nested one) exceeds Codex's shared project-doc byte budget minus a safety margin |
| `fm-agy-trust.sh` | Pre-register Antigravity CLI workspace trust for a task worktree before an agy spawn |
| `fm-agy-rewake.sh` | Own one detached watcher cycle for an agy primary opted into `config/agy-async` and deliver its close back into the session |
| `fm-primary-boot.sh` | Restore an opted-in Linux home's Claude primary and monitoring in an explicit Herdr session after boot |
| `fm-allocation-lib.sh` | Own the task allocation-ownership contract for reused worktree and home pool slots |
| `fm-backlog-overdue.sh` | Wake firstmate, weekly while it lasts, for a queued backlog item whose date gate lapsed without a dispatch or answer, and move a missed place day's errands to the next day there |
| `fm-branch-dispatch.mjs` | Command-line entry to supervision-branch wake dispatch for a non-Pi supervision host |
| `fm-branch-report.sh` | Record one handled fleet event from a supervision-host branch session in the durable outcome store |
| `fm-cd-command-policy.mjs` | Decide whether a shell command persistently changes the primary firstmate shell's directory |
| `fm-cd-pretool-check.sh` | PreToolUse transport for the cd-guard command policy |
| `fm-ci-plan.sh` | Plans the behavior scripts and lint roots a pull request touches, or the full suite with a reason, and gates each CI check on that plan |
| `fm-claude-token-exec.sh` | Hand a pinned Claude worker the launching session's own setup-token from a consume-once private file, then run the worker |
| `fm-claude-store-prune.sh` | Remove Claude store project entries whose paths no longer exist - every one by hand after a dated backup, with a `--dry-run` listing, or one retired launch directory at teardown |
| `fm-claude-trust.sh` | Pre-register Claude Code workspace trust for a task worktree or secondmate home before a claude spawn |
| `fm-contributions.jq` | Projection used by `fm-contributions.sh`, whose header owns the record contract |
| `fm-cursor-lib.sh` | Resolve the Cursor executable and identify Cursor processes |
| `fm-devin-config.sh` | Write a private Devin worker config that preserves the user's settings and hooks |
| `fm-dispatch-resolve.sh` | Resolve one dispatch profile from a task brief through the opt-in typesafe.ai model |
| `fm-doc-audience-check.sh` | Validate the tracked documentation audience inventory, setup routing, local links, and this index's one row per `bin/` file |
| `fm-env-lib.sh` | Shared one-key accessor for `.env`-style files |
| `fm-fork-decisions.sh` | Check the one-file-per-record fork decisions under `docs/fork-decisions/` and print their fork-patch rows as one table |
| `fm-gemini-lib.sh` | Identify Gemini CLI processes |
| `fm-herdr-session-cleanup.sh` | Retire stale restored-shell Herdr presentation children at locked session start |
| `fm-hook-host-lib.sh` | Tell which harness delivered a Claude-shaped hook payload |
| `fm-host-mirror.sh` | Carry the captain dialog to the supervision host's engine session on attended wakes |
| `fm-install-actionlint.sh` | Install CI's pinned, checksum-verified actionlint build |
| `fm-install-shellcheck.sh` | Install CI's pinned, checksum-verified ShellCheck build |
| `fm-jev-mem-guard.py` | Audit host memory and swap pressure across multi-agent seats |
| `fm-jev-mem-guard.sh` | Wrapper for the Jev memory and swap thrashing guard |
| `fm-landed-lib.sh` | Shared rule for which backlog rows belong in Recently Landed |
| `fm-line-cap-lib.sh` | Shared per-line cap for agent-facing digest lines |
| `fm-lint-stop-traps.sh` | Fail a HUP, INT or TERM trap in `bin/` that bash 5.2 can lose |
| `fm-lint-workflows.sh` | Run pinned actionlint over every GitHub workflow |
| `fm-lint.sh` | Single owner of firstmate's ShellCheck lint definition for CI and the pre-push gate |
| `fm-merge-command-policy.mjs` | Decide whether a shell command merges a PR directly through the GitHub CLI instead of `fm-pr-merge.sh` |
| `fm-merge-pretool-check.sh` | PreToolUse transport for the merge-guard command policy |
| `fm-procevent-extension-capture.pl` | Capture and hand off a process-to-event extension result for `fm-procevent.sh` |
| `fm-procevent-lavish.sh` | Lavish adapter for the process-to-event runner: classify and read captured results |
| `fm-procevent-lib.sh` | Shared identity, ownership, capture, and publication rules for the process-to-event runner |
| `fm-push-transition-lib.sh` | Own the watcher's native push-transition escalation |
| `fm-remote-delta-read.sh` | Blocking, non-destructive delta read of a remote secondmate append-only log |
| `fm-remote-entrypoint.sh` | Fixed remote SSH entrypoint that validates and runs one tracked `bin/fm-*.sh` for `fm-on.sh` |
| `fm-remote-file.sh` | Path-confined remote file transfer for `fm-on.sh` |
| `fm-remote-herdr-guard.sh` | launchd target that makes the Aqua login session own the fm-remote Herdr server |
| `fm-remote-herdr-owner-lib.sh` | Discover a Herdr socket's owner and whether it was born in the Aqua login session |
| `fm-linux-slice-lib.sh` | Decide whether a Linux Herdr server or remote job worker starts in `firstmate.slice` under a lingering user manager |
| `fm-remote-home-provision.sh` | Provision the remote FM_HOME selected by the fixed remote entrypoint |
| `fm-remote-inherit-push.sh` | Push the declared inherited-material allowlist to one remote secondmate route |
| `fm-remote-inherit.sh` | Apply one inherited item inside the selected remote home |
| `fm-remote-secondmate-control.sh` | Host-local lifecycle control for a remote secondmate home |
| `fm-remote-secondmate-relaunch.sh` | Relaunch a remote secondmate on a new harness, model, or effort and republish its route record |
| `fm-secondmate-charter-lib.sh` | Extract a secondmate's registry summary and scope from its charter |
| `fm-secondmate-liveness-lib.sh` | Shared persistent-secondmate endpoint liveness probing and recovery |
| `fm-secondmate-nudge-lib.sh` | Durable secondmate reread-nudge marker helpers |
| `fm-secondmate-parent-lib.sh` | Parse the parent binding written into a seeded secondmate home |
| `fm-secondmate-registry-lib.sh` | Parse `data/secondmates.md` records |
| `fm-sessionstart-cursor.sh` | Cursor session-open hook transport to `fm-sessionstart-run.sh` |
| `fm-startup-memory-budget-lib.sh` | Startup-memory budget primitives |
| `fm-startup-memory-budget.sh` | Read and report the local startup-memory budget |
| `fm-state-residue-sweep.sh` | Retire watcher bookkeeping for provably gone endpoints, task-keyed records, dead locks, lock owners and launch stamps nothing live references, and rotate supervision scratch files |
| `fm-state-archive.sh` | Move handled captain notes, and process-event rounds older than 30 days (a live source's newest round stays), from `state/` to `data/archive/state/<YYYY-MM>/`, deleting only an archived note's announcement marker |
| `fm-data-media-prune.sh` | Retention prune for torn-down, quiet tasks' `data/<task>/`: remove video, audio, and disk images when `config/data-media-retention-days` opts in, reapply the scratch rule when `config/data-scratch-retention-days` opts in, remove every non-text file of tasks torn down N days when `config/data-nontext-retention-days` opts in (a `--nontext` dry run, `--apply` by hand), and report the largest torn-down tasks when `data/` is over its size trigger, with a `--dry-run` listing; every locked session start starts it in the background and prints the last run's report |
| `fm-data-scratch-prune.sh` | Delete a task's reproducible scratch from `data/<task>/` at teardown - clean pushed nested checkouts, dependency folders, and tool binaries - keeping and naming any checkout with unlanded work, with a `--dry-run` listing |
| `fm-stow-cascade.sh` | Enumerate registered secondmates and their inputs for a `/stow` cascade |
| `fm-supervision-engine-lib.sh` | Choose the supervision host's headless engine and run one engine turn |
| `fm-supervision-host.sh` | Run the supervision host: watcher-cycle ownership plus a headless branch session beside a non-Pi primary |
| `fm-trace-context-lib.sh` | Opt-in W3C trace-context propagation for spawns |
| `fm-transition-lib.sh` | Backend-neutral agent-state transition shape and supervision policy |
| `fm-turnend-guard-cursor.sh` | Cursor `stop` hook for a primary session's turn-end supervision |
| `fm-worker-account-lib.sh` | Own the opt-in per-home worker account pin and its launch-time sign-in check |
| `fm-claude-account-quota.sh` | Measure each Claude account `config/claude-accounts` declares, in isolation, and print its quota facts |
| `fm-codex-account-quota.sh` | Measure each Codex account `config/codex-accounts` declares, in isolation, and print its quota facts |
| `fm-account-quota-lib.sh` | Single owner of the per-account quota read, output rows, and exit codes behind the Claude and Codex account-quota commands |
| `fm-claude-store-lock.mjs` | Own Claude Code's store lock for every firstmate write to its per-user `.claude.json`; imported, with no command-line entry point |
| `fm-commandcode-mod.ts` | Command Code worker mod that writes one task incarnation's semantic busy state through `fm-busy-event.sh` |
| `fm-cortex-plugin.sh` | Write a private Cortex Code worker plugin carrying firstmate's lifecycle hooks |
| `fm-exclude-tools-lib.sh` | Parse and check the ship and scout worker launch inputs: excluded tools, the fleet-rendered worker-denied MCP server list, the worker kits from the fleet manifest, and the `--content` MCP config |
| `fm-extension-deadline.mjs` | Host-owned extension deadlines that survive a host suspension with one bounded grace |
| `fm-helm-refresh.sh` | After a reset-safe `/stow` the captain typed, or once a day after the stow guard's daily pass, clear the Claude primary to a fresh context with `/clear` instead of compacting, and alert the captain once if the fresh session does not drain |
| `fm-herdr-groups.sh` | Opt-in Herdr project groups: display-only metadata tags and a sorted agents view for this home's Herdr tasks |
| `fm-hermes-hook.sh` | Hermes native shell-hook receiver that turns TUI turn events into busy and idle evidence |
| `fm-hermes-lib.sh` | Hermes TUI worker support: the selected profile home and gateway checks |
| `fm-hermes-process-lib.sh` | Hermes process identity shared by detection, liveness, and the tmux composer |
| `fm-hold-reason-lib.sh` | The one reversible encoding of a captain-hold reason inside a tasks-axi hold tag |
| `fm-intake-spill.sh` | Decide whether this home is too busy for more work, which secondmate takes the work, and whether a project's placement sends it to a remote secondmate first |
| `fm-kimi-trust-lib.sh` | Kimi Code CLI folder-prompt predicates over one visible-pane capture |
| `fm-lavish-url.py` | HTML and routing helper for `fm-lavish-url.sh`; not a user entry point |
| `fm-omp-process-lib.sh` | omp (Oh My Pi) process identity shared by harness detection and the session-lock ancestry walk |
| `fm-omp-profile-lib.sh` | Own the opt-in per-secondmate omp profile pin: which launch reads it, its parsing, and its refusals |
| `fm-polytoken-lib.sh` | The polytoken (Polytoken CLI) adapter facts shared by spawn, control, and its other consumers |
| `fm-primary-pane-lib.sh` | Shared proof that a Claude primary's own tmux or Herdr pane is idle with an empty composer, for helpers that type into it |
| `fm-project-capacity-lib.sh` | How many workers a project admits at once on this machine, and whether a fresh spawn still fits |
| `fm-record-export.py` | Descriptor-safe filesystem engine for `fm-record-export.sh` |
| `fm-record-export.sh` | Export a fixed, versioned set of private fleet records |
| `fm-record-hygiene-lib.sh` | Report home-local record inconsistencies for `fm-bootstrap.sh` and `fm-watch.sh` |
| `fm-remote-herdr-identity-lib.sh` | Which Herdr session and launch-agent label one code root's remote secondmates use on this account |
| `fm-role-lib.sh` | The home role and self-repository publication consent |
| `fm-role.sh` | Report and check this home's firstmate role |
| `fm-sessionstart-agy.sh` | Antigravity CLI (agy) session-open hook transport to `fm-sessionstart-run.sh` |
| `fm-stow-guard.sh` | Opt-in Claude Stop hook that asks a primary session to `/stow` before context compaction and records its daily pass, and with `prompt`, the UserPromptSubmit hook that records a fresh-restart offer for a `/stow` the captain types, except `/stow quick` |
| `fm-supervision-handoff.sh` | Private Claude host hand-back owner, enabled by `config/supervision-handoff-ack` |
| `fm-test-linux.sh` | Opt-in: run the shell tests changed on this branch inside a Linux container with GNU userland |
| `fm-test-tap-verify.sh` | Prove a TAP-planned suite actually finished |
| `fm-turnend-guard-agy.sh` | Antigravity (agy) Stop hook for a primary session's turn-end supervision |
| `fm-warm-compact-lib.sh` | Warm-cache compaction for a Claude primary and the supervision host's engine conversation |
| `fm-worker-hook-status.sh` | A Claude Code crewmate's own lifecycle hooks append its status line |

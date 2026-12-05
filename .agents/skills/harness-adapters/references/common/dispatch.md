# Dispatch and start

Load this with the selected tool reference for dispatch, start, or adapter verification; add `../common/model-and-effort.md` for either profile axis.

## Resolution

Paths beginning `bin/` or `docs/` in this section name the tracked code root; `config/` names the active home.

`docs/configuration.md` owns dispatch-profile and runtime-backend schemas, `bin/fm-harness.sh` owns static resolution, and `bin/fm-spawn.sh` owns launch flags and fail-closed validation.
When dispatch profiles exist, consult them at every crewmate or scout intake and pass the resolved concrete profile required by `fm-spawn`.
Routing precedence is an explicit per-task captain override, then the best-fit configured rule, then the configured default, then the static crewmate harness.
Read `quota-axi`'s default TOON once at every intake those rules govern, including one that matches a single-candidate rule.
Take every dispatch quota read through `bin/fm-quota-snapshot.sh` (TOON) or `bin/fm-quota-snapshot.sh --json`, never a bare `quota-axi`, so a pinned `config/claude-account` is measured rather than the caller's own Claude login and no read starts agy; its header owns the pinned read and the `pinned_claude` block that supersedes the Claude row.
agy is never a dispatch candidate unless the home declares `config/agy-api-key-mode`: it runs only in API-key mode, never on a consumer Google sign-in ([`agy` verification](../../../../../docs/verification/agy.md) "Consumer sign-in").
When the home's `config/crew-dispatch.json` declares `"shared_quota": true`, make no quota-axi call and apply no quota gate or ranking: choose by the matched rule's declared profile order and reasoning class (`preferred_provider` still narrows the pool; declared order then picks within it), accounting for every candidate with quota ranking off by home declaration (schema: [`configuration`](../../../../../docs/configuration.md) "Crew dispatch profiles").
A rule whose `when` text turns on provider pressure cannot be evaluated without that read, so a one-profile match never silently skips it; reuse the one snapshot for the whole intake.
Express a declared primary and its pressure fallback as two rules whose `when` text names the condition rather than as one mixed array, because the array procedure ranks every candidate it is given and would hand the normal case to the ranker instead of the declared preference; within a genuine fallback set that skill still owns the ranking.
Firstmate alone resolves a matched profile array: begin with that same TOON, using the skill's narrow TOON-then-`--json` fallback only for genuine ambiguity, evaluate every configured candidate against that current output, and choose under the skill's `preferred_provider` procedure with inspectable `spendPriority` as the one quota-perspective ranker after its eligibility, reasoning-class, and runway-feasibility gates.
Account for every candidate with the catalog evidence, provider relationship, applicable quota and authentication facts, remaining uncertainty, fit and reasoning class, and the spendPriority and runway evidence used in selection; never omit a candidate, guess, fall back silently, or call the result quota-informed without them.
Establish model support and provider family from that harness's own authoritative catalog, then read `quota-axi` at the granularity the vendor actually supplies: provider-level or all-model evidence applies to every model established in that family, and a named-model window bounds only that model.
Missing model-level quota, a missing authentication source, unmeasurable headroom, or unmodeled authentication is disclosed uncertainty that keeps a candidate eligible, never a credential or login escalation.
Only concrete contradictory evidence blocks a candidate, such as an authoritative catalog proving the model unsupported or proof that the credential selected for that surface is unusable; never infer a credential store, provider family, or quota mapping from a harness, model, or source name, and never launch another harness's CLI to judge a candidate.
Preserve malformed profile configuration as an actionable error rather than selecting around it.
Quota chooses which candidate runs ready work, never whether or when it runs: dispatch at intake every task that dependencies, time gates, project capacity, and serialization already allow, and report quota pressure to the captain only as a courtesy.
Never defer, hold, queue for a later day, or stagger ready work to save quota for later; a quota stop - a declared rule or profile `floor`, or a runway that fails `quota-array-dispatch`'s feasibility gate (`exhausted_now` included) - rules out that candidate, and the task goes to the candidate that skill selects next, or to a reported blocker or that skill's escalation when none remains.
At every ship or scout intake in a home with `config/account-drain`, run `bin/fm-account-drain.sh both-low`: exit 0 means both Claude accounts are low, so every Claude candidate is ruled out and the worker spawns on the spill flags it prints, which `fm-spawn` enforces by refusing a Claude ship or scout; this is the one quota state that routes work off Claude without the captain naming it ([fork decision](../../../../../docs/fork-decisions/2026-11-11-two-stage-account-drain.md)).
When every candidate is tight, preserve the captain's strongest-reasoning class rather than silently downgrading it solely to conserve quota; stop and report if that class cannot proceed, never merely because its candidates are tight.
Break genuine evidence ties without array-order or harness bias.
`quota-axi` owns how model or product windows relate to bounding account windows and remains data-only.
Load `quota-array-dispatch` before choosing among a matched profile array or a Claude or Codex spawn's declared accounts; that skill is the single owner of the TOON-first spendPriority selection procedure.
Pass a matched profile's optional `advisor` as `--advisor` with its model, like `--effort`; [`configuration`](../../../../../docs/configuration.md) "Claude advisor" owns the field and its Fable rule.
Run `bin/fm-dispatch-resolve.sh` directly on the written brief in the same turn, with no preflight, and on `clear` pass its `profile:` line to `fm-spawn`, or pass your reason to override as `--dispatch-override <reason>`, because `fm-spawn` refuses other flags without it; `ambiguous`, `escalate`, `error`, and off all mean the intake above, unchanged (contract: `docs/configuration.md` "Typed dispatch resolution").
The generic effort fallback and its precedence are owned by `harness-adapters`: explicit captain and standing configured effort win; otherwise use low for well-understood explicit work, xhigh for ambiguous investigation or design, intermediate levels proportionally, and never max without explicit captain preference.
Do not add model-specific versions of that policy.
Every firstmate-launched worker runs the provider's standard tier; `fm-spawn`'s `--fast on` is a per-spawn captain opt-in that is never inherited and never carried to the next task.
A ship or scout whose task generates images or video spawns on a Claude profile with `fm-spawn`'s `--content`, which loads the content MCP servers for that worker alone ([`configuration`](../../../../../docs/configuration.md#content-workers) "Content workers").
A Claude ship or scout loads only the MCP servers its project's worker kit allows, and the kit may hide skills ([`configuration`](../../../../../docs/configuration.md#worker-kits) "Worker kits"), so a task that needs a server its kit leaves out, such as Google Workspace or Monarch outside a business project, spawns with `--full-kit`.

`secondmate-provisioning` owns secondmate harness pins and inherited local material, while `harness-adapters` owns the harness consequences.
Dispatch only on a backend that `fm-spawn` validates as spawn-capable; pass an explicit per-spawn `--backend` only under that exact task's own authority, never as later-task precedent (selection contract: [`configuration`](../../../../../docs/configuration.md) "Runtime backend").
A missing dependency, authentication failure, unsupported backend, or version refusal is a blocker; never silently retry on another backend.

`../../../secondmate-provisioning/SKILL.md` owns inherited local material.
Its harness consequence is that a secondmate's workers receive literal `config/crew-harness` and `config/crew-dispatch.json`, while the primary-only `config/secondmate-harness` is never inherited because secondmates do not spawn secondmates.
A concrete crew value such as `codex` carries that runtime into the secondmate home.
Unset or `default` carries no concrete value, so its workers use that home's own or detected harness rather than the primary's effective crew harness.
The inherited dispatch file applies the same best-fit profiles there.

## Owners

`../../../../../bin/fm-spawn.sh` owns launch, autonomy, concrete flags, task-kind compatibility, and worker turn-end wiring.
Natural-language rules stay with firstmate, while scripts receive concrete axes.

`../../../../../bin/fm-busy-lib.sh` owns semantic busy trust.
Composer shapes, glyphs, placeholders, popups, rendered delivery signals, and the `empty` / `pending` / `pending-unproven` / `unknown` decision belong only to `../../../../../bin/fm-composer-lib.sh`.
Tool references record empirical knowledge for those executable owners.

## Adapter verification

For an approved new adapter check, use the spawn owner's raw-launch escape hatch only for a trivial supervised task.
Verify detection in `../../../../../bin/fm-harness.sh`, launch in `../../../../../bin/fm-spawn.sh`, busy state in `../../../../../bin/fm-busy-lib.sh`, shared composer behavior in `../../../../../bin/fm-composer-lib.sh`, lifecycle in `../../../../../bin/fm-control-lib.sh`, and tmux liveness in `../../../../../bin/backends/tmux.sh` when secondmate use is supported.
Also verify primary integration through `../common/primary-hooks.md`, model discovery through `../common/model-and-effort.md`, and one tool record.
A value remains unreachable until its executable owner, portable regression, applicable credentialed live guard, and verification record land together.
`../../../firstmate-coding-guidelines/SKILL.md` owns harness-dependent proof.

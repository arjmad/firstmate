---
name: crewmate-delivery-protocol
description: >-
  Read by path when a ship brief's Definition of done points here: before a worker on a GitHub PR runs its code review step, and before it waits for that PR's checks.
user-invocable: false
metadata:
  internal: true
  audience: worker
---

# Crewmate delivery protocol

Your brief's Definition of done points here and keeps only the lines you must see first; this file holds every delivery step in full, with each stop and escalation.
Where your brief and this file differ, your brief wins.
`<review script>` below is the `fm-code-review.sh` path your brief names, and `<model>` is the pinned Claude review model it names, which reviews when Codex wrote the PR.
Where a step says to push, a direct-PR worker pushes from its copy, and a no-mistakes worker commits and runs /no-mistakes again so the pipeline pushes it.

## Code review

This step applies to a code-changing GitHub PR, before the done report; a PR on any other forge skips it.

1. Run `<review script> status <pr-url>`.
   `reviewed` needs nothing more, except the gate statement in step 4 when `status` says the PR edits its own gate files.
   Only a low review tier from the fleet’s table is `exempt`.
   On a low-tier `exempt`, run `<review script> publish <pr-url>`, which posts the exempt `review` status at the head, so a branch that requires that status does not wait for the merge to post it.
   If status says `add the statement with fm-code-review.sh record`, an existing review only needs its gate statement.
   Use step 4 with `--expected-head <current-head>` and rerun status before planning, including for legacy records.
2. On any other `unreviewed` verdict, once the required local checks pass on your pushed branch, run `<review script> plan <pr-url> --author <family>`.
   Name the actual author family (`claude`, `codex` or `gemini`). Ask the owner if authorship is uncertain.
   For `full` or `delta`, run `<review script> review <pr-url> --model <model> --author <family>`.
   For `covered`, go to step 3. For `checks`, follow step 1. For `escalate`, follow step 5.
   It is the cross-family gate: one shared review prompt, run headless by the other model family than yours (Codex Sol reviews a Claude-written PR, Claude on `<model>` a Codex-written one), and by both families when its first line names the PR high tier (Codex alone on a Claude-written one after two rounds by both, which the review then says), in a throwaway checkout, never your own, then posts each blocking finding to the PR itself, with one run comment per reviewer that lists the rest as notes; a refused URL runs no review.
   Do not invoke a review in your own session instead: your session runs your own family with your full kit, so only the headless command gives the PR its cross-family gate.
   Name your family yourself: without `--author` the script infers it from your task record and says so in its first line, but a wrong guess posts a review by your own family before you can stop it.
   There is no separate author-side Sol loop: do not run `tstack-sol-loop` for this PR.
   A review takes longer than a shell tool's default time limit, so run that command in the background or with your harness's longest command timeout, and wait for it to exit before you go on.
   When the launcher's fresh plan reports `escalate`, follow step 5 even if `review` exits nonzero.
   If the current head is already covered, go to step 3.
   For other errors, including a command that cannot run here, append `blocked:` naming its error instead of done; that includes Codex not signed in or out of quota, because the gate never falls back to your own family.
3. After every review, run the step 2 plan again before you fix anything, and follow step 5 if it reports `escalate`.
   Fix the blocking findings that are real, verify your changes and answer each blocking finding in its PR thread with evidence.
   The notes in the run comment hold nothing: do not answer them, and do not push only to fix one, because every push costs another round.
   When that plan carries `step_back`, do what it says before you push again: fix the shared cause, simplify the change or split the PR, instead of patching each finding.
   When the review printed `draft:`, it put your ready PR back to draft so your fix pushes run no full suite. Leave it a draft here: "Checks" step 1 marks it ready again, as it does any PR held as a draft until reviewed.
   After a push, return to step 1. Follow-up reviews check only the new diff and its effects, except a planned `full`, which checks the whole change again.
   If no push is needed after a successful review, run the step 2 plan again to read the published evidence and open IDs.
   Confirm the current head still matches the plan’s `reviewed_head`. If it changed, return to step 1.
   Once the plan reports `covered`, run `<review script> record <pr-url> --author <family> --expected-head <current-head>` with one `--answer ID 'reason and verification'` for every open blocker in the plan.
   Confirm it prints `reviewed`. A blanket note, a clean follow-up or `--carry` cannot clear prior blockers.
4. When `status` or `record` says the PR edits its own gate files, also pass `--gate '<what the change loosens or tightens against the base branch gate, or nothing loosened>'` to that `record`, with no apostrophe in it.
   Run it even on `reviewed` until `status` no longer says the PR edits its own gate files; an `exempt` PR needs no statement.
5. Stop on `escalate`. Append `needs-decision [at=<epoch>]: {reason, remaining blockers and options}`.
   The launcher counts both reviewers together and permits at most ten rounds per PR, including fixes, and every round up to that needs no approval.
   Only a captain decision that approves one more round for this PR extends that: firstmate asks on a separate captain row, as [the extension record](../../../docs/fork-decisions/2026-12-15-review-round-extension.md) says, grants it with `<review script> extend <pr-url> --decision <row-id>`, and sends you his full answer as the reply that closes your `needs-decision` (`fm-send.sh --resolve-key`).
   Then return to step 1, and keep every condition in that answer at the point it names, such as before the round, before landing or before deploying.
   Never grant your own PR a round unless your brief or firstmate names the decision row.
   Do not override the reviewer selection, restart the budget or record an uncovered change.

## Checks

This step applies to a direct-PR worker on a GitHub PR, after the code review and before the done report.

1. Wait for the PR's checks at your pushed HEAD: run `gh-axi pr checks <number> --watch --fail-fast`, and while it waits append `gate-wait [at=<epoch>]: checks on PR {url}` instead of reporting done.
   A PR held as a draft until reviewed is marked ready (`gh-axi pr ready <number>`) before this wait, as your brief says; on such a repository a failing draft-only check, such as firstmate's `Ready for review`, is that hold, not a defect to fix.
   Where the draft's run skipped checks, the watch right after `ready` can exit 0 at once on those skipped checks, and that is not green.
   Note the time just before `ready`, hold your brief's condition wait until `gh run list --commit <head sha> --json databaseId,createdAt` shows a run created after it that ran its jobs (`gh-axi run view <id>`), then watch; when none shows, report `blocked:`.
2. A failing check is yours to fix: append `working [at=<epoch>]: fixing {check}`, push the fix, and wait again.
3. A required check that has never reported is missing from that list rather than pending, so always read `gh-axi pr view <number>` after the watch: a `merge_state` of unknown is read again until it settles, and a `merge_state` of blocked while every listed check is green means a required check has not posted, so watch again until it posts and passes.
4. When that check's Actions run, found with `gh-axi run list --branch <branch>`, stays `queued` with no jobs in `gh-axi run view <id>` for over 10 minutes, as after a GitHub Actions outage, GitHub refuses to cancel or rerun it.
   Run `gh-axi pr close <number>` then `gh-axi pr reopen <number>`, which starts a fresh `pull_request` run at the same head, and wait again.
   That close keeps the branch, so never close this way with `bin/fm-pr-close.sh` or `--delete-branch`.
5. A repository with no checks at all reports none, which leaves nothing to wait for.
6. A required `fleet-gate` or `gate` status posts only from a full `./check.sh` run on a clean tree whose HEAD is already pushed.
   Run it after your last push (on a PR held as a draft until reviewed, whose CI runs the suite when it is marked ready, the local run is optional and belongs before you mark it ready), a rebase or force-push included because the new head has no status yet, never as a single-suite run, and with no untracked files left in the tree.

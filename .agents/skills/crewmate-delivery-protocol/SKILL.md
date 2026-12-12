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
   `exempt` runs no review: a low review tier PR (docs, one machine's config, business records, as the fleet's table names them) or an Infinitary `inf/` PR, the two exempt kinds.
   On a low-tier `exempt`, run `<review script> publish <pr-url>`, which posts the exempt `review` status at the head, so a branch that requires that status does not wait for the merge to post it.
2. On `unreviewed`, once the local checks the repository's own guidance names pass on your pushed branch, run the merge-gate review once with the shell command `<review script> review <pr-url> --model <model> --author <family>`, where `<family>` is the model family that wrote the PR's changes, which is yours unless an earlier worker on another model pushed them: `claude` for a Claude model, `codex` for a Codex or other OpenAI model, and `claude` for any other model, so Codex reviews it.
   It is the cross-family gate: one shared review prompt, run headless by the other model family than yours (Codex Sol reviews a Claude-written PR, Claude on `<model>` a Codex-written one), and by both families when its first line names the PR high tier, in a throwaway checkout, never your own, then posts each finding to the PR itself, with one run comment per reviewer; a refused URL runs no review.
   Do not invoke a review in your own session instead: your session runs your own family with your full kit, so only the headless command gives the PR its cross-family gate.
   Name your family yourself: without `--author` the script infers it from your task record and says so in its first line, but a wrong guess posts a review by your own family before you can stop it.
   There is no separate author-side Sol loop: do not run `tstack-sol-loop` for this PR.
   A review takes longer than a shell tool's default time limit, so run that command in the background or with your harness's longest command timeout, and wait for it to exit before you go on.
   If the command cannot run here, or `review` exits non-zero, append `blocked:` naming its error instead of done; that includes Codex not signed in or out of quota, because the gate never falls back to your own family.
3. Then push a fix for every finding you agree is real, and reply in the PR thread of every finding you do not.
   After your last push, run `<review script> status <pr-url>` once more, because a fix can change the PR's tier.
   When it names a higher tier than the review's first line did (standard to high), run `<review script> review <pr-url> --model <model> --author <family> --family <the family that has not reviewed it>` first, because `record` does not yet check that both families ran.
   When it reads `exempt`, your fixes left a low-tier diff: publish as in step 1 and record nothing.
   Otherwise run `<review script> record <pr-url>` and confirm it prints `reviewed`.
4. When `status` or `record` says the PR edits its own gate files, also pass `--gate '<what the change loosens or tightens against the base branch gate, or nothing loosened>'` to that `record`, with no apostrophe in it.
   Run it even on `reviewed` until `status` no longer says the PR edits its own gate files; an `exempt` PR needs no statement.
5. Pushes that fix or answer this review's findings are covered by the one `record` you run after your last push.
   Only a push after `record` that changes the diff needs a new review, and a rebase that leaves the diff alone needs none.
6. For a small follow-up pushed after `record`, run `<review script> record <pr-url> --carry` instead of a new review.
   The script decides what a carry covers, and when it refuses, its message says whether to run the carry again or the review again.
7. Count this PR's full records, the `fm-code-review v1` comments you posted without a `fm-code-review-carry` or `fm-code-review-gate` line, rather than relying on memory.
   With three already posted, a change that would need another review does not get one: append `needs-decision [at=<epoch>]: {why the PR keeps needing review}` and stop instead of looping.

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

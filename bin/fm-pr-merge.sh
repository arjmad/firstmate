#!/usr/bin/env bash
# Merge a task's PR or MR after recording pr= and any available pr_head= through
# bin/fm-pr-check.sh, so teardown can verify landed work after squash merges.
# The full canonical URL is parsed by bin/fm-pr-lib.sh. A GitHub pull request is
# addressed through gh by the derived owner and repository on the derived host,
# exported as GH_HOST for the whole run, which is github.com or a GitHub
# Enterprise host this home names in config/github-hosts; a GitLab merge
# request is addressed through glab by the project URL rebuilt from the parsed
# host and path, so any instance works and no host is hardcoded; a Forgejo
# pull request is addressed through tea by the derived owner and repository
# plus a "tea login" resolved fresh from the parsed host on every run. A Gerrit
# change is refused outright: that adapter is read-only, and the refusal at the
# parse below owns why.
#
# Usage:
#   fm-pr-merge.sh <task-id> <pr-url> [--attended-override] [--update-branch]
#     [--expected-head <full-sha>]
#     [--allow-red <check>]... [--allow-missing <check>] [--allow-no-pipeline]
#     [--waive-review <reason>] [--one-way-approved] [--allow-revert]
#     [--captain-approval-file <path>]
#     [-- <forge merge flags>]
#   fm-pr-merge.sh <pr-url> [the same flags]
#   fm-pr-merge.sh -h | --help
#
# Direct sessions (fork patch, docs/fork-decisions/2026-12-06-one-merge-path.md):
# the URL-first form merges a pull request no firstmate task records, for an
# operator session outside a task, such as a T3 thread or a Claude or Codex
# session. Every live gate below runs unchanged: open, mergeable, green with
# every required check reported at the exact current head and bound to it,
# landed work, upstream syncs, the code review, the door, the customer-visible
# preview, and the away-posture authority read with its attended-only flags,
# under a per-pull-request control lock in this home's state. A URL any task in
# this home records as pr= or also_pr_<repo>=, in any letter case, is refused,
# naming the task form, because that task's holds and outcome are its own.
# With no task, the run records no task metadata, checks no task's captain
# hold, reads no brief's Class line, applies no home patch, reports no outcome
# to supervision, and syncs no live checkout; on GitHub its last lines say how
# the change goes live instead (the direct-landing paragraph below). A one-way door or a
# customer-visible sites pull request is refused with the route to the captain
# instead of a hold, and the captain's explicit word, passed as
# --one-way-approved with --expected-head pinning the head he approved, or as
# --captain-approval-file, still merges it. A home's bin/fm-pr-merge.sh may be
# linked onto PATH: the script resolves the link, so it runs as the home it
# lives in.
#
# Direct landing (fork patch, docs/fork-decisions/2026-12-07-direct-merge-lands.md),
# the GitHub direct form only; a GitLab or Forgejo direct run is as above.
# bin/fm-fleet-sync.sh owns activation, as its scheduled form and as
# fm-fleet-sync.sh <project>. A direct run says what landed and how it goes
# live, and starts that sync only for a project named in the optional
# direct-merge-sync file of the config directory the sync reads
# ($FM_CONFIG_OVERRIDE, else $FM_HOME/config; one projects/ directory name per
# line, blank lines and # comments ignored), when the pull request merged into the
# clone's default branch. For such a project the sync's own lines replace the
# live: line, run with FM_FLEET_SYNC_EXPECT=<merge commit> so each live
# checkout ends with a "live check:" line. The sync declines a project with a
# live checkout that has a post-update command, a capture or any other option,
# or with none at all, and the live: line stands for it.
# This run waits FM_DIRECT_SYNC_WAIT seconds (default 300) and never stops the
# sync, since stopping one midway can leave a checkout half written: a slower
# one runs on, and the live: line names its log. An already-merged pull request syncs
# the same way, so an interrupted run can be repeated. Nothing the sync prints
# or returns changes this run's exit status: the merge has landed.
# Already merged: a pull request GitHub reads as merged is not refused as not
# open. The run submits nothing, prints "merged: <url> head <sha> merge
# <commit>", notes that this run ran no landed-work check for it and writes
# no one-way door log (whoever merged it is not known here), prints the live
# lines below, and exits 0. With --expected-head naming another head it
# refuses with exit 1, naming both. A closed, unmerged pull request and a URL
# a task records are refused as before.
# Read-back: after gh pr merge returns, with any exit status, what GitHub reads
# back decides the report. A pull request that reads back merged is this run's
# merge only when the head that landed is the head this run gated, read from
# GitHub before anything is printed, checked, or logged for the merge, because
# gh pr merge can exit 0 for a pull request someone else merged at another
# head; another head, or a head that cannot be read, refuses with exit 1.
# Merged at the gated head prints the merged: line and the live lines and exits
# 0. The waiver, gate-observation, and one-way door logs of a direct run are
# written only after that head check, or once the pull request reads back
# queued or armed at the gated head, after a zero and after a nonzero exit
# alike; queued or armed at another head is refused. A command the forge
# accepted whose outcome is unread or unproved logs its waivers too, since
# the merge may have used them. A pull request that
# reads back neither merged nor queued is read once more, so a merge that
# landed between the two reads takes the merged path. In the merge queue prints
# "queued: <url> is in the merge queue at head <sha>, not merged yet; check it
# with: <command>; once it merges, confirm that head with: --expected-head
# <sha>" and exits 0, and so does a pull request on which GitHub itself
# reads an auto-merge request, as "has auto-merge armed" (after a failed
# command only when this run also asked for --auto); the caller's --auto
# alone never reads as armed, and without that request the refusal above
# stands, worded from what GitHub reads: an auto-merge request, none, or an
# unreadable one. Neither keeps the existing failure and the command's status. A
# read-back that fails says the outcome is unknown and exits nonzero. Each
# command named only reads: gh pr view <url> --json
# state,mergedAt,mergeCommit,headRefOid,autoMergeRequest, with GH_HOST for a
# host other than github.com. It is never a re-run of this script, which would
# merge an open pull request, and with the default method.
# Live lines: after the merged: line, one line for each directory under this
# home's projects/ that is the root of its own work tree and whose origin, as
# git remote get-url resolves it (url.<base>.insteadOf applied), is the pull
# request's host and path in lower case:
#   live: firstmate's scheduled sync, when its watcher is running, every <N>s
#     as configured, or now: [FM_HOME=<home>] <home>/bin/fm-fleet-sync.sh <clone>
# where N is fm-fleet-sync.sh --scheduled-interval, 0 reading as the scheduled
# sync being off, and <clone> is the clone's absolute path. The command is
# shell-quoted and carries FM_HOME when this home is not the script's own
# code root, and FM_PROJECTS_OVERRIDE when set. A sync refreshes a clone's
# default branch, found as bin/fm-fleet-sync.sh finds it (origin/HEAD, then
# main, then master), so for a base branch other than that the line ends with
# a note that a sync of the default branch alone will not carry the merge; the
# command is still printed, because a live checkout of the project may follow
# the base branch. When the default branch cannot be read the line ends
# "(incomplete: ...)". With no such project the line is "live: no
# project in this home is cloned from <repo>; nothing here activates it". The
# lines are information: nothing is run, fetched, or waited for, except the
# sync of a project config/direct-merge-sync names.
#
# Merge method on GitHub defaults to --squash when the caller passes none of
# --squash, --merge, --rebase, or --method after the optional -- separator.
# On GitHub a method flag with a value, such as --merge=false or -m=false, is
# refused, and so is a method flag given as another option's value, such as
# --subject --merge.
# With the opt-in config/pr-squash-summary presence flag, a GitHub squash merge
# whose caller passed no subject or body takes the PR title and the body's
# "## What Changed" section as its commit text; github_add_squash_summary owns it.
# On Forgejo the merge style defaults to the repository's own
# default_merge_style, read live, and a merge is refused when it cannot be read.
# A GitHub merge is refused unless every pre-merge condition holds, each read
# live at merge time rather than taken from recorded metadata: the pull request
# is open, not a draft, mergeable, free of conflicts, every unwaived check
# is green at the exact current head commit, where github_checks_not_green in bin/fm-pr-lib.sh
# owns what makes a check green and judges each one by its current run, apart
# from the cancelled run github_drop_superseded_cancellations sets aside, and
# every unwaived check the forge requires for the base branch has reported at
# that head. When mergeable is the only failing condition and reads UNKNOWN,
# meaning GitHub has not finished recomputing it, the caller re-reads and
# re-checks every condition after a short bounded wait instead of refusing;
# once that bound is spent it reports mergeability still pending rather than
# unmergeable, with the same nonzero exit as any other refusal.
# A merge command GitHub refuses is retried, at most twice, only while a fresh
# read still shows the pull request open and CLEAN at the verified head; any
# other refused pull request is reported at once.
# A required check that never reported is absent from the checks
# list rather than red, so github_read_required_contexts (bin/fm-pr-lib.sh) reads the
# required set from classic branch protection and active rulesets. Check-run
# requirements retain their producer app binding: a same-named check run from another app cannot
# satisfy them, and a duplicate name-only entry cannot weaken that binding.
# Unbound requirements match by name. A bound requirement reported as a check
# run also needs a matching producer in the check-runs read at the verified
# head, while one reported as a commit status matches by name, because the
# status carries no app id to compare. Status-creator app binding is not verified
# here, so an attended --attended-override -- --admin merge can bypass that
# protection without a missing-check waiver when a same-named status reported.
# An unreadable producer read still refuses.
# Successfully read requirements remain checked even if another
# source fails, so known missing checks and all read errors are reported together.
# github_branch_rules_unavailable_on_plan owns the narrow plan-unavailable
# exception; every other unreadable required source refuses.
# Every failing condition is reported, not just the first.
# The verified head is then passed to gh as
# --match-head-commit, so a push that lands between that read and the merge
# fails the merge instead of landing commits nothing verified.
# An optional --expected-head <full-sha> pins the commit the caller already
# reviewed. It must be one full lowercase hex commit of 40 or 64 characters,
# given once as its own argument. The initial live head must equal it or the
# request is refused before any forge write. The forge head match receives that same
# supplied value on GitHub, GitLab, and Forgejo. A later preflight in this run
# does not replace it with a newly read head. Omitting the flag keeps the
# previous behavior: the live head read at verification is the matched value.
# Reading that state needs gh and jq, and either one absent stops the merge before any
# state is recorded. An attended --allow-red <check-name>, with the name as a
# separate argument, waives only checks with that exact name, still requires
# every other check green, and still binds the head. It may be repeated, once
# per distinct name the captain waived (a repeated name, and the
# `(unnamed check)` label a check with no name is reported under, are
# refused); a red
# roll-up such as a Full suite check is waived only when it is itself named,
# never because the shards it mirrors were. Once the forge accepts the merge,
# each waiver a red check used is appended to state/allow-red-waivers.log, one
# tab-separated line per check of epoch, task id, URL, verified head, and check
# name. Its
# twin, an attended --allow-missing <check-name>, follows the same rules for one
# required check that has not reported: it waives only that exact name, still
# requires every other required check to have reported and every check to be
# green unless separately waived by --allow-red. It matches the required
# context name even for an app-bound requirement, and never waives an unreadable
# required source or producer read. Both are
# refused while the away-posture record exists, and neither
# applies on GitLab, where a merge already requires the head pipeline to have
# succeeded, or on Forgejo, where a merge already requires the head's combined
# commit status to have succeeded. After gh returns success, GitHub's live
# state is read back and
# accepted only when the pull request is merged or in the merge queue. gh's
# GraphQL API supplies that queue-aware read; when that read fails, gh-axi's
# own view still proves a landed merge, and every outcome it cannot prove
# refuses, reporting the failed gh read and naming both failed reads when the
# gh-axi view could not prove the outcome either.
# A source-branch update is only a substep of an already-authorized merge
# request: fm-pr-merge resolves the merge authority, passes the captain-hold
# check and full live preflight, then re-resolves authority under the merge
# locks before it updates. This helper has no standalone branch-update path;
# any refused pre-update guard stops before the update.
# Updating a green BEHIND GitHub PR requires explicit --update-branch consent on the
# authorized merge request; without it, refusal leaves the source branch alone.
# Consent includes retaining the update if checks on the new head later fail.
# With that opt-in, any merge method may update the branch.
# A supplied --expected-head remains pinned through the update: the source
# branch may advance under explicit consent, but merging that new head needs
# a new authorized request naming it as the expected head.
# The REST update is bound to the verified old head with expected_head_sha;
# a concurrent push refuses the update without changing that replacement head,
# and this request never retries against the newly observed head.
# An accepted update uses GitHub's merge-commit default. Under the merge and
# away locks, a shared polling budget (15 seconds by default) covers waiting for
# the new head to appear, recording it, and waiting for its checks and a transient
# UNKNOWN mergeable state to settle. Every poll repeats the full preflight,
# even before the updated head appears. A draft, closed PR, conflict, unreadable
# required-check source or producer, or any other non-transient refusal stops
# the wait immediately, even while checks are pending or missing. Any unwaived
# failed check also refuses immediately. These refusals release both locks and
# report the actual reason without advice to retry once checks pass. Only an
# unseen updated head, unsettled checks, or UNKNOWN mergeability are awaited.
# If that budget expires, the helper stops without merging and says to run
# the merge again once checks pass.
# If the pull request remains open and the base branch has an effective
# merge_queue rule, an attended refusal names the queue's configured merge
# method and exact --attended-override -- --auto --<method> retry flags. While
# the away-posture record exists, asynchronous merge requests are refused and
# queue retry flags are not offered because they would outlive away authority.
# An attended caller that already passed the configured method with --auto is
# told instead that the accepted request has not entered the queue and its queue
# state has to be re-checked.
# No method is selected for the caller in any case. A rules response that names
# no queue rule, one that could not be read, rules that disagree, and a method
# this script does not recognise are four distinct outcomes and are reported
# apart, because each one leaves the operator somewhere different.
# A caller-requested --auto that leaves the pull request neither merged nor
# queued is refused the same way and says auto-merge was armed with nothing
# landed or queued yet, or, when the merge command itself failed, that auto-merge
# was only requested; both are read from the caller's own arguments rather than
# from the forge's prose. A GitHub direct run reports it as queued instead when
# GitHub reads an auto-merge request on the pull request (the direct-landing
# paragraph above).
# Every refusal that follows a merge command which returned success quotes that
# command's own output, marked as the forge's text and kept apart from this
# script's verdict, including the refusal for an outcome that cannot be read;
# a merge command that failed keeps its original error surfaced raw and first.
# GitLab adds no method flag at all: its merge method is the project's own
# setting, which the merge API applies, and imposing squash there would override
# that convention rather than mirror the GitHub default.
#
# A GitLab merge is refused unless every pre-merge condition holds, each read
# live at merge time rather than taken from recorded metadata: the merge request
# is open, detailed_merge_status is mergeable, has_conflicts is false,
# blocking_discussions_resolved is true, and the head pipeline succeeded at the
# exact current head commit. Every failing condition is reported, not just the
# first. An attended --allow-no-pipeline, for a repository that deliberately
# runs no merge request pipeline, waives only the pipeline condition and only
# when GitLab reports head_pipeline as present and null: a failed, running,
# canceled, or stale pipeline still refuses, every other condition still
# holds, and a project that requires a pipeline to succeed still refuses
# through detailed_merge_status. It is refused while the away-posture record
# exists and on any forge other than GitLab. The verified head is then passed
# to glab as --sha, so a push that lands between that read and the merge fails
# the merge instead of landing commits nothing verified. A recorded pr_head that disagrees with the live head is
# reported rather than trusted, because a rebase moves the head and leaves the
# recorded value stale. Reading that state needs glab and jq, and either one
# absent stops the merge before any state is recorded.
#
# A Forgejo merge is refused unless every pre-merge condition holds, each read
# live at merge time: the pull request is open, not a draft, mergeable is
# true, and the combined commit status at the exact current head, read across
# every status page, is success (an unconfigured status, reported as "none",
# refuses rather than being treated as nothing to check, the same reading
# GitLab's null head_pipeline gets above). Every
# failing condition is reported, not just the first. tea exposes no head-
# binding flag on its own merge subcommand, so the verified head is instead
# passed as head_commit_id to a direct call against Forgejo/Gitea's REST API
# (through "tea api"), which rejects a mismatched value with "head out of
# date" - verified against a real instance, along with every claim below about
# tea's and the API's exact behavior. Also unlike gh and glab, that API call
# reports an HTTP-level failure with exit status 0, so the merge is never
# judged by its own exit status: only a follow-up read confirming merged=true
# counts as landed. tea addresses a repository by owner/repository slug only;
# the host comes from a named "tea login" rather than the URL the way gh and
# glab take one, so the login registered for the parsed host is re-resolved
# fresh at merge time (bin/fm-pr-check.sh already required one at arm time,
# but a login can be renamed or removed afterwards). Reading and merging both
# need tea and jq, and either one absent stops the merge before any state is
# recorded. Forgejo has no merge-queue or scheduled-merge concept, so unlike
# GitHub and GitLab there is no away-mode async/queued case to detect: every
# accepted Forgejo merge here is immediate, and any caller-passed extra
# argument beyond a merge method is refused rather than silently dropped,
# because there is no established translation from a gh/glab-style flag into
# a Forgejo API field yet.
#
# Before either forge merge, the task's existing per-task control lock
# serializes the captain-hold check through the forge command. A still-held or
# unreadable row refuses before that command, so a captain approval must be
# recorded as an `answer --release` before this entrypoint is invoked. While
# an away record exists (a quiet-mode record is a present captain, so its
# merges stay attended: bin/fm-afk-contract.sh mode) any green merge may
# proceed under away authority:
# the record's presence is the whole mechanical fact, and which merge the
# captain's away words meant is the supervision session's reading
# (bin/fm-branch-prompt.sh "Postures"). An unreadable record refuses rather
# than being skipped, neither posture releases a captain hold, and away
# authority lapses when the record is archived.
# The authority read and synchronous forge command share the away record's
# cross-subsystem lock, which bin/fm-afk-contract.sh owns, closing the common
# live-owner TOCTOU; failure to take it refuses before the forge call. Async and
# queued paths are refused while away. Two confused-agent-grade limitations are
# accepted rather than hidden: queue or base changes after GitHub's preflight can
# still enqueue, and killing this shell can orphan a forge child after stale-lock
# recovery. docs/architecture.md owns those away-merge limits, while
# docs/captain-hold-lifecycle.md owns the separate merge-to-cleanup residual.
# A failed forge command releases the lock after it returns. A successful one
# retains the lock until the accepted merge authority is persisted against the
# still-matching task metadata.
#
# Extra args must not include --repo or -R in any form, including a bundled
# short-option cluster such as -yR, because the repository comes only from the
# URL, nor --sha or --match-head-commit. The head match is the live read, or
# the supplied --expected-head when the caller passed one. An existing task-meta
# pr= must equal the requested canonical URL,
# unless that bound PR has already merged - proven by its recorded merge
# notification - in which case the task's next PR is accepted so several PRs
# from one task can each merge in turn; while the bound PR is still unmerged a
# different URL is refused. Auto-merge (--auto), a protection bypass
# (--admin), and branch
# deletion (--delete-branch, -d and short-flag clusters, and GitLab's
# --remove-source-branch) are refused by default; --attended-override, parsed
# before the optional -- separator, re-enables those forge flags for an
# explicit captain instruction and never skips the live green check, the
# away-record read, or a captain hold.
#
# Companion PRs (fork patch, docs/fork-decisions.md 2026-10-14): a URL that
# the task record already carries as also_pr_<repo>= (bin/fm-pr-check.sh
# --also) is merged as that companion PR under every gate below. Its recording
# goes through fm-pr-check.sh --also, so the task's own pr= and merge poll are
# untouched; it persists no merge authority and reports no merge outcome,
# because the task lands when its own PR does, and it syncs the companion
# project instead of the task's own.
#
# Code review (fork patch, docs/fork-decisions.md 2026-10-17): after the live
# green check, a GitHub merge, companion PRs included, is refused while
# bin/fm-code-review.sh status reads the pull request as unreviewed or cannot
# read it; that script owns which pull requests need a review, by the review
# tier the fleet's table gives what each one touches, and what record counts. The run first publishes that script's `review` commit status at the
# live head, which a base branch's protection may require, and a refusal for an
# unreviewed pull request names the exact review and record commands. An attended --waive-review <reason>, passed once with the reason as a
# separate argument, waives only that refusal for one merge on the captain's
# word, and once the forge accepts that merge it is appended to
# state/code-review-waivers.log as one tab-separated line of epoch, task id,
# URL, verified head, and reason. Like --allow-red it is
# refused while the away-posture record exists. The same status also owns the
# gate self-edit rule (docs/fork-decisions/2026-11-17-gate-self-edit.md), read
# under this home's config: in enforce mode it reads a pull request that edits
# its own gate unreviewed until its record states the gate change, and in
# observe mode its `gate-observe:` line is printed as a note and, once the
# forge accepts the merge, appended to state/gate-self-edit-observe.log in the
# waiver log's shape with the observation as the reason. GitLab and Forgejo merges are
# not reviewed here, because the review posts its findings to GitHub only, and
# --waive-review is refused on them.
#
# One-way doors (fork patch, docs/fork-decisions.md 2026-10-26): once every
# other pre-merge condition holds, the Door line of the PR body's Merge Danger
# section, read live from the same view (GitHub and Forgejo body, GitLab
# description), decides whether standing authority may merge it.
# pr_body_merge_danger below owns the reading; it fails closed. A two-way door
# merges as before. A body with no Door line, no Merge Danger section, and no
# mention of a one-way door merges as before with a notice, because older PRs
# and other tools carry none. Every other reading is a one-way door, including
# a body that could not be read. The merge is refused, the task meta records
# one_way_hold=<url> <head> for the verified head, and the task is held for the
# captain through bin/fm-captain-hold.sh as an arjun-only call whose reason
# names the PR and its Blast Radius line, so bearings shows it as his merge
# call; nothing reaches the forge. A later run at that head without
# --one-way-approved refuses without holding again, while a push makes the new
# head a new merge call. An attended --one-way-approved, passed only on the
# captain's explicit current word to merge that PR, merges it once that hold
# is released through `answer --release`; it refuses when no hold was recorded
# for the URL at the verified head, never skips any other gate, and, like
# --allow-red, is refused while the away-posture record exists. Standing yolo
# never supplies it. Once the forge confirms such a merge landed it is appended
# to state/one-way-door-merges.log as one tab-separated line of epoch, task id,
# URL, verified head, and blast radius.
#
# Captain approval on the PR (audit a4-09): an attended
# --captain-approval-file <path>, passed when the captain's word approved a PR
# whose PR body's Visual review section (a sites convention) is not `none`,
# posts one GitHub PR comment whose first line is exactly
# `Approved: Arjun <YYYY-MM-DD>: <his words>` and whose second line is
# `Head: <verified head sha>`, once every other gate has passed and just before
# the forge merge, so a reader can refuse an approval left from an earlier head.
# The words are the file's non-empty lines, each trimmed and joined by one
# space; the date is the file's modification time in UTC, so write the file
# when he answers, as the bin/fm-captain-hold.sh answer --decision-file file
# that recorded it was. A file that is missing, empty, or binary refuses before
# any forge call; a comment that does not post refuses the merge. Readers such
# as sites' theme-go-live.py match `^Approved: Arjun [0-9]{4}-[0-9]{2}-[0-9]{2}: .+`.
# It is GitHub-only, refused while the away-posture record exists, and never
# skips any other gate. A github.com/arjmad/sites PR is customer-visible unless
# its body says `Visual review: none`, as pr_body_visual_review_none below
# reads it, and a body that could not be read is customer-visible too (audit
# a4-15). Once its door gate passes, such a PR is refused without
# --captain-approval-file, under any posture: standing yolo never supplies the
# flag, and while away it is refused, so the PR waits for the captain. The
# first such refusal at a head records visual_hold=<url> <head> in the task
# meta and holds the task for the captain through bin/fm-captain-hold.sh as an
# arjun-only call whose reason is exactly `Customer-visible PR <url> needs
# your yes to its Visual review: <link>`, <link> being the first http(s) URL
# in the body's Visual review section, else `the preview in its PR body`;
# Launchpad's Merges page lists a call by that form, and a later refusal at
# the same head holds nothing again. A branch standing merge places no such
# hold (main brings that call), and neither does the re-check after a branch
# update, which runs under the away record's lock. While the hold stands the
# held-task gate refuses even an approved merge, so his yes is recorded with
# `bin/fm-captain-hold.sh answer <id> --decision-file <file> --release` and the
# merge re-run with `--captain-approval-file` naming that same file. When
# such a PR is also a one-way door, its hold reason says the merge passes
# --captain-approval-file too, so one captain answer covers both flags.
#
# Effort class (fork patch, docs/fork-decisions/2026-11-27-effort-class-split.md):
# a task whose data/<id>/brief.md carries the ship scaffold's Class instruction
# (fm_pr_class_brief_requires in bin/fm-pr-class-lib.sh, which owns the line,
# its words, and the marker) is refused, on every forge and under any posture,
# until its PR body carries one `Class: <word>` line with a known word, and a
# body that could not be read is refused too. A task with no such brief merges
# as before: a ship briefed before the line existed, a capture or other
# machine PR with no scaffold brief, and a no-mistakes or local-only ship. It
# runs just before the door gate, so the captain is never asked about a PR this
# refusal would still stop; adding the line needs no push and no new review.
# Away Class line (fork patch, docs/fork-decisions/2026-11-28-away-class-line.md):
# while the away-posture record exists, a GitHub merge run with --add-class
# <word> (a known word, chosen by the caller from the task) whose body has no
# Class line appends that one line, after one blank line, to the body exactly
# as the forge holds it, under the away record's lock, then reads the body
# back and refuses unless it is the old body plus that line. The edit can
# start a workflow at the same head, which GitHub queues asynchronously, so
# the run then waits FM_PR_GITHUB_CLASS_SETTLE seconds (default 20, at most
# 60), a bound rather than a proof that every such workflow has registered,
# and every live gate reads the pull request again, once, so a check that
# registered as pending or red refuses; the merge then runs as usual. A run
# writes at most once and never after the merge lock is held, and a line gone
# again on a later read refuses and holds for the captain's return. That is
# the only PR write away authority makes before a merge. The flag writes nothing and
# refuses for a body that already carries another Class word or an invalid
# one, a body that changed since the live verify, a body where the appended
# line would not read as that word (an unclosed code fence), or a task whose
# brief asks for no line; it is refused attended,
# where the line is added by hand, and on GitLab and Forgejo. A body already
# carrying the same word merges without a write, so a re-run is safe.
#
# Branch standing merges (fork patch, docs/fork-decisions.md 2026-10-27): while
# attended, the supervision branch actor merges only the class Arjun named for
# it, and require_merge_actor below owns that class. The pull request is on
# GitHub, so it carries the merge-gate code review; the task record says
# yolo=on, so its standing posture already lets firstmate merge it; no
# override flag is passed (--attended-override, --allow-red, --allow-missing,
# --waive-review, --one-way-approved, --allow-revert), so it is green at its live head and
# reviewed under the ordinary gates below; and its Merge Danger names an
# explicit two-way door, so a body with no Door line is not enough; and the
# task's pr= already names the URL, so it is the task's ready PR. Anything
# else refuses the branch with exit 6 before any forge merge or captain hold,
# naming each reason and leaving the merge to MAIN; a refusal by the ordinary
# gates below exits 6 for the branch the same way. Whether a pull request is
# security-sensitive is the branch's reading under bin/fm-branch-prompt.sh,
# since no record states it. Such a merge persists the authority branch and
# publishes a silent landed branch outcome rather than a check wake
# (bin/fm-merge-outcome-lib.sh, origin branch). The away posture is unchanged:
# a branch under a live away record merges under away authority as before.
# Landed work (fork patch, docs/fork-decisions.md 2026-10-28): after the live
# green check, a GitHub merge, companion PRs included, is refused when merging
# the verified head would undo a commit its base branch already holds, naming
# each such commit and the files it would restore; bin/fm-pr-revert-lib.sh owns
# which commits are checked and what counts as undone, and a check it cannot
# complete refuses too. Once the forge confirms the merge, the merged commit
# is checked the same way against the base tip read before it, and an undone
# commit is reported as an actionable line without changing this script's exit,
# because the merge has already landed, or as a note when --allow-revert allowed it;
# a merge left in the merge queue is not checked again when it lands. An attended --allow-revert, passed only
# on the captain's explicit word for a pull request whose point is undoing that
# work, waives the pre-merge refusal for one merge; like --allow-red it is
# refused while the away-posture record exists, and it is refused on GitLab and
# Forgejo, whose merges this check does not read yet.
# Upstream syncs (fork patch, docs/fork-decisions.md 2026-11-19): a GitHub
# pull request whose verified head merged in a lineage its base branch does not
# hold merges only as a merge commit. A squash or rebase, the implicit --squash
# default included, is refused before any captain hold or forge write, and the
# refusal names -- --merge. github_side_merges owns the rule: among the commits
# of compare/BASE...HEAD, a merge commit one of whose parents after the first is
# also in that list and brings in a commit its first parent does not hold,
# other than a merge whose own first parent is listed. A merge of the base into
# the branch, this script's own behind-base update included, has only its first
# parent there and keeps squashing, and so does a pull of such an update, which
# brings in only that kind of merge. A commit list that cannot be read whole refuses too, and
# --merge needs no read. GitLab and Forgejo are not checked: this script
# imposes no squash there, and the fork lives on GitHub.
# Behind base (fork patch, docs/fork-decisions.md 2026-11-03): GitHub refuses
# to merge a pull request whose base branch requires it up to date while
# mergeStateStatus reads BEHIND. Once every gate above passes at the verified
# head, such a pull request is updated from its base once through GitHub's
# update-branch API, a merge commit bound to that head with
# expected_head_sha, never a rebase or force-push. A refused update, such as a
# conflict, leaves the pull request as it was and refuses, naming the conflict
# so the task's worker can resolve it. The run then waits, at most
# FM_PR_GITHUB_UPDATE_TIMEOUT seconds (default 900) polling every
# FM_PR_GITHUB_UPDATE_POLL seconds (default 15), with the task's control lock
# released, until the new head shows every unwaived required check and no
# check still running; a timeout refuses as not merged, and a run stopped
# mid-wait leaves an updated pull request that a later run merges once green. Every gate then runs again on the
# new head: green and required checks, landed work, code review and the door.
# Only legacy records can carry over. A bounded PR must review the new
# head, even for the same patch. Plan checks whether a delta is safe. A head
# still BEHIND after that one update refuses. A one-way door merging on
# --one-way-approved and a caller-requested --auto are never updated, because
# the new head would be a new merge call or the update would outlive this run.
# A run whose caller pinned --expected-head is never updated here either,
# because the pin refuses the new head, and a run given explicit
# --update-branch consent takes the bounded update described above instead,
# after which the landed-work and code-review gates run again on the new head.
# A pinned head still BEHIND without that consent refuses; a one-way door
# merging on --one-way-approved refuses the consent, because the updated head
# would be a new merge call, and without it goes to the forge as before, like
# a caller's --auto.
# Later rulings (fork patch, docs/fork-decisions/2026-11-25-later-rulings-at-landing.md):
# once the captain-hold check passes, bin/fm-later-rulings.sh --found-only
# prints, as note: lines on stderr, any captain ruling dated on or after the
# task's recorded approval. It is advisory: it never refuses the merge, its
# one backlog row read keeps that read's usual time bound, and a failure to
# read is silent.
# Home patch (audit a1-61): when the task left data/<id>/home-patch.md, its
# diff and verdict from bin/fm-home-patch.sh show print as note: lines just
# before the forge merge (an attended run records the digest it showed, with
# --record, for teardown's apply --shown), and once the forge confirms an attended merge the
# patch is applied through bin/fm-home-patch.sh apply --digest with the digest
# shown, so a patch changed in between is not applied; that script owns the
# format, what a patch may change, and the applied record. A merge under away
# or branch authority, a patch that appeared or did not apply when shown, leaves
# it unapplied with an actionable line, a companion PR never touches it, and
# neither step changes this script's exit.
# Usage: fm-pr-merge.sh <task-id> <pr-url> [--attended-override] [--update-branch] [--expected-head <full-sha>] [--allow-red <check-name>]... [--allow-missing <check-name>] [--allow-no-pipeline] [--waive-review <reason>] [--one-way-approved] [--allow-revert] [--captain-approval-file <path>] [--add-class <word>] [-- <extra forge merge args>]
#
# On GitLab, this script confirms the MR is actually merged before reporting it;
# an auto-merge-queued or unconfirmed request leaves the poll armed and records
# no landed outcome. bin/fm-merge-outcome-lib.sh owns a confirmed merge's
# destination, normal-case deduplication, and at-least-once recovery.
# A landed merge whose outcome cannot be written is reported loudly rather than
# misreported as a failed merge.
# After a confirmed merge, it runs bin/fm-fleet-sync.sh on the task's project=
# so the clone and its config/live-checkouts entries go live at once; the sync's
# lines follow on stdout, and its outcome never changes this script's exit.
# For each live checkout whose post-update command ran, one "post-merge:" line
# follows them: that deploy, and any restart it makes, is done, so the steer
# that resumes the task's worker asks only for read-only checks.
set -eu

usage() {
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

case "${1:-}" in
  -h | --help)
    usage
    exit 0
    ;;
esac

# A link to this script, such as one on PATH, resolves to the home it lives in.
fm_self=${BASH_SOURCE[0]}
while [ -L "$fm_self" ]; do
  fm_link=$(readlink "$fm_self")
  case $fm_link in /*) fm_self=$fm_link ;; *) fm_self=$(dirname "$fm_self")/$fm_link ;; esac
done
SCRIPT_DIR="$(cd "$(dirname "$fm_self")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-pr-class-lib.sh
. "$SCRIPT_DIR/fm-pr-class-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-merge-outcome-lib.sh
. "$SCRIPT_DIR/fm-merge-outcome-lib.sh"
# shellcheck source=bin/fm-merge-authority-lib.sh
. "$SCRIPT_DIR/fm-merge-authority-lib.sh"
# shellcheck source=bin/fm-afk-contract.sh
. "$SCRIPT_DIR/fm-afk-contract.sh"
# shellcheck source=bin/fm-pr-revert-lib.sh
. "$SCRIPT_DIR/fm-pr-revert-lib.sh"

# A direct session's URL-first form (see the header): a URL is never a valid
# task id, so the two forms cannot be confused, and the task form never falls
# back to it when its task has no metadata.
DIRECT=false
if [ "$#" -ge 1 ] && ! fm_pr_task_id_valid "$1" && fm_pr_url_parse "$1"; then
  DIRECT=true
  ID=direct
  RAW_URL=$1
  ARGS_TAKEN=1
else
  if [ "$#" -lt 2 ]; then
    echo "error: invalid PR merge request" >&2
    exit 2
  fi
  ID=$1
  RAW_URL=$2
  ARGS_TAKEN=2
fi
if ! fm_pr_task_id_valid "$ID" || ! fm_pr_url_parse "$RAW_URL"; then
  echo "error: invalid PR merge request" >&2
  exit 2
fi
URL=$FM_PR_URL
# What a refusal tells the caller to re-run and whom to steer: a direct merge
# names its URL-first form and the pull request's author, never the placeholder
# task id.
MERGE_RETRY_TARGET="$ID $URL"
MERGE_BRANCH_OWNER="task $ID's worker"
if [ "$DIRECT" = true ]; then
  MERGE_RETRY_TARGET=$URL
  MERGE_BRANCH_OWNER="the pull request's author"
fi
PROVIDER=$FM_PR_PROVIDER
PR_HOST=$FM_PR_HOST
PR_PATH=$FM_PR_PATH
PR_OWNER=$FM_PR_OWNER
PR_REPO=$FM_PR_REPO
PR_NUMBER=$FM_PR_NUMBER
# gh and gh-axi address github.com unless told otherwise, so a GitHub Enterprise
# host is exported once here and every forge call this run makes addresses the
# host the parsed identity names, including the gh merge command that carries
# only owner and repository. A gitlab, gerrit, or forgejo run keeps its own
# per-call host handling.
if [ "$PROVIDER" = github ]; then
  fm_pr_github_host_export "$PR_HOST"
fi
# glab resolves the instance from the project URL passed to -R, so the host is
# rebuilt from the parsed identity rather than read from any ambient default.
PROJECT_URL="https://$FM_PR_HOST/$FM_PR_PATH"
# Firstmate never submits a Gerrit change, even though gerrit-axi can, so the
# refusal is stated rather than left as a silently absent provider branch.
# Submitting a Gerrit change means first recording a Code-Review+2, which is a
# positive attributed claim that a named human approved the change, read by
# colleagues and by any audit of the repository. Firstmate must not manufacture
# one. The server permitting self-approval is what makes this a policy boundary
# rather than a capability limit, so it is enforced here rather than assumed.
if [ "$PROVIDER" = gerrit ]; then
  echo "error: firstmate does not submit a Gerrit change: submitting requires an attributed human approval it must not manufacture, so a human submits the change on the server" >&2
  exit 2
fi
shift "$ARGS_TAKEN"
ATTENDED_OVERRIDE=false
UPDATE_BRANCH=false
ALLOW_NO_PIPELINE=false
ALLOW_RED=()
RED_WAIVED=
ALLOW_MISSING=()
WAIVE_REVIEW=
ONE_WAY_APPROVED=false
ALLOW_REVERT=false
CAPTAIN_APPROVAL_FILE=
CAPTAIN_APPROVAL_LINE=
ADD_CLASS=
FM_PR_CLASS_WRITTEN=false
FM_PR_CLASS_REVERIFIED=false
EXPECTED_HEAD=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --add-class)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "error: --add-class needs a class word" >&2; exit 2; }
      [ -z "$ADD_CLASS" ] || { echo "error: --add-class may be specified only once" >&2; exit 2; }
      ADD_CLASS=$2
      shift 2
      ;;
    --add-class=*)
      echo "error: --add-class requires a separate class word argument" >&2
      exit 2
      ;;
    --allow-revert)
      ALLOW_REVERT=true
      shift
      ;;
    --allow-revert=*)
      echo "error: --allow-revert takes no value" >&2
      exit 2
      ;;
    --captain-approval-file)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "error: --captain-approval-file needs a file path" >&2; exit 2; }
      CAPTAIN_APPROVAL_FILE=$2
      shift 2
      ;;
    --captain-approval-file=*)
      CAPTAIN_APPROVAL_FILE=${1#--captain-approval-file=}
      [ -n "$CAPTAIN_APPROVAL_FILE" ] || { echo "error: --captain-approval-file needs a file path" >&2; exit 2; }
      shift
      ;;
    --one-way-approved)
      ONE_WAY_APPROVED=true
      shift
      ;;
    --one-way-approved=*)
      echo "error: --one-way-approved takes no value" >&2
      exit 2
      ;;
    --attended-override)
      ATTENDED_OVERRIDE=true
      shift
      ;;
    --update-branch)
      UPDATE_BRANCH=true
      shift
      ;;
    --update-branch=*)
      echo "error: --update-branch takes no value" >&2
      exit 2
      ;;
    --attended-override=*)
      echo "error: --attended-override takes no value" >&2
      exit 2
      ;;
    --allow-red)
      [ -n "${2:-}" ] || { echo "error: --allow-red requires a check name" >&2; exit 2; }
      # The label a red check with no name is reported under is no name.
      [ "$2" != "(unnamed check)" ] || { echo "error: --allow-red cannot waive an unnamed check" >&2; exit 2; }
      for check in ${ALLOW_RED[@]+"${ALLOW_RED[@]}"}; do
        [ "$check" != "$2" ] || { printf "error: --allow-red names '%s' twice\n" "$2" >&2; exit 2; }
      done
      ALLOW_RED+=("$2")
      shift 2
      ;;
    --allow-red=*)
      echo "error: --allow-red requires a separate check name argument" >&2
      exit 2
      ;;
    --allow-missing)
      [ -n "${2:-}" ] || { echo "error: --allow-missing requires a check name" >&2; exit 2; }
      [ "${#ALLOW_MISSING[@]}" -eq 0 ] || { echo "error: --allow-missing may be specified only once" >&2; exit 2; }
      ALLOW_MISSING+=("$2")
      shift 2
      ;;
    --allow-missing=*)
      echo "error: --allow-missing requires a separate check name argument" >&2
      exit 2
      ;;
    --waive-review)
      [ -n "${2:-}" ] || { echo "error: --waive-review requires a reason" >&2; exit 2; }
      [ -z "$WAIVE_REVIEW" ] || { echo "error: --waive-review may be specified only once" >&2; exit 2; }
      case "$2" in
        *$'\n'*|*$'\t'*) echo "error: --waive-review takes a one-line reason" >&2; exit 2 ;;
      esac
      WAIVE_REVIEW=$2
      shift 2
      ;;
    --waive-review=*)
      echo "error: --waive-review requires a separate reason argument" >&2
      exit 2
      ;;
    --allow-no-pipeline)
      ALLOW_NO_PIPELINE=true
      shift
      ;;
    --allow-no-pipeline=*)
      echo "error: --allow-no-pipeline takes no value" >&2
      exit 2
      ;;
    --expected-head)
      if [ -n "$EXPECTED_HEAD" ]; then
        echo "error: --expected-head may be specified only once" >&2
        exit 2
      fi
      case "${2:-}" in
        ''|--*)
          echo "error: --expected-head requires a full commit sha" >&2
          exit 2
          ;;
      esac
      EXPECTED_HEAD=$2
      shift 2
      ;;
    --expected-head=*)
      echo "error: --expected-head requires a separate full commit sha argument" >&2
      exit 2
      ;;
    --) shift; break ;;
    *) break ;;
  esac
done
if [ "$UPDATE_BRANCH" = true ] && [ "$PROVIDER" != github ]; then
  echo "error: --update-branch applies only to GitHub" >&2
  exit 2
fi
# The captain-approval line (see the header) is read and refused here, before
# any forge call, so a bad file never reaches a merge.
if [ -n "$CAPTAIN_APPROVAL_FILE" ]; then
  if [ "$PROVIDER" != github ]; then
    echo "error: --captain-approval-file applies only to GitHub" >&2
    exit 2
  fi
  if [ ! -f "$CAPTAIN_APPROVAL_FILE" ] || [ ! -r "$CAPTAIN_APPROVAL_FILE" ]; then
    printf 'error: --captain-approval-file %s is not a readable file\n' "$CAPTAIN_APPROVAL_FILE" >&2
    exit 2
  fi
  # A ./ prefix keeps grep from reading a leading - as an option and BSD date
  # from reading a numeric name as epoch seconds.
  approval_path=$CAPTAIN_APPROVAL_FILE
  case "$approval_path" in /*) ;; *) approval_path=./$approval_path ;; esac
  # -I reads a binary file as no match, so it refuses as empty.
  approval_words=$(LC_ALL=C grep -I -v '^[[:space:]]*$' "$approval_path" || true)
  approval_words=$(printf '%s\n' "$approval_words" | tr -d '\r' \
    | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | paste -sd ' ' -)
  if [ -z "$approval_words" ]; then
    printf 'error: --captain-approval-file %s holds no text: it must hold the captain'"'"'s words\n' "$CAPTAIN_APPROVAL_FILE" >&2
    exit 2
  fi
  approval_date=$(TZ=UTC date -u -r "$approval_path" +%Y-%m-%d 2>/dev/null) || approval_date=
  case "$approval_date" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
    *)
      printf 'error: the decision time of --captain-approval-file %s could not be read\n' "$CAPTAIN_APPROVAL_FILE" >&2
      exit 2
      ;;
  esac
  CAPTAIN_APPROVAL_LINE="Approved: Arjun $approval_date: $approval_words"
fi
if [ -n "$ADD_CLASS" ]; then
  if [ "$PROVIDER" != github ]; then
    echo "error: --add-class applies only to GitHub" >&2
    exit 2
  fi
  if ! fm_pr_class_valid "$ADD_CLASS"; then
    printf "error: --add-class '%s' is not one of: %s\n" "$ADD_CLASS" "$FM_PR_CLASS_WORDS" >&2
    exit 2
  fi
fi
if [ -n "$EXPECTED_HEAD" ] && ! fm_pr_head_valid "$EXPECTED_HEAD"; then
  echo "error: --expected-head requires a full lowercase commit sha" >&2
  exit 2
fi
# --allow-red names check runs to waive, which only GitHub's per-check
# reading can match. GitLab and Forgejo each collapse their checks into a
# single head verdict - a head pipeline status and a combined commit status -
# so there is no per-check name to waive there; GitLab's only waiver is the
# whole-pipeline absence --allow-no-pipeline covers. Refuse the combination
# rather than accept a flag that would be silently dropped into a refusal the
# caller cannot explain.
if [ "${#ALLOW_RED[@]}" -gt 0 ]; then
  case "$PROVIDER" in
    gitlab)
      echo "error: --allow-red does not apply to GitLab, where a merge already requires the head pipeline to have succeeded; --allow-no-pipeline waives only a merge request with no head pipeline at all" >&2
      exit 2
      ;;
    forgejo)
      echo "error: --allow-red does not apply to Forgejo, where a merge already requires the head's combined commit status to have succeeded" >&2
      exit 2
      ;;
  esac
fi
if [ "$ALLOW_REVERT" = true ] && [ "$PROVIDER" != github ]; then
  echo "error: --allow-revert applies only to GitHub, the one forge whose merges are checked for undone landed work" >&2
  exit 2
fi
if [ -n "$WAIVE_REVIEW" ] && [ "$PROVIDER" != github ]; then
  echo "error: --waive-review applies only to GitHub, the one forge whose merges carry a code review" >&2
  exit 2
fi
# --allow-no-pipeline waives only GitLab's own reading of a merge request that
# has no head pipeline at all. GitHub's per-check waivers and Forgejo's
# combined status have no such state to waive, so it is refused there too.
if [ "$ALLOW_NO_PIPELINE" = true ] && [ "$PROVIDER" != gitlab ]; then
  echo "error: --allow-no-pipeline applies only to GitLab, where it waives a merge request that has no head pipeline at all" >&2
  exit 2
fi
if [ "${#ALLOW_MISSING[@]}" -gt 0 ]; then
  case "$PROVIDER" in
    gitlab)
      echo "error: --allow-missing does not apply to GitLab, where a merge already requires the head pipeline to have succeeded; --allow-no-pipeline waives only a merge request with no head pipeline at all" >&2
      exit 2
      ;;
    forgejo)
      echo "error: --allow-missing does not apply to Forgejo, where a merge already requires the head's combined commit status to have succeeded" >&2
      exit 2
      ;;
  esac
fi

caller_has_merge_method() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --squash|--merge|--rebase|--method|--method=*) return 0 ;;
    esac
  done
  return 1
}

# The merge method the caller's own extra arguments named, in the --flag,
# --method <value> and --method=<value> forms caller_has_merge_method accepts.
caller_merge_method() {
  local arg method='' pending=false
  for arg in "$@"; do
    if [ "$pending" = true ]; then
      method=$arg
      pending=false
      continue
    fi
    case "$arg" in
      --squash) method=squash ;;
      --merge) method=merge ;;
      --rebase) method=rebase ;;
      --method) pending=true ;;
      --method=*) method=${arg#--method=} ;;
    esac
  done
  printf '%s' "$method"
}

# Whether the caller's own extra arguments asked for auto-merge, including the
# --flag=value spelling the forge's flag parser accepts. --disable-auto cancels
# the request, and gh exposes no short option that could bundle either flag.
caller_requested_auto_merge() {
  local arg requested=1
  for arg in "$@"; do
    case "$arg" in
      --auto) requested=0 ;;
      --auto=*)
        case "${arg#--auto=}" in
          [tT]|[tT][rR][uU][eE]|1) requested=0 ;;
          *) requested=1 ;;
        esac
        ;;
      --disable-auto) requested=1 ;;
    esac
  done
  return "$requested"
}

# Whether the caller's own extra arguments set the commit subject or body,
# including gh's -t, -b, and -F short options inside a short-option cluster.
caller_has_commit_text() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --subject|--subject=*|--body|--body=*|--body-file|--body-file=*) return 0 ;;
      --*) ;;
      -*[tbF]*) return 0 ;;
    esac
  done
  return 1
}

# The "## What Changed" section of the PR body on stdin, without its heading
# or surrounding blank lines. It ends at the next level-two heading or the
# no-mistakes attestation comment; nothing is printed when it is absent.
# Lines inside a fenced code block (``` or ~~~, closed by a run of the same
# character at least as long) are never read as a heading or that comment;
# a ``` line whose info string holds a backtick is inline code, not a fence.
what_changed_section() {
  tr -d '\r' | awk '
    # The fence run a line opens or closes with: up to three spaces of
    # indent, then three or more backticks or tildes; empty when none. A
    # backtick run followed by another backtick is inline code, not a fence.
    function fence_run(line,   s, c, n) {
      s = line
      sub(/^ ? ? ?/, "", s)
      c = substr(s, 1, 1)
      if (c != "`" && c != "~") return ""
      n = 0
      while (substr(s, n + 1, 1) == c) n++
      if (n < 3) return ""
      if (c == "`" && index(substr(s, n + 1), "`")) return ""
      return substr(s, 1, n)
    }
    {
      run = fence_run($0)
      if (fence != "") {
        rest = $0
        sub(/^ ? ? ?/, "", rest)
        rest = substr(rest, length(run) + 1)
        if (run != "" && substr(run, 1, 1) == substr(fence, 1, 1) \
          && length(run) >= length(fence) && rest ~ /^[[:space:]]*$/) fence = ""
        if (inside) lines[++n] = $0
        next
      }
      if (run != "") {
        fence = run
        if (inside) lines[++n] = $0
        next
      }
    }
    /^## / { if (inside) exit; if ($0 ~ /^## What Changed[[:space:]]*$/) { inside = 1; next } }
    inside && /^<!-- no-mistakes-/ { exit }
    inside { lines[++n] = $0 }
    END {
      first = 1; last = n
      while (first <= last && lines[first] ~ /^[[:space:]]*$/) first++
      while (last >= first && lines[last] ~ /^[[:space:]]*$/) last--
      for (i = first; i <= last; i++) print lines[i]
    }'
}

# Opt-in config/pr-squash-summary: a GitHub squash merge whose caller passed no
# commit text of its own gets the PR title plus " (#N)" as its subject and the
# body's What Changed section as its body. Without that section, or when the PR
# text cannot be read, the repository's own squash text stands.
github_add_squash_summary() {
  local json title body
  case "$(caller_merge_method "$@")" in
    ''|[sS][qQ][uU][aA][sS][hH]) ;;
    *) return 0 ;;
  esac
  [ -e "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/pr-squash-summary" ] || return 0
  caller_has_commit_text "$@" && return 0
  if ! json=$(gh pr view "$URL" --json title,body 2>/dev/null) \
    || ! title=$(printf '%s' "$json" | jq -er '.title | strings | select(length > 0)' 2>/dev/null) \
    || ! body=$(printf '%s' "$json" | jq -r '.body // "" | strings' 2>/dev/null); then
    printf 'note: could not read the title and body of %s; the squash commit keeps the repository default text\n' "$URL" >&2
    return 0
  fi
  body=$(printf '%s\n' "$body" | what_changed_section)
  [ -n "$body" ] || return 0
  merge_args+=(--subject "$title (#$PR_NUMBER)" --body "$body")
}

reject_repo_overrides() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --repo|--repo=*)
        echo "error: extra merge arguments must not override the repository" >&2
        return 1
        ;;
      --*) ;;
      # A single-dash argument is a short-option cluster, which both CLIs expand
      # one character at a time, so -yR carries --repo exactly as a bare -R does.
      -*R*)
        echo "error: extra merge arguments must not override the repository" >&2
        return 1
        ;;
    esac
  done
}

reject_head_overrides() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --sha|--sha=*|--match-head-commit|--match-head-commit=*)
        echo "error: extra merge arguments must not override the head commit" >&2
        return 1
        ;;
    esac
  done
}

reject_protected_forge_args() {
  local arg
  [ "$ATTENDED_OVERRIDE" = true ] && return 0
  for arg in "$@"; do
    case "$arg" in
      --auto|--auto=*|--admin|--admin=*|--delete-branch|--delete-branch=*|--remove-source-branch|--remove-source-branch=*)
        echo "error: extra merge arguments must not request auto-merge, a protection bypass, or branch deletion; pass --attended-override only for an explicit captain instruction" >&2
        return 1
        ;;
      --*) ;;
      # A single-dash argument is a short-option cluster. -d is gh's
      # --delete-branch, and -yd carries it the same way -yR carries --repo.
      -*d*)
        echo "error: extra merge arguments must not request auto-merge, a protection bypass, or branch deletion; pass --attended-override only for an explicit captain instruction" >&2
        return 1
        ;;
    esac
  done
}

# A GitHub merge method flag carrying a value, long (--merge=false) or ending a
# short-option cluster (-sm=false). gh honors the value, so one could undo the
# bare flag caller_merge_method reads and squash past the sync gate. gh's
# value-taking short options (t, b, F, A, R) end the cluster.
reject_method_flag_values() {
  local arg short='^-[^-tbFAR=]*[msr]='
  [ "$PROVIDER" = github ] || return 0
  for arg in "$@"; do
    case "$arg" in
      --squash=*|--merge=*|--rebase=*) ;;
      *) [[ $arg =~ $short ]] || continue ;;
    esac
    echo "error: extra merge arguments must name the merge method as --squash, --merge, or --rebase, without a value" >&2
    return 1
  done
}

# A GitHub merge method flag right after an option that takes a value: gh reads
# it as that value, while caller_merge_method reads a method, so a squash would
# pass the sync gate as a merge commit. gh's value-taking options are the ones
# listed here, the refused head and repository overrides, and their short forms.
reject_method_flag_as_value() {
  local arg previous='' takes_value='^-[^-tbFAR=]*[tbFA]$'
  [ "$PROVIDER" = github ] || return 0
  for arg in "$@"; do
    case "$previous" in
      --subject|--body|--body-file|--author-email) ;;
      *) [[ $previous =~ $takes_value ]] || { previous=$arg; continue; } ;;
    esac
    case "$arg" in
      --squash|--merge|--rebase|--method|--method=*)
        echo "error: extra merge arguments must not give a merge method flag as the value of another option ($previous $arg); join such a value with =, as in --subject=$arg" >&2
        return 1
        ;;
    esac
    previous=$arg
  done
}

reject_repo_overrides "$@" || exit 1
reject_head_overrides "$@" || exit 1
reject_method_flag_values "$@" || exit 1
reject_method_flag_as_value "$@" || exit 1
reject_protected_forge_args "$@" || exit 1

FM_PR_GITHUB_AUTO_REQUESTED=false
if [ "$PROVIDER" = github ] && caller_requested_auto_merge "$@"; then
  FM_PR_GITHUB_AUTO_REQUESTED=true
fi
FM_PR_GITLAB_ASYNC_REQUESTED=false
if [ "$PROVIDER" = gitlab ]; then
  for arg in "$@"; do
    case "$arg" in
      --auto-merge|--when-pipeline-succeeds) FM_PR_GITLAB_ASYNC_REQUESTED=true ;;
      --auto-merge=*|--when-pipeline-succeeds=*)
        case "${arg#*=}" in
          [tT]|[tT][rR][uU][eE]|1) FM_PR_GITLAB_ASYNC_REQUESTED=true ;;
          [fF]|[fF][aA][lL][sS][eE]|0) FM_PR_GITLAB_ASYNC_REQUESTED=false ;;
        esac
        ;;
    esac
  done
fi
FM_PR_AWAY_POSTURE=false

fm_backlog_directory_present "$STATE" "state directory" || {
  echo "error: PR merge refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
}
META="$STATE/$ID.meta"
if [ "$DIRECT" = true ]; then
  # No task: a dot name no task id can take, which nothing ever creates.
  META="$STATE/.direct-merge.meta"
  # A URL a task records is that task's to merge (see the header). Forges
  # take any letter case in an owner or repository name, so case never hides
  # a recorded URL.
  direct_owner=$(find "$STATE" -maxdepth 1 -name '*.meta' -type f ! -name '.*' -print 2>/dev/null \
    | while IFS= read -r direct_meta; do
        if awk -v url="$URL" '
            BEGIN { url = tolower(url) }
            index($0, "pr=") == 1 && tolower(substr($0, 4)) == url { found = 1 }
            index($0, "also_pr_") == 1 && tolower(substr($0, index($0, "=") + 1)) == url { found = 1 }
            END { exit !found }' "$direct_meta"; then
          direct_meta=${direct_meta##*/}
          printf '%s\n' "${direct_meta%.meta}"
        fi
      done | sort | head -n 1)
  if [ -n "$direct_owner" ]; then
    printf 'error: PR merge refused: firstmate task %s records %s, so that task merges it with its holds and outcome: fm-pr-merge.sh %s %s (firstmate runs it; from another session, hand it to firstmate)\n' \
      "$direct_owner" "$URL" "$direct_owner" "$URL" >&2
    exit 1
  fi
fi
# A companion PR recorded on this task (see the header).
COMPANION_REPO=
if [ "$DIRECT" = false ] && [ -f "$META" ] && [ ! -L "$META" ]; then
  COMPANION_REPO=$(awk -v url="$URL" '
    index($0, "also_pr_") == 1 {
      key = substr($0, 1, index($0, "=") - 1)
      if (substr($0, length(key) + 2) == url && key ~ /^also_pr_[A-Za-z0-9_-]+$/) found = substr(key, 9)
    }
    END { print found }
  ' "$META")
fi

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# Role partition: merging is MAIN-owned while attended, except the branch
# standing class in the header (contract: bin/fm-lease-lib.sh; no-op in homes
# without a branch actor). While the away-posture record exists main is parked
# and this one action relocates to the branch, which then meets exactly the
# same gates below as main would: green at its live head, synchronous, under
# the record lock. This precedes the task record's other reads, because the
# wrong actor is refused for its role whatever that record says.
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"

# The merge actor (see the header's branch standing paragraph). MAIN, and the
# branch while the away record relocates MAIN's authority, pass to the gates
# below unchanged. An attended branch passes only for the standing class; every
# reason it falls outside is named, and it exits before any forge merge or
# captain hold. Run
# again under the away record's lock and from the door gate, so a posture that
# changed in between still meets the whole class.
FM_PR_BRANCH_STANDING=false
FM_PR_DOOR=
require_merge_actor() {
  local actor reasons='' yolo=''
  FM_PR_BRANCH_STANDING=false
  actor=$(fm_lease_actor) || exit "$FM_LEASE_REFUSE_EXIT"
  if [ "$actor" != branch ] || fm_lease_away_relocated; then
    fm_lease_forbid_branch "PR merge (fm-pr-merge)" --away-relocated
    return 0
  fi
  [ "$PROVIDER" = github ] \
    || reasons="$reasons"$'\n'"  - it is not a GitHub pull request, the one forge whose merges carry the merge-gate code review"
  if [ -f "$META" ] && [ ! -L "$META" ]; then
    yolo=$(sed -n 's/^yolo=//p' "$META" 2>/dev/null | tail -n 1)
  fi
  [ "$yolo" = on ] \
    || reasons="$reasons"$'\n'"  - task $ID does not record yolo=on, so its standing posture does not let firstmate merge it"
  # A companion URL was already matched to its also_pr_<repo>= line above.
  [ -n "$COMPANION_REPO" ] || [ "$(sed -n 's/^pr=//p' "$META" 2>/dev/null | tail -n 1)" = "$URL" ] \
    || reasons="$reasons"$'\n'"  - task $ID does not record $URL as its pr=, so it is not the task's ready pull request"
  [ "$ATTENDED_OVERRIDE" = false ] && [ "${#ALLOW_RED[@]}" -eq 0 ] \
    && [ "${#ALLOW_MISSING[@]}" -eq 0 ] && [ -z "$WAIVE_REVIEW" ] \
    && [ "$ONE_WAY_APPROVED" = false ] && [ "$ALLOW_NO_PIPELINE" = false ] \
    && [ "$ALLOW_REVERT" = false ] && [ -z "$CAPTAIN_APPROVAL_FILE" ] \
    || reasons="$reasons"$'\n'"  - an override flag needs the captain's word through main"
  case "$FM_PR_DOOR" in
    ''|two-way) ;;
    *) reasons="$reasons"$'\n'"  - its Merge Danger does not name an explicit two-way door (read: $FM_PR_DOOR)" ;;
  esac
  if [ -n "$reasons" ]; then
    printf 'error: PR merge (fm-pr-merge) refused for the supervision branch, which merges only a green, reviewed, two-way door GitHub pull request of a yolo task:%s\n' "$reasons" >&2
    echo "error: leave this merge to main: report it with verdict captain and the PR URL (role partition: docs/pi-supervision-branch.md)" >&2
    exit "$FM_LEASE_REFUSE_EXIT"
  fi
  FM_PR_BRANCH_STANDING=true
}
require_merge_actor

MERGE_EXPECTED_SPAWN_GEN=
# The control lock serializes merges of one task, or of one pull request for a
# direct session, whose key no task id can take.
MERGE_CONTROL_LOCK_PATH="$STATE/.control-$ID.lock"
if [ "$DIRECT" = true ]; then
  # Lower case, as the ownership scan reads it, so two spellings share a lock.
  MERGE_CONTROL_LOCK_PATH="$STATE/.control-direct-$(printf '%s' "$PR_HOST/$PR_PATH/$PR_NUMBER" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9._-' '_').lock"
else
  if [ ! -f "$META" ] || [ -L "$META" ]; then
    echo "error: task metadata is unavailable" >&2
    exit 1
  fi
  if ! fm_backlog_meta_spawn_gen_optional "$META" "$STATE"; then
    echo "error: PR merge refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
    exit 1
  fi
  MERGE_EXPECTED_SPAWN_GEN=$FM_BACKLOG_META_SPAWN_GEN
fi

MERGE_CONTROL_LOCK=
MERGE_META_LOCK=
merge_control_cleanup() {
  local status=$?
  # Every refusal of a branch standing merge, ordinary gates included, leaves
  # the merge to main with exit 6 (see the header). A failure after the forge
  # accepted the merge keeps its own status: there is nothing left to merge.
  [ -z "$MERGE_META_LOCK" ] || fm_lock_release "$MERGE_META_LOCK" || true
  fm_afk_contract_lock_release || true
  [ -z "$MERGE_CONTROL_LOCK" ] || fm_lock_release "$MERGE_CONTROL_LOCK" || true
  if [ "$status" -ne 0 ] && [ "$FM_PR_BRANCH_STANDING" = true ] \
    && [ "${FM_PR_GITHUB_MERGE_ACCEPTED:-false}" != true ] \
    && [ "${FM_PR_FORGE_TOOK_MERGE:-false}" != true ]; then
    echo "error: leave this merge to main: report it with verdict captain and the PR URL (role partition: docs/pi-supervision-branch.md)" >&2
    exit "$FM_LEASE_REFUSE_EXIT"
  fi
}
trap merge_control_cleanup EXIT
MERGE_CONTROL_LOCK=$MERGE_CONTROL_LOCK_PATH
fm_lock_acquire_wait "$MERGE_CONTROL_LOCK"
# This run now holds the task's control lock, so any gate it runs must not take
# that same lock again: a local-only named-head pin would otherwise deadlock
# against its own merge. Exported for bin/fm-pr-check.sh, which passes
# control-locked to fm_dod_accept_ship_done when it sees this marker.
FM_MERGE_HOLDS_CONTROL_LOCK=1
export FM_MERGE_HOLDS_CONTROL_LOCK
if [ "$DIRECT" = false ]; then
  if ! fm_backlog_meta_spawn_gen_optional "$META" "$STATE"; then
    echo "error: task $ID changed while waiting to merge; refusing: $FM_BACKLOG_TRANSITION_ERROR" >&2
    exit 1
  fi
  if [ "$FM_BACKLOG_META_SPAWN_GEN" != "$MERGE_EXPECTED_SPAWN_GEN" ]; then
    echo "error: task $ID changed incarnation while waiting to merge; refusing" >&2
    exit 1
  fi
fi

# Reading the merge request state needs both tools. Report them together and
# before anything is recorded, so a missing tool is a named prerequisite rather
# than a merge that is armed and then refused for an unexplained reason.
GITLAB_MISSING=
if [ "$PROVIDER" = gitlab ]; then
  command -v glab >/dev/null 2>&1 || GITLAB_MISSING="glab"
  if ! command -v jq >/dev/null 2>&1; then
    GITLAB_MISSING="${GITLAB_MISSING:+$GITLAB_MISSING and }jq"
  fi
  if [ -n "$GITLAB_MISSING" ]; then
    echo "error: merging a GitLab merge request requires $GITLAB_MISSING on PATH" >&2
    exit 1
  fi
fi
GITHUB_MISSING=
if [ "$PROVIDER" = github ]; then
  command -v gh >/dev/null 2>&1 || GITHUB_MISSING="gh"
  if ! command -v jq >/dev/null 2>&1; then
    GITHUB_MISSING="${GITHUB_MISSING:+$GITHUB_MISSING and }jq"
  fi
  if [ -n "$GITHUB_MISSING" ]; then
    echo "error: merging a GitHub pull request requires $GITHUB_MISSING on PATH" >&2
    exit 1
  fi
fi
# tea addresses a repo by slug only; the host comes from a named "tea login"
# rather than the URL, so the login registered for this exact host is
# resolved here too (bin/fm-pr-check.sh already refused arming without one,
# but a login can be removed or renamed after arming, so this is re-derived
# fresh rather than trusted from that earlier check).
FORGEJO_MISSING=
FORGEJO_LOGIN=
if [ "$PROVIDER" = forgejo ]; then
  command -v tea >/dev/null 2>&1 || FORGEJO_MISSING="tea"
  if ! command -v jq >/dev/null 2>&1; then
    FORGEJO_MISSING="${FORGEJO_MISSING:+$FORGEJO_MISSING and }jq"
  fi
  if [ -n "$FORGEJO_MISSING" ]; then
    echo "error: merging a Forgejo pull request requires $FORGEJO_MISSING on PATH" >&2
    exit 1
  fi
  FORGEJO_LOGIN=$(fm_pr_forgejo_login "$PR_HOST") || {
    echo "error: merging a Forgejo pull request at $PR_HOST requires exactly one 'tea login' registered for that host (see 'tea login list')" >&2
    exit 1
  }
fi

# The recorded head is read before bin/fm-pr-check.sh rewrites the metadata,
# because that script re-records pr= and drops a pr_head= it cannot resolve.
RECORDED_HEAD=
if [ "$DIRECT" = false ] && { [ "$PROVIDER" = gitlab ] || [ "$PROVIDER" = forgejo ]; }; then
  RECORDED_HEAD=$(grep '^pr_head=' "$META" | tail -1 | cut -d= -f2- || true)
fi

# Pre-merge conditions for a GitLab merge request, read from one live view of
# the merge request. Sets FM_PR_MERGE_HEAD to the verified head on success and
# returns non-zero after reporting every condition that failed.
FM_PR_MERGE_HEAD=
FM_PR_GITLAB_ASYNC_CONFIGURED=false
FM_PR_EXPECTED_HEAD_REFUSAL=

note_expected_head() {
  if [ -n "$EXPECTED_HEAD" ] && [ "$1" != "$EXPECTED_HEAD" ]; then
    FM_PR_EXPECTED_HEAD_REFUSAL="  - the live head is \"$1\", not the expected head $EXPECTED_HEAD"
  else
    FM_PR_EXPECTED_HEAD_REFUSAL=
  fi
}

gitlab_verify_mergeable() {
  local json fields line pipeline_waived
  local total=0 named=0 refusals=''
  local state='' detail='' conflicts='' discussions=''
  local live_head='' pipeline_sha='' pipeline_status='' pipeline_absent='' async_configured=''

  # GITLAB_HOST is set to the same host the project URL already carries, so the
  # instance is taken from the parsed URL by both signals and never from the
  # operator's configured default.
  if ! json=$(GITLAB_HOST="$FM_PR_HOST" glab mr view "$PR_NUMBER" -R "$PROJECT_URL" -F json 2>/dev/null) \
    || [ -z "$json" ]; then
    echo "error: could not read the GitLab merge request state before merging" >&2
    return 1
  fi
  # One named field per line. The names keep a trailing empty value readable
  # after command substitution strips blank lines, and an absent or null field
  # becomes an empty string or the literal "null", neither of which satisfies any
  # check below, so an unreadable field refuses the merge instead of passing it.
  if ! fields=$(printf '%s' "$json" | jq -r '
      if type == "object" then
        "state=" + ((.state // "") | tostring),
        "detail=" + ((.detailed_merge_status // "") | tostring),
        "conflicts=" + (.has_conflicts | tostring),
        "discussions=" + (.blocking_discussions_resolved | tostring),
        "head=" + ((.sha // "") | tostring),
        "pipeline_sha=" + ((.head_pipeline.sha // "") | tostring),
        "pipeline_status=" + ((.head_pipeline.status // "") | tostring),
        "pipeline_absent=" + (if has("head_pipeline") and .head_pipeline == null then "true" else "false" end),
        "async_configured=" + (if .merge_when_pipeline_succeeds == true or (.merge_after != null) then "true" else "false" end)
      else
        error("merge request payload is not an object")
      end' 2>/dev/null); then
    echo "error: could not read the GitLab merge request state before merging" >&2
    return 1
  fi
  while IFS= read -r line; do
    total=$((total + 1))
    case "$line" in
      state=*) state=${line#state=} ;;
      detail=*) detail=${line#detail=} ;;
      conflicts=*) conflicts=${line#conflicts=} ;;
      discussions=*) discussions=${line#discussions=} ;;
      head=*) live_head=${line#head=} ;;
      pipeline_sha=*) pipeline_sha=${line#pipeline_sha=} ;;
      pipeline_status=*) pipeline_status=${line#pipeline_status=} ;;
      pipeline_absent=*) pipeline_absent=${line#pipeline_absent=} ;;
      async_configured=*) async_configured=${line#async_configured=} ;;
      *) continue ;;
    esac
    named=$((named + 1))
  done <<FIELDS
$fields
FIELDS
  # Every field named exactly once and no unnamed line: a value carrying a
  # newline would split into a line no name matches, so it is refused here
  # rather than silently truncated into a value a check could accept.
  if [ "$named" -ne 9 ] || [ "$total" -ne 9 ]; then
    echo "error: could not read the GitLab merge request state before merging" >&2
    return 1
  fi

  if ! fm_pr_head_valid "$live_head"; then
    echo "error: could not read the GitLab merge request head commit before merging" >&2
    return 1
  fi
  # A rebase moves the head and leaves the recorded value behind, so the
  # disagreement is reported and the live head is what gets verified and merged.
  if [ -n "$RECORDED_HEAD" ] && [ "$RECORDED_HEAD" != "$live_head" ]; then
    printf 'notice: recorded head %s disagrees with the live head %s; verifying the live head\n' \
      "$RECORDED_HEAD" "$live_head" >&2
  fi

  [ "$state" = opened ] \
    || refusals="$refusals  - state is \"${state:-unreadable}\", not open
"
  [ "$detail" = mergeable ] \
    || refusals="$refusals  - detailed_merge_status is \"${detail:-unreadable}\", not mergeable
"
  [ "$conflicts" = false ] \
    || refusals="$refusals  - has_conflicts is \"${conflicts:-unreadable}\", not false
"
  [ "$discussions" = true ] \
    || refusals="$refusals  - blocking_discussions_resolved is \"${discussions:-unreadable}\", not true
"
  # The waiver covers only a head_pipeline GitLab reports as null; a failed,
  # running, canceled, or stale pipeline is a verdict, not an absence of one.
  pipeline_waived=false
  if [ "$ALLOW_NO_PIPELINE" = true ] && [ "$pipeline_absent" = true ]; then
    pipeline_waived=true
  else
    [ "$pipeline_status" = success ] \
      || refusals="$refusals  - the head pipeline status is \"${pipeline_status:-none}\", not success
"
    [ "$pipeline_sha" = "$live_head" ] \
      || refusals="$refusals  - the head pipeline ran at \"${pipeline_sha:-none}\", not at the current head $live_head
"
  fi

  note_expected_head "$live_head"
  if [ -n "$FM_PR_EXPECTED_HEAD_REFUSAL" ]; then
    refusals="$refusals$FM_PR_EXPECTED_HEAD_REFUSAL
"
  fi

  if [ -n "$refusals" ]; then
    printf 'error: refusing to merge %s\n' "$URL" >&2
    printf '%s' "$refusals" >&2
    return 1
  fi

  if [ "$pipeline_waived" = true ]; then
    printf 'verified: %s is open and mergeable at head %s, with no head pipeline, waived by --allow-no-pipeline\n' \
      "$URL" "$live_head" >&2
  else
    printf 'verified: %s is open and mergeable, with a successful pipeline at head %s\n' \
      "$URL" "$live_head" >&2
  fi
  FM_PR_MERGE_HEAD=$live_head
  FM_PR_GITLAB_ASYNC_CONFIGURED=$async_configured
  FM_PR_BODY_READ=false
  FM_PR_BODY=$(printf '%s' "$json" | jq -r '.description // "" | tostring' 2>/dev/null) && FM_PR_BODY_READ=true
}

# Pre-merge conditions for a Forgejo pull request, read from one live view of
# it. tea's single-PR view ignores field selection entirely (verified against
# a real instance), so the raw API is read directly through "tea api" instead
# of any tea subcommand, exactly like glab's JSON view above but through
# Forgejo/Gitea's REST API. Sets FM_PR_MERGE_HEAD to the verified head on
# success and returns non-zero after reporting every condition that failed.
#
# Forgejo has no merge-queue or scheduled-merge concept to detect, so unlike
# GitHub and GitLab this never sets an async/queued signal: every accepted
# Forgejo merge here is immediate. Shares FM_PR_MERGE_HEAD, declared above.
forgejo_verify_mergeable() {
  local pr_json status_json fields line
  local total=0 named=0 refusals=''
  local state='' mergeable='' draft='' live_head='' ci_state='' page_state='' page_count='' page=1

  if ! pr_json=$(tea api --login "$FORGEJO_LOGIN" --repo "$PR_OWNER/$PR_REPO" \
      "/repos/{owner}/{repo}/pulls/$PR_NUMBER" 2>/dev/null) || [ -z "$pr_json" ]; then
    echo "error: could not read the Forgejo pull request state before merging" >&2
    return 1
  fi
  if ! fields=$(printf '%s' "$pr_json" | jq -r '
      if type == "object" then
        "state=" + ((.state // "") | tostring),
        "mergeable=" + (.mergeable | tostring),
        "draft=" + (.draft | tostring),
        "head=" + ((.head.sha // "") | tostring)
      else
        error("pull request payload is not an object")
      end' 2>/dev/null); then
    echo "error: could not read the Forgejo pull request state before merging" >&2
    return 1
  fi
  while IFS= read -r line; do
    total=$((total + 1))
    case "$line" in
      state=*) state=${line#state=} ;;
      mergeable=*) mergeable=${line#mergeable=} ;;
      draft=*) draft=${line#draft=} ;;
      head=*) live_head=${line#head=} ;;
      *) continue ;;
    esac
    named=$((named + 1))
  done <<FIELDS
$fields
FIELDS
  if [ "$named" -ne 4 ] || [ "$total" -ne 4 ]; then
    echo "error: could not read the Forgejo pull request state before merging" >&2
    return 1
  fi

  if ! fm_pr_head_valid "$live_head"; then
    echo "error: could not read the Forgejo pull request head commit before merging" >&2
    return 1
  fi
  if [ -n "$RECORDED_HEAD" ] && [ "$RECORDED_HEAD" != "$live_head" ]; then
    printf 'notice: recorded head %s disagrees with the live head %s; verifying the live head\n' \
      "$RECORDED_HEAD" "$live_head" >&2
  fi

  # An absent combined status (no statuses on any page, as a repo with no
  # configured Actions reports) is a real "none" here rather than nothing to
  # check, the same reading GitLab's null head_pipeline gets above. The
  # endpoint computes its combined state from one page of the latest status
  # per context, so every page is read until an empty one and the head is
  # green only when each non-empty page is; the first page that is not
  # success, or that cannot be read, decides the refusal.
  ci_state=none
  while :; do
    if ! status_json=$(tea api --login "$FORGEJO_LOGIN" --repo "$PR_OWNER/$PR_REPO" \
        "/repos/{owner}/{repo}/commits/$live_head/status?limit=50&page=$page" 2>/dev/null) \
      || ! fields=$(printf '%s' "$status_json" | jq -r '
          if type == "object" and ((.statuses // []) | type) == "array" then
            "count=" + ((.statuses // []) | length | tostring),
            "state=" + ((.state // "") | tostring)
          else
            error("status payload is not a combined status")
          end' 2>/dev/null); then
      ci_state=unreadable
      break
    fi
    page_count='' page_state=''
    while IFS= read -r line; do
      case "$line" in
        count=*) page_count=${line#count=} ;;
        state=*) page_state=${line#state=} ;;
      esac
    done <<FIELDS
$fields
FIELDS
    [ "$page_count" != 0 ] || break
    if [ "$page_state" != success ]; then
      ci_state=${page_state:-unreadable}
      break
    fi
    ci_state=success
    page=$((page + 1))
    # A server that ignores the page parameter would repeat a non-empty page
    # forever, so an implausible page count is unreadable rather than green.
    if [ "$page" -gt 100 ]; then
      ci_state=unreadable
      break
    fi
  done

  [ "$state" = open ] \
    || refusals="$refusals  - state is \"${state:-unreadable}\", not open
"
  [ "$mergeable" = true ] \
    || refusals="$refusals  - mergeable is \"${mergeable:-unreadable}\", not true
"
  # Only a positive draft reading refuses: an instance too old to report the
  # field still refuses a work-in-progress merge server side.
  [ "$draft" != true ] \
    || refusals="$refusals  - the pull request is a draft
"
  [ "$ci_state" = success ] \
    || refusals="$refusals  - the combined commit status is \"$ci_state\", not success
"

  note_expected_head "$live_head"
  if [ -n "$FM_PR_EXPECTED_HEAD_REFUSAL" ]; then
    refusals="$refusals$FM_PR_EXPECTED_HEAD_REFUSAL
"
  fi

  if [ -n "$refusals" ]; then
    printf 'error: refusing to merge %s\n' "$URL" >&2
    printf '%s' "$refusals" >&2
    return 1
  fi
  printf 'verified: %s is open and mergeable, with a successful combined status at head %s\n' \
    "$URL" "$live_head" >&2
  FM_PR_MERGE_HEAD=$live_head
  FM_PR_BODY_READ=false
  FM_PR_BODY=$(printf '%s' "$pr_json" | jq -r '.body // "" | tostring' 2>/dev/null) && FM_PR_BODY_READ=true
}

# The caller's own extra arguments may only name a merge method, in the same
# forms caller_merge_method reads. There is no translation from a gh/glab-style
# flag such as --auto, --admin, or --delete-branch into a Forgejo API field
# yet (reject_protected_forge_args above already forbids those exact spellings
# outright), so anything else is refused rather than silently dropped.
forgejo_reject_unsupported_args() {
  local arg pending=false
  for arg in "$@"; do
    if [ "$pending" = true ]; then
      pending=false
      continue
    fi
    case "$arg" in
      --squash|--merge|--rebase) ;;
      --method) pending=true ;;
      --method=*) ;;
      *)
        echo "error: extra merge arguments are not yet supported for Forgejo merges" >&2
        return 1
        ;;
    esac
  done
}

# The merge style a Forgejo merge uses when the caller names none: the
# repository's own default_merge_style, read live through the same tea login,
# so a repository that allows only squash or rebase merges is not sent a merge
# commit it refuses. An unreadable or unrecognized value is refused rather than
# replaced by a style chosen here.
forgejo_default_merge_style() {
  local repo_json style
  repo_json=$(tea api --login "$FORGEJO_LOGIN" --repo "$PR_OWNER/$PR_REPO" \
    "/repos/{owner}/{repo}" 2>/dev/null) || repo_json=
  style=$(printf '%s' "$repo_json" | jq -r '
    if type == "object" and (.default_merge_style | type) == "string"
    then .default_merge_style else "" end' 2>/dev/null) || style=
  case "$style" in
    merge|rebase|rebase-merge|squash|fast-forward-only) printf '%s' "$style" ;;
    *)
      echo "error: refusing to merge $URL: the repository's default merge style could not be read; name one with --merge, --rebase, --squash, or --method <style>" >&2
      return 1
      ;;
  esac
}

# A run cancelled before its jobs start reports them under their unexpanded
# names (docs/fork-decisions/2026-12-03-cancelled-run-unexpanded-names.md), which
# no later run ever repeats, so github_checks_not_green can never see them
# superseded by name. Sets FM_PR_GITHUB_CHECKS_JSON to the given live
# pull-request JSON without the CANCELLED checks of each workflow run R at the
# head that a newer run S replaced. Every one of these must hold, read live from
# the runs GitHub lists at that head, and names take no part:
#   - the check run is COMPLETED and CANCELLED, and its link names R in this
#     repository;
#   - R completed and concluded cancelled;
#   - GitHub lists this pull request, and no other, for R and for S, so a run
#     against another base never counts (a fork's run, which lists none, neither);
#   - S has R's workflow and event, a higher run number, and a strictly later
#     start of its current attempt, so a rerun of R after S is never dropped;
#   - S completed and concluded success, and the jobs of its current attempt
#     hold a FM_PR_GITHUB_FULL_SUITE job that succeeded, so a run that skipped
#     its jobs (a draft's, or an unrelated label's) never counts.
# Any other check, such as a failure R reported before it was cancelled, stays,
# and a required check only R reported then counts as never reported.
# Runs that cannot be read drop nothing, so the cancelled check still refuses.
FM_PR_GITHUB_FULL_SUITE='Full suite'
FM_PR_GITHUB_CHECKS_JSON=
github_drop_superseded_cancellations() {  # <json> <head>
  local json=$1 head=$2 runs id jobs passed='' result dropped
  FM_PR_GITHUB_CHECKS_JSON=$json
  printf '%s' "$json" | jq -e 'any(.statusCheckRollup[]?;
    .__typename == "CheckRun" and .status == "COMPLETED" and .conclusion == "CANCELLED")' >/dev/null 2>&1 || return 0
  runs=$(gh api --paginate "repos/$PR_OWNER/$PR_REPO/actions/runs?head_sha=$head&per_page=100" 2>/dev/null) || return 0
  for id in $(printf '%s' "$runs" | jq -r '.workflow_runs[] | select(.conclusion == "success") | .id' 2>/dev/null); do
    jobs=$(gh api --paginate "repos/$PR_OWNER/$PR_REPO/actions/runs/$id/jobs?filter=latest&per_page=100" 2>/dev/null) || continue
    printf '%s' "$jobs" | jq -se --argjson id "$id" --arg head "$head" --arg suite "$FM_PR_GITHUB_FULL_SUITE" '
      any(.[].jobs[]; .name == $suite and .run_id == $id and .head_sha == $head
        and .status == "completed" and .conclusion == "success")' >/dev/null 2>&1 || continue
    passed="${passed:+$passed,}$id"
  done
  [ -n "$passed" ] || return 0
  result=$(printf '%s' "$json" | jq -c --arg head "$head" --argjson passed "[$passed]" \
    --argjson number "$PR_NUMBER" --arg prefix "https://$PR_HOST/$PR_OWNER/$PR_REPO/actions/runs/" --slurpfile pages <(printf '%s' "$runs") '
    . as $pr | ($prefix | ascii_downcase) as $prefix
    | def run_id:
        (.detailsUrl // "" | tostring | ascii_downcase)
        | select(startswith($prefix))
        | .[($prefix | length):]
        | select(test("^[0-9]+/job/[0-9]+$"))
        | split("/")[0] | tonumber;
      def started:
        .run_started_at
        | select(type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"));
      def same_source($r):
        .workflow_id == $r.workflow_id and .event == $r.event;
    [$pages[].workflow_runs[]
      | select(.head_sha == $head and .status == "completed"
          and ([.id, .run_number, .workflow_id] | all(type == "number")) and (.event | type) == "string"
          and [.pull_requests[]?.number] == [$number])] as $runs
    | [$runs[]
        | select(.conclusion == "cancelled") as $r
        | ($r | started) as $at
        | select(any($runs[]; . as $s
            | ($s | same_source($r))
              and $s.run_number > $r.run_number
              and any($s | started; . > $at)
              and any($passed[]; . == $s.id)))
        | $r.id] as $superseded
    | [$pr.statusCheckRollup[]
        | select(.__typename == "CheckRun" and .status == "COMPLETED" and .conclusion == "CANCELLED")
        | run_id
        | select(. as $id | any($superseded[]; . == $id))] as $dropped
    | {dropped: ($dropped | unique | map(tostring) | join(", ")),
       json: ($pr | .statusCheckRollup |= map(select(
         (.__typename == "CheckRun" and .status == "COMPLETED" and .conclusion == "CANCELLED"
          and any(run_id; . as $id | any($dropped[]; . == $id))) | not)))}' 2>/dev/null) || return 0
  dropped=$(printf '%s' "$result" | jq -r '.dropped' 2>/dev/null) || return 0
  [ -n "$dropped" ] || return 0
  result=$(printf '%s' "$result" | jq -c '.json' 2>/dev/null) && [ -n "$result" ] || return 0
  FM_PR_GITHUB_CHECKS_JSON=$result
  printf 'note: %s: the cancelled checks of cancelled workflow run(s) %s are set aside, because a newer run of the same workflow at head %s passed with its %s check\n' \
    "$URL" "$dropped" "$head" "$FM_PR_GITHUB_FULL_SUITE" >&2
}

# Pre-merge conditions from a live PR view, base requirements, and head producers.
# Sets FM_PR_MERGE_HEAD to the verified head on success. Returns 3, rather than
# the usual 1, when mergeable=UNKNOWN is the only failing condition, so the
# caller can retry a still-computing mergeability read instead of refusing.
github_verify_mergeable() {
  local json fields line red failed name covered missing unreported producers pending
  local total=0 named=0 refusals='' mergeable_refusal=''
  local state='' draft='' mergeable='' merge_state='' live_head='' base=''
  FM_PR_GITHUB_BEHIND=false
  FM_PR_GITHUB_CHECKS_PENDING=false
  FM_PR_GITHUB_CHECKS_FAILED=false
  FM_PR_GITHUB_OTHER_REFUSAL=false
  FM_PR_GITHUB_UNREPORTED=false
  FM_PR_GITHUB_LIVE_HEAD=

  if ! json=$(gh pr view "$URL" --json state,isDraft,mergeable,mergeStateStatus,headRefOid,baseRefName,statusCheckRollup,body 2>/dev/null) \
    || [ -z "$json" ]; then
    echo "error: could not read the GitHub pull request state before merging" >&2
    return 1
  fi
  if ! fields=$(printf '%s' "$json" | jq -r '
      if type == "object" then
        "state=" + ((.state // "") | tostring),
        "mergeable=" + ((.mergeable // "") | tostring),
        "merge_state=" + ((.mergeStateStatus // "") | tostring),
        "head=" + ((.headRefOid // "") | tostring),
        "base=" + ((.baseRefName // "") | tostring)
      else
        error("pull request payload is not an object")
      end' 2>/dev/null); then
    echo "error: could not read the GitHub pull request state before merging" >&2
    return 1
  fi
  while IFS= read -r line; do
    total=$((total + 1))
    case "$line" in
      state=*) state=${line#state=} ;;
      mergeable=*) mergeable=${line#mergeable=} ;;
      merge_state=*) merge_state=${line#merge_state=} ;;
      head=*) live_head=${line#head=} ;;
      base=*) base=${line#base=} ;;
      *) continue ;;
    esac
    named=$((named + 1))
  done <<FIELDS
$fields
FIELDS
  if [ "$named" -ne 5 ] || [ "$total" -ne 5 ] || [ -z "$base" ]; then
    echo "error: could not read the GitHub pull request state before merging" >&2
    return 1
  fi

  draft=$(fm_pr_json_draft_state "$json")
  if ! fm_pr_head_valid "$live_head"; then
    echo "error: could not read the GitHub pull request head commit before merging" >&2
    return 1
  fi
  FM_PR_GITHUB_LIVE_HEAD=$live_head
  [ "$merge_state" != BEHIND ] || FM_PR_GITHUB_BEHIND=true
  github_drop_superseded_cancellations "$json" "$live_head"
  if ! red=$(github_checks_not_green "$FM_PR_GITHUB_CHECKS_JSON"); then
    echo "error: could not read the GitHub pull request state before merging" >&2
    return 1
  fi
  # Reuse current-run supersession when separating settled failures from waits.
  if ! failed=$(github_checks_not_green "$FM_PR_GITHUB_CHECKS_JSON" true); then
    echo "error: could not read the GitHub pull request checks before merging" >&2
    return 1
  fi
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    covered=0
    for check in ${ALLOW_RED[@]+"${ALLOW_RED[@]}"}; do
      [ "$check" != "$name" ] || covered=1
    done
    [ "$covered" -eq 0 ] || continue
    FM_PR_GITHUB_CHECKS_FAILED=true
  done <<EOF
$failed
EOF
  pending=$(printf '%s' "$json" | jq -r '.statusCheckRollup[] |
    if .__typename == "CheckRun" and .status != "COMPLETED" then .name // "(unnamed check)"
    elif .__typename == "StatusContext" and (.state == "PENDING" or .state == "EXPECTED") then .context // "(unnamed check)"
    else empty end' 2>/dev/null) || pending=''
  [ -z "$pending" ] || FM_PR_GITHUB_CHECKS_PENDING=true

  case "$state" in
    [oO][pP][eE][nN]) ;;
    *)
      FM_PR_GITHUB_OTHER_REFUSAL=true
      refusals="$refusals  - state is \"${state:-unreadable}\", not open
"
      ;;
  esac
  if [ "$draft" != false ]; then
    FM_PR_GITHUB_OTHER_REFUSAL=true
    refusals="$refusals  - the pull request is a draft
"
  fi
  if [ "$mergeable" != MERGEABLE ]; then
    mergeable_refusal="  - mergeable is \"${mergeable:-unreadable}\", not MERGEABLE
"
    [ "$mergeable" = UNKNOWN ] || FM_PR_GITHUB_OTHER_REFUSAL=true
  fi
  if [ "$merge_state" = DIRTY ]; then
    FM_PR_GITHUB_OTHER_REFUSAL=true
    refusals="$refusals  - mergeStateStatus is DIRTY (conflicts)
"
  fi

  # The waivers this read used, for log_allow_red_waivers below.
  RED_WAIVED=
  uncovered=''
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    covered=0
    if [ "${#ALLOW_RED[@]}" -gt 0 ]; then
      for check in "${ALLOW_RED[@]}"; do
        [ "$check" = "$name" ] || continue
        covered=1
        case $'\n'$RED_WAIVED in
          *$'\n'"$name"$'\n'*) ;;
          *) RED_WAIVED=$RED_WAIVED$name$'\n' ;;
        esac
      done
    fi
    [ "$covered" -eq 1 ] || {
      refusals="$refusals  - check '$name' is not green
"
      uncovered="${uncovered:+$uncovered, }$name"
    }
  done <<EOF
$red
EOF

  unreported=''
  if ! github_read_required_contexts "$base"; then
    FM_PR_GITHUB_OTHER_REFUSAL=true
    while IFS= read -r line; do
      refusals="$refusals  - $line, so a required check that has not reported cannot be ruled out
"
    done <<EOF
$FM_PR_GITHUB_REQUIRED_ERROR
EOF
  fi
  if ! github_read_required_producers "$live_head"; then
    FM_PR_GITHUB_OTHER_REFUSAL=true
    refusals="$refusals  - required check producers at head $live_head could not be read
"
  fi
  producers=$FM_PR_GITHUB_PRODUCERS
  if ! missing=$(github_required_checks_missing "$FM_PR_GITHUB_CHECKS_JSON" "$FM_PR_GITHUB_REQUIRED" "$producers"); then
    FM_PR_GITHUB_OTHER_REFUSAL=true
    refusals="$refusals  - the GitHub pull request check rollup could not be read
"
  else
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      [ "${#ALLOW_MISSING[@]}" -gt 0 ] && [ "${ALLOW_MISSING[0]}" = "$name" ] && continue
      refusals="$refusals  - required check '$name' has not reported at head $live_head
"
      FM_PR_GITHUB_UNREPORTED=true
      unreported="${unreported:+$unreported, }$name"
    done <<EOF
$missing
EOF
  fi

  note_expected_head "$live_head"
  if [ -n "$FM_PR_EXPECTED_HEAD_REFUSAL" ]; then
    FM_PR_GITHUB_OTHER_REFUSAL=true
    refusals="$refusals$FM_PR_EXPECTED_HEAD_REFUSAL
"
  fi

  if [ -n "$mergeable_refusal" ]; then
    if [ -z "$refusals" ] && [ "$mergeable" = UNKNOWN ]; then
      return 3
    fi
    refusals="$refusals$mergeable_refusal"
  fi

  if [ -n "$refusals" ]; then
    printf 'error: refusing to merge %s\n' "$URL" >&2
    printf '%s' "$refusals" >&2
    [ -z "$uncovered" ] || printf 'error: these checks are not green: %s\n' "$uncovered" >&2
    [ -z "$unreported" ] || printf 'error: these required checks have not reported: %s\n' "$unreported" >&2
    return 1
  fi
  printf 'verified: %s is open and mergeable, with every unwaived required check reported and every unwaived check green at head %s\n' \
    "$URL" "$live_head" >&2
  FM_PR_MERGE_HEAD=$live_head
  FM_PR_GITHUB_BASE=$base
  FM_PR_GITHUB_MERGE_STATE=$merge_state
  FM_PR_BODY_READ=false
  FM_PR_BODY=$(printf '%s' "$json" | jq -r '.body // "" | tostring' 2>/dev/null) && FM_PR_BODY_READ=true
}

# True when a fresh read shows the pull request open, CLEAN, and still at the
# head this run verified. CLEAN is GitHub's own verdict that every required
# check passed, nothing conflicts, and the branch is current, so a refused
# merge is retried only on this read and never re-verified onto a moved head.
github_clean_at_verified_head() {
  local json
  json=$(gh pr view "$URL" --json state,mergeStateStatus,headRefOid,baseRefName 2>/dev/null) || return 1
  printf '%s' "$json" | jq -e --arg head "$FM_PR_MERGE_HEAD" --arg base "$FM_PR_GITHUB_BASE" \
    '.state == "OPEN" and .mergeStateStatus == "CLEAN" and .headRefOid == $head
     and .baseRefName == $base' >/dev/null 2>&1
}

# Behind base (see the header). True when the verified pull request is BEHIND
# its base and this run should update it before merging: a direct merge of a
# two-way door, never one merging on --one-way-approved, whose new head would
# be a new merge call, never a caller-requested --auto, and never a run pinned
# by --expected-head or given explicit --update-branch consent. A second BEHIND
# read after this run already updated once refuses: the base moved again.
FM_PR_GITHUB_MERGE_STATE=
FM_PR_GITHUB_BRANCH_UPDATED=false
github_branch_needs_update() {
  [ "$FM_PR_GITHUB_MERGE_STATE" = BEHIND ] || return 1
  [ "$FM_PR_ONE_WAY_MERGE" = false ] || return 1
  ! caller_requested_auto_merge "$@" || return 1
  [ -z "$EXPECTED_HEAD" ] || return 1
  [ "$UPDATE_BRANCH" = false ] || return 1
  if [ "$FM_PR_GITHUB_BRANCH_UPDATED" = true ]; then
    printf 'error: refusing to merge %s: its head branch is behind %s again after this run updated it once, so the base moved meanwhile; nothing was merged, re-run to update it again\n' \
      "$URL" "$FM_PR_GITHUB_BASE" >&2
    exit 1
  fi
}

# Take the task's control lock again after the update wait, with the same
# incarnation and captain-hold checks the run made when it first took it.
github_retake_control_lock() {
  MERGE_CONTROL_LOCK=$MERGE_CONTROL_LOCK_PATH
  fm_lock_acquire_wait "$MERGE_CONTROL_LOCK"
  [ "$DIRECT" = false ] || return 0
  if ! fm_backlog_meta_spawn_gen_optional "$META" "$STATE" \
    || [ "$FM_BACKLOG_META_SPAWN_GEN" != "$MERGE_EXPECTED_SPAWN_GEN" ]; then
    echo "error: task $ID changed while its branch update was checked; refusing" >&2
    return 1
  fi
  require_released_captain_hold
}

# Update the pull request's branch from its base through GitHub's merge-style
# update-branch API, bound to the verified head, so a push in between fails the
# update; it never rebases or force-pushes. Then wait, bounded, until GitHub
# shows a new head whose check rollup has every unwaived required check and no
# check still running. The task's control lock is released for the wait, so
# the watcher and other task controls are not blocked behind it, and taken
# again after; the caller re-runs every pre-merge gate on that head, which
# judges the finished checks.
github_update_branch_from_base() {
  local old_head=$FM_PR_MERGE_HEAD out rc=0 expected timeout interval start json verdict='' published=false
  timeout=${FM_PR_GITHUB_UPDATE_TIMEOUT:-900}
  case "$timeout" in '' | *[!0-9]*) timeout=900 ;; esac
  interval=${FM_PR_GITHUB_UPDATE_POLL:-15}
  case "$interval" in '' | *[!0-9]*) interval=15 ;; 0) interval=1 ;; esac
  expected=$(jq -nc --argjson required "$FM_PR_GITHUB_REQUIRED" \
    --arg waived "${ALLOW_MISSING[0]:-}" '[$required[].context] - [$waived] | unique') || expected='[]'
  printf 'note: %s is behind %s with no conflict; updating its branch with a merge commit from %s (never a rebase or force-push), then waiting up to %ss for its checks at the new head; if this run is stopped, re-run once they pass\n' \
    "$URL" "$FM_PR_GITHUB_BASE" "$FM_PR_GITHUB_BASE" "$timeout" >&2
  out=$(gh api -X PUT "repos/$PR_OWNER/$PR_REPO/pulls/$PR_NUMBER/update-branch" \
    -f "expected_head_sha=$old_head" 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    printf 'error: refusing to merge %s: GitHub could not update its branch from %s, so the pull request was left as it was and nothing was merged; the forge said:\n' \
      "$URL" "$FM_PR_GITHUB_BASE" >&2
    printf '%s\n' "$out" | sed 's/^/error: > /' >&2
    case "$out" in
      *[Cc]onflict*)
        printf 'error: its branch conflicts with %s: steer %s to merge %s into its branch, resolve the conflict, and push\n' \
          "$FM_PR_GITHUB_BASE" "$MERGE_BRANCH_OWNER" "$FM_PR_GITHUB_BASE" >&2
        ;;
      *)
        printf 'error: when the branch conflicts with %s, steer %s to merge %s into it, resolve the conflict, and push; when its head moved, re-run\n' \
          "$FM_PR_GITHUB_BASE" "$MERGE_BRANCH_OWNER" "$FM_PR_GITHUB_BASE" >&2
        ;;
    esac
    return 1
  fi
  FM_PR_GITHUB_BRANCH_UPDATED=true
  fm_lock_release "$MERGE_CONTROL_LOCK" || true
  MERGE_CONTROL_LOCK=
  start=$(date +%s)
  while :; do
    verdict=
    # The new head needs its own review status before a required one can
    # report there; the record still covers it while its diff is unchanged.
    if [ "$published" = false ] && json=$(gh pr view "$URL" --json headRefOid 2>/dev/null) \
      && [ "$(printf '%s' "$json" | jq -r '.headRefOid // ""' 2>/dev/null)" != "$old_head" ]; then
      github_publish_review_status
      # A failed publish is tried again on the next poll.
      [ "$REVIEW_PUBLISH_STATUS" -gt 1 ] || published=true
      ! review_update_needs_review || return 1
    fi
    if json=$(gh pr view "$URL" --json headRefOid,statusCheckRollup 2>/dev/null) && [ -n "$json" ]; then
      verdict=$(printf '%s' "$json" | jq -r --arg old "$old_head" --argjson expected "$expected" '
        (.headRefOid // "") as $head
        | if $head == "" or $head == $old then "head"
          else
            [ .statusCheckRollup[]
              | if .__typename == "CheckRun"
                then {name: (.name // ""), pending: (.status != "COMPLETED")}
                else {name: (.context // ""), pending: (.state == "PENDING" or .state == "EXPECTED")} end ] as $runs
            | ([$runs[] | select(.pending) | .name] + ($expected - [$runs[] | .name]))
            | map(if . == "" then "(unnamed check)" else . end) | unique
            | if length == 0 then "settled" else "waiting " + join(", ") end
          end' 2>/dev/null) || verdict=
    fi
    if [ "$verdict" = settled ]; then
      printf 'note: %s was updated from %s and every check has finished at its new head; re-checking every merge condition there\n' \
        "$URL" "$FM_PR_GITHUB_BASE" >&2
      github_retake_control_lock
      return
    fi
    if [ "$(($(date +%s) - start))" -ge "$timeout" ]; then
      case "$verdict" in
        head) verdict="GitHub does not show the updated head yet" ;;
        waiting\ *) verdict="still waiting on: ${verdict#waiting }" ;;
        *) verdict="its checks could not be read" ;;
      esac
      printf 'error: not merged: %s was updated from %s, but its checks at the new head did not finish within %ss (%s); re-run once they finish\n' \
        "$URL" "$FM_PR_GITHUB_BASE" "$timeout" "$verdict" >&2
      return 1
    fi
    sleep "$interval"
  done
}

github_update_behind_branch() {
  local old_head=$FM_PR_MERGE_HEAD new_head='' attempt_error status refusal
  local poll=${mergeable_retry_delay:-3} deadline
  deadline=$((SECONDS + poll * 5))
  attempt_error=$(mktemp "${TMPDIR:-/tmp}/fm-pr-merge-update.XXXXXX") || return 1
  if ! gh api --method PUT "repos/$PR_OWNER/$PR_REPO/pulls/$PR_NUMBER/update-branch" \
    -f "expected_head_sha=$old_head"; then
    rm -f "$attempt_error"
    return 1
  fi
  while :; do
    status=0
    github_verify_mergeable 2> "$attempt_error" || status=$?
    if [ -z "$FM_PR_GITHUB_LIVE_HEAD" ]; then
      cat "$attempt_error" >&2
      rm -f "$attempt_error"
      return 1
    fi
    if [ -z "$new_head" ] && [ "$FM_PR_GITHUB_LIVE_HEAD" != "$old_head" ]; then
      new_head=$FM_PR_GITHUB_LIVE_HEAD
      if [ "$DIRECT" = false ] && { ! record_pr_metadata || ! grep -qxF "pr_head=$new_head" "$META"; }; then
        echo "error: could not record the updated GitHub head $new_head" >&2
        rm -f "$attempt_error"
        return 1
      fi
      github_publish_review_status
      # The verify's own refusals, such as a pinned head that no longer
      # matches, come first, then the review this new head needs.
      if refusal=$(review_update_needs_review 2>&1); then
        cat "$attempt_error" >&2
        printf '%s\n' "$refusal" >&2
        rm -f "$attempt_error"
        return 1
      fi
    fi
    if [ -n "$new_head" ] && [ "$FM_PR_GITHUB_LIVE_HEAD" != "$new_head" ]; then
      echo "error: the GitHub pull request head moved again after its branch update" >&2
      rm -f "$attempt_error"
      return 1
    fi
    if [ "$status" -ne 0 ] && [ "$status" -ne 3 ] && { [ "$FM_PR_GITHUB_CHECKS_FAILED" = true ] \
      || [ "$FM_PR_GITHUB_OTHER_REFUSAL" = true ] || {
      [ "$FM_PR_GITHUB_CHECKS_PENDING" != true ] \
      && [ "$FM_PR_GITHUB_UNREPORTED" != true ]; }; }; then
      cat "$attempt_error" >&2
      rm -f "$attempt_error"
      return 1
    fi
    if [ "$status" -eq 0 ] && [ -n "$new_head" ]; then
      if [ "$FM_PR_GITHUB_BEHIND" = false ]; then
        cat "$attempt_error" >&2
        rm -f "$attempt_error"
        return 0
      fi
      echo "error: the GitHub pull request head or base moved again after its branch update" >&2
      rm -f "$attempt_error"
      return 1
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      cat "$attempt_error" >&2
      if [ -z "$new_head" ]; then
        echo "error: $URL was updated but its new head is not visible yet; run the merge again once its checks pass" >&2
      else
        echo "error: $URL was updated to $new_head but its checks are not ready; run the merge again once its checks pass" >&2
      fi
      rm -f "$attempt_error"
      return 1
    fi
    sleep "$poll"
  done
}

# Read one live GitHub pull request view after gh returns. The selected
# fields distinguish a landed pull request from a merge-queue entry and retain
# the concrete state needed for a refusal. gh supplies the complete queue-aware
# view; if that post-merge read becomes unavailable, gh-axi is the degradation
# path that can prove only a landed merge. gh remains a pre-merge prerequisite.
FM_PR_GITHUB_STATE=
FM_PR_GITHUB_MERGED=
FM_PR_GITHUB_QUEUED=
FM_PR_GITHUB_BASE=
FM_PR_GITHUB_QUEUE_OBSERVED=false
github_read_outcome_with_gh() {
  local fields line
  local total=0 named=0
  local state='' merged='' queued='' base=''

  # shellcheck disable=SC2016  # GraphQL variables are literal query syntax.
  if ! fields=$(gh api graphql \
    -f query='query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo){pullRequest(number:$number){state merged isInMergeQueue baseRefName}}}' \
    -F "owner=$PR_OWNER" -F "repo=$PR_REPO" -F "number=$PR_NUMBER" \
    --jq '.data.repository.pullRequest | "state=" + (.state // ""), "merged=" + (.merged | tostring), "queued=" + (.isInMergeQueue | tostring), "base=" + (.baseRefName // "")' \
    2>/dev/null) || [ -z "$fields" ]; then
    return 1
  fi
  while IFS= read -r line; do
    total=$((total + 1))
    case "$line" in
      state=*) state=${line#state=} ;;
      merged=*) merged=${line#merged=} ;;
      queued=*) queued=${line#queued=} ;;
      base=*) base=${line#base=} ;;
      *) continue ;;
    esac
    named=$((named + 1))
  done <<FIELDS
$fields
FIELDS
  if [ "$named" -ne 4 ] || [ "$total" -ne 4 ] || [ -z "$state" ] \
    || { [ "$merged" != true ] && [ "$merged" != false ]; } \
    || { [ "$queued" != true ] && [ "$queued" != false ]; } \
    || [ -z "$base" ]; then
    return 1
  fi

  FM_PR_GITHUB_STATE=$state
  FM_PR_GITHUB_MERGED=$merged
  FM_PR_GITHUB_QUEUED=$queued
  FM_PR_GITHUB_BASE=$base
  FM_PR_GITHUB_QUEUE_OBSERVED=true
}

github_read_outcome_with_gh_axi() {
  local output state
  if ! output=$(gh-axi pr view "$PR_NUMBER" --repo "$PR_OWNER/$PR_REPO" 2>/dev/null); then
    return 1
  fi
  if ! state=$(printf '%s\n' "$output" | awk '
    $1 == "state:" { count++; value=$2 }
    END { if (count == 1 && value != "") print value; else exit 1 }
  '); then
    return 1
  fi
  case "$state" in
    merged)
      FM_PR_GITHUB_STATE=MERGED
      FM_PR_GITHUB_MERGED=true
      FM_PR_GITHUB_QUEUED=false
      ;;
    *)
      FM_PR_GITHUB_STATE=$state
      FM_PR_GITHUB_MERGED=false
      FM_PR_GITHUB_QUEUED=unknown
      ;;
  esac
  FM_PR_GITHUB_BASE=
  FM_PR_GITHUB_QUEUE_OBSERVED=false
}

github_read_outcome() {
  # A direct run records no PR metadata and arms no merge poll.
  local github_read_outcome_kept='; PR metadata and merge poll remain recorded'
  [ "$DIRECT" = false ] || github_read_outcome_kept=
  if ! command -v gh >/dev/null 2>&1; then
    if github_read_outcome_with_gh_axi && [ "$FM_PR_GITHUB_MERGED" = true ]; then
      return 0
    fi
    echo "error: could not read the GitHub pull request outcome after the merge attempt$github_read_outcome_kept" >&2
    return 1
  fi
  # Only a failed gh read falls back. A gh read that completes and reports the
  # pull request as neither merged nor queued is a concrete outcome, not a
  # missing one, so it keeps its own refusal. The gh-axi view cannot observe the
  # merge queue, so it can only turn this into a proved merge or into a refusal.
  github_read_outcome_with_gh && return 0
  if github_read_outcome_with_gh_axi && [ "$FM_PR_GITHUB_MERGED" = true ]; then
    return 0
  fi
  echo "error: could not read the GitHub pull request outcome after the merge attempt: the gh read failed and the gh-axi view could not prove the outcome either$github_read_outcome_kept" >&2
  return 1
}

# Read the effective merge-queue method for the observed base branch. The four
# situations the refusal has to keep apart - no queue rule, a rules response
# that could not be read, several rules that disagree, and a rule whose method
# this script does not recognise - are reported as a status rather than folded
# into one failure, because each one means something different to the operator.
FM_PR_GITHUB_QUEUE_METHOD=
FM_PR_GITHUB_QUEUE_METHODS=
FM_PR_GITHUB_QUEUE_STATUS=unreadable
github_read_queue_method() {
  local methods line candidate method='' count=0 branch_path
  local unrecognised=false conflicting=false api_err api_err_text
  FM_PR_GITHUB_QUEUE_METHOD=
  FM_PR_GITHUB_QUEUE_METHODS=
  FM_PR_GITHUB_QUEUE_STATUS=unreadable
  command -v gh >/dev/null 2>&1 || return 0
  [ -n "$FM_PR_GITHUB_BASE" ] || return 0
  branch_path=$(github_urlencode_path_segment "$FM_PR_GITHUB_BASE")
  api_err=$(mktemp "${TMPDIR:-/tmp}/fm-pr-merge-queue-rules.XXXXXX") || return 0
  if ! methods=$(gh api \
    --paginate "repos/$PR_OWNER/$PR_REPO/rules/branches/$branch_path" \
    --jq '.[] | select(.type == "merge_queue") | "merge_method=" + (.parameters.merge_method // "")' \
    2>"$api_err"); then
    api_err_text=$(cat "$api_err" 2>/dev/null)
    rm -f "$api_err"
    # A repository that cannot have branch rules cannot have a merge_queue
    # rule either, so that specific refusal resolves to no queue rather than
    # the generic unreadable status.
    if github_branch_rules_unavailable_on_plan "$api_err_text"; then
      FM_PR_GITHUB_QUEUE_STATUS=none
    fi
    return 0
  fi
  rm -f "$api_err"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      merge_method=*) candidate=${line#merge_method=} ;;
      *) return 0 ;;
    esac
    count=$((count + 1))
    case "$candidate" in
      MERGE|SQUASH|REBASE) ;;
      *) unrecognised=true ;;
    esac
    if [ -z "$FM_PR_GITHUB_QUEUE_METHODS" ] && [ "$count" -eq 1 ]; then
      FM_PR_GITHUB_QUEUE_METHODS=$candidate
    else
      case ",$FM_PR_GITHUB_QUEUE_METHODS," in
        *",$candidate,"*) ;;
        *)
          FM_PR_GITHUB_QUEUE_METHODS="$FM_PR_GITHUB_QUEUE_METHODS,$candidate"
          conflicting=true
          ;;
      esac
    fi
    method=$candidate
  done <<METHODS
$methods
METHODS
  if [ "$count" -eq 0 ]; then
    FM_PR_GITHUB_QUEUE_STATUS=none
  elif [ "$conflicting" = true ]; then
    FM_PR_GITHUB_QUEUE_STATUS=conflicting
  elif [ "$unrecognised" = true ]; then
    FM_PR_GITHUB_QUEUE_STATUS=unrecognised
  else
    FM_PR_GITHUB_QUEUE_STATUS=single
    FM_PR_GITHUB_QUEUE_METHOD=$method
  fi
}

record_pr_metadata() {
  if [ -n "$COMPANION_REPO" ]; then
    FM_PR_CHECK_MERGE=1 "$SCRIPT_DIR/fm-pr-check.sh" "$ID" "$URL" --also "$COMPANION_REPO" || return 1
    grep -qxF "also_pr_$COMPANION_REPO=$URL" "$META" || {
      echo "error: companion PR metadata recording failed" >&2
      return 1
    }
    return 0
  fi
  if ! FM_PR_CHECK_MERGE=1 "$SCRIPT_DIR/fm-pr-check.sh" "$ID" "$URL"; then
    return 1
  fi
  grep -qxF "pr=$URL" "$META" || {
    echo "error: PR metadata recording failed" >&2
    return 1
  }
}

require_released_captain_hold() {
  local hold_status=0
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-captain-hold.sh" open "$ID" --distinguish-absent || hold_status=$?
  case "$hold_status" in
    0)
      echo "error: task $ID is still held for the captain; release it before merging" >&2
      return 1
      ;;
    1|3) return 0 ;;
    *)
      echo "error: could not determine whether task $ID is still held for the captain; refusing to merge" >&2
      return 1
      ;;
  esac
}

FM_PR_MERGE_AUTHORITY=
# The authority read. bin/fm-merge-authority-lib.sh owns what the away-posture
# record's presence means; this function owns what a merge run may do about it,
# so the answer the merge poll later tags its ledger row with is the same answer
# resolved here. An unreadable record refuses rather than being skipped.
resolve_merge_authority() {
  FM_PR_MERGE_AUTHORITY=
  if fm_merge_authority_resolve "$FM_HOME" "$STATE" "$META" "$ID"; then
    FM_PR_MERGE_AUTHORITY=$FM_MERGE_AUTHORITY
    # An attended branch standing merge (see the header) is tagged as such,
    # and an away record the actor gate did not read as live refuses it.
    if [ "$FM_PR_BRANCH_STANDING" = true ]; then
      if [ "$FM_PR_MERGE_AUTHORITY" != attended ]; then
        echo "error: PR merge refused - the away-posture record reads as $FM_PR_MERGE_AUTHORITY authority, which a branch standing merge never runs under; nothing was merged" >&2
        return 1
      fi
      FM_PR_MERGE_AUTHORITY=branch
    fi
    return 0
  fi
  echo "error: PR merge refused - the away-posture record could not be read; nothing was merged" >&2
  return 1
}

# Take the away record's own lock (bin/fm-afk-contract.sh owns it) so that
# record cannot be published, replaced, or archived between the authority read
# below and the forge command that acts on it. Refuses without the lock: a merge
# on authority nothing is holding still is exactly what this closes. This is the
# only path that holds both the per-task control lock and the away-record lock,
# and it always takes them in that order; the away-record side takes only its own
# lock, so the pair cannot deadlock.
hold_away_record_for_merge() {
  fm_afk_contract_lock_hold "$STATE" && return 0
  echo "error: PR merge refused - the away-posture record could not be locked for the merge; nothing was merged" >&2
  return 1
}

require_current_away_authority() {
  FM_PR_AWAY_POSTURE=false
  if fm_afk_contract_away_present "$STATE"; then
    FM_PR_AWAY_POSTURE=true
    if [ "$PROVIDER" = github ] && [ "$FM_PR_GITHUB_AUTO_REQUESTED" = true ]; then
      echo "error: --auto is attended-only; while the away-posture record exists only a synchronous merge may run under its authority lock" >&2
      return 2
    fi
    if [ "$PROVIDER" = gitlab ] \
      && { [ "$FM_PR_GITLAB_ASYNC_REQUESTED" = true ] || [ "$FM_PR_GITLAB_ASYNC_CONFIGURED" = true ]; }; then
      echo "error: GitLab auto-merge is attended-only; while the away-posture record exists only an immediate merge may run under its authority lock" >&2
      return 2
    fi
  fi
  require_merge_actor
  resolve_merge_authority || return 1
  if [ "$FM_PR_AWAY_POSTURE" = true ] && [ "${#ALLOW_RED[@]}" -gt 0 ]; then
    echo "error: --allow-red is attended-only; while the away-posture record exists the green check is absolute" >&2
    return 2
  fi
  if [ "$FM_PR_AWAY_POSTURE" = true ] && [ "${#ALLOW_MISSING[@]}" -gt 0 ]; then
    echo "error: --allow-missing is attended-only; while the away-posture record exists every required check must report" >&2
    return 2
  fi
  if [ "$FM_PR_AWAY_POSTURE" = true ] && [ -n "$WAIVE_REVIEW" ]; then
    echo "error: --waive-review is attended-only; while the away-posture record exists a code-changing pull request needs its code review record" >&2
    return 2
  fi
  if [ "$FM_PR_AWAY_POSTURE" = true ] && [ "$ALLOW_NO_PIPELINE" = true ]; then
    echo "error: --allow-no-pipeline is attended-only; while the away-posture record exists a GitLab merge requires a successful head pipeline" >&2
    return 2
  fi
  if [ "$FM_PR_AWAY_POSTURE" = true ] && [ "$ONE_WAY_APPROVED" = true ]; then
    echo "error: --one-way-approved is attended-only; while the away-posture record exists a one-way door waits for the captain's return" >&2
    return 2
  fi
  if [ "$FM_PR_AWAY_POSTURE" = true ] && [ -n "$CAPTAIN_APPROVAL_FILE" ]; then
    echo "error: --captain-approval-file is attended-only; while the away-posture record exists the captain's approval is never written for him" >&2
    return 2
  fi
  if [ "$FM_PR_AWAY_POSTURE" = true ] && [ "$ALLOW_REVERT" = true ]; then
    echo "error: --allow-revert is attended-only; while the away-posture record exists a merge never undoes landed work" >&2
    return 2
  fi
  if [ "$FM_PR_AWAY_POSTURE" != true ] && [ -n "$ADD_CLASS" ]; then
    echo "error: --add-class is away-only; attended, edit the PR body yourself and merge again" >&2
    return 2
  fi
}

# The Merge Danger reading (see the header). Reads the PR body on stdin and
# prints the door (one-way, two-way, missing, or unreadable), the first Blast
# Radius value, and why an unreadable door is unreadable, tab-separated.
# It approximates no Markdown structure, so nothing a body nests can hide a
# line: a Door line counts wherever it stands, code blocks and comments
# included, and only leading list, task-box, quote, and heading markers and
# emphasis are stripped. It fails closed, so any one-way or unreadable Door line
# outvotes every two-way one, and a body with no Door line that still names a
# Merge Danger section or a one-way door anywhere is unreadable rather than
# missing; a wrong reading costs the captain a question, never a merge.
pr_body_merge_danger() {
  awk '
    function classify(value,    one, two) {
      one = (value ~ /one[- ]?way/)
      two = (value ~ /two[- ]?way/)
      if (one && two) bad = 1
      else if (value ~ /^two[- ]?way([^a-z]|$)/) seen_two = 1
      else if (value ~ /^one[- ]?way([^a-z]|$)/) seen_one = 1
      else bad = 1
    }
    {
      sub(/\r$/, "")
      line = $0
      gsub(/\*\*|__|`/, "", line)
      sub(/^[[:space:]]+/, "", line)
      while (line ~ /^([>#|*+-]|[0-9]+[.)]|\[[ xX]\])/) {
        sub(/^([>#|*+-]+|[0-9]+[.)]|\[[ xX]\])[[:space:]]*/, "", line)
      }
      key = tolower(line)
      gsub(/[*_]/, "", key)
      sub(/[[:space:]]*\|[[:space:]]*/, ": ", key)
    }
    key ~ /merge[[:space:]]+danger/ { danger = 1 }
    key ~ /one[- ]?way/ && key ~ /door/ { mentioned = 1 }
    key ~ /^door[[:space:]]*:/ {
      value = key
      sub(/^door[[:space:]]*:[[:space:]]*/, "", value)
      classify(value)
    }
    key ~ /^blast[[:space:]]+radius[[:space:]]*:/ && blast == "" {
      blast = line
      sub(/^[^:]*:[[:space:]]*/, "", blast)
      sub(/[[:space:]]*\|[[:space:]]*$/, "", blast)
      gsub(/\t/, " ", blast)
    }
    END {
      why = ""
      if (bad) { door = "unreadable"; why = "its Door line reads neither plainly one-way nor plainly two-way" }
      else if (seen_one) door = "one-way"
      else if (seen_two) door = "two-way"
      else if (danger) { door = "unreadable"; why = "its Merge Danger section has no Door line" }
      else if (mentioned) { door = "unreadable"; why = "it names a one-way door without a Door line" }
      else door = "missing"
      printf "%s\t%s\t%s\n", door, blast, why
    }
  '
}

# Whether this task's metadata records a captain hold placed for this PR's
# one-way door at the head being merged, which is what --one-way-approved has
# to follow: a push after the captain was asked is a new merge call.
one_way_hold_recorded() {
  grep -qxF "one_way_hold=$URL $FM_PR_MERGE_HEAD" "$META" 2>/dev/null
}

# Record, or with "retract" remove, this PR head's one_way_hold line under the
# task metadata lock.
record_one_way_hold() {  # [retract]
  local lock status=0 tmp line="one_way_hold=$URL $FM_PR_MERGE_HEAD"
  lock=$(fm_meta_lock_path "$META") || return 1
  fm_lock_acquire_wait "$lock" || return 1
  if [ ! -f "$META" ] || [ -L "$META" ]; then
    status=1
  elif [ "${1:-}" = retract ] || ! one_way_hold_recorded; then
    if tmp=$(mktemp "$STATE/.$ID.meta.one-way.XXXXXX"); then
      if [ "${1:-}" = retract ]; then
        grep -vxF "$line" "$META" > "$tmp" || [ "$?" -eq 1 ] || status=1
      else
        fm_pr_meta_rewrite "$META" "" "$line" > "$tmp" || status=1
      fi
      if [ "$status" -ne 0 ] \
        || ! fm_backlog_atomic_transition publish "$tmp" "$META" "task record" "$STATE"; then
        rm -f "$tmp"
        status=1
      fi
    else
      status=1
    fi
  fi
  fm_lock_release "$lock" || status=1
  return "$status"
}

# The one-way door gate (see the header), run once every other pre-merge
# condition holds and before the away record is locked. FM_PR_BODY is the body
# the provider's live verify read. A refused one-way door releases the task
# control lock first, because bin/fm-captain-hold.sh takes that same lock to
# place the hold.
FM_PR_BODY=
FM_PR_BODY_READ=false
FM_PR_ONE_WAY_BLAST=
FM_PR_ONE_WAY_MERGE=false
require_door_authority() {
  local reading door blast why reason hold_status=0
  if [ "$FM_PR_BODY_READ" = true ]; then
    reading=$(printf '%s\n' "$FM_PR_BODY" | pr_body_merge_danger)
  else
    reading=$(printf 'unreadable\t\tits body could not be read')
  fi
  door=${reading%%$'\t'*}
  reading=${reading#*$'\t'}
  blast=${reading%%$'\t'*}
  why=${reading#*$'\t'}
  FM_PR_DOOR=$door
  # A branch standing merge needs an explicit two-way door, and its refusal
  # places no captain hold: main brings that call (see the header).
  [ "$FM_PR_BRANCH_STANDING" = false ] || require_merge_actor
  case "$door" in
    two-way)
      printf 'verified: %s is marked a two-way door\n' "$URL" >&2
      [ "$ONE_WAY_APPROVED" = false ] || echo "note: --one-way-approved was not needed" >&2
      return 0
      ;;
    missing)
      printf 'note: %s carries no Door line in its Merge Danger section, so it merges as a two-way door\n' "$URL" >&2
      [ "$ONE_WAY_APPROVED" = false ] || echo "note: --one-way-approved was not needed" >&2
      return 0
      ;;
  esac
  blast=${blast:-not stated}
  # A direct session has no task to hold, so the captain's word reaches the
  # merge only as the caller's flag (see the header's direct-sessions paragraph).
  if [ "$DIRECT" = true ]; then
    # With no hold to bind his word to a head, the caller pins it instead, so a
    # push after he answered is a new merge call.
    if [ "$ONE_WAY_APPROVED" = true ] && [ -z "$EXPECTED_HEAD" ]; then
      printf 'error: refusing to merge %s: from a direct session --one-way-approved needs --expected-head naming the head the captain approved; when his word covers head %s, re-run with --one-way-approved --expected-head %s\n' "$URL" "$FM_PR_MERGE_HEAD" "$FM_PR_MERGE_HEAD" >&2
      return 1
    fi
    if [ "$ONE_WAY_APPROVED" = true ]; then
      printf 'verified: %s is a one-way door, merging on the captain'"'"'s explicit word (--one-way-approved)\n' "$URL" >&2
      FM_PR_ONE_WAY_BLAST=$blast
      FM_PR_ONE_WAY_MERGE=true
      return 0
    fi
    printf 'error: refusing to merge %s under standing authority\n' "$URL" >&2
    if [ "$door" = one-way ]; then
      echo "  - its Merge Danger marks it a one-way door" >&2
    else
      printf '  - %s, so it is read as a one-way door\n' "$why" >&2
    fi
    printf 'error: only the captain'"'"'s explicit word merges it (blast radius: %s): when he gave it in this session for head %s, re-run with --one-way-approved --expected-head %s; otherwise hand the merge call to firstmate with fleet-handoff, which holds it for him\n' "$blast" "$FM_PR_MERGE_HEAD" "$FM_PR_MERGE_HEAD" >&2
    return 1
  fi
  if [ "$ONE_WAY_APPROVED" = true ]; then
    if one_way_hold_recorded; then
      printf 'verified: %s is a one-way door, merging on the captain'"'"'s explicit word (--one-way-approved)\n' "$URL" >&2
      FM_PR_ONE_WAY_BLAST=$blast
      FM_PR_ONE_WAY_MERGE=true
      return 0
    fi
    printf 'error: refusing to merge %s: --one-way-approved follows only a captain hold placed for this one-way door at head %s, and task %s records none; run without it first to bring the captain this merge call\n' "$URL" "$FM_PR_MERGE_HEAD" "$ID" >&2
    return 1
  fi
  printf 'error: refusing to merge %s under standing authority\n' "$URL" >&2
  if [ "$door" = one-way ]; then
    echo "  - its Merge Danger marks it a one-way door" >&2
  else
    printf '  - %s, so it is read as a one-way door\n' "$why" >&2
  fi
  if one_way_hold_recorded; then
    printf 'error: task %s already brought the captain this merge call at head %s; re-run with --one-way-approved only once his answer is recorded and his word was to merge it\n' "$ID" "$FM_PR_MERGE_HEAD" >&2
    return 1
  fi
  # Recorded before the hold, under the control lock, so a concurrent run sees
  # the call as already brought instead of placing a second hold.
  if ! record_one_way_hold; then
    printf 'error: the one-way door merge call for task %s could not be recorded in its metadata; nothing was held (blast radius: %s)\n' "$ID" "$blast" >&2
    return 1
  fi
  reason="One-way door PR $URL needs your explicit word to merge; blast radius: $blast"
  # One answer covers a customer-visible sites PR's preview too (see the header).
  [ -n "$CAPTAIN_APPROVAL_FILE" ] || ! pr_is_customer_visible_sites \
    || reason="$reason; it also changes what a customer sees, so his yes covers its Visual review preview and the merge passes --captain-approval-file too"
  fm_lock_release "$MERGE_CONTROL_LOCK" || true
  MERGE_CONTROL_LOCK=
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-captain-hold.sh" hold "$ID" --reason "$reason" --kind arjun-only \
    >/dev/null || hold_status=$?
  if [ "$hold_status" -ne 0 ]; then
    if record_one_way_hold retract; then
      printf 'error: task %s could not be held for the captain; bring him this merge call yourself (blast radius: %s), and re-run once the hold can be placed\n' "$ID" "$blast" >&2
    else
      printf 'actionable: task %s could not be held for the captain, and its one_way_hold metadata line for head %s could not be retracted, so --one-way-approved would pass without his answer; remove that line before anything else (blast radius: %s)\n' "$ID" "$FM_PR_MERGE_HEAD" "$blast" >&2
    fi
    return 1
  fi
  printf 'error: task %s is now held for the captain'"'"'s merge call (blast radius: %s)\n' "$ID" "$blast" >&2
  echo "error: only the captain's explicit word for this PR merges it: record it with bin/fm-captain-hold.sh answer $ID --decision-file <file> --release, then re-run with --one-way-approved" >&2
  return 1
}

# Whether a PR body on stdin says `Visual review: none` (see the header's
# captain-approval paragraph): a `Visual review: none` line, or a
# `## Visual review` heading whose first text after blank lines is `none`, with
# `none` ending its sentence or clause. Each line is matched with the regular
# expressions of sites' doormatsusa/scripts/theme-go-live.py VISUAL_NONE, so
# the two agree on which PR is customer-visible. Two departures: a CRLF line
# ending is read as a line end, and a character before `Visual review` that
# either Python or jq counts as a word character stops the match, so this
# reading never exempts a body that theme-go-live.py would not.
pr_body_visual_review_none() {
  # shellcheck disable=SC2016 # the backticks are jq regex text, not expansions
  jq -Rse '
    "none[ \\t*_`]*(?:$|[.:;,(-]|—|–)" as $ends
    | [split("\n")[] | sub("\r$"; "")] as $lines
    | any(range(0; $lines | length); . as $i
        | ($lines[$i] | test("^[^\\p{L}\\p{M}\\p{N}\\p{Pc}]*visual review[ \\t*_]*:[ \\t*_`]*" + $ends; "i"))
          or (($lines[$i] | test("^#+[ \\t]*visual review[ \\t]*$"; "i"))
            and ([$lines[$i + 1:][] | select(test("^[ \\t]*$") | not)][0] // ""
              | test("^[ \\t*_`]*" + $ends; "i"))))
  ' >/dev/null 2>&1
}

# The customer-visible gate (see the header's captain-approval paragraph), run
# right after the door gate on GitHub. FM_PR_BODY is the body the live verify
# read; a body that could not be read is customer-visible.
# True for an arjmad/sites PR whose body does not say `Visual review: none`.
pr_is_customer_visible_sites() {
  local repo
  repo=$(printf '%s/%s/%s' "$PR_HOST" "$PR_OWNER" "$PR_REPO" | tr '[:upper:]' '[:lower:]')
  [ "$repo" = github.com/arjmad/sites ] || return 1
  ! { [ "$FM_PR_BODY_READ" = true ] && printf '%s\n' "$FM_PR_BODY" | pr_body_visual_review_none; }
}

# The first http(s) URL in the PR body's Visual review section (a line whose
# field opens as pr_body_visual_review_none's does, and the lines that continue
# it up to a blank line, a heading or the next field, or a `## Visual review`
# heading's section, up to the next heading), or nothing.
pr_body_visual_review_link() {
  # shellcheck disable=SC2016 # the backticks are jq regex text, not expansions
  jq -Rsr '
    "^[^\\p{L}\\p{M}\\p{N}\\p{Pc}]*visual review[ \\t*_]*:" as $field
    | [split("\n")[] | sub("\r$"; "")] as $lines
    | (first(range(0; $lines | length) as $i
        | select($lines[$i] | test($field; "i") or test("^#+[ \\t]*visual review[ \\t]*$"; "i")) | $i) // null) as $at
    | if $at == null then empty else
        # A heading section runs to the next heading; a field runs only over
        # the lines that continue it, up to a blank line, a heading or the
        # next field.
        (if ($lines[$at] | test($field; "i")) then "^(#|[ \\t]*$|[^\\p{L}\\p{M}\\p{N}\\p{Pc}]*\\p{L}[^:]{0,40}:([ \\t*_]|$))" else "^#" end) as $stop
        | ($lines[$at + 1:] | (map(test($stop)) | index(true)) as $end
          | if $end == null then . else .[:$end] end) as $after
        | first(([$lines[$at] | sub($field; ""; "i")] + $after)[]
            | match("https?://[^ \\t)>\\]`\"]+") | .string | sub("[.,;:!?]+$"; "")) // empty
      end
  ' 2>/dev/null || true
}

# Whether this task's metadata records the customer-visible hold for this PR
# at the head being merged (see the header's captain-approval paragraph).
visual_hold_recorded() {
  grep -qxF "visual_hold=$URL $FM_PR_MERGE_HEAD" "$META" 2>/dev/null
}

# Record, or with "retract" remove, this PR head's visual_hold line under the
# task metadata lock.
record_visual_hold() {  # [retract]
  local lock status=0 tmp line="visual_hold=$URL $FM_PR_MERGE_HEAD"
  lock=$(fm_meta_lock_path "$META") || return 1
  fm_lock_acquire_wait "$lock" || return 1
  if [ ! -f "$META" ] || [ -L "$META" ]; then
    status=1
  elif [ "${1:-}" = retract ] || ! visual_hold_recorded; then
    if tmp=$(mktemp "$STATE/.$ID.meta.visual.XXXXXX"); then
      if [ "${1:-}" = retract ]; then
        grep -vxF "$line" "$META" > "$tmp" || [ "$?" -eq 1 ] || status=1
      else
        fm_pr_meta_rewrite "$META" "" "$line" > "$tmp" || status=1
      fi
      if [ "$status" -ne 0 ] \
        || ! fm_backlog_atomic_transition publish "$tmp" "$META" "task record" "$STATE"; then
        rm -f "$tmp"
        status=1
      fi
    else
      status=1
    fi
  fi
  fm_lock_release "$lock" || status=1
  return "$status"
}

require_visual_review_approval() {  # [--no-hold]
  local link reason hold_status=0
  pr_is_customer_visible_sites || return 0
  if [ -n "$CAPTAIN_APPROVAL_FILE" ]; then
    printf 'verified: %s is customer-visible, merging on the captain'"'"'s approval (--captain-approval-file)\n' "$URL" >&2
    return 0
  fi
  printf "error: refusing to merge %s: its body's Visual review section is not \`none\`, so it changes what a customer sees\n" "$URL" >&2
  echo "error: only the captain's yes to its Visual review preview merges it: write his words to a file when he answers, then re-run with --captain-approval-file <file>" >&2
  [ "${1:-}" != --no-hold ] || return 1
  [ "$FM_PR_BRANCH_STANDING" = false ] || return 1
  if [ "$DIRECT" = true ]; then
    echo "error: a direct session places no hold: when the captain has not answered, hand this merge call to firstmate with fleet-handoff, which holds it for him" >&2
    return 1
  fi
  visual_hold_recorded && return 1
  # Recorded before the hold, under the control lock, so a concurrent run sees
  # the call as already brought instead of placing a second hold.
  if ! record_visual_hold; then
    printf 'error: the customer-visible merge call for task %s could not be recorded in its metadata; nothing was held\n' "$ID" >&2
    return 1
  fi
  link=
  [ "$FM_PR_BODY_READ" != true ] || link=$(printf '%s\n' "$FM_PR_BODY" | pr_body_visual_review_link)
  reason="Customer-visible PR $URL needs your yes to its Visual review: ${link:-the preview in its PR body}"
  if [ -n "$MERGE_CONTROL_LOCK" ]; then
    fm_lock_release "$MERGE_CONTROL_LOCK" || true
    MERGE_CONTROL_LOCK=
  fi
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-captain-hold.sh" hold "$ID" --reason "$reason" --kind arjun-only \
    >/dev/null || hold_status=$?
  if [ "$hold_status" -ne 0 ]; then
    if record_visual_hold retract; then
      printf 'error: task %s could not be held for the captain; bring him this merge call yourself, and re-run once the hold can be placed\n' "$ID" >&2
    else
      printf 'actionable: task %s could not be held for the captain, and its visual_hold metadata line for head %s could not be retracted; remove that line so a re-run brings him the call\n' "$ID" "$FM_PR_MERGE_HEAD" >&2
    fi
    return 1
  fi
  printf 'error: task %s is now held for the captain'"'"'s yes to its Visual review; when he answers, record it with bin/fm-captain-hold.sh answer %s --decision-file <file> --release, then re-run with --captain-approval-file <file>\n' "$ID" "$ID" >&2
  return 1
}

# The effort-class gate (see the header's effort-class paragraph), run just
# before the door gate on every forge. FM_PR_BODY is the body the live verify
# read.
# --read-only (the re-check after the merge lock is held) never writes.
require_pr_class() {
  local class status=0 may_write=true
  [ "${1:-}" != --read-only ] || may_write=false
  [ "$FM_PR_CLASS_WRITTEN" = false ] || may_write=false
  # The Class line counts a firstmate task's effort, which its brief asks
  # for; a direct session has no task, so it merges as one briefed before it.
  if [ "$DIRECT" = true ]; then
    [ -z "$ADD_CLASS" ] || {
      printf 'error: refusing to merge %s: a direct merge has no task brief asking for a Class line, so --add-class has nothing to add; merge without it\n' "$URL" >&2
      return 1
    }
    return 0
  fi
  if ! fm_pr_class_brief_requires "$DATA/$ID/brief.md"; then
    [ -z "$ADD_CLASS" ] || {
      printf "error: refusing to merge %s: task %s's brief asks for no Class line, so --add-class has nothing to add; merge without it\n" "$URL" "$ID" >&2
      return 1
    }
    return 0
  fi
  if [ "$FM_PR_BODY_READ" != true ]; then
    printf 'error: refusing to merge %s: its body could not be read, so its Class line cannot be checked\n' "$URL" >&2
    return 1
  fi
  class=$(printf '%s\n' "$FM_PR_BODY" | fm_pr_class_of_body) || status=$?
  # One write per run, before the merge lock: a line gone again later refuses.
  if [ "$status" -eq 1 ] && [ -n "$ADD_CLASS" ] && [ "$may_write" = true ]; then
    github_add_class_line || return 1
    status=0
    class=$(printf '%s\n' "$FM_PR_BODY" | fm_pr_class_of_body) || status=$?
  fi
  case "$status" in
    0)
      if [ -n "$ADD_CLASS" ] && [ "$class" != "$ADD_CLASS" ]; then
        printf "error: refusing to merge %s: its body already carries Class: %s, and --add-class only adds a missing line, never changes one\n" "$URL" "$class" >&2
        return 1
      fi
      printf 'verified: %s carries Class: %s\n' "$URL" "$class" >&2
      return 0
      ;;
    1) printf "error: refusing to merge %s: task %s's brief asks for a \`Class: <word>\` line and its body has none\n" "$URL" "$ID" >&2 ;;
    *) printf "error: refusing to merge %s: its Class line reads '%s', not one of: %s\n" "$URL" "$class" "$FM_PR_CLASS_WORDS" >&2 ;;
  esac
  if [ "$status" -ne 1 ] && [ -n "$ADD_CLASS" ]; then
    echo "error: --add-class only adds a missing line, never changes one, so this body waits for the captain's return" >&2
    return 1
  fi
  if [ -n "$ADD_CLASS" ]; then
    echo "error: the Class line went missing after this run read or added it, so --add-class writes no more and this PR waits for the captain's return" >&2
    return 1
  fi
  if [ "$status" -eq 1 ] && [ "$FM_PR_AWAY_POSTURE" = true ] && [ "$PROVIDER" = github ]; then
    printf 'error: while away, re-run the merge with --add-class <word>, the word that fits the task (bin/fm-pr-class-lib.sh defines each); it adds that one line and nothing else\n' >&2
    return 1
  fi
  # shellcheck disable=SC2016 # the backticks are literal Markdown
  printf 'error: add one line `Class: <word>` to the PR body (bin/fm-pr-class-lib.sh defines each word), then re-run the merge; editing the body needs no push and no new review\n' >&2
  return 1
}

# The away Class line (see the header's paragraph of that name): the one PR
# write away authority makes before a merge. Under the away record's lock it
# re-reads the body, refuses one that changed since the live verify or that
# carries any Class line, appends exactly one `Class: <word>` line (after one
# blank line) and nothing else, and reads the body back to confirm the forge
# holds exactly that. FM_PR_BODY becomes the body read back.
github_add_class_line() {
  local took=false rc=0
  # The behind-base re-check runs with the merge's own hold already taken.
  if [ -z "${FM_AFK_CONTRACT_LOCK_HELD:-}" ]; then
    if ! fm_afk_contract_lock_hold "$STATE"; then
      printf 'error: refusing to merge %s: the away-posture record could not be locked to add its Class line; nothing was written\n' "$URL" >&2
      return 1
    fi
    took=true
  fi
  github_add_class_line_locked || rc=$?
  [ "$took" != true ] || fm_afk_contract_lock_release || true
  return "$rc"
}

github_add_class_line_locked() {
  local before after expected fresh status=0
  if ! fm_afk_contract_away_present "$STATE"; then
    printf 'error: refusing to merge %s: --add-class is away-only and the away-posture record is gone; nothing was written\n' "$URL" >&2
    return 1
  fi
  if ! before=$(gh pr view "$PR_NUMBER" --repo "$PR_OWNER/$PR_REPO" --json body 2>/dev/null) \
    || ! printf '%s' "$before" | jq -e '.body == null or (.body | type == "string")' >/dev/null 2>&1; then
    printf 'error: refusing to merge %s: its body could not be re-read to add its Class line; nothing was written\n' "$URL" >&2
    return 1
  fi
  # A coarse edited-since guard: command substitution drops trailing newlines
  # from both sides, which is harmless because the write below is built from
  # this locked re-read, not from FM_PR_BODY.
  fresh=$(printf '%s' "$before" | jq -r '.body // ""')
  printf '%s\n' "$fresh" | fm_pr_class_of_body >/dev/null || status=$?
  if [ "$fresh" != "$FM_PR_BODY" ] || [ "$status" -ne 1 ]; then
    printf 'error: refusing to merge %s: its body changed after it was read, so --add-class wrote nothing; re-run the merge\n' "$URL" >&2
    return 1
  fi
  # The old body exactly as the forge holds it, one blank line, and the line.
  expected=$(printf '%s' "$before" | jq -c --arg w "$ADD_CLASS" \
    '(.body // "") as $b | $b + (if $b == "" or ($b | endswith("\n")) then "" else "\n" end)
      + (if $b == "" then "" else "\n" end) + "Class: " + $w + "\n"')
  # A body ending inside an open code fence would hide the line from the gate.
  if [ "$(printf '%s' "$expected" | jq -j . | fm_pr_class_of_body)" != "$ADD_CLASS" ]; then
    printf 'error: refusing to merge %s: a line appended to its body would not read as Class: %s (an unclosed code fence?), so nothing was written\n' "$URL" "$ADD_CLASS" >&2
    return 1
  fi
  # GitHub's body update takes no expected-body guard, so a forge-side edit
  # landing between the re-read above and this write is overwritten; the
  # away lock serializes only this home's own actors.
  if ! printf '%s' "$expected" | jq -j . \
    | gh pr edit "$PR_NUMBER" --repo "$PR_OWNER/$PR_REPO" --body-file - >/dev/null 2>&1; then
    printf 'error: refusing to merge %s: the forge refused the edit that adds Class: %s\n' "$URL" "$ADD_CLASS" >&2
    return 1
  fi
  if ! after=$(gh pr view "$PR_NUMBER" --repo "$PR_OWNER/$PR_REPO" --json body 2>/dev/null) \
    || ! printf '%s' "$after" | jq -e --argjson e "$expected" '.body == $e' >/dev/null 2>&1; then
    printf 'error: refusing to merge %s: its body did not read back as the old body plus Class: %s\n' "$URL" "$ADD_CLASS" >&2
    return 1
  fi
  FM_PR_BODY=$(printf '%s' "$after" | jq -r '.body')
  FM_PR_CLASS_WRITTEN=true
  printf 'verified: added Class: %s to the body of %s under away authority, and nothing else\n' "$ADD_CLASS" "$URL" >&2
}

# Called only once the forge accepted the merge, so the log holds one-way
# doors merged on the captain's word rather than attempts; a failed write is
# reported, never a failed merge.
log_one_way_merge() {
  [ "$FM_PR_ONE_WAY_MERGE" = true ] || return 0
  printf '%s\t%s\t%s\thead=%s\t%s\n' "$(date +%s)" "$ID" "$URL" "$FM_PR_MERGE_HEAD" "$FM_PR_ONE_WAY_BLAST" \
    >> "$STATE/one-way-door-merges.log" 2>/dev/null && return 0
  printf 'actionable: the forge accepted the one-way door merge of %s, but it could not be logged\n' "$URL" >&2
}

# The code review gate (see the header). Runs after the live green check, so
# the head it logs is the one --match-head-commit binds; a push between the two
# reads fails the merge itself. Sets CODE_REVIEW_WAIVED when the waiver is the
# only thing letting the merge proceed, for log_code_review_waiver below.
CODE_REVIEW_WAIVED=false
CODE_REVIEW_STATUS=0
CODE_REVIEW_GATE_OBSERVED=
require_code_review() {
  local line status=0 out
  CODE_REVIEW_WAIVED=false
  out=$(FM_CONFIG_OVERRIDE="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}" "$SCRIPT_DIR/fm-code-review.sh" status "$URL") || status=$?
  CODE_REVIEW_STATUS=$status
  line=$(printf '%s\n' "$out" | sed -n 1p)
  # Observe mode's would-refuse line, logged once the merge lands.
  CODE_REVIEW_GATE_OBSERVED=$(printf '%s\n' "$out" | sed -n 's/^gate-observe: //p' | sed -n 1p)
  [ -z "$CODE_REVIEW_GATE_OBSERVED" ] || printf 'note: gate self-edit (observe): %s\n' "$CODE_REVIEW_GATE_OBSERVED" >&2
  case "$status" in
    0)
      printf 'verified: %s\n' "$line" >&2
      [ -z "$WAIVE_REVIEW" ] || echo "note: --waive-review was not needed and is not logged" >&2
      return 0
      ;;
    1)
      if [ -n "$WAIVE_REVIEW" ]; then
        printf 'waived: %s; code review waived on the captain'"'"'s word: %s\n' "$line" "$WAIVE_REVIEW" >&2
        CODE_REVIEW_WAIVED=true
        return 0
      fi
      printf 'error: refusing to merge %s\n  - %s\n' "$URL" "$line" >&2
      ;;
    *)
      if [ -n "$WAIVE_REVIEW" ]; then
        printf 'waived: the code review state of %s could not be read; code review waived on the captain'"'"'s word: %s\n' "$URL" "$WAIVE_REVIEW" >&2
        CODE_REVIEW_WAIVED=true
        return 0
      fi
      printf 'error: refusing to merge %s\n  - its code review state could not be read\n' "$URL" >&2
      ;;
  esac
  # Each status line ends in a fixed remedy, while the gate files it names
  # come from the pull request, so only that suffix decides, the unreviewed
  # one first because both end in --gate <statement>.
  case $line in
    *", so after its /code-review the record needs --gate <statement>") ;;
    *"; add the statement with fm-code-review.sh record "*" --gate <statement>")
      echo "error: the pull request edits the gate that judges it, so its worker states what that change loosens or tightens against the base branch's gate, or nothing loosened, with $SCRIPT_DIR/fm-code-review.sh record $URL --gate '<statement>'; only an explicit captain instruction may pass --waive-review <reason>" >&2
      return 1
      ;;
  esac
  print_code_review_commands "$line"
  echo "error: only an explicit captain instruction may pass --waive-review <reason>" >&2
  return 1
}

# The exact commands that give this pull request its code review, with this
# home's script path and pinned model resolved, so any session can run them
# (docs/task-lifecycle.md owns the review step). Given the status line, the
# record of a gate edit also states its gate change, which enforce mode
# requires, and a reviewed gate edit needs only that statement.
print_code_review_commands() {  # [<fm-code-review status line>]
  local model gate=
  case ${1:-} in
    *", so after its /code-review the record needs --gate <statement>") gate=" --gate '<what the gate change loosens or tightens, or nothing loosened>'" ;;
    *"; add the statement with fm-code-review.sh record "*" --gate <statement>")
      printf "error: state its gate change: run %s record %s --gate '<what the gate change loosens or tightens, or nothing loosened>'; then merge again\n" \
        "$SCRIPT_DIR/fm-code-review.sh" "$URL" >&2
      return 0
      ;;
  esac
  model=$(FM_CONFIG_OVERRIDE="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}" \
    bash -c '. "$1/fm-dod-lib.sh" && fm_dod_code_review_model' _ "$SCRIPT_DIR" 2>/dev/null) \
    || model=claude-opus-5-5
  printf 'error: give it its code review: run %s plan %s --author <family> first. Stop for the owner on escalate. For full or delta run %s review %s --model %s --author <family>, using the actual author family. Rerun plan after every review and push, and follow its step_back before you fix or answer each finding. For covered, then run %s record %s%s, adding --expected-head <current-sha> and one --answer ID "reason and verification" per open blocker. Confirm publication before merging.\n' \
    "$SCRIPT_DIR/fm-code-review.sh" "$URL" "$SCRIPT_DIR/fm-code-review.sh" "$URL" "${model:-claude-opus-5-5}" "$SCRIPT_DIR/fm-code-review.sh" "$URL" "$gate" >&2
}

# The `review` commit status (bin/fm-code-review.sh publish) at the live head,
# posted before the live verify reads the checks, so a base branch that
# requires it sees this pull request's state, and again at a head a branch
# update made. It never refuses on its own: the code review gate judges, and a
# required status that is not success refuses in the verify, which then names
# the review commands when this read was unreviewed.
REVIEW_PUBLISH_STATUS=
REVIEW_PUBLISH_LINE=
github_publish_review_status() {
  local out rc=0
  out=$(FM_CONFIG_OVERRIDE="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}" \
    "$SCRIPT_DIR/fm-code-review.sh" publish "$URL" 2>&1) || rc=$?
  REVIEW_PUBLISH_STATUS=$rc
  REVIEW_PUBLISH_LINE=$(printf '%s\n' "$out" | grep -E '^(exempt|reviewed|unreviewed): ' | head -n 1)
  if [ "$rc" -le 1 ]; then
    printf 'note: %s\n' "$(printf '%s\n' "$out" | grep '^published: ' | tail -n 1)" >&2
  else
    printf 'note: the review status of %s was not published: %s\n' "$URL" "$(printf '%s\n' "$out" | tail -n 1)" >&2
  fi
}

# After a branch update, a required review status this run's publish read as
# unreviewed turns green only after a fresh review, so waiting on it is a dead
# end: stop and name the review commands instead.
review_update_needs_review() {
  case $REVIEW_PUBLISH_LINE in unreviewed:*) ;; *) return 1 ;; esac
  printf '%s' "$FM_PR_GITHUB_REQUIRED" | jq -e --arg waived "${ALLOW_MISSING[0]:-}" \
    '[.[].context] - [$waived] | index("review") != null' >/dev/null 2>&1 || return 1
  printf 'error: not merged: %s was updated from %s, and its required review status cannot pass at the new head without a fresh review: %s\n' \
    "$URL" "$FM_PR_GITHUB_BASE" "$REVIEW_PUBLISH_LINE" >&2
  print_code_review_commands "$REVIEW_PUBLISH_LINE"
}

# The pre-merge landed-work check (see the header) at the verified head.
REVERT_BASE_BRANCH=
github_verify_no_revert() {
  local rc=0
  # The outcome read after the merge may reset FM_PR_GITHUB_BASE.
  REVERT_BASE_BRANCH=$FM_PR_GITHUB_BASE
  fm_pr_revert_check_pr "$PR_OWNER/$PR_REPO" "$PR_NUMBER" "$FM_PR_GITHUB_BASE" "$FM_PR_MERGE_HEAD" || rc=$?
  [ -z "$FM_PR_REVERT_NOTE" ] || printf 'note: %s\n' "$FM_PR_REVERT_NOTE" >&2
  if [ "$rc" -eq 0 ] && [ -z "$FM_PR_REVERT_FOUND" ]; then
    printf 'verified: merging %s at head %s undoes no commit landed on %s since %s\n' \
      "$URL" "$FM_PR_MERGE_HEAD" "$FM_PR_GITHUB_BASE" "$FM_PR_REVERT_SINCE" >&2
    return 0
  fi
  if [ "$ALLOW_REVERT" = true ]; then
    if [ "$rc" -eq 0 ]; then
      printf 'waived: merging %s undoes these commits on %s, on the captain'"'"'s word:\n' "$URL" "$FM_PR_GITHUB_BASE" >&2
      printf '%s' "$FM_PR_REVERT_FOUND" | sed 's/^/  - /' >&2
    else
      printf 'waived: whether merging %s undoes landed work could not be read (%s), on the captain'"'"'s word\n' \
        "$URL" "$FM_PR_REVERT_ERROR" >&2
    fi
    return 0
  fi
  printf 'error: refusing to merge %s\n' "$URL" >&2
  if [ "$rc" -eq 0 ]; then
    printf '  - merging head %s would undo these commits already on %s:\n' "$FM_PR_MERGE_HEAD" "$FM_PR_GITHUB_BASE" >&2
    printf '%s' "$FM_PR_REVERT_FOUND" | sed 's/^/    /' >&2
    echo "error: the head restores files those commits changed, as a branch reset or rebased onto $FM_PR_GITHUB_BASE and committed from a stale tree does; rebuild the branch on $FM_PR_GITHUB_BASE with only its own change, or pass --allow-revert only on the captain's explicit word when undoing them is the point" >&2
  else
    printf '  - whether merging it undoes landed work could not be read: %s\n' "$FM_PR_REVERT_ERROR" >&2
    echo "error: retry the merge; when the same read keeps failing, only the captain's explicit word may pass --allow-revert" >&2
  fi
  return 1
}

# The merge commits of the verified head that merged in a lineage its base
# lacks, one "<merge sha> <merged-in parent sha>" line each on stdout: a listed
# later parent counts only when it brings in a listed commit the merge's first
# parent does not reach, other than a merge continuing a listed first parent,
# so a pulled base update passes. Read
# from every page of compare/BASE...HEAD so a long list is judged whole. It
# returns 1, with the reason on stdout instead, when that list cannot be read
# completely. Args: owner/repo base-branch head
github_side_merges() {
  local repo=$1 base=$2 head=$3 page=1 pages=1 total='' pinned='' out first rows=''
  local kind page_total page_base sha parents parent count
  while [ "$page" -le "$pages" ]; do
    if ! out=$(gh api "repos/$repo/compare/${pinned:-$base}...$head?per_page=100&page=$page" \
      --jq '"t\t\(.total_commits)\t\(.base_commit.sha // "")", (.commits[]? | "c\t\(.sha)\t\(if (.parents | type) == "array" then [.parents[].sha] | join(" ") else "-" end)")' \
      2>/dev/null); then
      printf 'page %s of the commits between %s and %s could not be read' "$page" "$base" "$head"
      return 1
    fi
    first=${out%%$'\n'*}
    IFS=$'\t' read -r kind page_total page_base <<EOF
$first
EOF
    if [ "$kind" != t ] || ! [[ "$page_total" =~ ^[0-9]+$ ]] || ! fm_pr_head_valid "$page_base"; then
      printf 'page %s of the commits between %s and %s carried no commit count or base commit' "$page" "$base" "$head"
      return 1
    fi
    if [ -z "$total" ]; then
      total=$page_total
      pinned=$page_base
      pages=$(( (total + 99) / 100 ))
    elif [ "$page_total" != "$total" ] || [ "$page_base" != "$pinned" ]; then
      printf 'the commits between %s and %s changed while they were read' "$base" "$head"
      return 1
    fi
    [ "$out" = "$first" ] || rows="$rows${out#*$'\n'}"$'\n'
    page=$((page + 1))
  done
  while IFS=$'\t' read -r kind sha parents; do
    [ -n "$kind" ] || continue
    if [ "$kind" != c ] || ! fm_pr_head_valid "$sha" || [ -z "$parents" ] || [ "$parents" = - ]; then
      printf 'a commit between %s and %s was listed without its sha or parents' "$base" "$head"
      return 1
    fi
    for parent in $parents; do
      if ! fm_pr_head_valid "$parent"; then
        printf 'commit %s was listed with an invalid parent' "$sha"
        return 1
      fi
    done
  done <<EOF
$rows
EOF
  count=$(printf '%s' "$rows" | awk -F '\t' '$1 == "c" && !seen[$2]++' | wc -l | tr -d ' ')
  if [ "$count" != "$total" ] || [ "$(printf '%s' "$rows" | grep -c '^c')" != "$total" ]; then
    printf 'only %s of the %s commits between %s and %s were listed' "$count" "$total" "$base" "$head"
    return 1
  fi
  if [ "$total" -gt 0 ] && ! printf '%s' "$rows" | grep -q "^c"$'\t'"$head"$'\t'; then
    printf 'the commits between %s and %s do not include that head' "$base" "$head"
    return 1
  fi
  printf '%s' "$rows" | awk -F '\t' '
    $1 == "c" { listed[$2] = 1; sha[++n] = $2; parents[$2] = $3 }
    # Marks in seen[] every listed commit reachable from start through listed
    # parents, start included, tagged with mark.
    function walk(start, mark,   stack, top, c, q, np, i) {
      top = 0
      if (start in listed) stack[++top] = start
      while (top > 0) {
        c = stack[top--]
        if (seen[c] == mark) continue
        seen[c] = mark
        np = split(parents[c], q, " ")
        for (i = 1; i <= np; i++) if ((q[i] in listed) && seen[q[i]] != mark) stack[++top] = q[i]
      }
    }
    END {
      for (m = 1; m <= n; m++) {
        k = split(parents[sha[m]], p, " ")
        for (j = 2; j <= k; j++) {
          if (!(p[j] in listed)) continue
          split("", seen); walk(p[1], "first")
          for (c in seen) first[c] = 1
          split("", seen); walk(p[j], "side")
          found = 0
          # A merge there continuing a listed first parent is a pulled base
          # update; any other commit there is work the base lacks.
          for (c in seen) if (!(c in first) && (split(parents[c], q, " ") == 1 || !(q[1] in listed))) { found = 1; break }
          split("", first)
          if (found) print sha[m], p[j]
        }
      }
    }'
}

# The upstream-sync gate (see the header) at the verified head. A merge commit
# keeps every ancestry, so it needs no read.
github_verify_sync_method() {
  local method found merge parent shown=0
  github_caller_method_is merge && return 0
  method=${FM_PR_GITHUB_CALLER_METHOD:-squash (the default)}
  if ! found=$(github_side_merges "$PR_OWNER/$PR_REPO" "$FM_PR_GITHUB_BASE" "$FM_PR_MERGE_HEAD"); then
    printf 'error: refusing to merge %s with %s\n  - whether head %s merges in a lineage %s does not hold could not be read: %s\n' \
      "$URL" "$method" "$FM_PR_MERGE_HEAD" "$FM_PR_GITHUB_BASE" "$found" >&2
    echo "error: retry the merge; when the pull request is an upstream sync, re-run the same command ending in: -- --merge" >&2
    return 1
  fi
  if [ -z "$found" ]; then
    printf 'verified: head %s merges in no lineage outside %s\n' "$FM_PR_MERGE_HEAD" "$FM_PR_GITHUB_BASE" >&2
    return 0
  fi
  printf 'error: refusing to merge %s with %s\n' "$URL" "$method" >&2
  while read -r merge parent; do
    shown=$((shown + 1))
    [ "$shown" -le 3 ] || continue
    printf '  - head %s merges in commits %s does not hold (an upstream sync, another unlanded branch, or a branch that landed by squash): merge commit %s brings in %s\n' \
      "$FM_PR_MERGE_HEAD" "$FM_PR_GITHUB_BASE" "${merge:0:12}" "${parent:0:12}" >&2
  done <<EOF
$found
EOF
  [ "$shown" -le 3 ] || printf '  - and %s more such merge commits\n' "$((shown - 3))" >&2
  echo "error: a squash or rebase drops that ancestry, so the next upstream sync merges against an old base and fleet-updates counts the fork behind; re-run the same command ending in: -- --merge" >&2
  echo "error: when this is not an upstream sync, rebase the branch onto $FM_PR_GITHUB_BASE without the other branch's commits" >&2
  return 1
}

# The post-merge landed-work check (see the header): reports, never refuses.
github_report_merged_reverts() {
  local level=actionable
  [ "$ALLOW_REVERT" = false ] || level=note
  if ! fm_pr_revert_check_merged "$PR_OWNER/$PR_REPO" "$PR_NUMBER"; then
    printf '%s: merged %s, but whether the merged commit undid landed work could not be read: %s\n' \
      "$level" "$URL" "$FM_PR_REVERT_ERROR" >&2
    return 0
  fi
  [ -z "$FM_PR_REVERT_NOTE" ] || printf 'note: %s\n' "$FM_PR_REVERT_NOTE" >&2
  if [ -z "$FM_PR_REVERT_FOUND" ]; then
    printf 'verified: the merged commit %s undoes no commit landed on %s since %s\n' \
      "$FM_PR_REVERT_MERGED" "$REVERT_BASE_BRANCH" "$FM_PR_REVERT_SINCE" >&2
    return 0
  fi
  if [ "$ALLOW_REVERT" = true ]; then
    printf 'note: merged %s, and the merged commit %s undid these commits on %s, as --allow-revert allowed:\n' \
      "$URL" "$FM_PR_REVERT_MERGED" "$REVERT_BASE_BRANCH" >&2
  else
    printf 'actionable: merged %s, and the merged commit %s undid these commits on %s; restore them in a follow-up pull request:\n' \
      "$URL" "$FM_PR_REVERT_MERGED" "$REVERT_BASE_BRANCH" >&2
  fi
  printf '%s' "$FM_PR_REVERT_FOUND" | sed 's/^/  - /' >&2
}

# Called only once the forge accepted the merge, so the log holds waived merges
# rather than waived attempts; a failed write is reported, never a failed merge.
log_code_review_waiver() {
  [ "$CODE_REVIEW_WAIVED" = true ] || return 0
  printf '%s\t%s\t%s\thead=%s\t%s\n' "$(date +%s)" "$ID" "$URL" "$FM_PR_MERGE_HEAD" "$WAIVE_REVIEW" \
    >> "$STATE/code-review-waivers.log" 2>/dev/null && return 0
  printf 'actionable: the forge accepted the merge of %s, but its code review waiver could not be logged: %s\n' \
    "$URL" "$WAIVE_REVIEW" >&2
}

# One line per red check a waiver let through, on the same terms.
log_allow_red_waivers() {
  local check
  while IFS= read -r check; do
    [ -n "$check" ] || continue
    printf '%s\t%s\t%s\thead=%s\t%s\n' "$(date +%s)" "$ID" "$URL" "$FM_PR_MERGE_HEAD" "$check" \
      >> "$STATE/allow-red-waivers.log" 2>/dev/null && continue
    printf 'actionable: the forge accepted the merge of %s, but its --allow-red waiver could not be logged: %s\n' \
      "$URL" "$check" >&2
  done <<EOF
$RED_WAIVED
EOF
}

# Observe mode's record of a merge enforce mode would have refused, on the
# same terms as the waiver log; a failed write is reported, never a failed merge.
log_gate_self_edit_observed() {
  [ -n "$CODE_REVIEW_GATE_OBSERVED" ] || return 0
  printf '%s\t%s\t%s\thead=%s\t%s\n' "$(date +%s)" "$ID" "$URL" "$FM_PR_MERGE_HEAD" "$CODE_REVIEW_GATE_OBSERVED" \
    >> "$STATE/gate-self-edit-observe.log" 2>/dev/null && return 0
  printf 'note: the forge accepted the merge of %s, but its gate self-edit observation could not be logged: %s\n' \
    "$URL" "$CODE_REVIEW_GATE_OBSERVED" >&2
}

persist_accepted_merge_authority() {
  local status=0
  # A companion PR has no merge poll of its own to attribute (see the header),
  # and nor does a direct session's.
  [ -z "$COMPANION_REPO" ] && [ "$DIRECT" = false ] || return 0
  MERGE_META_LOCK=$(fm_meta_lock_path "$META") || return 1
  fm_lock_acquire_wait "$MERGE_META_LOCK" || return 1
  fm_merge_authority_persist "$STATE" "$ID" "$META" \
    "$PROVIDER" "$PR_HOST" "$PR_PATH" "$PR_NUMBER" "$FM_PR_MERGE_AUTHORITY" \
    || status=1
  fm_lock_release "$MERGE_META_LOCK" || status=1
  MERGE_META_LOCK=
  if [ "$status" -eq 0 ]; then
    return 0
  fi
  printf 'actionable: the forge accepted the merge request for %s but its merge authority could not be persisted; the merge poll remains armed\n' \
    "$URL" >&2
  return 1
}

# While away, a merge proceeds only when the base branch's rules prove no
# merge queue, because a queued merge can land after its away authority
# lapses with the record's archive. A repository whose
# plan does not expose branch rules at all (GitHub's "Upgrade to GitHub Pro or
# make this repository public" 403) proves that on its own, since such a
# repository cannot have a merge_queue rule either; see
# github_read_queue_method, which resolves that specific 403 to status=none.
# Every other failure to read the queue state (auth, rate limit, network, a
# 404, or an unrelated 403) stays unreadable and refuses the merge. The merge
# stays synchronous (--auto is refused earlier) and every other gate still
# applies.
refuse_github_queue_while_away() {
  [ "$FM_PR_AWAY_POSTURE" = true ] || return 0
  # Accepted confused-agent-grade limitation, as in bin/fm-lease-lib.sh, not an
  # oversight: a queue rule or PR base change after this preflight can still
  # enqueue the merge, which can land after its away authority lapses.
  github_read_queue_method
  [ "$FM_PR_GITHUB_QUEUE_STATUS" = none ] && return 0
  echo "error: GitHub merge refused while away because the base branch's merge-queue state does not prove an immediate merge; nothing was handed to the forge" >&2
  return 2
}

require_recorded_pr_identity() {
  local existing
  [ -z "$COMPANION_REPO" ] || return 0
  existing=$(grep '^pr=' "$META" | tail -1 | cut -d= -f2- || true)
  [ -n "$existing" ] || return 0
  [ "$existing" = "$URL" ] && return 0
  # Parsed in a subshell so FM_PR_* stays the new URL's identity for every
  # caller after this gate; only the already-notified verdict escapes.
  if ( fm_pr_url_parse "$existing" \
    && fm_pr_poll_merge_already_notified "$STATE" "$ID" \
      "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER" ); then
    return 0
  fi
  echo "error: task $ID is bound to $existing, not $URL" >&2
  return 1
}

FM_PR_GITHUB_MERGE_ACCEPTED=false
FM_PR_GITHUB_CALLER_METHOD=

# The single gate every statement about what the forge accepted, armed, or
# reported has to pass. A merge command that failed accepted nothing, so no
# such statement may be made on its path, and routing them all through one
# predicate keeps a later one from being written without the gate.
github_merge_command_succeeded() {
  [ "$FM_PR_GITHUB_MERGE_ACCEPTED" = true ]
}

github_report_forge_output() {
  local output=$1 line
  github_merge_command_succeeded || return 0
  [ -n "$output" ] || return 0
  echo "error: the merge command's own output follows, quoted; it is the forge CLI's report, not this script's verdict:" >&2
  while IFS= read -r line; do
    printf 'error: > %s\n' "$line" >&2
  done <<OUTPUT
$output
OUTPUT
}

github_state_is_open() {
  case "$FM_PR_GITHUB_STATE" in
    [oO][pP][eE][nN]) return 0 ;;
    *) return 1 ;;
  esac
}

# Whether the caller's own named method is the one the queue is configured for,
# compared without regard to the spelling either side happens to use.
github_caller_method_is() {
  case "$FM_PR_GITHUB_CALLER_METHOD" in
    [mM][eE][rR][gG][eE]) [ "$1" = merge ] ;;
    [sS][qQ][uU][aA][sS][hH]) [ "$1" = squash ] ;;
    [rR][eE][bB][aA][sS][eE]) [ "$1" = rebase ] ;;
    *) return 1 ;;
  esac
}

github_report_queue_rules() {
  local queue_method methods_display
  if [ "$FM_PR_AWAY_POSTURE" = true ]; then
    printf 'error: the direct merge did not land while the away-posture record exists; merge-queue retry flags are unavailable because a queued merge would outlive its authority\n' >&2
    return 0
  fi
  github_read_queue_method
  case "$FM_PR_GITHUB_QUEUE_STATUS" in
    single)
      case "$FM_PR_GITHUB_QUEUE_METHOD" in
        MERGE) queue_method=merge ;;
        SQUASH) queue_method=squash ;;
        REBASE) queue_method=rebase ;;
      esac
      if github_merge_command_succeeded \
        && [ "$FM_PR_GITHUB_AUTO_REQUESTED" = true ] \
        && github_caller_method_is "$queue_method"; then
        printf 'error: this run refuses even though the request for %s was accepted with the exact flags base branch %s requires (--auto --%s): the pull request has still not entered the merge queue, so no landed or queued outcome is proven; re-check the pull request'"'"'s merge queue state before retrying\n' \
          "$URL" "$FM_PR_GITHUB_BASE" "$queue_method" >&2
      else
        printf 'error: base branch %s requires the merge queue; retry with: %s %s --attended-override -- --auto --%s\n' \
          "$FM_PR_GITHUB_BASE" "$0" "$MERGE_RETRY_TARGET" "$queue_method" >&2
      fi
      ;;
    conflicting)
      printf 'error: base branch %s has conflicting merge queue methods (%s); exact retry flags are ambiguous\n' \
        "$FM_PR_GITHUB_BASE" "${FM_PR_GITHUB_QUEUE_METHODS//,/, }" >&2
      ;;
    unrecognised)
      methods_display=${FM_PR_GITHUB_QUEUE_METHODS//,/, }
      [ -n "$methods_display" ] || methods_display='<none reported>'
      printf 'error: base branch %s requires the merge queue, but its configured merge method (%s) is not one this script recognises, so exact retry flags cannot be named\n' \
        "$FM_PR_GITHUB_BASE" "$methods_display" >&2
      ;;
    unreadable)
      printf 'error: the branch rules for base branch %s could not be read, so a merge queue requirement can be neither confirmed nor ruled out here\n' \
        "${FM_PR_GITHUB_BASE:-<unknown>}" >&2
      ;;
  esac
}

github_report_unmerged_outcome() {
  local auto_exit auto_read
  printf 'error: GitHub merge outcome was not successful: state=%s, merged=%s, isInMergeQueue=%s\n' \
    "$FM_PR_GITHUB_STATE" "$FM_PR_GITHUB_MERGED" "$FM_PR_GITHUB_QUEUED" >&2
  if ! github_state_is_open || [ "$FM_PR_GITHUB_MERGED" != false ] \
    || [ "$FM_PR_GITHUB_QUEUED" = true ]; then
    return 0
  fi
  if [ "$FM_PR_GITHUB_AUTO_REQUESTED" = true ] && [ "$DIRECT" = true ] && [ "$PROVIDER" = github ]; then
    # A direct run says what GitHub reads, not what the command's exit suggests.
    auto_exit='failed'
    ! github_merge_command_succeeded || auto_exit='exited 0'
    auto_read='its auto-merge request could not be read'
    if direct_read_pr; then
      auto_read='GitHub reads no auto-merge request on it'
      [ "$DIRECT_PR_AUTO" != true ] || auto_read='GitHub reads an auto-merge request on it'
      # Armed at a head this run did not gate: GitHub will merge that head.
      if [ "$DIRECT_PR_AUTO" = true ] && [ "$DIRECT_PR_HEAD" != "$FM_PR_MERGE_HEAD" ]; then
        auto_read="GitHub reads an auto-merge request on it at head $DIRECT_PR_HEAD, not at head $FM_PR_MERGE_HEAD, the one this run gated, so that head will merge without this run's gates unless auto-merge is turned off (gh pr merge --disable-auto)"
      fi
    fi
    printf 'error: auto-merge was requested for %s and the merge command %s; %s, and nothing is merged or in the merge queue, so this run refuses instead of reporting an unproved merge\n' \
      "$URL" "$auto_exit" "$auto_read" >&2
  elif [ "$FM_PR_GITHUB_AUTO_REQUESTED" = true ]; then
    if github_merge_command_succeeded; then
      printf 'error: auto-merge was requested and armed for %s, but nothing is merged or in the merge queue yet, so this run refuses instead of reporting an unproved merge\n' \
        "$URL" >&2
    else
      printf 'error: auto-merge was requested for %s, but the merge command itself failed, so nothing was enabled, merged or queued\n' \
        "$URL" >&2
    fi
  fi
  if [ "$FM_PR_GITHUB_QUEUE_OBSERVED" != true ]; then
    if [ "$FM_PR_AWAY_POSTURE" = true ]; then
      printf 'error: the synchronous merge did not land while the away-posture record exists; no asynchronous merge or queue retry is available under away authority\n' >&2
    else
      printf 'error: the merge queue could not be observed for %s because the queue-aware read was unavailable, so a pull request already in the merge queue cannot be told apart from one that never entered it; re-check the pull request'"'"'s merge queue state before retrying\n' \
        "$URL" >&2
    fi
    return 0
  fi
  github_report_queue_rules
}

gitlab_confirm_merged() {
  local json state
  if ! json=$(GITLAB_HOST="$FM_PR_HOST" glab mr view "$PR_NUMBER" \
    -R "$PROJECT_URL" -F json 2>/dev/null) || [ -z "$json" ]; then
    printf 'actionable: GitLab accepted the merge request for %s but its landed state could not be confirmed; the merge poll remains armed\n' \
      "$URL" >&2
    return 2
  fi
  if ! state=$(printf '%s' "$json" | jq -r \
    'if type == "object" and (.state | type == "string") then .state else error("invalid state") end' \
    2>/dev/null); then
    printf 'actionable: GitLab accepted the merge request for %s but its landed state could not be confirmed; the merge poll remains armed\n' \
      "$URL" >&2
    return 2
  fi
  [ "$state" = merged ]
}

# Unlike gh and glab, "tea api" reports an HTTP-level failure (a rejected or
# malformed merge request included) with exit status 0 and the error only in
# the response body, verified empirically against a real Forgejo instance. So
# this confirmation is not a bonus corroboration of an already-trusted exit
# code the way gitlab_confirm_merged's is: it is the only reliable signal that
# a Forgejo merge landed at all.
forgejo_confirm_merged() {
  local json merged
  if ! json=$(tea api --login "$FORGEJO_LOGIN" --repo "$PR_OWNER/$PR_REPO" \
    "/repos/{owner}/{repo}/pulls/$PR_NUMBER" 2>/dev/null) || [ -z "$json" ]; then
    return 2
  fi
  if ! merged=$(printf '%s' "$json" | jq -r \
    'if type == "object" and (.merged | type == "boolean") then .merged else error("invalid merged field") end' \
    2>/dev/null); then
    return 2
  fi
  [ "$merged" = true ]
}

# --- GitHub direct form: what landed, and how it goes live (see the header's
# direct-landing paragraph) ---

# What GitHub says of the pull request now; fails when it cannot be read.
DIRECT_PR_MERGED=
DIRECT_PR_HEAD=
DIRECT_PR_COMMIT=
DIRECT_PR_BASE=
DIRECT_PR_AUTO=
direct_read_pr() {
  local fields state
  DIRECT_PR_HEAD=
  fields=$(gh api "repos/$PR_OWNER/$PR_REPO/pulls/$PR_NUMBER" \
    --jq '[(.state // ""), (.merged | tostring), (.head.sha // ""), (.merge_commit_sha // ""), (.auto_merge != null | tostring), (.base.ref // "")] | join("|")' \
    2>/dev/null) || return 1
  IFS='|' read -r state DIRECT_PR_MERGED DIRECT_PR_HEAD DIRECT_PR_COMMIT DIRECT_PR_AUTO DIRECT_PR_BASE <<EOF
$fields
EOF
  fm_pr_head_valid "$DIRECT_PR_COMMIT" || DIRECT_PR_COMMIT=
  # Until the pull request reads merged, merge_commit_sha is GitHub's test
  # merge, which is not on the base branch.
  [ "$DIRECT_PR_MERGED" = true ] || DIRECT_PR_COMMIT=
  [ -n "$state" ] && fm_pr_head_valid "$DIRECT_PR_HEAD"
}

# The waiver and gate-observation logs of a merge the forge accepted. A direct
# run writes them only once the read-back shows the merge is its own or queued.
direct_log_waivers() {
  log_code_review_waiver
  log_allow_red_waivers
  log_gate_self_edit_observed
}

# A command that only reads the pull request, for an outcome this run cannot
# state. It is never a re-run of this script, which would merge an open pull
# request, and with the default method.
direct_read_command() {
  [ "$PR_HOST" = github.com ] || printf 'GH_HOST=%q ' "$PR_HOST"
  printf 'gh pr view %q --json state,mergedAt,mergeCommit,headRefOid,autoMergeRequest' "$URL"
}

# host/path of a clone URL, lower case: https, ssh:// and scp forms.
direct_origin_repo() {
  local u=$1
  u=${u%/}
  u=${u%.git}
  case "$u" in
    *://*) u=${u#*://} ;;
    *:*) u=${u%%:*}/${u#*:} ;;
  esac
  u=${u#*@}
  case "$u" in *:[0-9]*/*) u=${u%%:*}/${u#*/} ;; esac
  printf '%s\n' "$u" | tr '[:upper:]' '[:lower:]'
}

# Whether config/direct-merge-sync names this project (see the header).
direct_sync_enabled() {  # <project>
  local line file="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/direct-merge-sync"
  [ -f "$file" ] || return 1
  while read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    [ "$line" != "$1" ] || return 0
  done < "$file"
  return 1
}

# Sync one project and print what the sync said. Status 0 only when the sync
# finished and every live checkout it names holds the commit; otherwise 1, so
# the caller also prints the command.
direct_sync_project() {  # <clone>
  local name=${1##*/} log pid rc='' waited=0
  log=$(mktemp "${TMPDIR:-/tmp}/fm-direct-sync.XXXXXX") || return 1
  # Its own process group and no terminal, so ending this run leaves it alone.
  pid=$(
    export FM_HOME FM_FLEET_SYNC_EXPECT="${DIRECT_PR_COMMIT:-unknown}"
    set -m
    # shellcheck disable=SC2016  # expands in the child shell
    nohup bash -c '"$1" "$2"; echo $? > "$3"' fm-direct-sync \
      "$SCRIPT_DIR/fm-fleet-sync.sh" "$1" "$log.status" </dev/null >"$log" 2>&1 &
    echo $!
  ) || return 1
  while [ ! -s "$log.status" ] && [ "$waited" -lt "${FM_DIRECT_SYNC_WAIT:-300}" ]; do
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
    waited=$((waited + 1))
  done
  if [ ! -s "$log.status" ] && kill -0 "$pid" 2>/dev/null; then
    cat "$log"
    printf 'live: the sync of %s is still running after %ss (pid %s) and was left to finish; NOT LIVE until its live check lines appear in %s\n' \
      "$name" "$waited" "$pid" "$log"
    return 1
  fi
  rc=$(cat "$log.status" 2>/dev/null) || rc=unknown
  if [ "$rc" = 3 ]; then
    rm -f "$log" "$log.status"
    return 1
  fi
  printf 'live: ran the sync of %s, as config/direct-merge-sync names it; its live check lines are the result\n' "$name"
  cat "$log"
  [ "$rc" = 0 ] \
    || printf 'live: the sync of %s failed (exit %s), so a live checkout with no live check line above is unproven; the merge itself landed\n' "$name" "$rc"
  if [ "$rc" != 0 ] || ! grep -q '^live check: .*: holds ' "$log" \
    || grep -qE '^live check: .*: (NOT LIVE|not synced): ' "$log"; then
    rm -f "$log" "$log.status"
    return 1
  fi
  rm -f "$log" "$log.status"
}

# How the merged change goes live in this home. Only a project that
# config/direct-merge-sync names is synced here; for any other nothing is run,
# fetched, or waited for. One line per project under projects/ that is
# the root of its own work tree (git discovery walks up, so a plain directory
# would answer for the repository that encloses it) and whose origin, as git
# resolves it with url.<base>.insteadOf applied, is the pull request's
# repository. The command names the clone by its absolute path, shell-quoted,
# and carries this home's FM_HOME and projects override when the sync would
# not find them by itself. A sync refreshes a clone's default branch, so for a
# base branch other than that a note says that sync alone will not carry it.
direct_print_live() {  # <base-branch>
  local base=${1:-} projects="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}" want dir top origin interval
  local found=false cmd default when branch
  want=$(printf '%s/%s' "$PR_HOST" "$PR_PATH" | tr '[:upper:]' '[:lower:]')
  # Its stderr is kept: the sync runs firstmate's guard first, and a guard
  # banner claimed here must be seen here.
  interval=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-fleet-sync.sh" --scheduled-interval </dev/null) || interval=
  case "$interval" in
    ''|*[!0-9]*) when="firstmate's scheduled sync, whose interval could not be read, or now" ;;
    0) when="firstmate's scheduled sync is off, so only this command applies" ;;
    *) when="firstmate's scheduled sync, when its watcher is running, every ${interval}s as configured, or now" ;;
  esac
  for dir in "$projects"/*; do
    [ -d "$dir" ] || continue
    top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || continue
    [ -n "$top" ] && [ "$top" -ef "$dir" ] || continue
    origin=$(git -C "$dir" remote get-url origin 2>/dev/null) || continue
    [ "$(direct_origin_repo "$origin")" = "$want" ] || continue
    found=true
    # The default branch as bin/fm-fleet-sync.sh's default_branch, its owner,
    # finds it: origin/HEAD, then a local main, then a local master.
    default=$(git -C "$dir" symbolic-ref --short -q refs/remotes/origin/HEAD 2>/dev/null || true)
    default=${default#origin/}
    for branch in main master; do
      [ -z "$default" ] || break
      ! git -C "$dir" show-ref --verify --quiet "refs/heads/$branch" || default=$branch
    done
    if [ -n "$base" ] && [ "$base" = "$default" ] && direct_sync_enabled "${dir##*/}"; then
      # A merge command that failed after the forge merged gets here still
      # holding the merge locks, which a sync must not sit on.
      fm_afk_contract_lock_release || true
      [ -z "$MERGE_CONTROL_LOCK" ] || fm_lock_release "$MERGE_CONTROL_LOCK" || true
      MERGE_CONTROL_LOCK=
      ! direct_sync_project "$dir" || continue
    fi
    cmd=
    [ "$FM_HOME" -ef "$SCRIPT_DIR/.." ] || cmd=$(printf 'FM_HOME=%q ' "$FM_HOME")
    [ -z "${FM_PROJECTS_OVERRIDE:-}" ] || cmd="$cmd$(printf 'FM_PROJECTS_OVERRIDE=%q ' "$FM_PROJECTS_OVERRIDE")"
    cmd="$cmd$(printf '%q %q' "$SCRIPT_DIR/fm-fleet-sync.sh" "$dir")"
    if [ -n "$base" ] && [ -n "$default" ] && [ "$base" != "$default" ]; then
      # Still the command: a live checkout of this project may follow the base.
      printf 'live: %s: %s (note: %s merged into %s, and a sync of this clone'"'"'s default branch %s alone will not carry it)\n' \
        "$when" "$cmd" "$URL" "$base" "$default"
    elif [ -n "$base" ] && [ -n "$default" ]; then
      printf 'live: %s: %s\n' "$when" "$cmd"
    else
      printf 'live: %s: %s (incomplete: whether this clone'"'"'s default branch is the base branch could not be read)\n' "$when" "$cmd"
    fi
  done
  [ "$found" = true ] \
    || printf 'live: no project in this home is cloned from %s; nothing here activates it\n' "$want"
}

# The last lines of a GitHub direct run whose pull request the forge reads as
# merged at the head this run names.
direct_print_merged() {
  printf 'merged: %s head %s merge %s\n' "$URL" "$DIRECT_PR_HEAD" "${DIRECT_PR_COMMIT:-unknown}"
  direct_print_live "$DIRECT_PR_BASE"
}

# Accepted by the forge and not merged: never printed as merged.
direct_print_queued() {  # <what the forge holds>
  # The gated head is named so the run that confirms the merge can pin it: an
  # already-merged pull request reads as merged at whatever head landed.
  printf 'queued: %s %s at head %s, not merged yet; check it with: %s; once it merges, confirm that head with: --expected-head %s\n' \
    "$URL" "$1" "$FM_PR_MERGE_HEAD" "$(direct_read_command)" "$FM_PR_MERGE_HEAD"
}

# A queued pull request is this run's only at the head it gated: a head pushed
# since would land without this run's gates. A read that fails refuses too,
# since the head is then unproved.
direct_queued_at_gated_head() {
  if direct_read_pr && [ "$DIRECT_PR_HEAD" = "$FM_PR_MERGE_HEAD" ]; then
    return 0
  fi
  printf 'error: %s reads back as queued, but not provably at head %s, the one this run gated (it reads head %s); read it with: %s\n' \
    "$URL" "$FM_PR_MERGE_HEAD" "${DIRECT_PR_HEAD:-unreadable}" "$(direct_read_command)" >&2
  return 1
}

# The forge could not be read back after the merge command.
direct_print_unknown() {
  printf 'error: the outcome of merging %s is unknown, because the forge could not be read back; read it with: %s\n' \
    "$URL" "$(direct_read_command)" >&2
}

# A pull request that reads back merged is this run's merge only when the head
# that landed is the head this run gated: gh pr merge can exit 0 for a pull
# request someone else already merged at another head, and can fail while a
# pushed head is merged another way. Called before anything is printed, checked,
# or logged for the merge, so a merge of another head never reads as verified.
direct_confirm_landed_head() {
  if ! direct_read_pr; then
    printf 'error: %s reads back as merged, but the head it merged at could not be read, so it is not verified as the head this run gated (%s); read it with: %s\n' \
      "$URL" "$FM_PR_MERGE_HEAD" "$(direct_read_command)" >&2
    return 1
  fi
  [ "$DIRECT_PR_HEAD" != "$FM_PR_MERGE_HEAD" ] || return 0
  printf 'error: %s merged at head %s, not at head %s, the one this run gated; that merge did not pass this run'"'"'s gates\n' \
    "$URL" "$DIRECT_PR_HEAD" "$FM_PR_MERGE_HEAD" >&2
  return 1
}

# A GitHub pull request that is already merged is not refused as not open: the
# run says what landed and how it goes live, and exits 0. The landed-work check
# and the one-way door log belong to the run that submitted the merge: that
# check needs the base tip read before the merge, which a later run cannot
# rebuild soundly, so it is not repeated here.
direct_already_merged() {
  [ "$DIRECT" = true ] && [ "$PROVIDER" = github ] || return 0
  direct_read_pr || return 0
  [ "$DIRECT_PR_MERGED" = true ] || return 0
  if [ -n "$EXPECTED_HEAD" ] && [ "$EXPECTED_HEAD" != "$DIRECT_PR_HEAD" ]; then
    printf 'error: %s is already merged at head %s, not at the --expected-head %s\n' \
      "$URL" "$DIRECT_PR_HEAD" "$EXPECTED_HEAD" >&2
    exit 1
  fi
  fm_lock_release "$MERGE_CONTROL_LOCK" || true
  MERGE_CONTROL_LOCK=
  printf 'merged: %s head %s merge %s\n' "$URL" "$DIRECT_PR_HEAD" "${DIRECT_PR_COMMIT:-unknown}"
  echo "note: $URL was already merged when this run read it, so this run submitted nothing, ran no landed-work check for it, and writes no one-way door log" >&2
  direct_print_live "$DIRECT_PR_BASE"
  exit 0
}
direct_already_merged

# Record before either forge call. This arms the merge poll without claiming a
# landed outcome, so even a provider read failure after a real merge cannot
# leave teardown without the PR identity it needs to verify the result.
away_status=0
require_current_away_authority || away_status=$?
[ "$away_status" -eq 0 ] || exit "$away_status"
if [ "$DIRECT" = false ]; then
  require_recorded_pr_identity || exit 1
  record_pr_metadata || exit 1
  require_released_captain_hold || exit 1
fi

# Posts the captain-approval comment (see the header) right before the forge
# merge; a comment that does not post refuses the merge.
post_captain_approval() {
  [ -n "$CAPTAIN_APPROVAL_LINE" ] || return 0
  if printf '%s\nHead: %s\n' "$CAPTAIN_APPROVAL_LINE" "$FM_PR_MERGE_HEAD" \
    | gh pr comment "$PR_NUMBER" --repo "$PR_OWNER/$PR_REPO" --body-file - >/dev/null 2>&1; then
    printf 'verified: posted the captain'"'"'s approval on %s\n' "$URL" >&2
    return 0
  fi
  printf 'error: refusing to merge %s: the captain'"'"'s approval comment could not be posted on it\n' "$URL" >&2
  return 1
}
# Advisory only (see the header's later-rulings paragraph).
[ "$DIRECT" = true ] || { FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-later-rulings.sh" "$ID" --found-only 2>/dev/null || true; } \
  | sed 's/^/note: /' >&2 || true
# Advisory only (see the header's home-patch paragraph): the helm reviews the
# diff here, before the forge merge, and the tail below applies it.
# The tail applies only the digest shown here, so a patch changed after this
# point stays pending rather than landing unreviewed.
HOME_PATCH_RC=4
HOME_PATCH_DIGEST=
if [ -z "$COMPANION_REPO" ] && [ "$DIRECT" = false ]; then
  HOME_PATCH_RC=0
  # Only an attended run's notes reach the helm, so only it records the
  # digest that teardown may later apply (apply --shown).
  HOME_PATCH_RECORD=()
  [ "${FM_PR_MERGE_AUTHORITY:-}" != attended ] || HOME_PATCH_RECORD=(--record)
  HOME_PATCH_SHOWN=$(FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" "$SCRIPT_DIR/fm-home-patch.sh" show "$ID" \
    "${HOME_PATCH_RECORD[@]+"${HOME_PATCH_RECORD[@]}"}" 2>&1 </dev/null) || HOME_PATCH_RC=$?
  if [ "$HOME_PATCH_RC" != 4 ]; then
    printf '%s\n' "$HOME_PATCH_SHOWN" | sed 's/^/note: /' >&2 || true
    HOME_PATCH_DIGEST=$(printf '%s\n' "$HOME_PATCH_SHOWN" | sed -n "s/^home-patch: $ID: digest //p" | head -n 1)
  fi
fi

# Accepted confused-agent-grade limitation, as in bin/fm-lease-lib.sh, not an
# oversight: if this lock-owning shell dies while its gh or glab child lives,
# stale-owner recovery can release the record for archive or replacement and
# the orphaned forge child can still merge on the lapsed away authority.
case "$PROVIDER" in
  github)
    merge_output=
    merge_args=()
    if ! caller_has_merge_method "$@"; then
      merge_args=(--squash)
    fi
    github_add_squash_summary "$@"
    FM_PR_GITHUB_CALLER_METHOD=$(caller_merge_method "$@")
    # mergeable reads UNKNOWN for a short while after a push or base-branch
    # change while GitHub recomputes it; retry a bounded number of times,
    # re-reading and re-checking every live condition on each attempt, rather
    # than refusing a pull request that is simply still being computed. The
    # delay is capped at 0-10 seconds so the wait stays short under the lock.
    mergeable_retry_delay=${FM_PR_GITHUB_MERGEABLE_RETRY_DELAY:-3}
    case "$mergeable_retry_delay" in
      [0-9] | 10) ;;
      *) mergeable_retry_delay=3 ;;
    esac
    # A pull request BEHIND its base is updated from it once and every gate
    # below runs again on the new head (see the header's behind-base paragraph).
    while :; do
      github_publish_review_status
      mergeable_attempt=1
      while :; do
        mergeable_status=0
        github_verify_mergeable || mergeable_status=$?
        if [ "$mergeable_status" -eq 0 ]; then
          break
        fi
        if [ "$mergeable_status" -ne 3 ] || [ "$mergeable_attempt" -ge 5 ]; then
          break
        fi
        sleep "$mergeable_retry_delay"
        mergeable_attempt=$((mergeable_attempt + 1))
      done
      if [ "$mergeable_status" -ne 0 ]; then
        if [ "$mergeable_status" -eq 3 ]; then
          printf 'error: mergeability for %s is still being computed by GitHub; retry shortly\n' "$URL" >&2
        fi
        if [ "$REVIEW_PUBLISH_STATUS" = 1 ] && [ -z "$WAIVE_REVIEW" ]; then
          printf 'error: it has no code review record for its diff: %s\n' "$REVIEW_PUBLISH_LINE" >&2
          print_code_review_commands "$REVIEW_PUBLISH_LINE"
        fi
        exit 1
      fi
      github_verify_no_revert || exit 1
      github_verify_sync_method || exit 1
      if ! require_code_review; then
        [ "$FM_PR_GITHUB_BRANCH_UPDATED" = false ] || [ "$CODE_REVIEW_STATUS" -ne 1 ] \
          || printf 'error: the update from %s produced a new head; its earlier review record does not cover head %s; it needs a fresh review before it merges\n' \
            "$FM_PR_GITHUB_BASE" "$FM_PR_MERGE_HEAD" >&2
        exit 1
      fi
      require_pr_class || exit 1
      # The Class edit can start a workflow at the same head, which GitHub
      # queues asynchronously, so the run waits a bounded settle time and
      # every live gate reads the pull request again, once, before the merge.
      if [ "$FM_PR_CLASS_WRITTEN" = true ] && [ "$FM_PR_CLASS_REVERIFIED" = false ]; then
        FM_PR_CLASS_REVERIFIED=true
        class_settle=${FM_PR_GITHUB_CLASS_SETTLE:-20}
        case "$class_settle" in
          [0-9] | [1-5][0-9] | 60) ;;
          *) class_settle=20 ;;
        esac
        sleep "$class_settle"
        continue
      fi
      require_door_authority || exit 1
      require_visual_review_approval || exit 1
      github_branch_needs_update "$@" || break
      github_update_branch_from_base || exit 1
    done
    # The away record is locked first, so this last presence and authority read
    # and the forge command below share one live-owner critical section.
    hold_away_record_for_merge || exit 1
    away_status=0
    require_current_away_authority || away_status=$?
    [ "$away_status" -eq 0 ] || exit "$away_status"
    refuse_github_queue_while_away || exit 2
    # Still BEHIND here only when the automatic update above stood aside (see
    # the header's behind-base paragraph): explicit --update-branch consent
    # takes upstream's bounded update under these locks and then re-runs the
    # landed-work and code-review gates on the new head; a pinned
    # --expected-head without it refuses; a one-way approval or a caller's
    # --auto goes to the forge unchanged, as before.
    if [ "$FM_PR_GITHUB_BEHIND" = true ]; then
      if [ "$UPDATE_BRANCH" = true ]; then
        if [ "$FM_PR_ONE_WAY_MERGE" = true ]; then
          echo "error: $URL is behind its base; a one-way door merging on --one-way-approved is never updated, because the updated head would be a new merge call for the captain" >&2
          exit 1
        fi
        github_update_behind_branch || exit 1
        github_verify_no_revert || exit 1
        github_verify_sync_method || exit 1
        if ! require_code_review; then
          [ "$CODE_REVIEW_STATUS" -ne 1 ] \
            || printf 'error: the update from %s produced a new head; its earlier review record does not cover head %s; it needs a fresh review before it merges\n' \
              "$FM_PR_GITHUB_BASE" "$FM_PR_MERGE_HEAD" >&2
          exit 1
        fi
        require_pr_class --read-only || exit 1
        require_visual_review_approval --no-hold || exit 1
      elif [ -n "$EXPECTED_HEAD" ]; then
        echo "error: $URL is behind its base; updating its source branch requires explicit --update-branch consent on this authorized merge request (the update remains if new checks prevent merging)" >&2
        exit 1
      fi
    fi
    # GitHub can refuse a merge of a pull request that reads CLEAN, for a
    # moment such as a base branch that just moved, and the same command lands
    # seconds later. Retry a refused merge a bounded number of times, still
    # under the locks above and still bound to the verified head, but only
    # while a fresh read shows the pull request open and CLEAN at that head.
    post_captain_approval || exit 1
    merge_attempt=1
    while :; do
      merge_status=0
      merge_output=$(gh pr merge "$PR_NUMBER" --repo "$PR_OWNER/$PR_REPO" \
        --match-head-commit "$FM_PR_MERGE_HEAD" \
        "${merge_args[@]+"${merge_args[@]}"}" "$@" 2>&1) || merge_status=$?
      [ "$merge_status" -ne 0 ] && [ "$merge_attempt" -lt 3 ] || break
      sleep $((mergeable_retry_delay * merge_attempt))
      # Refresh the verdict first, then check both refs together immediately
      # before retrying. GitHub pins only the head on the merge request.
      require_code_review || exit 1
      github_clean_at_verified_head || break
      printf 'note: GitHub refused the merge of %s but it still reads open and CLEAN at head %s; retrying (attempt %s): %s\n' \
        "$URL" "$FM_PR_MERGE_HEAD" "$((merge_attempt + 1))" "$merge_output" >&2
      merge_attempt=$((merge_attempt + 1))
    done
    if [ "$merge_status" -eq 0 ]; then
      FM_PR_GITHUB_MERGE_ACCEPTED=true
      # A direct run logs its waivers below, once the read-back shows whose
      # merge this is.
      [ "$DIRECT" = true ] || direct_log_waivers
      persist_accepted_merge_authority || exit 1
      fm_afk_contract_lock_release || true
      fm_lock_release "$MERGE_CONTROL_LOCK" || true
      MERGE_CONTROL_LOCK=
    else
      fm_afk_contract_lock_release || true
      fm_lock_release "$MERGE_CONTROL_LOCK" || true
      MERGE_CONTROL_LOCK=
      [ -z "$merge_output" ] || printf '%s\n' "$merge_output" >&2
      if github_read_outcome; then
        # The second read and the armed check of the success path below, after
        # a failed command too: the forge's read-back decides, not the exit.
        direct_reread=false
        if [ "$DIRECT" = true ] && [ "$FM_PR_GITHUB_MERGED" != true ] && [ "$FM_PR_GITHUB_QUEUED" != true ] \
          && direct_read_pr; then
          direct_reread=true
          if [ "$DIRECT_PR_MERGED" = true ]; then
            FM_PR_GITHUB_MERGED=true
            FM_PR_GITHUB_STATE=MERGED
          fi
        fi
        if [ "$FM_PR_GITHUB_MERGED" != true ] && [ "$FM_PR_GITHUB_QUEUED" != true ]; then
          if [ "$direct_reread" = true ] && github_state_is_open && [ "$DIRECT_PR_AUTO" = true ] \
            && [ "$FM_PR_GITHUB_AUTO_REQUESTED" = true ] && [ "$DIRECT_PR_HEAD" = "$FM_PR_MERGE_HEAD" ]; then
            direct_log_waivers
            direct_print_queued 'has auto-merge armed'
            exit 0
          fi
          github_report_unmerged_outcome
        else
          # A direct run credits a merge only at the head it gated, before
          # anything is logged or reported for it.
          if [ "$DIRECT" = true ] && [ "$FM_PR_GITHUB_MERGED" = true ]; then
            direct_confirm_landed_head || exit 1
          elif [ "$DIRECT" = true ]; then
            direct_queued_at_gated_head || exit 1
          fi
          # Landed or queued is not a refusal: never send it back to main to merge.
          FM_PR_FORGE_TOOK_MERGE=true
          log_allow_red_waivers
          printf 'actionable: the merge command for %s failed, but the pull request reads back as state=%s, merged=%s, isInMergeQueue=%s\n' \
            "$URL" "$FM_PR_GITHUB_STATE" "$FM_PR_GITHUB_MERGED" "$FM_PR_GITHUB_QUEUED" >&2
          [ "$FM_PR_GITHUB_MERGED" != true ] || github_report_merged_reverts
          # A direct run reports what the forge reads back, not the CLI's exit.
          if [ "$DIRECT" = true ]; then
            if [ "$FM_PR_GITHUB_MERGED" = true ]; then
              # The logs the success path writes for a merge the forge accepted;
              # the red-check waivers were logged just above.
              log_code_review_waiver
              log_gate_self_edit_observed
              log_one_way_merge
              direct_print_merged
            else
              log_code_review_waiver
              log_gate_self_edit_observed
              direct_print_queued 'is in the merge queue'
            fi
            exit 0
          fi
        fi
      elif [ "$DIRECT" = true ]; then
        direct_print_unknown
      fi
      exit "$merge_status"
    fi
    if ! github_read_outcome; then
      github_report_forge_output "$merge_output"
      # The forge accepted the command and the outcome is unread: the waivers
      # it may have used are logged, as before this form existed.
      [ "$DIRECT" = false ] || direct_log_waivers
      [ "$DIRECT" = false ] || direct_print_unknown
      exit 1
    fi
    # A direct run whose pull request reads back neither merged nor queued
    # reads it once more: a merge that landed between the two reads is a
    # merge, and takes the merged path through the head check.
    direct_reread=false
    if [ "$DIRECT" = true ] && [ "$FM_PR_GITHUB_MERGED" != true ] && [ "$FM_PR_GITHUB_QUEUED" != true ] \
      && direct_read_pr; then
      direct_reread=true
      if [ "$DIRECT_PR_MERGED" = true ]; then
        FM_PR_GITHUB_MERGED=true
        FM_PR_GITHUB_STATE=MERGED
      fi
    fi
    if [ "$FM_PR_GITHUB_MERGED" = true ]; then
      # gh pr merge exits 0 for a pull request someone else already merged, at
      # whatever head, so a direct run checks the landed head before it says,
      # checks, or logs anything for the merge.
      if [ "$DIRECT" = true ]; then
        direct_confirm_landed_head || exit 1
        direct_log_waivers
      fi
      printf 'verified: %s is merged (state=%s, merged=%s, isInMergeQueue=%s)\n' \
        "$URL" "$FM_PR_GITHUB_STATE" "$FM_PR_GITHUB_MERGED" "$FM_PR_GITHUB_QUEUED"
      log_one_way_merge
      github_report_merged_reverts
    elif [ "$FM_PR_GITHUB_QUEUED" = true ]; then
      [ "$DIRECT" = false ] || direct_queued_at_gated_head || exit 1
      printf 'verified: %s is queued (state=%s, merged=%s, isInMergeQueue=%s)\n' \
        "$URL" "$FM_PR_GITHUB_STATE" "$FM_PR_GITHUB_MERGED" "$FM_PR_GITHUB_QUEUED"
      if [ "$DIRECT" = true ]; then
        direct_log_waivers
        direct_print_queued 'is in the merge queue'
      fi
      exit 0
    elif [ "$direct_reread" = true ] && github_state_is_open && [ "$DIRECT_PR_AUTO" = true ] \
      && [ "$DIRECT_PR_HEAD" = "$FM_PR_MERGE_HEAD" ]; then
      # GitHub itself reads an auto-merge request on the pull request: armed,
      # not merged. The caller's --auto alone proves nothing.
      direct_log_waivers
      direct_print_queued 'has auto-merge armed'
      exit 0
    else
      # Accepted by the forge and unproved: its waivers are logged all the same.
      [ "$DIRECT" = false ] || direct_log_waivers
      github_report_forge_output "$merge_output"
      github_report_unmerged_outcome
      exit 1
    fi
    ;;
  gitlab)
    gitlab_verify_mergeable || exit 1
    require_pr_class || exit 1
    require_door_authority || exit 1
    # --sha binds the merge to the head this run verified, so a push that lands
    # in between is refused by GitLab instead of merged unverified. --yes only
    # skips the interactive confirmation, which no supervised run can answer;
    # the conditions above are what authorize the merge.
    # The away record is locked first, so this last presence and authority read
    # and the forge command below share one live-owner critical section.
    hold_away_record_for_merge || exit 1
    away_status=0
    require_current_away_authority || away_status=$?
    [ "$away_status" -eq 0 ] || exit "$away_status"
    merge_status=0
    gitlab_merge_args=()
    if [ "$FM_PR_AWAY_POSTURE" = true ]; then
      gitlab_merge_args=(--auto-merge=false)
    fi
    GITLAB_HOST="$FM_PR_HOST" glab mr merge "$PR_NUMBER" -R "$PROJECT_URL" \
      --sha "$FM_PR_MERGE_HEAD" --yes "$@" "${gitlab_merge_args[@]+"${gitlab_merge_args[@]}"}" || merge_status=$?
    if [ "$merge_status" -ne 0 ]; then
      fm_afk_contract_lock_release || true
      fm_lock_release "$MERGE_CONTROL_LOCK" || true
      MERGE_CONTROL_LOCK=
      exit "$merge_status"
    fi
    persist_accepted_merge_authority || exit 1
    fm_afk_contract_lock_release || true
    fm_lock_release "$MERGE_CONTROL_LOCK" || true
    MERGE_CONTROL_LOCK=
    gitlab_confirm_rc=0
    gitlab_confirm_merged || gitlab_confirm_rc=$?
    [ "$gitlab_confirm_rc" -eq 0 ] || exit 0
    log_one_way_merge
    ;;
  forgejo)
    forgejo_reject_unsupported_args "$@" || exit 1
    forgejo_method=$(caller_merge_method "$@")
    [ -n "$forgejo_method" ] || forgejo_method=$(forgejo_default_merge_style) || exit 1
    forgejo_verify_mergeable || exit 1
    require_pr_class || exit 1
    require_door_authority || exit 1
    # The away record is locked first, so this last presence and authority
    # read and the forge command below share one live-owner critical section.
    hold_away_record_for_merge || exit 1
    away_status=0
    require_current_away_authority || away_status=$?
    [ "$away_status" -eq 0 ] || exit "$away_status"
    # head_commit_id binds the merge to the head this run verified: Forgejo's
    # REST API rejects a mismatched value with "head out of date" (verified
    # against a real instance), matching --match-head-commit/--sha above. tea
    # exposes no such flag on its own merge subcommand, so the API is called
    # directly through "tea api" instead.
    merge_output=$(tea api --login "$FORGEJO_LOGIN" --repo "$PR_OWNER/$PR_REPO" \
      -X POST "/repos/{owner}/{repo}/pulls/$PR_NUMBER/merge" \
      -f "Do=$forgejo_method" -f "head_commit_id=$FM_PR_MERGE_HEAD" 2>&1) || true
    # "tea api" reports an HTTP-level failure with exit status 0 (also
    # verified against a real instance), so that output is kept only for the
    # failure report below; the merge is judged solely by reading the pull
    # request back through forgejo_confirm_merged. Only an unreadable read-back
    # (status 2) is retried, a bounded number of times, so a transient read
    # failure after a landed merge is not reported as unmerged; a definite
    # merged=false stops at once.
    forgejo_confirm_attempt=1
    while :; do
      forgejo_confirm_rc=0
      forgejo_confirm_merged || forgejo_confirm_rc=$?
      [ "$forgejo_confirm_rc" -eq 2 ] && [ "$forgejo_confirm_attempt" -lt 5 ] || break
      sleep 1
      forgejo_confirm_attempt=$((forgejo_confirm_attempt + 1))
    done
    if [ "$forgejo_confirm_rc" -ne 0 ]; then
      fm_afk_contract_lock_release || true
      fm_lock_release "$MERGE_CONTROL_LOCK" || true
      MERGE_CONTROL_LOCK=
      [ -z "$merge_output" ] || printf 'error: > %s\n' "$merge_output" >&2
      echo "error: Forgejo did not confirm $URL as merged" >&2
      exit 1
    fi
    log_one_way_merge
    persist_accepted_merge_authority || exit 1
    fm_afk_contract_lock_release || true
    fm_lock_release "$MERGE_CONTROL_LOCK" || true
    MERGE_CONTROL_LOCK=
    ;;
  *)
    echo "error: invalid PR merge request" >&2
    exit 2
    ;;
esac

# Reached only after the forge confirmed the merge landed: set -e exits on a
# refused or failed merge above, and a queued forge merge exits without an
# outcome while its existing poll remains armed.
outcome_rc=0
if [ "$DIRECT" = true ] && [ "$PROVIDER" = github ]; then
  # No firstmate task records it, so no outcome is reported to supervision:
  # the lines say what landed and how it goes live, or the sync that ran.
  direct_print_merged
elif [ "$DIRECT" = true ]; then
  printf 'merged: %s from a direct session; no firstmate task records it, so no outcome is reported to supervision and no live checkout is synced\n' "$URL"
elif [ -n "$COMPANION_REPO" ]; then
  printf 'merged: companion %s PR %s for task %s; the task lands with its own PR\n' "$COMPANION_REPO" "$URL" "$ID"
else
merge_origin=self
[ "${FM_PR_MERGE_AUTHORITY:-}" != branch ] || merge_origin=branch
fm_merge_outcome_report "$FM_HOME" "$STATE" "$ID" "$URL" "$merge_origin" \
  "${FM_PR_MERGE_AUTHORITY:-}" || outcome_rc=$?
fi
case "$outcome_rc" in
  0) ;;
  3)
    printf 'actionable: merged %s but could not report it upward: this home has no readable secondmate identity or parent binding (.fm-secondmate-home, .fm-secondmate-parent)\n' \
      "$URL" >&2
    ;;
  *)
    printf 'actionable: merged %s but could not record the outcome for supervision\n' "$URL" >&2
    ;;
esac

# The task's home patch (see the header's home-patch paragraph) is applied only
# after an attended merge, and only as the digest the note above showed; under
# any other authority nobody reviewed that note, so it stays pending for
# teardown or the helm. It never changes the exit.
if [ -z "$COMPANION_REPO" ] && [ "$DIRECT" = false ] && [ "$HOME_PATCH_RC" != 3 ]; then
  if [ "$HOME_PATCH_RC" = 4 ]; then
    [ ! -e "$DATA/$ID/home-patch.md" ] \
      || printf 'actionable: merged %s, but data/%s/home-patch.md appeared after the merge showed none, so it stays unapplied until the helm reviews it: bin/fm-home-patch.sh show %s\n' \
        "$URL" "$ID" "$ID" >&2
  elif [ "${FM_PR_MERGE_AUTHORITY:-}" != attended ]; then
    printf 'actionable: merged %s under %s authority, so its home patch data/%s/home-patch.md stays unapplied until the helm reviews it: bin/fm-home-patch.sh show %s, then apply %s\n' \
      "$URL" "${FM_PR_MERGE_AUTHORITY:-unknown}" "$ID" "$ID" "$ID" >&2
  elif [ -n "$HOME_PATCH_DIGEST" ] && [ "$HOME_PATCH_RC" = 0 ]; then
    FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" "$SCRIPT_DIR/fm-home-patch.sh" apply "$ID" \
      --digest "$HOME_PATCH_DIGEST" </dev/null || true
  else
    printf 'actionable: merged %s, but its home patch data/%s/home-patch.md did not apply when shown (the note above says why), so it stays unapplied\n' \
      "$URL" "$ID" >&2
  fi
fi

# Bring the merged project's clone and live checkouts current now, rather than
# at the next teardown or scheduled sync. Its lines follow on stdout; a STUCK
# line needs attention, and a sync failure never turns the landed merge into a
# failed one.
# A live checkout whose post-update command ran (its deploy) gets one
# "post-merge:" line after the sync's own lines: that command's output, such as
# a "restart needed" verdict, reads like a step still owed, and a worker steered
# with it restarts a live service a second time by hand, outside the command's
# maintenance window.
MERGED_PROJECT=$(sed -n 's/^project=//p' "$META" 2>/dev/null | head -n 1)
[ -z "$COMPANION_REPO" ] \
  || MERGED_PROJECT=$(sed -n "s/^also_project_$COMPANION_REPO=//p" "$META" 2>/dev/null | tail -n 1)
if [ -n "$MERGED_PROJECT" ] && [ -x "$SCRIPT_DIR/fm-fleet-sync.sh" ]; then
  # The sync's lines pass through as they come. The label before the first
  # colon must be "<project> live <path>", so a STUCK line whose output tail
  # quotes a success line gives no receipt.
  receipt_re='^([^:]* live [^:]*): post-update command ran at ([0-9a-f]+)( \(detached run, log .*\))?$'
  receipts=()
  while IFS= read -r sync_line || [ -n "$sync_line" ]; do
    printf '%s\n' "$sync_line"
    if [[ $sync_line =~ $receipt_re ]]; then
      receipts+=("post-merge: ${BASH_REMATCH[1]}: its post-update command already ran at ${BASH_REMATCH[2]}, so the deploy and any restart it makes are done; a steer to the worker asks only for read-only checks of this live checkout, never a redeploy or a service restart, and a restart that still looks owed comes back to firstmate")
    fi
  done < <("$SCRIPT_DIR/fm-fleet-sync.sh" "$MERGED_PROJECT" </dev/null || true)
  [ "${#receipts[@]}" -eq 0 ] || printf '%s\n' "${receipts[@]}"
fi

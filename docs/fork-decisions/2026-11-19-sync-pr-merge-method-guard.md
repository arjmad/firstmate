2026-11-19: Arjun chose, at the helm, to stop upstream syncs landing squashed ("A": the ancestry PR, the merge-method guard and the missing records).
The 2026-09-17 (#21), 2026-10-14 (#81) and 2026-11-16 (#256) syncs each landed as a squash, because `bin/fm-pr-merge.sh` squashes when no method is named, so git lost the upstream commit's ancestry and `fleet-updates` reported the fork behind upstream when it was not.
Decision: on GitHub, `bin/fm-pr-merge.sh` refuses a squash or rebase, the implicit default included, of a pull request whose verified head merged in a lineage its base branch lacks, and names `-- --merge` as the fix.
The check reads the pull request's commits from GitHub's compare API rather than a local `upstream` remote, because the merging clone may have none.
A pull request that merged another unlanded feature branch is refused the same way, because a squash would also swallow that branch's commits.
The guard reads parent order, so it catches a sync built the documented way, upstream merged into a branch cut from `main`; a sync built the other way round looks exactly like GitHub's own update-branch merge and is not caught.
A method flag carrying a value (`--merge=false`, `-m=false`) is refused on GitHub (2026-12-02), because gh honors the value and `--merge --merge=false --squash=true` squashed a sync the guard had read as a merge commit.
A bare method flag right after an option that takes a value (`--subject --merge -s`) is refused on GitHub too (2026-12-03), because gh takes it as that option's value and squashes while the guard read a merge commit.
On 2026-12-16 Arjun approved one narrow exception for dependent pull requests after Apps #160 imported several revisions of #159. GitHub had already squashed #159, so its commit IDs were absent from main even though every file matched.
For a squash, `github_verified_squash` checks each imported branch against a merged pull request in the same repository targeting the same base branch.
Its exact head must have the same full Git tree as the single-parent commit that landed on the pinned base or in its history.
Verify the latest imported tip even when it only merged a base update, since that merge can carry conflict resolutions. Its proof covers earlier imports along its first-parent history. Other branches need separate proof.
Check each distinct tip once, even if two branches imported it. If a merge queue applies, the exception needs a squash queue. Only offer or accept a merge commit for imported work when there is no queue or the queue preserves merge commits. Missing or ambiguous evidence still blocks the squash. Rebase and upstream sync rules stay in force.
No upstream proposal: the guard serves this fork's sync workflow.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| Refuse to squash or rebase an upstream-sync pull request on GitHub, naming `-- --merge` | `bin/fm-pr-merge.sh` (header, GitHub gate loop, `github_verified_squash`, `reject_method_flag_values`, `reject_method_flag_as_value`), `tests/pr-merge-helpers.sh` (gh mock compare answers), `tests/fm-pr-merge-head.test.sh` (`add_revert_repo` sync fixtures), `tests/fm-pr-check-security.test.sh` and `tests/fm-captain-hold-lifecycle.test.sh` (their gh mocks answer the paged compare read) | `bin/fm-pr-merge.sh` (the default `--squash`), `tests/fm-pr-merge.test.sh`, `tests/fm-pr-check-security.test.sh`, `tests/fm-captain-hold-lifecycle.test.sh` (gh mocks) | carried | 35a1b8e6 |

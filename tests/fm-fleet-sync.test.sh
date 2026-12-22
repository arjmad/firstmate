#!/usr/bin/env bash
# Behavior tests for fm-fleet-sync.sh drift handling.
#
# fm-fleet-sync fast-forwards a clone that is cleanly on its default branch. This
# suite pins the two behavioral additions on top of that:
#   - the one safe drift self-heals: a clean, detached HEAD that holds no unique
#     commits (it is an ancestor of origin/<default>) and whose <default> is free
#     to check out is re-attached and then fast-forwarded ("recovered:").
#   - every other off-default state is left untouched and reported as a loud,
#     quantified "STUCK: ... N commits behind ... - needs attention" warning
#     instead of a quiet skip.
# The pre-existing fast-forward / already-current / local-only / no-origin paths
# must be unchanged, and bootstrap must relay the new outcomes as FLEET_SYNC lines.
#
# It also pins the clone-root guard: a plain directory under projects/ resolves,
# through git's upward repository discovery, to the ENCLOSING repository - in a
# firstmate home, the firstmate checkout itself - so it must be skipped by name
# with the enclosing repo left untouched, in both the whole-fleet and
# single-project forms, while a symlinked clone dir still syncs.
#
# It also pins the orphaned .git/packed-refs.lock recovery in the fetch step
# (fetch_with_packed_refs_lock_guard, backed by bin/fm-lock-lib.sh's shared
# staleness proof): a provably-stale lock is retried then removed and the clone
# syncs (with a "recovered:" summary on stdout so a session-start refresh, which
# discards stderr, still surfaces it); a live lock (fake lsof holder) is never
# removed and the sync fails loudly; a live process merely holding the clone
# worktree dir as its cwd also blocks removal (the clone-dir liveness check); a
# transient lock that self-clears is retried without a force-remove; and any
# non-packed-refs.lock fetch failure keeps today's behavior with no retry.
#
# It also pins the config/live-checkouts entries: a live checkout outside
# projects/ fast-forwards under the same guards (and is otherwise STUCK, untouched),
# its post-update command runs once per new HEAD and is retried after a failure, a
# held lock= path defers it, the firstmate home itself is refused, the
# single-project form syncs only that project's entries, and a capture= entry
# starts its capture once per edit state when only edits under its dir hold it,
# unless capture-start=off leaves that capture to its own scheduled job.
# A post-update command still running from another sync, or from a run fleet-sync
# did not start whose live pid its running= pid file proves, reads "activating:"
# rather than STUCK, while a dead or reused pid there still reads STUCK, and the scheduled sync wakes once per STUCK episode however
# far behind origin the checkout falls.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_git_identity fmtest fmtest@example.invalid

TMP_ROOT=$(fm_test_tmproot fm-fleet-sync-tests)
HOME_N=0

# --- fixtures ---------------------------------------------------------------

# new_home: fresh isolated FM_HOME with an empty projects/ dir. Each test gets its
# own so the whole-fleet form never sees another test's clones.
new_home() {
  HOME_N=$((HOME_N + 1))
  local h="$TMP_ROOT/home-$HOME_N"
  mkdir -p "$h/projects"
  printf '%s\n' "$h"
}

commit_file() {
  local dir=$1 file=$2 content=$3 msg=$4
  printf '%s\n' "$content" > "$dir/$file"
  git -C "$dir" add "$file"
  git -C "$dir" commit -qm "$msg"
}

# build_pair <home> <name>: create projects/<name>, a clone of a fresh bare origin
# with one commit on main, plus a side "work-<name>" repo wired to that origin for
# advancing it later. Portable branch naming (no init -b) for older git.
build_pair() {
  local home=$1 name=$2 work remote clone remote_abs
  work="$home/work-$name"
  remote="$home/remotes/$name.git"
  clone="$home/projects/$name"
  mkdir -p "$home/remotes"

  git init -q "$work"
  git -C "$work" symbolic-ref HEAD refs/heads/main
  commit_file "$work" file.txt v0 C0

  git clone --quiet --bare "$work" "$remote"
  remote_abs=$(cd "$remote" && pwd)
  git -C "$work" remote add origin "file://$remote_abs"
  git -C "$work" push -q -u origin main

  git clone --quiet "file://$remote_abs" "$clone"
  printf '%s\n' "$clone"
}

# advance_origin <home> <name> <msg>: push one more commit to <name>'s origin via
# its work repo, so the clone (until it fetches) is one commit behind origin/main.
advance_origin() {
  local home=$1 name=$2 msg=$3 work
  work="$home/work-$name"
  commit_file "$work" file.txt "$msg" "$msg"
  git -C "$work" push -q origin main
}

head_sha() { git -C "$1" rev-parse HEAD; }

# run_sync <home> [args...]: run fleet-sync against an isolated home, stdout only.
run_sync() {
  local home=$1
  shift
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-fleet-sync.sh" "$@" 2>/dev/null
}

# build_enclosing_home <name>: an FM_HOME that is itself nested inside another git
# repository - firstmate's own layout, where projects/ sits inside the firstmate
# checkout. The enclosing repo is a clean clone of a bare origin that is one commit
# ahead, so a sync that walked git discovery UP out of projects/<dir> would find a
# fast-forward available and visibly take it. Echoes the enclosing repo, which is
# also the home. Its work tree is left pristine so the only thing under projects/
# is what the test puts there.
build_enclosing_home() {
  local name=$1 root work remote enclosing remote_abs
  root="$TMP_ROOT/enclosing-$name"
  work="$root/work"
  remote="$root/remote.git"
  enclosing="$root/enclosing"
  mkdir -p "$root"

  git init -q "$work"
  git -C "$work" symbolic-ref HEAD refs/heads/main
  printf '/projects/\n' > "$work/.gitignore"
  git -C "$work" add .gitignore
  commit_file "$work" AGENTS.md v0 C0

  git clone --quiet --bare "$work" "$remote"
  remote_abs=$(cd "$remote" && pwd)
  git -C "$work" remote add origin "file://$remote_abs"
  git -C "$work" push -q -u origin main

  git clone --quiet "file://$remote_abs" "$enclosing"
  commit_file "$work" AGENTS.md v1 C1
  git -C "$work" push -q origin main

  mkdir -p "$enclosing/projects"
  printf '%s\n' "$enclosing"
}

# --- packed-refs.lock fixtures ----------------------------------------------

# build_packed_prunable <home> <name>: like build_pair, but the clone has PACKED
# refs plus a local `feature` branch tracking a since-deleted origin/feature, so a
# fetch --prune must rewrite packed-refs - which an orphaned .git/packed-refs.lock
# blocks with Git's "Unable to create '...packed-refs.lock': File exists". origin/main
# is advanced by one commit so a successful sync fast-forwards. Echoes the clone path.
build_packed_prunable() {
  local home=$1 name=$2 work remote clone remote_abs
  work="$home/work-$name"
  remote="$home/remotes/$name.git"
  clone="$home/projects/$name"
  mkdir -p "$home/remotes"

  git init -q "$work"
  git -C "$work" symbolic-ref HEAD refs/heads/main
  commit_file "$work" file.txt v0 C0
  git clone --quiet --bare "$work" "$remote"
  remote_abs=$(cd "$remote" && pwd)
  git -C "$work" remote add origin "file://$remote_abs"
  git -C "$work" push -q -u origin main
  git -C "$work" push -q origin main:refs/heads/feature

  git clone --quiet "file://$remote_abs" "$clone"
  git -C "$clone" branch -q feature origin/feature
  commit_file "$work" file.txt v1 C1
  git -C "$work" push -q origin main
  git -C "$work" push -q origin --delete feature
  git -C "$clone" pack-refs --all
  printf '%s\n' "$clone"
}

plant_packed_refs_lock() { : > "$1/.git/packed-refs.lock"; }

# lsof shims mirror tests/fm-teardown.test.sh: no-holder (provably free), a live
# holder, and an lsof error. Written into a per-home fakebin/ prepended to PATH.
lsof_no_holder() {
  cat > "$1/lsof" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$1/lsof"
}
lsof_live_holder() {
  cat > "$1/lsof" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$1/lsof"
}

# lsof shim: a holder ONLY for $FLEET_TEST_LIVE_DIR (a live `git -C <clone>` keeping
# its cwd there), and no holder of the lock file itself - the exact window the
# clone-dir liveness check must cover.
lsof_holds_only_live_dir() {
  cat > "$1/lsof" <<'SH'
#!/usr/bin/env bash
target=
for a in "$@"; do case "$a" in --|-*) ;; *) target=$a ;; esac; done
[ -n "${FLEET_TEST_LIVE_DIR:-}" ] && [ "$target" = "$FLEET_TEST_LIVE_DIR" ] && exit 0
exit 1
SH
  chmod +x "$1/lsof"
}

# git shim: fail the FIRST `fetch` with the packed-refs.lock signature and drop
# the lock (simulating the dying ref-rewrite finishing), then delegate every
# later call - including the retried fetch - to the real git so the sync completes.
git_transient_packed_refs_lock() {
  cat > "$1/git" <<'SH'
#!/usr/bin/env bash
real=${REAL_GIT_FOR_TEST:?}
dir=; is_fetch=0
for a in "$@"; do [ "$a" = fetch ] && is_fetch=1; done
prev=
for a in "$@"; do [ "$prev" = -C ] && dir=$a; prev=$a; done
if [ "$is_fetch" = 1 ]; then
  n=$(cat "${GIT_FETCH_COUNTER:?}" 2>/dev/null || echo 0); n=$(( n + 1 ))
  printf '%s\n' "$n" > "$GIT_FETCH_COUNTER"
  if [ "$n" -eq 1 ]; then
    lock="$dir/.git/packed-refs.lock"
    echo "error: could not delete reference refs/remotes/origin/feature: Unable to create '$lock': File exists." >&2
    rm -f "$lock"
    exit 1
  fi
fi
exec "$real" "$@"
SH
  chmod +x "$1/git"
}

# run_sync_guarded <home> <fakebin> <outfile> <errfile> [args...]: run fleet-sync
# with the fakebin on PATH and stdout/stderr captured separately. Per-test knobs
# (FM_FLEET_SYNC_PACKED_REFS_LOCK_*, GIT_FETCH_COUNTER) are read from the caller's
# exported environment.
run_sync_guarded() {
  local home=$1 fakebin=$2 outf=$3 errf=$4 realgit
  shift 4
  realgit=$(command -v git)
  PATH="$fakebin:$PATH" REAL_GIT_FOR_TEST="$realgit" \
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    "$ROOT/bin/fm-fleet-sync.sh" "$@" >"$outf" 2>"$errf"
}

# --- tests ------------------------------------------------------------------

test_detached_clean_ancestor_recovers() {
  local home clone out before after
  home=$(new_home)
  clone=$(build_pair "$home" alpha)
  advance_origin "$home" alpha C1
  before=$(head_sha "$clone")
  # Detach at the clone's main (C0), an ancestor of the now-advanced origin/main.
  git -C "$clone" checkout --detach --quiet

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "alpha: recovered: re-attached main, synced" "detached-clean-ancestor reports recovered"
  assert_not_contains "$out" "STUCK" "recovered case is not flagged STUCK"
  [ "$(git -C "$clone" symbolic-ref --short HEAD 2>/dev/null)" = "main" ] \
    || fail "expected re-attach to main, HEAD still detached"
  after=$(head_sha "$clone")
  [ "$after" != "$before" ] || fail "expected fast-forward after re-attach, HEAD unchanged"
  [ "$after" = "$(git -C "$clone" rev-parse origin/main)" ] \
    || fail "expected HEAD at origin/main after recovery"
  pass "detached clean ancestor is re-attached and fast-forwarded (recovered)"
}

test_detached_unique_commit_is_stuck_untouched() {
  local home clone out before
  home=$(new_home)
  clone=$(build_pair "$home" beta)
  git -C "$clone" checkout --detach --quiet
  commit_file "$clone" extra.txt unique "local unique work"
  before=$(head_sha "$clone")
  advance_origin "$home" beta C1

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "beta: STUCK:" "detached-with-unique-commit reports STUCK"
  assert_contains "$out" "unique commits" "STUCK names the unique-commit state"
  assert_contains "$out" "commits behind origin/main - needs attention" "STUCK is quantified"
  assert_not_contains "$out" "recovered" "unique-commit case is never recovered"
  [ "$(head_sha "$clone")" = "$before" ] || fail "expected unique-commit detached HEAD left untouched"
  pass "detached HEAD with unique commits is reported STUCK and left untouched"
}

test_detached_clean_ancestor_with_diverged_local_default_is_stuck_untouched() {
  local home clone out before local_main
  home=$(new_home)
  clone=$(build_pair "$home" beta-local-default)
  commit_file "$clone" local.txt local "local divergent main commit"
  local_main=$(git -C "$clone" rev-parse main)
  git -C "$clone" checkout --detach --quiet HEAD^
  before=$(head_sha "$clone")
  advance_origin "$home" beta-local-default C1

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "beta-local-default: STUCK:" "diverged local default reports STUCK"
  assert_contains "$out" "local main diverged from origin/main" "STUCK names the unsafe local default"
  assert_not_contains "$out" "recovered" "diverged local default is never recovered"
  [ "$(head_sha "$clone")" = "$before" ] || fail "detached HEAD was moved"
  ! git -C "$clone" symbolic-ref -q HEAD >/dev/null || fail "clone re-attached to local default"
  [ "$(git -C "$clone" rev-parse main)" = "$local_main" ] || fail "local default branch was moved"
  pass "detached clean ancestor with diverged local default is reported STUCK and left untouched"
}

test_dirty_is_stuck_untouched() {
  local home clone out before
  home=$(new_home)
  clone=$(build_pair "$home" gamma)
  advance_origin "$home" gamma C1
  before=$(head_sha "$clone")
  printf 'uncommitted edit\n' >> "$clone/file.txt"

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "gamma: STUCK:" "dirty clone reports STUCK"
  assert_contains "$out" "uncommitted changes" "STUCK names the dirty state"
  assert_contains "$out" "1 commits behind origin/main" "STUCK quantifies how far behind"
  [ "$(head_sha "$clone")" = "$before" ] || fail "dirty clone HEAD was moved"
  grep -q "uncommitted edit" "$clone/file.txt" || fail "dirty working-tree change was discarded"
  pass "dirty working tree is reported STUCK and left untouched"
}

test_non_default_branch_is_stuck_untouched() {
  local home clone out
  home=$(new_home)
  clone=$(build_pair "$home" delta)
  git -C "$clone" checkout -q -b feature
  advance_origin "$home" delta C1

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "delta: STUCK: on branch feature" "non-default branch reports STUCK with branch name"
  assert_contains "$out" "commits behind origin/main - needs attention" "STUCK is quantified"
  assert_not_contains "$out" "recovered" "named branch is never auto-changed"
  [ "$(git -C "$clone" symbolic-ref --short HEAD)" = "feature" ] || fail "named branch checkout was changed"
  pass "non-default named branch is reported STUCK and left untouched"
}

test_diverged_is_stuck_untouched() {
  local home clone out before
  home=$(new_home)
  clone=$(build_pair "$home" epsilon)
  # Local main gains its own commit; origin advances down a different line.
  commit_file "$clone" local.txt local "local divergent commit"
  before=$(head_sha "$clone")
  advance_origin "$home" epsilon C1

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "epsilon: STUCK:" "diverged clone reports STUCK"
  assert_contains "$out" "diverged main" "STUCK names the diverged state"
  assert_contains "$out" "commits behind origin/main - needs attention" "STUCK is quantified"
  [ "$(head_sha "$clone")" = "$before" ] || fail "diverged clone was moved"
  pass "diverged default branch is reported STUCK and left untouched"
}

test_on_default_clean_behind_fast_forwards() {
  local home clone out
  home=$(new_home)
  clone=$(build_pair "$home" zeta)
  advance_origin "$home" zeta C1

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "zeta: synced" "on-default clean behind fast-forwards as before"
  assert_not_contains "$out" "recovered" "ordinary fast-forward is not labelled recovered"
  assert_not_contains "$out" "STUCK" "ordinary fast-forward is not flagged STUCK"
  [ "$(head_sha "$clone")" = "$(git -C "$clone" rev-parse origin/main)" ] || fail "clone was not fast-forwarded"
  pass "on-default clean behind clone still fast-forwards"
}

test_already_current_unchanged() {
  local home clone out before
  home=$(new_home)
  clone=$(build_pair "$home" eta)
  before=$(head_sha "$clone")

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "eta: already current" "already-current clone reports unchanged"
  assert_not_contains "$out" "STUCK" "already-current is not flagged STUCK"
  assert_not_contains "$out" "recovered" "already-current is not labelled recovered"
  [ "$(head_sha "$clone")" = "$before" ] || fail "already-current clone was moved"
  pass "already-current clone is reported unchanged"
}

test_no_origin_skipped() {
  local home clone out
  home=$(new_home)
  clone="$home/projects/theta"
  git init -q "$clone"
  git -C "$clone" symbolic-ref HEAD refs/heads/main
  commit_file "$clone" file.txt v0 C0

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "theta: skipped: no origin remote" "no-origin clone is skipped as before"
  assert_not_contains "$out" "STUCK" "no-origin skip is not escalated to STUCK"
  pass "no-origin clone is skipped (benign), not flagged STUCK"
}

test_local_only_skipped() {
  local home clone out
  home=$(new_home)
  clone=$(build_pair "$home" iota)
  advance_origin "$home" iota C1
  mkdir -p "$home/data"
  printf -- '- iota [local-only] - test project (added 2026-06-27)\n' > "$home/data/projects.md"

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "iota: skipped: local-only project" "local-only clone is skipped as before"
  assert_not_contains "$out" "STUCK" "local-only skip is not escalated to STUCK"
  pass "local-only clone is skipped (benign), not flagged STUCK"
}

# A registry entry the parser refuses resolves to no posture at all, so sync must
# skip the clone rather than fall back to the default posture: reading a refusal
# as "no-mistakes" is how a local-only clone would be fetched and fast-forwarded.
test_unresolvable_registry_posture_skipped() {
  local home clone out before
  home=$(new_home)
  clone=$(build_pair "$home" omicron)
  advance_origin "$home" omicron C1
  before=$(head_sha "$clone")
  mkdir -p "$home/data"
  printf -- '- omicron [local-only forge=githb] - test project (added 2026-06-27)\n' > "$home/data/projects.md"

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "omicron: skipped: registry entry does not resolve to a delivery posture" \
    "a refused registry entry was not reported as a skip"
  assert_not_contains "$out" "STUCK" "a refused registry entry was escalated to STUCK"
  [ "$(head_sha "$clone")" = "$before" ] || fail "a clone whose registry entry was refused was still fast-forwarded"
  pass "a clone whose registry entry the parser refuses is skipped, never synced on the default posture"
}

test_single_project_by_bare_name_resolves() {
  local home out
  home=$(new_home)
  build_pair "$home" kappa >/dev/null
  advance_origin "$home" kappa C1

  out=$(run_sync "$home" "kappa")

  assert_contains "$out" "kappa: synced" "bare project name resolves against the home's projects dir"
  pass "single-project form accepts a bare project name"
}

test_single_project_by_bare_name_ignores_cwd_shadow() {
  local home cwd out
  home=$(new_home)
  build_pair "$home" mu >/dev/null
  advance_origin "$home" mu C1
  cwd="$home/shadow"
  mkdir -p "$cwd/mu"

  out=$(cd "$cwd" && run_sync "$home" "mu")

  assert_contains "$out" "mu: synced" "bare project name prefers the home's projects dir"
  assert_not_contains "$out" "skipped: not a git repo" "bare project name ignores a cwd shadow directory"
  pass "single-project bare name resolution is not cwd-sensitive"
}

test_single_project_by_projects_relative_name_resolves() {
  local home out
  home=$(new_home)
  build_pair "$home" lambda >/dev/null
  advance_origin "$home" lambda C1

  out=$(run_sync "$home" "projects/lambda")

  assert_contains "$out" "lambda: synced" "projects/<name> form resolves against the home's projects dir"
  pass "single-project form accepts a projects/<name> relative name"
}

test_single_project_by_projects_relative_name_ignores_cwd_shadow() {
  local home cwd out
  home=$(new_home)
  build_pair "$home" nu >/dev/null
  advance_origin "$home" nu C1
  cwd="$home/shadow"
  mkdir -p "$cwd/projects/nu"

  out=$(cd "$cwd" && run_sync "$home" "projects/nu")

  assert_contains "$out" "nu: synced" "projects/<name> form prefers the home's projects dir"
  assert_not_contains "$out" "skipped: not a git repo" "projects/<name> form ignores a cwd shadow directory"
  pass "single-project projects/<name> resolution is not cwd-sensitive"
}

test_single_project_unresolvable_name_still_skips() {
  local home out
  home=$(new_home)

  out=$(run_sync "$home" "does-not-exist")

  assert_contains "$out" "skipped: not a directory" "an unresolvable name still hits the existing not-a-directory skip"
  pass "single-project form leaves a genuinely bad name unresolved"
}

test_whole_fleet_form() {
  local home behind current out
  home=$(new_home)
  behind=$(build_pair "$home" fleet-behind)
  advance_origin "$home" fleet-behind C1
  current=$(build_pair "$home" fleet-current)

  # Whole-fleet form: no project-dir argument.
  out=$(run_sync "$home")

  assert_contains "$out" "fleet-behind: synced" "whole-fleet form syncs a behind clone"
  assert_contains "$out" "fleet-current: already current" "whole-fleet form reports a current clone"
  : "$behind $current"
  pass "whole-fleet form processes every clone under projects/"
}

# A fast-forward that cannot create its output temp file must be reported for
# that project and must not abort the rest of the run.
test_fast_forward_temp_file_failure_is_reported_and_run_continues() {
  local home first second out
  home=$(new_home)
  first=$(build_pair "$home" tmpfail-a)
  advance_origin "$home" tmpfail-a C1
  second=$(build_pair "$home" tmpfail-b)
  advance_origin "$home" tmpfail-b C1

  out=$(TMPDIR="$home/no-such-tmpdir" run_sync "$home")

  assert_contains "$out" "tmpfail-a: skipped: fast-forward failed" "first project reports the failed fast-forward"
  assert_contains "$out" "tmpfail-b: skipped: fast-forward failed" "run continues to the next project"
  : "$first $second"
  pass "a fast-forward temp-file failure is reported per project and the run continues"
}

test_bootstrap_relays_recovered_and_stuck() {
  local home stuck rec out
  home=$(new_home)
  # A clone we will leave STUCK (dirty), and one that self-heals (detached-clean-ancestor).
  stuck=$(build_pair "$home" stuck-clone)
  advance_origin "$home" stuck-clone C1
  printf 'dirty\n' >> "$stuck/file.txt"
  rec=$(build_pair "$home" rec-clone)
  advance_origin "$home" rec-clone C1
  git -C "$rec" checkout --detach --quiet

  # Full bootstrap: no state/ dir -> secondmate sync no-ops; no .env -> X mode off.
  # We only assert the fleet-sync relay lines; other detect lines are irrelevant.
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null)

  assert_contains "$out" "FLEET_SYNC: stuck-clone: STUCK:" "bootstrap relays the STUCK outcome"
  assert_contains "$out" "FLEET_SYNC: rec-clone: recovered:" "bootstrap relays the recovered outcome"
  pass "bootstrap relays recovered: and STUCK: fleet-sync outcomes"
}

# --- interrupted fast-forward tests -----------------------------------------

# git_slow_merge <fakebin>: git shim that marks $FF_STARTED_MARKER when a merge
# starts and then holds it for a while before running it, so a test can deliver
# bootstrap's process-group TERM while the fast-forward is in progress.
git_slow_merge() {
  cat > "$1/git" <<'SH'
#!/usr/bin/env bash
for a in "$@"; do
  if [ "$a" = merge ]; then
    : > "${FF_STARTED_MARKER:?}"
    sleep 2
    break
  fi
done
exec "${REAL_GIT_FOR_TEST:?}" "$@"
SH
  chmod +x "$1/git"
}

test_bootstrap_group_kill_lets_started_fast_forward_finish() {
  local home fakebin clone marker out pid rc=0 tries=0 realgit
  home=$(new_home)
  fakebin="$home/fb-slowmerge"; mkdir -p "$fakebin"
  git_slow_merge "$fakebin"
  clone=$(build_pair "$home" ffkill)
  advance_origin "$home" ffkill C1
  marker="$home/ff-started"
  out="$home/ffkill.out"
  realgit=$(command -v git)

  # Same shape as bin/fm-bootstrap.sh fleet_sync: a job-control background run
  # whose whole process group gets TERM once the timeout passes.
  set -m
  PATH="$fakebin:$PATH" REAL_GIT_FOR_TEST="$realgit" FF_STARTED_MARKER="$marker" \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    "$ROOT/bin/fm-fleet-sync.sh" "$clone" >"$out" 2>/dev/null &
  pid=$!
  set +m
  while [ ! -e "$marker" ] && [ "$tries" -lt 500 ]; do
    sleep 0.02
    tries=$((tries + 1))
  done
  [ -e "$marker" ] || fail "fast-forward never started"
  kill -TERM "-$pid" 2>/dev/null || fail "could not signal the fleet-sync process group"
  wait "$pid" || rc=$?

  [ "$rc" -eq 143 ] || fail "expected fleet-sync to honor the deferred TERM (exit 143), got $rc"
  assert_contains "$(cat "$out")" "ffkill: synced" "the started fast-forward is reported"
  [ "$(head_sha "$clone")" = "$(git -C "$clone" rev-parse origin/main)" ] \
    || fail "fast-forward did not complete after the group TERM"
  [ -z "$(git -C "$clone" status --porcelain)" ] || fail "clone left dirty after the group TERM"
  pass "a group TERM during a started fast-forward lets it finish and leaves the clone consistent"
}

# build_interrupted_ff <home> <name>: a clone whose working tree was left part way
# through `git merge --ff-only` to origin/main: ORIG_HEAD written, HEAD and index
# still old, one file deleted, one changed and one new file written, and one new
# file only partly written. Echoes the clone path; the target is origin/main.
build_interrupted_ff() {
  local home=$1 name=$2 work clone target
  clone=$(build_pair "$home" "$name")
  work="$home/work-$name"
  commit_file "$work" old.txt old "add old"
  git -C "$work" push -q origin main
  git -C "$clone" pull -q --ff-only
  printf 'v1\n' > "$work/file.txt"
  printf 'aaa\n' > "$work/a.txt"
  printf 'bbbbbbbbbb\n' > "$work/b.txt"
  git -C "$work" rm -q old.txt
  git -C "$work" add file.txt a.txt b.txt
  git -C "$work" commit -qm C2
  git -C "$work" push -q origin main
  git -C "$clone" fetch -q origin
  target=$(git -C "$clone" rev-parse origin/main)
  git -C "$clone" update-ref ORIG_HEAD HEAD
  rm "$clone/old.txt"
  git -C "$clone" show "$target:a.txt" > "$clone/a.txt"
  printf 'bbb' > "$clone/b.txt"
  git -C "$clone" show "$target:file.txt" > "$clone/file.txt"
  printf '%s\n' "$clone"
}

test_interrupted_fast_forward_is_reported_with_recovery() {
  local home clone out target before cmd
  home=$(new_home)
  clone=$(build_interrupted_ff "$home" iff)
  target=$(git -C "$clone" rev-parse origin/main)
  before=$(head_sha "$clone")
  # Origin moves on after the interruption; the report must still name the
  # commit the interrupted run was moving to.
  advance_origin "$home" iff C3

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "iff: STUCK: interrupted fast-forward on main" "interrupted fast-forward is named"
  assert_contains "$out" "reset --hard $target" "report gives the recovery command for the interrupted target"
  assert_contains "$out" "2 commits behind origin/main" "report stays quantified"
  assert_not_contains "$out" "uncommitted changes" "interrupted fast-forward is not reported as ordinary dirty work"
  [ "$(head_sha "$clone")" = "$before" ] || fail "interrupted clone HEAD was moved"
  [ "$(cat "$clone/b.txt")" = bbb ] || fail "partly written file was touched"

  cmd=${out##*finish it with: }
  eval "$cmd" >/dev/null
  [ "$(head_sha "$clone")" = "$target" ] || fail "recovery command did not land on the interrupted target"
  [ -z "$(git -C "$clone" status --porcelain)" ] || fail "recovery command left the clone dirty"
  pass "interrupted fast-forward is reported with its recovery command and left untouched"
}

test_interrupted_fast_forward_with_crlf_checkout_is_reported() {
  local home clone work out target
  home=$(new_home)
  clone=$(build_pair "$home" iffcrlf)
  work="$home/work-iffcrlf"
  printf '* text eol=crlf\n' > "$clone/.git/info/attributes"
  printf 'one\ntwo\nthree\n' > "$work/b.txt"
  git -C "$work" add b.txt
  git -C "$work" commit -qm C2
  git -C "$work" push -q origin main
  git -C "$clone" fetch -q origin
  target=$(git -C "$clone" rev-parse origin/main)
  git -C "$clone" update-ref ORIG_HEAD HEAD
  # Cut off mid-file after a CRLF line ending, as git writes it in checkout form.
  printf 'one\r\ntwo\r\n' > "$clone/b.txt"

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "iffcrlf: STUCK: interrupted fast-forward on main" "a CRLF partial write is named an interrupted fast-forward"
  assert_contains "$out" "reset --hard $target" "CRLF report gives the recovery command"
  pass "an interrupted fast-forward under CRLF checkout rules is reported with its recovery command"
}

test_interrupted_fast_forward_with_real_edit_stays_dirty() {
  local home clone out
  home=$(new_home)
  clone=$(build_interrupted_ff "$home" iffedit)
  printf 'hand edit\n' >> "$clone/a.txt"

  out=$(run_sync "$home" "$clone")

  assert_contains "$out" "iffedit: STUCK: on branch main with uncommitted changes" "a real edit keeps the ordinary dirty report"
  assert_not_contains "$out" "interrupted fast-forward" "a real edit is never offered the reset recovery"
  grep -q "hand edit" "$clone/a.txt" || fail "hand edit was discarded"
  pass "an interrupted-looking tree with a real edit is still reported as dirty work"
}

# --- packed-refs.lock guard tests -------------------------------------------

test_orphaned_stale_packed_refs_lock_recovers() {
  local home fakebin clone out err
  home=$(new_home)
  fakebin="$home/fb-lockstale"; rm -rf "$fakebin"; mkdir -p "$fakebin"
  clone=$(build_packed_prunable "$home" lockstale)
  plant_packed_refs_lock "$clone"
  lsof_no_holder "$fakebin"           # provably no live holder
  out="$home/out-lockstale"; err="$home/err-lockstale"

  set +e
  FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRIES=2 \
  FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS=0 \
  FM_FLEET_SYNC_PACKED_REFS_LOCK_AGE_SECS=0 \
    run_sync_guarded "$home" "$fakebin" "$out" "$err" lockstale
  set -e

  assert_grep "removed provably-stale packed-refs lock" "$err" \
    "stale lock: guard did not force-remove the provably-stale lock"
  assert_grep "fetch succeeded after stale packed-refs lock cleanup" "$err" \
    "stale lock: fetch did not succeed after cleanup"
  assert_contains "$(cat "$out")" "lockstale: synced" "stale lock: clone did not sync after recovery"
  assert_grep "recovered: removed a stale packed-refs lock" "$out" \
    "stale lock: recovery summary not emitted on stdout (bootstrap relays stdout, discards stderr)"
  assert_absent "$clone/.git/packed-refs.lock" "stale lock: lock should be gone after removal"
  [ "$(git -C "$clone" rev-parse HEAD)" = "$(git -C "$clone" rev-parse origin/main)" ] \
    || fail "stale lock: clone HEAD not at origin/main after recovery"
  pass "orphaned provably-stale packed-refs.lock is cleared and the clone syncs"
}

test_live_packed_refs_lock_is_never_removed() {
  local home fakebin clone out err before
  home=$(new_home)
  fakebin="$home/fb-locklive"; rm -rf "$fakebin"; mkdir -p "$fakebin"
  clone=$(build_packed_prunable "$home" locklive)
  plant_packed_refs_lock "$clone"
  lsof_live_holder "$fakebin"         # a live process holds the lock/.git open
  before=$(head_sha "$clone")
  out="$home/out-locklive"; err="$home/err-locklive"

  set +e
  FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRIES=2 \
  FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS=0 \
  FM_FLEET_SYNC_PACKED_REFS_LOCK_AGE_SECS=0 \
    run_sync_guarded "$home" "$fakebin" "$out" "$err" locklive
  set -e

  assert_grep "is not provably stale" "$err" "live lock: guard did not explain the refusal"
  assert_no_grep "removed provably-stale packed-refs lock" "$err" \
    "live lock: guard force-removed a live lock"
  assert_contains "$(cat "$out")" "locklive: skipped: fetch failed" "live lock: fleet-sync did not skip"
  assert_present "$clone/.git/packed-refs.lock" "live lock: lock must never be removed"
  [ "$(head_sha "$clone")" = "$before" ] || fail "live lock: clone was advanced despite the refusal"
  pass "a live packed-refs.lock is never removed and the sync fails loudly"
}

test_live_git_cwd_in_clone_dir_blocks_removal() {
  local home fakebin clone out err before
  home=$(new_home)
  fakebin="$home/fb-lockcwd"; rm -rf "$fakebin"; mkdir -p "$fakebin"
  clone=$(build_packed_prunable "$home" lockcwd)
  plant_packed_refs_lock "$clone"
  # Nobody holds the lock file, but a live process holds the clone worktree as its
  # cwd - the narrow race where git closed packed-refs.lock but has not yet exited.
  lsof_holds_only_live_dir "$fakebin"
  before=$(head_sha "$clone")
  out="$home/out-lockcwd"; err="$home/err-lockcwd"

  set +e
  FLEET_TEST_LIVE_DIR="$clone" \
  FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRIES=2 \
  FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS=0 \
  FM_FLEET_SYNC_PACKED_REFS_LOCK_AGE_SECS=0 \
    run_sync_guarded "$home" "$fakebin" "$out" "$err" lockcwd
  set -e

  assert_grep "is not provably stale" "$err" "clone-cwd holder: guard did not refuse"
  assert_no_grep "removed provably-stale packed-refs lock" "$err" \
    "clone-cwd holder: guard removed a lock while a live process held the clone dir"
  assert_present "$clone/.git/packed-refs.lock" "clone-cwd holder: lock must not be removed"
  [ "$(head_sha "$clone")" = "$before" ] || fail "clone-cwd holder: clone was advanced despite the refusal"
  pass "a live process holding the clone worktree dir blocks lock removal (clone-dir liveness)"
}

test_transient_packed_refs_lock_self_clears() {
  local home fakebin clone out err counter
  home=$(new_home)
  fakebin="$home/fb-locktrans"; rm -rf "$fakebin"; mkdir -p "$fakebin"
  clone=$(build_packed_prunable "$home" locktrans)
  plant_packed_refs_lock "$clone"
  git_transient_packed_refs_lock "$fakebin"   # fail once + drop lock, then real git
  counter="$home/git-fetch-count"; : > "$counter"
  out="$home/out-locktrans"; err="$home/err-locktrans"

  set +e
  GIT_FETCH_COUNTER="$counter" \
  FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRIES=3 \
  FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS=0 \
    run_sync_guarded "$home" "$fakebin" "$out" "$err" locktrans
  set -e

  assert_grep "cleared on its own" "$err" "transient lock: guard did not report the self-clear"
  assert_no_grep "removed provably-stale packed-refs lock" "$err" \
    "transient lock: guard force-removed a lock that only needed patience"
  assert_contains "$(cat "$out")" "locktrans: synced" "transient lock: clone did not sync after self-clear"
  assert_grep "recovered: packed-refs lock cleared on its own" "$out" \
    "transient lock: recovery summary not emitted on stdout"
  assert_absent "$clone/.git/packed-refs.lock" "transient lock: lock should be gone after self-clear"
  pass "a transient packed-refs.lock that self-clears is retried without a force-remove"
}

test_non_clone_dir_never_syncs_the_enclosing_repo() {
  local home before out after
  home=$(build_enclosing_home nonclone)
  # A worktree container, not a clone: the repo is one level BELOW it.
  mkdir -p "$home/projects/not-a-clone/wt"
  before=$(head_sha "$home")

  out=$(run_sync "$home")
  after=$(head_sha "$home")

  assert_contains "$out" "not-a-clone: skipped: not a clone root" \
    "a non-repo directory under projects/ must be skipped by name"
  assert_not_contains "$out" "not-a-clone: synced" \
    "a non-repo directory must never be reported as a synced project"
  [ "$before" = "$after" ] || \
    fail "fleet-sync fast-forwarded the enclosing repo ($before -> $after) under a project's label"
  pass "a non-repo directory under projects/ never fast-forwards the enclosing repo"
}

test_non_clone_dir_named_directly_never_syncs_the_enclosing_repo() {
  local home before out after
  home=$(build_enclosing_home nonclonedirect)
  mkdir -p "$home/projects/not-a-clone"
  before=$(head_sha "$home")

  out=$(run_sync "$home" not-a-clone)
  after=$(head_sha "$home")

  assert_contains "$out" "not-a-clone: skipped: not a clone root" \
    "the single-project form must apply the same clone-root guard"
  [ "$before" = "$after" ] || \
    fail "the single-project form fast-forwarded the enclosing repo ($before -> $after)"
  pass "the single-project form also refuses a directory that is not its own clone root"
}

test_broken_clone_is_stuck_not_skipped() {
  local home clone out
  home=$(new_home)
  clone=$(build_pair "$home" bare)
  advance_origin "$home" bare C1
  # A stray core.bare=true leaves .git in place while git sees no work tree.
  git -C "$clone" config core.bare true

  out=$(run_sync "$home")

  assert_contains "$out" "bare: STUCK: has .git but git sees no work tree (core.bare=true, core.worktree=unset) - needs attention" \
    "a clone whose .git yields no work tree must be reported STUCK with its core settings"
  assert_not_contains "$out" "bare: skipped: not a git repo" \
    "a broken clone must not be reported as a benign skip"
  [ "$(git --git-dir="$clone/.git" config --get core.bare)" = true ] \
    || fail "the sync changed the broken clone's config instead of only reporting it"

  rm -rf "$clone"
  mkdir -p "$clone"
  out=$(run_sync "$home" bare)
  assert_contains "$out" "bare: skipped: not a git repo" \
    "a directory with no .git at all stays a benign skip"
  pass "a clone with .git but no work tree is STUCK, while a plain directory is still skipped"
}

test_symlinked_clone_still_syncs() {
  local home clone out
  home=$(new_home)
  clone=$(build_pair "$home" sigma)
  advance_origin "$home" sigma C1
  # A symlinked clone dir is a real clone root and must not be mistaken for a
  # directory nested in someone else's repo.
  mv "$clone" "$home/real-sigma"
  ln -s "$home/real-sigma" "$clone"

  out=$(run_sync "$home")

  assert_contains "$out" "sigma: synced" "a symlinked clone must still fast-forward"
  pass "the clone-root guard accepts a symlinked clone directory"
}

test_clone_root_named_by_another_spelling_still_syncs() {
  local home clone fakebin alias out
  home=$(new_home)
  clone=$(build_pair "$home" tau)
  advance_origin "$home" tau C1
  fakebin="$home/fb-rootalias"; rm -rf "$fakebin"; mkdir -p "$fakebin"
  # git reports the clone's own root through an alias that is the same directory
  # but a different string, as it does on a case-insensitive volume when the home
  # was recorded with other casing. A symlink stands in for the case difference so
  # the test also holds on a case-sensitive filesystem.
  alias="$home/root-alias"
  ln -s "$clone" "$alias"
  cat > "$fakebin/git" <<'SH'
#!/usr/bin/env bash
real=${REAL_GIT_FOR_TEST:?}
case " $* " in
  *" rev-parse --show-toplevel "*) printf '%s\n' "${ROOT_ALIAS_FOR_TEST:?}"; exit 0 ;;
esac
exec "$real" "$@"
SH
  chmod +x "$fakebin/git"
  out="$home/out"; err="$home/err"

  ROOT_ALIAS_FOR_TEST="$alias" run_sync_guarded "$home" "$fakebin" "$out" "$err" tau || true

  assert_contains "$(cat "$out")" "tau: synced" \
    "a clone root that git names with another spelling must still fast-forward"
  assert_not_contains "$(cat "$out")" "not a clone root" \
    "the guard must compare the directory itself, not the spelling of its path"
  pass "the clone-root guard accepts a root named by a different spelling of the same directory"
}

test_non_signature_fetch_failure_is_not_retried() {
  local home fakebin clone out err
  home=$(new_home)
  fakebin="$home/fb-locknonsig"; rm -rf "$fakebin"; mkdir -p "$fakebin"
  clone=$(build_pair "$home" locknonsig)
  advance_origin "$home" locknonsig C1
  git -C "$clone" remote set-url origin "file://$home/remotes/does-not-exist.git"
  out="$home/out-locknonsig"; err="$home/err-locknonsig"

  set +e
  FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRIES=3 \
  FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS=0 \
    run_sync_guarded "$home" "$fakebin" "$out" "$err" locknonsig
  set -e

  assert_contains "$(cat "$out")" "locknonsig: skipped: fetch failed" "non-signature: fleet-sync did not report the fetch failure"
  assert_no_grep "waiting" "$err" "non-signature: a non-lock failure was wrongly retried"
  assert_no_grep "packed-refs lock" "$err" "non-signature: a non-lock failure entered the lock guard"
  pass "a non-packed-refs.lock fetch failure keeps today's behavior (no retry)"
}

# --- live checkouts ---------------------------------------------------------

# build_live <home> <name>: a clone of a fresh origin that lives at <home>/live/<name>
# rather than under projects/. Echoes the checkout path.
build_live() {
  local home=$1 name=$2 clone
  clone=$(build_pair "$home" "$name")
  mkdir -p "$home/live"
  mv "$clone" "$home/live/$name"
  printf '%s\n' "$home/live/$name"
}

# live_config <home> <line>...: write config/live-checkouts.
live_config() {
  local home=$1
  shift
  mkdir -p "$home/config"
  printf '%s\n' "$@" > "$home/config/live-checkouts"
}

# runs_of <file>: how many times a counting post-update command ran.
runs_of() { if [ -f "$1" ]; then wc -l < "$1" | tr -d ' '; else echo 0; fi; }

# A gone upstream alone never licenses a delete: only a branch whose commits
# provably landed on origin/main (an ancestor, or a squash whose content is
# there) is pruned, and a linked-worktree branch is kept even when landed.
test_prune_requires_landed_proof() {
  local home clone work fakebin out err b
  home=$(new_home)
  clone=$(build_pair "$home" prune)
  work="$home/work-prune"
  fakebin="$home/fb-prune"; mkdir -p "$fakebin"
  out="$home/out-prune"; err="$home/err-prune"

  git -C "$work" checkout -q -b unmerged main
  commit_file "$work" unmerged.txt u "unique unmerged work"
  git -C "$work" checkout -q -b squashed main
  commit_file "$work" squashed.txt s "squash-merged work"
  git -C "$work" checkout -q -b merged main
  commit_file "$work" merged.txt m "ancestor-merged work"
  git -C "$work" checkout -q -b wt-landed main
  git -C "$work" checkout -q main
  git -C "$work" push -q origin unmerged squashed merged wt-landed
  git -C "$work" merge -q --ff-only merged
  git -C "$work" merge -q --squash squashed >/dev/null 2>&1
  git -C "$work" commit -qm "squash of squashed"
  git -C "$work" push -q origin main

  git -C "$clone" fetch -q origin
  for b in unmerged squashed merged wt-landed; do
    git -C "$clone" branch -q --track "$b" "origin/$b"
  done
  git -C "$clone" checkout -q -b primary-only
  commit_file "$clone" primary.txt p "work made in the primary checkout"
  git -C "$clone" push -q -u origin primary-only
  git -C "$clone" checkout -q main
  git -C "$clone" worktree add -q "$home/wt-landed" wt-landed
  git -C "$work" push -q origin --delete unmerged squashed merged wt-landed primary-only

  run_sync_guarded "$home" "$fakebin" "$out" "$err" prune
  for b in unmerged primary-only wt-landed; do
    git -C "$clone" show-ref --verify --quiet "refs/heads/$b" \
      || fail "prune: deleted $b, which has no proof its commits landed or still has a worktree"
  done
  for b in squashed merged; do
    if git -C "$clone" show-ref --verify --quiet "refs/heads/$b"; then
      fail "prune: kept $b although its commits provably landed on origin/main"
    fi
    assert_grep "prune: pruned $b" "$out" "prune: the landed $b prune was not reported"
  done
  assert_grep "kept unmerged: its upstream is gone" "$err" "prune: the kept unmerged branch was not named"
  assert_grep "kept primary-only: its upstream is gone" "$err" "prune: the kept primary-checkout branch was not named"
  pass "prune deletes only gone-upstream branches proven landed and never a worktree's branch"
}

test_live_checkout_fast_forwards_and_runs_post_update_once() {
  local home live out log
  home=$(new_home)
  live=$(build_live "$home" svc)
  log="$home/svc-deploys"
  advance_origin "$home" svc C1
  live_config "$home" "# comment" "" "svc $live echo deployed >> '$log'"

  out=$(run_sync "$home" svc)
  assert_contains "$out" "svc live $live: synced" "a behind live checkout fast-forwards"
  assert_contains "$out" "svc live $live: post-update command ran" "the post-update command ran after the fast-forward"
  assert_equals "$(head_sha "$live")" "$(git -C "$home/work-svc" rev-parse HEAD)" "live checkout is at origin"
  assert_equals "$(runs_of "$log")" 1 "post-update ran once"

  out=$(run_sync "$home" svc)
  assert_contains "$out" "svc live $live: already current" "a second sync finds it current"
  assert_equals "$(runs_of "$log")" 1 "post-update does not rerun for the same HEAD"
  pass "a live checkout fast-forwards and its post-update command runs once per new HEAD"
}

test_expected_commit_ends_with_live_checks() {
  local home live stale out want before
  home=$(new_home)
  live=$(build_live "$home" expect)
  # A second live checkout of the same project, dirty, so the sync leaves it.
  stale="$home/live/expect-stale"
  git clone -q "$(git -C "$live" remote get-url origin)" "$stale"
  printf 'local edit\n' >> "$stale/file.txt"
  before=$(head_sha "$stale")
  advance_origin "$home" expect C1
  mkdir -p "$live/sub"
  live_config "$home" "expect $live printf '%s' \"\${FM_FLEET_SYNC_EXPECT-unset}\" > '$home/seen'" \
    "expect $stale" "expect $live/sub" "other $live"

  out=$(run_sync "$home" expect)
  assert_not_contains "$out" "live check:" "a sync with no expected commit checks nothing"
  rm -f "$home/seen"; advance_origin "$home" expect C2
  want=$(git -C "$home/work-expect" rev-parse HEAD)
  out=$(FM_FLEET_SYNC_EXPECT=$want run_sync "$home" expect)
  assert_equals "$(printf '%s\n' "$out" | tail -n 3)" "live check: expect live $live: holds $want
live check: expect live $stale: NOT LIVE: HEAD $before does not contain $want
live check: expect live $live/sub: NOT LIVE: not the root of a clone" "each live checkout of the project is checked last"
  assert_equals "$(cat "$home/seen")" unset "the post-update command does not inherit the expected commit"

  out=$(FM_FLEET_SYNC_EXPECT=abc run_sync "$home" expect)
  assert_contains "$out" "live check: expect live $live: NOT LIVE: FM_FLEET_SYNC_EXPECT is not a full commit" "a short commit proves nothing"
  # Rows are split as the sync splits them, a CRLF ending included.
  printf '  expect\t%s\r\n' "$live" > "$home/config/live-checkouts"
  out=$(FM_FLEET_SYNC_EXPECT=$want run_sync "$home" expect)
  assert_contains "$out" "live check: expect live $live: holds $want" "a CRLF row checks the path the sync used"
  # fm-capture-land.sh reads the settle form's lines as outcomes.
  out=$(FM_FLEET_SYNC_EXPECT=$want run_sync "$home" --settle-capture expect)
  assert_contains "$out" "expect live $live: " "the settle form still syncs the checkout"
  assert_not_contains "$out" "live check:" "the settle form adds no live check"
  live_config "$home" "other $live"
  out=$(FM_FLEET_SYNC_EXPECT=$want run_sync "$home" expect)
  assert_contains "$out" "live check: expect: no live checkout is configured" "a project with no live checkout is not called live"
  pass "a sync given the expected commit ends by saying whether each live checkout holds it"
}

test_live_checkout_first_sighting_records_without_running() {
  local home live out log
  home=$(new_home)
  live=$(build_live "$home" seed)
  log="$home/seed-deploys"
  live_config "$home" "seed $live echo deployed >> '$log'"

  out=$(run_sync "$home" seed)
  assert_contains "$out" "seed live $live: already current" "current checkout reported"
  assert_equals "$(runs_of "$log")" 0 "a first sighting that moved nothing does not run the command"

  advance_origin "$home" seed C1
  out=$(run_sync "$home" seed)
  assert_contains "$out" "seed live $live: post-update command ran" "the next new HEAD runs it"
  assert_equals "$(runs_of "$log")" 1 "post-update ran once after the advance"
  pass "a first sighting records the current HEAD and runs the command only for a later one"
}

test_live_checkout_failed_post_update_is_retried() {
  local home live out flag log
  home=$(new_home)
  live=$(build_live "$home" flaky)
  flag="$home/flaky-ok"
  log="$home/flaky-deploys"
  advance_origin "$home" flaky C1
  live_config "$home" "flaky $live test -e '$flag' && echo deployed >> '$log'"

  out=$(run_sync "$home" flaky)
  assert_contains "$out" "flaky live $live: STUCK: post-update command failed (exit 1)" "a failed command is loud"

  : > "$flag"
  out=$(run_sync "$home" flaky)
  assert_contains "$out" "flaky live $live: already current" "the checkout itself stays current"
  assert_contains "$out" "flaky live $live: post-update command ran" "the next sync retries the command"
  assert_equals "$(runs_of "$log")" 1 "the retry succeeded once"
  pass "a failed post-update command is reported STUCK and retried on the next sync"
}

test_dirty_live_checkout_is_stuck_untouched() {
  local home live out before log
  home=$(new_home)
  live=$(build_live "$home" dirtylive)
  log="$home/dirtylive-deploys"
  advance_origin "$home" dirtylive C1
  printf 'local edit\n' >> "$live/file.txt"
  before=$(head_sha "$live")
  live_config "$home" "dirtylive $live echo deployed >> '$log'"

  out=$(run_sync "$home" dirtylive)
  assert_contains "$out" "dirtylive live $live: STUCK: on branch main with uncommitted changes" "dirty live checkout is STUCK"
  assert_equals "$(head_sha "$live")" "$before" "dirty live checkout HEAD untouched"
  assert_contains "$(cat "$live/file.txt")" "local edit" "local edit preserved"
  assert_equals "$(runs_of "$log")" 0 "no post-update for a stuck checkout"
  pass "a dirty live checkout is reported STUCK and left untouched"
}

test_held_lock_defers_live_checkout() {
  local home live out before lock
  home=$(new_home)
  live=$(build_live "$home" runner)
  lock="$home/runner.lock"
  advance_origin "$home" runner C1
  mkdir "$lock"
  before=$(head_sha "$live")
  live_config "$home" "runner $live lock=$lock"

  out=$(run_sync "$home")
  assert_contains "$out" "runner live $live: skipped: busy: $lock is held" "whole-fleet form defers a held lock without waiting"
  assert_equals "$(head_sha "$live")" "$before" "held lock leaves the checkout untouched"

  out=$(FM_LIVE_CHECKOUT_LOCK_WAIT_SECS=0 run_sync "$home" runner)
  assert_contains "$out" "skipped: busy" "single-project form defers once its wait is spent"

  ( sleep 1; rmdir "$lock" ) &
  out=$(FM_LIVE_CHECKOUT_LOCK_WAIT_SECS=20 FM_LIVE_CHECKOUT_LOCK_POLL_SECS=1 run_sync "$home" runner)
  wait
  assert_contains "$out" "runner live $live: synced" "single-project form syncs once the lock clears"
  pass "a held lock= path defers the live checkout until it clears"
}

test_firstmate_home_live_checkout_is_refused() {
  local home before out
  home=$(build_enclosing_home livehome)
  before=$(head_sha "$home")
  live_config "$home" "fm $home"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-fleet-sync.sh" fm 2>/dev/null)
  assert_contains "$out" "fm live $home: skipped: this is the firstmate home" "the firstmate home is refused"
  assert_equals "$(head_sha "$home")" "$before" "the firstmate home was not fast-forwarded"
  pass "a live-checkouts entry naming the firstmate home is refused"
}

test_live_checkouts_scoped_by_project_and_tilde() {
  local home a b out
  home=$(new_home)
  a=$(build_live "$home" lc-alpha)
  b=$(build_live "$home" lc-beta)
  advance_origin "$home" lc-alpha C1
  advance_origin "$home" lc-beta C1
  live_config "$home" "lc-alpha ~/live/lc-alpha" "lc-beta $b"

  out=$(HOME="$home" run_sync "$home" lc-alpha)
  assert_contains "$out" "lc-alpha live ~/live/lc-alpha: synced" "the named project's entry syncs with ~/ expanded"
  assert_not_contains "$out" "lc-beta live" "another project's entry is not touched by the single-project form"
  assert_not_equals "$(head_sha "$b")" "$(git -C "$home/work-lc-beta" rev-parse HEAD)" "beta still behind"

  out=$(HOME="$home" run_sync "$home")
  assert_contains "$out" "lc-beta live $b: synced" "the whole-fleet form syncs every entry"
  : "$a"
  pass "the single-project form syncs only its own entries, and ~/ expands to HOME"
}

# build_capture_live <home> <name>: a live checkout whose origin also holds
# skills/a.md, plus <home>/capture-<name>.sh, a capture command that appends its
# working directory and process group to <home>/captures-<name> and then waits
# while <home>/capture-hold-<name> exists. Its --settle keeps the real capture
# commands' contract instead: it appends to <home>/settles-<name>, restores each
# edited path under skills/ whose text origin/main already holds, and prints
# "settled <path>" for it. Echoes the checkout path.
build_capture_live() {
  local home=$1 name=$2 live
  live=$(build_live "$home" "$name")
  mkdir -p "$home/work-$name/skills"
  commit_file "$home/work-$name" skills/a.md v0 skills
  git -C "$home/work-$name" push -q origin main
  git -C "$live" pull -q --ff-only
  cat > "$home/capture-$name.sh" <<SCRIPT
#!/usr/bin/env bash
if [ "\${1:-}" = --settle ]; then
  echo settle >> '$home/settles-$name'
  git diff --name-only HEAD -- skills/ | while IFS= read -r p; do
    [ "\$(git hash-object -- "\$p")" = "\$(git rev-parse --verify --quiet "origin/main:\$p")" ] || continue
    git checkout -q HEAD -- "\$p" && echo "settled \$p"
  done
  exit 0
fi
printf '%s %s\n' "\$(pwd -P)" "\$(ps -o pgid= -p \$\$ | tr -d ' ')" >> '$home/captures-$name'
while [ -e '$home/capture-hold-$name' ]; do sleep 0.1; done
SCRIPT
  chmod +x "$home/capture-$name.sh"
  printf '%s\n' "$live"
}

# wait_capture_done <sync-output>: wait for the capture that output started to
# record its exit beside the log it names.
wait_capture_done() {
  local log status i=0
  log=${1##*(log }
  log=${log%%)*}
  status="${log%.log}.status"
  while [ ! -f "$status" ]; do
    i=$((i + 1))
    [ "$i" -lt 200 ] || fail "the capture never recorded its exit in $status"
    sleep 0.1
  done
}

test_capture_starts_once_per_edit_state() {
  local home live out before cmd
  home=$(new_home)
  live=$(build_capture_live "$home" skilled)
  cmd="$home/capture-skilled.sh"
  advance_origin "$home" skilled C1
  printf 'live edit\n' >> "$live/skills/a.md"
  printf 'new skill\n' > "$live/skills/b.md"
  before=$(head_sha "$live")
  live_config "$home" "skilled $live capture=skills/:$cmd"

  out=$(run_sync "$home" skilled)
  assert_contains "$out" "skilled live $live: capturing: 2 uncommitted path(s) under skills/ only; started $cmd" \
    "edits only under skills/ start the capture"
  assert_not_contains "$out" "STUCK" "a started capture is not reported STUCK"
  wait_capture_done "$out"
  assert_equals 1 "$(runs_of "$home/captures-skilled")" "the capture ran once"
  assert_equals "$(cd "$live" && pwd -P)" "$(cut -d' ' -f1 "$home/captures-skilled")" "the capture ran from the checkout"
  assert_not_equals "$(ps -o pgid= -p $$ | tr -d ' ')" "$(cut -d' ' -f2 "$home/captures-skilled")" \
    "the capture runs in its own process group"
  assert_equals "$before" "$(head_sha "$live")" "the checkout HEAD is untouched"
  assert_contains "$(cat "$live/skills/a.md")" "live edit" "the live edit is preserved"

  out=$(run_sync "$home" skilled)
  assert_contains "$out" "skilled live $live: STUCK: on branch main with uncommitted changes" \
    "an unchanged state that the capture did not clear is STUCK again"
  assert_contains "$out" "; capture already ran for these edits (exit 0" "the STUCK line says the capture ran"
  assert_equals 1 "$(runs_of "$home/captures-skilled")" "an unchanged state does not start a second capture"

  printf 'another edit\n' >> "$live/skills/b.md"
  out=$(run_sync "$home" skilled)
  assert_contains "$out" "started $cmd" "a changed edit state starts the capture again"
  wait_capture_done "$out"
  assert_equals 2 "$(runs_of "$home/captures-skilled")" "the changed state captured once more"
  pass "a live checkout held only by edits under its capture dir starts the capture once per edit state"
}

test_capture_still_running_is_not_restarted() {
  local home live out cmd before
  home=$(new_home)
  live=$(build_capture_live "$home" busyskill)
  cmd="$home/capture-busyskill.sh"
  printf 'live edit\n' >> "$live/skills/a.md"
  : > "$home/capture-hold-busyskill"
  live_config "$home" "busyskill $live capture=skills:$cmd"

  out=$(run_sync "$home" busyskill)
  assert_contains "$out" "capturing: 1 uncommitted path(s) under skills/ only; started" "a capture dir without its slash still matches"
  before=$(head_sha "$live")
  advance_origin "$home" busyskill C1
  out=$(run_sync "$home" busyskill)
  assert_contains "$out" "busyskill live $live: skipped: busy: $cmd is still running" "a running capture defers the checkout"
  assert_equals "$before" "$(head_sha "$live")" "nothing moves the checkout under a running capture"
  rm -f "$home/capture-hold-busyskill"
  wait_capture_done "$out"
  assert_equals 1 "$(runs_of "$home/captures-busyskill")" "the running capture was not started twice"
  pass "a capture still running defers the checkout and is not started again"
}

test_failed_capture_surfaces_when_edits_change() {
  local home live out
  home=$(new_home)
  live=$(build_capture_live "$home" failskill)
  printf '#!/usr/bin/env bash\necho captured >> %s\nexit 1\n' "'$home/captures-failskill'" > "$home/fail-capture.sh"
  chmod +x "$home/fail-capture.sh"
  cp "$home/fail-capture.sh" "$home/work-failskill/fail-capture.sh"
  git -C "$home/work-failskill" add fail-capture.sh
  git -C "$home/work-failskill" commit -qm "capture script"
  git -C "$home/work-failskill" push -q origin main
  git -C "$live" pull -q --ff-only
  printf 'live edit\n' >> "$live/skills/a.md"
  live_config "$home" "failskill $live capture=skills/:fail-capture.sh"

  out=$(run_sync "$home" failskill)
  assert_contains "$out" "started ./fail-capture.sh" "a command without a slash runs from the checkout"
  wait_capture_done "$out"
  assert_equals 1 "$(runs_of "$home/captures-failskill")" "the capture ran from the checkout"

  out=$(run_sync "$home" failskill)
  assert_contains "$out" "failskill live $live: STUCK: on branch main with uncommitted changes, 0 commits behind" \
    "a failed capture surfaces even on a current checkout"
  assert_contains "$out" "; capture already ran for these edits (exit 1" "the STUCK line names the failed run"

  printf 'more\n' >> "$live/skills/a.md"
  out=$(run_sync "$home" failskill)
  assert_contains "$out" "failskill live $live: STUCK: on branch main with uncommitted changes" "a failed capture surfaces"
  assert_contains "$out" "; the last capture failed (exit 1), so ./fail-capture.sh started again" "the STUCK line names the failure"
  wait_capture_done "$out"
  assert_equals 2 "$(runs_of "$home/captures-failskill")" "the new edit state captured again"
  pass "a failed capture surfaces as STUCK, on a current checkout too, while the edits keep changing"
}

test_current_capture_edits_pend_without_a_wake() {
  local home live cmd log pending
  home=$(isolated_home)
  live=$(build_capture_live "$home" nova)
  cmd="$home/capture-nova.sh"
  printf 'live edit\n' >> "$live/skills/a.md"
  live_config "$home" "nova $live capture=skills/:$cmd"
  log="$home/state/.fleet-sync-scheduled.log"
  pending="$home/state/fleet-sync-stuck"

  run_scheduled "$home"
  assert_contains "$(cat "$log")" "nova live $live: capturing: 1 uncommitted path(s) under skills/ only" "the edits start a capture"
  wait_capture_done "$(cat "$log")"
  run_scheduled "$home"
  assert_contains "$(cat "$log")" \
    "nova live $live: live edits pending capture: 1 uncommitted path(s) under skills/ only, 0 commits behind origin/main" \
    "current edits under the capture dir read as pending capture"
  assert_not_contains "$(cat "$log")" "STUCK" "nothing blocks a fast-forward"
  [ ! -e "$pending" ] || fail "edits pending capture on a current checkout must not wake firstmate: $(cat "$pending")"

  advance_origin "$home" nova C1
  run_scheduled "$home"
  wait_capture_done "$(cat "$log")"
  run_scheduled "$home"
  assert_contains "$(cat "$pending" 2>/dev/null)" "nova live $live: STUCK: on branch main with uncommitted changes, 1 commits behind origin/main" \
    "edits that block a fast-forward wake firstmate"

  rm -f "$pending"
  git -C "$live" stash -q
  git -C "$live" pull -q --ff-only
  commit_file "$live" local.txt ahead "local unique work"
  git -C "$live" stash pop -q
  run_scheduled "$home"
  wait_capture_done "$(cat "$log")"
  run_scheduled "$home"
  assert_contains "$(cat "$pending" 2>/dev/null)" "nova live $live: STUCK:" "a checkout ahead of origin is not merely pending capture"
  assert_contains "$(cat "$live/skills/a.md")" "live edit" "the live edit is preserved"
  pass "edits under the capture dir on a current checkout pend capture without a wake, and STUCK only when a fast-forward is blocked"
}

test_open_capture_pr_pends_instead_of_stuck() {
  local home live cmd log pending fakebin pr
  home=$(isolated_home)
  live=$(build_capture_live "$home" nova)
  cmd="$home/capture-nova.sh"
  pr="https://github.com/example/nova/pull/7"
  printf "echo 'skill capture: 1 path(s) in %s'\n" "$pr" >> "$cmd"
  fakebin="$home/fb-gh"; mkdir -p "$fakebin"
  cat > "$fakebin/gh" <<SH
#!/usr/bin/env bash
[ "\$*" = "pr view $pr --json state --jq .state" ] || exit 1
[ "\$(cat '$home/gh-state')" != FAIL ] || exit 1
cat '$home/gh-state'
SH
  chmod +x "$fakebin/gh"
  echo OPEN > "$home/gh-state"
  advance_origin "$home" nova C1
  printf 'live edit\n' >> "$live/skills/a.md"
  live_config "$home" "nova $live capture=skills/:$cmd"
  log="$home/state/.fleet-sync-scheduled.log"
  pending="$home/state/fleet-sync-stuck"

  PATH="$fakebin:$PATH" run_scheduled "$home"
  wait_capture_done "$(cat "$log")"
  PATH="$fakebin:$PATH" run_scheduled "$home"
  assert_contains "$(cat "$log")" \
    "nova live $live: capture-pending $pr: 1 uncommitted path(s) under skills/ only, 1 commits behind origin/main" \
    "edits behind origin whose capture PR is open read as capture-pending"
  assert_not_contains "$(cat "$log")" "STUCK" "an open capture PR is not STUCK"
  [ ! -e "$pending" ] || fail "an open capture PR must not wake firstmate: $(cat "$pending")"

  echo FAIL > "$home/gh-state"
  : > "$log"
  PATH="$fakebin:$PATH" run_scheduled "$home"
  assert_contains "$(cat "$log")" "nova live $live: capture-pending $pr:" "a failed PR read keeps the last open reading"
  [ ! -e "$pending" ] || fail "a failed PR read must not wake firstmate: $(cat "$pending")"

  echo CLOSED > "$home/gh-state"
  PATH="$fakebin:$PATH" run_scheduled "$home"
  assert_contains "$(cat "$pending" 2>/dev/null)" "nova live $live: STUCK: on branch main with uncommitted changes, 1 commits behind origin/main" \
    "with no open capture PR the blocked fast-forward wakes firstmate"

  rm -f "$pending"
  cp "$live/skills/a.md" "$home/work-nova/skills/a.md"
  git -C "$home/work-nova" commit -qam "capture landed"
  git -C "$home/work-nova" push -q origin main
  git -C "$live" checkout -q -- skills/a.md
  PATH="$fakebin:$PATH" run_scheduled "$home"
  assert_equals "$(git -C "$live" rev-parse origin/main)" "$(head_sha "$live")" "once the landed edits are settled the next sync fast-forwards"
  assert_contains "$(cat "$live/skills/a.md")" "live edit" "the landed edit is live"
  [ ! -e "$pending" ] || fail "a landed capture must not wake firstmate: $(cat "$pending")"
  pass "an open capture PR reads capture-pending without a wake, a closed one is STUCK again, and a settled checkout fast-forwards"
}

test_capture_start_off_waits_for_the_scheduled_capture() {
  local home live cmd log pending out
  home=$(isolated_home)
  live=$(build_capture_live "$home" nova)
  cmd="$home/capture-nova.sh"
  printf 'live edit\n' >> "$live/skills/a.md"
  live_config "$home" "nova $live capture=skills/:$cmd capture-start=off"
  log="$home/state/.fleet-sync-scheduled.log"
  pending="$home/state/fleet-sync-stuck"

  run_scheduled "$home"
  run_scheduled "$home"
  assert_equals 0 "$(runs_of "$home/captures-nova")" "the sync never starts a capture-start=off capture"
  assert_contains "$(cat "$log")" \
    "nova live $live: live edits wait for the scheduled capture: 1 uncommitted path(s) under skills/ only, 0 commits behind origin/main" \
    "current edits under the capture dir read as waiting for the scheduled capture"
  assert_not_contains "$(cat "$log")" "STUCK" "nothing blocks a fast-forward"
  [ ! -e "$pending" ] || fail "edits waiting for the scheduled capture must not wake firstmate: $(cat "$pending")"

  advance_origin "$home" nova C1
  run_scheduled "$home"
  assert_contains "$(cat "$log")" \
    "nova live $live: synced " \
    "edits origin never touched let the checkout fast-forward"
  assert_equals "$(head_sha "$live")" "$(git -C "$home/work-nova" rev-parse HEAD)" "the checkout fast-forwarded under the edits"
  run_scheduled "$home"
  assert_equals 0 "$(runs_of "$home/captures-nova")" "falling behind origin starts no capture either"
  assert_contains "$(cat "$log")" \
    "nova live $live: live edits wait for the scheduled capture: 1 uncommitted path(s) under skills/ only, 0 commits behind origin/main" \
    "after the fast-forward the edits wait at origin"
  assert_not_contains "$(cat "$log")" "STUCK" "a checkout behind origin with waiting edits is not STUCK"
  [ ! -e "$pending" ] || fail "a checkout behind origin with waiting edits must not wake firstmate: $(cat "$pending")"

  printf 'local edit\n' >> "$live/file.txt"
  run_scheduled "$home"
  assert_contains "$(cat "$pending" 2>/dev/null)" "nova live $live: STUCK: on branch main with uncommitted changes" \
    "an edit outside the capture dir still wakes firstmate"
  git -C "$live" checkout -q -- file.txt
  rm -f "$pending"
  run_scheduled "$home"
  [ ! -e "$pending" ] || fail "edits back under the capture dir only must not wake firstmate: $(cat "$pending")"

  git -C "$live" stash -q
  git -C "$live" pull -q --ff-only
  commit_file "$live" local.txt ahead "local unique work"
  git -C "$live" stash pop -q
  run_scheduled "$home"
  assert_contains "$(cat "$pending" 2>/dev/null)" "nova live $live: STUCK:" "a checkout ahead of origin still wakes firstmate"
  assert_equals 0 "$(runs_of "$home/captures-nova")" "no capture ran at any point"
  assert_contains "$(cat "$live/skills/a.md")" "live edit" "the live edit is preserved"

  live_config "$home" "nova $live capture=skills/:$cmd capture-start=sometimes"
  out=$(run_sync "$home" nova)
  assert_contains "$out" "live-checkouts: skipped: line 1 capture-start= wants off or sync" "an unknown capture-start= is refused by line"
  live_config "$home" "nova $live capture-start=off"
  out=$(run_sync "$home" nova)
  assert_contains "$out" "live-checkouts: skipped: line 1 capture-start= needs a capture= entry" "capture-start= without capture= is refused"
  pass "a capture-start=off checkout never starts its capture and waits for it without a wake, fast-forwarding under edits origin never touched"
}

# sapna-74: a capture-start=off checkout behind origin fast-forwards under live
# edits origin did not touch and runs its post-update command once, but keeps
# today's wait when origin changed an edited path, tracked or untracked.
test_capture_start_off_fast_forwards_unless_paths_overlap() {
  local home live cmd out deploys
  home=$(isolated_home)
  live=$(build_capture_live "$home" cade)
  cmd="$home/capture-cade.sh"
  deploys="$home/cade-deploys"
  live_config "$home" "cade $live capture=skills/:$cmd capture-start=off test -e '$home/cade-ok' && echo deployed >> '$deploys'"
  run_sync "$home" cade >/dev/null
  printf 'live edit\n' >> "$live/skills/a.md"
  printf 'new live skill\n' > "$live/skills/new.md"

  advance_origin "$home" cade C1
  out=$(run_sync "$home" cade)
  assert_contains "$out" "cade live $live: synced " "a checkout behind origin with untouched edits fast-forwards"
  assert_contains "$out" "2 uncommitted path(s) under skills/, none changed by origin, wait for the scheduled capture" \
    "the synced line says the edits still wait for the capture"
  assert_contains "$out" "cade live $live: STUCK: post-update command failed (exit 1)" "the post-update command runs after that fast-forward"
  : > "$home/cade-ok"
  out=$(run_sync "$home" cade)
  assert_contains "$out" "0 commits behind origin/main" "the next sync finds it at origin with the edits still there"
  assert_contains "$out" "cade live $live: post-update command ran" "and retries the failed post-update command under them"
  assert_equals "$(head_sha "$live")" "$(git -C "$home/work-cade" rev-parse HEAD)" "the checkout is at origin"
  assert_equals 1 "$(runs_of "$deploys")" "post-update ran once"
  assert_contains "$(cat "$live/skills/a.md")" "live edit" "the tracked live edit is preserved"
  assert_equals "new live skill" "$(cat "$live/skills/new.md")" "the untracked live file is preserved"
  assert_equals 0 "$(runs_of "$home/captures-cade")" "no capture started"

  out=$(run_sync "$home" cade)
  assert_contains "$out" "0 commits behind origin/main" "a second sync finds it at origin, still waiting"
  assert_equals 1 "$(runs_of "$deploys")" "post-update does not rerun for the same HEAD"

  printf 'origin text\n' > "$home/work-cade/skills/new.md"
  git -C "$home/work-cade" add skills/new.md
  git -C "$home/work-cade" commit -qm "origin adds the file the live tree holds untracked"
  git -C "$home/work-cade" push -q origin main
  out=$(run_sync "$home" cade)
  assert_contains "$out" \
    "cade live $live: live edits wait for the scheduled capture: 2 uncommitted path(s) under skills/ only, 1 commits behind origin/main; fast-forwards once it lands" \
    "origin adding an untracked live path keeps the wait"
  assert_equals "new live skill" "$(cat "$live/skills/new.md")" "the untracked live file is untouched"

  rm -f "$live/skills/new.md"
  git -C "$home/work-cade" rm -q skills/new.md
  commit_file "$home/work-cade" skills/a.md "origin's own text" "origin edits the live-edited skill"
  git -C "$home/work-cade" push -q origin main
  out=$(run_sync "$home" cade)
  assert_contains "$out" \
    "cade live $live: live edits wait for the scheduled capture: 1 uncommitted path(s) under skills/ only, 2 commits behind origin/main; fast-forwards once it lands" \
    "origin changing a tracked live-edited path keeps the wait"
  assert_contains "$(cat "$live/skills/a.md")" "live edit" "the tracked live edit is untouched"
  assert_equals 1 "$(runs_of "$deploys")" "no post-update ran while it waits"
  assert_not_contains "$out" "STUCK" "a waiting checkout is not STUCK"
  pass "a capture-start=off checkout fast-forwards under edits origin did not touch, and waits when paths overlap"
}

test_settle_capture_runs_for_capture_start_off() {
  local home live cmd out
  home=$(new_home)
  live=$(build_capture_live "$home" daily)
  cmd="$home/settle-daily.sh"
  cat > "$cmd" <<SCRIPT
#!/usr/bin/env bash
[ "\${1:-}" = --settle ] || { echo started >> '$home/captures-daily'; exit 0; }
git checkout -q -- skills/a.md && echo "settled skills/a.md"
SCRIPT
  chmod +x "$cmd"
  printf 'live edit\n' >> "$live/skills/a.md"
  cp "$live/skills/a.md" "$home/work-daily/skills/a.md"
  git -C "$home/work-daily" commit -qam "capture landed"
  git -C "$home/work-daily" push -q origin main
  live_config "$home" "daily $live capture=skills/:$cmd capture-start=off"

  out=$(run_sync "$home" --settle-capture daily)
  assert_contains "$out" "daily live $live: settled: $cmd --settle restored 1 path(s)" "the settle form still runs the capture command's --settle"
  assert_equals "$(git -C "$live" rev-parse origin/main)" "$(head_sha "$live")" "the settled checkout fast-forwards"
  assert_equals 0 "$(runs_of "$home/captures-daily")" "the settle form starts no capture"
  pass "the settle form still settles and fast-forwards a capture-start=off checkout"
}

# land_live_edit <home> <name> <live> <path>: merge the checkout's live text of
# <path> on origin the way a capture PR merged by hand does, without
# bin/fm-capture-land.sh and so without its settle form.
land_live_edit() {
  local home=$1 name=$2 live=$3 path=$4
  cp "$live/$path" "$home/work-$name/$path"
  git -C "$home/work-$name" commit -qam "capture merged outside fm-capture-land"
  git -C "$home/work-$name" push -q origin main
}

test_capture_merged_elsewhere_settles_and_fast_forwards() {
  local home live cmd out start pending
  for start in off sync; do
    home=$(isolated_home)
    live=$(build_capture_live "$home" nova)
    cmd="$home/capture-nova.sh"
    printf 'live edit\n' >> "$live/skills/a.md"
    land_live_edit "$home" nova "$live" skills/a.md
    advance_origin "$home" nova C1
    live_config "$home" "nova $live capture=skills/:$cmd capture-start=$start echo ran >> '$home/post-nova'"
    pending="$home/state/fleet-sync-stuck"

    out=$(run_sync "$home" nova)
    assert_contains "$out" "nova live $live: settled: $cmd --settle restored 1 path(s) origin already holds" \
      "capture-start=$start: the plain sync settles the edits a capture merged elsewhere landed"
    assert_contains "$out" "nova live $live: synced" "capture-start=$start: the settled checkout fast-forwards"
    assert_equals "$(git -C "$home/work-nova" rev-parse HEAD)" "$(head_sha "$live")" "capture-start=$start: the checkout is at origin"
    assert_equals "" "$(git -C "$live" status --porcelain)" "capture-start=$start: the checkout is clean"
    assert_contains "$(cat "$live/skills/a.md")" "live edit" "capture-start=$start: the landed edit is live"
    assert_equals 1 "$(runs_of "$home/post-nova")" "capture-start=$start: the post-update command ran for the new HEAD"
    assert_equals 0 "$(runs_of "$home/captures-nova")" "capture-start=$start: no capture started"

    run_scheduled "$home"
    assert_equals 1 "$(runs_of "$home/settles-nova")" "capture-start=$start: a current clean checkout settles nothing more"
    [ ! -e "$pending" ] || fail "capture-start=$start: a capture merged elsewhere must not wake firstmate: $(cat "$pending")"
  done
  pass "a capture PR merged outside fm-capture-land is settled and fast-forwarded by the ordinary sync"
}

test_merged_elsewhere_settle_keeps_unlanded_edits() {
  local home live cmd out pending kept
  home=$(isolated_home)
  live=$(build_capture_live "$home" nova)
  cmd="$home/capture-nova.sh"
  commit_file "$home/work-nova" skills/b.md v0 "skill b"
  git -C "$home/work-nova" push -q origin main
  git -C "$live" pull -q --ff-only
  printf 'live edit\n' >> "$live/skills/a.md"
  land_live_edit "$home" nova "$live" skills/a.md
  printf 'unlanded edit\n' >> "$live/skills/b.md"
  kept="$home/b.kept"
  cp "$live/skills/b.md" "$kept"
  live_config "$home" "nova $live capture=skills/:$cmd capture-start=off"
  pending="$home/state/fleet-sync-stuck"

  out=$(run_sync "$home" nova)
  assert_not_equals "$(git -C "$home/work-nova" rev-parse HEAD)" "$(head_sha "$live")" "an unlanded edit still holds the fast-forward"
  assert_equals "$(git -C "$home/work-nova" show HEAD:skills/a.md)" "$(cat "$live/skills/a.md")" "the landed path keeps origin's text"
  cmp -s "$kept" "$live/skills/b.md" || fail "the unlanded edit must survive byte for byte"
  assert_contains "$out" "nova live $live: live edits wait for the scheduled capture: 2 uncommitted path(s) under skills/ only, 1 commits behind origin/main" \
    "a held settle still reads as waiting for the scheduled capture"
  assert_not_contains "$out" "STUCK" "a held settle is not STUCK"

  run_scheduled "$home"
  run_scheduled "$home"
  assert_equals 1 "$(runs_of "$home/settles-nova")" "an unchanged edit state is settled once"
  [ ! -e "$pending" ] || fail "a held settle must not wake firstmate: $(cat "$pending")"
  cmp -s "$kept" "$live/skills/b.md" || fail "the unlanded edit must still survive byte for byte"

  printf 'more unlanded edit\n' >> "$live/skills/b.md"
  run_scheduled "$home"
  assert_equals 1 "$(runs_of "$home/settles-nova")" "a further edit to a path origin never changed settles nothing more"

  printf 'local edit\n' >> "$live/file.txt"
  out=$(run_sync "$home" nova)
  assert_contains "$out" "nova live $live: STUCK: on branch main with uncommitted changes" "an edit outside the capture dir stays STUCK"
  assert_equals 1 "$(runs_of "$home/settles-nova")" "an edit outside the capture dir runs no settle"

  git -C "$live" checkout -q -- file.txt skills/b.md
  out=$(run_sync "$home" nova)
  assert_contains "$out" "nova live $live: settled: $cmd --settle restored 1 path(s) origin already holds" \
    "once the unlanded edit clears, the landed one settles"
  assert_equals "$(git -C "$home/work-nova" rev-parse HEAD)" "$(head_sha "$live")" "and the checkout fast-forwards"
  assert_equals "" "$(git -C "$live" status --porcelain)" "the checkout is clean"
  pass "the ordinary sync's settle keeps unlanded edits, runs once per edit state, and never runs beside unrelated edits"
}

test_failed_ordinary_settle_wakes_once_and_is_not_rerun() {
  local home live cmd log pending
  home=$(isolated_home)
  live=$(build_capture_live "$home" nova)
  cmd="$home/bad-settle-nova.sh"
  cat > "$cmd" <<SCRIPT
#!/usr/bin/env bash
echo "\$1" >> '$home/bad-settles-nova'
echo "skill-capture: HEAD is not on origin/main" >&2
exit 1
SCRIPT
  chmod +x "$cmd"
  printf 'live edit\n' >> "$live/skills/a.md"
  land_live_edit "$home" nova "$live" skills/a.md
  live_config "$home" "nova $live capture=skills/:$cmd capture-start=off"
  log="$home/state/.fleet-sync-scheduled.log"
  pending="$home/state/fleet-sync-stuck"

  run_scheduled "$home"
  run_scheduled "$home"
  assert_equals 1 "$(runs_of "$home/bad-settles-nova")" "a failed settle is not rerun for the same state"
  assert_contains "$(cat "$log")" "nova live $live: STUCK: $cmd --settle failed (exit 1) - needs attention; last output: skill-capture: HEAD is not on origin/main" \
    "later runs repeat the failure"
  assert_equals 1 "$(grep -c -- '--settle failed (exit 1)' "$pending" 2>/dev/null || true)" "the failure wakes firstmate once"
  assert_contains "$(cat "$live/skills/a.md")" "live edit" "the live edit is kept"

  rm -f "$pending"
  advance_origin "$home" nova C1
  run_scheduled "$home"
  assert_equals 2 "$(runs_of "$home/bad-settles-nova")" "a new origin commit retries the settle"
  [ ! -e "$pending" ] || fail "a repeated settle failure must not wake firstmate again: $(cat "$pending")"

  printf 'unlanded edit\n' >> "$live/skills/b.md"
  cp "$home/capture-nova.sh" "$cmd"
  out=$(run_sync "$home" --settle-capture nova)
  assert_contains "$out" "nova live $live: settle held:" "once the command is fixed, the settle form reruns it"
  out=$(run_sync "$home" nova)
  assert_not_contains "$out" "--settle failed" "the settle form clears the recorded failure"
  pass "a failed ordinary settle wakes once, is rerun only for a new state, keeps the live edit, and the settle form clears it"
}

test_capture_skips_edits_outside_its_dir() {
  local home live out
  home=$(new_home)
  live=$(build_capture_live "$home" mixed)
  printf 'live edit\n' >> "$live/skills/a.md"
  printf 'local edit\n' >> "$live/file.txt"
  live_config "$home" "mixed $live capture=skills/:$home/capture-mixed.sh" \
    "mixed $live capture=skills/ echo bad" "mixed $live capture=./:capture.sh" "mixed $live capture=/abs/:capture.sh"

  out=$(run_sync "$home" mixed)
  assert_contains "$out" "mixed live $live: STUCK: on branch main with uncommitted changes" "an edit outside skills/ stays STUCK"
  assert_not_contains "$out" "capture already ran" "no capture is claimed"
  assert_contains "$out" "live-checkouts: skipped: line 2 capture= wants <dir>/:<command>" "a malformed capture= is refused by line"
  assert_contains "$out" "live-checkouts: skipped: line 3 capture=" "a capture of the whole checkout is refused"
  assert_contains "$out" "live-checkouts: skipped: line 4 capture=" "a capture dir outside the checkout is refused"
  assert_equals 0 "$(runs_of "$home/captures-mixed")" "no capture ran"
  pass "edits outside the capture dir are reported STUCK without a capture"
}

test_settle_capture_waits_then_settles_and_fast_forwards() {
  local home live out cmd
  home=$(new_home)
  live=$(build_capture_live "$home" settler)
  cmd="$home/settle-capture.sh"
  # A capture command that blocks while a hold exists, and whose --settle
  # restores the merged file the way a real capture's --settle does.
  cat > "$cmd" <<SCRIPT
#!/usr/bin/env bash
if [ "\${1:-}" = --settle ]; then
  git checkout -q HEAD -- skills/a.md
  echo "settled skills/a.md"
  echo settle >> '$home/settles-settler'
  exit 0
fi
echo capture >> '$home/captures-settler'
while [ -e '$home/capture-hold-settler' ]; do sleep 0.1; done
SCRIPT
  chmod +x "$cmd"
  printf 'v1\n' > "$live/skills/a.md"
  live_config "$home" "settler $live capture=skills/:$cmd"
  : > "$home/capture-hold-settler"
  out=$(run_sync "$home" settler)
  assert_contains "$out" "capturing:" "the sync starts a capture for the live edit"
  # The capture merged while it still runs: origin holds the live edit, which
  # still sits uncommitted.
  printf 'v1\n' > "$home/work-settler/skills/a.md"
  git -C "$home/work-settler" commit -qam "capture merged"
  git -C "$home/work-settler" push -q origin main

  out=$(FM_CAPTURE_SETTLE_WAIT_SECS=0 run_sync "$home" --settle-capture settler)
  assert_contains "$out" "settler live $live: skipped: busy: $cmd is still running" "a running capture defers the settle"
  assert_equals 0 "$(runs_of "$home/settles-settler")" "--settle never runs under a running capture"

  rm -f "$home/capture-hold-settler"
  out=$(FM_LIVE_CHECKOUT_LOCK_POLL_SECS=1 run_sync "$home" --settle-capture settler)
  assert_contains "$out" "settler live $live: settled: $cmd --settle restored 1 path(s) origin already holds" \
    "the settle form waits for the capture, then settles"
  assert_contains "$out" "settler live $live: synced" "the settled checkout fast-forwards"
  assert_equals "$(git -C "$home/work-settler" rev-parse HEAD)" "$(head_sha "$live")" "the checkout is at origin"
  assert_equals "" "$(git -C "$live" status --porcelain)" "the checkout is clean"
  assert_equals 1 "$(runs_of "$home/settles-settler")" "--settle ran once"

  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-fleet-sync.sh" --settle-capture 2>&1) || true
  assert_contains "$out" "usage:" "the settle form needs a project"
  pass "the settle form waits out a running capture, runs --settle, then fast-forwards the checkout"
}

test_settle_capture_failure_is_stuck() {
  local home live out
  home=$(new_home)
  live=$(build_capture_live "$home" badsettle)
  printf '#!/usr/bin/env bash\necho "skill-capture: HEAD is not on origin/main" >&2\nexit 1\n' > "$home/bad-settle.sh"
  chmod +x "$home/bad-settle.sh"
  printf 'live edit\n' >> "$live/skills/a.md"
  live_config "$home" "badsettle $live capture=skills/:$home/bad-settle.sh"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-fleet-sync.sh" --settle-capture badsettle 2>&1)
  assert_contains "$out" "badsettle live $live: STUCK:" "a failed settle is STUCK"
  assert_contains "$out" "--settle failed (exit 1) - needs attention; last output: skill-capture: HEAD is not on origin/main" \
    "the STUCK line names the settle's exit and output"
  assert_contains "$(cat "$live/skills/a.md")" "live edit" "the live edit is preserved"
  pass "a failed --settle is reported STUCK with its output"
}

test_failed_post_update_carries_its_output_tail() {
  local home live out line
  home=$(new_home)
  live=$(build_live "$home" migrator)
  advance_origin "$home" migrator C1
  live_config "$home" "migrator $live printf 'step one\\n\\nstep two\\nstep three\\nmigration 0041 is duplicated\\n'; exit 3"

  out=$(run_sync "$home" migrator)
  line=$(printf '%s\n' "$out" | grep ': STUCK:')
  assert_contains "$line" "post-update command failed (exit 3)" "the failure stays loud"
  assert_contains "$line" "; last output: step two / step three / migration 0041 is duplicated" \
    "the STUCK line carries the last three non-blank output lines"
  assert_equals "$(printf '%s\n' "$line" | grep -c 'step one')" 0 "only the tail is carried"
  assert_equals "$(printf '%s\n' "$out" | grep -c ': STUCK:')" 1 "the reason stays on one line"
  pass "a failed post-update command's STUCK line names its last output lines"
}

interval_of() {
  local home=$1
  shift
  env "$@" FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-fleet-sync.sh" --scheduled-interval 2>/dev/null
}

test_scheduled_interval_is_home_configurable() {
  local home
  home=$(new_home)
  assert_equals "$(interval_of "$home")" 1800 "default is 30 minutes"
  assert_equals "$(interval_of "$home" FM_FLEET_SYNC_INTERVAL=900)" 900 "the environment sets it when no file exists"
  mkdir -p "$home/config"
  printf '# cadence\n\n600\n' > "$home/config/fleet-sync-interval"
  assert_equals "$(interval_of "$home" FM_FLEET_SYNC_INTERVAL=900)" 600 "the home file wins over the environment"
  printf 'off\n' > "$home/config/fleet-sync-interval"
  assert_equals "$(interval_of "$home")" 0 "off disables the schedule"
  printf '60\n' > "$home/config/fleet-sync-interval"
  assert_equals "$(interval_of "$home")" 300 "a value under the floor is raised to it"
  printf 'soon\n' > "$home/config/fleet-sync-interval"
  assert_equals "$(interval_of "$home")" 1800 "an invalid value uses the default"
  pass "the scheduled interval comes from config/fleet-sync-interval, then FM_FLEET_SYNC_INTERVAL, then 1800s"
}

# isolated_home: a home no other test shares, for whole-fleet runs whose output
# would otherwise include every earlier test's clones.
isolated_home() {
  local h
  h=$(mktemp -d "$TMP_ROOT/isolated.XXXXXX")
  mkdir -p "$h/projects"
  printf '%s\n' "$h"
}

run_scheduled() {
  FM_HOME="$1" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-fleet-sync.sh" --scheduled >/dev/null 2>&1
}

test_scheduled_sync_queues_new_stuck_lines_once() {
  local home clone dirty busy lock before pending
  home=$(isolated_home)
  clone=$(build_pair "$home" fresh)
  advance_origin "$home" fresh C1
  dirty=$(build_live "$home" dirtysvc)
  advance_origin "$home" dirtysvc C1
  printf 'local edit\n' >> "$dirty/file.txt"
  busy=$(build_live "$home" schedrunner)
  advance_origin "$home" schedrunner C1
  lock="$home/schedrunner.lock"
  mkdir "$lock"
  before=$(head_sha "$busy")
  live_config "$home" "dirtysvc $dirty" "schedrunner $busy lock=$lock"
  pending="$home/state/fleet-sync-stuck"

  run_scheduled "$home"
  assert_equals "$(head_sha "$clone")" "$(git -C "$home/work-fresh" rev-parse HEAD)" "a clean clone goes live"
  assert_equals "$(head_sha "$busy")" "$before" "a busy runner lock is still skipped"
  assert_contains "$(cat "$home/state/.fleet-sync-scheduled.log")" "schedrunner live $busy: skipped: busy" "the full run is logged"
  assert_contains "$(cat "$pending")" "dirtysvc live $dirty: STUCK:" "a STUCK line is queued for the watcher"
  assert_equals "$(wc -l < "$pending" | tr -d ' ')" 1 "only STUCK lines are queued"

  rm -f "$pending"
  run_scheduled "$home"
  [ ! -e "$pending" ] || fail "an unchanged STUCK state must not be queued again"

  git -C "$dirty" checkout -q -- file.txt
  run_scheduled "$home"
  [ ! -e "$pending" ] || fail "a cleared STUCK state queues nothing"
  printf 'local edit\n' >> "$dirty/file.txt"
  run_scheduled "$home"
  assert_contains "$(cat "$pending" 2>/dev/null)" "dirtysvc live $dirty: STUCK:" "a STUCK state that returns is queued again"
  rmdir "$lock"
  pass "the scheduled sync syncs the fleet, skips busy locks, and queues each STUCK state once"
}

test_scheduled_stuck_episode_wakes_once() {
  local home live log pending
  home=$(isolated_home)
  live=$(build_capture_live "$home" nova)
  printf '#!/usr/bin/env bash\necho "resolve by hand: skills/a.md"\nexit 1\n' > "$home/conflict-capture.sh"
  chmod +x "$home/conflict-capture.sh"
  printf 'live edit\n' >> "$live/skills/a.md"
  live_config "$home" "nova $live capture=skills/:$home/conflict-capture.sh"
  log="$home/state/.fleet-sync-scheduled.log"
  pending="$home/state/fleet-sync-stuck"

  run_scheduled "$home"
  wait_capture_done "$(cat "$log")"
  run_scheduled "$home"
  assert_contains "$(cat "$pending" 2>/dev/null)" "nova live $live: STUCK: on branch main with uncommitted changes" \
    "the episode wakes firstmate once"
  rm -f "$pending"

  advance_origin "$home" nova C1
  run_scheduled "$home"
  assert_contains "$(cat "$log")" "1 commits behind origin/main - needs attention; the last capture failed" \
    "the capture retry flips the suffix"
  wait_capture_done "$(cat "$log")"
  advance_origin "$home" nova C2
  run_scheduled "$home"
  wait_capture_done "$(cat "$log")"
  run_scheduled "$home"
  assert_contains "$(cat "$log")" "2 commits behind origin/main - needs attention; capture already ran for these edits (exit 1" \
    "the behind count moved"
  [ ! -e "$pending" ] || fail "a moving behind count or capture suffix must not wake firstmate again: $(cat "$pending")"

  printf '%s\n' "nova live $live: STUCK: on branch main with uncommitted changes, 9 commits behind origin/main - needs attention; capture already ran for these edits (exit 1, log x)" \
    > "$home/state/.fleet-sync-surfaced"
  run_scheduled "$home"
  [ ! -e "$pending" ] || fail "a surfaced set written with whole lines still matches the episode: $(cat "$pending")"
  pass "one STUCK episode wakes once, whatever its behind count or capture suffix"
}

# build_activation_live <home> <name>: a live checkout whose post-update command
# holds its own one-at-a-time lock the way fleet-activate-merged does, blocking
# while $home/hold-<name> exists, and refusing a second run with exit 1.
build_activation_live() {
  local home=$1 name=$2 live
  live=$(build_live "$home" "$name")
  cat > "$home/activate-$name.sh" <<SCRIPT
#!/usr/bin/env bash
lock='$home/activating-$name'
if ! mkdir "\$lock" 2>/dev/null; then
  echo "another activation (pid \$(cat "\$lock/pid")) is activating; the next sync tries again"
  exit 1
fi
echo \$\$ > "\$lock/pid"
echo run >> '$home/runs-$name'
while [ -e '$home/hold-$name' ]; do sleep 0.1; done
rm -rf "\$lock"
SCRIPT
  chmod +x "$home/activate-$name.sh"
  printf '%s\n' "$live"
}

test_running_post_update_reports_activating() {
  local home live out bg i=0
  home=$(new_home)
  live=$(build_activation_live "$home" fleet)
  live_config "$home" "fleet $live $home/activate-fleet.sh"
  run_sync "$home" fleet >/dev/null
  advance_origin "$home" fleet C1
  : > "$home/hold-fleet"
  TZ=XXX-14 run_sync "$home" fleet > "$home/first-sync.out" &
  bg=$!
  while [ "$(runs_of "$home/runs-fleet")" = 0 ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  assert_equals 1 "$(runs_of "$home/runs-fleet")" "the first sync's activation is running"

  advance_origin "$home" fleet C2
  out=$(TZ=UTC0 run_sync "$home" fleet)
  assert_not_contains "$out" "STUCK" "a live activation is not STUCK"
  printf '%s\n' "$out" | grep -Eq "^fleet live $live: activating: post-update command already running \(pid [0-9]+, since [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\)" \
    || fail "a live activation reads activating (pid, since); got: $out"
  assert_equals 1 "$(runs_of "$home/runs-fleet")" "no second activation starts under the live one"

  rm -f "$home/hold-fleet"
  wait "$bg"
  assert_contains "$(cat "$home/first-sync.out")" "fleet live $live: post-update command ran" "the first activation finishes"
  out=$(run_sync "$home" fleet)
  assert_contains "$out" "fleet live $live: post-update command ran at $(git -C "$live" rev-parse --short HEAD)" \
    "the next sync activates the commit that arrived meanwhile"
  assert_equals 2 "$(runs_of "$home/runs-fleet")" "the deferred commit ran once"
  pass "a post-update command still running from another sync, even one in another time zone, reads activating (pid, since), and the next sync runs it for the newer HEAD"
}

test_foreign_live_activation_reports_activating() {
  local home live out foreign i=0
  home=$(new_home)
  live=$(build_activation_live "$home" foreign)
  live_config "$home" "foreign $live running=$home/activating-foreign/pid $home/activate-foreign.sh"
  run_sync "$home" foreign >/dev/null
  : > "$home/hold-foreign"
  "$home/activate-foreign.sh" >/dev/null 2>&1 &
  foreign=$!
  while [ "$(runs_of "$home/runs-foreign")" = 0 ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  assert_equals 1 "$(runs_of "$home/runs-foreign")" "an activation fleet-sync did not start is running"

  advance_origin "$home" foreign C1
  out=$(run_sync "$home" foreign)
  rm -f "$home/hold-foreign"
  assert_not_contains "$out" "STUCK" "a live activation fleet-sync did not start is not STUCK"
  printf '%s\n' "$out" | grep -Eq "^foreign live $live: activating: post-update command already running \(pid $foreign, since [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\)" \
    || fail "the foreign run reads activating with its pid and start time; got: $out"
  wait "$foreign"
  assert_equals 1 "$(runs_of "$home/runs-foreign")" "no second activation starts under the foreign one"

  out=$(run_sync "$home" foreign)
  assert_contains "$out" "foreign live $live: post-update command ran at $(git -C "$live" rev-parse --short HEAD)" \
    "the next sync runs the deferred commit"
  assert_equals 2 "$(runs_of "$home/runs-foreign")" "the deferred commit ran once"
  pass "a live post-update run fleet-sync did not start, proven by its running= pid file, reads activating (pid, since), and the next sync runs it"
}

test_foreign_activation_on_first_sighting_still_runs_after() {
  local home live out foreign i=0
  home=$(new_home)
  live=$(build_activation_live "$home" firstseen)
  live_config "$home" "firstseen $live running=$home/activating-firstseen/pid $home/activate-firstseen.sh"
  : > "$home/hold-firstseen"
  "$home/activate-firstseen.sh" >/dev/null 2>&1 &
  foreign=$!
  while [ "$(runs_of "$home/runs-firstseen")" = 0 ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  advance_origin "$home" firstseen C1
  out=$(run_sync "$home" firstseen)
  rm -f "$home/hold-firstseen"
  wait "$foreign"
  assert_contains "$out" "firstseen live $live: activating: post-update command already running (pid $foreign" \
    "a first sighting that fast-forwards under a foreign run reads activating"
  out=$(run_sync "$home" firstseen)
  assert_contains "$out" "firstseen live $live: post-update command ran at $(git -C "$live" rev-parse --short HEAD)" \
    "the sync after the foreign run ends runs the command for the commit it fast-forwarded to"
  assert_equals 2 "$(runs_of "$home/runs-firstseen")" "the fast-forwarded commit ran once"
  pass "a first sighting that fast-forwards while a foreign run is live still runs the command once that run ends"
}

test_dead_or_reused_running_pid_stays_stuck() {
  local home live out dead reused
  home=$(new_home)
  live=$(build_activation_live "$home" leftover)
  live_config "$home" "leftover $live running=$home/activating-leftover/pid $home/activate-leftover.sh"
  run_sync "$home" leftover >/dev/null
  mkdir "$home/activating-leftover"
  sh -c 'exit 0' &
  dead=$!
  wait "$dead"
  echo "$dead" > "$home/activating-leftover/pid"
  advance_origin "$home" leftover C1
  out=$(run_sync "$home" leftover)
  assert_contains "$out" "leftover live $live: STUCK: post-update command failed (exit 1)" "a dead pid in the pid file is not a live run"

  sleep 30 &
  reused=$!
  echo "$reused" > "$home/activating-leftover/pid"
  TZ=UTC touch -t "$(date -u -r "$(( $(date +%s) - 3600 ))" +%Y%m%d%H%M.%S 2>/dev/null || date -u -d "@$(($(date +%s) - 3600))" +%Y%m%d%H%M.%S)" \
    "$home/activating-leftover/pid"
  out=$(run_sync "$home" leftover)
  kill "$reused" 2>/dev/null || true
  wait "$reused" 2>/dev/null || true
  assert_contains "$out" "leftover live $live: STUCK: post-update command failed (exit 1)" \
    "a live pid that started after the pid file was written is a reused pid, not the run"
  assert_equals 0 "$(runs_of "$home/runs-leftover")" "the stale lock never let the command run"
  pass "a running= pid file naming a dead pid, or a pid reused after the file was written, still reads STUCK"
}

# --- post-update=detached (audit a2-55) --------------------------------------

# build_detached_live <home> <name>: a live checkout whose post-update command
# $home/job-<name>.sh appends one line to $home/runs-<name> naming its process
# group, its parent and $FM_DETACH_TEST_MARK, then waits while
# $home/hold-<name> exists and exits with the number in $home/exit-<name> (0
# when absent). Echoes the checkout path.
build_detached_live() {
  local home=$1 name=$2 live
  live=$(build_live "$home" "$name")
  cat > "$home/job-$name.sh" <<SCRIPT
#!/usr/bin/env bash
echo "pgid=\$(ps -o pgid= -p \$\$ | tr -d ' ') mark=\${FM_DETACH_TEST_MARK:-} cwd=\$(pwd -P)" >> '$home/runs-$name'
echo "job output for $name"
while [ -e '$home/hold-$name' ]; do sleep 0.1; done
exit "\$(cat '$home/exit-$name' 2>/dev/null || echo 0)"
SCRIPT
  chmod +x "$home/job-$name.sh"
  printf '%s\n' "$live"
}

# fake_launchctl <home>: a launchctl on <home>/fakebin that keeps loaded jobs as
# files under <home>/launchd/, logs each call to <home>/launchd/calls, and on
# bootstrap starts the plist's ProgramArguments in their own process group.
fake_launchctl() {
  local home=$1
  mkdir -p "$home/fakebin" "$home/launchd"
  cat > "$home/fakebin/launchctl" <<SCRIPT
#!/usr/bin/env bash
dir='$home/launchd'
echo "\$*" >> "\$dir/calls"
case "\$1" in
  print)
    case "\$2" in
      gui/*/*) label=\${2#gui/*/}; [ -e "\$dir/\$label" ] || exit 113
        pid=\$(cat "\$dir/\$label.pid" 2>/dev/null)
        if [ -n "\$pid" ] && kill -0 "\$pid" 2>/dev/null; then echo "	pid = \$pid"; fi
        exit 0 ;;
      gui/*) exit 0 ;;
    esac ;;
  bootout) label=\${2#gui/*/}; rm -f "\$dir/\$label" "\$dir/\$label.pid"; exit 0 ;;
  bootstrap)
    label=\$(sed -n '/<key>Label<\/key>/{n;s/.*<string>\(.*\)<\/string>.*/\1/p;}' "\$3")
    args=()
    while IFS= read -r a; do args+=("\$a"); done < <(sed -n '/<key>ProgramArguments<\/key>/,/<\/array>/s/.*<string>\(.*\)<\/string>.*/\1/p' "\$3")
    : > "\$dir/\$label"
    bash -c '(set -m; "\$@" </dev/null >/dev/null 2>&1 & echo \$! > "\$0")' "\$dir/\$label.pid" "\${args[@]}"
    exit 0 ;;
esac
exit 1
SCRIPT
  chmod +x "$home/fakebin/launchctl"
}

# wait_for_line <file> <count>: wait until <file> holds <count> lines.
wait_for_line() {
  local i=0
  while [ "$(runs_of "$1")" -lt "$2" ]; do
    i=$((i + 1))
    [ "$i" -lt 200 ] || fail "$1 never reached $2 line(s)"
    sleep 0.1
  done
}

test_detached_post_update_runs_outside_the_sync() {
  local home live out
  home=$(isolated_home)
  live=$(build_detached_live "$home" fleet)
  live_config "$home" "fleet $live post-update=detached $home/job-fleet.sh"
  run_sync "$home" fleet >/dev/null
  advance_origin "$home" fleet C1

  out=$(FM_LIVE_POST_UPDATE_LAUNCHCTL=none FM_LIVE_POST_UPDATE_POLL_SECS=0.1 FM_DETACH_TEST_MARK=from-the-sync \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-fleet-sync.sh" fleet 2>"$home/err")
  assert_contains "$out" "fleet live $live: post-update command ran at $(git -C "$live" rev-parse --short HEAD)" \
    "a detached run that succeeds reads as an inline one"
  assert_contains "$(cat "$home/err")" "job output for fleet" "the run's output reaches the sync's stderr"
  assert_equals 1 "$(runs_of "$home/runs-fleet")" "the command ran once"
  assert_contains "$(cat "$home/runs-fleet")" "mark=from-the-sync" "the run keeps the sync's exported environment"
  assert_contains "$(cat "$home/runs-fleet")" "cwd=$(cd "$live" && pwd -P)" "the run starts from the checkout"
  [ ! -e "$home/state/live-checkouts/$(printf '%s' "$(cd "$live" && pwd -P)" | git hash-object --stdin).job.env" ] \
    || fail "the environment snapshot must not outlive the run's start"

  out=$(FM_LIVE_POST_UPDATE_LAUNCHCTL=none run_sync "$home" fleet)
  assert_contains "$out" "fleet live $live: already current" "a second sync finds it current"
  assert_equals 1 "$(runs_of "$home/runs-fleet")" "no second run for the same HEAD"

  live_config "$home" "fleet $live post-update=sometimes $home/job-fleet.sh"
  out=$(run_sync "$home" fleet)
  assert_contains "$out" "live-checkouts: skipped: line 1 post-update= wants inline or detached" "an unknown post-update= is refused by line"
  pass "a post-update=detached run takes the sync's environment and reads as an inline run"
}

test_detached_post_update_outlives_a_killed_sync() {
  local home live out pid syncpgid i
  home=$(isolated_home)
  live=$(build_detached_live "$home" fleet)
  live_config "$home" "fleet $live post-update=detached $home/job-fleet.sh"
  run_sync "$home" fleet >/dev/null
  advance_origin "$home" fleet C1
  : > "$home/hold-fleet"
  bash -c '(set -m; FM_LIVE_POST_UPDATE_LAUNCHCTL=none FM_LIVE_POST_UPDATE_POLL_SECS=0.1 FM_HOME="$1" FM_ROOT_OVERRIDE="$2" \
    "$2/bin/fm-fleet-sync.sh" fleet >"$1/killed.out" 2>&1 & echo $! > "$1/sync.pid")' _ "$home" "$ROOT"
  pid=$(cat "$home/sync.pid")
  wait_for_line "$home/runs-fleet" 1
  syncpgid=$(ps -o pgid= -p "$pid" | tr -d ' ')
  assert_not_contains "$(cat "$home/runs-fleet")" "pgid=$syncpgid " "the run is not in the sync's process group"
  kill -- "-$syncpgid"
  i=0
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  kill -0 "$pid" 2>/dev/null && fail "the sync did not die with its group"

  out=$(FM_LIVE_POST_UPDATE_LAUNCHCTL=none run_sync "$home" fleet)
  assert_contains "$out" "fleet live $live: activating: post-update command already running" "the surviving run reads activating"
  assert_not_contains "$out" "STUCK" "a surviving run is not STUCK"

  out=$(FM_LIVE_POST_UPDATE_LAUNCHCTL=none FM_LIVE_POST_UPDATE_STUCK_SECS=1 run_sync "$home" fleet 2>/dev/null; sleep 2;
    FM_LIVE_POST_UPDATE_LAUNCHCTL=none FM_LIVE_POST_UPDATE_STUCK_SECS=1 run_sync "$home" fleet)
  assert_contains "$out" "fleet live $live: STUCK: post-update command still running (pid " "a run past the bound reads STUCK"
  assert_contains "$out" "it is left running - needs attention" "the bound never stops the run"

  rm -f "$home/hold-fleet"
  i=0
  while [ -e "$home/state/live-checkouts/$(printf '%s' "$(cd "$live" && pwd -P)" | git hash-object --stdin).running" ] && [ "$i" -lt 100 ]; do
    sleep 0.1; i=$((i + 1))
  done
  out=$(FM_LIVE_POST_UPDATE_LAUNCHCTL=none run_sync "$home" fleet)
  assert_contains "$out" "fleet live $live: post-update command ran at $(git -C "$live" rev-parse --short HEAD) (detached run, log " \
    "the next sync records the surviving run's success"
  assert_equals 1 "$(runs_of "$home/runs-fleet")" "the command is not run again"
  out=$(FM_LIVE_POST_UPDATE_LAUNCHCTL=none run_sync "$home" fleet)
  assert_contains "$out" "fleet live $live: already current" "then it is current"
  assert_equals 1 "$(runs_of "$home/runs-fleet")" "still one run"
  pass "a detached run outlives a sync killed with its process group, reads activating, then STUCK past the bound, and its receipt counts"
}

test_detached_post_update_failure_is_stuck_and_retried() {
  local home live out
  home=$(isolated_home)
  live=$(build_detached_live "$home" flaky)
  live_config "$home" "flaky $live post-update=detached $home/job-flaky.sh"
  run_sync "$home" flaky >/dev/null
  advance_origin "$home" flaky C1
  echo 3 > "$home/exit-flaky"
  out=$(FM_LIVE_POST_UPDATE_LAUNCHCTL=none FM_LIVE_POST_UPDATE_POLL_SECS=0.1 run_sync "$home" flaky)
  assert_contains "$out" "flaky live $live: STUCK: post-update command failed (exit 3)" "a failed detached run is loud"
  assert_contains "$out" "last output: job output for flaky" "its STUCK line carries the run's output"
  rm -f "$home/exit-flaky"
  out=$(FM_LIVE_POST_UPDATE_LAUNCHCTL=none FM_LIVE_POST_UPDATE_POLL_SECS=0.1 run_sync "$home" flaky)
  assert_contains "$out" "flaky live $live: post-update command ran" "the next sync retries it"
  assert_equals 2 "$(runs_of "$home/runs-flaky")" "it ran twice"
  pass "a failed detached run reads STUCK with its output and is retried on the next sync"
}

test_detached_post_update_uses_a_launchd_one_shot() {
  local home live out calls
  home=$(isolated_home)
  live=$(build_detached_live "$home" fleet)
  fake_launchctl "$home"
  calls="$home/launchd/calls"
  live_config "$home" "fleet $live post-update=detached $home/job-fleet.sh"
  run_sync "$home" fleet >/dev/null
  advance_origin "$home" fleet C1
  out=$(PATH="$home/fakebin:$PATH" FM_LIVE_POST_UPDATE_POLL_SECS=0.1 FM_LIVE_POST_UPDATE_LABEL_PREFIX=test.fm-detach \
    run_sync "$home" fleet)
  assert_contains "$out" "fleet live $live: post-update command ran" "the launchd run reads as an inline one"
  assert_equals 1 "$(runs_of "$home/runs-fleet")" "the command ran once"
  grep -Eq "^bootstrap gui/$(id -u) .*\.job\.plist$" "$calls" || fail "the run was booted as a launchd job; calls: $(cat "$calls")"
  if ! grep -A100 '^bootstrap ' "$calls" | grep -q "^bootout gui/$(id -u)/test\.fm-detach\.fleet\."; then
    fail "the finished one-shot is booted out; calls: $(cat "$calls")"
  fi
  [ -z "$(find "$home/launchd" -name 'test.fm-detach.*' -print)" ] || fail "a launchd job is left loaded: $(ls "$home/launchd")"
  pass "post-update=detached boots a launchd one-shot under the label prefix and unloads it once it finished"
}

test_detached_post_update_follow_is_bounded() {
  local home live out
  home=$(isolated_home)
  live=$(build_detached_live "$home" hung)
  live_config "$home" "hung $live post-update=detached $home/job-hung.sh"
  run_sync "$home" hung >/dev/null
  advance_origin "$home" hung C1
  : > "$home/hold-hung"
  out=$(FM_LIVE_POST_UPDATE_LAUNCHCTL=none FM_LIVE_POST_UPDATE_POLL_SECS=0.1 FM_LIVE_POST_UPDATE_STUCK_SECS=1 run_sync "$home" hung)
  assert_contains "$out" "hung live $live: STUCK: post-update command still running (pid " "a sync stops following its own run past the bound"
  assert_contains "$out" "it is left running - needs attention" "and leaves it running"
  assert_equals 1 "$(runs_of "$home/runs-hung")" "the run is still the one it started"
  rm -f "$home/hold-hung"
  wait_for_receipt "$live" "$home"
  out=$(FM_LIVE_POST_UPDATE_LAUNCHCTL=none run_sync "$home" hung)
  assert_contains "$out" "hung live $live: post-update command ran at" "the next sync records the run once it finished"
  assert_equals 1 "$(runs_of "$home/runs-hung")" "without running it again"
  pass "a sync following its own detached run stops at the bound with one STUCK line and leaves the run going"
}

test_detached_first_sighting_killed_then_failed_is_retried() {
  local home live out pid
  home=$(isolated_home)
  live=$(build_detached_live "$home" first)
  live_config "$home" "first $live post-update=detached $home/job-first.sh"
  advance_origin "$home" first C1
  : > "$home/hold-first"
  echo 3 > "$home/exit-first"
  bash -c '(set -m; FM_LIVE_POST_UPDATE_LAUNCHCTL=none FM_LIVE_POST_UPDATE_POLL_SECS=0.1 FM_HOME="$1" FM_ROOT_OVERRIDE="$2" \
    "$2/bin/fm-fleet-sync.sh" first >/dev/null 2>&1 & echo $! > "$1/sync.pid")' _ "$home" "$ROOT"
  pid=$(cat "$home/sync.pid")
  wait_for_line "$home/runs-first" 1
  kill -- "-$pid"
  rm -f "$home/hold-first"
  wait_for_receipt "$live" "$home"
  rm -f "$home/exit-first"
  out=$(FM_LIVE_POST_UPDATE_LAUNCHCTL=none FM_LIVE_POST_UPDATE_POLL_SECS=0.1 run_sync "$home" first)
  assert_contains "$out" "first live $live: post-update command ran" "the failed first run is retried, not seeded as deployed"
  assert_equals 2 "$(runs_of "$home/runs-first")" "the command ran again"
  pass "a first-sighting run whose sync was killed and which then failed is retried by the next sync"
}

test_detached_launch_lock_defers_then_is_taken_over() {
  local home live out rec
  home=$(isolated_home)
  live=$(build_detached_live "$home" locked)
  live_config "$home" "locked $live post-update=detached $home/job-locked.sh"
  run_sync "$home" locked >/dev/null
  advance_origin "$home" locked C1
  rec="$home/state/live-checkouts/$(printf '%s' "$(cd "$live" && pwd -P)" | git hash-object --stdin)"
  mkdir "$rec.job.lock"
  echo another-run > "$rec.job.lock/nonce"
  out=$(FM_LIVE_POST_UPDATE_LAUNCHCTL=none FM_LIVE_POST_UPDATE_POLL_SECS=0.1 run_sync "$home" locked)
  assert_contains "$out" "locked live $live: activating: post-update command already running (pid starting, since " \
    "a reservation whose sync is gone still holds until the start bound, since its runner may yet start"
  assert_equals 0 "$(runs_of "$home/runs-locked")" "no second launch starts under it"
  touch -t 202001010000 "$rec.job.lock"
  out=$(FM_LIVE_POST_UPDATE_LAUNCHCTL=none FM_LIVE_POST_UPDATE_POLL_SECS=0.1 run_sync "$home" locked)
  assert_contains "$out" "locked live $live: post-update command ran" "a launch lock older than the start bound is taken over"
  [ ! -e "$rec.job.lock" ] || fail "the launch lock is released once the run is up"
  assert_equals 1 "$(runs_of "$home/runs-locked")" "the command ran once"
  pass "a launch reservation defers the launch as activating until the start bound, and a stale one is taken over"
}

test_detached_runner_that_starts_too_late_runs_nothing() {
  local home rec
  home=$(isolated_home)
  rec="$home/rec"
  mkdir -p "$home/co"
  printf '%s\n' "echo ran >> '$home/late-runs'" > "$rec.job.cmd"
  printf 'declare -x FM_DETACH_TEST_MARK="x"\n' > "$rec.job.env"
  bash "$ROOT/bin/fm-live-post-update-job.sh" "$rec" late-nonce h1 "$home/co"
  assert_equals 0 "$(runs_of "$home/late-runs")" "a runner with no reservation runs nothing"
  [ ! -e "$rec.job" ] && [ ! -e "$rec.running" ] || fail "a runner with no reservation writes no receipt or running record"
  [ -e "$rec.job.env" ] || fail "a runner with no reservation leaves another run's inputs alone"
  mkdir "$rec.job.lock"
  echo other-nonce > "$rec.job.lock/nonce"
  bash "$ROOT/bin/fm-live-post-update-job.sh" "$rec" late-nonce h1 "$home/co"
  assert_equals 0 "$(runs_of "$home/late-runs")" "a runner whose reservation another run took over runs nothing"
  echo late-nonce > "$rec.job.lock/nonce"
  bash "$ROOT/bin/fm-live-post-update-job.sh" "$rec" late-nonce h1 "$home/co"
  assert_equals 1 "$(runs_of "$home/late-runs")" "the reserved run runs"
  [ ! -e "$rec.job.lock" ] || fail "the reserved run releases its reservation"
  assert_contains "$(cat "$rec.job")" "finished late-nonce h1 0 " "and writes its receipt"
  pass "a detached runner whose reservation is gone or another run's starts too late and runs nothing"
}

# wait_for_receipt <live> <home>: wait until the checkout's detached run wrote its receipt.
wait_for_receipt() {
  local rec i=0
  rec="$2/state/live-checkouts/$(printf '%s' "$(cd "$1" && pwd -P)" | git hash-object --stdin)"
  while [ ! -f "$rec.job" ] || [ -e "$rec.running" ]; do
    i=$((i + 1))
    [ "$i" -lt 200 ] || fail "no receipt at $rec.job"
    sleep 0.1
  done
}

test_scheduled_sync_is_a_singleton() {
  local home clone holder before
  home=$(isolated_home)
  clone=$(build_pair "$home" held)
  advance_origin "$home" held C1
  before=$(head_sha "$clone")
  mkdir -p "$home/state"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" bash -c \
    '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$2" || exit 1; : > "$3"; sleep 30' \
    _ "$ROOT" "$home/state/.fleet-sync-scheduled.lock" "$home/held-ready" &
  holder=$!
  local n=0
  while [ ! -e "$home/held-ready" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
  [ -e "$home/held-ready" ] || fail "the test could not hold the scheduled lock"
  run_scheduled "$home"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  assert_equals "$(head_sha "$clone")" "$before" "a run that finds the lock held syncs nothing"
  [ ! -e "$home/state/.fleet-sync-scheduled.log" ] || fail "a refused run must not replace the last log"
  pass "a scheduled run exits at once while another holds the singleton lock"
}

test_detached_clean_ancestor_recovers
test_detached_unique_commit_is_stuck_untouched
test_detached_clean_ancestor_with_diverged_local_default_is_stuck_untouched
test_dirty_is_stuck_untouched
test_non_default_branch_is_stuck_untouched
test_diverged_is_stuck_untouched
test_on_default_clean_behind_fast_forwards
test_already_current_unchanged
test_no_origin_skipped
test_local_only_skipped
test_unresolvable_registry_posture_skipped
test_single_project_by_bare_name_resolves
test_single_project_by_bare_name_ignores_cwd_shadow
test_single_project_by_projects_relative_name_resolves
test_single_project_by_projects_relative_name_ignores_cwd_shadow
test_single_project_unresolvable_name_still_skips
test_whole_fleet_form
test_fast_forward_temp_file_failure_is_reported_and_run_continues
test_bootstrap_relays_recovered_and_stuck
test_bootstrap_group_kill_lets_started_fast_forward_finish
test_interrupted_fast_forward_is_reported_with_recovery
test_interrupted_fast_forward_with_crlf_checkout_is_reported
test_interrupted_fast_forward_with_real_edit_stays_dirty
test_orphaned_stale_packed_refs_lock_recovers
test_live_packed_refs_lock_is_never_removed
test_live_git_cwd_in_clone_dir_blocks_removal
test_transient_packed_refs_lock_self_clears
test_non_signature_fetch_failure_is_not_retried
test_non_clone_dir_never_syncs_the_enclosing_repo
test_non_clone_dir_named_directly_never_syncs_the_enclosing_repo
test_broken_clone_is_stuck_not_skipped
test_symlinked_clone_still_syncs
test_live_checkout_fast_forwards_and_runs_post_update_once
test_expected_commit_ends_with_live_checks
test_live_checkout_first_sighting_records_without_running
test_live_checkout_failed_post_update_is_retried
test_dirty_live_checkout_is_stuck_untouched
test_held_lock_defers_live_checkout
test_firstmate_home_live_checkout_is_refused
test_live_checkouts_scoped_by_project_and_tilde
test_clone_root_named_by_another_spelling_still_syncs
test_failed_post_update_carries_its_output_tail
test_capture_starts_once_per_edit_state
test_capture_still_running_is_not_restarted
test_failed_capture_surfaces_when_edits_change
test_current_capture_edits_pend_without_a_wake
test_open_capture_pr_pends_instead_of_stuck
test_capture_start_off_waits_for_the_scheduled_capture
test_capture_start_off_fast_forwards_unless_paths_overlap
test_settle_capture_runs_for_capture_start_off
test_capture_merged_elsewhere_settles_and_fast_forwards
test_merged_elsewhere_settle_keeps_unlanded_edits
test_failed_ordinary_settle_wakes_once_and_is_not_rerun
test_capture_skips_edits_outside_its_dir
test_settle_capture_waits_then_settles_and_fast_forwards
test_settle_capture_failure_is_stuck
test_scheduled_interval_is_home_configurable
test_scheduled_sync_queues_new_stuck_lines_once
test_scheduled_sync_is_a_singleton
test_detached_post_update_runs_outside_the_sync
test_detached_post_update_outlives_a_killed_sync
test_detached_post_update_failure_is_stuck_and_retried
test_detached_post_update_uses_a_launchd_one_shot
test_detached_post_update_follow_is_bounded
test_detached_first_sighting_killed_then_failed_is_retried
test_detached_launch_lock_defers_then_is_taken_over
test_detached_runner_that_starts_too_late_runs_nothing
test_scheduled_stuck_episode_wakes_once
test_running_post_update_reports_activating
test_foreign_live_activation_reports_activating
test_foreign_activation_on_first_sighting_still_runs_after
test_dead_or_reused_running_pid_stays_stuck
test_prune_requires_landed_proof

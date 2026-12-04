#!/usr/bin/env bash
# Behavior tests for per-task GOTMPDIR support (fm-gotmp).
#
# fm-spawn gives each task a temp root /tmp/fm-<id>/ with Go's build temp nested at
# gotmp/, exports GOTMPDIR into the crewmate pane, and records tasktmp= in the task's
# meta. fm-teardown reads tasktmp= and removes the whole root on cleanup.
#
# These tests exercise fm-teardown directly as a subprocess against a fake FM_HOME/FM_ROOT
# built so the real script resolves into it, with stub helper scripts.
# The isolated fm-spawn subprocess in fm-kimi-harness.test.sh covers temp-root creation,
# metadata publication, and the pane environment export.
set -u

# This suite does not source tests/lib.sh, so exempt its teardown subprocess from
# the gate-lifecycle refusal (bin/fm-gate-refuse-lib.sh) the way lib.sh does for
# the rest of the suite: the no-mistakes gate runs this suite from a gate worktree,
# which the guard would otherwise refuse.
export FM_GATE_REFUSE_BYPASS=1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEARDOWN="$ROOT/bin/fm-teardown.sh"

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

pass() {
  printf 'ok - %s\n' "$1"
}

TMP_ROOT=

cleanup() {
  if [ -n "${TMP_ROOT:-}" ]; then
    rm -rf "$TMP_ROOT"
  fi
}
trap cleanup EXIT

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-gotmp-tests.XXXXXX")

# The siblings teardown requires, read from its own
# `for _teardown_source in ... do` list so that list stays the one source.
TEARDOWN_SOURCES=$(awk '
  /^for _teardown_source in/ { on = 1; next }
  on && /^do$/ { exit }
  on { gsub(/\\/, ""); for (i = 1; i <= NF; i++) print $i }
' "$TEARDOWN")
[ -n "$TEARDOWN_SOURCES" ] || fail "could not read the _teardown_source list from $TEARDOWN"

# Build a fake FM_HOME/FM_ROOT so the real fm-teardown.sh (symlinked in) resolves
# state and helper scripts inside it. Stub the helper scripts fm-teardown calls so no
# live tmux/treehouse/fleet state is touched. A nonexistent worktree path makes both
# `if [ -d "$WT" ]` guards skip, so teardown runs straight to the cleanup + state rm.
make_fake_root() {
  local id=$1 tasktmp=$2
  local fake="$TMP_ROOT/$id"
  mkdir -p "$fake/bin/backends" "$fake/state" "$fake/data"
  # Symlink the REAL teardown so the test exercises actual code, not a copy.
  ln -s "$TEARDOWN" "$fake/bin/fm-teardown.sh"
  # fm-backend.sh is real, while its adapter is stubbed so this temp-cleanup
  # test cannot depend on or mutate a host tmux server. Teardown still refuses
  # unless every sibling the real tmux adapter sources is present.
  ln -s "$ROOT/bin/fm-backend.sh" "$fake/bin/fm-backend.sh"
  cat > "$fake/bin/backends/tmux.sh" <<'SH'
fm_backend_tmux_kill() { return 0; }
SH
  # fm-guard.sh: stub (teardown calls it with `|| true`).
  cat > "$fake/bin/fm-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-guard.sh"
  # fm-fleet-sync.sh: stub (called for non-scout/non-local-only teardowns).
  cat > "$fake/bin/fm-fleet-sync.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-fleet-sync.sh"
  # fm-tasks-axi-lib.sh: stub (teardown sources it). Report no backend so the
  # fused backlog close is skipped and the follow-up echo takes the plain-message
  # path; there is no tasks-axi and no backlog in this fixture.
  cat > "$fake/bin/fm-tasks-axi-lib.sh" <<'SH'
FM_TASKS_AXI_MIN=0.2.6
fm_tasks_axi_backend() { printf 'markdown\n'; }
fm_tasks_axi_backend_available() { return 1; }
fm_tasks_axi_compatible() { return 1; }
fm_backlog_backend_manual() { return 1; }
SH
  # Every other sibling is the REAL file, derived rather than hand-kept so a
  # library teardown starts sourcing cannot break this fixture: each name in
  # teardown's own `_teardown_source` list, every bin/*-lib.sh (the libraries
  # those source from their own directory), and the two non-library helpers
  # teardown reaches (fm-afk-contract.sh, which fm-merge-authority-lib.sh
  # sources, and fm-inactive-reconcile.sh for the final ledger outcome).
  # The stubs above are already in place, so they are never replaced.
  local name path
  for name in $TEARDOWN_SOURCES fm-afk-contract.sh fm-inactive-reconcile.sh; do
    [ -e "$fake/bin/$name" ] || ln -s "$ROOT/bin/$name" "$fake/bin/$name"
  done
  for path in "$ROOT"/bin/*-lib.sh; do
    name=${path##*/}
    [ -e "$fake/bin/$name" ] || ln -s "$path" "$fake/bin/$name"
  done
  # Meta with a nonexistent worktree so the dirty/treehouse blocks skip.
  cat > "$fake/state/$id.meta" <<META
window=fakeses:fm-$id
worktree=$TMP_ROOT/nonexistent-worktree-$id
project=$TMP_ROOT/nonexistent-project-$id
harness=claude
kind=ship
mode=no-mistakes
yolo=off
tasktmp=$tasktmp
META
  printf '%s' "$fake"
}

# --- fm-teardown side (real subprocess) ---

test_teardown_removes_tasktmp_dir() {
  local id=td-rm-z2
  local task_tmp="$TMP_ROOT/fm-$id"
  mkdir -p "$task_tmp/gotmp"
  printf 'leftover\n' > "$task_tmp/gotmp/build-artifact"
  local fake
  fake=$(make_fake_root "$id" "$task_tmp")
  # Sanity: dir + contents exist before teardown.
  [ -d "$task_tmp/gotmp" ] || fail "precondition: gotmp missing before teardown"
  # Run the REAL teardown against the fake root.
  FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >/dev/null 2>&1 \
    || fail "teardown exited non-zero with a valid tasktmp"
  [ ! -e "$task_tmp" ] \
    || fail "teardown did not remove the tasktmp dir ($task_tmp still exists)"
  pass "fm-teardown removes the dir pointed to by tasktmp= in meta"
}

test_teardown_skips_gracefully_without_tasktmp() {
  # Backward compat: a meta from a pre-fix task has no tasktmp= line. Teardown must
  # not error and must not remove anything.
  local id=td-absent-z3
  local fake
  fake=$(make_fake_root "$id" "")
  # No tasktmp= line at all.
  cat > "$fake/state/$id.meta" <<META
window=fakeses:fm-$id
worktree=$TMP_ROOT/nonexistent-wt-$id
project=$TMP_ROOT/nonexistent-proj-$id
harness=claude
kind=ship
mode=no-mistakes
yolo=off
META
  FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >/dev/null 2>&1 \
    || fail "teardown exited non-zero when tasktmp= was absent"
  pass "fm-teardown skips gracefully when tasktmp= is absent (backward compat)"
}

test_teardown_skips_gracefully_when_dir_missing() {
  # tasktmp= points to a path that does not exist. Teardown must not error.
  local id=td-missing-z4
  local task_tmp="$TMP_ROOT/never-created-fm-$id"
  # Intentionally do NOT create $task_tmp.
  [ ! -e "$task_tmp" ] || fail "precondition: task_tmp should not exist yet"
  local fake
  fake=$(make_fake_root "$id" "$task_tmp")
  FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >/dev/null 2>&1 \
    || fail "teardown exited non-zero when tasktmp dir was missing"
  [ ! -e "$task_tmp" ] || fail "teardown created/left the tasktmp dir unexpectedly"
  pass "fm-teardown skips gracefully when tasktmp= points to a nonexistent dir"
}

test_teardown_removes_read_only_tasktmp_without_following_symlinks() {
  # A worker's scratch can hold directories it made read-only (a copied skills
  # tree, a Go module cache). Teardown must remove the whole temp root anyway,
  # while a symlink inside it to a read-only directory outside the root keeps
  # that outside directory's mode and contents.
  local id=td-ro-z5
  local task_tmp="$TMP_ROOT/fm-$id"
  local outside="$TMP_ROOT/outside-$id"
  mkdir -p "$task_tmp/home/skills/deep" "$task_tmp/locked" "$outside/keep"
  printf 'scratch\n' > "$task_tmp/home/skills/deep/file"
  printf 'precious\n' > "$outside/keep/file"
  ln -s "$outside" "$task_tmp/home/escape"
  ln -s "$outside/keep" "$task_tmp/escape-dir"
  chmod 500 "$outside/keep" "$outside"
  chmod 500 "$task_tmp/home/skills/deep" "$task_tmp/home/skills"
  chmod 000 "$task_tmp/locked"
  local fake rc=0
  fake=$(make_fake_root "$id" "$task_tmp")
  FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >"$TMP_ROOT/$id.out" 2>&1 || rc=$?
  local outside_mode keep_mode
  outside_mode=$(stat -c %a "$outside" 2>/dev/null || stat -f %Lp "$outside")
  keep_mode=$(stat -c %a "$outside/keep" 2>/dev/null || stat -f %Lp "$outside/keep")
  chmod 700 "$outside" "$outside/keep"
  [ "$rc" -eq 0 ] || fail "teardown exited $rc on a read-only tasktmp: $(cat "$TMP_ROOT/$id.out")"
  [ ! -e "$task_tmp" ] && [ ! -L "$task_tmp" ] \
    || fail "teardown left the read-only tasktmp dir behind"
  [ "$outside_mode" = 500 ] && [ "$keep_mode" = 500 ] \
    || fail "teardown changed a directory outside the tasktmp through a symlink (modes $outside_mode $keep_mode)"
  [ "$(cat "$outside/keep/file")" = precious ] \
    || fail "teardown touched a file outside the tasktmp through a symlink"
  pass "fm-teardown removes a read-only tasktmp and never follows its symlinks out"
}

test_teardown_does_not_chmod_unvalidated_tasktmp() {
  # A tasktmp= value that is not this task's fm-<id> root is not task-owned
  # scratch, so teardown must not widen its permissions.
  local id=td-foreign-z6
  local task_tmp="$TMP_ROOT/someone-else-$id"
  mkdir -p "$task_tmp/locked"
  printf 'theirs\n' > "$task_tmp/locked/file"
  chmod 500 "$task_tmp/locked"
  local fake
  fake=$(make_fake_root "$id" "$task_tmp")
  FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >/dev/null 2>&1 || true
  local mode
  mode=$(stat -c %a "$task_tmp/locked" 2>/dev/null || stat -f %Lp "$task_tmp/locked")
  chmod 700 "$task_tmp/locked" 2>/dev/null || true
  [ "$mode" = 500 ] || fail "teardown widened permissions under an unvalidated tasktmp (mode $mode)"
  pass "fm-teardown leaves permissions alone under a tasktmp that is not fm-<id>"
}

test_teardown_does_not_chmod_through_a_symlinked_tasktmp() {
  # A tasktmp= root that is itself a symlink, even one named fm-<id>, is not a
  # validated scratch root, so teardown must not widen what it points at.
  local id=td-symroot-z7
  local task_tmp="$TMP_ROOT/fm-$id"
  local outside="$TMP_ROOT/outside-$id"
  mkdir -p "$outside/locked"
  printf 'precious\n' > "$outside/locked/file"
  chmod 500 "$outside/locked"
  ln -s "$outside" "$task_tmp"
  local fake
  fake=$(make_fake_root "$id" "$task_tmp")
  FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >/dev/null 2>&1 || true
  local mode
  mode=$(stat -c %a "$outside/locked" 2>/dev/null || stat -f %Lp "$outside/locked")
  chmod 700 "$outside/locked"
  [ "$mode" = 500 ] || fail "teardown widened permissions through a symlinked tasktmp (mode $mode)"
  [ "$(cat "$outside/locked/file")" = precious ] || fail "teardown touched a file through a symlinked tasktmp"
  pass "fm-teardown never widens permissions through a symlinked fm-<id> tasktmp"
}

test_teardown_removes_tasktmp_dir
test_teardown_removes_read_only_tasktmp_without_following_symlinks
test_teardown_does_not_chmod_through_a_symlinked_tasktmp
test_teardown_does_not_chmod_unvalidated_tasktmp
test_teardown_skips_gracefully_without_tasktmp
test_teardown_skips_gracefully_when_dir_missing

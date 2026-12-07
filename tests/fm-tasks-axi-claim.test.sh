#!/usr/bin/env bash
# Behavior tests for bin/fm-tasks-axi.sh's shared writes and claims (fork
# patch, docs/fork-decisions/2026-12-07-backlog-claim-and-safe-writes.md):
# operators beside the helm take a queued row with `claim`, give it back with
# `release`, and close it with `done --claim`; done, close and unhold refuse a
# row held for the captain or a secondmate forwarding row; and every write
# retries while tasks-axi's own backlog lock is busy.
#
# The four proofs the change was asked for each have a case here:
#   1. a claim and a real bin/fm-spawn.sh of one row leave exactly one owner,
#      in both orders and with the claim landing inside spawn's race window;
#   2. a session whose claim ended cannot release or close a newer claim;
#   3. a captain answer survives concurrent edits and a busy backlog lock;
#   4. done on a captain-held row is refused.
# Every case runs the real tasks-axi against a real markdown backlog.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset TASKS_AXI_FILE TASKS_AXI_BACKEND FM_HOME FM_ROOT_OVERRIDE \
  FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE \
  FM_TASKS_AXI_CALLER FM_TASKS_AXI_LOCK_ATTEMPTS FM_TASKS_AXI_OWNER_LOCK_SECS

TMP_ROOT=$(fm_test_tmproot fm-tasks-axi-claim)
cd "$TMP_ROOT" || exit 1

command -v tasks-axi >/dev/null 2>&1 || {
  printf 'ok - skipped (tasks-axi is not installed)\n'
  exit 0
}
command -v jq >/dev/null 2>&1 || {
  printf 'ok - skipped (jq is not installed)\n'
  exit 0
}
TASKS_AXI_BIN=$(command -v tasks-axi)

# --- fixture ----------------------------------------------------------------

# A home with a real markdown backlog. With task ids, each gets a brief, and
# the home gets a project clone, a pooled worktree and the stubs a real spawn
# shells out to, as tests/fm-backlog-atomicity.test.sh builds them.
make_home() {  # <name> [task-id...]
  local name=$1 case_dir home fakebin id
  shift
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  fakebin=$(fm_fakebin "$case_dir")
  mkdir -p "$home/state" "$home/config" "$home/data" "$home/projects"
  touch "$home/state/.last-watcher-beat"
  printf '%s\n' claude > "$home/config/crew-harness"
  printf '%s\n' '## In flight' '' '## Queued' '' '## Done' > "$home/data/backlog.md"
  fm_test_tasks_toml "$home/.tasks.toml"
  [ "$#" -gt 0 ] || { printf '%s\n' "$case_dir"; return 0; }
  for id in "$@"; do
    mkdir -p "$home/data/$id"
    cat > "$home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Exercise a claim racing the dispatch of $id.

## Firstmate spec
Verify one owner.

# Definition of done
Delivery contract: mode=no-mistakes
EOF
  done
  # tmux new-window is the launch, which spawn runs while it holds the task
  # record lock; SPAWN_PAUSE_DIR, when set, parks it there until released.
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
window_file="$(dirname "$0")/.spawn-window"
case "$*" in *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;; esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows) [ ! -s "$window_file" ] || cat "$window_file"; exit 0 ;;
  new-window)
    if [ -n "${SPAWN_PAUSE_DIR:-}" ]; then
      : > "$SPAWN_PAUSE_DIR/spawn-launching"
      n=0
      while [ ! -e "$SPAWN_PAUSE_DIR/spawn-go" ] && [ "$n" -lt 600 ]; do sleep 0.1; n=$((n + 1)); done
    fi
    name=
    previous=
    for arg in "$@"; do
      [ "$previous" = -n ] && name=$arg
      previous=$arg
    done
    grep -Fqx -- "$name" "$window_file" 2>/dev/null || printf '%s\n' "$name" >> "$window_file"
    exit 0 ;;
  kill-window)
    target=
    previous=
    for arg in "$@"; do
      [ "$previous" = -t ] && target=$arg
      previous=$arg
    done
    target=${target##*:}
    target=${target#=}
    grep -Fvx -- "$target" "$window_file" 2>/dev/null > "$window_file.tmp" || true
    mv "$window_file.tmp" "$window_file"
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse gh gh-axi no-mistakes
  fm_git_init_commit "$home/projects/project"
  fm_git_add_origin "$home/projects/project" "$case_dir/project.origin.git"
  git -C "$home/projects/project" worktree add --quiet -b pooled "$case_dir/wt"
  printf '%s\n' "$case_dir"
}

home_of() { printf '%s/home\n' "$1"; }

# The wrapper as an operator runs it, from anywhere.
fta() {  # <case-dir> <args...>
  local case_dir=$1
  shift
  (cd "$TMP_ROOT" && FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$(home_of "$case_dir")" "$ROOT/bin/fm-tasks-axi.sh" "$@")
}

# The wrapper with a tasks-axi shim first on PATH: CLAIM_PAUSE_DIR, when set,
# parks a `hold` (the claim's first write, made under both locks) until
# released, so a spawn can be started inside the claim.
fta_paused() {  # <case-dir> <pause-dir> <args...>
  local case_dir=$1 pause=$2
  shift 2
  (cd "$TMP_ROOT" && PATH="$case_dir/claimbin:$PATH" CLAIM_PAUSE_DIR="$pause" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$(home_of "$case_dir")" "$ROOT/bin/fm-tasks-axi.sh" "$@")
}

make_claim_shim() {  # <case-dir>
  mkdir -p "$1/claimbin"
  cat > "$1/claimbin/tasks-axi" <<'SH'
#!/usr/bin/env bash
# A spawn's preflight reads its row with a plain `show` (its domain read adds
# --full); SPAWN_PROBE_DIR marks that read, so a test knows the spawn has
# judged the row ready before the claim writes.
if [ "${1:-}" = show ] && [ -n "${SPAWN_PROBE_DIR:-}" ]; then
  case " $* " in
    *" --full "*) ;;
    *)
      # Read first, then mark, so the mark means the read is done.
      rc=0
      "$REAL_TASKS_AXI" "$@" || rc=$?
      : > "$SPAWN_PROBE_DIR/spawn-probed"
      exit "$rc"
      ;;
  esac
fi
if [ "${1:-}" = hold ] && [ -n "${CLAIM_PAUSE_DIR:-}" ] && [ ! -e "$CLAIM_PAUSE_DIR/claim-paused" ]; then
  : > "$CLAIM_PAUSE_DIR/claim-paused"
  n=0
  while [ ! -e "$CLAIM_PAUSE_DIR/claim-go" ] && [ "$n" -lt 600 ]; do sleep 0.1; n=$((n + 1)); done
fi
exec "$REAL_TASKS_AXI" "$@"
SH
  chmod +x "$1/claimbin/tasks-axi"
}

run_spawn() {  # <case-dir> <id>
  local case_dir=$1 id=$2
  mkdir -p "$case_dir/user-home"
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$(home_of "$case_dir")" HOME="$case_dir/user-home" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$case_dir/wt" TMUX="fake,1,0" \
    CLAUDE_CONFIG_DIR='' PATH="$case_dir/fakebin:$PATH" \
    "$ROOT/bin/fm-spawn.sh" "$id" "$(home_of "$case_dir")/projects/project" --mode no-mistakes --yolo off 2>&1
}

run_captain() {  # <case-dir> <args...>
  local home
  home=$(home_of "$1")
  shift
  (cd "$TMP_ROOT" && FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-captain-hold.sh" "$@")
}

# One row's line and body as the backlog file holds it.
row_block() {  # <case-dir> <id>
  awk -v id="$2" '
    /^- \[[ x]\] / { show = (index($0, "] " id " - ") > 0) }
    /^##/ { show = 0 }
    show' "$(home_of "$1")/data/backlog.md"
}

field() {  # <case-dir> <id> <field>
  fta "$1" show "$2" | sed -n "s/^  $3: //p" | head -1 | sed 's/^"//; s/"$//'
}

wait_for() {  # <path> <what>
  local n=0
  while [ ! -e "$1" ]; do
    n=$((n + 1))
    [ "$n" -lt 600 ] || fail "timed out waiting for $2"
    sleep 0.1
  done
}

claim_gen() {  # <claim output>
  printf '%s\n' "$1" | sed -n 's/.* generation \(c[0-9]*\.[0-9a-f]*\)$/\1/p'
}

# --- claim and release ------------------------------------------------------

test_claim_records_and_release_returns_the_row() {
  local case_dir out gen json
  case_dir=$(make_home basics)
  fta "$case_dir" add w1 'Build the widget' --kind ship --body 'The spec.' >/dev/null || fail "fixture: add w1"
  out=$(fta "$case_dir" claim w1 --by t3:thread-1) || fail "claim of a queued row failed: $out"
  gen=$(claim_gen "$out")
  [[ "$gen" =~ ^c[0-9]+\.[0-9a-f]{8}$ ]] || fail "claim printed no generation: $out"
  assert_contains "$out" "ok: claimed w1 by t3:thread-1 at " "claim did not report the claim"
  assert_equals "queued" "$(field "$case_dir" w1 state)" "a claimed row must stay queued"
  assert_equals "yes" "$(field "$case_dir" w1 held)" "a claimed row must be held"
  assert_equals "external" "$(field "$case_dir" w1 hold_kind)" "a claim is an external hold"
  assert_equals "claimed by t3:thread-1" "$(field "$case_dir" w1 hold_reason)" "the claim hold names its operator"
  assert_equals "-" "$(field "$case_dir" w1 hold_until)" "a claim hold carries no date"
  row_block "$case_dir" w1 | grep -Eq "^  Claimed-by: t3:thread-1 [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z $gen\$" \
    || fail "the row carries no Claimed-by line with the generation: $(row_block "$case_dir" w1)"
  out=$(fta "$case_dir" ready)
  assert_not_contains "$out" "w1" "a claimed row must not be ready work"

  out=$(fta "$case_dir" claim w1 --by t3:thread-1) || fail "a repeat claim by the same operator failed: $out"
  assert_contains "$out" "already claimed by t3:thread-1" "a repeat claim must report the live claim"
  assert_contains "$out" "$gen" "a repeat claim must print the live generation"
  if out=$(fta "$case_dir" claim w1 --by cade 2>&1); then fail "a second operator claimed a claimed row"; fi
  assert_contains "$out" "already claimed by t3:thread-1" "the refusal must name the owner"

  json=$(fta "$case_dir" release w1 --claim "$gen" --json) || fail "release with the live generation failed: $json"
  assert_equals "released" "$(printf '%s' "$json" | jq -r .action)" "release --json must report the release"
  assert_equals "no" "$(field "$case_dir" w1 held)" "a released row must be unheld"
  row_block "$case_dir" w1 | grep -q 'Claimed-by:' && fail "release left the Claimed-by line"
  assert_contains "$(fta "$case_dir" ready)" "w1" "a released row must be ready work again"

  # A dated hold that has lapsed is ready work; the claim's hold replaces it.
  fta "$case_dir" hold w1 --kind future --until 2020-01-01 --reason 'back after the sale' >/dev/null || fail "fixture: lapsed hold"
  json=$(fta "$case_dir" claim w1 --by cade --json) || fail "claim --json failed: $json"
  assert_equals "yes -" "$(field "$case_dir" w1 held) $(field "$case_dir" w1 hold_until)" "a claim over a lapsed hold must hold the row undated"
  assert_equals "cade" "$(printf '%s' "$json" | jq -r .claim.by)" "claim --json must name the operator"
  [[ "$(printf '%s' "$json" | jq -r .claim.generation)" =~ ^c[0-9]+\.[0-9a-f]{8}$ ]] \
    || fail "claim --json must carry the generation: $json"
  pass "claim holds a row for one operator with a dated generation, and release gives it back"
}

test_claim_refuses_helm_only_rows() {
  local case_dir out id
  case_dir=$(make_home refusals)
  fta "$case_dir" add live-meta 'Live worker row' --kind ship >/dev/null
  fm_write_meta "$(home_of "$case_dir")/state/live-meta.meta" "window=firstmate:fm-live-meta" "kind=ship"
  fta "$case_dir" add his-call 'His call' --kind ship >/dev/null
  run_captain "$case_dir" hold his-call --reason 'pick a day' --kind reversible >/dev/null || fail "fixture: captain hold"
  fta "$case_dir" add his-step 'His step' --kind task --owner arjun >/dev/null
  fta "$case_dir" add an-idea 'An idea' --kind idea >/dev/null
  fta "$case_dir" add ops-row 'Fleet update round' --kind ops >/dev/null
  fta "$case_dir" add noticed-kept-checkout-x 'Discard a kept checkout' --kind noticed >/dev/null
  fta "$case_dir" add audit-step 'Audit helm step' --kind task --body 'Helm-only: audit helm walk' >/dev/null
  fta "$case_dir" add sweep-weekly 'Weekly sweep' --kind task >/dev/null
  printf '# scheduled sweeps\nsweep-*\n' > "$(home_of "$case_dir")/config/claim-helm-only"
  (cd "$(home_of "$case_dir")" && tasks-axi add fwd-row 'Handed off to secondmate mate1: work' --kind ship \
    --body $'Handed off to: mate1\n\nOwner: fleet' >/dev/null && tasks-axi hold fwd-row --kind external --reason 'handed off' >/dev/null) \
    || fail "fixture: forwarding row"
  fta "$case_dir" add dated 'Dated row' --kind task >/dev/null
  fta "$case_dir" hold dated --kind future --until 2099-01-01 --reason later >/dev/null
  fta "$case_dir" add in-flight 'Started row' --kind task >/dev/null
  fta "$case_dir" start in-flight >/dev/null
  fta "$case_dir" add blocked 'Blocked row' --kind task >/dev/null
  fta "$case_dir" block blocked --by dated >/dev/null
  for id in live-meta his-call his-step an-idea ops-row noticed-kept-checkout-x audit-step sweep-weekly fwd-row dated in-flight blocked; do
    if out=$(fta "$case_dir" claim "$id" --by cade 2>&1); then
      fail "claim took the helm-only or unready row $id: $out"
    fi
    [ "$(field "$case_dir" "$id" hold_reason)" != "claimed by cade" ] || fail "a refused claim still held $id"
  done
  assert_contains "$(fta "$case_dir" claim live-meta --by cade 2>&1)" "live task record" "a row with a task record names why"
  assert_contains "$(fta "$case_dir" claim his-call --by cade 2>&1)" "held for the captain" "a captain call names why"
  assert_contains "$(fta "$case_dir" claim fwd-row --by cade 2>&1)" "forwarding row" "a forwarding row names why"
  assert_contains "$(fta "$case_dir" claim sweep-weekly --by cade 2>&1)" "claim-helm-only" "a configured id names its glob"
  if out=$(fta "$case_dir" claim dated --by 'bob' 2>&1); then fail "claim took an unknown operator name"; fi
  assert_contains "$out" "cade, t3:<thread id> or claude:<session id>" "an unknown operator is refused by name"
  if out=$(fta "$case_dir" hold dated --kind future --until 2099-01-02 --reason 'claimed by me' 2>&1); then
    fail "a plain hold wrote a claim's reason"
  fi
  pass "claim refuses helm-only, unready and unnamed-operator rows, and a hold cannot forge a claim"
}

# --- proof 1: claim and spawn ------------------------------------------------

# A claim that lands first: spawn refuses the row before it opens anything.
test_proof1_claim_then_spawn() {
  local case_dir home out rc=0
  case_dir=$(make_home p1-claim-first race1)
  home=$(home_of "$case_dir")
  fta "$case_dir" add race1 'Race one' --kind ship --repo project >/dev/null
  fta "$case_dir" claim race1 --by t3:a >/dev/null || fail "fixture: claim"
  out=$(run_spawn "$case_dir" race1) || rc=$?
  [ "$rc" -ne 0 ] || fail "spawn dispatched a claimed row: $out"
  [ ! -e "$home/state/race1.meta" ] || fail "spawn left a task record on a claimed row"
  assert_equals "claimed by t3:a" "$(field "$case_dir" race1 hold_reason)" "the claim must survive the refused spawn"
  assert_equals "queued" "$(field "$case_dir" race1 state)" "the claimed row must stay queued"
  pass "proof 1a: a spawn after a claim is refused and the claim stands"
}

# A spawn that holds the task record lock first: the claim cannot slip in,
# and once the spawn lands the row is in flight and the claim refuses it.
test_proof1_spawn_then_claim() {
  local case_dir home pause out rc=0 spawn_pid
  case_dir=$(make_home p1-spawn-first race2)
  home=$(home_of "$case_dir")
  pause="$case_dir/pause"
  mkdir -p "$pause"
  fta "$case_dir" add race2 'Race two' --kind ship --repo project >/dev/null
  SPAWN_PAUSE_DIR="$pause" run_spawn "$case_dir" race2 > "$case_dir/spawn.out" 2>&1 &
  spawn_pid=$!
  wait_for "$pause/spawn-launching" "the spawn to reach its launch"
  out=$(FM_TASKS_AXI_OWNER_LOCK_SECS=2 fta "$case_dir" claim race2 --by cade 2>&1) && fail "a claim landed inside a spawn: $out"
  assert_contains "$out" "task record lock for race2 was not freed" "the claim must wait on the spawn's lock and refuse"
  : > "$pause/spawn-go"
  wait "$spawn_pid" || rc=$?
  [ "$rc" -eq 0 ] || fail "the spawn failed: $(cat "$case_dir/spawn.out")"
  [ -e "$home/state/race2.meta" ] || fail "the spawn left no task record"
  assert_equals "in_flight" "$(field "$case_dir" race2 state)" "the spawned row must be in flight"
  out=$(fta "$case_dir" claim race2 --by cade 2>&1) && fail "a claim took a spawned row: $out"
  assert_equals "-" "$(field "$case_dir" race2 hold_reason)" "a spawned row must carry no claim"
  pass "proof 1b: a claim during a spawn waits, refuses, and the spawn alone owns the row"
}

# The race window: the spawn read the row as ready before the claim's write,
# and reaches the task record lock while the claim holds it. The claim lands;
# the spawn reads the row again under that lock and stops before any launch.
test_proof1_claim_inside_spawn_window() {
  local case_dir home pause out rc=0 claim_pid spawn_pid claim_out
  case_dir=$(make_home p1-window race3)
  home=$(home_of "$case_dir")
  pause="$case_dir/pause"
  mkdir -p "$pause"
  make_claim_shim "$case_dir"
  fta "$case_dir" add race3 'Race three' --kind ship --repo project >/dev/null
  fta_paused "$case_dir" "$pause" claim race3 --by claude:s1 > "$case_dir/claim.out" 2>&1 &
  claim_pid=$!
  wait_for "$pause/claim-paused" "the claim to hold both locks"
  SPAWN_PROBE_DIR="$pause" REAL_TASKS_AXI="$TASKS_AXI_BIN" PATH="$case_dir/claimbin:$PATH" \
    run_spawn "$case_dir" race3 > "$case_dir/spawn.out" 2>&1 &
  spawn_pid=$!
  # The spawn's preflight reads the row while it is still unheld and passes;
  # from there it goes on to the task record lock the claim holds.
  wait_for "$pause/spawn-probed" "the spawn to read the row as ready"
  : > "$pause/claim-go"
  wait "$claim_pid" || fail "the claim failed: $(cat "$case_dir/claim.out")"
  claim_out=$(cat "$case_dir/claim.out")
  assert_contains "$claim_out" "ok: claimed race3 by claude:s1" "the claim must land"
  wait "$spawn_pid" || rc=$?
  out=$(cat "$case_dir/spawn.out")
  [ "$rc" -ne 0 ] || fail "the spawn dispatched a row claimed inside its window: $out"
  assert_not_contains "$out" "refusing before creating" "the spawn must pass its preflight, so the window is the one tested"
  assert_contains "$out" "became queued yes no while this spawn waited for its task record lock" "the spawn must read the row again under the lock and refuse the claimed row"
  [ ! -s "$case_dir/fakebin/.spawn-window" ] || fail "the refused spawn launched a worker: $(cat "$case_dir/fakebin/.spawn-window")"
  [ ! -e "$home/state/race3.meta" ] || fail "the refused spawn left a task record"
  assert_equals "queued" "$(field "$case_dir" race3 state)" "the claimed row must stay queued"
  assert_equals "claimed by claude:s1" "$(field "$case_dir" race3 hold_reason)" "the claim must stand"
  pass "proof 1c: a claim inside the spawn's window wins and the spawn stops before any launch: one owner"
}

# --- proof 2: a stale claim cannot act ----------------------------------------

test_proof2_stale_generation_refused() {
  local case_dir out old new
  case_dir=$(make_home p2)
  fta "$case_dir" add s1 'Stale owner row' --kind task >/dev/null
  old=$(claim_gen "$(fta "$case_dir" claim s1 --by t3:old)")
  fta "$case_dir" release s1 --claim "$old" >/dev/null || fail "fixture: release"
  new=$(claim_gen "$(fta "$case_dir" claim s1 --by t3:new)")
  [ -n "$new" ] && [ "$new" != "$old" ] || fail "a new claim must mint a new generation ($old, $new)"
  for verb in release "done" close rm; do
    case "$verb" in
      release) out=$(fta "$case_dir" release s1 --claim "$old" 2>&1) ;;
      rm) out=$(fta "$case_dir" rm s1 --claim "$old" 2>&1) ;;
      *) out=$(fta "$case_dir" "$verb" s1 --claim "$old" --pr https://github.com/o/r/pull/9 2>&1) ;;
    esac && fail "$verb with an earlier generation acted on a newer claim: $out"
    assert_contains "$out" "names an earlier claim" "$verb must say the claim is not this session's"
  done
  for verb in "done" unhold; do
    out=$(fta "$case_dir" "$verb" s1 2>&1) && fail "$verb without the generation acted on a claimed row: $out"
  done
  # A flag before the id, or tasks-axi's `task` prefix, cannot slip past the checks.
  out=$(fta "$case_dir" "done" --json s1 --claim "$old" --pr https://github.com/o/r/pull/9 2>&1) \
    && fail "done with a flag before the id skipped the claim checks: $out"
  out=$(fta "$case_dir" task "done" s1 --pr https://github.com/o/r/pull/9 2>&1) \
    && fail "task done skipped the claim checks: $out"
  assert_contains "$out" "is claimed by t3:new" "task done must meet the claim check"
  out=$(run_captain "$case_dir" hold s1 --reason 'which way?' --kind reversible 2>&1) \
    && fail "a captain hold replaced a live claim: $out"
  assert_contains "$out" "claimed by t3:new" "the captain hold must name the claim it refuses to end"
  out=$(fta "$case_dir" hold s1 --kind future --until 2099-01-01 --reason x 2>&1) && fail "hold replaced a live claim: $out"
  out=$(fta "$case_dir" start s1 2>&1) && fail "start moved a claimed row in flight: $out"
  out=$(fta "$case_dir" update s1 --body $'new body\n\nClaimed-by: t3:old 2026-01-01T00:00:00Z '"$old" 2>&1) \
    && fail "an update body forged a Claimed-by line: $out"
  assert_equals "claimed by t3:new" "$(field "$case_dir" s1 hold_reason)" "the newer claim must still hold the row"
  out=$(fta "$case_dir" "done" s1 --claim "$new" 2>&1) && fail "an operator done closed without its result link"
  out=$(fta "$case_dir" "done" s1 --claim "$new" --pr https://github.com/o/r/pull/10) || fail "done with the live generation failed: $out"
  assert_equals "done" "$(field "$case_dir" s1 state)" "the live claim's done must close the row"
  assert_equals "no" "$(field "$case_dir" s1 held)" "an operator's done must lift the claim hold"
  row_block "$case_dir" s1 | grep -q 'https://github.com/o/r/pull/10' || fail "the operator's done must record its PR link"
  row_block "$case_dir" s1 | grep -Eq "^  Closed-by: t3:new [0-9T:-]+Z $new\$" \
    || fail "the operator's done must record who closed it: $(row_block "$case_dir" s1)"
  ! row_block "$case_dir" s1 | grep -q 'Claimed-by:' || fail "a closed claim must leave no Claimed-by line for a reopen to revive"
  pass "proof 2: an earlier generation cannot release, close or remove a newer claim; the live one closes with its link"
}

# --- proof 3: a captain answer survives concurrent edits -----------------------

test_proof3_answer_survives_concurrent_edits() {
  local case_dir home lock decision out pids i rc=0
  case_dir=$(make_home p3)
  home=$(home_of "$case_dir")
  lock="$home/data/backlog.md.lock"
  fta "$case_dir" add call1 'Pick the launch day' --kind task >/dev/null
  run_captain "$case_dir" hold call1 --reason 'which day?' --kind reversible >/dev/null || fail "fixture: hold"
  for i in 1 2 3 4; do fta "$case_dir" add "other$i" "Other row $i" --kind task >/dev/null; done
  decision="$case_dir/decision.txt"
  printf 'Tuesday, after the stock lands.\n' > "$decision"

  # Without the retry, one answer meeting a lock busy past tasks-axi's own
  # wait fails: that is the failure the retry exists for. The lock stays
  # busy until that run ends.
  : > "$lock"
  if FM_TASKS_AXI_LOCK_ATTEMPTS=1 run_captain "$case_dir" answer call1 --decision-file "$decision" > "$case_dir/no-retry.out" 2>&1; then
    fail "the answer passed a busy lock without retrying; the repro is void"
  fi
  rm -f "$lock"
  assert_equals "queued" "$(field "$case_dir" call1 state)" "a refused answer must leave the call open"

  # With it, the same answer lands while the lock is busy and other writers
  # edit this row's fields and other rows through the wrapper. Every
  # tasks-axi here runs through a shim that marks a LOCKED refusal, and the
  # lock frees only once a write has met it, so the retry is what lands.
  mkdir -p "$case_dir/lockbin"
  cat > "$case_dir/lockbin/tasks-axi" <<'SH'
#!/usr/bin/env bash
rc=0
out=$("$REAL_TASKS_AXI" "$@") || rc=$?
case "$out" in *"code: LOCKED"*) : > "$LOCK_SEEN_DIR/saw-locked" ;; esac
[ -z "$out" ] || printf '%s\n' "$out"
exit "$rc"
SH
  chmod +x "$case_dir/lockbin/tasks-axi"
  export REAL_TASKS_AXI="$TASKS_AXI_BIN" LOCK_SEEN_DIR="$case_dir"
  PATH="$case_dir/lockbin:$PATH"
  : > "$lock"
  ( wait_for "$case_dir/saw-locked" "a write to meet the busy lock"; rm -f "$lock" ) &
  pids=()
  for i in 1 2 3 4; do
    fta "$case_dir" due "other$i" "2099-0$i-01" > "$case_dir/due$i.out" 2>&1 &
    pids+=("$!")
  done
  fta "$case_dir" batch call1 place:office > "$case_dir/batch.out" 2>&1 &
  pids+=("$!")
  run_captain "$case_dir" answer call1 --decision-file "$decision" > "$case_dir/answer.out" 2>&1 || rc=$?
  for i in "${pids[@]}"; do wait "$i" || fail "a concurrent edit failed: $(cat "$case_dir"/*.out)"; done
  wait
  PATH=${PATH#"$case_dir/lockbin:"}
  unset REAL_TASKS_AXI LOCK_SEEN_DIR
  [ -e "$case_dir/saw-locked" ] || fail "no write met the busy lock, so the retry was not exercised"
  [ "$rc" -eq 0 ] || fail "the captain answer failed under concurrent edits: $(cat "$case_dir/answer.out")"
  assert_equals "done" "$(field "$case_dir" call1 state)" "the answer must close the call"
  out=$(row_block "$case_dir" call1)
  assert_contains "$out" "Tuesday, after the stock lands." "the captain's words must survive the concurrent edits"
  assert_contains "$out" "Batch: place:office" "the concurrent edit of the call must survive too"
  for i in 1 2 3 4; do
    assert_equals "2099-0$i-01" "$(fta "$case_dir" due "other$i")" "the concurrent edit of other$i must land"
  done
  pass "proof 3: a captain answer lands through a busy lock and concurrent edits, and keeps their writes"
}

# --- proof 4: done on a captain-held row is refused ---------------------------

test_proof4_captain_held_close_refused() {
  local case_dir home out decision
  case_dir=$(make_home p4)
  home=$(home_of "$case_dir")
  fta "$case_dir" add call2 'Approve the price' --kind task >/dev/null
  run_captain "$case_dir" hold call2 --reason 'approve?' --kind arjun-only >/dev/null || fail "fixture: hold"
  for verb in "done" close unhold; do
    out=$(fta "$case_dir" "$verb" call2 2>&1) && fail "$verb closed or lifted a captain-held row: $out"
    assert_contains "$out" "held for the captain" "$verb must name the captain hold"
  done
  assert_equals "captain" "$(field "$case_dir" call2 hold_kind)" "the refused writes must leave the call held"
  assert_equals "queued" "$(field "$case_dir" call2 state)" "the refused writes must leave the call open"
  # His answer still closes it, through the script that owns his calls.
  decision="$case_dir/decision.txt"
  printf 'Yes, approve it.\n' > "$decision"
  run_captain "$case_dir" answer call2 --decision-file "$decision" >/dev/null || fail "the captain's answer could not close his call"
  assert_equals "done" "$(field "$case_dir" call2 state)" "the answer must close the call"

  # A forwarding row closes only through the close that owns it.
  (cd "$home" && tasks-axi add fwd 'Handed off to secondmate mate1: work' --kind ship \
    --body $'Handed off to: mate1\n\nOwner: fleet' >/dev/null && tasks-axi hold fwd --kind external --reason 'handed off' >/dev/null) \
    || fail "fixture: forwarding row"
  out=$(fta "$case_dir" "done" fwd 2>&1) && fail "done closed a forwarding row: $out"
  assert_contains "$out" "forwarding row" "done must name the forwarding row"
  FM_TASKS_AXI_CALLER=fm-inbox fta "$case_dir" "done" fwd --no-prune >/dev/null \
    || fail "the forwarding close that owns the row was refused"
  pass "proof 4: done, close and unhold refuse a captain-held row and a forwarding row; their owners still close them"
}

# --- the fleet snapshot publishes the claim ---------------------------------

snapshot() {  # <case-dir> [now]
  (cd "$TMP_ROOT" && FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$(home_of "$1")" FM_SNAPSHOT_NOW="${2:-}" \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
}

test_snapshot_publishes_claim() {
  local case_dir home json gen at
  case_dir=$(make_home snapshot)
  home=$(home_of "$case_dir")
  fta "$case_dir" add c1 'Claimed work' --kind ship >/dev/null
  fta "$case_dir" add o1 'Outside wait' --kind ship >/dev/null
  fta "$case_dir" hold o1 --kind external --until 2099-01-01 --reason 'waiting on the vendor' >/dev/null
  gen=$(claim_gen "$(fta "$case_dir" claim c1 --by t3:thread-7)")
  at=$(row_block "$case_dir" c1 | sed -n 's/^  Claimed-by: t3:thread-7 \([^ ]*\) .*/\1/p')
  json=$(snapshot "$case_dir") || fail "the snapshot failed"
  assert_equals "t3:thread-7 $at $gen false" \
    "$(printf '%s' "$json" | jq -r '.backlog.records[] | select(.id == "c1") | "\(.claim.by) \(.claim.at) \(.claim.generation) \(.claim.stale)"')" \
    "the snapshot must publish the claim"
  assert_equals "null null" "$(printf '%s' "$json" | jq -r '.backlog.records[] | select(.id == "o1") | "\(.claim) \(.claim_reconcile)"')" \
    "an outside wait must not read as a claim"
  json=$(cd "$TMP_ROOT" && FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" "$ROOT/bin/fm-progress.sh" --json) \
    || fail "the progress projection failed"
  assert_equals "c1 t3:thread-7 $at $gen Claimed work" \
    "$(printf '%s' "$json" | jq -r '.claims | map("\(.id) \(.by) \(.at) \(.generation) \(.title)") | join(";")')" \
    "the progress projection Launchpad's Agents page reads must list the claim, and only it"
  json=$(snapshot "$case_dir" 2099-01-02T00:00:00Z) || fail "the later snapshot failed"
  assert_equals "true stale" "$(printf '%s' "$json" | jq -r '.backlog.records[] | select(.id == "c1") | "\(.claim.stale) \(.claim_reconcile)"')" \
    "an old claim must be flagged stale for reconciliation, and still held"
  json=$(cd "$TMP_ROOT" && FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" "$ROOT/bin/fm-bearings-snapshot.sh" --json --fields board) \
    || fail "the bearings snapshot failed"
  assert_equals "claimed outside" \
    "$(printf '%s' "$json" | jq -r '[.board.queued[] | select(.id == "c1" or .id == "o1")] | sort_by(.id) | map(.wait) | join(" ")')" \
    "bearings must tell a claim from an outside wait"
  (cd "$home" && tasks-axi unhold c1 >/dev/null) || fail "fixture: bare unhold"
  json=$(snapshot "$case_dir") || fail "the snapshot failed"
  assert_equals "null line-without-hold" "$(printf '%s' "$json" | jq -r '.backlog.records[] | select(.id == "c1") | "\(.claim) \(.claim_reconcile)"')" \
    "a Claimed-by line whose hold is gone is no claim, and is flagged"
  pass "the fleet snapshot publishes a live claim, flags a stale or broken one, and bearings shows it as claimed"
}

test_claim_records_and_release_returns_the_row
test_claim_refuses_helm_only_rows
test_snapshot_publishes_claim
test_proof1_claim_then_spawn
test_proof1_spawn_then_claim
test_proof1_claim_inside_spawn_window
test_proof2_stale_generation_refused
test_proof3_answer_survives_concurrent_edits
test_proof4_captain_held_close_refused

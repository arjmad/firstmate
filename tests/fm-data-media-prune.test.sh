#!/usr/bin/env bash
# Behavior tests for bin/fm-data-media-prune.sh: which torn-down, quiet tasks
# lose which media files, what always stays (text, finals, git checkouts,
# symlinks, live tasks, open backlog rows), the retention clock teardown has no
# timestamp for, the dry-run listing, the opt-in config and its limits, the
# separately opted-in scratch retention (clean pushed checkouts and dependency
# folders only), the data size trigger, how a run that is cut short goes on,
# how it stays clear of tasks that come alive while it runs, its background
# runs and their report, and its seat in bin/fm-bootstrap.sh.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PRUNE="$ROOT/bin/fm-data-media-prune.sh"
TMP_ROOT=$(fm_test_tmproot fm-data-media-prune)
unset FM_ROOT_OVERRIDE FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE TASKS_AXI_FILE TASKS_AXI_BACKEND

command -v perl >/dev/null 2>&1 || { echo "skip: perl not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}

# put <file> [content]: create a file and its parents.
put() {
  mkdir -p "$(dirname "$1")"
  printf '%s\n' "${2:-x}" > "$1"
}

# backdate <days> <path>...: move each path's modification time <days> days back.
backdate() {
  local days=$1
  shift
  perl -e 'my $t = time - shift() * 86400; utime $t, $t, @ARGV or die "utime: $!\n"' "$days" "$@"
}

# make_task <home> <task>: a torn-down task's data directory, every file ten
# days old. The PRUNABLE files are review media; every KEPT file is kept for a
# reason its name or the report states.
make_task() {
  local d=$1/data/$2
  put "$d/brief.md" "# Task"
  put "$d/report.md" "# Report

Final cut: hero.mp4

The board showed clip.mp4 and frames/frame-01.png.

## Final renders

- out/Hero2.MP4

## Review

- frames/frame-01.png was rejected."
  put "$d/board/index.html" '<img src="../frames/frame-01.png"><video src="../clip.mp4">'
  put "$d/notes.txt"
  put "$d/clip.mp4"
  put "$d/frames/frame-01.png"
  put "$d/voice.WAV"
  put "$d/vm/disk.raw"
  put "$d/hero.mp4"
  put "$d/out/hero2.mp4"
  put "$d/cut-FINAL.mov"
  put "$d/picks/finals.json" '["pick.webm"]'
  put "$d/pick.webm"
  put "$d/checkout/.git/HEAD" "ref: refs/heads/main"
  put "$d/checkout/asset.mp4"
  put "$TMP_ROOT/outside.png"
  ln -s "$TMP_ROOT/outside.png" "$d/link.png"
  find "$d" -type f -exec perl -e 'my $t = time - 10 * 86400; utime $t, $t, @ARGV' {} +
}

# start_clock <home> <task> [days-ago]: the retention clock a first real run
# would have started, ten days ago unless told otherwise.
start_clock() {
  local clock=$1/state/data-media-retention/$2.retired
  mkdir -p "$(dirname "$clock")"
  : > "$clock"
  backdate "${3:-10}" "$clock"
}

# new_home <name> [backlog-row...]: a home whose markdown backlog holds the
# given open rows under Queued.
new_home() {
  local h=$TMP_ROOT/$1/home row
  shift
  mkdir -p "$h/state" "$h/data" "$h/config"
  {
    printf '## In flight\n\n## Queued\n'
    for row in "$@"; do printf '%s\n' "$row"; done
    printf '\n## Done\n- [x] done-task - Finished (repo: x) (kind: ship) (done 2026-10-01)\n'
  } > "$h/data/backlog.md"
  printf '%s\n' "$h"
}

run_prune() {  # <home> [args...]
  local home=$1
  shift
  FM_HOME="$home" bash "$PRUNE" "$@" 2>&1
}

# run_media <home> [args...]: run_prune without the scratch part's own lines,
# which a dry run previews for every torn-down task.
run_media() {
  run_prune "$@" | grep -v '^data-scratch: ' || true
}

PRUNABLE="clip.mp4 voice.WAV vm/disk.raw"
KEPT="frames/frame-01.png brief.md report.md board/index.html notes.txt hero.mp4 out/hero2.mp4 cut-FINAL.mov picks/finals.json pick.webm checkout/.git/HEAD checkout/asset.mp4 link.png"

assert_task_untouched() {  # <home> <task> <msg>
  local f
  for f in $PRUNABLE $KEPT; do
    [ -e "$1/data/$2/$f" ] || [ -L "$1/data/$2/$f" ] || fail "$3: $2/$f was removed"
  done
}

test_dry_run_lists_media_and_removes_nothing() {
  local home out
  home=$(new_home dry)
  make_task "$home" done-task
  out=$(run_media "$home" --dry-run)
  assert_equals "data media retention: would start the retention clock for 1 torn-down tasks" "$out" \
    "a dry run before any clock lists nothing and names the clock it would start"
  assert_absent "$home/state/data-media-retention" "a dry run must not start a clock"
  start_clock "$home" done-task
  out=$(run_media "$home" --dry-run)
  assert_contains "$out" "would remove: 4 data/done-task/clip.mp4" "dry run lists a review render with its size"
  assert_not_contains "$out" "frame-01.png" "still images are left to the Drive-move rule"
  assert_contains "$out" "data/done-task/voice.WAV" "dry run matches extensions in any case"
  assert_contains "$out" "data/done-task/vm/disk.raw" "dry run lists a VM disk"
  assert_equals 4 "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "dry run prints three files and one summary"
  assert_contains "$out" "BOOTSTRAP_INFO: data media retention: would remove 3 files (0 MiB) from 1 torn-down tasks quiet over 7 days" \
    "dry run without config previews the 7-day default"
  assert_task_untouched "$home" done-task "dry run"
  pass "dry run: lists each prunable file with its size, starts no clock, and removes nothing"
}

test_real_run_is_off_without_config() {
  local home out
  home=$(new_home off)
  make_task "$home" done-task
  start_clock "$home" done-task
  out=$(run_prune "$home")
  [ -z "$out" ] || fail "a home without config/data-media-retention-days must stay silent: $out"
  assert_task_untouched "$home" done-task "unconfigured real run"
  pass "opt-in: a real run without config removes nothing and prints nothing"
}

test_clock_starts_at_first_sight_of_teardown() {
  local home out f
  home=$(new_home clock)
  printf '7\n' > "$home/config/data-media-retention-days"
  make_task "$home" done-task
  out=$(run_prune "$home")
  [ -z "$out" ] || fail "the first run after teardown only starts the clock: $out"
  assert_present "$home/state/data-media-retention/done-task.retired" "the first real run starts the clock"
  assert_task_untouched "$home" done-task "a task whose clock just started"
  backdate 3 "$home/state/data-media-retention/done-task.retired"
  out=$(run_prune "$home")
  [ -z "$out" ] || fail "a clock three days old is inside a 7-day retention: $out"
  backdate 8 "$home/state/data-media-retention/done-task.retired"
  out=$(run_prune "$home")
  assert_contains "$out" "removed 3 files" "a clock past the retention lets the prune run: $out"
  for f in $PRUNABLE; do
    assert_absent "$home/data/done-task/$f" "the torn-down, quiet task's $f should be removed"
  done
  pass "clock: retention counts from the first run that sees the task torn down, not from its last write"
}

test_configured_run_removes_only_media_of_retired_quiet_tasks() {
  local home out f suffix task
  home=$(new_home real \
    "- [ ] queued-task - Briefed, not spawned (repo: x) (kind: ship) (since 2026-10-01)" \
    "- [ ] held-task - Waiting on the captain (repo: x) (kind: scout) (since 2026-10-01) (hold: his call)")
  printf '7\n' > "$home/config/data-media-retention-days"
  for task in done-task live-task queued-task held-task recent-task no-brief; do
    make_task "$home" "$task"
    start_clock "$home" "$task"
  done
  put "$home/state/live-task.meta" "window=x"
  for suffix in status inbox turn-ended backlog-close; do
    make_task "$home" "held-by-$suffix"
    start_clock "$home" "held-by-$suffix"
    put "$home/state/held-by-$suffix.$suffix"
  done
  put "$home/data/recent-task/new-note.md"
  rm "$home/data/no-brief/brief.md"
  mkdir -p "$TMP_ROOT/real/elsewhere"
  make_task "$TMP_ROOT/real/elsewhere" linked
  ln -s "$TMP_ROOT/real/elsewhere/data/linked" "$home/data/linked"
  start_clock "$home" linked
  start_clock "$home" gone-task

  out=$(run_prune "$home")
  assert_equals "BOOTSTRAP_INFO: data media retention: removed 3 files (0 MiB) from 1 torn-down tasks quiet over 7 days" \
    "$out" "a configured run reports one summary line"
  for f in $PRUNABLE; do
    assert_absent "$home/data/done-task/$f" "the torn-down, quiet task's $f should be removed"
  done
  for f in $KEPT; do
    [ -e "$home/data/done-task/$f" ] || [ -L "$home/data/done-task/$f" ] || fail "done-task/$f should be kept"
  done
  assert_present "$TMP_ROOT/outside.png" "a symlink's target outside data/ must survive"
  assert_task_untouched "$home" live-task "a task with a meta"
  assert_absent "$home/state/data-media-retention/live-task.retired" "a live task loses its clock"
  for suffix in status inbox turn-ended backlog-close; do
    assert_task_untouched "$home" "held-by-$suffix" "a task with a $suffix record"
  done
  assert_task_untouched "$home" queued-task "a briefed task whose backlog row is still queued"
  assert_task_untouched "$home" held-task "a task whose backlog row holds an open captain call"
  assert_absent "$home/state/data-media-retention/held-task.retired" "an open backlog row clears the clock"
  assert_task_untouched "$home" recent-task "a task with a file newer than the retention"
  for f in $PRUNABLE; do
    assert_present "$home/data/no-brief/$f" "a directory without brief.md must keep $f"
  done
  assert_task_untouched "$TMP_ROOT/real/elsewhere" linked "a symlinked task directory"
  assert_absent "$home/state/data-media-retention/gone-task.retired" "a clock whose task directory is gone is removed"

  out=$(run_prune "$home")
  [ -z "$out" ] || fail "a converged home must stay silent: $out"
  pass "real run: removes only media of torn-down quiet tasks and keeps text, finals, checkouts, live tasks, and open rows"
}

test_unreadable_backlog_removes_nothing() {
  local home out
  home=$(new_home nobacklog)
  printf '7\n' > "$home/config/data-media-retention-days"
  rm "$home/data/backlog.md"
  make_task "$home" done-task
  start_clock "$home" done-task
  out=$(run_prune "$home")
  assert_contains "$out" "warning: data media retention skipped: the backlog could not be read" \
    "a backlog that cannot be read is named"
  assert_task_untouched "$home" done-task "a run that cannot read the backlog"
  pass "fail closed: a backlog that cannot be read removes nothing"
}

test_days_option_and_bad_values() {
  local home out code bad
  home=$(new_home days)
  make_task "$home" done-task
  start_clock "$home" done-task
  out=$(run_media "$home" --dry-run --days 20)
  [ -z "$out" ] || fail "a task quiet for 10 days is inside a 20-day retention: $out"
  printf '20\n' > "$home/config/data-media-retention-days"
  out=$(run_media "$home" --dry-run --days 5)
  assert_contains "$out" "quiet over 5 days" "--days overrides the config"
  printf '07\n' > "$home/config/data-media-retention-days"
  out=$(run_media "$home" --dry-run)
  assert_contains "$out" "quiet over 7 days" "a leading zero reads as decimal"
  out=$(run_media "$home" --dry-run --days 3650)
  [ -z "$out" ] || fail "the longest retention keeps a 10-day-old task: $out"
  for bad in 0 00 -3 7d 3651 9999999999999999 ''; do
    printf '%s\n' "$bad" > "$home/config/data-media-retention-days"
    code=0
    out=$(run_prune "$home") || code=$?
    expect_code 2 "$code" "config value '$bad'"
  done
  code=0
  out=$(run_prune "$home" --days) || code=$?
  expect_code 2 "$code" "--days without a value"
  assert_task_untouched "$home" done-task "refused runs"
  pass "retention days: 1 to 3650 with --days over config, and anything else exits 2 without removing"
}

# --- scratch retention --------------------------------------------------------

fm_git_identity
ORIGIN="$TMP_ROOT/origin.git"
fm_git_init_commit "$TMP_ROOT/seed"
git clone -q --bare "$TMP_ROOT/seed" "$ORIGIN"

# make_scratch_task <home> <task>: a torn-down task holding a clean pushed
# clone and node_modules (scratch), work no remote holds in four shapes, and
# files every retention keeps; every file ten days old.
make_scratch_task() {
  local d=$1/data/$2 c
  put "$d/brief.md" "# Task"
  put "$d/report.md" "# Report"
  put "$d/shot.png"
  put "$d/out.pdf"
  printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\002\000payload' > "$d/tool"
  put "$d/web/package.json" '{}'
  put "$d/web/node_modules/dep/index.js"
  for c in clean dirty untracked unpushed stashed; do
    mkdir -p "$d/clones"
    git clone -q "$ORIGIN" "$d/clones/$c"
  done
  printf 'edit\n' >> "$d/clones/dirty/README.md"
  put "$d/clones/untracked/new.txt"
  printf 'more\n' >> "$d/clones/unpushed/README.md"
  git -C "$d/clones/unpushed" commit -qam unpushed
  printf 'stash me\n' >> "$d/clones/stashed/README.md"
  git -C "$d/clones/stashed" stash -q
  find "$d" -type f -exec perl -e 'my $t = time - 10 * 86400; utime $t, $t, @ARGV' {} +
}

SCRATCH_GONE="clones/clean web/node_modules"
SCRATCH_KEPT="brief.md report.md shot.png out.pdf tool web/package.json clones/dirty/README.md
clones/untracked/new.txt clones/unpushed/README.md clones/stashed/README.md"

assert_scratch_untouched() {  # <home> <task> <msg>
  local f
  for f in $SCRATCH_GONE $SCRATCH_KEPT; do
    [ -e "$1/data/$2/$f" ] || fail "$3: $2/$f was removed"
  done
}

test_scratch_retention_is_its_own_opt_in() {
  local home out
  home=$(new_home scratch-off)
  make_scratch_task "$home" done-task
  out=$(run_prune "$home")
  [ -z "$out" ] || fail "a home with no retention config must stay silent: $out"
  printf '7\n' > "$home/config/data-media-retention-days"
  start_clock "$home" done-task
  out=$(run_prune "$home")
  assert_not_contains "$out" "data scratch retention" "media retention alone must not start scratch retention"
  assert_scratch_untouched "$home" done-task "a home opted in to media retention only"
  pass "scratch retention: off without its own config, even where media retention is on"
}

test_scratch_dry_run_lists_and_removes_nothing() {
  local home out
  home=$(new_home scratch-dry)
  make_scratch_task "$home" done-task
  out=$(run_prune "$home" --dry-run)
  assert_contains "$out" "data-scratch: would remove checkout done-task/clones/clean (" "dry run names the clean clone"
  assert_contains "$out" "data-scratch: would remove node_modules done-task/web/node_modules (" "dry run names node_modules"
  assert_contains "$out" "data-scratch: kept checkout done-task/clones/dirty: uncommitted changes" "dry run names the dirty clone"
  assert_contains "$out" "data-scratch: kept checkout done-task/clones/untracked: uncommitted changes" "dry run names the untracked clone"
  assert_contains "$out" "data-scratch: kept checkout done-task/clones/unpushed: commits no remote-tracking branch holds" "dry run names the unpushed clone"
  assert_contains "$out" "data-scratch: kept checkout done-task/clones/stashed: a stash" "dry run names the stashed clone"
  assert_not_contains "$out" "binary" "scratch retention never removes a binary"
  assert_contains "$out" "BOOTSTRAP_INFO: data scratch retention: would remove 2 items (0 MiB) from 1 torn-down tasks quiet over 7 days" \
    "dry run without config previews the 7-day default"
  assert_scratch_untouched "$home" done-task "dry run"
  assert_absent "$home/state/data-media-retention" "a dry run must not start a clock"
  pass "scratch dry run: lists what would go and what stays, and removes nothing"
}

test_scratch_real_run_removes_only_clean_checkouts_and_dependency_folders() {
  local home out f task
  home=$(new_home scratch-real \
    "- [ ] queued-task - Briefed, not spawned (repo: x) (kind: ship) (since 2026-10-01)")
  printf '7\n' > "$home/config/data-scratch-retention-days"
  for task in done-task live-task queued-task recent-task sm-reg sm-retired; do
    make_scratch_task "$home" "$task"
  done
  put "$home/state/live-task.meta" "window=x"
  put "$home/data/recent-task/new-note.md"
  printf '%s\n' '# Secondmates' '- sm-reg - scope: business (home: /elsewhere)' > "$home/data/secondmates.md"
  mkdir -p "$home/data/sm-retired/children/old-child"
  out=$(run_prune "$home")
  assert_equals "BOOTSTRAP_INFO: data scratch retention: removed 2 items (0 MiB) from 1 torn-down tasks quiet over 7 days" \
    "$out" "a configured run reports one summary line"
  for f in $SCRATCH_GONE; do
    assert_absent "$home/data/done-task/$f" "the torn-down, quiet task's $f should be removed"
  done
  for f in $SCRATCH_KEPT; do
    assert_present "$home/data/done-task/$f" "done-task/$f should be kept"
  done
  git -C "$home/data/done-task/clones/stashed" rev-parse -q --verify refs/stash >/dev/null \
    || fail "the stash must survive"
  assert_scratch_untouched "$home" live-task "a task with a meta"
  assert_scratch_untouched "$home" queued-task "a task whose backlog row is open"
  assert_scratch_untouched "$home" recent-task "a task with a file newer than the retention"
  assert_scratch_untouched "$home" sm-reg "a registered secondmate's data folder"
  assert_scratch_untouched "$home" sm-retired "a folder holding retired children's records"
  assert_absent "$home/state/data-media-retention" "scratch retention starts no media clock"
  out=$(run_prune "$home")
  [ -z "$out" ] || fail "a converged home must stay silent: $out"
  out=$(run_prune "$home" --scratch-days 20)
  [ -z "$out" ] || fail "--scratch-days overrides the config: $out"
  local code=0
  run_prune "$home" --scratch-days 0 >/dev/null || code=$?
  expect_code 2 "$code" "--scratch-days 0"
  printf 'soon\n' > "$home/config/data-scratch-retention-days"
  code=0
  run_prune "$home" >/dev/null || code=$?
  expect_code 2 "$code" "a bad scratch config value"
  pass "scratch real run: only clean pushed checkouts and dependency folders of torn-down quiet tasks go"
}

# --- data size trigger ---------------------------------------------------------

mib() {  # <file> <MiB>: a file of exactly <MiB> MiB of real blocks
  mkdir -p "$(dirname "$1")"
  dd if=/dev/zero of="$1" bs=1048576 count="$2" 2>/dev/null
}

test_size_trigger_names_the_largest_torn_down_tasks() {
  local home out
  home=$(new_home size)
  put "$home/data/big-task/brief.md" "# Task"
  mib "$home/data/big-task/web/node_modules/dep/blob" 2
  put "$home/data/big-task/web/package.json" '{}'
  put "$home/data/big-task/kit/package.json" '{}'
  mib "$home/data/big-task/kit/dist/manual.pdf" 1
  mib "$home/data/big-task/shots/screen.png" 1
  mib "$home/data/big-task/out.pdf" 1
  mib "$home/data/big-task/export.csv" 1
  put "$home/data/small-task/brief.md" "# Task"
  mib "$home/data/small-task/notes.bin" 1
  put "$home/data/live-task/brief.md" "# Task"
  mib "$home/data/live-task/huge.bin" 4
  put "$home/state/live-task.meta" "window=x"

  out=$(run_prune "$home")
  [ -z "$out" ] || fail "data/ under the default trigger must stay silent: $out"

  printf '1\n' > "$home/config/data-size-trigger-mib"
  out=$(run_prune "$home")
  assert_contains "$out" "BOOTSTRAP_INFO: data size: data/ holds " "the trigger names data/'s size"
  assert_contains "$out" ", over the 1 MiB trigger; its largest torn-down tasks follow." "the trigger names itself"
  assert_contains "$out" "images other than SVG and PDFs go with non-text retention (config/data-nontext-retention-days), else move to Drive only as one captain-approved batch (docs/configuration.md)" \
    "the trigger names the rules for images and PDFs"
  assert_contains "$out" "BOOTSTRAP_INFO: data size: big-task 6 MiB: 0 MiB clean checkouts, 2 MiB dependency folders, 1 MiB images, 2 MiB PDFs, 1 MiB other" \
    "the largest task's line says what it holds"
  assert_contains "$out" "BOOTSTRAP_INFO: data size: small-task 1 MiB: " "the next task follows"
  assert_not_contains "$out" "live-task" "a live task is not a torn-down task"
  [ "$(printf '%s\n' "$out" | grep -n 'big-task' | cut -d: -f1)" -lt "$(printf '%s\n' "$out" | grep -n 'small-task' | cut -d: -f1)" ] \
    || fail "the largest task comes first: $out"
  assert_present "$home/data/big-task/web/node_modules/dep/blob" "the size trigger removes nothing"
  out=$(run_prune "$home" --dry-run | grep -v '^data-scratch: ')
  assert_contains "$out" "BOOTSTRAP_INFO: data size: big-task 6 MiB" "a dry run reports the trigger too"

  rm "$home/data/backlog.md"
  out=$(run_prune "$home")
  assert_contains "$out" "over the 1 MiB trigger; torn-down tasks are unknown because the backlog could not be read" \
    "a backlog that cannot be read still reports the size"
  for bad in 0 lots 16777217; do
    printf '%s\n' "$bad" > "$home/config/data-size-trigger-mib"
    code=0
    out=$(run_prune "$home") || code=$?
    expect_code 0 "$code" "size trigger value '$bad'"
    assert_contains "$out" "data-size-trigger-mib is not a whole number of MiB" "a bad size trigger is named"
  done
  home=$(new_home size-bad)
  printf '7\n' > "$home/config/data-scratch-retention-days"
  printf 'lots\n' > "$home/config/data-size-trigger-mib"
  make_scratch_task "$home" done-task
  out=$(run_prune "$home")
  assert_absent "$home/data/done-task/clones/clean" "a bad size trigger must not stop the retention a home opted in to: $out"
  pass "size trigger: over the configured size, names the largest torn-down tasks and what each holds, and removes nothing"
}

test_size_lines_are_reused_while_a_task_size_is_unchanged() {
  local home first out
  home=$(new_home size-cache)
  printf '1\n' > "$home/config/data-size-trigger-mib"
  put "$home/data/big-task/brief.md" "# Task"
  mib "$home/data/big-task/shots/screen.png" 2
  out=$(run_prune "$home" --dry-run | grep -v '^data-scratch: ')
  assert_absent "$home/state/.data-size-cache" "a dry run records no size lines"
  first=$(run_prune "$home" --if-due)
  assert_contains "$first" "BOOTSTRAP_INFO: data size: big-task 2 MiB: 0 MiB clean checkouts, 0 MiB dependency folders, 2 MiB images, 0 MiB PDFs, 0 MiB other" \
    "the first real run scans the task"
  mv "$home/data/big-task/shots/screen.png" "$home/data/big-task/shots/screen.pdf"
  out=$(run_prune "$home" --if-due)
  assert_equals "$first" "$out" "a task whose size is unchanged keeps its recorded line"
  out=$(run_prune "$home" --dry-run | grep -v '^data-scratch: ')
  assert_contains "$out" "big-task 2 MiB: 0 MiB clean checkouts, 0 MiB dependency folders, 0 MiB images, 2 MiB PDFs" \
    "a dry run always scans the task"
  out=$(run_prune "$home")
  assert_contains "$out" "big-task 2 MiB: 0 MiB clean checkouts, 0 MiB dependency folders, 0 MiB images, 2 MiB PDFs" \
    "a run without --if-due always scans the task"
  mib "$home/data/big-task/more.png" 1
  out=$(run_prune "$home" --if-due)
  assert_contains "$out" "BOOTSTRAP_INFO: data size: big-task 3 MiB: 0 MiB clean checkouts, 0 MiB dependency folders, 1 MiB images, 2 MiB PDFs, 0 MiB other" \
    "a task whose size moved is scanned again"
  mv "$home/data/big-task/more.png" "$home/data/big-task/more.pdf"
  backdate 0.51 "$home/state/.data-retention-last"
  out=$(run_prune "$home" --if-due)
  assert_contains "$out" "BOOTSTRAP_INFO: data size: big-task 3 MiB: 0 MiB clean checkouts, 0 MiB dependency folders, 0 MiB images, 3 MiB PDFs, 0 MiB other" \
    "the full run 12 hours later scans every task again"
  printf '1024\n' > "$home/config/data-size-trigger-mib"
  printf '7\n' > "$home/config/data-media-retention-days"
  backdate 0.51 "$home/state/.data-retention-last"
  run_prune "$home" --if-due >/dev/null
  assert_absent "$home/state/.data-size-cache" "a full run with no size lines drops the old ones"
  printf '1\n' > "$home/config/data-size-trigger-mib"
  mv "$home/data/big-task/more.pdf" "$home/data/big-task/more.png"
  out=$(run_prune "$home" --if-due)
  assert_contains "$out" "big-task 3 MiB: 0 MiB clean checkouts, 0 MiB dependency folders, 1 MiB images, 2 MiB PDFs" \
    "a run after that full run scans the task rather than reuse a line older than 12 hours"
  pass "size trigger: an --if-due run reuses a task's line while its size is unchanged, for at most 12 hours"
}

# --- --if-due cadence ------------------------------------------------------------

test_if_due_runs_retention_at_most_every_twelve_hours() {
  local home out f
  home=$(new_home due)
  printf '7\n' > "$home/config/data-media-retention-days"
  make_task "$home" first-task
  start_clock "$home" first-task
  out=$(run_prune "$home" --if-due)
  assert_contains "$out" "removed 3 files" "a home with no recorded run is due: $out"
  assert_present "$home/state/.data-retention-last" "a real retention run records itself"
  make_task "$home" second-task
  start_clock "$home" second-task
  out=$(run_prune "$home" --if-due)
  [ -z "$out" ] || fail "a retention run inside the last 12 hours is skipped: $out"
  assert_task_untouched "$home" second-task "a run that is not due"
  put "$home/state/second-task.meta" "window=x"
  run_prune "$home" --if-due >/dev/null
  assert_absent "$home/state/data-media-retention/second-task.retired" "a run that is not due still clears a live task's clock"
  rm "$home/state/second-task.meta"
  start_clock "$home" second-task
  out=$(run_prune "$home" --if-due --dry-run | grep -v '^data-scratch: ')
  assert_contains "$out" "would remove 3 files" "a dry run ignores --if-due"
  backdate 0.51 "$home/state/.data-retention-last"
  out=$(run_prune "$home" --if-due)
  assert_contains "$out" "removed 3 files" "a run 12 hours after the last one is due again: $out"
  for f in $PRUNABLE; do
    assert_absent "$home/data/second-task/$f" "the due run removes second-task/$f"
  done
  make_task "$home" third-task
  start_clock "$home" third-task
  rm "$home/state/.data-retention-last"
  out=$(run_prune "$home")
  assert_contains "$out" "removed 3 files" "a run without --if-due always runs: $out"
  assert_absent "$home/state/.data-retention-last" "a run without --if-due records nothing"
  rm "$home/config/data-media-retention-days"
  printf '1\n' > "$home/config/data-size-trigger-mib"
  printf '7\n' > "$home/config/data-scratch-retention-days"
  mib "$home/data/third-task/export.bin" 2
  run_prune "$home" --if-due >/dev/null
  assert_present "$home/state/.data-retention-last" "a scratch-only retention run records itself too"
  out=$(run_prune "$home" --if-due)
  assert_contains "$out" "BOOTSTRAP_INFO: data size: data/ holds " "the size trigger runs when retention is not due"
  pass "--if-due: retention runs at most every 12 hours, the size trigger every run, and a plain or dry run always"
}

# --- non-text retention -------------------------------------------------------

# day_ago <days>: the UTC date <days> days back, as tasks-axi stamps a close.
day_ago() {
  perl -MPOSIX -e 'print strftime("%Y-%m-%d", gmtime(time - shift() * 86400))' "$1"
}

# NONTEXT are the files the non-text part removes; TEXT_KEPT and the rest of
# KEEP_ALSO stay, each for the reason its name gives.
NONTEXT="shot.png Photo.JPG doc.PDF clip.mp4 voice.wav cache.db bundle.zip data.tar.gz disk.img big.log big.json big.csv"
TEXT_KEPT="brief.md report.md board/index.html notes.txt plan.toml conf.yaml small.json small.csv small.log icon.svg"
KEEP_ALSO="unknown.bin checkout/.git/HEAD checkout/shot.png link.png"

# make_swept_task <home> <task> <days-ago> [status]: a torn-down task's folder,
# every file <days-ago> days old; with "status", its teardown status archive
# too (a big one, which always stays).
make_swept_task() {
  local d=$1/data/$2 f
  for f in $TEXT_KEPT; do put "$d/$f"; done
  put "$d/board/index.html" '<img src="../shot.png">'
  for f in shot.png Photo.JPG doc.PDF clip.mp4 voice.wav cache.db bundle.zip data.tar.gz disk.img unknown.bin checkout/shot.png; do
    put "$d/$f"
  done
  mib "$d/big.log" 2
  mib "$d/big.json" 2
  mib "$d/big.csv" 2
  put "$d/checkout/.git/HEAD" "ref: refs/heads/main"
  put "$TMP_ROOT/outside.png"
  ln -s "$TMP_ROOT/outside.png" "$d/link.png"
  if [ "${4:-}" = status ]; then
    put "$d/status.log" "done [at=1]: finished"
    mib "$d/status.1.log" 2
  fi
  find "$d" -type f -exec perl -e 'my $t = time - shift() * 86400; utime $t, $t, @ARGV' "$3" {} +
}

assert_swept() {  # <home> <task> <msg> [status]
  local f
  for f in $NONTEXT; do assert_absent "$1/data/$2/$f" "$3: $2/$f should be removed"; done
  for f in $TEXT_KEPT $KEEP_ALSO; do
    [ -e "$1/data/$2/$f" ] || [ -L "$1/data/$2/$f" ] || fail "$3: $2/$f must stay"
  done
  [ "${4:-}" != status ] || {
    assert_present "$1/data/$2/status.log" "$3: the status archive must stay"
    [ -n "$(find "$1/data/$2/status.1.log" -size +1024k 2>/dev/null)" ] || fail "$3: a big status archive must stay whole"
  }
}

assert_not_swept() {  # <home> <task> <msg>
  local f
  for f in $NONTEXT $TEXT_KEPT; do assert_present "$1/data/$2/$f" "$3: $2/$f must stay"; done
}

test_nontext_dry_run_is_the_default() {
  local home out
  home=$(new_home nontext-dry)
  make_swept_task "$home" old-task 40 status
  out=$(run_prune "$home" --nontext)
  assert_contains "$out" "would free: " "the default is a dry run: $out"
  assert_contains "$out" " in 12 files from data/old-task/, keeping " "the dry run names the folder and its file count: $out"
  assert_contains "$out" "BOOTSTRAP_INFO: data nontext retention: would remove 12 files (6 MiB) from 1 tasks torn down over 30 days" \
    "the dry run sums what it would free"
  assert_contains "$out" "data nontext retention: skipped 0 linked from an open backlog row, 0 with no teardown record, 0 torn down or changed within 30 days" \
    "the dry run says why it skipped folders"
  assert_not_swept "$home" old-task "a dry run"
  assert_absent "$home/state/data-media-retention" "a non-text run starts no media clock"
  pass "nontext: --nontext is a dry run that names per-folder bytes and removes nothing"
}

test_nontext_apply_removes_only_non_text() {
  local home out
  home=$(new_home nontext-apply)
  make_swept_task "$home" old-task 40 status
  # A newline in a parent folder must not split a path into a kept file's.
  put "$home/data/old-task/keep.md"
  put "$home/data/old-task/keep.md
odd/shot.png"
  backdate 40 "$home/data/old-task/keep.md" "$home/data/old-task/keep.md
odd/shot.png"
  out=$(run_prune "$home" --nontext --apply)
  assert_present "$home/data/old-task/keep.md" "a path split at a newline never removes a kept file"
  assert_contains "$out" "freed: " "--apply reports what it freed: $out"
  assert_contains "$out" "BOOTSTRAP_INFO: data nontext retention: removed 12 files (6 MiB) from 1 tasks torn down over 30 days" \
    "--apply sums what it removed"
  assert_not_contains "$out" "data size:" "--nontext never runs the size trigger"
  assert_swept "$home" old-task "--apply" status
  assert_present "$TMP_ROOT/outside.png" "a symlink's target is never touched"
  out=$(run_prune "$home" --nontext --apply)
  assert_not_contains "$out" "freed:" "a second run finds nothing left: $out"
  pass "nontext: --apply removes images, video, audio, PDFs, databases, archives, disk images and big data text, and keeps text, status archives, unknown kinds, checkouts and symlinks"
}

test_nontext_needs_a_teardown_record_old_enough() {
  local home out
  home=$(new_home nontext-record)
  # No status archive and no done row: no teardown record.
  make_swept_task "$home" no-record 40
  # A status archive written ten days ago: torn down ten days ago.
  make_swept_task "$home" recent-status 40 status
  backdate 10 "$home/data/recent-status/status.log"
  # Only a done row, closed 40 days ago, in the backlog and in the archive.
  make_swept_task "$home" done-row 40
  make_swept_task "$home" archived-row 40
  # A done row closed ten days ago, though its files are older.
  make_swept_task "$home" recent-row 40
  cat >> "$home/data/backlog.md" <<EOF
- [x] done-row - Done (repo: x) (kind: ship) (merged $(day_ago 40))
- [x] recent-row - Done (repo: x) (kind: ship) (merged $(day_ago 10))
EOF
  # A date in a title, or a status log a task named itself, is no record.
  make_swept_task "$home" title-date 40
  make_swept_task "$home" dated-status 40
  put "$home/data/dated-status/status.2026-01-01.log"
  backdate 40 "$home/data/dated-status/status.2026-01-01.log"
  # Archive rows as retention writes them, read by tasks-axi's own parser.
  cat > "$home/data/done-archive.md" <<EOF

## Archived 2026-01-01
- [x] archived-row - Done (repo: x) (kind: ship) (since 2026-01-01) (done $(day_ago 40))
  Its body.

- [x] title-date - Copied notes (reported $(day_ago 40)) (reference copy) (repo: x) (kind: ship)

## Archived 2026-01-02
- [x] title-date - Copied notes (reported $(day_ago 40)) evidence only (repo: x) (kind: ship)
EOF
  out=$(run_prune "$home" --nontext --apply)
  assert_contains "$out" "data nontext retention: skipped 0 linked from an open backlog row, 3 with no teardown record, 2 torn down or changed within 30 days" \
    "the skip line counts each reason: $out"
  assert_not_swept "$home" no-record "a folder with no teardown record"
  assert_not_swept "$home" title-date "a folder whose only date is in a title"
  assert_not_swept "$home" dated-status "a folder whose only status log is not teardown's"
  assert_not_swept "$home" recent-status "a status archive ten days old"
  assert_not_swept "$home" recent-row "a done row closed ten days ago"
  assert_swept "$home" done-row "a done row closed 40 days ago"
  assert_swept "$home" archived-row "an archived done row closed 40 days ago"
  out=$(run_prune "$home" --nontext --nontext-days 5)
  assert_contains "$out" "from data/recent-status/" "--nontext-days changes the age: $out"
  assert_contains "$out" "from data/recent-row/" "--nontext-days applies to a done row too: $out"
  pass "nontext: a folder needs a teardown record, a status archive or a done row, at least N days old"
}

# With an archive folder set, files move there and nothing is lost.
test_archive_moves_instead_of_deleting() {
  local home out archive f
  home=$(new_home archive)
  archive="$TMP_ROOT/archive disk"
  printf '%s\n' "$archive" > "$home/config/data-archive-dir"
  make_swept_task "$home" old-task 40 status
  put "$home/data/old-task/brief.md"
  backdate 40 "$home/data/old-task/brief.md"
  out=$(run_prune "$home" --nontext --apply)
  assert_contains "$out" "cannot be written" "an absent archive folder stops the part: $out"
  assert_not_swept "$home" old-task "a missing archive folder"
  mkdir -p "$archive/old-task"
  printf 'an earlier file\n' > "$archive/old-task/shot.png"
  out=$(run_prune "$home" --nontext)
  assert_contains "$out" "would archive" "the dry run says where files would go: $out"
  assert_not_swept "$home" old-task "a dry run"
  cp -R "$home/data/old-task" "$TMP_ROOT/before"
  out=$(run_prune "$home" --nontext --apply)
  assert_contains "$out" "data nontext retention: archived " "the summary says archived: $out"
  assert_swept "$home" old-task "an archived task" status
  for f in $NONTEXT; do
    [ "$f" = shot.png ] || cmp -s "$TMP_ROOT/before/$f" "$archive/old-task/$f" || fail "archive: $f must arrive unchanged"
    grep -qF "$f -> $archive/old-task/$f" "$home/data/old-task/moved-files.txt" || fail "archive: moved-files.txt must name $f"
  done
  [ "$(cat "$archive/old-task/shot.png")" = "an earlier file" ] || fail "archive: a different file of the same name keeps its place"
  cmp -s "$TMP_ROOT/before/shot.png" "$archive"/old-task/shot.png.2* || fail "archive: the second file of a name is kept beside it"
  [ -z "$(find "$home/data/old-task/moved-files.txt" -mtime -30)" ] || fail "archive: the note must not make the task look busy"
  [ -z "$(find "$archive" -name '*.partial*')" ] || fail "archive: no partial copy is left behind"
  # A partial a killed run left linked to a published copy is never written into,
  # and a home given by a relative path, or a task id like an option, still works.
  make_swept_task "$home" -again 40 status
  put "$home/data/-again/brief.md"; backdate 40 "$home/data/-again/brief.md"
  mkdir -p "$archive/-again"; printf 'the earlier one\n' > "$archive/-again/shot.png"
  ln "$archive/-again/shot.png" "$archive/-again/shot.png.partial"
  (cd "${home%/*}" && FM_HOME="${home##*/}" bash "$PRUNE" --nontext --apply) > /dev/null 2>&1
  assert_swept "$home" -again "an option-like id in a relative home" status
  [ "$(cat "$archive/-again/shot.png")" = "the earlier one" ] || fail "archive: a linked partial must not overwrite the published copy"
  # A note that cannot be written keeps every original.
  make_swept_task "$home" no-note 40 status
  put "$home/data/no-note/brief.md"; mkdir "$home/data/no-note/moved-files.txt"; backdate 40 "$home/data/no-note/brief.md"
  run_prune "$home" --nontext --apply > /dev/null
  assert_not_swept "$home" no-note "a task whose note cannot be written"
  # A copy that fails keeps the original.
  make_swept_task "$home" blocked 40 status
  put "$home/data/blocked/brief.md"; backdate 40 "$home/data/blocked/brief.md"
  mkdir "$archive/blocked"; chmod 500 "$archive/blocked"
  out=$(run_prune "$home" --nontext --apply)
  chmod 700 "$archive/blocked"
  assert_contains "$out" "could not archive" "a failed copy is named: $out"
  assert_not_swept "$home" blocked "a failed copy"
  pass "archive: files move to the configured folder, compared first; a missing folder or failed copy keeps them"
}

# A home moved to another backlog backend: its frozen Done archive is the only
# closing date of every task finished before the move.
test_nontext_reads_the_frozen_archive_after_a_backend_move() {
  local home out
  home=$(new_home nontext-moved)
  make_swept_task "$home" archived-old 40
  make_swept_task "$home" archived-recent 40
  make_swept_task "$home" no-record 40
  # The markdown configuration stays after the move, a custom archive included.
  printf '[markdown]\narchive = "data/moved-archive.md"\n' > "$home/.tasks.toml"
  cat > "$home/data/moved-archive.md" <<EOF

## Archived 2026-01-01
- [x] archived-old - Done (repo: x) (kind: ship) (done $(day_ago 40))
- [x] archived-recent - Done (repo: x) (kind: ship) (done $(day_ago 10))
EOF
  # The archive lookup alone reads the home as moved: the rows still come from
  # the fixture's backlog, so no Fleet Tasks service is needed.
  mkdir -p "$home/moved-bin"
  cp "$ROOT"/bin/*.sh "$home/moved-bin/"
  cat >> "$home/moved-bin/fm-backlog-transition-lib.sh" <<'EOF'
eval "real_$(declare -f fm_backlog_markdown_archive)"
fm_backlog_markdown_archive() (fm_tasks_axi_backend() { echo fleet-tasks; }; real_fm_backlog_markdown_archive "$@")
EOF
  out=$(PRUNE="$home/moved-bin/fm-data-media-prune.sh" run_prune "$home" --nontext --apply)
  assert_contains "$out" "1 with no teardown record, 1 torn down or changed within 30 days" \
    "the frozen archive supplies the closing dates: $out"
  assert_swept "$home" archived-old "a task closed 40 days ago in the frozen archive"
  assert_not_swept "$home" archived-recent "a task closed ten days ago in the frozen archive"
  assert_not_swept "$home" no-record "a folder with no teardown record"
  # A setting added after the move names a file this home never had.
  make_swept_task "$home" archived-default 40
  printf -- '- [x] archived-default - Done (repo: x) (kind: ship) (done %s)\n' "$(day_ago 40)" > "$home/data/done-archive.md"
  printf '[markdown]\narchive = "data/another-home.md"\n' > "$home/.tasks.toml"
  PRUNE="$home/moved-bin/fm-data-media-prune.sh" run_prune "$home" --nontext --apply > /dev/null
  assert_swept "$home" archived-default "a task dated only in the default archive"
  # An id in both archives counts from its newest close.
  make_swept_task "$home" archived-both 40
  printf -- '- [x] archived-both - Done (repo: x) (kind: ship) (done %s)\n' "$(day_ago 60)" >> "$home/data/done-archive.md"
  printf -- '- [x] archived-both - Done (repo: x) (kind: ship) (done %s)\n' "$(day_ago 10)" > "$home/data/another-home.md"
  PRUNE="$home/moved-bin/fm-data-media-prune.sh" run_prune "$home" --nontext --apply > /dev/null
  assert_not_swept "$home" archived-both "a task closed again ten days ago"
  pass "nontext: the frozen Done archive still dates tasks after a backend move"
}

test_nontext_keeps_linked_live_and_secondmate_folders() {
  local home out
  home=$(new_home nontext-skip \
    "- [ ] owner-row - Fork patch follow-up (repo: x) (kind: ship) (since 2026-10-01)
  Evidence: $TMP_ROOT/nontext-skip/home/data/linked-abs/report.md
  See data/linked-rel." \
    "- [ ] held-row - Waiting on the captain (repo: x) (kind: scout) (since 2026-10-01) (hold: his call)
  Board: data/linked-held/board/index.html" \
    "- [ ] 001 - An id tasks-axi quotes (repo: x) (kind: ship) (since 2026-10-01)
  See data/linked-quoted/report.md")
  for t in linked-abs linked-rel linked-held linked-quoted 001 live-task mate-home; do make_swept_task "$home" "$t" 40 status; done
  put "$home/state/live-task.meta" "window=x"
  mkdir -p "$home/data/mate-home/children"
  printf -- '- mate-two\n' > "$home/data/secondmates.md"
  make_swept_task "$home" mate-two 40 status
  make_swept_task "$home" free-task 40 status
  # A logging tasks-axi shows how many reads the open rows cost.
  local fakebin="$TMP_ROOT/nontext-skip/bin"
  mkdir -p "$fakebin"
  # shellcheck disable=SC2016 # the wrapper's own "$@" stays literal
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> %q\nexec %q "$@"\n' "$fakebin/calls" "$(command -v tasks-axi)" > "$fakebin/tasks-axi"
  chmod +x "$fakebin/tasks-axi"
  out=$(PATH="$fakebin:$PATH" run_prune "$home" --nontext --apply)
  assert_contains "$out" "skipped 4 linked from an open backlog row" "each linked folder is counted: $out"
  assert_no_grep 'show ' "$fakebin/calls" "a markdown backlog's open rows are read in one pass, with no show per row"
  assert_grep 'list ' "$fakebin/calls" "the logging wrapper saw the run's reads"
  for t in linked-abs linked-rel linked-held linked-quoted 001 live-task mate-home mate-two; do
    assert_not_swept "$home" "$t" "a linked, live, or secondmate folder"
  done
  assert_swept "$home" free-task "an unlinked folder in the same run" status
  pass "nontext: folders an open row links by any path, live tasks, and secondmates' folders stay whole"
}

test_nontext_unreadable_row_removes_nothing() {
  local home out fakebin real
  home=$(new_home nontext-unreadable "- [ ] some-row - Open (repo: x) (kind: ship) (since 2026-10-01)")
  make_swept_task "$home" old-task 40 status
  real=$(command -v tasks-axi)
  fakebin="$TMP_ROOT/nontext-unreadable/bin"
  mkdir -p "$fakebin"
  # The wrapper lists one more open row than the file holds, so the run must
  # fall back to `show` for it, and that read fails.
  cat > "$fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
[ "\${1:-}" != show ] || exit 1
case " \$* " in
  *" list "*" --state "*) exec $(printf '%q' "$real") "\$@" ;;
  *" list "*) $(printf '%q' "$real") "\$@" | awk '{ print } /^tasks\[/ { print "  ghost-row,queued,ship,x,Ghost" }'; exit "\${PIPESTATUS[0]}" ;;
esac
exec $(printf '%q' "$real") "\$@"
SH
  chmod +x "$fakebin/tasks-axi"
  out=$(PATH="$fakebin:$PATH" run_prune "$home" --nontext --apply)
  assert_contains "$out" "warning: data nontext retention skipped: open backlog row ghost-row could not be read" \
    "an unreadable open row is named: $out"
  assert_not_contains "$out" "freed:" "an unreadable open row stops the part"
  assert_not_swept "$home" old-task "a run whose open row could not be read"
  pass "nontext: an open row that cannot be read removes nothing"
}

test_nontext_is_opt_in_on_real_runs() {
  local home out
  home=$(new_home nontext-optin)
  make_swept_task "$home" old-task 40 status
  out=$(run_prune "$home")
  [ -z "$out" ] || fail "a real run without config/data-nontext-retention-days must stay silent: $out"
  out=$(run_prune "$home" --dry-run)
  assert_not_contains "$out" "nontext" "a dry run without the config previews no non-text part: $out"
  assert_not_swept "$home" old-task "an unconfigured home"
  printf '30\n' > "$home/config/data-nontext-retention-days"
  out=$(run_prune "$home" --dry-run)
  assert_contains "$out" "would free: " "a configured dry run lists folders: $out"
  assert_not_swept "$home" old-task "a configured dry run"
  out=$(run_prune "$home" --if-due)
  assert_equals "BOOTSTRAP_INFO: data nontext retention: removed 12 files (6 MiB) from 1 tasks torn down over 30 days" "$out" \
    "the bootstrap's configured real run prints only its summary"
  assert_swept "$home" old-task "a configured real run" status
  pass "nontext: a real run applies it only once config/data-nontext-retention-days opts the home in"
}

test_nontext_option_errors() {
  local home rc out
  home=$(new_home nontext-opts)
  for args in "--apply" "--nontext-days 30" "--dry-run --nontext-days 30" "--nontext --days 3" "--nontext --if-due" "--nontext --apply --dry-run" "--nontext --nontext-days 0" "--nontext --nontext-days 3651"; do
    rc=0
    # shellcheck disable=SC2086
    run_prune "$home" $args >/dev/null || rc=$?
    assert_equals 2 "$rc" "'$args' is refused"
  done
  printf '\n' > "$home/config/data-nontext-retention-days"
  rc=0
  run_prune "$home" --nontext >/dev/null || rc=$?
  assert_equals 2 "$rc" "an empty config value is refused"
  # Outside --nontext, a bad value turns off only that part.
  printf 'soon\n' > "$home/config/data-nontext-retention-days"
  printf '7\n' > "$home/config/data-media-retention-days"
  make_task "$home" done-task
  start_clock "$home" done-task
  rc=0
  out=$(run_prune "$home") || rc=$?
  assert_equals 0 "$rc" "a bad non-text value does not stop a combined run"
  assert_contains "$out" "warning: data nontext retention skipped: " "the bad value is named: $out"
  assert_contains "$out" "BOOTSTRAP_INFO: data media retention: removed 3 files" "media retention still runs: $out"
  pass "nontext: contradictory options and out-of-range days exit 2, and a bad config value skips only its own part"
}

# --- runs that are cut short, and live work beside a run -----------------------

# hook_commands <name>: a PATH folder whose du, find, and rm log each call to
# $TMP_ROOT/<name>/calls and then run $TMP_ROOT/<name>/hook, when there is one,
# with the command's name and arguments, before the real command.
hook_commands() {
  local dir=$TMP_ROOT/$1 c
  mkdir -p "$dir/hooks"
  : > "$dir/calls"
  for c in du find rm; do
    {
      printf '#!/usr/bin/env bash\ndir=%q\nreal=%q\nc=%q\n' "$dir" "$(command -v "$c")" "$c"
      cat <<'SH'
printf '%s %s\n' "$c" "$*" >> "$dir/calls"
[ ! -f "$dir/hook" ] || bash "$dir/hook" "$c" "$*"
exec "$real" "$@"
SH
    } > "$dir/hooks/$c"
    chmod +x "$dir/hooks/$c"
  done
  printf '%s\n' "$dir/hooks"
}

# run_until_killed <hooks> <home>: one due run in a process group of its own,
# which its hook ends with `kill -KILL 0`.
run_until_killed() {
  ( set -m; PATH="$1:$PATH" FM_HOME="$2" bash "$PRUNE" --if-due >/dev/null 2>&1 & wait "$!" ) 2>/dev/null || true
}

# await_file <file>: wait up to 20s for <file>.
await_file() {
  local waited=0
  while [ ! -e "$1" ] && [ "$waited" -lt 200 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  [ -e "$1" ]
}

# media_home <name> <task>...: a home with media retention on and each task's
# clock already ten days old.
media_home() {
  local home task
  home=$(new_home "$1")
  shift
  printf '7\n' > "$home/config/data-media-retention-days"
  for task in "$@"; do
    make_task "$home" "$task"
    start_clock "$home" "$task"
  done
  printf '%s\n' "$home"
}

test_killed_run_resumes_where_it_stopped() {
  local home hooks out task f
  home=$(media_home resume a-task b-task c-task)
  hooks=$(hook_commands resume)
  # shellcheck disable=SC2016 # the hook expands these
  printf '%s\n' 'case "$1 $2" in du*/b-task/*) kill -KILL 0 ;; esac' > "$TMP_ROOT/resume/hook"
  run_until_killed "$hooks" "$home"
  assert_absent "$home/data/a-task/clip.mp4" "the first run should have finished a-task before it was killed"
  assert_present "$home/data/b-task/clip.mp4" "the first run was killed before it removed anything from b-task"
  assert_absent "$home/state/.data-retention-last" "a killed run must not start the next 12-hour interval"

  rm -f "$TMP_ROOT/resume/hook"
  : > "$TMP_ROOT/resume/calls"
  out=$(PATH="$hooks:$PATH" run_prune "$home" --if-due)
  assert_no_grep "data/a-task" "$TMP_ROOT/resume/calls" "the next run looked again at a task the killed run had finished"
  for task in a-task b-task c-task; do
    for f in $PRUNABLE; do assert_absent "$home/data/$task/$f" "two runs should have reached $task/$f"; done
  done
  assert_contains "$out" "BOOTSTRAP_INFO: data media retention: removed 9 files (0 MiB) from 3 torn-down tasks" \
    "the run that finishes the pass reports all of it: $out"
  assert_present "$home/state/.data-retention-last" "a completed pass starts the next interval"
  pass "resume: a run killed part-way goes on from the task it was in, and only a completed pass is recorded"
}

test_resumed_pass_still_clears_a_reopened_tasks_clock() {
  local home hooks
  home=$(media_home reopened a-task b-task)
  # Six days: a-task is finished in the first run without losing anything.
  start_clock "$home" a-task 6
  hooks=$(hook_commands reopened)
  # shellcheck disable=SC2016 # the hook expands these
  printf '%s\n' 'case "$1 $2" in du*/b-task/*) kill -KILL 0 ;; esac' > "$TMP_ROOT/reopened/hook"
  run_until_killed "$hooks" "$home"
  printf 'window=x\n' > "$home/state/a-task.meta"
  run_prune "$home" --if-due >/dev/null
  assert_absent "$home/state/data-media-retention/a-task.retired" \
    "a task that came back kept the clock of its earlier teardown, because the pass had finished its folder"
  assert_task_untouched "$home" a-task "a reopened task"
  pass "resume: a reopened task loses its old clock even when the pass has finished its folder"
}

test_folder_that_always_cuts_a_run_short_cannot_block_the_pass() {
  local home hooks out
  home=$(media_home stuck a-task b-task c-task)
  hooks=$(hook_commands stuck)
  # shellcheck disable=SC2016 # the hook expands these
  printf '%s\n' 'case "$1 $2" in du*/b-task/*) kill -KILL 0 ;; esac' > "$TMP_ROOT/stuck/hook"
  run_until_killed "$hooks" "$home"
  run_until_killed "$hooks" "$home"
  assert_absent "$home/data/c-task/clip.mp4" "the second run should reach c-task before it tries b-task again"
  run_until_killed "$hooks" "$home"
  out=$(PATH="$hooks:$PATH" run_prune "$home" --if-due)
  assert_contains "$out" "warning: data retention left data/b-task for the next pass" "the skipped folder is named: $out"
  assert_task_untouched "$home" b-task "a pass that gave up on it"
  assert_present "$home/state/.data-retention-last" "the pass should complete without the folder"
  pass "resume: a folder that cuts three runs short is left to the next pass, and the rest is done"
}

test_cut_pass_waits_while_the_archive_folder_is_away() {
  local home hooks out task
  home=$(media_home away a-task b-task)
  mkdir -p "$TMP_ROOT/away/archive"
  printf '%s\n' "$TMP_ROOT/away/archive" > "$home/config/data-archive-dir"
  hooks=$(hook_commands away)
  # shellcheck disable=SC2016 # the hook expands these
  printf '%s\n' 'case "$1 $2" in du*/b-task/*) kill -KILL 0 ;; esac' > "$TMP_ROOT/away/hook"
  run_until_killed "$hooks" "$home"
  rm -f "$TMP_ROOT/away/hook"

  mv "$TMP_ROOT/away/archive" "$TMP_ROOT/away/unplugged"
  out=$(run_prune "$home" --if-due)
  assert_contains "$out" "warning: data media and non-text retention skipped: the archive folder" "a missing archive folder is named: $out"
  assert_task_untouched "$home" b-task "a run without its archive folder"
  assert_absent "$home/state/.data-retention-last" "a pass whose archive folder is away is not a completed one"

  mv "$TMP_ROOT/away/unplugged" "$TMP_ROOT/away/archive"
  : > "$TMP_ROOT/away/calls"
  out=$(PATH="$hooks:$PATH" run_prune "$home" --if-due)
  assert_no_grep "data/a-task" "$TMP_ROOT/away/calls" "the pass lost its place while the archive folder was away"
  assert_contains "$out" "archived 6 files (0 MiB) from 2 torn-down tasks" "the pass goes on once the folder is back: $out"
  for task in a-task b-task; do
    assert_present "$TMP_ROOT/away/archive/$task/clip.mp4" "$task's clip should be in the archive"
  done
  assert_present "$home/state/.data-retention-last" "the completed pass starts the next interval"
  pass "resume: a pass cut short waits for its archive folder instead of being recorded as complete"
}

test_configuration_change_stops_a_run() {
  local home hooks out
  home=$(media_home reconfigured t-task)
  hooks=$(hook_commands reconfigured)
  # shellcheck disable=SC2016 # the hook expands these
  printf 'case "$1 $2" in du*/t-task/clip.mp4*) echo 400 > %q ;; esac\n' "$home/config/data-media-retention-days" \
    > "$TMP_ROOT/reconfigured/hook"
  out=$(PATH="$hooks:$PATH" run_prune "$home" --if-due)
  assert_contains "$out" "warning: data retention stopped: its configuration changed" "the run says why it stopped: $out"
  assert_task_untouched "$home" t-task "a run whose retention days were raised under it"
  assert_absent "$home/state/.data-retention-last" "a stopped run must not start the next interval"
  pass "live work: a run stops when a retention setting changes under it"
}

test_report_is_capped() {
  local home out
  home=$(new_home report-cap)
  awk 'BEGIN { for (i = 1; i <= 50; i++) print "warning: could not archive file " i "; it stays" }' > "$home/state/.data-retention-report"
  out=$(run_prune "$home" --report)
  assert_equals 41 "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "a long report is cut to 40 lines and a count: $out"
  assert_contains "$out" "10 more lines like these were dropped" "the report says how much it left out: $out"
  pass "background: a report never grows past 40 lines in the digest"
}

test_task_that_comes_alive_during_a_run_keeps_its_files() {
  local home hooks out how
  for how in meta row file link spawn; do
    home=$(media_home "alive-$how" t-task)
    hooks=$(hook_commands "alive-$how")
    awk '{ print } /^## Queued/ { print "- [ ] t-task - Reopened (repo: x) (kind: ship) (since 2026-10-01)" }' \
      "$home/data/backlog.md" > "$TMP_ROOT/alive-$how/reopened.md"
    # du sizes the files a run has already decided to remove.
    {
      printf 'home=%q\ndir=%q\nroot=%q\nhow=%q\n' "$home" "$TMP_ROOT/alive-$how" "$ROOT" "$how"
      cat <<'SH'
case "$1 $2" in du*/t-task/clip.mp4*) ;; *) exit 0 ;; esac
case "$how" in
  meta) printf 'window=x\n' > "$home/state/t-task.meta" ;;
  row) cp "$dir/reopened.md" "$home/data/backlog.md" ;;
  file) printf 'new\n' > "$home/data/t-task/new.txt" ;;
  link) ln -s /nonexistent "$home/data/t-task/new-link" ;;
  spawn)
    # A spawn that holds the task set now and records the task a second later.
    FM_STATE_OVERRIDE="$home/state" bash -c '. "$1/bin/fm-wake-lib.sh"
      fm_lock_try_acquire "$2/state/.task-set.lock" || exit 1
      fm_lock_set_role "$2/state/.task-set.lock" task-spawn
      : > "$3/held"
      sleep 1
      printf "window=x\n" > "$2/state/t-task.meta"
      fm_lock_release "$2/state/.task-set.lock"' _ "$root" "$home" "$dir" >/dev/null 2>&1 </dev/null &
    until [ -e "$dir/held" ]; do sleep 0.1; done
    ;;
esac
SH
    } > "$TMP_ROOT/alive-$how/hook"
    out=$(PATH="$hooks:$PATH" run_prune "$home" --if-due)
    assert_task_untouched "$home" t-task "a run during which the task came alive ($how)"
    assert_not_contains "$out" "removed" "nothing was removed, so nothing is reported ($how): $out"
  done
  pass "live work: a task spawned, reopened, or written to between the scan and the removal keeps its files"
}

test_scratch_and_nontext_recheck_the_task_too() {
  local home hooks
  home=$(new_home alive-parts)
  printf '7\n' > "$home/config/data-scratch-retention-days"
  printf '30\n' > "$home/config/data-nontext-retention-days"
  put "$home/data/scratch-task/brief.md" "# Task"
  put "$home/data/scratch-task/web/package.json" '{}'
  put "$home/data/scratch-task/web/node_modules/dep/index.js"
  find "$home/data/scratch-task" -exec perl -e 'my $t = time - 10 * 86400; utime $t, $t, @ARGV' {} +
  make_swept_task "$home" old-task 40 status
  hooks=$(hook_commands alive-parts)
  {
    printf 'home=%q\n' "$home"
    cat <<'SH'
case "$1 $2" in
  du*/scratch-task/web/node_modules*) printf 'window=x\n' > "$home/state/scratch-task.meta" ;;
  du*/old-task/*) printf 'window=x\n' > "$home/state/old-task.meta" ;;
esac
SH
  } > "$TMP_ROOT/alive-parts/hook"
  PATH="$hooks:$PATH" run_prune "$home" --if-due >/dev/null
  assert_present "$home/state/scratch-task.meta" "the hook should have run while the scratch part looked at the task"
  assert_present "$home/state/old-task.meta" "the hook should have run while the non-text part looked at the task"
  assert_present "$home/data/scratch-task/web/node_modules/dep/index.js" "a respawned task keeps its dependency folder"
  assert_not_swept "$home" old-task "a run during which the task was respawned"
  pass "live work: the scratch and non-text parts check the task again before they remove"
}

test_removal_holds_the_task_set_lock() {
  local home hooks
  home=$(media_home locked t-task)
  hooks=$(hook_commands locked)
  {
    printf 'home=%q\ndir=%q\n' "$home" "$TMP_ROOT/locked"
    cat <<'SH'
case "$1 $2" in
  rm*/t-task/clip.mp4*) cat "$home/state/.task-set.lock/role" > "$dir/role" ;;
  find*|du*) [ ! -e "$home/state/.task-set.lock" ] || printf '%s\n' "$1 $2" >> "$dir/walked-locked" ;;
esac
SH
  } > "$TMP_ROOT/locked/hook"
  PATH="$hooks:$PATH" run_prune "$home" --if-due >/dev/null
  assert_absent "$home/data/t-task/clip.mp4" "the run should remove the clip"
  assert_equals data-retention "$(cat "$TMP_ROOT/locked/role" 2>/dev/null)" "the removal ran without the task-set lock"
  assert_absent "$home/state/.task-set.lock" "the run left the task set locked"
  assert_absent "$TMP_ROOT/locked/walked-locked" "the run walked a folder while a spawn could be waiting for the lock"
  pass "live work: files go only while the run holds the task-set lock, under a role a spawn waits out"
}

test_two_runs_never_overlap() {
  local home hooks out pid
  home=$(media_home overlap t-task)
  hooks=$(hook_commands overlap)
  {
    printf 'dir=%q\n' "$TMP_ROOT/overlap"
    cat <<'SH'
case "$1 $2" in du*/t-task/clip.mp4*) ;; *) exit 0 ;; esac
: > "$dir/reached"
n=0
until [ -e "$dir/go" ] || [ "$n" -ge 200 ]; do sleep 0.1; n=$((n + 1)); done
SH
  } > "$TMP_ROOT/overlap/hook"
  PATH="$hooks:$PATH" run_prune "$home" --if-due > "$TMP_ROOT/overlap/first" &
  pid=$!
  await_file "$TMP_ROOT/overlap/reached" || fail "the first run never reached the task"
  out=$(run_prune "$home")
  assert_contains "$out" "warning: data retention skipped: another run is in progress" "a second run says why it did nothing: $out"
  assert_task_untouched "$home" t-task "a second run during the first"
  : > "$TMP_ROOT/overlap/go"
  wait "$pid"
  assert_absent "$home/data/t-task/clip.mp4" "the first run should finish its work"
  pass "live work: a run that finds another in progress does nothing"
}

test_background_run_belongs_to_its_session() {
  local home hooks out waited=0
  home=$(media_home session t-task)
  printf '4242\n' > "$home/state/.lock"
  out=$(run_prune "$home" --if-due --for-session 9999)
  assert_task_untouched "$home" t-task "a run for a session that no longer holds the lock"
  assert_absent "$home/state/.data-retention-last" "a run that stopped must not start the next interval"

  hooks=$(hook_commands session)
  # shellcheck disable=SC2016 # the hook expands these
  printf 'case "$1 $2" in du*/t-task/clip.mp4*) printf "9999\\n" > %q ;; esac\n' "$home/state/.lock" > "$TMP_ROOT/session/hook"
  out=$(PATH="$hooks:$PATH" run_prune "$home" --if-due --for-session 4242)
  assert_task_untouched "$home" t-task "a run whose session ended after the scan"
  assert_contains "$out" "a run stopped before it reached every folder" "a stopped run says so: $out"
  assert_absent "$home/state/.data-retention-last" "a run that stopped must not start the next interval"

  printf '4242\n' > "$home/state/.lock"
  out=$(run_prune "$home" --start 4242)
  [ -z "$out" ] || fail "starting a background run prints nothing: $out"
  await_file "$home/state/.data-retention-last" || fail "the background run never finished"
  assert_absent "$home/data/t-task/clip.mp4" "the background run should do the work"
  # The report waits for the run to let go of its lock.
  while out=$(run_prune "$home" --report) && [ -z "$out" ] && [ "$waited" -lt 100 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  assert_contains "$out" "BOOTSTRAP_INFO: data media retention: removed 3 files" "the report carries the run's lines: $out"
  out=$(run_prune "$home" --report)
  [ -z "$out" ] || fail "a report is printed once: $out"
  pass "background: a run stops when its session ends, and its lines wait for one report"
}

test_store_backlog_is_read_in_one_pass() {
  local home fakebin out
  home=$(new_home store)
  rm -f "$home/data/backlog.md"
  printf 'fleet-tasks\n' > "$home/config/tasks-axi-backend"
  printf '30\n' > "$home/config/data-nontext-retention-days"
  make_swept_task "$home" old-task 40 status
  make_swept_task "$home" linked-task 40 status
  fakebin=$(make_toolchain "$TMP_ROOT/store")
  mv "$fakebin/tasks-axi" "$fakebin/tasks-axi-probes"
  printf '%s\n' '{"tasks":[{"id":"row-1","state":"queued","body":""},{"id":"row-2","state":"queued","body":null},{"id":"row-3","state":"queued","body":"see data/linked-task/report.md"}]}' > "$fakebin/rows.json"
  # A store home's rows come only from tasks-axi, whose plain list shortens a
  # long body; row-3's link sits past the cut.
  {
    printf '#!/usr/bin/env bash\ndir=%q\n' "$fakebin"
    cat <<'SH'
printf '%s\n' "$*" >> "$dir/calls"
case " $* " in
  " show --help ") printf '%s\n' '  --any-home' ;;
  *" --help "*|*" --version "*) exec "$dir/tasks-axi-probes" "$@" ;;
  *" --json "*) cat "$dir/rows.json" ;;
  " list "*) printf 'count: 3\ntasks[3]{id,state,kind,repo,title,closed}:\n  row-1,queued,ship,x,One,\n  row-2,queued,ship,x,Two,\n  row-3,queued,ship,x,Three,\n' ;;
  " show "*) printf 'task:\n  id: %s\n' "$2" ;;
esac
SH
  } > "$fakebin/tasks-axi"
  chmod +x "$fakebin/tasks-axi"
  out=$(PATH="$fakebin:$PATH" run_prune "$home" --if-due)
  assert_swept "$home" old-task "a store home's run: $out" status
  assert_not_swept "$home" linked-task "a store home's run, for a folder an open row links"
  assert_equals 0 "$(grep -c '^show row-' "$fakebin/calls")" "a store home's open rows should come from one list, not a show each"
  pass "store backlog: open rows are read in one list however many there are"
}

# --- bootstrap seat -----------------------------------------------------------

make_toolchain() {  # <dir>
  local fakebin
  fakebin=$(fm_fakebin "$1")
  fm_fake_exit0 "$fakebin" node chrome-devtools-axi gh tmux
  fm_fake_version_tool "$fakebin" lavish-axi FM_FAKE_LAVISH_AXI_VERSION 0.1.46
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --version ] && printf '%s\n' '0.1.29'
exit 0
SH
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = get ] && [ "${2:-}" = --help ]; then printf '%s\n' 'Usage: treehouse get [--lease]'; fi
if [ "${1:-}" = lease ] && [ "${2:-}" = --help ]; then printf '%s\n' 'Usage: treehouse lease <name> [--lease-holder <holder>]'; fi
exit 0
SH
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --version ] && printf '%s\n' 'no-mistakes version v1.46.0 (fake)'
exit 0
SH
  # tasks-axi answers the version probes and lists an empty backlog.
  cat > "$fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "--version ") printf '%s\n' '0.2.7' ;;
  "update --help") printf '%s\n' 'usage: tasks-axi update <id> [flags]' '  --archive-body' ;;
  "mv --help") printf '%s\n' 'usage: tasks-axi mv <id> [<id>...] --to <path-or-dir>' ;;
  "list "*) printf '%s\n' 'count: 0' 'tasks: 0 tasks in this backlog' ;;
esac
exit 0
SH
  cat > "$fakebin/quota-axi" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --version ] && printf '%s\n' '0.1.29'
exit 0
SH
  chmod +x "$fakebin/gh-axi" "$fakebin/treehouse" "$fakebin/no-mistakes" "$fakebin/tasks-axi" "$fakebin/quota-axi"
  printf '%s\n' "$fakebin"
}

run_bootstrap() {  # <fakebin> <home> [extra env...]
  local fb=$1 home=$2
  shift 2
  PATH="$fb:$BASE_PATH" TMUX='' HERDR_ENV='' FM_HOME="$home" FM_BOOTSTRAP_NETWORK=skip \
    env "$@" "$ROOT/bin/fm-bootstrap.sh" 2>&1
}

test_bootstrap_never_runs_the_prune_in_a_split_start() {
  local home fb out f line="BOOTSTRAP_INFO: data media retention: removed 5 files (1 MiB) from 1 torn-down tasks quiet over 7 days"
  home=$(new_home boot)
  fb=$(make_toolchain "$TMP_ROOT/boot")
  printf 'tmux\n' > "$home/config/backend"
  printf '7\n' > "$home/config/data-media-retention-days"
  make_task "$home" done-task
  start_clock "$home" done-task
  mkdir -p "$home/state/inbox/handled"
  printf 'note\n' > "$home/state/inbox/handled/1790000000-old.note"
  fm_touch_epoch $(( $(date +%s) - 40 * 86400 )) "$home/state/inbox/handled/1790000000-old.note"

  out=$(run_bootstrap "$fb" "$home" FM_BOOTSTRAP_DETECT_ONLY=1)
  assert_not_contains "$out" "data media retention" "the read-only session path must not prune"
  assert_task_untouched "$home" done-task "the read-only session path"
  assert_present "$home/state/inbox/handled/1790000000-old.note" "the read-only session path must not archive"

  # Two background runs left the same line since the last start.
  printf '%s\n' "$line" "$line" > "$home/state/.data-retention-report"
  out=$(run_bootstrap "$fb" "$home")
  assert_task_untouched "$home" done-task "the blocking half"
  assert_equals 1 "$(printf '%s\n' "$out" | grep -cxF "$line")" "the blocking half should print the waiting report, each line once: $out"
  out=$(run_bootstrap "$fb" "$home")
  assert_not_contains "$out" "data media retention" "a report is printed by one session start only: $out"
  assert_present "$home/state/inbox/handled/1790000000-old.note" "the blocking half must not archive"
  out=$(run_bootstrap "$fb" "$home" FM_BOOTSTRAP_NETWORK=only)
  assert_contains "$out" "BOOTSTRAP_INFO: state archive: moved 1 handled note(s)" \
    "the deferred half should run the state archive: $out"
  assert_absent "$home/state/inbox/handled/1790000000-old.note" "the deferred half should archive the old note"
  assert_task_untouched "$home" done-task "the deferred half, whose bound and lease the prune would outlast,"
  out=$(run_bootstrap "$fb" "$home" FM_BOOTSTRAP_NETWORK=all)
  assert_contains "$out" "BOOTSTRAP_INFO: data media retention: removed 3 files" \
    "an unsplit bootstrap, which has no background worker, should run the prune: $out"
  for f in $PRUNABLE; do
    assert_absent "$home/data/done-task/$f" "the unsplit bootstrap should remove $f"
  done
  assert_present "$home/data/done-task/report.md" "the unsplit bootstrap must keep the report"
  pass "bootstrap: neither half of a split start runs the prune, the blocking half prints its report, and an unsplit run runs it"
}

test_dry_run_lists_media_and_removes_nothing
test_real_run_is_off_without_config
test_clock_starts_at_first_sight_of_teardown
test_configured_run_removes_only_media_of_retired_quiet_tasks
test_unreadable_backlog_removes_nothing
test_days_option_and_bad_values
test_scratch_retention_is_its_own_opt_in
test_scratch_dry_run_lists_and_removes_nothing
test_scratch_real_run_removes_only_clean_checkouts_and_dependency_folders
test_size_trigger_names_the_largest_torn_down_tasks
test_size_lines_are_reused_while_a_task_size_is_unchanged
test_if_due_runs_retention_at_most_every_twelve_hours
test_nontext_dry_run_is_the_default
test_nontext_apply_removes_only_non_text
test_nontext_needs_a_teardown_record_old_enough
test_nontext_reads_the_frozen_archive_after_a_backend_move
test_archive_moves_instead_of_deleting
test_nontext_keeps_linked_live_and_secondmate_folders
test_nontext_unreadable_row_removes_nothing
test_nontext_is_opt_in_on_real_runs
test_nontext_option_errors
test_killed_run_resumes_where_it_stopped
test_resumed_pass_still_clears_a_reopened_tasks_clock
test_folder_that_always_cuts_a_run_short_cannot_block_the_pass
test_cut_pass_waits_while_the_archive_folder_is_away
test_configuration_change_stops_a_run
test_report_is_capped
test_task_that_comes_alive_during_a_run_keeps_its_files
test_scratch_and_nontext_recheck_the_task_too
test_removal_holds_the_task_set_lock
test_two_runs_never_overlap
test_background_run_belongs_to_its_session
test_store_backlog_is_read_in_one_pass
test_bootstrap_never_runs_the_prune_in_a_split_start

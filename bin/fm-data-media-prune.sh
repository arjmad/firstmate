#!/usr/bin/env bash
# fm-data-media-prune.sh - the retention prune for torn-down tasks' data/<task>/
# directories, in three parts:
#   - media: remove the bulky video, audio, and disk images a task left once it
#     has been torn down and quiet for N days, keeping its reports and finals;
#   - scratch: once a task has been torn down and quiet for N days, apply
#     teardown's reproducible-scratch rule to it again
#     (bin/fm-data-scratch-prune.sh --keep-binaries), so clean pushed nested
#     checkouts and dependency folders a task kept from before that rule, or
#     from before its checkout was pushed, go too;
#   - size: when data/ as a whole is over a size trigger, name the largest
#     torn-down tasks and what each holds, so firstmate can propose a cleanup;
#   - non-text: once a task has been torn down N days (30 by default), remove
#     every non-text file it left and keep its text (below).
#
# Usage: fm-data-media-prune.sh [--dry-run] [--if-due] [--days <N>] [--scratch-days <N>]
#        fm-data-media-prune.sh --nontext [--apply] [--nontext-days <N>]
#        fm-data-media-prune.sh --start <session-lock-pid>
#        fm-data-media-prune.sh --report
#        --nontext
#          Run only the non-text part, as a dry run unless --apply is also
#          given: print one line per task folder it would free,
#            would free: <KiB> KiB in <n> files from data/<task>/, keeping <KiB> KiB
#          (`freed:` under --apply), then the summary line below and one
#            data nontext retention: skipped <a> linked from an open backlog row, <b> with no teardown record, <c> torn down or changed within <N> days
#          line. It starts no clock and runs no other part.
#        --apply
#          With --nontext only: remove the files it lists.
#        --nontext-days <N>
#          Non-text retention in whole days, 1 to 3650. Overrides the config.
#        --if-due
#          Run in full only when the last full --if-due pass finished at least
#          12 hours ago (state/.data-retention-last records it), going on with
#          one that was cut short ("A run cut short", below). A run inside
#          that interval skips the media, scratch, and non-text parts, still
#          clearing the clock of a task that is live again, and reuses each
#          size-trigger line from state/.data-size-cache whose task and KiB in this run's du
#          are unchanged. Retention is counted in whole days, so a session
#          start that comes sooner would only repeat the last run's whole-data/
#          walk, kept-checkout checks, and size scans: a clock starts, and
#          anything newly due goes, at the next full run instead, so a size
#          line is at most 12 hours stale. The background run and
#          bin/fm-bootstrap.sh pass it; a dry run ignores it, and a run without
#          it never reads or records any of these files.
#        --start <session-lock-pid>
#          Start an --if-due run in the background and return at once ("Where
#          it runs", below). bin/fm-startup-network.sh calls it. It starts
#          itself with --background and --for-session, which are internal.
#        --report
#          Print what background runs have reported since the last --report,
#          each distinct line once and at most 40, and empty
#          state/.data-retention-report.
#          It prints nothing while a run is in progress.
#        --dry-run
#          Classify exactly as a real run would, change nothing (not even the
#          retention clocks below), and print one
#          `would remove: <KiB> data/<task>/<path>` line per media file and
#          bin/fm-data-scratch-prune.sh's own `would remove` and `kept` lines
#          per scratch item, then the summary lines.
#        --days <N>
#          Media retention in whole days, 1 to 3650. Overrides the config.
#        --scratch-days <N>
#          Scratch retention in whole days, 1 to 3650. Overrides the config.
#
# Media and scratch retention are each opt-in per home, separately, so a home
# that opted in to one never starts the other. config/data-media-retention-days
# holds the media N and config/data-scratch-retention-days the scratch N; with
# a part's file absent and no option for it, a real run skips that part, while
# --dry-run previews it with the default of 7 days (the non-text part has its
# own opt-in, below). A real run belongs to the session that holds this home's
# lock; by hand, any other session uses only --dry-run or --nontext without
# --apply.
#
# Where it runs. Never on a session start's blocking path: a full run walks all
# of data/, which took about 7 minutes in one home (2026-12-23), and a session
# start has 120 seconds. bin/fm-startup-network.sh starts it with --start once
# its own stage is published. The run is detached, in its own process group, at
# low priority, bounded at 1800 seconds, and it stops when the session it was
# started for no longer holds state/.lock. What it prints goes to
# state/.data-retention-report, and the blocking half of the next locked session
# start (bin/fm-bootstrap.sh) prints that and empties it, so firstmate reads
# these lines one session start after the run. A bootstrap run by hand without
# the phase split has no such worker and runs this in the foreground.
#
# A run cut short. A due --if-due run keeps state/.data-retention-pass, a
# tab-separated journal it appends a line to as it goes: each task folder it
# finished, each it began that had something to look at, and what it removed.
# A later run skips the finished folders, takes those never begun next, and then
# those a run was cut short in, so every folder is reached over successive runs;
# one that cut 3 runs short is named in a warning and left to the next pass. The
# run that reaches the last folder reports the whole pass, stamps
# state/.data-retention-last, and removes the journal. A pass begun under other
# retention days starts over. A folder that turns up behind the pass, or a task
# torn down after its folder was finished, waits for the next one. While a part
# that is on cannot run (the archive folder is away, or a non-text read fails), a
# run does the other parts in one sitting and leaves the pass and the stamp alone,
# so the next run tries again. A kill between
# a removal and its line leaves those files, at most 200, out of the report's
# count; with an archive folder, moved-files.txt still names them.
#
# Safe beside live work. Only one real run goes at a time
# (state/.data-retention.lock): a second by hand warns and exits, and a
# background one first gives it a minute. The slow steps, which are the scans,
# the archive copies, and deleting a dependency folder, hold no lock. Then, for
# at most 200 files at a time, the run checks that nothing in the folder changed
# since before the scan, reads the backlog again, takes the task-set lock that a
# spawn or forced teardown takes (state/.task-set.lock, role data-retention), and
# checks once more that the task has no live record, open row, link, or young
# closing date. Only then does it remove, or rename scratch into
# data/.retention-trash to delete once the lock is released. A spawn waits those
# moments out (fm_task_set_lock_try_acquire). When the backlog or the archive
# folder can no longer be read, or a retention or archive setting changed since
# the run began, the run stops and the next one goes on. A row reopened between
# the backlog read and the removal, normally well under a second, is not seen:
# a backlog edit takes no lock this run could share.
#
# The size trigger is on in every home. config/data-size-trigger-mib holds a
# whole number of MiB from 1 to 16777216 (default 4096, which is 4 GiB); data/
# is measured with one du per run, after any removals, and the backlog is read
# only when a part needs it (--if-due above owns when a size line is reused).
#
# Output. A run that removed (or under --dry-run would remove) any media prints
#   BOOTSTRAP_INFO: data media retention: removed <n> files (<MiB> MiB) from <m> torn-down tasks quiet over <N> days
# and any scratch
#   BOOTSTRAP_INFO: data scratch retention: removed <n> items (<MiB> MiB) from <m> torn-down tasks quiet over <N> days
# and any non-text
#   BOOTSTRAP_INFO: data nontext retention: removed <n> files (<MiB> MiB) from <m> tasks torn down over <N> days
# (`would remove` under --dry-run), and nothing otherwise; --dry-run also prints
#   data media retention: would start the retention clock for <k> torn-down tasks
# when it would. When data/ is over the size trigger, it prints
#   BOOTSTRAP_INFO: data size: data/ holds <X>, over the <T> trigger; ...
# naming where each kind of content goes, then one line for each of the five
# largest torn-down tasks, largest first:
#   BOOTSTRAP_INFO: data size: <task> <MiB> MiB: <a> MiB clean checkouts, <b> MiB dependency folders, <c> MiB images, <d> MiB PDFs, <e> MiB other
# where clean checkouts and dependency folders are what scratch retention would
# remove from it today, images and PDFs are what only a captain-approved Drive
# batch moves (docs/configuration.md), and other is the rest, kept checkouts
# included. A problem is a `warning:` on stderr. An unusable option or config
# value exits 2, except the size trigger's, which warns and uses the default,
# and the non-text config's outside --nontext, which warns and skips that part;
# every other outcome exits 0 so a session start continues, and a backlog that
# cannot be read removes nothing.
#
# What counts as a task. Every directory directly under data/ that holds a
# brief.md (bin/fm-brief.sh writes it at dispatch) and is not a symlink. Other
# entries under data/ - the backlog, captain files, archives, boards - are
# never examined.
#
# When a task is torn down. None of its live records exists under state/
# (<task>.meta, <task>.status, <task>.inbox, <task>.turn-ended,
# <task>.backlog-close), and this home's backlog, read through tasks-axi at the
# start and again before each removal, holds no open row (any state but done)
# with its id. Teardown
# removes those records only after its landed-work gates pass and a refused
# teardown keeps the meta, so unlanded work and live or relaunched tasks keep
# their files; the backlog check keeps a briefed-but-unspawned task and a task
# whose captain call is still open (teardown retains its row) as well. When the
# backlog cannot be read - a manual backend, an absent markdown backlog, or a
# failing tasks-axi - the run warns and removes nothing.
#
# The retention clock. Teardown leaves no timestamp, so the first real run that
# finds a task torn down writes state/data-media-retention/<task>.retired and
# removes nothing from it that run; the clock is that file's modification time.
# A task whose records or open row come back loses its clock file, as does a
# task whose data directory is gone.
#
# When a task is quiet. For media, its clock file is older than N days and no
# regular file under data/<task>/ was modified within the last N days. For
# scratch, which teardown already applies with no clock, only the files count:
# none was modified within the last scratch N days. A failed scan counts as not
# quiet.
#
# What is removed. Only regular files (never symlinks or directories) under a
# torn-down, quiet task whose extension, in any case, is one of
#   video: mp4 mov m4v webm mkv avi
#   audio: mp3 wav m4a aac flac ogg opus
#   disk:  iso img raw qcow2 vmdk vdi dmg
# Still images, PDFs, and exports are never removed by this part: the
# captain's 2026-10-21 ruling moved those to Drive before anything is deleted
# (docs/fork-decisions/2026-10-26-task-media-retention.md), and only the
# non-text part below, from his 2026-11-21 ruling, removes them.
# and that is not a final. The task's own .md, .json, .txt, .html, and .htm
# files are always kept, and a media file is a final when, ignoring case,
#   - its name contains "final", or
#   - its base name appears in one of those text files whose own name contains
#     "final" (a finals manifest such as finals.json), or
#   - its base name appears in a "final" passage of any of those text files:
#     a Markdown heading that says "final" opens a passage that runs to the
#     next heading, and any other line that says "final" opens one that runs
#     to the next blank line or heading, so a "## Final renders" section and a
#     pretty-printed "finals" array are covered whole.
# A board page or report that merely embeds a render does not make it a final,
# so review renders and clip copies go while the page that showed them stays.
# Directories left empty are kept too.
# Nothing inside a git checkout is touched: a directory under data/<task>/ that
# holds a .git entry, and everything below it, is skipped whole, because its
# files may be work that has not landed anywhere.
#
# Archive instead of delete. With config/data-archive-dir holding an absolute
# folder, the media and non-text parts move each file to
# <folder>/<task>/<its path in the task> instead of deleting it: every copy is
# flushed to the disk and compared before its original goes, data/<task>/moved-files.txt lists where
# each went, and while the folder is missing or not writable neither part runs.
#
# What scratch retention removes. Exactly what
# `bin/fm-data-scratch-prune.sh --keep-binaries` removes from a torn-down,
# quiet task, whose header owns that rule: a nested checkout only when it is
# clean, holds no stash, and every commit it has is on a remote-tracking
# branch, and node_modules, .venv, and dist folders. Images, PDFs, reports,
# binaries, and every other file stay. A real run reports only what it
# removed; teardown and --dry-run name each kept checkout and why. As at
# teardown, a secondmate's data/<id>/ is never touched: an id
# data/secondmates.md names, or a folder holding a children/ directory of
# retired children's records, is skipped.
#
# The non-text part (docs/fork-decisions/2026-11-21-task-text-kept-media-swept.md).
# It is opt-in per home by config/data-nontext-retention-days, which holds its
# N. With that file present, a real run - the bootstrap's --if-due run included
# - applies it and prints only its summary line, and --dry-run previews it with
# per-folder lines; with the file absent, only --nontext runs it, with N 30.
# It needs a task (above) that is torn down, has a teardown record, is not
# linked from an open backlog row, and is quiet:
#   - Teardown record: data/<task>/status.log or status.<n>.log, which
#     teardown copies there under config/status-archive (bin/fm-teardown.sh),
#     or the closing date tasks-axi stamps on the task's done row when
#     teardown closes it, as tasks-axi reads it from the backlog's done rows
#     and from its markdown Done archive's rows, the frozen one included in a
#     home that has since moved to another backend. A task with neither is
#     skipped; a status log counts only as status.log or status.<digits>.log. In this fork teardown keeps those
#     status logs at every age (D5 keep-forever); a task torn down before that
#     change may have lost its log, leaving its done row as the only record.
#   - Torn down N days: the newest closing date is at least N + 1 whole UTC
#     days old (the extra day absorbs the stamp's time zone), and no regular
#     file under data/<task>/ was modified within N days. The archived status
#     log is a fresh copy written at teardown, so its own age is the teardown
#     time; a reused id's newer files keep the folder.
#   - Linked: an open (any state but done) row whose id is the task, or whose
#     text names data/<task> by any path: its block in a markdown backlog, or
#     its entry in `tasks-axi list --json`, each read in one pass, else its own
#     `tasks-axi show --full`. A row that cannot be read stops the part,
#     removing nothing.
# As with scratch, a secondmate's folder is skipped, and so is everything inside
# a git checkout, as for media. Only regular files go, never symlinks or
# directories, whose extension, in any case, is one of
#   images:   png jpg jpeg gif webp heic heif tif tiff bmp avif ico psd
#   video:    mp4 mov m4v webm mkv avi
#   audio:    mp3 wav m4a aac flac ogg opus
#   pdf:      pdf
#   db:       db sqlite sqlite3 db-wal db-shm sqlite-wal sqlite-shm duckdb
#   archives: zip tar gz tgz bz2 xz zst 7z rar
#   disk:     iso img raw qcow2 vmdk vdi dmg
# or that is a data or log text file over 1 MiB: log json jsonl ndjson csv tsv
# xml, except status.log and status.<n>.log, which always stay. 1 MiB is above
# the 99th percentile of every one of those kinds in a measured home (json 277
# KiB, csv 639 KiB, log 626 KiB), so only machine dumps exceed it. Everything
# else stays: md, txt, html, toml, yaml, svg, meta, briefs, reports, status,
# every file kind not listed, and finals too, which this part does not exempt.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
# shellcheck source=bin/fm-tasks-axi-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"

DRY_RUN=0
IF_DUE=0
START_PID=
BACKGROUND_PID=
SESSION_PID=
REPORT_ONLY=0
DAYS=
SCRATCH_DAYS=
NONTEXT_ONLY=0
APPLY=0
NONTEXT_DAYS=
DEFAULT_NONTEXT_DAYS=30
NONTEXT_FLOOR_KIB=1024
DEFAULT_DRY_RUN_DAYS=7
MAX_DAYS=3650
DEFAULT_SIZE_MIB=4096
MAX_SIZE_MIB=16777216
SIZE_TASKS=5
CLOCKS="$STATE/data-media-retention"
RETENTION_STAMP="$STATE/.data-retention-last"
RETENTION_INTERVAL_MINUTES=720
SIZE_CACHE="$STATE/.data-size-cache"
# The header's "Where it runs", "A run cut short", and "Safe beside live work"
# own what each of these is for.
RUN_LOCK="$STATE/.data-retention.lock"
PASS_FILE="$STATE/.data-retention-pass"
REPORT_FILE="$STATE/.data-retention-report"
TASK_SET_LOCK=
TRASH="$DATA/.retention-trash"
RUN_SECONDS=1800
SCAN_BATCH=200
HOLD_FILES=200
MAX_CUT_TRIES=3
REPORT_LINES=40

usage() {
  sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --if-due) IF_DUE=1 ;;
    --nontext) NONTEXT_ONLY=1 ;;
    --apply) APPLY=1 ;;
    --report) REPORT_ONLY=1 ;;
    --start|--background|--for-session)
      # Compared whole, never signalled: a Windows session's pid carries a tag.
      case "${2:-}" in ''|*[[:space:]]*) echo "error: $1 needs the session lock's pid" >&2; exit 2 ;; esac
      case "$1" in
        --start) START_PID=$2 ;;
        --background) BACKGROUND_PID=$2 ;;
        *) SESSION_PID=$2 ;;
      esac
      shift
      ;;
    --days|--scratch-days|--nontext-days)
      [ $# -ge 2 ] || { echo "error: $1 needs a value" >&2; exit 2; }
      case "$1" in
        --days) DAYS=$2 ;;
        --scratch-days) SCRATCH_DAYS=$2 ;;
        *) NONTEXT_DAYS=$2 ;;
      esac
      shift
      ;;
    -h|--help) usage; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

# --- background runs and their report (header, "Where it runs") ---------------

if [ -n "$START_PID" ]; then
  # Its own process group, like the deferred startup worker's, so nothing that
  # ends the caller's group ends the run.
  set -m 2>/dev/null || true
  nohup nice -n 10 "$SCRIPT_DIR/fm-data-media-prune.sh" --background "$START_PID" >/dev/null 2>&1 </dev/null &
  exit 0
fi
if [ -n "$BACKGROUND_PID" ]; then
  # Each line is recorded as it is printed, so a run that is killed loses none.
  (FM_EXEC_TIMED_OWNER_PID=$$ fm_exec_timed "$RUN_SECONDS" 10 \
    "$SCRIPT_DIR/fm-data-media-prune.sh" --if-due --for-session "$BACKGROUND_PID") 2>&1 </dev/null \
    | while IFS= read -r reported; do printf '%s\n' "$reported" >> "$REPORT_FILE"; done
  ! fm_timed_out "${PIPESTATUS[0]}" \
    || echo "BOOTSTRAP_INFO: data retention: a run stopped at its ${RUN_SECONDS}s bound; the next session start continues it" >> "$REPORT_FILE"
  exit 0
fi
if [ "$REPORT_ONLY" -eq 1 ]; then
  [ -s "$REPORT_FILE" ] || exit 0
  # shellcheck source=bin/fm-wake-lib.sh disable=SC1091
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  # A run still writing keeps its lines for the next report.
  fm_lock_try_acquire "$RUN_LOCK" || exit 0
  # Emptied rather than removed: a run may be opening it to append. Capped,
  # since a full archive disk warns once per file and this lands in the digest.
  awk -v max="$REPORT_LINES" '!seen[$0]++ && ++n <= max
    END { if (n > max) printf "warning: data retention: %d more lines like these were dropped\n", n - max }' "$REPORT_FILE" \
    && : > "$REPORT_FILE"
  fm_lock_release "$RUN_LOCK"
  exit 0
fi

# config_value <file>: print the file's value with whitespace removed, nothing
# when it is absent, and exit 2 when it is present but empty.
config_value() {
  local v
  [ -f "$1" ] || return 0
  v=$(tr -d '[:space:]' < "$1")
  [ -n "$v" ] || { echo "error: $1 is empty" >&2; exit 2; }
  printf '%s' "$v"
}

# whole_number <value> <max> <what>: print <value> without leading zeros, or
# exit 2 naming <what>. Digits only and no more of them after leading zeros
# than <max> has, so the arithmetic below can neither overflow nor read it as
# octal.
whole_number() {
  local v
  case "$1" in
    ''|*[!0-9]*) echo "error: $3 must be a whole number from 1 to $2, got '$1'" >&2; exit 2 ;;
  esac
  v=$(printf '%s' "$1" | sed 's/^0*//')
  if [ -z "$v" ] || [ "${#v}" -gt "${#2}" ] || [ "$v" -gt "$2" ]; then
    echo "error: $3 must be a whole number from 1 to $2" >&2
    exit 2
  fi
  printf '%s' "$v"
}

# retention_config: the settings a removal relies on, as they are now. A run
# can last half an hour, and removing one of these files is how a home pauses it.
retention_config() {
  local f
  for f in data-media-retention-days data-scratch-retention-days data-nontext-retention-days data-archive-dir; do
    printf '%s=%s;' "$f" "$(cat "$CONFIG/$f" 2>&1)"
  done
}
CONFIG_SEEN=$(retention_config)

# retention_days <option value> <config file>: the part's N, or nothing when a
# real run skips that part (header).
retention_days() {
  local v=$1
  [ -n "$v" ] || v=$(config_value "$2") || exit 2
  if [ -z "$v" ]; then
    [ "$DRY_RUN" -eq 1 ] || return 0
    v=$DEFAULT_DRY_RUN_DAYS
  fi
  whole_number "$v" "$MAX_DAYS" "retention days" || exit 2
}

if [ "$NONTEXT_ONLY" -eq 1 ]; then
  # --nontext runs that part alone, so the other parts' options do not apply.
  if [ "$IF_DUE" -eq 1 ] || [ -n "$DAYS" ] || [ -n "$SCRATCH_DAYS" ]; then
    echo "error: --nontext runs only the non-text part; drop --if-due, --days, and --scratch-days" >&2
    exit 2
  fi
  [ "$APPLY" -eq 0 ] || [ "$DRY_RUN" -eq 0 ] || { echo "error: --apply and --dry-run contradict each other" >&2; exit 2; }
  [ -n "$NONTEXT_DAYS" ] || NONTEXT_DAYS=$(config_value "$CONFIG/data-nontext-retention-days") || exit 2
  NONTEXT_DAYS=$(whole_number "${NONTEXT_DAYS:-$DEFAULT_NONTEXT_DAYS}" "$MAX_DAYS" "retention days") || exit 2
  NONTEXT_DRY=$((1 - APPLY))
else
  [ "$APPLY" -eq 0 ] || { echo "error: --apply needs --nontext" >&2; exit 2; }
  # Only the config opts a real run in, so an option alone never deletes.
  [ -z "$NONTEXT_DAYS" ] || { echo "error: --nontext-days needs --nontext" >&2; exit 2; }
  DAYS=$(retention_days "$DAYS" "$CONFIG/data-media-retention-days") || exit 2
  SCRATCH_DAYS=$(retention_days "$SCRATCH_DAYS" "$CONFIG/data-scratch-retention-days") || exit 2
  # The non-text part runs here only when the home opted in (header); an
  # unusable value turns off only that part, so the others still run.
  if ! NONTEXT_DAYS=$(config_value "$CONFIG/data-nontext-retention-days" 2>/dev/null) \
    || { [ -n "$NONTEXT_DAYS" ] && ! NONTEXT_DAYS=$(whole_number "$NONTEXT_DAYS" "$MAX_DAYS" "retention days" 2>/dev/null); }; then
    echo "warning: data nontext retention skipped: $CONFIG/data-nontext-retention-days is not a whole number of days from 1 to $MAX_DAYS" >&2
    NONTEXT_DAYS=
  fi
  NONTEXT_DRY=$DRY_RUN
fi
# Per-folder lines from the non-text part for a run by hand, never the bootstrap's.
NONTEXT_VERBOSE=0
[ "$NONTEXT_ONLY" -eq 0 ] && [ "$DRY_RUN" -eq 0 ] || NONTEXT_VERBOSE=1
# The size trigger only reports, so an unusable value falls back to the
# default with a warning rather than stopping the retention a home opted in to.
SIZE_MIB=$(config_value "$CONFIG/data-size-trigger-mib" 2>/dev/null) || SIZE_MIB=bad
SIZE_MIB=$(whole_number "${SIZE_MIB:-$DEFAULT_SIZE_MIB}" "$MAX_SIZE_MIB" "the data size trigger in MiB" 2>/dev/null) || {
  echo "warning: $CONFIG/data-size-trigger-mib is not a whole number of MiB from 1 to $MAX_SIZE_MIB; using $DEFAULT_SIZE_MIB" >&2
  SIZE_MIB=$DEFAULT_SIZE_MIB
}

# --- one run at a time ---------------------------------------------------------

WORK=
TASK_SET_HELD=0
MUTATES=1
[ "$DRY_RUN" -eq 0 ] || MUTATES=0
[ "$NONTEXT_ONLY" -eq 0 ] || [ "$APPLY" -eq 1 ] || MUTATES=0
RUN_LOCK_HELD=0
# shellcheck disable=SC2329 # the EXIT trap below calls it
release_all() {
  [ "$TASK_SET_HELD" -eq 0 ] || fm_lock_release "$TASK_SET_LOCK"
  [ "$RUN_LOCK_HELD" -eq 0 ] || fm_lock_release "$RUN_LOCK"
  [ -z "$WORK" ] || rm -rf "$WORK"
}
trap release_all EXIT

# session_current: false once the session a background run belongs to no longer
# holds the fleet lock. A run by hand has no session to check.
session_current() {
  local pid=
  [ -n "$SESSION_PID" ] || return 0
  { IFS= read -r pid < "$STATE/.lock"; } 2>/dev/null
  [ "$pid" = "$SESSION_PID" ]
}

# take_run_lock: exits when another run is in progress. A background run gives a
# run whose own session just ended a minute to notice and stop.
take_run_lock() {
  local tries=0 max=0
  [ "$MUTATES" -eq 1 ] && [ "$RUN_LOCK_HELD" -eq 0 ] || return 0
  # shellcheck source=bin/fm-wake-lib.sh disable=SC1091
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  TASK_SET_LOCK=$(fm_task_set_lock_path "$STATE") || exit 0
  [ -z "$SESSION_PID" ] || max=60
  while ! fm_lock_try_acquire "$RUN_LOCK"; do
    if [ "$tries" -ge "$max" ]; then
      [ -n "$SESSION_PID" ] || echo "warning: data retention skipped: another run is in progress (pid ${FM_LOCK_HELD_PID:-unknown})" >&2
      exit 0
    fi
    tries=$((tries + 1))
    sleep 1
  done
  RUN_LOCK_HELD=1
}

[ -d "$DATA" ] || exit 0
DATA=$(CDPATH='' cd "$DATA" && pwd) || exit 0  # archiving works from another folder
TRASH="$DATA/.retention-trash"
if [ -n "$DAYS" ] || [ -n "$SCRATCH_DAYS" ] || [ -n "$NONTEXT_DAYS" ]; then
  take_run_lock
  if [ "$MUTATES" -eq 1 ]; then
    # What a killed run had already renamed out of a task folder.
    rm -rf -- "${TRASH:?}"
    # A pass that finished but was killed before it was recorded.
    if [ -f "$PASS_FILE" ] && [ "$(tail -n 1 "$PASS_FILE")" = finished ]; then
      touch -r "$PASS_FILE" "$RETENTION_STAMP" && rm -f "$PASS_FILE"
    fi
  fi
fi

# --if-due (header): inside the interval, DUE=0 leaves both parts off; a live
# task's clock is still cleared (CLOCK_DAYS), since that costs no scan.
CLOCK_DAYS=$DAYS
DUE=1
if [ "$IF_DUE" -eq 1 ] && [ "$DRY_RUN" -eq 0 ] && [ -f "$RETENTION_STAMP" ] \
  && [ -n "$(find "$RETENTION_STAMP" -mmin "-$RETENTION_INTERVAL_MINUTES" -print 2>/dev/null)" ]; then
  DUE=0
  DAYS=
  SCRATCH_DAYS=
  NONTEXT_DAYS=
fi
# The summaries name these even when a part goes off below: an earlier run of
# this pass may have removed files with it on.
MEDIA_N=$DAYS
SCRATCH_N=$SCRATCH_DAYS
NONTEXT_N=$NONTEXT_DAYS
# config/data-archive-dir (header): an archive that is not there, such as an
# unplugged disk, stops both removing parts rather than letting them delete.
ARCHIVE_DIR=
# 1 once a part that is on cannot run now (header, "A run cut short").
PASS_WAITS=0
if [ -e "$CONFIG/data-archive-dir" ]; then
  ARCHIVE_DIR=$(sed -n 1p "$CONFIG/data-archive-dir" 2>/dev/null)
  [ -n "$ARCHIVE_DIR" ] || ARCHIVE_DIR=empty
  case "$ARCHIVE_DIR" in /*) ;; *) ARCHIVE_DIR="not an absolute path: $ARCHIVE_DIR" ;; esac
  if [ ! -d "$ARCHIVE_DIR" ] || [ ! -w "$ARCHIVE_DIR" ]; then
    echo "warning: data media and non-text retention skipped: the archive folder in $CONFIG/data-archive-dir cannot be written ($ARCHIVE_DIR)" >&2
    DAYS=
    NONTEXT_DAYS=
    PASS_WAITS=1
  fi
fi
QUIET_MINUTES=$((${DAYS:-0} * 1440))
SCRATCH_QUIET_MINUTES=$((${SCRATCH_DAYS:-0} * 1440))
NONTEXT_QUIET_MINUTES=$((${NONTEXT_DAYS:-0} * 1440))

# measure_data: data/'s size and each top-level entry's, in KiB, from one du,
# and whether data/ is over the size trigger.
DATA_REAL=$(cd "$DATA" && pwd -P) || exit 0
measure_data() {
  DU_OUT=$(du -k -d 1 "$DATA_REAL" 2>/dev/null)
  DATA_KIB=$(printf '%s\n' "$DU_OUT" | awk -F '\t' -v d="$DATA_REAL" '$2 == d { print $1 }')
  case "$DATA_KIB" in ''|*[!0-9]*) DATA_KIB=0 ;; esac
  OVER_SIZE=0
  [ "$DATA_KIB" -le $((SIZE_MIB * 1024)) ] || OVER_SIZE=1
  # --nontext reports only its own part, never the size trigger.
  [ "$NONTEXT_ONLY" -eq 0 ] || OVER_SIZE=0
}
# The du walks all of data/, so it comes last in a run that has other work: a
# run cut short in it has nothing left to repeat but the du.
if [ -z "$CLOCK_DAYS" ] && [ -z "$SCRATCH_DAYS" ] && [ -z "$NONTEXT_DAYS" ]; then
  measure_data
  [ "$OVER_SIZE" -eq 1 ] || exit 0
  take_run_lock
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-data-media-prune.XXXXXX") || { echo "warning: data media retention skipped: cannot create a scratch directory" >&2; exit 0; }

# human_kib <KiB>: a size in GiB to one decimal from 1 GiB up, else in MiB.
human_kib() {
  awk -v k="$1" 'BEGIN { if (k >= 1048576) printf "%.1f GiB", k / 1048576; else printf "%d MiB", k / 1024 }'
}

# size_line <tail>: the size trigger's first line, when data/ is over it.
size_line() {
  [ "$OVER_SIZE" -eq 1 ] || return 0
  printf 'BOOTSTRAP_INFO: data size: data/ holds %s, over the %s trigger; %s\n' \
    "$(human_kib "$DATA_KIB")" "$(human_kib $((SIZE_MIB * 1024)))" "$1"
}

# The backlog read. backlog_skip ends a run whose first read fails; a manual
# backend, an absent markdown file, or a failing tasks-axi all do.
backlog_skip() {  # <why>
  echo "warning: data media retention skipped: the backlog could not be read ($1)" >&2
  [ "$NONTEXT_ONLY" -eq 1 ] || [ -n "${OVER_SIZE:-}" ] || measure_data
  [ -n "${OVER_SIZE:-}" ] || OVER_SIZE=0
  size_line "torn-down tasks are unknown because the backlog could not be read"
  exit 0
}
! fm_backlog_backend_manual "$CONFIG" || backlog_skip "config/backlog-backend is manual"
fm_backlog_tasks_axi_addressing "$DATA" || backlog_skip "${FM_BACKLOG_TRANSITION_ERROR:-no backlog backend}"
[ -z "$FM_BACKLOG_AXI_FILE" ] || [ -f "$FM_BACKLOG_AXI_FILE" ] || backlog_skip "$FM_BACKLOG_AXI_FILE is missing"
# tasks-axi quotes an id that reads as a number or keyword, such as "001".
unquote_ids() {
  sed 's/^  "\([A-Za-z0-9._-]*\)",/  \1,/'
}
# A non-text read that fails turns only that part off for this run, and stops a
# run that is already working through a due pass, so the next can continue it.
nontext_off() {  # <why>
  echo "warning: data nontext retention skipped: $1" >&2
  NONTEXT_DAYS=
  PASS_WAITS=1
  [ "${JOURNAL:-}" != "$PASS_FILE" ] || STOP=1
}
# dn(<YYYY-MM-DD>): a day number, so two dates' difference is whole days.
DAY_AWK='function dn(s,  y, m, d) {
  y = substr(s, 1, 4) + 0; m = substr(s, 6, 2) + 0; d = substr(s, 9, 2) + 0
  if (m <= 2) { y--; m += 12 }
  return 365 * y + int(y / 4) - int(y / 100) + int(y / 400) + int((153 * (m - 3) + 2) / 5) + d
}'
# Newline-framed lists, so a membership test is a case match rather than a fork.
NL='
'
OPEN_IDS=$NL
LINKED=$NL
CLOSED_IDS=$NL
YOUNG_IDS=$NL
SECONDMATE_IDS=$NL
ARCHIVE_SUMS=

# data_links: the folder names stdin's text links as data/<name>. A link may be
# relative or absolute, and prose may end it with a period.
data_links() {
  grep -o 'data/[A-Za-z0-9._-][A-Za-z0-9._-]*' | sed 's|^data/||; s/\.*$//'
}

# closed_dates: "<id> <YYYY-MM-DD>" for each done row in a tasks-axi list.
closed_dates() {
  unquote_ids | sed -n 's/^  \([A-Za-z0-9._-]*\),done,.*,\([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\)$/\1 \2/p'
}
# archive_closed_dates <archive>: closed_dates for every row in the markdown
# Done archive. tasks-axi will not read the archive as a backlog, so its rows
# are replayed under one scratch Done section, as bin/fm-captain-hold.sh does,
# and tasks-axi's own parser reads each closing date.
archive_closed_dates() {
  local out
  rm -rf "$WORK/archive"
  mkdir "$WORK/archive" || return 1
  printf 'backend = "markdown"\n' > "$WORK/archive/.tasks.toml" || return 1
  {
    printf '## Done\n'
    awk '/^- \[.\] / { inrow = 1; print; next }
      inrow && ($0 == "" || $0 ~ /^[[:space:]]/) { print; next }
      { inrow = 0 }' "$1"
  } > "$WORK/archive/backlog.md" || return 1
  out=$(cd "$WORK/archive" && FM_TASKS_AXI_TIMEOUT=${FM_TASKS_AXI_TIMEOUT:-30} \
    fm_tasks_axi list --state "done" --fields closed --limit 1000000 --file "$WORK/archive/backlog.md" --backend markdown 2>&1) || return 1
  printf '%s\n' "$out" | grep -q '^count: [0-9]' || return 1
  printf '%s\n' "$out" | closed_dates
}

# read_linked: $WORK/linked, the folders open rows link (header). One pass reads
# them all: the blocks of a markdown backlog, else one JSON list, which unlike
# the plain list never shortens a row's text. Only an open id with no text there
# costs its own `show`.
read_linked() {
  local id row file_args=()
  : > "$WORK/linked"
  : > "$WORK/read-ids"
  if [ -n "$FM_BACKLOG_AXI_FILE" ]; then
    file_args=(--file "$FM_BACKLOG_AXI_FILE")
    awk 'FILENAME == ARGV[1] { if ($0 != "") open[$0] = 1; next }
      /^- \[.\] / { id = substr($0, 7); sub(/ .*/, "", id); inrow = (id in open)
        if (inrow) print "@@" id; if (inrow) print; next }
      inrow && ($0 == "" || $0 ~ /^[[:space:]]/) { print; next }
      { inrow = 0 }' "$WORK/open-ids" "$FM_BACKLOG_AXI_FILE" > "$WORK/open-text" \
      || { nontext_off "the backlog file could not be read: $FM_BACKLOG_AXI_FILE"; return; }
    data_links < "$WORK/open-text" >> "$WORK/linked"
    sed -n 's/^@@//p' "$WORK/open-text" | sort -u > "$WORK/read-ids"
  elif command -v jq >/dev/null 2>&1 \
    && FM_TASKS_AXI_TIMEOUT=${FM_TASKS_AXI_TIMEOUT:-30} fm_backlog_row_list "$DATA" --limit 1000000 --json > "$WORK/rows.json" 2>/dev/null \
    && jq -r '.tasks[] | select(.state != "done") | .. | strings' "$WORK/rows.json" > "$WORK/open-text" 2>/dev/null \
    && jq -r '.tasks[] | select(.state != "done") | .id' "$WORK/rows.json" 2>/dev/null | sort -u > "$WORK/json-ids"; then
    data_links < "$WORK/open-text" >> "$WORK/linked"
    mv "$WORK/json-ids" "$WORK/read-ids"
  fi
  comm -23 "$WORK/open-ids" "$WORK/read-ids" > "$WORK/unread-ids"
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    if ! row=$(cd "$FM_BACKLOG_AXI_ROOT" 2>/dev/null \
      && FM_TASKS_AXI_TIMEOUT=${FM_TASKS_AXI_TIMEOUT:-30} fm_tasks_axi show "$id" --full ${file_args[@]+"${file_args[@]}"} 2>&1 </dev/null) \
      || ! printf '%s\n' "$row" | grep -qxF -e "  id: $id" -e "  id: \"$id\""; then
      nontext_off "open backlog row $id could not be read"
      return
    fi
    printf '%s\n' "$row" | data_links >> "$WORK/linked"
  done < "$WORK/unread-ids"
}

# read_closed: $WORK/closed, each done task's closing dates (header), from the
# list read_backlog just made and the Done archives. The archives are replayed
# again only when their bytes changed.
read_closed() {
  local archive archive_rc sums archives=()
  archive=$(fm_backlog_markdown_archive "$DATA")
  archive_rc=$?
  archives=("$archive")
  # A home moved off the markdown backlog keeps its Done archive as a frozen
  # copy, the only closing date of every task finished before the move. It sits
  # where the markdown configuration says, or at the default when that setting
  # came later; both are read, and a task's newest date counts (YOUNG_IDS).
  if [ "$archive_rc" -eq 1 ]; then
    archive=$(fm_backlog_markdown_archive "$DATA" frozen)
    archive_rc=$?
    archives=("$archive")
    [ "$archive" = "$DATA/done-archive.md" ] || archives+=("$DATA/done-archive.md")
  fi
  [ "$archive_rc" -eq 0 ] || { nontext_off "the backlog's Done archive could not be located"; return; }
  sums="read $(cksum "${archives[@]}" 2>&1)"
  if [ "$sums" != "$ARCHIVE_SUMS" ]; then
    : > "$WORK/archive-closed"
    for archive in "${archives[@]}"; do
      if [ -f "$archive" ]; then
        archive_closed_dates "$archive" >> "$WORK/archive-closed" \
          || { nontext_off "the backlog's Done archive could not be read: $archive"; return; }
      elif [ -e "$archive" ]; then
        nontext_off "the backlog's Done archive is not a file: $archive"
        return
      elif [ -d "${archive%/*}" ] && [ ! -x "${archive%/*}" ]; then
        nontext_off "the backlog's Done archive folder cannot be searched: $archive"
        return
      fi
    done
    ARCHIVE_SUMS=$sums
  fi
  { printf '%s\n' "$BACKLOG_OUT" | closed_dates; cat "$WORK/archive-closed"; } > "$WORK/closed"
}

# read_backlog: every backlog fact a removal relies on, read now: the open ids,
# and for the non-text part the folders open rows link, the tasks with a closing
# date, and those whose newest one is under N + 1 whole UTC days old. Returns 1
# with BACKLOG_ERROR when the list itself cannot be read.
read_backlog() {
  local rc
  BACKLOG_OUT=$(FM_TASKS_AXI_TIMEOUT=${FM_TASKS_AXI_TIMEOUT:-30} fm_backlog_row_list "$DATA" --limit 1000000 --fields closed 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] || ! printf '%s\n' "$BACKLOG_OUT" | grep -q '^count: [0-9]'; then
    BACKLOG_ERROR=$(printf '%s\n' "$BACKLOG_OUT" | sed -n '1p')
    return 1
  fi
  printf '%s\n' "$BACKLOG_OUT" | unquote_ids | sed -n 's/^  \([A-Za-z0-9._-]*\),\([a-z_]*\),.*/\1 \2/p' \
    | awk '$2 != "done" { print $1 }' | sort -u > "$WORK/open-ids"
  OPEN_IDS="$NL$(cat "$WORK/open-ids")$NL"
  # Every id data/secondmates.md names, as whole words.
  SECONDMATE_IDS="$NL$( [ ! -f "$DATA/secondmates.md" ] || grep -o '[A-Za-z0-9._-][A-Za-z0-9._-]*' "$DATA/secondmates.md" | sort -u)$NL"
  [ -z "$NONTEXT_DAYS" ] || read_linked
  [ -z "$NONTEXT_DAYS" ] || read_closed
  [ -n "$NONTEXT_DAYS" ] || return 0
  LINKED="$NL$(sort -u "$WORK/linked")$NL"
  CLOSED_IDS="$NL$(awk '{ print $1 }' "$WORK/closed" | sort -u)$NL"
  YOUNG_IDS="$NL$(awk -v today="$(date -u +%Y-%m-%d)" -v n="$NONTEXT_DAYS" "$DAY_AWK"'
    { d = dn($2); if (!($1 in last) || d > last[$1]) last[$1] = d }
    END { t = dn(today); for (id in last) if (t - last[id] < n + 1) print id }' "$WORK/closed" | sort -u)$NL"
}
read_backlog || backlog_skip "$BACKLOG_ERROR"

task_is_live() {  # <task>
  local suffix
  for suffix in meta status inbox turn-ended backlog-close; do
    if [ -e "$STATE/$1.$suffix" ] || [ -L "$STATE/$1.$suffix" ]; then
      return 0
    fi
  done
  case "$OPEN_IDS" in *"$NL$1$NL"*) return 0 ;; esac
  return 1
}

# True only when every regular file under <dir> is older than <minutes>; a
# scan that fails is not proof of quiet.
files_quiet() {  # <dir> <minutes>
  local recent
  recent=$(find "$1" -type f -mmin "-$2" -print 2>/dev/null) || return 1
  [ -z "$recent" ]
}

# True only when the clock file and every regular file under <dir> are older
# than the media retention.
task_is_quiet() {  # <dir> <clock>
  [ -z "$(find "$2" -mmin "-$QUIET_MINUTES" -print 2>/dev/null)" ] || return 1
  files_quiet "$1" "$QUIET_MINUTES"
}

# find arguments that skip every git checkout under the task (header); the
# caller's filter drops anything a path pattern could not express.
prune_args() {
  local root first=1
  PRUNE_ARGS=()
  while IFS= read -r root; do
    [ -n "$root" ] || continue
    if [ "$first" -eq 1 ]; then PRUNE_ARGS=('(' -path "$root"); first=0; else PRUNE_ARGS+=(-o -path "$root"); fi
  done < "$WORK/git-roots"
  [ "$first" -eq 1 ] || PRUNE_ARGS+=(')' -prune -o)
}

# Media candidates under each <dir>, one path per line. A name holding a newline
# splits into lines naming no regular file, which the caller skips.
media_candidates() {  # <dir>...
  find "$@" "${PRUNE_ARGS[@]+"${PRUNE_ARGS[@]}"}" -type f \( \
    -iname '*.mp4' -o -iname '*.mov' -o -iname '*.m4v' -o -iname '*.webm' -o -iname '*.mkv' -o -iname '*.avi' -o \
    -iname '*.mp3' -o -iname '*.wav' -o -iname '*.m4a' -o -iname '*.aac' -o -iname '*.flac' -o -iname '*.ogg' -o -iname '*.opus' -o \
    -iname '*.iso' -o -iname '*.img' -o -iname '*.raw' -o -iname '*.qcow2' -o -iname '*.vmdk' -o -iname '*.vdi' -o -iname '*.dmg' \
    \) ! -iname '*final*' -print 2>/dev/null
}

# Non-text candidates under each <dir> (header), as media_candidates.
nontext_candidates() {  # <dir>...
  find "$@" "${PRUNE_ARGS[@]+"${PRUNE_ARGS[@]}"}" -type f \( \
    -iname '*.png' -o -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.gif' -o -iname '*.webp' -o -iname '*.heic' -o \
    -iname '*.heif' -o -iname '*.tif' -o -iname '*.tiff' -o -iname '*.bmp' -o -iname '*.avif' -o -iname '*.ico' -o -iname '*.psd' -o \
    -iname '*.mp4' -o -iname '*.mov' -o -iname '*.m4v' -o -iname '*.webm' -o -iname '*.mkv' -o -iname '*.avi' -o \
    -iname '*.mp3' -o -iname '*.wav' -o -iname '*.m4a' -o -iname '*.aac' -o -iname '*.flac' -o -iname '*.ogg' -o -iname '*.opus' -o \
    -iname '*.pdf' -o \
    -iname '*.db' -o -iname '*.sqlite' -o -iname '*.sqlite3' -o -iname '*.db-wal' -o -iname '*.db-shm' -o \
    -iname '*.sqlite-wal' -o -iname '*.sqlite-shm' -o -iname '*.duckdb' -o \
    -iname '*.zip' -o -iname '*.tar' -o -iname '*.gz' -o -iname '*.tgz' -o -iname '*.bz2' -o -iname '*.xz' -o \
    -iname '*.zst' -o -iname '*.7z' -o -iname '*.rar' -o \
    -iname '*.iso' -o -iname '*.img' -o -iname '*.raw' -o -iname '*.qcow2' -o -iname '*.vmdk' -o -iname '*.vdi' -o -iname '*.dmg' -o \
    \( \( -iname '*.log' -o -iname '*.json' -o -iname '*.jsonl' -o -iname '*.ndjson' -o -iname '*.csv' -o -iname '*.tsv' -o \
    -iname '*.xml' \) -size +"$NONTEXT_FLOOR_KIB"k ! -name status.log ! -name 'status.[0-9]*.log' \) \
    \) ! -path "*$NL*" -print 2>/dev/null
}

# --- removing (header, "Safe beside live work") -------------------------------

# journal <word> <field>...: append one record to the pass (header, "A run cut
# short"). The closing dot tells a whole record from one a kill cut in two.
journal() {
  local IFS=$'\t'
  printf '%s\t.\n' "$*" >> "$JOURNAL"
}

# still_retired <dir> <task> <part>: with the task-set lock held and the backlog
# just read, true only when every check the part made on the task still holds. It
# never walks <dir>, so the lock is held as briefly for a huge folder.
still_retired() {
  local dir=$1 task=$2 part=$3
  session_current || { STOP=1; return 1; }
  if [ "$(retention_config)" != "$CONFIG_SEEN" ]; then
    echo "warning: data retention stopped: its configuration changed during the run" >&2
    STOP=1
    return 1
  fi
  ! task_is_live "$task" || return 1
  if [ "$part" != media ]; then
    [ ! -e "$dir/children" ] || return 1
    case "$SECONDMATE_IDS" in *"$NL$task$NL"*) return 1 ;; esac
  fi
  [ "$part" = nontext ] || return 0
  [ -n "$NONTEXT_DAYS" ] || return 1
  case "$LINKED$YOUNG_IDS" in *"$NL$task$NL"*) return 1 ;; esac
  has_teardown_record "$dir" "$task"
}

# folder_unchanged <dir> <part>: nothing under <dir> changed since $WORK/mark was
# made, before the part's scan, and it is still quiet. A walk of the whole
# folder, so it comes before the lock; what a spawn does shows in still_retired.
folder_unchanged() {
  local dir=$1 part=$2 changed
  case "$part" in
    scratch)
      # A folder's own change counts here, since whole folders go.
      changed=$(find "$dir" \( -type f -mmin "-$SCRATCH_QUIET_MINUTES" -o -cnewer "$WORK/mark" \) -print 2>/dev/null) || return 1
      [ -z "$changed" ]
      return
      ;;
    nontext) changed=$NONTEXT_QUIET_MINUTES ;;
    media) changed=$QUIET_MINUTES ;;
  esac
  # A folder changes when this run removes a file from it, so only what is not
  # one counts, a new symlink included. moved-files.txt is this run's own note,
  # written with brief.md's age.
  changed=$(find "$dir" ! -type d \( -type f -mmin "-$changed" -o -cnewer "$WORK/mark" ! -name moved-files.txt \) -print 2>/dev/null) || return 1
  [ -z "$changed" ]
}

# removal_begin <dir> <task> <part>: check the folder and read the backlog again,
# take the task-set lock, and check the task once more. On success the lock is
# held and the caller removes and releases at once; otherwise nothing is held and
# nothing may go.
removal_begin() {
  local tries=0
  while :; do
    folder_unchanged "$1" "$3" || return 1
    read_backlog || {
      echo "warning: data retention stopped: the backlog could not be read ($BACKLOG_ERROR)" >&2
      STOP=1
      return 1
    }
    # Held through a short check and an unlink, so a spawn waits it out
    # (fm_task_set_lock_try_acquire). A busy lock means looking again.
    if fm_lock_try_acquire "$TASK_SET_LOCK"; then
      TASK_SET_HELD=1
      fm_lock_set_role "$TASK_SET_LOCK" data-retention && break
      removal_end
    fi
    tries=$((tries + 1))
    if [ "$tries" -ge 120 ]; then
      echo "warning: data retention left data/$2 for the next pass: another operation kept this home's task set locked" >&2
      return 1
    fi
    sleep 0.5
  done
  still_retired "$1" "$2" "$3" && return 0
  removal_end
  return 1
}
removal_end() {
  fm_lock_release "$TASK_SET_LOCK"
  TASK_SET_HELD=0
}

# remove_files <dir> <part>: remove the files $WORK/sizes names, at most
# HOLD_FILES per hold of the lock, and set REMOVED_FILES and REMOVED_KIB. With an
# archive folder, each hold first names its files in data/<task>/moved-files.txt.
remove_files() {
  local dir=$1 part=$2 task=${1##*/} first=1 total kib file files hold_kib
  REMOVED_FILES=0
  REMOVED_KIB=0
  total=$(awk 'END { print NR }' "$WORK/sizes")
  while [ "$first" -le "$total" ]; do
    sed -n "$first,$((first + HOLD_FILES - 1))p" "$WORK/sizes" > "$WORK/hold"
    removal_begin "$dir" "$task" "$part" || return 0
    if [ -n "$ARCHIVE_DIR" ]; then
      # The note keeps brief.md's age, so it never makes the task look busy.
      if ! { sed -n "$first,$((first + HOLD_FILES - 1))p" "$WORK/moved" >> "$dir/moved-files.txt" \
        && flush_file "$dir/moved-files.txt" && touch -r "$dir/brief.md" "$dir/moved-files.txt"; }; then
        removal_end
        echo "warning: could not write $dir/moved-files.txt; its files stay" >&2
        return 0
      fi
    fi
    while IFS="$(printf '\t')" read -r kib file; do
      [ -f "$file" ] && [ ! -L "$file" ] || continue
      printf '%s\t%s\n' "$kib" "$file"
    done < "$WORK/hold" > "$WORK/going"
    cut -f 2- "$WORK/going" | tr '\n' '\0' | xargs -0 rm -f -- 2>/dev/null
    removal_end
    files=0
    hold_kib=0
    while IFS="$(printf '\t')" read -r kib file; do
      if [ -e "$file" ]; then
        echo "warning: could not remove $file" >&2
        continue
      fi
      case "$kib" in ''|*[!0-9]*) kib=0 ;; esac
      files=$((files + 1))
      hold_kib=$((hold_kib + kib))
    done < "$WORK/going"
    [ "$files" -eq 0 ] || journal removed "$part" "$task" "$files" "$hold_kib"
    REMOVED_FILES=$((REMOVED_FILES + files))
    REMOVED_KIB=$((REMOVED_KIB + hold_kib))
    first=$((first + HOLD_FILES))
  done
}

# archive_sizes <dir>: with an archive folder configured, move-prepare every
# file in $WORK/sizes: copy it there, flush the copy to the disk, and compare
# it. $WORK/sizes is left with only the files all of that worked for, and
# $WORK/moved with a note line for each; on any other failure this returns 1 and
# the caller removes nothing. It holds no lock, however long the copies take. It
# works from inside the archive folder, so a disk that drops out can never be
# replaced by a folder of the same name.
archive_sizes() {
  local dir=$1 kib file rel to partial
  [ -n "$ARCHIVE_DIR" ] || return 0
  : > "$WORK/archived" && : > "$WORK/moved" || return 1
  (
    cd "$ARCHIVE_DIR" || exit 1
    while IFS="$(printf '\t')" read -r kib file; do
      session_current || break
      [ -f "$file" ] && [ ! -L "$file" ] || continue
      rel=${file#"$dir"/}
      to="./${dir##*/}/$rel"
      partial="$to.partial"
      # An earlier, different file of the same name keeps its place.
      if [ -e "$to" ] && ! cmp -s "$file" "$to"; then to="$to.$(date -u +%Y%m%dT%H%M%SZ)"; fi
      if [ ! -e "$to" ]; then
        # One partial per name, so an interrupted copy is replaced, not added to;
        # ln never overwrites a copy another run has just published.
        # A partial left by a killed run may be linked to a published copy, so it
        # goes first rather than being written into.
        { rm -f "$partial" && mkdir -p "${to%/*}" && cp -p "$file" "$partial" \
          && flush_file "$partial" && cmp -s "$file" "$partial" && ln "$partial" "$to"; } 2>/dev/null
      fi
      rm -f "$partial"
      if cmp -s "$file" "$to" && printf '%s -> %s\n' "$rel" "$ARCHIVE_DIR/${to#./}" >> "$WORK/moved"; then
        printf '%s\t%s\n' "$kib" "$file" >> "$WORK/archived" || exit 1
      else
        echo "warning: could not archive $file; it stays" >&2
      fi
    done < "$WORK/sizes"
    sync
    [ -d "$ARCHIVE_DIR" ] && [ "$(CDPATH='' cd "$ARCHIVE_DIR" && pwd -P)" = "$(pwd -P)" ]
  ) || { echo "warning: the archive folder stopped answering; nothing is removed from $dir" >&2; STOP=1; return 1; }
  [ -s "$WORK/archived" ] || return 1
  mv "$WORK/archived" "$WORK/sizes"
}

# Needs Perl: a plain `sync` can hide a write error, so without Perl a home with
# an archive folder keeps its files.
flush_file() {  # <file>: its bytes are on the disk, not only in memory
  perl -MIO::Handle -e 'open(my $f, "+<", $ARGV[0]) or exit 1; $f->sync or exit 1' "$1"
}

# media_task <dir>: remove (or list) one torn-down, quiet task's media.
media_task() {
  local dir=$1 kib file task_files=0 task_kib=0
  : > "$WORK/mark"
  # Every git checkout under the task, as a path prefix ending in /.
  find "$dir" -name .git -prune -print 2>/dev/null | sed 's|/\.git$||' > "$WORK/git-roots"
  prune_args
  media_candidates "$dir" > "$WORK/all"
  if [ -s "$WORK/git-roots" ]; then
    awk 'FILENAME == ARGV[1] { roots[++n] = $0 "/"; next }
      { for (i = 1; i <= n; i++) if (index($0, roots[i]) == 1) next; print }' \
      "$WORK/git-roots" "$WORK/all" > "$WORK/candidates"
  else
    mv "$WORK/all" "$WORK/candidates"
  fi
  [ -s "$WORK/candidates" ] || return 0
  # Lowercased base names a finals manifest or a "final" passage names (header).
  awk '{ n = $0; sub(/.*\//, "", n); print tolower(n) }' "$WORK/candidates" | sort -u > "$WORK/names"
  find "$dir" "${PRUNE_ARGS[@]+"${PRUNE_ARGS[@]}"}" -type f \
    \( -iname '*.md' -o -iname '*.json' -o -iname '*.txt' -o -iname '*.html' -o -iname '*.htm' \) ! -name moved-files.txt \
    -exec awk 'FNR == 1 { n = FILENAME; sub(/.*\//, "", n); whole = (tolower(n) ~ /final/); on = 0; heading = 0 }
      { line = tolower($0) }
      whole { print line; next }
      line ~ /^#/ { on = (line ~ /final/); heading = on; if (on) print line; next }
      line ~ /^[[:space:]]*$/ { if (!heading) on = 0; next }
      line ~ /final/ { on = 1 }
      on { print line }' {} + 2>/dev/null | grep -F -o -f "$WORK/names" | sort -u > "$WORK/referenced"
  awk 'FILENAME == ARGV[1] { keep[$0] = 1; next }
    { n = $0; sub(/.*\//, "", n); if (!(tolower(n) in keep)) print }' \
    "$WORK/referenced" "$WORK/candidates" > "$WORK/remove"
  [ -s "$WORK/remove" ] || return 0
  # One du for the task's sizes; a path du cannot read (a split name) drops out.
  tr '\n' '\0' < "$WORK/remove" | xargs -0 du -k 2>/dev/null > "$WORK/sizes"
  if [ "$DRY_RUN" -eq 0 ]; then
    ! archive_sizes "$dir" || remove_files "$dir" media
    return 0
  fi
  while IFS="$(printf '\t')" read -r kib file; do
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    case "$kib" in ''|*[!0-9]*) kib=0 ;; esac
    printf 'would remove: %s data/%s\n' "$kib" "${file#"$DATA"/}"
    task_files=$((task_files + 1))
    task_kib=$((task_kib + kib))
  done < "$WORK/sizes"
  [ "$task_files" -eq 0 ] || journal removed media "${dir##*/}" "$task_files" "$task_kib"
}

# nontext_task <dir>: remove (or count) one swept task's non-text files
# (header), outside every git checkout under it.
nontext_task() {
  local dir=$1 kib file task_files=0 task_kib=0 total verb=freed
  : > "$WORK/mark"
  find "$dir" -name .git -prune -print 2>/dev/null | sed 's|/\.git$||' > "$WORK/git-roots"
  prune_args
  nontext_candidates "$dir" > "$WORK/all"
  if [ -s "$WORK/git-roots" ]; then
    awk 'FILENAME == ARGV[1] { roots[++n] = $0 "/"; next }
      { for (i = 1; i <= n; i++) if (index($0, roots[i]) == 1) next; print }' \
      "$WORK/git-roots" "$WORK/all" > "$WORK/candidates"
  else
    mv "$WORK/all" "$WORK/candidates"
  fi
  [ -s "$WORK/candidates" ] || return 0
  total=$(du -sk "$dir" 2>/dev/null | awk '{ print $1 }')
  case "$total" in ''|*[!0-9]*) total=0 ;; esac
  tr '\n' '\0' < "$WORK/candidates" | xargs -0 du -k 2>/dev/null > "$WORK/sizes"
  if [ "$NONTEXT_DRY" -eq 0 ]; then
    archive_sizes "$dir" || return 0
    remove_files "$dir" nontext
    task_files=$REMOVED_FILES
    task_kib=$REMOVED_KIB
  else
    while IFS="$(printf '\t')" read -r kib file; do
      [ -f "$file" ] && [ ! -L "$file" ] || continue
      case "$kib" in ''|*[!0-9]*) kib=0 ;; esac
      task_files=$((task_files + 1))
      task_kib=$((task_kib + kib))
    done < "$WORK/sizes"
    [ "$task_files" -eq 0 ] || journal removed nontext "${dir##*/}" "$task_files" "$task_kib"
  fi
  [ "$task_files" -gt 0 ] || return 0
  [ "$NONTEXT_VERBOSE" -eq 1 ] || return 0
  [ "$NONTEXT_DRY" -eq 0 ] || verb="would free"
  [ "$total" -ge "$task_kib" ] || total=$task_kib
  printf '%s: %s KiB in %s files from data/%s/, keeping %s KiB\n' \
    "$verb" "$task_kib" "$task_files" "${dir##*/}" "$((total - task_kib))"
}

# status_archived <dir>: true when teardown archived a status log there, a
# regular status.log or status.<digits>.log.
status_archived() {
  local f n
  for f in "$1"/status.log "$1"/status.*.log; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    n=${f##*/status.}
    n=${n%.log}
    case "$f" in */status.log) return 0 ;; esac
    case "$n" in ''|*[!0-9]*) ;; *) return 0 ;; esac
  done
  return 1
}

# has_teardown_record <dir> <task>: an archived status log or a closing date.
has_teardown_record() {
  status_archived "$1" && return 0
  case "$CLOSED_IDS" in *"$NL$2$NL"*) return 0 ;; esac
  return 1
}

# nontext_consider <dir> <task>: sweep one torn-down task that passes the
# non-text part's checks (header), counting why any other is skipped.
nontext_consider() {
  local dir=$1 task=$2
  [ ! -e "$dir/children" ] || return 0
  case "$SECONDMATE_IDS" in *"$NL$task$NL"*) return 0 ;; esac
  case "$LINKED" in *"$NL$task$NL"*) NONTEXT_LINKED=$((NONTEXT_LINKED + 1)); return 0 ;; esac
  has_teardown_record "$dir" "$task" || { NONTEXT_NO_RECORD=$((NONTEXT_NO_RECORD + 1)); return 0; }
  case "$YOUNG_IDS" in *"$NL$task$NL"*) NONTEXT_YOUNG=$((NONTEXT_YOUNG + 1)); return 0 ;; esac
  files_quiet "$dir" "$NONTEXT_QUIET_MINUTES" || { NONTEXT_YOUNG=$((NONTEXT_YOUNG + 1)); return 0; }
  nontext_task "$dir"
}

# scratch_items <scratch-prune dry-run output>: "<KiB><tab><path under data/>"
# for each item it would remove, the per-task summary line excluded.
scratch_items() {
  printf '%s\n' "$1" | awk '
    /^data-scratch: would remove (checkout|node_modules|venv|dist) / && match($0, / \([0-9]+ KiB\)$/) {
      kib = substr($0, RSTART + 2, RLENGTH - 7)
      rel = substr($0, 1, RSTART - 1)
      sub(/^data-scratch: would remove [a-z_]+ /, "", rel)
      # The reader would trim a trailing tab and so name another folder.
      if (rel !~ /[[:cntrl:]]/) print kib "\t" rel
    }'
}

# scratch_task <dir>: apply the scratch rule to one torn-down, quiet task. The
# rule decides without the lock, the lock covers only the recheck and a rename
# of each item into $TRASH, and the delete, which can be slow, follows it.
scratch_task() {
  local dir=$1 task=${1##*/} out kib rel items=0 total=0
  : > "$WORK/mark"
  out=$("$SCRIPT_DIR/fm-data-scratch-prune.sh" --dry-run --keep-binaries "$dir" </dev/null)
  [ "$DRY_RUN" -eq 0 ] || [ -z "$out" ] || printf '%s\n' "$out"
  scratch_items "$out" > "$WORK/scratch"
  [ -s "$WORK/scratch" ] || return 0
  if [ "$DRY_RUN" -eq 0 ]; then
    mkdir -p "$TRASH" || { echo "warning: could not create $TRASH; data/$task keeps its scratch" >&2; return 0; }
    removal_begin "$dir" "$task" scratch || return 0
  fi
  while IFS="$(printf '\t')" read -r kib rel; do
    if [ "$DRY_RUN" -eq 0 ] && ! mv -- "$DATA/$rel" "$TRASH/$items"; then
      echo "warning: could not remove $DATA/$rel" >&2
      continue
    fi
    items=$((items + 1))
    total=$((total + kib))
  done < "$WORK/scratch"
  if [ "$DRY_RUN" -eq 0 ]; then
    removal_end
    rm -rf -- "${TRASH:?}" || echo "warning: could not empty $TRASH; the next run retries" >&2
  fi
  [ "$items" -eq 0 ] || journal removed scratch "$task" "$items" "$total"
}

# kib_of_files <list-file>: the summed KiB of the regular files it names.
kib_of_files() {
  [ -s "$1" ] || { echo 0; return; }
  tr '\n' '\0' < "$1" | xargs -0 du -k 2>/dev/null | awk -F '\t' '{ k += $1 } END { printf "%d\n", k }'
}

# size_task <dir> <KiB>: one size-trigger line naming what the task holds.
size_task() {
  local dir=$1 total=$2 out ck dep img pdf other
  out=$("$SCRIPT_DIR/fm-data-scratch-prune.sh" --dry-run --keep-binaries "$dir" </dev/null 2>/dev/null)
  ck=$(printf '%s\n' "$out" | awk '/^data-scratch: would remove checkout / && match($0, /\([0-9]+ KiB\)$/) {
    k += substr($0, RSTART + 1, RLENGTH - 6) } END { printf "%d\n", k }')
  dep=$(printf '%s\n' "$out" | awk '/^data-scratch: would remove (node_modules|venv|dist) / && match($0, /\([0-9]+ KiB\)$/) {
    k += substr($0, RSTART + 1, RLENGTH - 6) } END { printf "%d\n", k }')
  # Images and PDFs outside every checkout and every dependency folder scratch
  # retention would remove: the files only a captain-approved Drive batch moves.
  find "$dir" -name .git -prune -print 2>/dev/null | sed 's|/\.git$||' > "$WORK/git-roots"
  printf '%s\n' "$out" | sed -n 's|^data-scratch: would remove [a-z_]* \(.*\) ([0-9]* KiB)$|\1|p' \
    | while IFS= read -r rel; do printf '%s\n' "$DATA/$rel"; done >> "$WORK/git-roots"
  prune_args
  find "$dir" "${PRUNE_ARGS[@]+"${PRUNE_ARGS[@]}"}" -type d -name node_modules -prune \
    -o -type f \( -iname '*.png' -o -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.gif' -o -iname '*.webp' \
    -o -iname '*.svg' -o -iname '*.heic' -o -iname '*.heif' -o -iname '*.tif' -o -iname '*.tiff' -o -iname '*.bmp' \
    -o -iname '*.avif' -o -iname '*.ico' -o -iname '*.pdf' \) -print 2>/dev/null \
    | awk 'FILENAME == ARGV[1] { roots[++n] = $0 "/"; next }
      { for (i = 1; i <= n; i++) if (index($0, roots[i]) == 1) next; print }' "$WORK/git-roots" - > "$WORK/visuals"
  grep -i '\.pdf$' "$WORK/visuals" > "$WORK/pdfs" || true
  grep -iv '\.pdf$' "$WORK/visuals" > "$WORK/images" || true
  img=$(kib_of_files "$WORK/images")
  pdf=$(kib_of_files "$WORK/pdfs")
  other=$((total - ck - dep - img - pdf))
  [ "$other" -ge 0 ] || other=0
  printf 'BOOTSTRAP_INFO: data size: %s %s MiB: %s MiB clean checkouts, %s MiB dependency folders, %s MiB images, %s MiB PDFs, %s MiB other\n' \
    "${dir##*/}" "$((total / 1024))" "$((ck / 1024))" "$((dep / 1024))" "$((img / 1024))" "$((pdf / 1024))" "$((other / 1024))"
}

NEW_CLOCKS=0
NONTEXT_LINKED=0
NONTEXT_NO_RECORD=0
NONTEXT_YOUNG=0
STOP=0
if [ -n "$DAYS" ] && [ "$DRY_RUN" -eq 0 ]; then
  mkdir -p "$CLOCKS" 2>/dev/null || { echo "warning: data media retention skipped: cannot create $CLOCKS" >&2; exit 0; }
fi

# --- the pass (header, "A run cut short") --------------------------------------

# A due --if-due run keeps its journal in state/ so the next run can continue
# it. One begun under other retention days starts over, keeping only the counts
# of what it removed, which nobody has been told yet. Every other run is one
# sitting, with a journal of its own.
JOURNAL="$WORK/pass"
if [ "$IF_DUE" -eq 1 ] && [ "$DRY_RUN" -eq 0 ] && [ "$DUE" -eq 1 ] && [ "$PASS_WAITS" -eq 0 ]; then
  JOURNAL=$PASS_FILE
fi
pass_line="pass media=${DAYS:-off} scratch=${SCRATCH_DAYS:-off} nontext=${NONTEXT_DAYS:-off}"
if [ ! -f "$JOURNAL" ] || [ "$(head -n 1 "$JOURNAL")" != "$pass_line" ]; then
  : > "$WORK/earlier"
  [ ! -f "$JOURNAL" ] || awk -F '\t' '$1 == "removed" && $NF == "."' "$JOURNAL" > "$WORK/earlier"
  if ! { printf '%s\n' "$pass_line"; cat "$WORK/earlier"; } > "$JOURNAL.new" || ! mv -f "$JOURNAL.new" "$JOURNAL"; then
    echo "warning: data retention skipped: cannot write $JOURNAL" >&2
    exit 0
  fi
else
  # Ends a record a kill cut in two; a blank line is no record.
  printf '\n' >> "$JOURNAL"
fi

# pending_tasks: every task folder this pass has not finished, those never begun
# first, then those a run was cut short in, so one slow folder cannot keep the
# rest waiting. $WORK/stuck gets the ones cut short MAX_CUT_TRIES times.
: > "$WORK/stuck"
pending_tasks() {
  local dir
  for dir in "$DATA"/*/; do
    dir=${dir%/}
    # A name with a control character is no task id and could forge a record.
    case "${dir##*/}" in *[[:cntrl:]]*) continue ;; esac
    [ -d "$dir" ] && [ ! -L "$dir" ] && [ -f "$dir/brief.md" ] || continue
    printf '%s\n' "${dir##*/}"
  done | awk -F '\t' -v max="$MAX_CUT_TRIES" -v stuck="$WORK/stuck" '
    FILENAME == ARGV[1] { if ($NF == ".") { if ($1 == "done") done[$2] = 1; if ($1 == "try") tries[$2]++ } next }
    $0 in done { next }
    tries[$0] >= max { print > stuck; next }
    tries[$0] > 0 { cut[++n] = $0; next }
    { print }
    END { for (i = 1; i <= n; i++) print cut[i] }' "$JOURNAL" -
}

task_names() {  # stdin paths under data/ -> the task directory names, once each
  awk -v p="$DATA/" 'index($0, p) == 1 { r = substr($0, length(p) + 1); if (sub(/\/.*/, "", r)) print r }' | sort -u
}

# drop_clock <clock-file>: remove one task's retention clock.
drop_clock() {
  rm -f -- "${1:?}"
}

# retain_task <dir> <task>: apply every part that is on to one torn-down task.
retain_task() {
  local dir=$1 task=$2 clock="$CLOCKS/$2.retired"
  # Teardown never applies the scratch rule to a secondmate's data/<id>/, so
  # neither does retention: a registered secondmate, or a folder holding
  # retired children's records, is skipped.
  case "$SCRATCH_TASKS" in
    *"$NL$task$NL"*)
      if [ ! -e "$dir/children" ] && ! case "$SECONDMATE_IDS" in *"$NL$task$NL"*) true ;; *) false ;; esac \
        && files_quiet "$dir" "$SCRATCH_QUIET_MINUTES"; then
        scratch_task "$dir"
        [ "$STOP" -eq 0 ] || return 0
      fi
      ;;
  esac
  # A run that prints why it skipped folders has to look at every one of them.
  if [ -n "$NONTEXT_DAYS" ] \
    && { [ "$NONTEXT_VERBOSE" -eq 1 ] || case "$NONTEXT_TASKS" in *"$NL$task$NL"*) true ;; *) false ;; esac; }; then
    nontext_consider "$dir" "$task"
    [ "$STOP" -eq 0 ] || return 0
  fi
  [ -n "$DAYS" ] || return 0
  if [ ! -f "$clock" ]; then
    NEW_CLOCKS=$((NEW_CLOCKS + 1))
    [ "$DRY_RUN" -eq 1 ] || : > "$clock" || echo "warning: could not start the retention clock for $task" >&2
    return 0
  fi
  case "$MEDIA_TASKS" in *"$NL$task$NL"*) ;; *) return 0 ;; esac
  task_is_quiet "$dir" "$clock" || return 0
  media_task "$dir"
}

# retain_batch <task>...: one walk per part over the batch names the tasks
# holding any candidate at all, so the per-task scans run only for those.
retain_batch() {
  local task dir dirs=() retired=()
  for task in "$@"; do
    if task_is_live "$task"; then
      [ -z "$CLOCK_DAYS" ] || [ "$DRY_RUN" -eq 1 ] || [ ! -f "$CLOCKS/$task.retired" ] || drop_clock "$CLOCKS/$task.retired"
      journal "done" "$task"
      continue
    fi
    retired+=("$task")
    dirs+=("$DATA/$task")
  done
  [ "${#retired[@]}" -gt 0 ] || return 0
  PRUNE_ARGS=()
  MEDIA_TASKS=$NL
  SCRATCH_TASKS=$NL
  NONTEXT_TASKS=$NL
  [ -z "$DAYS" ] || MEDIA_TASKS="$NL$(media_candidates "${dirs[@]}" | task_names)$NL"
  [ -z "$NONTEXT_DAYS" ] || NONTEXT_TASKS="$NL$(nontext_candidates "${dirs[@]}" | task_names)$NL"
  [ -z "$SCRATCH_DAYS" ] || SCRATCH_TASKS="$NL$(find "${dirs[@]}" -mindepth 1 \( -name .git -o -type d \( -name node_modules -o -name .venv -o -name dist \) \) \
    -prune -print 2>/dev/null | task_names)$NL"
  for task in "${retired[@]}"; do
    session_current || { STOP=1; return 0; }
    dir="$DATA/$task"
    # Only a folder with something to look at can be slow enough to be cut in.
    case "$MEDIA_TASKS$NONTEXT_TASKS$SCRATCH_TASKS" in *"$NL$task$NL"*) journal try "$task" ;; esac
    retain_task "$dir" "$task"
    [ "$STOP" -eq 0 ] || return 0
    journal "done" "$task"
  done
}

# A live task's clock goes on every run, due or not, and also for a folder this
# pass has finished, so its next teardown always starts a new one.
if [ -n "$CLOCK_DAYS" ] && [ "$DRY_RUN" -eq 0 ]; then
  for clock in "$CLOCKS"/*.retired; do
    task=${clock##*/}
    task=${task%.retired}
    [ ! -f "$clock" ] || ! task_is_live "$task" || drop_clock "$clock"
  done
fi
if [ -n "$DAYS" ] || [ -n "$SCRATCH_DAYS" ] || [ -n "$NONTEXT_DAYS" ]; then
  pending_tasks > "$WORK/pending"
  while IFS= read -r task; do
    echo "warning: data retention left data/$task for the next pass: $MAX_CUT_TRIES runs were cut short in it" >&2
    journal "done" "$task"
  done < "$WORK/stuck"
  batch=()
  while [ "$STOP" -eq 0 ] && IFS= read -r task <&3; do
    batch+=("$task")
    [ "${#batch[@]}" -ge "$SCAN_BATCH" ] || continue
    retain_batch "${batch[@]}"
    batch=()
  done 3< "$WORK/pending"
  [ "$STOP" -eq 1 ] || [ "${#batch[@]}" -eq 0 ] || retain_batch "${batch[@]}"
fi
if [ "$STOP" -eq 1 ] && [ "$JOURNAL" = "$PASS_FILE" ]; then
  # The next run continues this pass, and the run that finishes it reports it.
  echo "BOOTSTRAP_INFO: data retention: a run stopped before it reached every folder; the next session start continues it"
  exit 0
fi

# A clock whose task directory is gone has nothing left to time.
if [ -n "$DAYS" ] && [ "$DRY_RUN" -eq 0 ]; then
  for clock in "$CLOCKS"/*.retired; do
    [ -f "$clock" ] || continue
    task=${clock##*/}
    task=${task%.retired}
    [ -d "$DATA/$task" ] || drop_clock "$clock"
  done
fi

# What the whole pass removed, over every run it took.
part_totals() {  # <part>: "<count> <KiB> <tasks>"
  awk -F '\t' -v part="$1" '$1 == "removed" && $NF == "." && $2 == part {
      n += $4; kib += $5; if (!($3 in seen)) { seen[$3] = 1; tasks++ } }
    END { printf "%d %d %d\n", n, kib, tasks }' "$JOURNAL"
}
read -r TOTAL_FILES TOTAL_KIB TOTAL_TASKS <<EOF
$(part_totals media)
EOF
read -r SCRATCH_ITEMS SCRATCH_KIB SCRATCH_TASK_COUNT <<EOF
$(part_totals scratch)
EOF
read -r NONTEXT_FILES NONTEXT_KIB NONTEXT_TASK_COUNT <<EOF
$(part_totals nontext)
EOF

verb=removed
[ "$DRY_RUN" -eq 0 ] || verb="would remove"
took=$verb
if [ -n "$ARCHIVE_DIR" ]; then
  took=archived
  [ "$DRY_RUN" -eq 0 ] || took="would archive"
fi
if [ "$TOTAL_FILES" -gt 0 ]; then
  printf 'BOOTSTRAP_INFO: data media retention: %s %s files (%s MiB) from %s torn-down tasks quiet over %s days\n' \
    "$took" "$TOTAL_FILES" "$((TOTAL_KIB / 1024))" "$TOTAL_TASKS" "$MEDIA_N"
fi
if [ "$SCRATCH_ITEMS" -gt 0 ]; then
  printf 'BOOTSTRAP_INFO: data scratch retention: %s %s items (%s MiB) from %s torn-down tasks quiet over %s days\n' \
    "$verb" "$SCRATCH_ITEMS" "$((SCRATCH_KIB / 1024))" "$SCRATCH_TASK_COUNT" "$SCRATCH_N"
fi
if [ "$DRY_RUN" -eq 1 ] && [ "$NEW_CLOCKS" -gt 0 ]; then
  printf 'data media retention: would start the retention clock for %s torn-down tasks\n' "$NEW_CLOCKS"
fi
if [ -n "$NONTEXT_N" ]; then
  nverb=removed
  [ "$NONTEXT_DRY" -eq 0 ] || nverb="would remove"
  if [ -n "$ARCHIVE_DIR" ]; then
    nverb=archived
    [ "$NONTEXT_DRY" -eq 0 ] || nverb="would archive"
  fi
  if [ "$NONTEXT_FILES" -gt 0 ]; then
    printf 'BOOTSTRAP_INFO: data nontext retention: %s %s files (%s MiB) from %s tasks torn down over %s days\n' \
      "$nverb" "$NONTEXT_FILES" "$((NONTEXT_KIB / 1024))" "$NONTEXT_TASK_COUNT" "$NONTEXT_N"
  fi
  if [ "$NONTEXT_VERBOSE" -eq 1 ] && [ -n "$NONTEXT_DAYS" ]; then
    printf 'data nontext retention: skipped %s linked from an open backlog row, %s with no teardown record, %s torn down or changed within %s days\n' \
      "$NONTEXT_LINKED" "$NONTEXT_NO_RECORD" "$NONTEXT_YOUNG" "$NONTEXT_DAYS"
  fi
fi

# The size trigger, measured after the removals.
[ -n "${OVER_SIZE:-}" ] || measure_data
# A full --if-due run drops the old size lines; the part below records fresh ones.
[ "$IF_DUE" -eq 0 ] || [ "$DRY_RUN" -eq 1 ] || [ "$DUE" -eq 0 ] || rm -f "$SIZE_CACHE"
if [ "$OVER_SIZE" -eq 1 ]; then
  # The largest torn-down tasks and their KiB, from the du above.
  printf '%s\n' "$DU_OUT" | awk -F '\t' -v p="$DATA_REAL/" 'index($2, p) == 1 { print $1 "\t" substr($2, length(p) + 1) }' \
    | sort -t "$(printf '\t')" -k1,1nr -k2 > "$WORK/by-size"
  largest=0
  : > "$WORK/largest"
  while [ "$largest" -lt "$SIZE_TASKS" ] && IFS="$(printf '\t')" read -r kib task; do
    if [ ! -f "$DATA/$task/brief.md" ] || [ -L "$DATA/$task" ] || task_is_live "$task"; then continue; fi
    printf '%s\t%s\n' "$kib" "$task" >> "$WORK/largest"
    largest=$((largest + 1))
  done < "$WORK/by-size"
  if [ -s "$WORK/largest" ]; then
    size_line "its largest torn-down tasks follow. Clean checkouts and dependency folders go with scratch retention (config/data-scratch-retention-days); images other than SVG and PDFs go with non-text retention (config/data-nontext-retention-days), else move to Drive only as one captain-approved batch (docs/configuration.md)"
    # An --if-due run that is not due reuses a line whose task and KiB match.
    while IFS="$(printf '\t')" read -r kib task; do
      line=
      [ "$DUE" -eq 1 ] || [ ! -f "$SIZE_CACHE" ] \
        || line=$(awk -F '\t' -v t="$task" -v k="$kib" '$1 "" == t "" && $2 "" == k "" { print $3; exit }' "$SIZE_CACHE" 2>/dev/null)
      [ -n "$line" ] || line=$(size_task "$DATA/$task" "$kib")
      printf '%s\n' "$line"
      printf '%s\t%s\t%s\n' "$task" "$kib" "$line" >> "$WORK/size-cache"
    done < "$WORK/largest"
    if [ "$IF_DUE" -eq 1 ] && [ "$DRY_RUN" -eq 0 ]; then
      { cp "$WORK/size-cache" "$SIZE_CACHE.$$" && mv -f "$SIZE_CACHE.$$" "$SIZE_CACHE"; } 2>/dev/null || {
        rm -f "$SIZE_CACHE.$$"
        echo "warning: could not record the data size lines in $SIZE_CACHE" >&2
      }
    fi
  else
    size_line "no torn-down task holds any of it"
  fi
fi
# A full --if-due run that got this far records itself. The journal says so
# first, so a kill between these lines cannot make the next run start over.
if [ "$JOURNAL" = "$PASS_FILE" ]; then
  printf 'finished\n' >> "$PASS_FILE"
  { touch "$RETENTION_STAMP" && rm -f "$PASS_FILE"; } 2>/dev/null || echo "warning: could not record this run in $RETENTION_STAMP" >&2
fi
exit 0

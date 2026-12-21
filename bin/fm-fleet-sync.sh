#!/usr/bin/env bash
# Refresh project clones: fast-forward the checked-out local default branch to
# origin/<default> when safe, and prune local branches whose upstream tracking
# branch is gone, whose commits provably landed on origin/<default>, and that no
# worktree still needs.
# Self-heals the one unambiguously safe drift: a clean, detached HEAD that holds
# no unique commits (it is an ancestor of origin/<default>) and whose <default>
# branch is free to check out is re-attached and then fast-forwarded ("recovered:").
# Every other off-default state - a non-default named branch, a detached HEAD with
# unique commits, a dirty tree, or a diverged default - may hold real work, so it
# is left untouched and reported as a quantified, loud "STUCK: ... N commits behind
# ... - needs attention" warning rather than a quiet drift. Nothing is ever forced,
# stashed, or discarded. A dirty default branch that looks like the leftover of a
# fast-forward cut off mid-checkout is reported as "STUCK: interrupted
# fast-forward" with the reset that finishes it (see interrupted_ff_target), and
# a started fast-forward defers TERM until it completes (see run_fast_forward).
# Still skips (benignly) local-only/no-origin projects, missing remotes/branches,
# and fetch failures. A project whose registry entry bin/fm-project-mode.sh
# refuses is skipped too, naming that command so its refusal is readable, rather
# than synced under a guessed posture.
# A candidate under projects/ must be the root of its own work tree: git discovery
# walks up, so a plain nested directory would otherwise resolve to the enclosing
# repository (the firstmate checkout) and be synced under that directory's label.
# Anything else is reported as "skipped: not a clone root" naming the repository
# that would have been touched. A candidate that has a .git yet yields no work
# tree (for example a stray core.bare=true) is a broken clone, reported STUCK
# with its core.bare and core.worktree values rather than as a benign skip.
# Pruning deletes a gone-upstream branch only when its commits are proven landed
# on origin/<default> (an ancestor, or a squash merge whose content is already
# there), and never the checked-out branch or a branch that still has a
# worktree, so it cannot discard unlanded work; set FM_FLEET_PRUNE=0 to disable it.
# When the fetch fails on an orphaned .git/packed-refs.lock (left by a ref rewrite
# killed mid-write - e.g. a timed-out bootstrap sync or a teardown process kill),
# it is retried with a bounded wait and removed only when provably stale; see
# fetch_with_packed_refs_lock_guard and the FM_FLEET_SYNC_PACKED_REFS_LOCK_* knobs.
# Live checkouts: after the projects/ clones, it also fast-forwards each live
# checkout the captain-private $FM_HOME/config/live-checkouts lists - a working
# copy outside projects/ that something actually runs from (a scheduled job's
# repo, a symlinked skills tree, a service's source). One entry per line:
#   <project> <path> [lock=<lock-path>] [capture=<dir>/:<command>] [capture-start=off|sync] [running=<pid-file>] [post-update=inline|detached] [post-update command...]
# Blank lines and lines starting with # are ignored; a leading ~/ in <path>,
# <lock-path> or <pid-file> expands to $HOME. An absent file means no live checkouts.
# Each live checkout gets the same guards as a clone - clone root, origin, clean
# tree, on its default branch (or the safe detached-HEAD self-heal), merge
# --ff-only, else a loud STUCK line - but never branch pruning and never the
# registry posture check. A path that is this firstmate home is refused: Firstmate
# updates itself only through /updatefirstmate.
# lock=<lock-path> names a file or directory whose existence means the checkout is
# in use (a running job cycle); the sync waits while it exists - up to
# FM_LIVE_CHECKOUT_LOCK_WAIT_SECS (default 120, polling every
# FM_LIVE_CHECKOUT_LOCK_POLL_SECS, default 5) in the single-project form and not
# at all in the whole-fleet form - then reports "skipped: busy: ..." and leaves the
# checkout for the next sync.
# The post-update command runs through bash -c from the checkout's directory each
# time the checkout's HEAD differs from the commit it last succeeded for, which
# state/live-checkouts/<key> records. A first sighting with no record runs it only
# when this sync moved HEAD; otherwise it just records the current HEAD. A failed
# command reports STUCK and never records that HEAD, so the next sync retries it.
# While it runs, state/live-checkouts/<key>.running holds its pid, start time and
# process start stamp; another sync of that checkout that finds the same process
# still alive starts no second run and prints "activating: post-update command
# already running (pid <pid>, since <time>)" instead, leaving the next sync to run
# it for the newer HEAD. running=<pid-file> extends that to a run fleet-sync did
# not start (by hand, or by another tool): it names the file the command's own
# one-at-a-time guard writes its pid to, and while that pid is a live process
# that started no later than the file was written, so a reused pid never counts,
# the sync prints the same "activating:" line with the file's write time as
# <time>. A dead or reused pid there is no run, so the command runs as usual.
# Its output still goes to stderr, and a failure's STUCK line also ends with
# "; last output: " and the command's last POST_UPDATE_TAIL_LINES non-blank lines
# joined with " / ", so a relay that keeps only stdout still names the reason.
# A run still alive after FM_LIVE_POST_UPDATE_STUCK_SECS (default 3600) reads
# "STUCK: post-update command still running (pid <pid>, since <time>), past the
# <n>-minute bound; it is left running" instead, the same text while it lasts,
# and is never stopped.
# post-update=detached (default inline) runs the command outside the sync's
# process tree, so a sync killed by its caller's timeout or a session that ends
# no longer kills it mid-run: as the launchd one-shot
# <FM_LIVE_POST_UPDATE_LABEL_PREFIX, default dev.firstmate.live-post-update>.<project>.<key>
# in this user's gui domain, booted from a plist beside the checkout's record
# (FM_LIVE_POST_UPDATE_LAUNCHCTL names the launchctl, "none" skips launchd), or,
# where launchd cannot take it, in its own session. bin/fm-live-post-update-job.sh
# is the job: it runs the command with the sync's exported environment, from the
# checkout, holds the same running record, and ends by writing the receipt
# state/live-checkouts/<key>.job ("finished <nonce> <head> <exit> <time>", the
# last 10 runs' lines, newest last) beside
# its output in <key>.job.log. The sync follows that receipt to the end and
# reports it as an inline run, the job's log standing in for its output; a run
# that has not started within FM_LIVE_POST_UPDATE_START_SECS (default 60), or
# ends without a receipt, is a failed run (exit 125). A later sync that finds a
# successful receipt for the current HEAD records it as that HEAD's run
# without running the command again; a failed one is retried as usual.
# capture=<dir>/:<command> is for a checkout whose tree is edited in place, such
# as a writable skills/ tree that a capture job commits as a PR. When the
# checkout is on its default branch and every uncommitted path (tracked edits
# and untracked files, ignored ones excluded) lies under <dir>/, the sync starts
# <command> (relative to the checkout, ~/ or absolute, no arguments) detached
# from the checkout's directory, in its own process group so a timed-out sync
# cannot kill it, and prints "capturing: ..." instead of a STUCK line. It
# starts once per edit state (HEAD, origin/<default> and the uncommitted content
# under <dir>/), logging to state/live-checkouts/<key>.capture.log. While that
# run is alive the checkout is deferred like a held lock ("skipped: busy:"), so
# no fast-forward or post-update runs under it. Once it has succeeded, a
# checkout whose HEAD is origin/<default> reports "live edits pending capture:
# ..." - informational, since the edits block no fast-forward and wait for the
# capture to land. One behind it whose capture log names a pull request that
# `gh pr view` reads as open, within FM_CAPTURE_PR_READ_SECS (default 10),
# reports "capture-pending <PR url>: ..." - also informational, since once that
# PR merges, by any path, the sync settles and fast-forwards it (see the
# ordinary settle below). A read that fails
# keeps the last open reading of that same URL, recorded in
# state/live-checkouts/<key>.capture.pr, so a gh outage wakes no one. One ahead
# of it, or behind it with no open capture PR, gets the ordinary STUCK line with
# "; capture already ran for these edits (exit 0, ...)". A failed capture is
# always STUCK, naming its exit, and a new edit state after it starts another
# one under a STUCK line naming the failure. Edits outside <dir>/ are reported
# STUCK as before. <dir> must lie inside the checkout, and a <command> without a
# slash is ./<command>.
# capture-start=off keeps the entry a capture project - bin/fm-capture-land.sh
# still lands its PRs and the sync still runs "<command> --settle" - but the
# sync never starts <command>: its own scheduled job does. A checkout held
# only by edits under <dir>/ that is strictly behind origin/<default>, where
# origin changed none of the edited paths since HEAD, fast-forwards under the
# edits ("synced ...; ... wait for the scheduled capture") and runs its
# post-update command. One at origin/<default>, or behind it where origin
# changed an edited path, reports "live edits wait for the scheduled capture:
# ..." (behind it, ending "; fast-forwards once it lands"), which wakes no one;
# one ahead of it or diverged is STUCK.
# capture-start=sync, the default, is the behavior above. Either value needs a
# capture= on the same line.
# The single-project form syncs the entries for that project name; the whole-fleet
# form syncs every entry after the clones.
# Ordinary settle: a capture PR merged by any path (bin/fm-capture-land.sh,
# bin/fm-pr-merge.sh, the forge, or the capture job's own landing) leaves its
# edits uncommitted in the checkout, which blocks the fast-forward. So after the
# fetch, a capture= checkout on its default branch whose uncommitted paths all
# lie under <dir>/, that is strictly behind origin/<default>, and where
# origin/<default> changed at least one of those paths since HEAD, runs
# "<command> --settle" from the checkout before any capture starts, and
# fast-forwards in the same run once that leaves it clean. It never waits: a
# capture this sync started defers the checkout as above. It runs once per
# state - the command, HEAD, origin/<default>, the edits to the paths origin
# changed, and which other paths are uncommitted - recorded with its exit in
# state/live-checkouts/<key>.settle, so a further edit to a path origin never
# changed runs no second settle. It prints "settled: ..." when it clears the
# checkout, "settle held: <reason>" when it restored a path while other edits
# still hold the fast-forward (each restored path keeps origin's text, as in
# the settle form), nothing when it restored no path, and a STUCK line naming
# its exit when it fails, which later runs repeat for the same state without
# rerunning it; the settle form reruns it and clears that record. It also skips
# a checkout whose capture another sync started during this sync's fetch. The
# checkout's ordinary line follows while it is still held.
# Settle form (--settle-capture <project>), for right after a capture PR merged
# (bin/fm-capture-land.sh): before the single-project sync, each of that
# project's capture= checkouts first waits while a capture this sync started is
# still running - up to FM_CAPTURE_SETTLE_WAIT_SECS (default 600), polling every
# FM_LIVE_CHECKOUT_LOCK_POLL_SECS - so --settle never edits files under a
# capture reading them, then runs "<command> --settle" from the checkout and
# prints "settled: ..." or a STUCK line naming its exit. The capture command
# owns --settle: it restores only edits origin/<default> already holds, and
# prints "settled <path>" for each. When the checkout then still cannot
# fast-forward (still uncommitted, off <default>, or not an ancestor of
# origin/<default>), each settled path the settle left at HEAD's text gets
# origin/<default>'s text back and the line reads "settle held: <reason>", so a
# blocked fast-forward never leaves the checkout running older text.
# The checkout then gets the ordinary sync, which fast-forwards it once it is clean.
# A capture still running after the wait reports "skipped: busy:" untouched.
# Scheduled form (--scheduled): bin/fm-watch.sh starts it detached once per
# scheduled interval, so a merge firstmate did not make still goes live. It is
# one whole-fleet sync under the home-scoped singleton lock
# $STATE/.fleet-sync-scheduled.lock (a run that finds it held exits at once),
# with its full stdout kept in $STATE/.fleet-sync-scheduled.log. Each STUCK line not already
# surfaced is appended to $STATE/fleet-sync-stuck, which the watcher claims and
# turns into one "check: fleet-sync: ..." wake; $STATE/.fleet-sync-surfaced
# holds the current STUCK episodes, each the checkout and its stuck state without
# the "N commits behind" count, the capture suffix after it, or a post-update
# output tail, so a checkout that falls further behind origin or retries its
# capture wakes once, and one that clears and returns wakes again. A failed
# post-update command's line names its commit, so it wakes again at a new one. Every
# other outcome, including a "skipped: busy:" lock, stays silent for the next run.
# --scheduled-interval prints the interval in seconds, 0 when off: the first
# non-blank, non-# line of $FM_HOME/config/fleet-sync-interval, else
# FM_FLEET_SYNC_INTERVAL, else 1800; "off" or 0 disables it, and a value below
# 300 is raised to 300.
# FM_FLEET_SYNC_EXPECT=<full commit>, set by bin/fm-pr-merge.sh after a direct
# merge, ends the single-project form with one line per live checkout of that
# project: "live check: <project> live <path>: holds <commit>" when its HEAD
# contains the commit, else "live check: ...: NOT LIVE: <reason>". With it set,
# only a project whose live-checkouts entries are each just a project and a path
# is synced. Any other is declined with exit 3 before anything is fetched or
# moved, and an entry given more while the project clone was fetched is left
# untouched and reads "not synced": a post-update command can deploy or
# restart a service and a capture runs commands of its own, which a merge does
# not start by itself.
# Usage: fm-fleet-sync.sh [<project-dir-or-name> | --settle-capture <project-dir-or-name> | --scheduled | --scheduled-interval]
# The single-project form accepts either a path (absolute, or relative to the
# caller's cwd) or a bare "<name>"/"projects/<name>" form, resolved against
# this home's projects dir ($FM_HOME/projects, or $FM_PROJECTS_OVERRIDE).
# Bare names and "projects/<name>" forms prefer this home's projects dir before
# falling back to an explicit path. Example: from anywhere,
# `fm-fleet-sync.sh dotfiles-private` syncs just that one clone, same as
# passing its full projects/dotfiles-private path.
set -eu

usage() {
  echo "usage: fm-fleet-sync.sh [<project-dir-or-name> | --settle-capture <project-dir-or-name> | --scheduled | --scheduled-interval]" >&2
}

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
  usage 2>&1
  exit 0
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
LIVE_CHECKOUTS_FILE="$CONFIG/live-checkouts"
LIVE_RECORDS="$STATE/live-checkouts"
# Kept out of the environment the capture and post-update commands inherit.
LIVE_EXPECT=${FM_FLEET_SYNC_EXPECT:-}
unset FM_FLEET_SYNC_EXPECT
# Absolute, because a capture opens its log and status from the checkout.
case "$LIVE_RECORDS" in /*) ;; *) LIVE_RECORDS="$PWD/$LIVE_RECORDS" ;; esac
# shellcheck source=bin/fm-lock-lib.sh
. "$SCRIPT_DIR/fm-lock-lib.sh"
# Inert unless FM_TIMING_LOG names a file; only the deferred network stage sets it.
# shellcheck source=bin/fm-timing-lib.sh
. "$SCRIPT_DIR/fm-timing-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
FM_LOCK_LOG_PREFIX=fleet-sync
"$FM_ROOT/bin/fm-guard.sh" || true

# Bounded recovery for an orphaned .git/packed-refs.lock. A git ref rewrite
# (fetch --prune, branch -D, pack-refs) killed after creating the lock but before
# renaming it - e.g. bootstrap's fleet-sync timeout kill, or teardown's process
# kills - leaves a lock that makes the next sync's fetch fail with Git's
# "Unable to create '...packed-refs.lock': File exists". These knobs bound the
# patience-then-provably-stale-clear recovery; see fetch_with_packed_refs_lock_guard.
FLEET_SYNC_PACKED_REFS_LOCK_RETRIES=${FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRIES:-3}
FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS=${FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS:-1}
FLEET_SYNC_PACKED_REFS_LOCK_AGE_SECS=${FM_FLEET_SYNC_PACKED_REFS_LOCK_AGE_SECS:-30}
case "$FLEET_SYNC_PACKED_REFS_LOCK_RETRIES" in ''|*[!0-9]*) FLEET_SYNC_PACKED_REFS_LOCK_RETRIES=3 ;; esac
case "$FLEET_SYNC_PACKED_REFS_LOCK_AGE_SECS" in ''|*[!0-9]*) FLEET_SYNC_PACKED_REFS_LOCK_AGE_SECS=30 ;; esac
if ! [[ "$FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS" =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]]; then
  echo "fleet-sync: invalid packed-refs lock retry wait '$FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS'; using 1s" >&2
  FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS=1
fi

CAPTURE_SETTLE_WAIT_SECS=${FM_CAPTURE_SETTLE_WAIT_SECS:-600}
case "$CAPTURE_SETTLE_WAIT_SECS" in ''|*[!0-9]*) CAPTURE_SETTLE_WAIT_SECS=600 ;; esac
CAPTURE_PR_READ_SECS=${FM_CAPTURE_PR_READ_SECS:-10}
case "$CAPTURE_PR_READ_SECS" in ''|0|*[!0-9]*) CAPTURE_PR_READ_SECS=10 ;; esac
LIVE_LOCK_WAIT_SECS=${FM_LIVE_CHECKOUT_LOCK_WAIT_SECS:-120}
LIVE_LOCK_POLL_SECS=${FM_LIVE_CHECKOUT_LOCK_POLL_SECS:-5}
case "$LIVE_LOCK_WAIT_SECS" in ''|*[!0-9]*) LIVE_LOCK_WAIT_SECS=120 ;; esac
case "$LIVE_LOCK_POLL_SECS" in ''|*[!0-9]*|0) LIVE_LOCK_POLL_SECS=5 ;; esac
# A failed post-update command's STUCK line carries this much of its output.
POST_UPDATE_TAIL_LINES=3
POST_UPDATE_TAIL_CHARS=200
# post-update=detached knobs (see the header): the launchctl to use (none
# skips launchd), the job label prefix, how long a submitted run may take to
# start, the follow poll, and the age past which a run still going reads STUCK.
DETACH_LAUNCHCTL=${FM_LIVE_POST_UPDATE_LAUNCHCTL-launchctl}
DETACH_LABEL_PREFIX=${FM_LIVE_POST_UPDATE_LABEL_PREFIX:-dev.firstmate.live-post-update}
DETACH_START_SECS=${FM_LIVE_POST_UPDATE_START_SECS:-60}
case "$DETACH_START_SECS" in ''|0|*[!0-9]*) DETACH_START_SECS=60 ;; esac
DETACH_POLL_SECS=${FM_LIVE_POST_UPDATE_POLL_SECS:-1}
case "$DETACH_POLL_SECS" in ''|*[!0-9.]*|*.*.*) DETACH_POLL_SECS=1 ;; esac
POST_UPDATE_STUCK_SECS=${FM_LIVE_POST_UPDATE_STUCK_SECS:-3600}
case "$POST_UPDATE_STUCK_SECS" in ''|0|*[!0-9]*) POST_UPDATE_STUCK_SECS=3600 ;; esac
POST_UPDATE_MODE=inline
# The current live checkout's capture=<dir>/:<command> and capture-start=;
# empty for clones.
CAPTURE_DIR=""
CAPTURE_CMD=""
CAPTURE_START=sync
CAPTURE_PATHS=()
LANDED_PATHS=()
SETTLE_RC=""
SETTLE_TAIL=""

SCHEDULED_INTERVAL_FILE="$CONFIG/fleet-sync-interval"
SCHEDULED_INTERVAL_DEFAULT=1800
SCHEDULED_INTERVAL_MIN=300
SCHEDULED_LOCK="$STATE/.fleet-sync-scheduled.lock"
SCHEDULED_LOG="$STATE/.fleet-sync-scheduled.log"
SCHEDULED_SURFACED="$STATE/.fleet-sync-surfaced"
SCHEDULED_STUCK="$STATE/fleet-sync-stuck"

SETTLE_CAPTURE=0
if [ "${1:-}" = --settle-capture ]; then
  [ $# -eq 2 ] && [ -n "$2" ] || { usage; exit 1; }
  SETTLE_CAPTURE=1
  shift
fi
[ $# -le 1 ] || { usage; exit 1; }

# scheduled_interval: the effective scheduled-sync interval in seconds, 0 when
# off. config/fleet-sync-interval wins over FM_FLEET_SYNC_INTERVAL; its first
# line that is neither blank nor a # comment is the value.
scheduled_interval() {
  local raw from
  if [ -f "$SCHEDULED_INTERVAL_FILE" ]; then
    from=$SCHEDULED_INTERVAL_FILE
    raw=$(grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' "$SCHEDULED_INTERVAL_FILE" 2>/dev/null | head -n 1 | tr -d '[:space:]')
  else
    from=FM_FLEET_SYNC_INTERVAL
    raw=${FM_FLEET_SYNC_INTERVAL:-}
  fi
  case "$raw" in
    '') echo "$SCHEDULED_INTERVAL_DEFAULT" ;;
    off|0) echo 0 ;;
    *[!0-9]*)
      echo "fleet-sync: invalid scheduled interval '$raw' in $from; using ${SCHEDULED_INTERVAL_DEFAULT}s" >&2
      echo "$SCHEDULED_INTERVAL_DEFAULT"
      ;;
    *)
      raw=$((10#$raw))
      if [ "$raw" -lt "$SCHEDULED_INTERVAL_MIN" ]; then
        echo "fleet-sync: scheduled interval ${raw}s in $from is below the ${SCHEDULED_INTERVAL_MIN}s floor; using ${SCHEDULED_INTERVAL_MIN}s" >&2
        raw=$SCHEDULED_INTERVAL_MIN
      fi
      echo "$raw"
      ;;
  esac
}

# stuck_keys: each STUCK line on stdin reduced to its episode - the checkout and
# its stuck state - by dropping a post-update output tail and everything from a
# report_stuck line's "N commits behind" on, so an upstream commit or a capture
# retry is not a new episode.
stuck_keys() {
  sed -E -e 's/; last output: .*$//' -e 's/, ([0-9]+|\?) commits behind .*$//'
}

# replace_file <path> <content>: atomically replace <path> with <content> plus a
# trailing newline when <content> is non-empty.
replace_file() {
  local path=$1 content=$2 tmp
  tmp="$path.tmp.$$"
  if { [ -z "$content" ] || printf '%s\n' "$content"; } > "$tmp" 2>/dev/null && mv -f "$tmp" "$path"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# run_scheduled: one whole-fleet sync for the watcher's schedule (see the
# header). It queues only STUCK lines not already surfaced for firstmate.
run_scheduled() {
  local out line key new="" surfaced="" current=""
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  mkdir -p "$STATE"
  fm_lock_try_acquire "$SCHEDULED_LOCK" || return 0
  # shellcheck disable=SC2064 # bind this lock path now
  trap "fm_lock_release '$SCHEDULED_LOCK'" EXIT
  out=$(mktemp "$STATE/.fleet-sync-scheduled.out.XXXXXX") || return 0
  "$SCRIPT_DIR/fm-fleet-sync.sh" </dev/null >"$out" 2>/dev/null || true
  mv -f "$out" "$SCHEDULED_LOG" 2>/dev/null || { rm -f "$out"; return 0; }
  [ ! -f "$SCHEDULED_SURFACED" ] || surfaced=$(stuck_keys < "$SCHEDULED_SURFACED" 2>/dev/null || true)
  while IFS= read -r line; do
    case "$line" in *': STUCK:'*) ;; *) continue ;; esac
    key=$(printf '%s\n' "$line" | stuck_keys)
    current="$current$key"$'\n'
    if ! printf '%s\n' "$surfaced" | grep -Fxq -- "$key"; then
      new="$new$line"$'\n'
    fi
  done < "$SCHEDULED_LOG"
  if [ -n "$new" ]; then
    # The watcher claims this file by renaming it, so read-then-replace here can
    # at worst repeat a line it already claimed, never lose one.
    # The surfaced set is not advanced unless the lines reached the watcher's
    # file, so a failed write is retried by the next run.
    replace_file "$SCHEDULED_STUCK" "$({ [ ! -f "$SCHEDULED_STUCK" ] || cat "$SCHEDULED_STUCK"; printf '%s' "$new"; })" \
      || return 0
  fi
  replace_file "$SCHEDULED_SURFACED" "$current" || true
  return 0
}

case "${1:-}" in
  --scheduled-interval)
    scheduled_interval
    exit 0
    ;;
  --scheduled)
    run_scheduled
    exit 0
    ;;
  -*)
    usage
    exit 1
    ;;
esac

project_label() {
  case "$PROJ" in
    "$PROJECTS"/*) basename "$PROJ" ;;
    projects/*) basename "$PROJ" ;;
    *) printf '%s\n' "$PROJ" ;;
  esac
}

# resolve_project_arg <arg>: accept a path (used as-is when it already exists)
# or a bare/"projects/<name>" project name, resolved against $PROJECTS. Falls
# back to the original argument unresolved so a genuinely bad path still hits
# sync_project's existing "not a directory" skip.
resolve_project_arg() {
  local arg=$1 candidate
  case "$arg" in
    projects/*)
      candidate="$PROJECTS/${arg#projects/}"
      if [ -d "$candidate" ]; then
        printf '%s\n' "$candidate"
        return 0
      fi
      ;;
    */*)
      if [ -d "$arg" ]; then
        printf '%s\n' "$arg"
        return 0
      fi
      ;;
    *)
      candidate="$PROJECTS/$arg"
      if [ -d "$candidate" ]; then
        printf '%s\n' "$candidate"
        return 0
      fi
      if [ -d "$arg" ]; then
        printf '%s\n' "$arg"
        return 0
      fi
      ;;
  esac
  printf '%s\n' "$arg"
}

default_branch() {
  local ref branch
  ref=$(git -C "$PROJ" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  if [ -n "$ref" ]; then
    echo "${ref#origin/}"
    return 0
  fi
  for branch in main master; do
    if git -C "$PROJ" show-ref --verify --quiet "refs/heads/$branch"; then
      echo "$branch"
      return 0
    fi
  done
  return 1
}

first_line() {
  printf '%s\n' "$1" | sed -n '1s/[[:space:]]\{1,\}/ /g;1p'
}

# True when git stderr shows the packed-refs.lock "File exists" race. The lock
# path can appear anywhere in the message (git prefixes it with the failed ref op,
# e.g. "could not delete reference ...:"). Other "File exists" errors must not match.
is_packed_refs_lock_error() {
  printf '%s\n' "$1" | grep -Eq "Unable to create ['\"].*packed-refs\\.lock['\"]: File exists"
}

# Absolute path to $PROJ's packed-refs.lock, or empty when it cannot be resolved.
packed_refs_lock_path() {
  local lock abs
  lock=$(git -C "$PROJ" rev-parse --git-path packed-refs.lock 2>/dev/null) || return 1
  [ -n "$lock" ] || return 1
  case "$lock" in
    /*) printf '%s\n' "$lock" ;;
    *)
      abs=$(cd "$PROJ" && pwd -P) || return 1
      printf '%s/%s\n' "$abs" "$lock"
      ;;
  esac
}

# Run `git -C "$PROJ" fetch origin --prune --quiet`, tolerating an orphaned
# packed-refs.lock left by a killed ref rewrite. Sets FETCH_OUTPUT to the git
# command's combined output and returns its exit status. On the packed-refs.lock
# signature ONLY: retry up to FLEET_SYNC_PACKED_REFS_LOCK_RETRIES times (a
# transient lock self-clears as the owning process exits), then - only if the lock
# is provably stale per fm-lock-lib.sh (still present, mtime age past the
# threshold, no lsof holder of the lock or the clone worktree $PROJ) - remove it
# and retry once more. A live lock, an unprovable one, or any other failure keeps
# today's behavior. Every wait, retry, and removal prints to stderr, and a
# successful recovery also prints one "$label: recovered: ..." summary to stdout so
# a session-start refresh (which discards fleet-sync stderr) still surfaces it.
fetch_with_packed_refs_lock_guard() {
  local rc attempt=0 lock lock_desc
  FETCH_OUTPUT=$(git -C "$PROJ" fetch origin --prune --quiet 2>&1); rc=$?
  [ "$rc" -eq 0 ] && return 0
  is_packed_refs_lock_error "$FETCH_OUTPUT" || return "$rc"

  lock=$(packed_refs_lock_path) || lock=""
  lock_desc=${lock:-packed-refs.lock}
  while [ "$attempt" -lt "$FLEET_SYNC_PACKED_REFS_LOCK_RETRIES" ]; do
    attempt=$(( attempt + 1 ))
    echo "$label: fetch blocked by packed-refs lock ($lock_desc); waiting ${FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS}s and retrying ($attempt/${FLEET_SYNC_PACKED_REFS_LOCK_RETRIES}) (owning process may be exiting)" >&2
    sleep "$FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS"
    FETCH_OUTPUT=$(git -C "$PROJ" fetch origin --prune --quiet 2>&1); rc=$?
    if [ "$rc" -eq 0 ]; then
      echo "$label: fetch succeeded on retry; packed-refs lock cleared on its own" >&2
      # One stdout summary so a session-start refresh (which discards fleet-sync
      # stderr and relays only stdout) still surfaces the recovery.
      echo "$label: recovered: packed-refs lock cleared on its own during retry"
      return 0
    fi
    is_packed_refs_lock_error "$FETCH_OUTPUT" || return "$rc"
  done

  # Retries exhausted and still the lock signature. Clear ONLY if provably stale.
  # The companion liveness dir is $PROJ (the clone worktree): a live `git -C "$PROJ"`
  # keeps its cwd there even in the narrow window after it closes packed-refs.lock
  # and before it exits, so lsof on $PROJ still catches a holder the lock-file check
  # alone would miss.
  lock=$(packed_refs_lock_path) || lock=""
  if [ -n "$lock" ] && [ -e "$lock" ]; then
    if fm_lock_is_provably_stale "$lock" "$PROJ" "$FLEET_SYNC_PACKED_REFS_LOCK_AGE_SECS"; then
      if ! rm -f "$lock"; then
        echo "$label: failed to remove provably-stale packed-refs lock $lock; leaving it in place" >&2
        return "$rc"
      fi
      echo "$label: removed provably-stale packed-refs lock $lock (age >= ${FLEET_SYNC_PACKED_REFS_LOCK_AGE_SECS}s, no live holder) and retrying fetch" >&2
      FETCH_OUTPUT=$(git -C "$PROJ" fetch origin --prune --quiet 2>&1); rc=$?
      if [ "$rc" -eq 0 ]; then
        echo "$label: fetch succeeded after stale packed-refs lock cleanup" >&2
        echo "$label: recovered: removed a stale packed-refs lock (no live holder)"
        return 0
      fi
      return "$rc"
    fi
    echo "$label: fetch blocked by packed-refs lock $lock that persisted across ${FLEET_SYNC_PACKED_REFS_LOCK_RETRIES} retries and is not provably stale (may belong to a live process); leaving it in place" >&2
    return "$rc"
  fi
  echo "$label: fetch packed-refs lock signature persisted across ${FLEET_SYNC_PACKED_REFS_LOCK_RETRIES} retries even after the lock file disappeared" >&2
  return "$rc"
}

# Positive evidence that <branch>'s commits landed on <base>: its tip is an
# ancestor of <base>, or - after a squash merge, where it never is - merging it
# into <base> from their real merge base adds no tree change, the same
# containment proof bin/fm-teardown.sh's content_in_default applies before it
# removes a branch. A conflict or an unreadable ref is not evidence.
branch_landed_on() {  # <branch> <base>
  local branch=$1 base=$2 base_tree merged_tree
  git -C "$PROJ" merge-base --is-ancestor "refs/heads/$branch" "$base" 2>/dev/null && return 0
  base_tree=$(git -C "$PROJ" rev-parse --quiet --verify "$base^{tree}" 2>/dev/null) || return 1
  merged_tree=$(git -C "$PROJ" merge-tree --write-tree "$base" "refs/heads/$branch" 2>/dev/null) || return 1
  [ "$(printf '%s\n' "$merged_tree" | head -1)" = "$base_tree" ]
}

prune_gone_branches() {
  # Delete local branches whose upstream tracking branch is gone and whose
  # commits provably landed on origin/<default> (branch_landed_on), as long as
  # nothing still needs them. A gone upstream alone proves nothing - a remote
  # branch can be deleted unmerged, and a branch made outside task teardown
  # never passed its landed-work check - so a branch without that proof is kept
  # and named on stderr. Never the checked-out branch, and never a branch that
  # still has a worktree (a live or not-yet-torn-down task). With no readable
  # origin/<default> nothing is pruned. Set FM_FLEET_PRUNE=0 to skip pruning
  # entirely.
  [ "${FM_FLEET_PRUNE:-1}" != "0" ] || return 0

  local worktree_branches current refline branch track default base
  default=$(default_branch) || return 0
  base="refs/remotes/origin/$default"
  git -C "$PROJ" rev-parse --verify --quiet "$base^{commit}" >/dev/null || return 0
  worktree_branches=$(git -C "$PROJ" worktree list --porcelain 2>/dev/null \
    | sed -n 's#^branch refs/heads/##p')
  current=$(git -C "$PROJ" symbolic-ref --quiet --short HEAD 2>/dev/null || true)

  while IFS= read -r refline; do
    branch=${refline%% *}
    track=${refline#* }
    [ "$track" = "[gone]" ] || continue
    [ -n "$branch" ] || continue
    [ "$branch" != "$current" ] || continue
    if printf '%s\n' "$worktree_branches" | grep -Fxq -- "$branch"; then
      continue
    fi
    if ! branch_landed_on "$branch" "$base"; then
      echo "$label: kept $branch: its upstream is gone but its commits are not proven landed on origin/$default" >&2
      continue
    fi
    if git -C "$PROJ" branch -D -- "$branch" >/dev/null 2>&1; then
      echo "$label: pruned $branch"
    fi
  done < <(git -C "$PROJ" for-each-ref \
    --format='%(refname:short) %(upstream:track)' refs/heads 2>/dev/null)
}

# True when some worktree of $PROJ has $DEFAULT checked out (so we cannot attach
# to it here). The current worktree is detached when this is consulted, so any
# match is necessarily another worktree.
default_checked_out_elsewhere() {
  git -C "$PROJ" worktree list --porcelain 2>/dev/null \
    | sed -n 's#^branch refs/heads/##p' \
    | grep -Fxq -- "$DEFAULT"
}

local_default_safe_for_recovery() {
  ! git -C "$PROJ" rev-parse --verify --quiet "$DEFAULT^{commit}" >/dev/null \
    || git -C "$PROJ" merge-base --is-ancestor "$DEFAULT" "$BASE" 2>/dev/null
}

# Human-readable name for the unsafe state the clone is in, used in the STUCK
# warning. Reads $cur (current branch, empty when detached), $dirty, and the
# HEAD-vs-$BASE ancestry to pick the most informative description.
stuck_state() {
  local s
  if [ -n "$cur" ]; then
    s="branch $cur"
  elif [ "$dirty" = yes ]; then
    s="detached HEAD"
  elif ! git -C "$PROJ" merge-base --is-ancestor HEAD "$BASE" 2>/dev/null; then
    s="detached HEAD with unique commits"
  elif default_checked_out_elsewhere; then
    s="detached HEAD ($DEFAULT checked out in another worktree)"
  elif ! local_default_safe_for_recovery; then
    s="detached HEAD (local $DEFAULT diverged from $BASE)"
  else
    s="detached HEAD"
  fi
  [ "$dirty" = no ] || s="$s with uncommitted changes"
  printf '%s\n' "$s"
}

# Loud, quantified report for a clone we deliberately leave untouched. Includes
# how far behind origin/<default> it is, so a chronically-stuck clone is visibly
# distinct from a benign one-off skip.
report_stuck() {
  local state=$1 suffix=${2:-} behind
  behind=$(git -C "$PROJ" rev-list --count "HEAD..$BASE" 2>/dev/null) || behind="?"
  echo "$label: STUCK: on $state, $behind commits behind $BASE - needs attention$suffix"
}

# capture_paths_only: true when the checkout has uncommitted paths - tracked
# edits against HEAD and untracked files, ignored files excluded - and all of
# them lie under $CAPTURE_DIR; sets CAPTURE_PATHS to them and CAPTURE_COUNT to
# how many there are.
capture_paths_only() {
  local path
  CAPTURE_PATHS=()
  while IFS= read -r -d '' path; do
    case "$path" in "$CAPTURE_DIR"*) CAPTURE_PATHS+=("$path") ;; *) return 1 ;; esac
  done < <({ git -C "$PROJ" diff -z --name-only --no-renames HEAD
    git -C "$PROJ" ls-files -z --others --exclude-standard; } 2>/dev/null | sort -zu)
  CAPTURE_COUNT=${#CAPTURE_PATHS[@]}
  [ "$CAPTURE_COUNT" -gt 0 ]
}

# Run `git merge --ff-only "$BASE"` so a TERM cannot cut it off mid-checkout.
# Killing git while it writes the working tree leaves HEAD and the index on the
# old commit and the tree half updated, which every later sync then sees as a
# dirty clone. Git installs its own TERM handler, so ignoring the signal is not
# enough: git runs in its own process group (out of reach of bootstrap's group
# kill) and this shell defers a TERM sent to itself until the merge returns.
# Sets merge_output; the deferred TERM ends the run after this project.
FF_TERM_PENDING=0
run_fast_forward() {
  local out pid seen rc=0
  merge_output=""
  out=$(mktemp "${TMPDIR:-/tmp}/fm-fleet-sync-ff.XXXXXX") || return 1
  trap 'FF_TERM_PENDING=$((FF_TERM_PENDING + 1))' TERM  # trap-returns: counts the TERM so the fast-forward finishes first
  set -m 2>/dev/null || true
  git -C "$PROJ" merge --ff-only "$BASE" >"$out" 2>&1 &
  pid=$!
  set +m 2>/dev/null || true
  while :; do
    seen=$FF_TERM_PENDING
    rc=0
    wait "$pid" || rc=$?
    # A trapped TERM interrupts `wait` with status >128 while git keeps running.
    if [ "$FF_TERM_PENDING" != "$seen" ] && [ "$rc" -gt 128 ]; then
      continue
    fi
    break
  done
  trap - TERM
  merge_output=$(cat "$out" 2>/dev/null || true)
  rm -f "$out"
  return "$rc"
}

# Print the commit a `git merge --ff-only` was moving to when it was cut off,
# when the dirty default-branch tree is exactly that leftover: HEAD equals
# ORIG_HEAD, nothing is staged, and every changed, deleted, or untracked path
# already matches a fetched origin/<default> commit that descends from HEAD.
# One file may hold a prefix of its target content (the file being written when
# git died), so a hand truncation can also match: this only reports, asking for
# a git status / git diff check before the reset; any other dirty state is left
# to the ordinary STUCK report.
# Candidates are recent origin/<default> reflog entries, newest first, since
# origin may have moved since the interrupted run.
interrupted_ff_target() {
  local head orig entry xy path cand oids i n partial plen tlen
  local -a written=() deleted=() hashes=() expect=()
  head=$(git -C "$PROJ" rev-parse --verify --quiet HEAD) || return 1
  orig=$(git -C "$PROJ" rev-parse --verify --quiet ORIG_HEAD) || return 1
  [ "$head" = "$orig" ] || return 1
  while IFS= read -r -d '' entry; do
    xy=${entry:0:2}
    path=${entry:3}
    case "$path" in *$'\n'*) return 1 ;; esac
    case "$xy" in
      ' M'|'??') written+=("$path") ;;
      ' D') deleted+=("$path") ;;
      *) return 1 ;;
    esac
  done < <(git -C "$PROJ" status --porcelain=v1 -z -uall --no-renames 2>/dev/null)
  [ $((${#written[@]} + ${#deleted[@]})) -gt 0 ] || return 1
  if [ "${#written[@]}" -gt 0 ]; then
    oids=$(printf '%s\n' "${written[@]}" | git -C "$PROJ" hash-object --stdin-paths 2>/dev/null) || return 1
    while IFS= read -r entry; do hashes+=("$entry"); done <<<"$oids"
    [ "${#hashes[@]}" -eq "${#written[@]}" ] || return 1
  fi

  while IFS= read -r cand; do
    if [ -z "$cand" ] || [ "$cand" = "$head" ]; then continue; fi
    git -C "$PROJ" merge-base --is-ancestor "$head" "$cand" 2>/dev/null || continue
    expect=()
    while IFS= read -r entry; do expect+=("$entry"); done < <(
      { [ "${#written[@]}" -eq 0 ] || printf '%s\n' "${written[@]}"
        [ "${#deleted[@]}" -eq 0 ] || printf '%s\n' "${deleted[@]}"
      } | sed "s/^/$cand:/" | git -C "$PROJ" cat-file --batch-check='%(objectname)' 2>/dev/null)
    n=${#written[@]}
    [ "${#expect[@]}" -eq $((n + ${#deleted[@]})) ] || continue
    partial=""
    for ((i = 0; i < n; i++)); do
      [ "${expect[i]}" != "${hashes[i]}" ] || continue
      case "${expect[i]}" in *' missing') partial=bad; break ;; esac
      [ -z "$partial" ] || { partial=bad; break; }
      partial=$i
    done
    [ "$partial" != bad ] || continue
    for ((i = n; i < ${#expect[@]}; i++)); do
      case "${expect[i]}" in *' missing') ;; *) partial=bad; break ;; esac
    done
    [ "$partial" != bad ] || continue
    if [ -n "$partial" ]; then
      path=${written[partial]}
      if [ ! -f "$PROJ/$path" ] || [ -L "$PROJ/$path" ]; then continue; fi
      plen=$(wc -c <"$PROJ/$path" | tr -d ' ') || continue
      # Compare in checkout form so eol/autocrlf conversion matches what git wrote.
      tlen=$(git -C "$PROJ" cat-file --filters "$cand:$path" 2>/dev/null | wc -c | tr -d ' ')
      [ -n "$tlen" ] && [ "$plen" -lt "$tlen" ] || continue
      cmp -s -n "$plen" "$PROJ/$path" <(git -C "$PROJ" cat-file --filters "$cand:$path" 2>/dev/null) || continue
    fi
    printf '%s\n' "$cand"
    return 0
  done < <({ git -C "$PROJ" rev-parse --verify --quiet "$BASE"
             git -C "$PROJ" log -g -n 100 --format=%H "refs/remotes/$BASE" 2>/dev/null
           } | awk '!seen[$0]++')
  return 1
}

report_interrupted_ff() {
  local target=$1 behind
  behind=$(git -C "$PROJ" rev-list --count "HEAD..$BASE" 2>/dev/null) || behind="?"
  echo "$label: STUCK: interrupted fast-forward on $DEFAULT: the working tree looks like a cut-off fast-forward to $(git -C "$PROJ" rev-parse --short "$target"), $behind commits behind $BASE - check git status and git diff, then finish it with: git -C $(printf '%q' "$proj_abs") reset --hard $target"
}

# capture_fingerprint [<path>...]: one hash of the edit state a capture is
# started for, so an unchanged state never starts a second run. It includes
# origin/<default> because a capture is built on it: after a merge the edits
# need a fresh capture before they can land. With paths, it hashes the edits to
# exactly those paths instead of the whole capture dir.
capture_fingerprint() {
  local untracked
  [ "$#" -gt 0 ] || set -- "$CAPTURE_DIR"
  untracked=$(git -C "$PROJ" --literal-pathspecs -c core.quotePath=false ls-files --others --exclude-standard -- "$@" 2>/dev/null)
  { git -C "$PROJ" rev-parse HEAD "$BASE"
    git -C "$PROJ" --literal-pathspecs diff --binary --no-renames HEAD -- "$@"
    if [ -n "$untracked" ]; then
      printf '%s\n' "$untracked"
      printf '%s\n' "$untracked" | git -C "$PROJ" hash-object --no-filters --stdin-paths
    fi
  } 2>/dev/null | git hash-object --stdin
}

# capture_alive <pid>: true while <pid> is still the capture this sync started.
capture_alive() {
  [ -n "$1" ] || return 1
  case "$(ps -p "$1" -o command= 2>/dev/null)" in *"$CAPTURE_CMD"*) return 0 ;; esac
  return 1
}

# capture_running: load this checkout's capture record into CAPTURE_RECORD
# (empty when no key), CAPTURE_PRIOR and CAPTURE_PID; true while that capture
# is still alive.
capture_running() {
  local key
  CAPTURE_RECORD="" CAPTURE_PRIOR="" CAPTURE_PID=""
  key=$(live_record_key) || return 1
  CAPTURE_RECORD="$LIVE_RECORDS/$key.capture"
  [ ! -f "$CAPTURE_RECORD" ] || read -r CAPTURE_PRIOR CAPTURE_PID < "$CAPTURE_RECORD" || true
  capture_alive "$CAPTURE_PID"
}

# capture_open_pr: print the last pull request URL the capture's log names
# when gh reads that PR as still open, or cannot read it and last read it open;
# false otherwise.
capture_open_pr() {
  local url state
  url=$(grep -Eo 'https://[^[:space:]]+/pull/[0-9]+' "$CAPTURE_RECORD.log" 2>/dev/null | tail -1) || url=""
  [ -n "$url" ] || return 1
  state=$(GH_PROMPT_DISABLED=1 fm_run_timed "$CAPTURE_PR_READ_SECS" gh pr view "$url" --json state --jq .state 2>/dev/null) || state=""
  case "$state" in
    OPEN) write_live_record "$CAPTURE_RECORD.pr" "$url" ;;
    '') [ "$(cat "$CAPTURE_RECORD.pr" 2>/dev/null)" = "$url" ] || return 1 ;;
    *) rm -f "$CAPTURE_RECORD.pr"; return 1 ;;
  esac
  printf '%s\n' "$url"
}

# report_capture_held <suffix>: report a checkout held only by edits under its
# capture dir that a capture already ran for successfully. At origin/<default>
# nothing blocks a fast-forward, so the edits only wait for that capture to land:
# an informational line that wakes no one. Behind it with that capture's PR
# still open, the edits wait for the same landing, whose settle then
# fast-forwards it: "capture-pending <PR>", which wakes no one either. Ahead of
# it, or behind it with no open capture PR, the edits block the fast-forward
# and it is STUCK.
report_capture_held() {
  local head base pr behind
  head=$(git -C "$PROJ" rev-parse HEAD 2>/dev/null) || head=""
  base=$(git -C "$PROJ" rev-parse "$BASE" 2>/dev/null) || base=""
  if [ -n "$head" ] && [ "$head" = "$base" ]; then
    echo "$label: live edits pending capture: $CAPTURE_COUNT uncommitted path(s) under $CAPTURE_DIR only, 0 commits behind $BASE$1"
  elif git -C "$PROJ" merge-base --is-ancestor HEAD "$BASE" 2>/dev/null && pr=$(capture_open_pr); then
    behind=$(git -C "$PROJ" rev-list --count "HEAD..$BASE" 2>/dev/null) || behind="?"
    echo "$label: capture-pending $pr: $CAPTURE_COUNT uncommitted path(s) under $CAPTURE_DIR only, $behind commits behind $BASE; fast-forwards once it lands$1"
  else
    report_stuck "$(stuck_state)" "$1"
  fi
}

# capture_paths_overlap_origin: true when origin/<default> changed, since HEAD,
# a path in CAPTURE_PATHS, or a directory holding one or a path inside one, so a
# fast-forward could touch a live edit; also true when that diff is unreadable.
capture_paths_overlap_origin() {
  local changed dirty list overlap=1
  list=$(mktemp "${TMPDIR:-/tmp}/fm-fleet-sync-changed.XXXXXX" 2>/dev/null) || return 0
  if ! git -C "$PROJ" diff -z --name-only --no-renames HEAD "$BASE" > "$list" 2>/dev/null; then
    rm -f "$list"
    return 0
  fi
  while IFS= read -r -d '' changed; do
    for dirty in "${CAPTURE_PATHS[@]}"; do
      case "$changed" in "$dirty" | "$dirty"/*) overlap=0 ;; esac
      case "$dirty" in "$changed"/*) overlap=0 ;; esac
    done
    [ "$overlap" = 1 ] || break
  done < "$list"
  rm -f "$list"
  return "$overlap"
}

# report_capture_waiting: handle a capture-start=off checkout held only by edits
# under its capture dir. Its own scheduled job captures them. Strictly behind
# origin/<default> with no edited path among the paths origin changed since
# HEAD, it fast-forwards under the edits (git merge --ff-only), prints the
# ordinary "synced" line and sets FF_CURRENT=yes so the post-update command
# runs; the edits stay for the capture. At origin/<default> they only wait for
# that capture, and FF_CURRENT=yes still lets a post-update run the HEAD owes
# go ahead. Behind it with an overlapping path or a fast-forward git refuses,
# the edits wait for that capture to land, whose settle then fast-forwards it:
# informational. Ahead of it or diverged, it is STUCK.
report_capture_waiting() {
  local behind before after
  if git -C "$PROJ" merge-base --is-ancestor HEAD "$BASE" 2>/dev/null \
      && behind=$(git -C "$PROJ" rev-list --count "HEAD..$BASE" 2>/dev/null); then
    if [ "$behind" = 0 ]; then
      # At origin the post-update command still owes a run if one after an
      # earlier fast-forward under these edits failed or was cut short.
      FF_CURRENT=yes
      echo "$label: live edits wait for the scheduled capture: $CAPTURE_COUNT uncommitted path(s) under $CAPTURE_DIR only, 0 commits behind $BASE"
      return 0
    fi
    if ! capture_paths_overlap_origin \
        && before=$(git -C "$PROJ" rev-parse --short HEAD 2>/dev/null) \
        && git -C "$PROJ" merge --ff-only --quiet "$BASE" >/dev/null 2>&1 \
        && after=$(git -C "$PROJ" rev-parse --short HEAD 2>/dev/null); then
      FF_CURRENT=yes
      echo "$label: synced $before..$after; $CAPTURE_COUNT uncommitted path(s) under $CAPTURE_DIR, none changed by origin, wait for the scheduled capture"
      return 0
    fi
    echo "$label: live edits wait for the scheduled capture: $CAPTURE_COUNT uncommitted path(s) under $CAPTURE_DIR only, $behind commits behind $BASE; fast-forwards once it lands"
  else
    report_stuck "$(stuck_state)"
  fi
}

# capture_or_report_stuck: for a live checkout whose uncommitted paths all lie
# under its capture=<dir>/, report_capture_waiting when capture-start=off, else
# start the capture command once per edit state (see the header),
# report_capture_held once a capture for them succeeded, and report STUCK
# otherwise. sync_live_checkout has already deferred a checkout whose capture is
# still running.
capture_or_report_stuck() {
  local log fp rc="" pid
  if [ -z "$CAPTURE_CMD" ] || ! capture_paths_only; then
    report_stuck "$(stuck_state)"
    return 0
  fi
  if [ "$CAPTURE_START" = off ]; then
    report_capture_waiting
    return 0
  fi
  if ! fp=$(capture_fingerprint) || [ -z "$fp" ]; then
    report_stuck "$(stuck_state)"
    return 0
  fi
  capture_running || true
  if [ -z "$CAPTURE_RECORD" ]; then
    report_stuck "$(stuck_state)"
    return 0
  fi
  log="$CAPTURE_RECORD.log"
  if [ -n "$CAPTURE_PRIOR" ]; then
    rc=$(cat "$CAPTURE_RECORD.status" 2>/dev/null) || rc=""
  fi
  if [ "$CAPTURE_PRIOR" = "$fp" ]; then
    if [ "${rc:-unknown}" = 0 ]; then
      report_capture_held "; capture already ran for these edits (exit 0, log $log)"
    else
      report_stuck "$(stuck_state)" "; capture already ran for these edits (exit ${rc:-unknown}, log $log)"
    fi
    return 0
  fi
  if ! mkdir -p "$LIVE_RECORDS" 2>/dev/null; then
    report_stuck "$(stuck_state)"
    return 0
  fi
  rm -f "$CAPTURE_RECORD.status"
  # set -m gives the run its own process group: bootstrap's timeout kills the
  # sync's group, and the capture must outlive it.
  # shellcheck disable=SC2016 # $1 and $2 expand in the detached shell
  pid=$(cd "$PROJ" && set -m && {
    nohup bash -c 'bash -c "$1"; echo $? > "$2"' fm-capture "$CAPTURE_CMD" "$CAPTURE_RECORD.status" \
      </dev/null >"$log" 2>&1 &
    echo $!
  }) || pid=""
  if [ -z "$pid" ]; then
    report_stuck "$(stuck_state)"
    return 0
  fi
  write_live_record "$CAPTURE_RECORD" "$fp $pid"
  # A failed capture still surfaces while the edits keep changing.
  if [ -n "$CAPTURE_PRIOR" ] && [ "${rc:-unknown}" != 0 ]; then
    report_stuck "$(stuck_state)" "; the last capture failed (exit ${rc:-unknown}), so $CAPTURE_CMD started again (log $log)"
    return 0
  fi
  echo "$label: capturing: $CAPTURE_COUNT uncommitted path(s) under $CAPTURE_DIR only; started $CAPTURE_CMD (log $log)"
}

# settle_blocker: sets SETTLE_BLOCKER to why the checkout cannot fast-forward to
# origin/<default> as it stands, empty when it can, and SETTLE_BASE to that ref.
settle_blocker() {
  local default path
  SETTLE_BLOCKER="" SETTLE_BASE=""
  if ! default=$(default_branch) || ! git -C "$PROJ" rev-parse --verify --quiet "origin/$default^{commit}" >/dev/null; then
    SETTLE_BLOCKER="cannot resolve origin's default branch"
    return 0
  fi
  SETTLE_BASE="origin/$default"
  path=$(git -C "$PROJ" -c core.quotePath=false status --porcelain 2>/dev/null | head -1)
  if [ -n "$path" ]; then
    SETTLE_BLOCKER="${path:3} is still uncommitted"
  elif [ "$(git -C "$PROJ" symbolic-ref --short HEAD 2>/dev/null)" != "$default" ]; then
    SETTLE_BLOCKER="the checkout is not on $default"
  elif ! git -C "$PROJ" merge-base --is-ancestor HEAD "$SETTLE_BASE" 2>/dev/null; then
    SETTLE_BLOCKER="HEAD is not an ancestor of $SETTLE_BASE"
  fi
}

# settle_capture: the settle form's step for one capture= checkout (see the
# header). Returns non-zero only when a capture is still running after the wait,
# which leaves the checkout for the ordinary busy skip.
settle_capture() {
  local waited=0 key
  while capture_running; do
    [ "$waited" -lt "$CAPTURE_SETTLE_WAIT_SECS" ] || return 1
    sleep "$LIVE_LOCK_POLL_SECS"
    waited=$((waited + LIVE_LOCK_POLL_SECS))
  done
  run_settle asked || true
  # The asked settle supersedes the ordinary sync's record of an earlier one.
  if key=$(live_record_key); then rm -f "$LIVE_RECORDS/$key.settle"; fi
  return 0
}

# run_settle <asked|found>: run "<command> --settle" from the checkout, give each
# path it settled origin's text back when the checkout still cannot
# fast-forward, and report the outcome; sets SETTLE_RC to the command's exit and
# SETTLE_TAIL to its output tail when it failed. "asked" (the settle form)
# always prints one line; "found" (the ordinary sync's own settle) prints
# nothing for a settle that restored no path and left the checkout held.
# Returns non-zero only when the command could not be started.
run_settle() {
  local why=$1 log rc=0 path kept=0 n
  SETTLE_RC="" SETTLE_TAIL=""
  log=$(mktemp "${TMPDIR:-/tmp}/fm-capture-settle.XXXXXX") || {
    echo "$label: STUCK: could not start $CAPTURE_CMD --settle - needs attention"
    return 1
  }
  (cd "$PROJ" && bash -c "$CAPTURE_CMD --settle") </dev/null >"$log" 2>&1 || rc=$?
  cat "$log" >&2
  settle_blocker
  if [ -n "$SETTLE_BLOCKER" ] && [ -n "$SETTLE_BASE" ]; then
    # Give each path the settle left at HEAD's text origin's text back.
    while IFS= read -r path; do
      [ -z "$(git -C "$PROJ" status --porcelain -- "$path" 2>/dev/null)" ] || continue
      git -C "$PROJ" restore --source="$SETTLE_BASE" --worktree -- "$path" 2>/dev/null && kept=$((kept + 1))
    done < <(sed -n 's/^settled //p' "$log")
  fi
  n=$(grep -c '^settled ' "$log" || true)
  if [ "$rc" != 0 ]; then
    SETTLE_TAIL=$(post_update_output_tail "$log")
    echo "$label: STUCK: $CAPTURE_CMD --settle failed (exit $rc) - needs attention; last output: $SETTLE_TAIL"
  elif [ -n "$SETTLE_BLOCKER" ]; then
    { [ "$why" = found ] && [ "$n" = 0 ]; } \
      || echo "$label: settle held: $SETTLE_BLOCKER, so the checkout cannot fast-forward yet; kept $kept settled path(s) at ${SETTLE_BASE:-origin}'s text"
  else
    echo "$label: settled: $CAPTURE_CMD --settle restored $n path(s) origin already holds"
  fi
  rm -f "$log"
  SETTLE_RC=$rc
  return 0
}

# landed_paths: true when the checkout is strictly behind $BASE, every
# uncommitted path lies under $CAPTURE_DIR, and origin/<default> changed at
# least one of them since HEAD - the only state in which origin can already
# hold one of the edits; sets LANDED_PATHS to those paths.
landed_paths() {
  local path
  LANDED_PATHS=()
  capture_paths_only || return 1
  [ "$(git -C "$PROJ" rev-parse HEAD 2>/dev/null)" != "$(git -C "$PROJ" rev-parse "$BASE" 2>/dev/null)" ] || return 1
  git -C "$PROJ" merge-base --is-ancestor HEAD "$BASE" 2>/dev/null || return 1
  while IFS= read -r -d '' path; do
    LANDED_PATHS+=("$path")
  done < <(git -C "$PROJ" --literal-pathspecs diff -z --name-only --no-renames HEAD "$BASE" -- "${CAPTURE_PATHS[@]}" 2>/dev/null)
  [ "${#LANDED_PATHS[@]}" -gt 0 ]
}

# landed_state: one hash of what a settle of this checkout depends on - the
# command, HEAD, origin/<default>, the edits to LANDED_PATHS, and which other
# paths are uncommitted - so a further edit to a path origin never changed is
# not a new state, while that path's edit clearing is. Call after landed_paths.
landed_state() {
  local fp
  fp=$(capture_fingerprint "${LANDED_PATHS[@]}") && [ -n "$fp" ] || return 1
  printf '%s\n' "$fp" "$CAPTURE_CMD" "${CAPTURE_PATHS[@]}" | git hash-object --stdin
}

# settle_landed_capture: the ordinary sync's own settle for a capture= checkout
# on its default branch, after the fetch (see the header). It runs
# "<command> --settle" once per landed_state, recorded with the command's exit
# in state/live-checkouts/<key>.settle; a recorded failure prints its STUCK line
# again without rerunning the command. The settle form settles on its own.
settle_landed_capture() {
  local key record fp memo_fp="" memo_rc="" memo_tail=""
  [ -n "$CAPTURE_CMD" ] && [ "$SETTLE_CAPTURE" != 1 ] || return 0
  landed_paths || return 0
  key=$(live_record_key) || return 0
  record="$LIVE_RECORDS/$key.settle"
  fp=$(landed_state) && [ -n "$fp" ] || return 0
  [ ! -f "$record" ] || read -r memo_fp memo_rc memo_tail < "$record" || true
  if [ "$memo_fp" = "$fp" ]; then
    [ "$memo_rc" = 0 ] \
      || echo "$label: STUCK: $CAPTURE_CMD --settle failed (exit $memo_rc) - needs attention; last output: $memo_tail"
    return 0
  fi
  # A capture another sync started during this sync's fetch reads these files.
  ! capture_running || return 0
  run_settle found || return 0
  # Keyed on the state the settle left: a held settle gives each landed path
  # origin's text, which can differ from the live text by the command's own
  # normalization. A settle that cleared every landed path needs no record.
  landed_paths || return 0
  fp=$(landed_state) && [ -n "$fp" ] || return 0
  write_live_record "$record" "$fp $SETTLE_RC${SETTLE_TAIL:+ $SETTLE_TAIL}"
}

# One config value of $PROJ's own .git, read without needing a work tree.
git_dir_config() {
  git --git-dir="$PROJ/.git" config --get "$1" 2>/dev/null || echo unset
}

# True when $PROJ is the root of its own work tree; otherwise prints the skip
# line, or a STUCK line when $PROJ has a .git that yields no work tree.
require_clone_root() {
  # Git repository discovery walks UP from $PROJ, so a plain directory merely
  # nested inside a repository - a worktree container left under projects/, say -
  # resolves to the ENCLOSING repository, which in a firstmate home is the
  # firstmate checkout itself. Every later `git -C "$PROJ"` would then read, prune
  # and fast-forward that repository under this project's label, turning a routine
  # refresh into an unrequested self-update reported as a project sync. Require
  # $PROJ to be the root of its own work tree before any other git command runs.
  proj_top=$(git -C "$PROJ" rev-parse --show-toplevel 2>/dev/null) || proj_top=""
  if [ -z "$proj_top" ]; then
    # A clone whose .git is present but yields no work tree is broken, not
    # absent - most often a stray core.bare=true or core.worktree in its own
    # config - and stays broken until someone looks, so say so loudly.
    if [ -e "$PROJ/.git" ]; then
      echo "$label: STUCK: has .git but git sees no work tree (core.bare=$(git_dir_config core.bare), core.worktree=$(git_dir_config core.worktree)) - needs attention"
      return 1
    fi
    echo "$label: skipped: not a git repo"
    return 1
  fi
  # Compare filesystem identity, not spelling: the question is whether git's root
  # and $PROJ are the same directory, and a string compare of the two paths also
  # fails when they merely differ in case (case-insensitive volume) or in how a
  # symlink is spelled.
  proj_abs=$(cd "$PROJ" && pwd -P) || proj_abs=""
  if [ -z "$proj_abs" ] || ! [ "$proj_top" -ef "$proj_abs" ]; then
    echo "$label: skipped: not a clone root (git would act on $proj_top)"
    return 1
  fi
  return 0
}

sync_project() {
  PROJ=$1
  label=$(project_label)
  CAPTURE_DIR="" CAPTURE_CMD=""

  if [ ! -d "$PROJ" ]; then
    echo "$label: skipped: not a directory"
    return 0
  fi
  require_clone_root || return 0
  if ! mode_line=$("$FM_ROOT/bin/fm-project-mode.sh" "$label" 2>/dev/null); then
    echo "$label: skipped: registry entry does not resolve to a delivery posture (run bin/fm-project-mode.sh $label for the refusal)"
    return 0
  fi
  mode=${mode_line%% *}
  if [ "$mode" = "local-only" ]; then
    echo "$label: skipped: local-only project"
    return 0
  fi
  fast_forward_clone yes
}

# fast_forward_clone <prune yes|no>: fetch $PROJ's origin and fast-forward its
# default branch when safe, printing one outcome line under $label. Sets
# FF_CURRENT=yes only when the clone ends on its default branch at origin:
# cleanly, or, for a capture-start=off live checkout, under only its capture
# edits (report_capture_waiting).
fast_forward_clone() {
  local prune_mode=$1
  FF_CURRENT=no
  if ! git -C "$PROJ" remote get-url origin >/dev/null 2>&1; then
    echo "$label: skipped: no origin remote"
    return 0
  fi

  if ! fetch_with_packed_refs_lock_guard; then
    reason="fetch failed"
    if [ -n "$FETCH_OUTPUT" ]; then
      reason="$reason: $(first_line "$FETCH_OUTPUT")"
    fi
    echo "$label: skipped: $reason"
    return 0
  fi

  [ "$prune_mode" = no ] || prune_gone_branches || true

  DEFAULT=$(default_branch) || {
    echo "$label: skipped: cannot determine default branch"
    return 0
  }
  BASE="origin/$DEFAULT"
  if ! git -C "$PROJ" rev-parse --verify --quiet "$BASE^{commit}" >/dev/null; then
    echo "$label: skipped: $BASE does not exist"
    return 0
  fi

  cur=$(git -C "$PROJ" symbolic-ref --short HEAD 2>/dev/null || echo "")
  dirty=no
  [ -z "$(git -C "$PROJ" status --porcelain 2>/dev/null | head -1)" ] || dirty=yes
  recovered=no

  if [ "$cur" != "$DEFAULT" ]; then
    # Off the default branch. Auto-recover only the one unambiguously safe drift:
    # a clean, detached HEAD that holds no unique commits (it is an ancestor of
    # origin/<default>) and whose <default> branch is free to check out here.
    # Re-attaching to an already-published commit strands nothing, and the
    # fast-forward path below then catches the clone up. Anything else - a
    # non-default named branch, a detached HEAD with unique commits, a dirty tree,
    # or <default> already checked out elsewhere - may hold real work, so it is
    # reported loudly and left untouched.
    if [ -z "$cur" ] && [ "$dirty" = no ] \
        && git -C "$PROJ" merge-base --is-ancestor HEAD "$BASE" 2>/dev/null \
        && ! default_checked_out_elsewhere \
        && local_default_safe_for_recovery; then
      if ! git -C "$PROJ" checkout --quiet "$DEFAULT" 2>/dev/null; then
        report_stuck "$(stuck_state)"
        return 0
      fi
      recovered=yes
      cur=$DEFAULT
    else
      report_stuck "$(stuck_state)"
      return 0
    fi
  elif [ "$dirty" = yes ]; then
    # On the default branch but with uncommitted changes we must not disturb,
    # unless the capture command's own settle clears every one of them.
    settle_landed_capture
    if [ -n "$(git -C "$PROJ" status --porcelain 2>/dev/null | head -1)" ]; then
      if ff_target=$(interrupted_ff_target); then
        report_interrupted_ff "$ff_target"
        return 0
      fi
      capture_or_report_stuck
      return 0
    fi
  fi

  if ! git -C "$PROJ" rev-parse --verify --quiet "$DEFAULT^{commit}" >/dev/null; then
    echo "$label: skipped: local $DEFAULT does not exist"
    return 0
  fi

  local_rev=$(git -C "$PROJ" rev-parse "$DEFAULT") || {
    echo "$label: skipped: cannot read local $DEFAULT"
    return 0
  }
  remote_rev=$(git -C "$PROJ" rev-parse "$BASE") || {
    echo "$label: skipped: cannot read $BASE"
    return 0
  }
  if [ "$local_rev" = "$remote_rev" ]; then
    FF_CURRENT=yes
    if [ "$recovered" = yes ]; then
      echo "$label: recovered: re-attached $DEFAULT (already current)"
    else
      echo "$label: already current"
    fi
    return 0
  fi
  if ! git -C "$PROJ" merge-base --is-ancestor "$DEFAULT" "$BASE"; then
    report_stuck "diverged $DEFAULT"
    return 0
  fi

  before=$(git -C "$PROJ" rev-parse --short "$DEFAULT") || {
    echo "$label: skipped: cannot read local $DEFAULT"
    return 0
  }
  if ! run_fast_forward; then
    reason="fast-forward failed"
    if [ -n "$merge_output" ]; then
      reason="$reason: $(first_line "$merge_output")"
    fi
    echo "$label: skipped: $reason"
    return 0
  fi
  after=$(git -C "$PROJ" rev-parse --short "$DEFAULT") || {
    echo "$label: skipped: fast-forward completed but cannot read local $DEFAULT"
    return 0
  }
  FF_CURRENT=yes
  if [ "$recovered" = yes ]; then
    echo "$label: recovered: re-attached $DEFAULT, synced $before..$after"
  else
    echo "$label: synced $before..$after"
  fi
  return 0
}

# shellcheck disable=SC2088 # the case patterns match a literal ~/ prefix
expand_home() {
  case "$1" in
    '~') printf '%s\n' "$HOME" ;;
    '~/'*) printf '%s/%s\n' "$HOME" "${1#\~/}" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

# wait_for_lock_release <lock> <max-secs>: true once <lock> no longer exists,
# false when it still exists after waiting up to <max-secs>.
wait_for_lock_release() {
  local lock=$1 max=$2 waited=0
  while [ -e "$lock" ]; do
    [ "$waited" -lt "$max" ] || return 1
    sleep "$LIVE_LOCK_POLL_SECS"
    waited=$((waited + LIVE_LOCK_POLL_SECS))
  done
  return 0
}

# post_update_output_tail <file>: the last POST_UPDATE_TAIL_LINES non-blank
# lines of a post-update command's output, control characters removed, each
# cut to POST_UPDATE_TAIL_CHARS and joined with " / ", so the reason fits on
# the one STUCK line every relay reads.
post_update_output_tail() {
  local file=$1 line joined=""
  [ -f "$1" ] || return 0
  while IFS= read -r line; do
    [ -n "$joined" ] && joined="$joined / "
    joined="$joined$line"
  done < <(LC_ALL=C tr '\t\r' '  ' < "$file" | LC_ALL=C tr -d '\000-\010\013-\037\177' \
    | grep -v '^[[:space:]]*$' | tail -n "$POST_UPDATE_TAIL_LINES" \
    | LC_ALL=C cut -c "1-$POST_UPDATE_TAIL_CHARS")
  printf '%s\n' "$joined"
}

# post_update_still_running <running-file>: true while the process the file
# names is alive with the start stamp it recorded, so a reused pid never
# counts; sets RUNNING_PID and RUNNING_SINCE. The stamp is read in the C locale
# and UTC, so syncs started under different environments agree on it.
post_update_still_running() {
  local started now
  RUNNING_PID="" RUNNING_SINCE="" RUNNING_STARTED=""
  [ -f "$1" ] && { read -r RUNNING_PID RUNNING_SINCE; read -r started; } < "$1" 2>/dev/null && [ -n "$started" ] || return 1
  # macOS pads lstart with trailing blanks, which read already dropped.
  now=$(LC_ALL=C TZ=UTC0 ps -p "$RUNNING_PID" -o lstart= 2>/dev/null) || return 1
  now=${now%"${now##*[![:space:]]}"}
  [ "$now" = "$started" ] || return 1
  RUNNING_STARTED=$(fm_lock_path_mtime "$1" 2>/dev/null || true)
}

# post_update_running_by_pid_file <pid-file>: true while the pid <pid-file>
# holds is a live process that started no later than the file was written (one
# second of slack for ps and mtime rounding), so a pid reused after the run
# ended never counts; sets RUNNING_PID and RUNNING_SINCE, the file's write time.
post_update_running_by_pid_file() {
  local pid="" age written
  RUNNING_PID="" RUNNING_SINCE="" RUNNING_STARTED=""
  [ -n "$1" ] && [ -f "$1" ] || return 1
  read -r pid _ < "$1" 2>/dev/null || [ -n "$pid" ] || return 1
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  age=$(ps -p "$pid" -o etime= 2>/dev/null | LC_ALL=C awk 'NF == 1 {
      n = split($1, part, ":"); days = 0
      if (index(part[1], "-") > 0) { split(part[1], dh, "-"); days = dh[1]; part[1] = dh[2] }
      secs = 0; for (i = 1; i <= n; i++) secs = secs * 60 + part[i]
      print secs + days * 86400 }')
  case "$age" in ''|*[!0-9]*) return 1 ;; esac
  written=$(fm_lock_path_mtime "$1") || return 1
  case "$written" in ''|*[!0-9]*) return 1 ;; esac
  [ $(( $(date +%s) - age )) -le $((written + 1)) ] || return 1
  RUNNING_PID=$pid RUNNING_STARTED=$written
  RUNNING_SINCE=$(date -u -r "$written" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || date -u -d "@$written" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || RUNNING_SINCE=$written
}

# exec_recording_run <running-file> <command>: write this process's pid, start
# time and start stamp to <running-file>, then exec <command> as this same
# process. Not a background job: without job control bash starts one with
# SIGINT ignored, and a non-interactive shell cannot trap a signal ignored on entry.
exec_recording_run() {
  # shellcheck disable=SC2016 # $$, $1 and $2 expand in the new shell
  exec bash -c '{ printf "%s %s\n" "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      LC_ALL=C TZ=UTC0 ps -p "$$" -o lstart=; } > "$1.tmp.$$" 2>/dev/null && mv -f "$1.tmp.$$" "$1" 2>/dev/null
    exec bash -c "$2"' fm-post-update "$1" "$2"
}

# report_running_post_update: the "activating:" line for a run that is
# still alive (RUNNING_PID, RUNNING_SINCE, RUNNING_STARTED), or, once it has run
# longer than POST_UPDATE_STUCK_SECS, a STUCK line that names it and leaves it
# running. Its text stays the same while the run lasts, so it wakes once.
report_running_post_update() {
  local now
  now=$(date +%s)
  case "$RUNNING_STARTED" in
    ''|*[!0-9]*) ;;
    *)
      if [ $((now - RUNNING_STARTED)) -gt "$POST_UPDATE_STUCK_SECS" ]; then
        echo "$label: STUCK: post-update command still running (pid $RUNNING_PID, since $RUNNING_SINCE), past the $((POST_UPDATE_STUCK_SECS / 60))-minute bound; it is left running - needs attention"
        return 0
      fi
      ;;
  esac
  echo "$label: activating: post-update command already running (pid $RUNNING_PID, since $RUNNING_SINCE); the next sync runs it for $(git -C "$PROJ" rev-parse --short HEAD) if it still needs to"
}

# detach_launchd_ready: true when launchd can take a job: DETACH_LAUNCHCTL is
# set and not "none", runs, and reaches this user's gui domain; sets DETACH_UID.
detach_launchd_ready() {
  [ -n "$DETACH_LAUNCHCTL" ] && [ "$DETACH_LAUNCHCTL" != none ] || return 1
  command -v "$DETACH_LAUNCHCTL" >/dev/null 2>&1 || return 1
  DETACH_UID=$(id -u 2>/dev/null) || return 1
  "$DETACH_LAUNCHCTL" print "gui/$DETACH_UID" >/dev/null 2>&1
}

# detach_label <key>: this checkout's launchd job label.
detach_label() {
  local project
  project=$(printf '%s' "${label%% *}" | LC_ALL=C tr -c 'A-Za-z0-9.-' '-')
  printf '%s.%s.%s\n' "$DETACH_LABEL_PREFIX" "$project" "$(printf '%s' "$1" | cut -c1-12)"
}

# detach_launchd_pid <label>: the pid launchd runs for <label>, if any.
detach_launchd_pid() {
  local pid
  pid=$("$DETACH_LAUNCHCTL" print "gui/$DETACH_UID/$1" 2>/dev/null | awk '$1 == "pid" && $2 == "=" { print $3; exit }')
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$pid"
}

# detach_launchd_remove <label>: unload a finished one-shot, waiting up to 10s
# for launchd to let go of it; status 2, touching nothing, while it runs.
detach_launchd_remove() {
  local i=0
  "$DETACH_LAUNCHCTL" print "gui/$DETACH_UID/$1" >/dev/null 2>&1 || return 0
  # Never one that is still running: another sync may have just started it.
  ! detach_launchd_pid "$1" >/dev/null || return 2
  "$DETACH_LAUNCHCTL" bootout "gui/$DETACH_UID/$1" >/dev/null 2>&1 || true
  while "$DETACH_LAUNCHCTL" print "gui/$DETACH_UID/$1" >/dev/null 2>&1; do
    [ "$i" -lt 100 ] || return 1
    i=$((i + 1))
    sleep 0.1
  done
}

xml_escape() {
  local v=$1
  v=${v//&/&amp;}
  v=${v//</&lt;}
  v=${v//>/&gt;}
  printf '%s' "$v"
}

# detach_submit <record> <nonce> <head> <label>: start the runner for one
# detached post-update run: as the launchd one-shot <label> when launchd can
# take it, else in its own session (setsid where it exists, else its own
# process group under nohup). Sets DETACH_VIA to launchd or session; status 2
# when launchd is still running an earlier run of <label>.
detach_submit() {
  local record=$1 nonce=$2 head=$3 job=$4 runner arg plist removed=0
  runner="$SCRIPT_DIR/fm-live-post-update-job.sh"
  DETACH_VIA=""
  if detach_launchd_ready; then
    detach_launchd_remove "$job" || removed=$?
    [ "$removed" != 2 ] || return 2
  fi
  if [ "$removed" = 0 ] && detach_launchd_ready; then
    plist="$record.job.plist"
    {
      printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' \
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
        '<plist version="1.0">' '<dict>' '  <key>Label</key>'
      printf '  <string>%s</string>\n' "$(xml_escape "$job")"
      printf '%s\n' '  <key>ProgramArguments</key>' '  <array>'
      for arg in "$BASH" "$runner" "$record" "$nonce" "$head" "$proj_abs"; do
        printf '    <string>%s</string>\n' "$(xml_escape "$arg")"
      done
      printf '%s\n' '  </array>' '  <key>RunAtLoad</key>' '  <true/>' '  <key>KeepAlive</key>' '  <false/>' \
        '  <key>AbandonProcessGroup</key>' '  <true/>' '  <key>StandardOutPath</key>'
      printf '  <string>%s</string>\n' "$(xml_escape "$record.job.launchd.log")"
      printf '%s\n' '  <key>StandardErrorPath</key>'
      printf '  <string>%s</string>\n' "$(xml_escape "$record.job.launchd.log")"
      printf '%s\n' '</dict>' '</plist>'
    } > "$plist" 2>/dev/null \
      && "$DETACH_LAUNCHCTL" bootstrap "gui/$DETACH_UID" "$plist" >/dev/null 2>&1 \
      && DETACH_VIA=launchd && return 0
    echo "$label: launchd refused $job; starting the post-update command in its own session instead" >&2
  fi
  # A new session (setsid, or perl's POSIX::setsid after a fork where the tool
  # is missing, as on macOS), and the subshell's exit hands it to init, so no
  # group, session or process-tree kill of the sync reaches it; without either,
  # set -m and nohup still give it its own process group.
  # shellcheck disable=SC2016 # perl's own code, not shell expansions
  (cd / && if command -v setsid >/dev/null 2>&1; then
      setsid "$BASH" "$runner" "$record" "$nonce" "$head" "$proj_abs" </dev/null >"$record.job.launchd.log" 2>&1 &
    elif command -v perl >/dev/null 2>&1; then
      perl -MPOSIX -e 'exit 0 if fork; POSIX::setsid() >= 0 or die "setsid: $!"; exec @ARGV or die "exec: $!"' \
        "$BASH" "$runner" "$record" "$nonce" "$head" "$proj_abs" </dev/null >"$record.job.launchd.log" 2>&1 &
    else
      set -m
      nohup "$BASH" "$runner" "$record" "$nonce" "$head" "$proj_abs" </dev/null >"$record.job.launchd.log" 2>&1 &
    fi) || return 1
  DETACH_VIA=session
}

# detach_receipt <record> [<nonce>]: load the newest line of <record>.job, or
# the line of run <nonce>, into RECEIPT_HEAD and RECEIPT_RC;
# false when there is none.
detach_receipt() {
  local word line
  RECEIPT_HEAD="" RECEIPT_RC=""
  [ -f "$1.job" ] || return 1
  if [ -n "${2:-}" ]; then
    line=$(grep -F "finished $2 " "$1.job" 2>/dev/null | tail -n 1)
  else
    line=$(tail -n 1 "$1.job" 2>/dev/null)
  fi
  read -r word _ RECEIPT_HEAD RECEIPT_RC _ <<< "$line"
  [ "$word" = finished ] && [ -n "$RECEIPT_RC" ]
}

# detach_follow <record> <nonce>: wait for the run <nonce> to write its
# receipt, as long as it is alive; sets DETACH_RC, or DETACH_WHY when the run
# never started within DETACH_START_SECS or ended without a receipt (status
# 1). A run still alive past POST_UPDATE_STUCK_SECS is left going (status 2),
# so a hung run never holds the sync. A sync killed here leaves the run going;
# the next sync reads its receipt.
detach_follow() {
  local record=$1 nonce=$2 deadline
  DETACH_RC="" DETACH_WHY=""
  deadline=$(( $(date +%s) + DETACH_START_SECS ))
  while :; do
    if detach_receipt "$record" "$nonce"; then
      DETACH_RC=$RECEIPT_RC
      return 0
    fi
    if [ -f "$record.running" ]; then
      if post_update_still_running "$record.running"; then
        case "$RUNNING_STARTED" in
          ''|*[!0-9]*) ;;
          *) [ $(( $(date +%s) - RUNNING_STARTED )) -le "$POST_UPDATE_STUCK_SECS" ] || return 2 ;;
        esac
      else
        if detach_receipt "$record" "$nonce"; then
          DETACH_RC=$RECEIPT_RC
          return 0
        fi
        DETACH_WHY="ended without recording its exit"
        return 1
      fi
    elif [ "$(date +%s)" -ge "$deadline" ]; then
      DETACH_WHY="did not start within ${DETACH_START_SECS}s"
      return 1
    fi
    sleep "$DETACH_POLL_SECS"
  done
}

# detach_lock <record> <nonce>: take the checkout's launch reservation for run
# <nonce> (its nonce file names the one run allowed to start),
# <record>.job.lock, from before the job's files are written until its runner
# is up: the runner removes it once it has read them and written its running
# record, so it outlives a sync killed mid-launch and a second sync never
# rewrites them or starts a second run. The sync removes it only when its own
# launch fails. One older than DETACH_START_SECS is a launch that never
# started and is taken over. While it is held, sets DETACH_LEFT=yes and
# RUNNING_* for an "activating:" line, and is false.
detach_lock() {
  local since
  DETACH_LOCK="$1.job.lock"
  if mkdir "$DETACH_LOCK" 2>/dev/null; then
    echo "$2" > "$DETACH_LOCK/nonce" 2>/dev/null || true
    return 0
  fi
  since=$(fm_lock_path_mtime "$DETACH_LOCK" 2>/dev/null) || since=""
  case "$since" in
    ''|*[!0-9]*) ;;
    *)
      if [ $(( $(date +%s) - since )) -gt "$DETACH_START_SECS" ]; then
        rm -rf "$DETACH_LOCK"
        if mkdir "$DETACH_LOCK" 2>/dev/null; then
          echo "$2" > "$DETACH_LOCK/nonce" 2>/dev/null || true
          return 0
        fi
      fi
      ;;
  esac
  DETACH_LOCK=""
  RUNNING_PID=starting RUNNING_STARTED=$since DETACH_LEFT=yes
  RUNNING_SINCE=$(date -u -r "${since:-0}" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || date -u -d "@${since:-0}" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || RUNNING_SINCE=unknown
  return 1
}

detach_unlock() {
  [ -z "${DETACH_LOCK:-}" ] || rm -rf "$DETACH_LOCK" 2>/dev/null || true
  DETACH_LOCK=""
}

# run_detached_post_update <record> <command> <key>: one post-update=detached
# run, followed to its end; sets rc and output as the inline run does, output
# being the run's own log, which stays beside its record. Sets DETACH_LEFT=yes
# instead, with RUNNING_* naming the run, when the run is still going: an
# earlier one launchd still runs, or this one passed the bound; DETACH_DONE=yes
# when, under its lock, another sync's run turns out to have succeeded for HEAD.
run_detached_post_update() {
  local record=$1 cmd=$2 job nonce head submitted=0 followed=0
  DETACH_LEFT=no DETACH_DONE=no
  job=$(detach_label "$3")
  head=$(git -C "$PROJ" rev-parse HEAD 2>/dev/null) || head=unknown
  nonce="$(date +%s).$$.${RANDOM:-0}"
  output="$record.job.log"
  detach_lock "$record" "$nonce" || return 0
  # Checked again under the lock: another sync's run may have started, or
  # finished for this HEAD, since run_post_update looked.
  if post_update_still_running "$record.running"; then
    detach_unlock
    DETACH_LEFT=yes
    return 0
  fi
  if detach_receipt "$record" && [ "$RECEIPT_HEAD" = "$head" ] && [ "$RECEIPT_RC" = 0 ]; then
    detach_unlock
    DETACH_DONE=yes
    return 0
  fi
  rm -f "$record.running" "$record.job.env"
  if ! printf '%s\n' "$cmd" > "$record.job.cmd" 2>/dev/null \
      || ! (umask 077 && export -p > "$record.job.env") 2>/dev/null; then
    submitted=1
  else
    detach_submit "$record" "$nonce" "$head" "$job" || submitted=$?
  fi
  if [ "$submitted" = 2 ]; then
    detach_unlock
    rm -f "$record.job.env"
    RUNNING_PID=$(detach_launchd_pid "$job") || RUNNING_PID=unknown
    RUNNING_STARTED=$(fm_lock_path_mtime "$record.job.plist" 2>/dev/null) || RUNNING_STARTED=""
    RUNNING_SINCE="its launchd start" DETACH_LEFT=yes
    return 0
  fi
  if [ "$submitted" != 0 ]; then
    detach_unlock
    rm -f "$record.job.env"
    printf 'fm-fleet-sync: could not submit the detached post-update run\n' > "$output" 2>/dev/null || output=/dev/null
    rc=125
    return 0
  fi
  # The runner releases the reservation once it is up; this sync drops it only
  # when the run never started.
  DETACH_LOCK=""
  detach_follow "$record" "$nonce" || followed=$?
  [ "$followed" != 1 ] || [ -e "$record.running" ] || rm -rf "$record.job.lock"
  if [ "$followed" = 2 ]; then
    DETACH_LEFT=yes
    return 0
  fi
  if [ "$followed" = 0 ]; then
    rc=$DETACH_RC
  else
    rm -f "$record.job.env"
    printf 'fm-fleet-sync: the detached post-update run (%s %s) %s; see %s\n' "$DETACH_VIA" "$job" "$DETACH_WHY" "$record.job.launchd.log" >> "$output" 2>/dev/null || true
    rc=125
  fi
  [ "$DETACH_VIA" != launchd ] || { detach_launchd_remove "$job" || true; rm -f "$record.job.plist"; }
}

# run_post_update <command> <fast-forwarded yes|no>: run the entry's post-update
# command when the checkout's HEAD differs from the commit the command last
# succeeded for (see the header), recording HEAD after a success. Under
# post-update=detached it first takes a finished detached run's successful
# receipt for this HEAD as that success, and runs the command detached.
run_post_update() {
  local cmd=$1 moved=$2 key record head recorded="" rc=0 output tail
  head=$(git -C "$PROJ" rev-parse HEAD 2>/dev/null) || return 0
  key=$(live_record_key) || return 0
  record="$LIVE_RECORDS/$key"
  [ ! -f "$record" ] || recorded=$(sed -n 1p "$record" 2>/dev/null)
  if [ -n "$recorded" ] && [ "$recorded" = "$head" ]; then
    return 0
  fi
  if post_update_still_running "$record.running" || post_update_running_by_pid_file "$RUNNING_PID_FILE"; then
    # A first sighting this sync fast-forwarded still owes a run, so leave a
    # record that matches no commit rather than none.
    [ -n "$recorded" ] || [ "$moved" = no ] || write_live_record "$record" pending
    report_running_post_update
    return 0
  fi
  if [ "$POST_UPDATE_MODE" = detached ] && detach_receipt "$record" \
      && [ "$RECEIPT_HEAD" = "$head" ] && [ "$RECEIPT_RC" = 0 ]; then
    # A run whose sync was killed while following it finished for this HEAD.
    write_live_record "$record" "$head"
    if detach_launchd_ready; then detach_launchd_remove "$(detach_label "$key")" || true; fi
    echo "$label: post-update command ran at $(git -C "$PROJ" rev-parse --short HEAD) (detached run, log $record.job.log)"
    return 0
  fi
  if [ -z "$recorded" ] && [ "$moved" = no ]; then
    write_live_record "$record" "$head"
    return 0
  fi
  mkdir -p "$LIVE_RECORDS" 2>/dev/null || true
  # A sync killed during the run must not leave a first sighting with no
  # record, which the next sync would seed as already deployed.
  [ -n "$recorded" ] || write_live_record "$record" pending
  if [ "$POST_UPDATE_MODE" = detached ]; then
    run_detached_post_update "$record" "$cmd" "$key"
    if [ "$DETACH_LEFT" = yes ]; then
      report_running_post_update
      return 0
    fi
    if [ "$DETACH_DONE" = yes ]; then
      write_live_record "$record" "$head"
      echo "$label: post-update command ran at $(git -C "$PROJ" rev-parse --short HEAD) (detached run, log $record.job.log)"
      return 0
    fi
  else
    # The command's output still reaches stderr, but it is also captured so a
    # failure carries its reason on stdout: bootstrap and the scheduled sync keep
    # only stdout's STUCK line.
    output=$(mktemp "${TMPDIR:-/tmp}/fm-fleet-sync-post-update.XXXXXX" 2>/dev/null) || output=/dev/null
    (cd "$PROJ" && exec_recording_run "$record.running" "$cmd") </dev/null >"$output" 2>&1 || rc=$?
    rm -f "$record.running"
  fi
  [ "$output" = /dev/null ] || cat "$output" >&2 || true
  if [ "$rc" -ne 0 ]; then
    tail=$(post_update_output_tail "$output")
    echo "$label: STUCK: post-update command failed (exit $rc) at $(git -C "$PROJ" rev-parse --short HEAD); the next sync retries it - needs attention${tail:+; last output: $tail}"
    [ "$output" = /dev/null ] || [ "$POST_UPDATE_MODE" = detached ] || rm -f "$output"
    return 0
  fi
  [ "$output" = /dev/null ] || [ "$POST_UPDATE_MODE" = detached ] || rm -f "$output"
  write_live_record "$record" "$head"
  echo "$label: post-update command ran at $(git -C "$PROJ" rev-parse --short HEAD)"
}

# live_record_key: the name of the current checkout's records under
# state/live-checkouts/.
live_record_key() {
  printf '%s' "$proj_abs" | git hash-object --stdin
}

write_live_record() {
  local record=$1 head=$2 tmp
  mkdir -p "$LIVE_RECORDS" 2>/dev/null || return 0
  tmp="$record.tmp.$$"
  if ! { printf '%s\n' "$head" > "$tmp" && mv -f "$tmp" "$record"; } 2>/dev/null; then
    rm -f "$tmp"
  fi
}

# sync_live_checkout <project> <path> <lock> <capture> <command> <lock-wait-secs> <pid-file> <capture-start> <post-update-mode>
sync_live_checkout() {
  local project=$1 path=$2 lock=$3 capture=$4 cmd=$5 wait_secs=$6 self before moved key
  CAPTURE_START=${8:-sync}
  POST_UPDATE_MODE=${9:-inline}
  PROJ=$(expand_home "$path")
  RUNNING_PID_FILE=""
  [ -z "$7" ] || RUNNING_PID_FILE=$(expand_home "$7")
  label="$project live $path"
  CAPTURE_DIR="" CAPTURE_CMD=""
  if [ -n "$capture" ]; then
    CAPTURE_DIR=${capture%%:*}
    CAPTURE_DIR=${CAPTURE_DIR#./}
    CAPTURE_DIR="${CAPTURE_DIR%/}/"
    CAPTURE_CMD=$(expand_home "${capture#*:}")
    case "$CAPTURE_CMD" in */*) ;; *) CAPTURE_CMD="./$CAPTURE_CMD" ;; esac
  fi
  if [ ! -d "$PROJ" ]; then
    echo "$label: skipped: not a directory"
    return 0
  fi
  require_clone_root || return 0
  for self in "$FM_ROOT" "$FM_HOME"; do
    if [ "$proj_abs" = "$(cd "$self" 2>/dev/null && pwd -P)" ]; then
      echo "$label: skipped: this is the firstmate home; update it through /updatefirstmate"
      return 0
    fi
  done
  if [ -n "$lock" ]; then
    lock=$(expand_home "$lock")
    if ! wait_for_lock_release "$lock" "$wait_secs"; then
      echo "$label: skipped: busy: $lock is held; rerun bin/fm-fleet-sync.sh $project after it clears"
      return 0
    fi
  fi
  if [ -n "$CAPTURE_CMD" ] && [ "$SETTLE_CAPTURE" = 1 ]; then
    settle_capture || true
  fi
  if [ -n "$CAPTURE_CMD" ] && capture_running; then
    echo "$label: skipped: busy: $CAPTURE_CMD is still running (log $CAPTURE_RECORD.log); the next sync retries"
    return 0
  fi
  before=$(git -C "$PROJ" rev-parse HEAD 2>/dev/null) || before=""
  fast_forward_clone no
  [ "$FF_CURRENT" = yes ] || return 0
  [ -n "$cmd" ] || return 0
  if [ "$(git -C "$PROJ" rev-parse HEAD 2>/dev/null)" = "$before" ]; then
    moved=no
  else
    moved=yes
  fi
  if [ "$FF_TERM_PENDING" -ne 0 ]; then
    # A TERM deferred by the fast-forward ends the run before the post-update.
    # A first sighting that moved leaves a record no commit matches, so the
    # next sync still runs it (run_post_update's own rule).
    key=$(live_record_key) || exit 143
    [ -f "$LIVE_RECORDS/$key" ] || [ "$moved" = no ] || write_live_record "$LIVE_RECORDS/$key" pending
    exit 143
  fi
  run_post_update "$cmd" "$moved"
}

# report_live_expect: the "live check:" line for the checkout
# sync_live_checkout just handled (see FM_FLEET_SYNC_EXPECT above).
report_live_expect() {
  local want=$LIVE_EXPECT head top
  if ! [[ "$want" =~ ^[0-9a-f]{40}$ ]]; then
    echo "live check: $label: NOT LIVE: the merge commit is unknown, so nothing could be compared"
    return 0
  fi
  # As require_clone_root: a plain directory answers for its enclosing clone.
  top=$(git -C "$PROJ" rev-parse --show-toplevel 2>/dev/null) || top=""
  if [ -z "$top" ] || ! [ "$top" -ef "$PROJ" ]; then
    echo "live check: $label: NOT LIVE: not the root of a clone"
    return 0
  fi
  head=$(git -C "$PROJ" rev-parse HEAD 2>/dev/null) || head=""
  if [ -z "$head" ] || ! git -C "$PROJ" merge-base --is-ancestor "$want" "$head" 2>/dev/null; then
    echo "live check: $label: NOT LIVE: HEAD ${head:-unreadable} does not contain $want"
    return 0
  fi
  echo "live check: $label: holds $want"
}

# sync_live_checkouts <project-or-empty> <lock-wait-secs>: sync the configured
# live checkouts for one project, or every entry when the project is empty.
sync_live_checkouts() {
  local only=$1 wait_secs=$2 line project path lock capture capture_start running post_update cmd rest token n=0
  [ -f "$LIVE_CHECKOUTS_FILE" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line=${line#"${line%%[![:space:]]*}"}
    case "$line" in ''|'#'*) continue ;; esac
    project=${line%%[[:space:]]*}
    rest=${line#"$project"}
    rest=${rest#"${rest%%[![:space:]]*}"}
    path=${rest%%[[:space:]]*}
    rest=${rest#"$path"}
    rest=${rest#"${rest%%[![:space:]]*}"}
    if [ -z "$path" ]; then
      echo "live-checkouts: skipped: line $n names no path"
      continue
    fi
    [ -z "$only" ] || [ "$project" = "$only" ] || continue
    # The entry can have changed since plain_live_entries read it.
    if [ -n "$only" ] && [ -n "$LIVE_EXPECT" ] && [ -n "$rest" ]; then
      echo "live check: $project live $path: not synced: its entry is no longer just a project and a path, so it was left untouched"
      continue
    fi
    lock="" capture="" capture_start="" running="" post_update=""
    while :; do
      token=${rest%%[[:space:]]*}
      case "$token" in
        lock=*) lock=${token#lock=} ;;
        capture=*) capture=${token#capture=} ;;
        capture-start=*) capture_start=${token#capture-start=} ;;
        running=*) running=${token#running=} ;;
        post-update=*) post_update=${token#post-update=} ;;
        *) break ;;
      esac
      rest=${rest#"$token"}
      rest=${rest#"${rest%%[![:space:]]*}"}
    done
    case "$capture" in
      ''|[!:/]*:[!:]*) ;;
      *) capture=bad ;;
    esac
    case "${capture%%:*}" in ./|.|bad) capture=bad ;; esac
    if [ "$capture" = bad ]; then
      echo "live-checkouts: skipped: line $n capture= wants <dir>/:<command> with <dir> inside the checkout"
      continue
    fi
    case "$capture_start" in
      ''|off|sync) ;;
      *)
        echo "live-checkouts: skipped: line $n capture-start= wants off or sync"
        continue
        ;;
    esac
    case "$post_update" in
      ''|inline|detached) ;;
      *)
        echo "live-checkouts: skipped: line $n post-update= wants inline or detached"
        continue
        ;;
    esac
    if [ -n "$capture_start" ] && [ -z "$capture" ]; then
      echo "live-checkouts: skipped: line $n capture-start= needs a capture= entry"
      continue
    fi
    cmd=$rest
    sync_live_checkout "$project" "$path" "$lock" "$capture" "$cmd" "$wait_secs" "$running" "$capture_start" "$post_update"
    [ -z "$only" ] || [ -z "$LIVE_EXPECT" ] || report_live_expect
    # A TERM deferred by this checkout's fast-forward ends the run before the
    # next one, as after a project (see run_fast_forward); a checkout with a
    # post-update command already exited before running it.
    [ "$FF_TERM_PENDING" -eq 0 ] || exit 143
  done < "$LIVE_CHECKOUTS_FILE"
}

# plain_live_entries <project>: whether the project has a live-checkouts entry
# and each of them is only a project and a path.
plain_live_entries() {
  [ -f "$LIVE_CHECKOUTS_FILE" ] || return 1
  awk -v project="$1" '
    $1 == project { n++; if (NF != 2) other = 1 }
    END { exit !(n && !other) }
  ' "$LIVE_CHECKOUTS_FILE"
}

if [ $# -eq 1 ]; then
  if [ -n "$LIVE_EXPECT" ]; then
    expect_dir=$(resolve_project_arg "$1")
    if ! plain_live_entries "${expect_dir##*/}"; then
      echo "live check: ${expect_dir##*/}: not synced: only a project whose live-checkouts entries are each just a project and a path is synced by a merge"
      exit 3
    fi
  fi
  sync_project "$(resolve_project_arg "$1")"
  [ "$FF_TERM_PENDING" -eq 0 ] || exit 143
  sync_live_checkouts "$(project_label)" "$LIVE_LOCK_WAIT_SECS"
  exit 0
fi

if [ ! -d "$PROJECTS" ]; then
  sync_live_checkouts "" 0
  exit 0
fi
for proj in "$PROJECTS"/*; do
  [ -e "$proj" ] || continue
  [ -d "$proj" ] || continue
  # Per-clone elapsed, so a fleet refresh that runs long names WHICH clone cost
  # the time instead of only its total. Recording is a no-op unless the deferred
  # network stage asked for it.
  __fm_timing_stamp=$(fm_timing_now_ms)
  sync_project "$proj"
  fm_timing_record clone sync "$__fm_timing_stamp" "$(basename "$proj")"
  [ "$FF_TERM_PENDING" -eq 0 ] || exit 143
done
sync_live_checkouts "" 0

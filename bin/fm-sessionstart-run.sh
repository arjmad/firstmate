#!/usr/bin/env bash
# Session-open entry point for harnesses that RUN the digest instead of asking
# the agent to. It is the one command those harnesses' session-open adapters
# invoke, and it decides, from the session-open source, whether this open needs
# the full digest, a context re-emit, or nothing at all.
#
# Why running beats nudging: bin/fm-sessionstart-nudge.sh can only ASK the agent
# to take the helm, and an agent can defer that, including when a first-command
# skill has its own read-only path. When the native adapter injects this
# command's stdout into model context, running the digest here removes that
# discretion - the helm is taken before the model's first turn, whatever the
# first turn is.
#
# Usage: fm-sessionstart-run.sh [--source <source>] [--pi-prerequisite] [--claude]
#   --source  The harness's own session-open source. When omitted, the source is
#             read from a Claude/Codex-shaped JSON hook payload on stdin
#             (the `source` field). An unreadable or unrecognized source is
#             treated as `startup`, because taking the helm redundantly is
#             cheap and idempotent while not taking it is the whole bug.
#   --pi-prerequisite
#             Internal Pi extension mode. An intentional gate/scope stand-down
#             exits 3 so provider preflight can distinguish it from an eligible
#             native attempt that settled without output. Every ordinary hook
#             invocation retains the always-zero compatibility contract below.
#   --claude  Supplied only by the tracked .claude/settings.json entry. When the
#             payload carries a session_id, the digest is saved to
#             state/.digest-read/<session>.txt before it is printed, and
#             bin/fm-digest-read-check.sh arms its forced read when the digest
#             is too large for Claude Code to show inline (fork patch,
#             docs/fork-decisions/2026-11-07-forced-digest-read.md). The
#             supervision operating instructions are saved beside it as
#             <session>.supervision.md, the digest prints their short form, and
#             a full start (not a re-emit) arms a forced read of that copy too,
#             whatever the digest's size (fork patch,
#             docs/fork-decisions/2026-11-28-short-reemit-and-supervision-pointer.md).
#
# Source routing (see docs/sessionstart-nudge.md for the per-harness names):
#   startup, new            full digest - this process has not taken the helm
#   clear, compact          `--reemit` digest only when this lock owner recorded
#                           a completed full startup; otherwise a full digest,
#                           so a startup killed mid-sweep is finished first
#   resume, reload, fork    delegate to the nudge wrapper. Prior context is
#                           restored on these, so re-running is redundant when
#                           this process still holds the lock (the nudge stays
#                           silent) and a plain instruction is enough when a new
#                           process resumed an old session (the nudge fires).
#
# Every ordinary transport path exits 0, exactly like the nudge wrapper: a
# Claude SessionStart exit 2 blocks session initialization, so a failed session
# start must reach the agent as digest text it can act on, never as a refusal to
# open the session. The internal Pi prerequisite's silent exit 3 never reaches a
# harness hook; it only distinguishes intentional ineligibility before provider
# preflight. A lock another live session holds and a truncated digest are
# reported inside the digest, while broken GitHub auth arrives through the
# deferred network result inline or as a wake, for exactly that reason.
# A fresh clone has no gitignored state dir yet; a root that otherwise
# qualifies as primary gets one created here before the scope check runs, so
# the first session takes the helm without a manual `mkdir state`.
set -u

case "${1:-}" in
  -h|--help) awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"; exit 0 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
COMPLETION_FILE="$STATE/.session-start-complete"

# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-hook-host-lib.sh
. "$SCRIPT_DIR/fm-hook-host-lib.sh"

SOURCE=
PI_PREREQUISITE=0
CLAUDE_HOST=0
SESSION_ID=
while [ $# -gt 0 ]; do
  case "$1" in
    --source)
      SOURCE=${2:-}
      # A bare trailing --source leaves the source empty rather than aborting,
      # so a malformed call still falls through to taking the helm.
      if [ $# -ge 2 ]; then shift 2; else shift; fi
      ;;
    --source=*) SOURCE=${1#--source=}; shift ;;
    --pi-prerequisite) PI_PREREQUISITE=1; shift ;;
    --claude) CLAUDE_HOST=1; shift ;;
    *) shift ;;
  esac
done

stand_down() {
  if [ "$PI_PREREQUISITE" = 1 ]; then
    exit 3
  fi
  exit 0
}

# The same two eligibility owners the nudge wrapper uses, so a no-mistakes gate
# agent and an unmarked task worktree can never run a session start for a home
# they do not own. Pi's preflight-only status preserves that intentional silence
# without mistaking it for a failed eligible attempt that needs the manual nudge.
fm_is_gate_agent "$FM_ROOT" && stand_down
if [ ! -d "$STATE" ] && fm_primary_root_matches "$FM_ROOT"; then
  if ! MKDIR_ERR=$(mkdir -p "$STATE" 2>&1); then
    printf 'fm-sessionstart-run: startup could not create the state directory %s: %s\n' \
      "$STATE" "${MKDIR_ERR##*: }" >&2
    stand_down
  fi
fi
fm_primary_scope_matches "$FM_ROOT" "$STATE" || stand_down

session_start_completed() {
  local lock_pid completion_pid
  [ -f "$STATE/.lock" ] && [ ! -L "$STATE/.lock" ] || return 1
  [ -f "$COMPLETION_FILE" ] && [ ! -L "$COMPLETION_FILE" ] || return 1
  fm_session_lock_owned_by_self "$STATE" || return 1
  lock_pid=$(cat "$STATE/.lock" 2>/dev/null) || return 1
  completion_pid=$(cat "$COMPLETION_FILE" 2>/dev/null) || return 1
  fm_session_pid_valid "$lock_pid" || return 1
  [ "$completion_pid" = "$lock_pid" ]
}

if [ -z "$SOURCE" ] && [ ! -t 0 ]; then
  # Claude and Codex both deliver a JSON SessionStart payload on stdin whose
  # `source` field carries startup|resume|clear|compact. Parsed without jq so a
  # host missing it still gets correct routing rather than silent full runs.
  # A terminal stdin is skipped outright: a hook always pipes its payload, and
  # an operator running this by hand must not be left waiting on a read.
  # Splitting on the quote character finds the FIRST "source" key and its value
  # without depending on greedy-regex luck, and it cannot mistake a string VALUE
  # of "source" for the key, because only a key is followed by a bare colon.
  PAYLOAD=$(cat 2>/dev/null || true)
  # Cursor loads the tracked Claude settings as well as its own registration,
  # so a Cursor-delivered payload here is the duplicate: bin/fm-sessionstart-
  # cursor.sh already owns that session open and calls this wrapper with an
  # explicit --source and no payload. Running twice would take the helm twice
  # and repeat every startup sweep.
  if fm_hook_payload_is_foreign_host "$PAYLOAD"; then
    exit 0
  fi
  SOURCE=$(printf '%s' "$PAYLOAD" | awk '
    BEGIN { RS = "\"" }
    seen == 2 { print; exit }
    seen == 1 && $0 ~ /^[[:space:]]*:[[:space:]]*$/ { seen = 2; next }
    seen == 1 { seen = 0 }
    $0 == "source" { seen = 1 }
  ')
  if [ "$CLAUDE_HOST" = 1 ] && command -v jq >/dev/null 2>&1; then
    SESSION_ID=$(printf '%s' "$PAYLOAD" | jq -r '.session_id // empty' 2>/dev/null || true)
  fi
fi

# run_digest <args...>: run the digest to stdout. A Claude session with a usable
# session id gets it saved first, printed from the saved copy, and its forced
# read armed; any failure to save falls back to printing it directly.
run_digest() {
  local dir copy out supervision arg reemit=0
  for arg in "$@"; do
    [ "$arg" != --reemit ] || reemit=1
  done
  case "$SESSION_ID" in
    ''|*[!A-Za-z0-9_-]*) "$SCRIPT_DIR/fm-session-start.sh" "$@" || true; return 0 ;;
  esac
  dir="$STATE/.digest-read"
  copy="$dir/$SESSION_ID.txt"
  # The supervision operating instructions are saved beside the digest, which
  # then prints only their short form; a full start forces their read below. A
  # copy left from an earlier digest of this session is removed first, so only
  # a copy this digest wrote can arm the gate.
  supervision="$dir/$SESSION_ID.supervision.md"
  # The digest is written to a partial file and renamed onto the copy its cue
  # names only once it is complete, so a reader of the saved copies, such as
  # bin/fm-startup-memory-budget.sh report, never measures one still being
  # written.
  out="$dir/.$SESSION_ID.partial"
  if ! mkdir -p "$dir" 2>/dev/null || ! : > "$out" 2>/dev/null \
    || ! rm -f "$supervision" 2>/dev/null; then
    "$SCRIPT_DIR/fm-session-start.sh" "$@" || true
    return 0
  fi
  FM_SESSION_START_DIGEST_COPY="$copy" FM_SESSION_START_SUPERVISION_COPY="$supervision" \
    "$SCRIPT_DIR/fm-session-start.sh" "$@" > "$out" || true
  if ! mv -f "$out" "$copy" 2>/dev/null; then
    # Unpublished, so nothing arms: the check fails open on a missing copy.
    cat "$out"
    rm -f "$out" 2>/dev/null || true
    return 0
  fi
  cat "$copy"
  # A compaction re-emit overwrites the copy, so a full start is also kept
  # beside it for bin/fm-startup-memory-budget.sh report.
  [ "$reemit" -eq 1 ] || { cp -f "$copy" "$out" && mv -f "$out" "$dir/$SESSION_ID.full.txt"; } 2>/dev/null \
    || rm -f "$out" 2>/dev/null || true
  if [ "$reemit" -eq 0 ] && [ -s "$supervision" ]; then
    "$SCRIPT_DIR/fm-digest-read-check.sh" arm "$SESSION_ID" "$copy" "$supervision" >/dev/null 2>&1 || true
  else
    "$SCRIPT_DIR/fm-digest-read-check.sh" arm "$SESSION_ID" "$copy" >/dev/null 2>&1 || true
  fi
}

# Claude Code hands SessionStart hooks a CLAUDE_ENV_FILE whose lines run before
# every later Bash command of the session, so exporting this home there lets
# the helm's fm-send/fm-control/fm-captain-hold calls satisfy their explicit
# FM_HOME refusal without a hand-typed prefix. Only a session that passed the
# primary scope check above reaches this, so a task worker keeps the FM_HOME
# its launch set. The single-quoted plain assignment is the shape Claude Code
# also copies into PowerShell commands; a home path holding a quote is skipped
# rather than written in a form that shape cannot carry.
fm_export_home_to_claude_env() {
  local line
  [ -n "${CLAUDE_ENV_FILE:-}" ] || return 0
  case "$FM_HOME" in /*) ;; *) return 0 ;; esac
  case "$FM_HOME" in *"'"*) return 0 ;; esac
  line="export FM_HOME='$FM_HOME'"
  if [ -f "$CLAUDE_ENV_FILE" ] && grep -qxF -- "$line" "$CLAUDE_ENV_FILE" 2>/dev/null; then
    return 0
  fi
  { printf '%s\n' "$line" >> "$CLAUDE_ENV_FILE"; } 2>/dev/null || true
}
fm_export_home_to_claude_env

case "$SOURCE" in
  resume|reload|fork)
    exec "$SCRIPT_DIR/fm-sessionstart-nudge.sh"
    ;;
  clear|compact)
    if session_start_completed; then
      run_digest --reemit --source "$SOURCE"
    else
      run_digest --source "$SOURCE"
    fi
    ;;
  *)
    run_digest --source "$SOURCE"
    ;;
esac
exit 0

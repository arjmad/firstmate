#!/usr/bin/env bash
# fm-inbox.sh - the captain's out-of-band capture surface.
#
# Solves three DIFFERENT problems with three different mechanisms, because they
# are not the same problem:
#
#   note    Queue an idea for firstmate while firstmate is mid-turn and cannot
#           answer. Writes a durable record and appends ONE `check` wake, so the
#           note survives a crash and is presented at firstmate's next drain.
#           `announce` may append that same wake for an already-saved note, and
#           `rewake-due` appends it again once a day while the note stays
#           unacknowledged. These three are the only subcommands that touch
#           firstmate's wake queue.
#   say     Same as `note`, but the body comes from spoken audio on stdin.
#           Speech is an INPUT METHOD here, not an architecture: it transcribes
#           and then takes exactly the `note` path.
#   status  Answer "what is happening" from durable records ONLY. Reads no
#           network and appends NO wake, so it never interrupts work and is safe
#           to run in a loop.
#   ask     Answer a side question with a one-shot model call that never touches
#           firstmate, the backlog, or the wake queue. A side question is not
#           fleet work and must not become fleet work.
#
# Usage:
#   fm-inbox.sh note [--request-id <id>] [--json] [--acknowledged] [--no-action]
#                [--alert-key <key> [--alert-clear]] [--] <text>...
#   fm-inbox.sh note [...the same flags...] -   (body from stdin)
#   fm-inbox.sh announce [--json] [--why <text>] <id>
#   fm-inbox.sh reply [--json] [--] <id> <text>... | reply [--json] <id> -
#   fm-inbox.sh close-reply <item-id> done|removed [--pr <url>] [--report <path>]
#                [--note <text>] [--reason <text>] [--superseded-by <id>]
#   fm-inbox.sh close-handed-off
#   fm-inbox.sh handed-in [--if-open] <row-id> [<parent-id>...]
#   fm-inbox.sh receipts [--after <cursor>] [--all-pending] [--all-handled] [--all-replies]
#   fm-inbox.sh ready
#   fm-inbox.sh say  [<file.wav>]       (default: audio on stdin)
#   fm-inbox.sh status
#   fm-inbox.sh ask  <question>...
#   fm-inbox.sh list
#   fm-inbox.sh drain [--ack <id>...]
#   fm-inbox.sh unread [--json]
#   fm-inbox.sh rewake-due
#
# `note --request-id` is the idempotent capture path: a repeat of the same
# request id returns the original note instead of creating a second one, and
# prints `replay` (or JSON `"outcome":"replay"`) so a first submission and a
# retry are distinguishable. The binding is recorded before announcement, so a
# crash between save and wake still replays the original note. Without
# --request-id the historical one-note-per-call behaviour is unchanged.
# `note --acknowledged` saves the note straight into handled/ and appends no
# wake: a record for firstmate's history that needs no turn, such as a relay
# confirming it passed an answer on.
#
# NO-ACTION NOTES (fork patch, docs/fork-decisions/2026-11-28-no-action-inbox-notes.md).
# This header owns the marker contract. A producer marks a note in its header,
# never in its prose: the body is never read for it, because a routine-looking
# body can carry what the captain must hear.
#   --no-action          header `no_action=1`: the producer computed, for this
#                        run, that the note needs no firstmate action.
#   --alert-key <key>    header `alert_key=<key>` (1-128 of A-Za-z0-9._:-, not
#                        starting with a dot): the alert this note repeats.
#   --alert-clear        header `alert_clear=1`, with --alert-key: the alert
#                        has cleared. Saving it closes the key.
# A pending note is acknowledged silently, with no wake, only when one holds:
#   - it carries no_action=1;
#   - its alert key is OPEN and it is not a clear: firstmate acknowledged an
#     earlier note with that key through `drain --ack` (which opens the key,
#     state/inbox/.alerts/<key>) less than 24 hours ago, and that note was
#     raised after the key's newest clear note (state/inbox/.alerts/.cleared/<key>
#     holds the clear's capture epoch, the leading part of its note id), so
#     acknowledging an alert older than its clear opens nothing.
#     A silent acknowledgement never opens or extends a key, so a still-firing
#     alert reaches firstmate again at least once a day, and a repeat that
#     arrives before firstmate acknowledged the first note wakes as usual.
# and the routine outcome it records reaches main's next drain: no away record
# exists, jq is installed, the session lock's holder is alive, its process
# ancestry names a non-Pi harness, and this home runs the supervision host for
# it (fm_supervision_host_enabled), which is where bin/fm-wake-drain.sh prints
# BRANCH OUTCOMES, ROUTINE. Clears, drain --ack's opening, and a repeat's final
# check run under the wake-queue lock, and a clear that cannot be recorded is
# announced. The
# silent acknowledgement first appends one visible routine row (task
# captain-inbox) to bin/fm-branch-outcome.sh's store, then moves the note to
# handled/. Any failed step, an unprovable gate, or an older firstmate that
# reads the flags as body text announces the note exactly as before.
# `announce` repairs the wake for an already-saved note without creating another;
# --why puts one line of context ahead of the note's summary in that wake.
# A plain `note` (no --request-id or --json) that `bin/fm-capture-autoland.sh
# take` claims, an opted-in green skill-capture note, is not announced: its
# lander lands and acknowledges it, or announces it with --why when that fails.
# A note already acknowledged (in handled/) gets no wake from `announce` or a
# request-id replay; both report it as acknowledged and exit 0.
# It refuses a note whose announcement state is UNKNOWN: a note written before
# this home tracked announcement markers already appended its own wake at
# creation, and there is no record to prove it, so announcing it again would be
# the duplicate wake this contract exists to remove. Notes written from here on
# carry `announce_marker=1`, which is what makes a missing marker mean "not
# announced" rather than "not known". Receipts report that state as null.
# A note body is text, not options: only the flags above are parsed, anything
# else starting with `--` begins the body, and `--` ends option parsing.
# Human `note`/`list`/`drain` output and exit conventions stay as they were when
# those flags are omitted: a saved note whose wake fails still exits 1. With
# --request-id or --json, a saved-but-unannounced note exits 3 so a caller can
# tell it from a genuine failure (exit 1, nothing saved) and repair rather than
# enqueue again.
# note and announce wait at most FM_INBOX_ANNOUNCE_LOCK_TIMEOUT seconds in all
# (default 20, under a 30-second caller timeout) for the wake-queue lock, so a
# live but stalled holder leaves the note saved but unannounced, naming that
# holder, instead of holding the caller; a dead holder is reclaimed as usual.
# Such a note is repaired by `announce` or a request-id replay, and otherwise
# re-woken by `rewake-due` like any unacknowledged note.
# `receipts` is the bounded JSON view of pending and handled notes, their
# acknowledgement, announcement, and any recorded reply. Default bounds omit
# rather than implying the first page is everything; omitted[] names the
# surface and how to reveal it, the same convention as fm-bearings-snapshot.sh.
# `reply` is how the primary publishes its actual answer against a note id.
# Each reply is stamped with a durable per-home sequence, so the receipts cursor
# is a strict total order and two replies recorded in the same second are both
# readable. One reply per note: a second one is refused. A sender finds its
# reply through the request id it noted under, so a reply on a note with none
# adds a line saying such a sender cannot find it.
# `close-reply` is the scripted reply a backlog close writes: bin/fm-tasks-axi.sh
# `done`/`rm` and the teardown close call it with the row id and the close's own
# links, and when the row has a handoff note (request id handoff:<item-id>) with
# no reply yet it records "Done ..." with the links, or "Removed ..." with the
# reason. No handoff note, or one already answered, is a silent no-op.
# In a secondmate home the same close also reports the close of a row the
# parent handed to it, which `handed-in` records (the HANDED-IN ROWS section
# owns both).
# `close-handed-off` closes the forwarding row bin/fm-backlog-handoff.sh left for
# a row it moved to a secondmate, which writes that same reply, from the
# report the mate's own close of the row puts on its parent channel; the
# watcher runs it every poll (cmd_close_handed_off).
# `unread` lists the pending notes nobody has acknowledged, oldest first, capped
# at 10 with a count of the rest; the session-start digest and the bearings
# snapshot print it so an unacknowledged note keeps resurfacing. It also lists
# acknowledged handoff notes 24 hours (FM_INBOX_REWAKE_SECONDS) past capture
# that still have no reply while their backlog row is closed or gone (JSON
# `unreplied_handoffs`), so a handoff closed without an answer resurfaces.
# `rewake-due` is the watcher's daily re-wake: each note still pending 24 hours
# (FM_INBOX_REWAKE_SECONDS) after its capture or its last re-wake gets one more
# `check` wake keyed like its first, unless that key is still queued, and the
# time is recorded under state/inbox/.rewoken/. `drain --ack` ends both, because
# an acknowledged note is no longer pending. FM_INBOX_NOW (epoch seconds)
# overrides the clock for tests.
# `ready` is the read-only primary-readiness projection (lock, wake-consumer
# health, away posture, observation time). It never acquires the session lock
# and never infers liveness from a lock file, a session, or a pane.
#
# Configuration. A region, a model id and an AWS profile name somebody's account
# and somebody's choices, so this file carries no default for any of them. Each is
# read from the home's gitignored config/ directory, or from the matching
# environment variable, and the model-backed subcommands refuse with the path to
# write rather than reaching for a value that belongs to another home. That
# configuration is also the opt-in: `say` and `ask` are off until it exists.
#
#   config/inbox-region     FM_INBOX_REGION     AWS region.            required
#   config/inbox-stt-model  FM_INBOX_STT_MODEL  speech-to-text model.  required by say
#   config/inbox-ask-model  FM_INBOX_ASK_MODEL  side-question model.   required by ask
#   config/inbox-profile    FM_INBOX_PROFILE    AWS profile.           optional
#
# An absent profile means the call uses whatever credentials are already in the
# environment, which is also what FM_INBOX_PROFILE= (empty) forces.
#
# `note`, `announce`, `reply`, `close-reply`, `close-handed-off`, `handed-in`, `receipts`, `ready`, `status`,
# `list`, `drain`, `unread` and `rewake-due` need NO configuration at all, because they make no model call. The voice
# handover depends on `note`, so it keeps working in a home that has configured
# nothing. `--json` / `receipts` / `ready` require python3, which a firstmate
# home already uses for other tools.
#
# Environment:
#   FM_HOME              operational home whose state/ and data/ are used.
#
# PRIVACY: `say` sends your audio and `ask` sends your question to Bedrock.
# `note`, `announce`, `reply`, `close-reply`, `close-handed-off`, `handed-in`, `receipts`, `ready`, `status`,
# `list`, `drain`, `unread` and `rewake-due` make no network call at all.
#
# `note` is also the queueing half of the spoken interface: when the voice agent
# in bin/fm-voice-relay.py hands real work over to firstmate, it runs this
# subcommand rather than carrying a second queue of its own. Keep the `note`
# contract stable for that caller. `status` is the HUMAN view of the records;
# bin/fm_voice_records.py owns the scope-controlled machine view the voice agent
# reads, because the voice agent must be able to answer without record free text
# ever reaching a model.
set -euo pipefail

# A non-interactive `ssh host fm-inbox.sh ...` does NOT get a login shell, so it
# does not get ~/.toolbox/bin on PATH. The AWS profile's credential_process is
# the bare word `ada`, so without this the model-backed subcommands fail with
# "[Errno 2] No such file or directory: 'ada'" while note/status still work.
# Verified: this is exactly what happens over SSH without the fix.
for _extra in "$HOME/.toolbox/bin" "$HOME/.local/bin"; do
  case ":$PATH:" in
    *":$_extra:"*) ;;
    *) [ -d "$_extra" ] && PATH="$_extra:$PATH" ;;
  esac
done
unset _extra
export PATH

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="$(cd "$SELF_DIR/.." && pwd)"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
INBOX="$STATE/inbox"

CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

die() { printf 'fm-inbox: %s\n' "$*" >&2; exit 1; }

# The backlog file this script's row checks parse: data/backlog.md, or a
# fleet-tasks home's snapshot (bin/fm-backlog-read-lib.sh owns which). It
# fails when the store cannot be read; every caller then stops rather than
# taking an absent row for a closed one.
backlog_read_file() {
  (
    # shellcheck disable=SC1091  # Sourced in a subshell to keep this script's shell state.
    . "$FM_ROOT/bin/fm-tasks-axi-lib.sh" && . "$FM_ROOT/bin/fm-backlog-transition-lib.sh" \
      && . "$FM_ROOT/bin/fm-backlog-read-lib.sh" \
      && fm_backlog_read_file "$DATA" "$STATE" "$DATA/backlog.md" 2>/dev/null
  )
}

# First non-comment, non-blank line of a config file, or nothing.
read_setting() {  # <file-name>
  local path="$CONFIG/$1" line
  [ -r "$path" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [ -n "$line" ] || continue
    printf '%s' "$line"
    return 0
  done < "$path"
}

# Refuse by naming the file to write. A model call that guessed at a region or an
# account would either fail confusingly or, worse, succeed against a stranger's.
require_setting() {  # <file-name> <env-var> <what>
  local value
  value=$(read_setting "$1")
  [ -n "$value" ] || die "no $3 is configured: write one line into $CONFIG/$1 or set $2"
  printf '%s' "$value"
}

REGION="${FM_INBOX_REGION:-}"
STT_MODEL="${FM_INBOX_STT_MODEL:-}"
ASK_MODEL="${FM_INBOX_ASK_MODEL:-}"
# Unset falls through to config; explicitly empty means "use ambient credentials".
PROFILE="${FM_INBOX_PROFILE-$(read_setting inbox-profile)}"

# Resolved only by the subcommands that make a model call, so note, announce,
# reply, receipts, ready, status, list, drain, unread and rewake-due keep working in a home that
# has configured nothing.
need_region() {
  [ -n "$REGION" ] || REGION=$(require_setting inbox-region FM_INBOX_REGION "AWS region")
}

need_stt_model() {
  need_region
  [ -n "$STT_MODEL" ] || STT_MODEL=$(require_setting inbox-stt-model \
    FM_INBOX_STT_MODEL "speech-to-text model")
}

need_ask_model() {
  need_region
  [ -n "$ASK_MODEL" ] || ASK_MODEL=$(require_setting inbox-ask-model \
    FM_INBOX_ASK_MODEL "side-question model")
}

need() { command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"; }

# The profile's credential_process (`ada`) costs a MEASURED ~1030ms on every
# single call, which is about half the wall time of `say` and `ask`. If real
# credentials are already in the environment, skip --profile entirely and let the
# ambient ones win. Set FM_INBOX_PROFILE= (empty) to force that even without env
# credentials present.
aws_call() {
  if [ -z "$PROFILE" ] || [ -n "${AWS_ACCESS_KEY_ID:-}" ]; then
    aws --region "$REGION" "$@"
  else
    aws --profile "$PROFILE" --region "$REGION" "$@"
  fi
}

# ---------------------------------------------------------------- note

REQUESTS="$INBOX/.requests"
# Where a new note is saved: pending, or handled/ for `note --acknowledged`.
NOTE_DEST="$INBOX"
ANNOUNCED_DIR="$INBOX/.announced"
REPLIES="$INBOX/.replies"

REPLY_SEQ_LOCK="$INBOX/.replies.lock"

RECEIPTS_PENDING_BOUND=20
RECEIPTS_HANDLED_BOUND=20
RECEIPTS_REPLIES_BOUND=20

REWOKEN_DIR="$INBOX/.rewoken"
ALERTS_DIR="$INBOX/.alerts"
ALERT_OPEN_SECONDS=86400
UNREAD_BOUND=10
REWAKE_SECONDS=${FM_INBOX_REWAKE_SECONDS:-86400}
case "$REWAKE_SECONDS" in ''|*[!0-9]*|0) REWAKE_SECONDS=86400 ;; esac

load_wake_lib() {
  local lib="$FM_ROOT/bin/fm-wake-lib.sh"
  [ "${FM_INBOX_WAKE_LIB:-}" = 1 ] && return 0
  [ -r "$lib" ] || return 1
  # shellcheck source=bin/fm-wake-lib.sh
  FM_ROOT_OVERRIDE="$FM_ROOT" FM_HOME="$FM_HOME" STATE="$STATE" . "$lib"
  FM_INBOX_WAKE_LIB=1
}

# The shared status-line readers (verb, key, note), for close-handed-off.
load_classify_lib() {
  local lib="$FM_ROOT/bin/fm-classify-lib.sh"
  command -v status_line_verb >/dev/null 2>&1 && return 0
  [ -r "$lib" ] || return 1
  # shellcheck source=bin/fm-classify-lib.sh
  . "$lib"
}

need_python() {
  command -v python3 >/dev/null 2>&1 || die "python3 is required for machine-readable inbox output"
}

valid_request_id() {
  case "$1" in
    ''|.*|*/*|*[[:space:]]*) return 1 ;;
  esac
  [ "${#1}" -le 128 ] || return 1
  case "$1" in
    *[!A-Za-z0-9._:-]*) return 1 ;;
  esac
  return 0
}

valid_note_id() {
  case "$1" in
    ''|*/*|*[[:space:]]*|*..*) return 1 ;;
  esac
  case "$1" in
    *[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
}

note_path() {  # <id>
  if [ -f "$INBOX/$1.note" ]; then
    printf '%s\n' "$INBOX/$1.note"
  elif [ -f "$INBOX/handled/$1.note" ]; then
    printf '%s\n' "$INBOX/handled/$1.note"
  else
    return 1
  fi
}

note_announced() {  # <id>
  [ -f "$ANNOUNCED_DIR/$1" ]
}

mark_announced() {  # <id>
  mkdir -p "$ANNOUNCED_DIR"
  printf '%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$ANNOUNCED_DIR/$1"
}

# true | false | unknown, for the note recorded at <path>.
# A note that carries announce_marker=1 was written by a version that keeps the
# marker, so a missing marker means it was genuinely never announced. A note
# without that header predates the marker and already appended its own wake at
# creation; nothing on disk can tell announced from unannounced for it, so it is
# unknown rather than false.
note_announce_state() {  # <id> <path>
  local marker
  if note_announced "$1"; then
    printf 'true\n'
    return 0
  fi
  marker=$(sed -n '/^--$/q;/^announce_marker=1$/p' "$2")
  if [ -n "$marker" ]; then
    printf 'false\n'
  else
    printf 'unknown\n'
  fi
}

read_note_body() {  # <file>
  awk 'found { print; next } /^--$/ { found=1 }' "$1"
}

note_summary_from_body() {
  printf '%s' "$1" | tr '\n\t' '  ' | cut -c1-100
}

write_note_file() {  # <path> <id> <source> <body> [extra] [request-id]
  local path=$1 id=$2 source=$3 body=$4 extra=${5:-} request_id=${6:-}
  {
    printf 'id=%s\n' "$id"
    printf 'at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'source=%s\n' "$source"
    printf 'announce_marker=1\n'
    [ -z "$request_id" ] || printf 'request_id=%s\n' "$request_id"
    [ -z "$extra" ] || printf '%s\n' "$extra"
    printf -- '--\n'
    printf '%s' "$body"
    case "$body" in
      *$'\n') ;;
      *) printf '\n' ;;
    esac
  } >"$path"
}

emit_note_json() {  # <outcome> <id> <request-id> <saved> <announced> <path> [acknowledged]
  need_python
  python3 - "$1" "$2" "$3" "$4" "$5" "$6" "${7:-0}" <<'PY'
import json, sys
outcome, note_id, request_id, saved, announced, path, acknowledged = sys.argv[1:8]
json.dump({
    "schema": "fm-inbox-note.v1",
    "outcome": outcome,
    "id": note_id,
    "request_id": request_id or None,
    "saved": saved == "1",
    "announced": True if announced == "1" else False if announced == "0" else None,
    "acknowledged": acknowledged == "1",
    "path": path,
}, sys.stdout, separators=(",", ":"))
sys.stdout.write("\n")
PY
}

# Append exactly one wake so firstmate picks the note up at its next drain.
# Failure to wake is NOT allowed to lose the note: the record is already on
# disk, so we report the wake failure and still exit non-zero loudly.
#
# The marker test, the append and the marker write all happen under the
# wake-queue lock. Two retries of the same request id run this concurrently -
# the second replays the reservation while the first is still inside the
# append - and without that exclusion both would read "not announced" and one
# note would produce two wake rows.
#
# Returns 2 without waking when the note is no longer pending: firstmate has
# already acknowledged it, so a wake would only spend a turn on an empty inbox.
# Take the wake-queue lock for note and announce, waiting at most
# FM_INBOX_ANNOUNCE_LOCK_TIMEOUT seconds from the first wait in this run, so
# the alert clear, silent acknowledgement and announcement of one note share a
# single bound; cmd_note and cmd_announce start the clock before any subshell.
# Past the deadline only a non-blocking try remains. A live holder past it is
# named on stderr.
INBOX_QUEUE_LOCK_BOUND=${FM_INBOX_ANNOUNCE_LOCK_TIMEOUT:-20}
case "$INBOX_QUEUE_LOCK_BOUND" in ''|*[!0-9]*) INBOX_QUEUE_LOCK_BOUND=20 ;; esac
INBOX_QUEUE_LOCK_BOUND=$((10#$INBOX_QUEUE_LOCK_BOUND))
[ "$INBOX_QUEUE_LOCK_BOUND" -gt 0 ] || INBOX_QUEUE_LOCK_BOUND=20
INBOX_QUEUE_LOCK_DEADLINE=
inbox_queue_lock_start() {
  [ -n "$INBOX_QUEUE_LOCK_DEADLINE" ] || INBOX_QUEUE_LOCK_DEADLINE=$(( $(date +%s) + INBOX_QUEUE_LOCK_BOUND ))
}
inbox_queue_lock() {
  local left rc=0
  load_wake_lib || return 1
  inbox_queue_lock_start
  left=$(( INBOX_QUEUE_LOCK_DEADLINE - $(date +%s) ))
  if [ "$left" -ge 1 ]; then
    fm_lock_acquire_wait_bounded "$FM_WAKE_QUEUE_LOCK" "$left" || rc=$?
  else
    fm_lock_try_acquire "$FM_WAKE_QUEUE_LOCK" || { rc=124; FM_LOCK_HELD_PID=$(cat "$FM_WAKE_QUEUE_LOCK/pid" 2>/dev/null || true); }
  fi
  [ "$rc" -ne 124 ] \
    || printf 'fm-inbox: the wake-queue lock stayed held past %ss (holder pid %s)\n' "$INBOX_QUEUE_LOCK_BOUND" "${FM_LOCK_HELD_PID:-unknown}" >&2
  return "$rc"
}

announce_note() {  # <id> <summary>
  local id=$1 summary=$2 lib="$FM_ROOT/bin/fm-wake-lib.sh" status=0
  if note_announced "$id"; then
    return 0
  fi
  [ -f "$INBOX/$id.note" ] || return 2
  if [ ! -r "$lib" ]; then
    printf 'fm-inbox: note saved but NOT announced (missing %s)\n' "$lib" >&2
    return 1
  fi
  if ! inbox_queue_lock; then
    printf 'fm-inbox: note %s saved but NOT announced; retry with: fm-inbox.sh announce %s\n' "$id" "$id" >&2
    return 1
  fi
  if note_announced "$id"; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 0
  fi
  if [ ! -f "$INBOX/$id.note" ]; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 2
  fi
  if fm_wake_append_locked check "inbox:$id" "check: captain inbox note $id - $summary"; then
    mark_announced "$id"
  else
    status=1
  fi
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$status"
}

# ---------------------------------------------------------------- no-action notes
# The header owns the contract (NO-ACTION NOTES above).

valid_alert_key() {
  case "$1" in ''|.*) return 1 ;; esac
  valid_request_id "$1"
}

# A header field of the note at <path>, read only above the first `--` line.
note_header_value() {  # <path> <name>
  awk -v key="$2=" '/^--$/ { exit } index($0, key) == 1 { print substr($0, length(key) + 1); exit }' "$1"
}

# A note id starts with its capture epoch, which orders alerts against clears.
note_epoch() {  # <id>
  case "${1%%-*}" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "${1%%-*}"
}

# Epoch of the newest clear note saved for <key>, or 0.
alert_cleared_epoch() {  # <key>
  local at=0
  [ ! -f "$ALERTS_DIR/.cleared/$1" ] || read -r at <"$ALERTS_DIR/.cleared/$1" || true
  case "$at" in ''|*[!0-9]*) at=0 ;; esac
  printf '%s\n' "$at"
}

# Print the note id that opened <key> and return 0 while the key is open: it
# was opened under a day ago by a note raised after the newest clear. A clear
# note still pending counts as a clear, because its own record can be missing
# when its bounded lock wait expired; drain --ack records it.
alert_open_note() {  # <key>
  local record="$ALERTS_DIR/$1" at first raised now pending pending_at
  valid_alert_key "$1" && [ -f "$record" ] || return 1
  read -r at first <"$record" || [ -n "${at:-}" ] || return 1
  case "$at" in ''|*[!0-9]*) return 1 ;; esac
  valid_note_id "${first:-}" && raised=$(note_epoch "$first") || return 1
  [ "$raised" -gt "$(alert_cleared_epoch "$1")" ] || return 1
  for pending in "$INBOX"/*.note; do
    [ -f "$pending" ] && [ "$(note_header_value "$pending" alert_clear)" = 1 ] \
      && [ "$(note_header_value "$pending" alert_key)" = "$1" ] || continue
    pending=${pending##*/}
    pending_at=$(note_epoch "${pending%.note}") || continue
    [ "$raised" -gt "$pending_at" ] || return 1
  done
  now=${FM_INBOX_NOW:-$(date +%s)}
  [ $((now - at)) -lt "$ALERT_OPEN_SECONDS" ] || return 1
  printf '%s\n' "$first"
}

# drain --ack opens the key of each note firstmate acknowledges, unless the note
# is itself a clear or was raised no later than the key's newest clear.
open_alert_for_note() {  # <path> <id>
  local key raised
  key=$(note_header_value "$1" alert_key)
  valid_alert_key "$key" || return 0
  [ "$(note_header_value "$1" alert_clear)" != 1 ] || return 0
  raised=$(note_epoch "$2") && [ "$raised" -gt "$(alert_cleared_epoch "$key")" ] || return 0
  mkdir -p "$ALERTS_DIR" \
    && printf '%s %s\n' "${FM_INBOX_NOW:-$(date +%s)}" "$2" >"$ALERTS_DIR/$key" \
    || printf 'fm-inbox: could not open alert %s for note %s; its repeats will wake firstmate\n' "$key" "$2" >&2
}

# Saving a clear note closes its key, whether or not the note itself wakes. It
# records the clear's own epoch, so a replay of the same clear changes nothing
# and never closes a key a later alert opened. It runs under the wake-queue
# lock, as drain --ack's opening and a repeat's final check do. Returns 1 when
# the clear could not be recorded, so the clear itself is announced.
close_alert_for_note() {  # <path> <id>
  local rc=0
  [ "$(note_header_value "$1" alert_clear)" = 1 ] || return 0
  inbox_queue_lock || return 1
  close_alert_for_note_locked "$1" "$2" || rc=$?
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$rc"
}

# The same clear under an already-held wake-queue lock. drain --ack also runs it
# for each clear it acknowledges, so a clear whose own wait expired still closes
# its key once firstmate has it.
close_alert_for_note_locked() {  # <path> <id>
  local key cleared at first raised rc=0
  [ "$(note_header_value "$1" alert_clear)" = 1 ] || return 0
  key=$(note_header_value "$1" alert_key)
  valid_alert_key "$key" && cleared=$(note_epoch "$2") || return 0
  if [ "$cleared" -gt "$(alert_cleared_epoch "$key")" ]; then
    if ! { mkdir -p "$ALERTS_DIR/.cleared" && printf '%s\n' "$cleared" >"$ALERTS_DIR/.cleared/$key"; } 2>/dev/null; then
      printf 'fm-inbox: could not record the clear of alert %s\n' "$key" >&2
      rc=1
    fi
    if [ -f "$ALERTS_DIR/$key" ]; then
      read -r at first <"$ALERTS_DIR/$key" || true
      if ! raised=$(note_epoch "${first:-}") || [ "$raised" -le "$cleared" ]; then
        rm -f -- "$ALERTS_DIR/$key" 2>/dev/null \
          || printf 'fm-inbox: could not close alert %s\n' "$key" >&2
      fi
    fi
  fi
  return "$rc"
}

# 0 when a routine row appended to the outcome store reaches main's next drain.
# The producer runs outside any harness (cron, ssh), so the primary is read
# from the session lock's holder, never from this process.
silent_ack_presented() {
  local pid primary lib="$FM_ROOT/bin/fm-supervision-engine-lib.sh"
  [ -r "$lib" ] && command -v jq >/dev/null 2>&1 || return 1
  # The drain holds outcomes back while an away record exists.
  [ "$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$FM_ROOT/bin/fm-afk-contract.sh" mode 2>/dev/null)" != away ] \
    || return 1
  # The drain's own read of the store must succeed, or it would skip the row.
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$FM_ROOT/bin/fm-branch-outcome.sh" present >/dev/null 2>&1 \
    || return 1
  pid=$(sed -n '1p' "$STATE/.lock" 2>/dev/null) || return 1
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null || return 1
  primary=$("$FM_ROOT/bin/fm-harness.sh" ancestry "$pid" 2>/dev/null | awk 'NR == 1 { print $2 }')
  case "$primary" in ''|unknown|pi|pi-signed) return 1 ;; esac
  # shellcheck source=bin/fm-supervision-engine-lib.sh
  . "$lib"
  fm_supervision_host_enabled "$CONFIG" "$primary"
}

# Acknowledge an eligible pending note without a wake. Returns 0 when the note
# is acknowledged, 1 when it must be announced as usual.
silent_ack_note() {  # <id> <summary>
  local id=$1 summary=$2 path="$INBOX/$1.note" key='' first='' why rc=1
  [ -f "$path" ] && ! note_announced "$id" || return 1
  if [ "$(note_header_value "$path" no_action)" = 1 ]; then
    why="no-action note"
  else
    key=$(note_header_value "$path" alert_key)
    valid_alert_key "$key" && [ "$(note_header_value "$path" alert_clear)" != 1 ] \
      && first=$(alert_open_note "$key") && [ "$first" != "$id" ] || return 1
    why="repeat of alert $key (open since note $first)"
  fi
  silent_ack_presented || return 1
  # Under the wake-queue lock, taken before the outcome store's own lock as the
  # drain takes them, so a concurrent retry or announce of the same note either
  # finds it still pending and unannounced or sees it acknowledged.
  inbox_queue_lock || return 1
  if [ -f "$INBOX/handled/$id.note" ]; then
    rc=0
  elif [ -f "$path" ] && ! note_announced "$id" \
    && { [ -z "$first" ] || [ "$(alert_open_note "$key")" = "$first" ]; } \
    && FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$FM_ROOT/bin/fm-branch-outcome.sh" append \
      --task captain-inbox --verdict routine --silent false \
      --wake "check: captain inbox note $id" \
      --summary "inbox note $id acknowledged without a turn, $why: $summary" >/dev/null 2>&1 \
    && mkdir -p "$INBOX/handled" && mv "$path" "$INBOX/handled/$id.note"; then
    rc=0
  fi
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$rc"
}

finish_note_result() {  # <outcome> <id> <request-id> <json> <strict-exit> <summary>
  local outcome=$1 id=$2 request_id=$3 json=$4 strict=$5 summary=$6
  local announced=0 acknowledged=0 path="$INBOX/$id.note" rc=0 silent=0 saved
  # A clear closed its key before it was published (queue_note), so no repeat
  # slips in between; this second, idempotent pass reports a clear that could
  # not be recorded, which is then announced.
  local cleared=1
  saved=$(note_path "$id") && { close_alert_for_note "$saved" "$id" || cleared=0; }
  # A plain note that is an opted-in green capture note is landed instead of
  # announced; the lander announces it itself on any failure
  # (bin/fm-capture-autoland.sh). --request-id and --json callers keep the
  # strict announced contract, so they never take this path.
  if [ "$strict" -eq 0 ] && [ -f "$CONFIG/capture-autoland" ] && [ -f "$path" ] \
    && "$FM_ROOT/bin/fm-capture-autoland.sh" take "$id" >/dev/null 2>&1; then
    printf 'queued %s\n  %s\n  landing automatically; firstmate hears only if it fails.\n' "$id" "$summary"
    return 0
  fi
  if [ "$cleared" -eq 1 ] && silent_ack_note "$id" "$summary"; then
    acknowledged=1 silent=1
  else
    announce_note "$id" "$summary" || rc=$?
  fi
  case "$rc" in
    0) [ "$silent" -eq 1 ] || announced=1 ;;
    2) acknowledged=1 ;;
  esac
  [ -f "$INBOX/handled/$id.note" ] && path="$INBOX/handled/$id.note"
  if [ "$json" -eq 1 ]; then
    emit_note_json "$outcome" "$id" "$request_id" 1 "$announced" "$path" "$acknowledged"
  else
    if [ "$outcome" = replay ]; then
      printf 'replay %s\n' "$id"
    else
      printf 'queued %s\n' "$id"
    fi
    printf '  %s\n' "$summary"
    if [ "$announced" -eq 1 ]; then
      printf '  firstmate will pick this up at its next check.\n'
    elif [ "$silent" -eq 1 ]; then
      printf '  acknowledged without a firstmate turn; its next drain lists it as a routine outcome.\n'
    elif [ "$acknowledged" -eq 1 ]; then
      printf '  firstmate has already acknowledged this note.\n'
    fi
  fi
  if [ "$announced" -eq 1 ] || [ "$acknowledged" -eq 1 ]; then
    return 0
  fi
  if [ "$strict" -eq 1 ]; then
    printf 'fm-inbox: note %s is saved at %s but firstmate was NOT woken\n' \
      "$id" "$path" >&2
    return 3
  fi
  die "note $id is saved at $path but firstmate was NOT woken"
}

claim_request_id() {  # <request-id> <note-id>  -> 0 claimed, 1 already exists
  local request_id=$1 note_id=$2 reserved
  reserved="$REQUESTS/$request_id"
  mkdir -p "$REQUESTS"
  if ( set -C; printf '%s\n' "$note_id" >"$reserved" ) 2>/dev/null; then
    return 0
  fi
  return 1
}

publish_from_reservation() {  # <request-id> <source> <body> <extra>
  local request_id=$1 source=$2 body=$3 extra=$4
  local reserved="$REQUESTS/$request_id" id tmp
  [ -f "$reserved" ] || return 1
  id=$(tr -d '\r' <"$reserved")
  id=${id%%$'\n'*}
  valid_note_id "$id" || return 1
  if [ ! -f "$INBOX/$id.note" ] && [ ! -f "$INBOX/handled/$id.note" ]; then
    tmp=$(mktemp "$INBOX/.staging-XXXXXX")
    write_note_file "$tmp" "$id" "$source" "$body" "$extra" "$request_id"
    close_alert_for_note "$tmp" "$id" || :
    mv "$tmp" "$NOTE_DEST/$id.note"
  fi
  printf '%s\n' "$id"
}

queue_note() {
  local source=$1 body=$2 extra=${3:-} request_id=${4:-} json=${5:-0}
  local strict=0
  if [ -n "$request_id" ] || [ "$json" -eq 1 ] || [ "$NOTE_DEST" != "$INBOX" ]; then
    strict=1
  fi
  [ -n "${body//[[:space:]]/}" ] || die "refusing to queue an empty note"
  mkdir -p "$INBOX" "$NOTE_DEST"

  local tmp id summary staging_name reserved

  if [ -n "$request_id" ]; then
    reserved="$REQUESTS/$request_id"
    if [ -f "$reserved" ]; then
      id=$(publish_from_reservation "$request_id" "$source" "$body" "$extra") \
        || die "request id $request_id is reserved but unreadable; retry the same request id"
      summary=$(note_summary_from_body "$(read_note_body "$(note_path "$id")")")
      finish_note_result replay "$id" "$request_id" "$json" "$strict" "$summary"
      return $?
    fi
    tmp=$(mktemp "$INBOX/.staging-XXXXXX")
    staging_name=$(basename "$tmp")
    id="$(date +%s)-${staging_name#.staging-}"
    write_note_file "$tmp" "$id" "$source" "$body" "$extra" "$request_id"
    if ! claim_request_id "$request_id" "$id"; then
      rm -f "$tmp"
      id=$(publish_from_reservation "$request_id" "$source" "$body" "$extra") \
        || die "request id $request_id is reserved but unreadable; retry the same request id"
      summary=$(note_summary_from_body "$(read_note_body "$(note_path "$id")")")
      finish_note_result replay "$id" "$request_id" "$json" "$strict" "$summary"
      return $?
    fi
    close_alert_for_note "$tmp" "$id" || :
    mv "$tmp" "$NOTE_DEST/$id.note"
    summary=$(note_summary_from_body "$body")
    finish_note_result created "$id" "$request_id" "$json" "$strict" "$summary"
    return $?
  fi

  tmp=$(mktemp "$INBOX/.staging-XXXXXX")
  staging_name=$(basename "$tmp")
  id="$(date +%s)-${staging_name#.staging-}"
  write_note_file "$tmp" "$id" "$source" "$body" "$extra" ""
  close_alert_for_note "$tmp" "$id" || :
  mv "$tmp" "$NOTE_DEST/$id.note"
  summary=$(note_summary_from_body "$body")
  finish_note_result created "$id" "" "$json" "$strict" "$summary"
}

NOTE_USAGE="usage: fm-inbox.sh note [--request-id <id>] [--json] [--acknowledged] [--no-action] [--alert-key <key> [--alert-clear]] [--] <text>... (or: note [flags] -)"

cmd_note() {
  local body json=0 request_id="" no_action=0 alert_key="" alert_clear=0 extra=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) json=1; shift ;;
      --acknowledged) NOTE_DEST="$INBOX/handled"; shift ;;
      --no-action) no_action=1; shift ;;
      --alert-clear) alert_clear=1; shift ;;
      --alert-key)
        if [ "$#" -lt 2 ] || ! valid_alert_key "$2"; then
          die "invalid alert key (use 1-128 characters: A-Za-z0-9._:-, not starting with a dot)"
        fi
        alert_key=$2
        shift 2
        ;;
      --request-id)
        [ "$#" -ge 2 ] || die "$NOTE_USAGE"
        request_id=$2
        valid_request_id "$request_id" \
          || die "invalid request id (use 1-128 characters: A-Za-z0-9._:-)"
        shift 2
        ;;
      --) shift; break ;;
      -h|--help) die "$NOTE_USAGE" ;;
      *) break ;;
    esac
  done
  if [ "$#" -eq 0 ]; then
    die "$NOTE_USAGE"
  elif [ "$1" = "-" ]; then
    [ "$#" -eq 1 ] || die "$NOTE_USAGE"
    body=$(cat; printf .)
    body=${body%.}
  else
    body="$*"
  fi
  [ "$alert_clear" -eq 0 ] || [ -n "$alert_key" ] || die "--alert-clear needs --alert-key <key>"
  [ "$no_action" -eq 0 ] || extra="no_action=1"
  [ -z "$alert_key" ] || extra="${extra:+$extra$'\n'}alert_key=$alert_key"
  [ "$alert_clear" -eq 0 ] || extra="$extra"$'\nalert_clear=1'
  queue_note text "$body" "$extra" "$request_id" "$json"
}

cmd_announce() {
  local json=0 id summary path state rc=0 why=''
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) json=1; shift ;;
      --why) [ "$#" -ge 2 ] || die "usage: fm-inbox.sh announce [--json] [--why <text>] <id>"; why=$(printf '%s' "$2" | tr '\n\t' '  '); shift 2 ;;
      *) break ;;
    esac
  done
  id=${1:-}
  [ -n "$id" ] || die "usage: fm-inbox.sh announce [--json] [--why <text>] <id>"
  valid_note_id "$id" || die "invalid note id"
  path=$(note_path "$id") || die "no such note: $id"
  summary=$(note_summary_from_body "$(read_note_body "$path")")
  [ -z "$why" ] || summary="$why - $summary"
  state=$(note_announce_state "$id" "$path")
  if [ "$state" != true ] && [ "$path" = "$INBOX/handled/$id.note" ]; then
    state=acknowledged
  fi
  case "$state" in
    true)
      if [ "$json" -eq 1 ]; then
        emit_note_json replay "$id" "" 1 1 "$path"
      else
        printf 'already-announced %s\n' "$id"
      fi
      return 0
      ;;
    unknown)
      if [ "$json" -eq 1 ]; then
        emit_note_json refused "$id" "" 1 unknown "$path"
      fi
      printf 'fm-inbox: note %s predates the announcement marker, so whether it was already announced is UNKNOWN; refusing to announce it again\n' \
        "$id" >&2
      exit 1
      ;;
  esac
  announce_note "$id" "$summary" || rc=$?
  if [ "$rc" -eq 0 ]; then
    if [ "$json" -eq 1 ]; then
      emit_note_json created "$id" "" 1 1 "$path"
    else
      printf 'announced %s\n' "$id"
    fi
    return 0
  fi
  if [ "$rc" -eq 2 ] || [ "$state" = acknowledged ]; then
    path=$(note_path "$id") || path="$INBOX/handled/$id.note"
    if [ "$json" -eq 1 ]; then
      emit_note_json replay "$id" "" 1 0 "$path" 1
    else
      printf 'already-acknowledged %s\n' "$id"
    fi
    return 0
  fi
  if [ "$json" -eq 1 ]; then
    emit_note_json created "$id" "" 1 0 "$path"
    printf 'fm-inbox: note %s is saved at %s but firstmate was NOT woken\n' \
      "$id" "$path" >&2
    return 3
  fi
  die "note $id is saved at $path but firstmate was NOT woken"
}

# Claim the next reply sequence. The caller holds REPLY_SEQ_LOCK across the
# claim AND the record write, so a reply a reader can see implies every lower
# sequence is already readable: the cursor stays a strict total order.
# The claim is above both the counter and every recorded reply, and the counter
# is replaced by rename, so a torn or lost counter can never move it backwards.
next_reply_seq() {
  local seq_file="$REPLIES/.seq" seq recorded tmp
  seq=$(cat "$seq_file" 2>/dev/null || printf '0')
  case "$seq" in
    ''|*[!0-9]*) seq=0 ;;
  esac
  recorded=$(find "$REPLIES" -maxdepth 1 -type f ! -name '.*' -exec awk '
    FNR == 1 { head = 1 }
    /^--$/ { head = 0 }
    head && /^seq=[0-9]+$/ { v = substr($0, 5) + 0; if (v > max) max = v }
    END { print max + 0 }' {} + 2>/dev/null | sort -n | tail -n 1)
  case "$recorded" in
    ''|*[!0-9]*) recorded=0 ;;
  esac
  [ "$recorded" -le "$seq" ] || seq=$recorded
  seq=$((seq + 1))
  tmp=$(mktemp "$REPLIES/.seq-XXXXXX") || return 1
  if ! printf '%s\n' "$seq" >"$tmp" || ! mv "$tmp" "$seq_file"; then
    rm -f "$tmp"
    return 1
  fi
  printf '%s\n' "$seq"
}

# Record <body> as the one reply to note <id>. Returns 4, writing nothing, when
# the note already has its reply, and 1 when the sequence cannot be claimed.
record_reply() {  # <id> <body>
  local id=$1 body=$2 seq staging
  mkdir -p "$REPLIES" || return 1
  load_wake_lib || return 1
  fm_lock_acquire_wait "$REPLY_SEQ_LOCK" || return 1
  if [ -f "$REPLIES/$id" ]; then
    fm_lock_release "$REPLY_SEQ_LOCK"
    return 4
  fi
  if ! seq=$(next_reply_seq) || ! staging=$(mktemp "$REPLIES/.staging-XXXXXX"); then
    fm_lock_release "$REPLY_SEQ_LOCK"
    return 1
  fi
  {
    printf 'id=%s\n' "$id"
    printf 'at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'seq=%s\n' "$seq"
    printf -- '--\n'
    printf '%s' "$body"
    case "$body" in
      *$'\n') ;;
      *) printf '\n' ;;
    esac
  } >"$staging"
  mv "$staging" "$REPLIES/$id"
  fm_lock_release "$REPLY_SEQ_LOCK"
}

cmd_reply() {
  local json=0 id="" body path rc=0 from_stdin=0 literal=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) json=1; shift ;;
      -h|--help) die "usage: fm-inbox.sh reply [--json] [--] <id> <text>... (or: reply [--json] <id> -)" ;;
      --) literal=1; shift; break ;;
      --*) die "unknown option for reply: $1" ;;
      *) break ;;
    esac
  done
  id=${1:-}
  [ -n "$id" ] || die "usage: fm-inbox.sh reply [--json] [--] <id> <text>... (or: reply [--json] <id> -)"
  if [ "$literal" -eq 0 ]; then
    case "$id" in
      -h|--help) die "usage: fm-inbox.sh reply [--json] [--] <id> <text>... (or: reply [--json] <id> -)" ;;
      --*) die "unknown option for reply: $id" ;;
    esac
  fi
  shift
  if [ "$#" -eq 0 ]; then
    die "usage: fm-inbox.sh reply [--json] [--] <id> <text>... (or: reply [--json] <id> -)"
  fi
  if [ "$literal" -eq 0 ]; then
    case "$1" in
      -h|--help) die "usage: fm-inbox.sh reply [--json] [--] <id> <text>... (or: reply [--json] <id> -)" ;;
      -)
        [ "$#" -eq 1 ] || die "usage: fm-inbox.sh reply [--json] <id> -"
        from_stdin=1
        ;;
      --)
        shift
        [ "$#" -gt 0 ] || die "usage: fm-inbox.sh reply [--json] [--] <id> <text>... (or: reply [--json] <id> -)"
        ;;
      --*) die "unknown option for reply: $1" ;;
    esac
  fi
  valid_note_id "$id" || die "invalid note id"
  path=$(note_path "$id") || die "no such note: $id"
  if [ "$from_stdin" -eq 1 ]; then
    body=$(cat; printf .)
    body=${body%.}
  else
    body="$*"
  fi
  [ -n "${body//[[:space:]]/}" ] || die "refusing to record an empty reply"
  record_reply "$id" "$body" || rc=$?
  [ "$rc" -ne 4 ] || die "reply already recorded for $id (a backlog close writes one when none exists: reply before closing, or close with done --note or rm --reason)"
  [ "$rc" -eq 0 ] || die "could not claim the reply sequence"
  if [ "$json" -eq 1 ]; then
    need_python
    python3 - "$id" "$REPLIES/$id" <<'PY'
import json, sys
note_id, path = sys.argv[1], sys.argv[2]
json.dump({
    "schema": "fm-inbox-reply.v1",
    "outcome": "created",
    "id": note_id,
    "path": path,
}, sys.stdout, separators=(",", ":"))
sys.stdout.write("\n")
PY
  else
    printf 'replied %s\n' "$id"
    # Pending first, then handled: drain --ack renames the note in between, so
    # one of the two always opens.
    [ -z "$(sed -n '/^--$/q;/^request_id=./p' "$INBOX/$id.note" "$INBOX/handled/$id.note" 2>/dev/null)" ] ||
      return 0
    printf '  no request id: a sender that filed none cannot find this reply; if it must reach them, answer through their own lane\n'
  fi
}

# The id of the saved note a fleet handoff filed for backlog item <item>
# (request id handoff:<item>), or non-zero when no such note exists.
handoff_note_id() {  # <item>
  local rid="handoff:$1" note_id
  valid_request_id "$rid" || return 1
  [ -f "$REQUESTS/$rid" ] || return 1
  note_id=$(tr -d '\r' <"$REQUESTS/$rid")
  note_id=${note_id%%$'\n'*}
  valid_note_id "$note_id" && note_path "$note_id" >/dev/null || return 1
  printf '%s\n' "$note_id"
}

# Answer the handoff note filed for backlog item <item> (request id
# handoff:<item>) from the close itself, so the sender hears the outcome even
# when nobody writes a reply by hand. A row with no handoff note, or a note
# that already has its reply, is left alone. Callers pass the close's own
# tasks-axi flags; unknown ones are ignored. First, in a secondmate home, the
# close of a row the parent handed here is reported on the parent channel
# (handed_in_publish), even under FM_HANDOFF_CLOSE_REPLY=skip, which withholds
# the note's reply here and, through the report's reply=skip, in the parent
# home too: the row is closed here either way. --superseded-by
# says the work goes on as another row, which answers for this one when it
# closes. Exits 1 when that report could not be written; the watcher poll
# retries it (handed_in_sweep).
cmd_close_reply() {
  local usage="usage: fm-inbox.sh close-reply <item-id> done|removed [--pr <url>] [--report <path>] [--note <text>] [--reason <text>] [--superseded-by <id>]"
  local item=${1:-} how=${2:-} pr='' report='' note='' reason='' by='' note_id body rc=0 status=0 out_how out_text
  [ -n "$item" ] && [ -n "$how" ] || die "$usage"
  case "$how" in done|removed) ;; *) die "$usage" ;; esac
  shift 2
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --pr|--report|--note|--reason|--superseded-by)
        [ "$#" -ge 2 ] || die "$usage"
        case "$1" in
          --pr) pr=$2 ;;
          --report) report=$2 ;;
          --note) note=$2 ;;
          --reason) reason=$2 ;;
          --superseded-by) by=$2 ;;
        esac
        shift 2 ;;
      --pr=*) pr=${1#*=}; shift ;;
      --report=*) report=${1#*=}; shift ;;
      --note=*) note=${1#*=}; shift ;;
      --reason=*) reason=${1#*=}; shift ;;
      --superseded-by=*) by=${1#*=}; shift ;;
      *) shift ;;
    esac
  done
  if [ -n "$by" ]; then
    out_how=superseded out_text=''
    reason="${reason:+$reason; }the work goes on as $by"
  elif [ "$how" = "done" ]; then
    out_how="done" out_text=$note
  else
    out_how=removed out_text=$reason
  fi
  if [ "${FM_HANDOFF_CLOSE_REPLY:-}" = skip ]; then
    out_text="${out_text:+$out_text; }closed with no handoff reply, so its work may not have landed"
  fi
  [ "$out_how" = superseded ] || handed_in_save_close "$item" "$out_how" "$pr" "$report" "$out_text" || status=1
  if ! handed_in_publish "$item" "$out_how" "$pr" "$report" "$out_text" "$by"; then
    printf 'fm-inbox: %s closed, but its report to the parent home was not written; the watcher poll retries it\n' "$item" >&2
    status=1
  fi
  [ "${FM_HANDOFF_CLOSE_REPLY:-}" != skip ] || return "$status"
  note_id=$(handoff_note_id "$item") || return "$status"
  if [ -f "$REPLIES/$note_id" ]; then
    printf 'already-replied %s (handoff %s)\n' "$note_id" "$item"
    return "$status"
  fi
  if [ "$how" = "done" ]; then
    body="Done: firstmate closed backlog item $item on $(date -u +%Y-%m-%d)."
    [ -z "$pr" ] || body="$body"$'\n'"PR: $pr"
    [ -z "$report" ] || body="$body"$'\n'"Report: $report"
    [ -z "$note" ] || body="$body"$'\n'"Note: $note"
    [ -n "$pr$report$note" ] || body="$body"$'\n'"The close recorded no PR, report or note."
  else
    body="Removed: firstmate took backlog item $item off its backlog on $(date -u +%Y-%m-%d) without doing it."
    body="$body"$'\n'"Reason: ${reason:-none recorded}"
  fi
  body="$body"$'\n'"(Written by the close itself, because no reply was recorded before it.)"
  record_reply "$note_id" "$body" || rc=$?
  case "$rc" in
    0) printf 'replied %s (handoff %s %s)\n' "$note_id" "$item" "$how" ;;
    4) printf 'already-replied %s (handoff %s)\n' "$note_id" "$item" ;;
    *) die "could not record the close reply for handoff $item on note $note_id" ;;
  esac
  return "$status"
}

# HANDED-IN ROWS (fork patch,
# docs/fork-decisions/2026-12-07-handoff-closes-from-the-mate-row.md). The
# parent's bin/fm-backlog-handoff.sh moves a row into a secondmate home, and
# the parent keeps a forwarding row that only the mate can close. So the mate
# home records each such row, state/inbox/.handed-in/<row-id>, holding the
# parent ids it answers, one per line (its own id; a row it superseded adds
# that row's ids). Every close of the row reports it on the parent channel
# (bin/fm-parent-channel-lib.sh), one line per parent id, and the record goes
# once every line is written:
#   done [key=<P>]: handoff <P> done[ as <row>][ pr=<url>][ report=<path>][ reply=skip][: <note>]
#   done [key=<P>]: handoff <P> removed[ as <row>][ reply=skip][: <reason>]
# ` as <row>` names a row that is not <P> itself, and reply=skip marks a close
# made under FM_HANDOFF_CLOSE_REPLY=skip (a forced teardown), whose handoff
# reply is left to a person in the parent home too. The fields come before
# the first `: `, so a note never supplies one. A superseded row writes no
# line: its ids move to <new-id>'s record, which answers for them. Two paths
# write it: the close step (cmd_close_reply), with the close's own links, note
# and reason, and the watcher poll (handed_in_sweep), which reports a row
# closed by a path that runs no close step from the row itself, and retries a
# failed report from what the close step saved (.close-<row>). The parent
# reads only these lines (cmd_close_handed_off).
HANDED_IN="$INBOX/.handed-in"

handed_in_id_valid() {  # <id>
  case "$1" in ''|.*|*/*|*[!A-Za-z0-9._-]*) return 1 ;; esac
}

load_parent_channel_lib() {
  local lib="$FM_ROOT/bin/fm-parent-channel-lib.sh"
  command -v fm_parent_channel_destination >/dev/null 2>&1 && return 0
  [ -r "$lib" ] || return 1
  # shellcheck source=bin/fm-parent-channel-lib.sh
  . "$lib"
}

# Add parent ids (valid ones) to <row>'s record, creating it; idempotent.
handed_in_add() {  # <row> <parent-id>...
  local row=$1 record tmp
  shift
  handed_in_id_valid "$row" || return 1
  record="$HANDED_IN/$row"
  [ ! -L "$record" ] || return 1
  mkdir -p "$HANDED_IN" || return 1
  tmp=$(mktemp "$HANDED_IN/.add.XXXXXX") || return 1
  if { [ ! -f "$record" ] || cat "$record"; printf '%s\n' "$@"; } \
      | awk '/^[A-Za-z0-9_-][A-Za-z0-9._-]*$/ && !seen[$0]++' > "$tmp" \
      && mv -f "$tmp" "$record"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# `handed-in [--if-open] <row-id> [<parent-id>...]`: record that <row-id> came
# from the parent home, answering <parent-id>... (default: its own id). With
# --if-open it records only a row still open in this backlog and prints
# `not-open <row-id>` otherwise, so the parent's handoff rerun and its
# adoption of older handoffs never record a row this home already closed,
# which the poll would then report as removed.
cmd_handed_in() {
  local usage="usage: fm-inbox.sh handed-in [--if-open] <row-id> [<parent-id>...]"
  local if_open=0 row id show
  [ "${1:-}" != --if-open ] || { if_open=1; shift; }
  row=${1:-}
  [ -n "$row" ] || die "$usage"
  shift
  [ "$#" -gt 0 ] || set -- "$row"
  for id in "$row" "$@"; do
    handed_in_id_valid "$id" || die "not a backlog row id: $id"
  done
  if [ "$if_open" = 1 ]; then
    if show=$(home_tasks_axi show "$row" 2>&1); then
      case "$(printf '%s\n' "$show" | sed -n 's/^  state: //p' | head -n 1)" in
        done) printf 'not-open %s\n' "$row"; return 0 ;;
        '') die "could not read the state of $row" ;;
      esac
    else
      case "$show" in *"code: NOT_FOUND"*) printf 'not-open %s\n' "$row"; return 0 ;; esac
      die "could not look up $row: $(printf '%s\n' "$show" | head -n 1)"
    fi
  fi
  handed_in_add "$row" "$@" || die "could not record $row as handed in under $HANDED_IN"
}

# Report <row>'s close on the parent channel, as the section above says. A row
# with no record, or a main home, reports nothing and succeeds.
handed_in_publish() {  # <row> <done|removed|superseded> <pr> <report> <text> <new-id>
  local row=$1 how=$2 pr=$3 report=$4 text=$5 by=$6 record destination rc=0 id note failed=0 fields=''
  local -a ids=()
  handed_in_id_valid "$row" || return 0
  record="$HANDED_IN/$row"
  [ -f "$record" ] && [ ! -L "$record" ] || return 0
  while IFS= read -r id; do
    ! handed_in_id_valid "$id" || ids+=("$id")
  done < "$record"
  if [ "$how" = superseded ]; then
    # Only a move here: the ids are <by>'s to answer now, and nothing goes on
    # the channel, so no channel trouble can leave this record for the poll to
    # call removed.
    handed_in_id_valid "$by" && [ "$by" != "$row" ] || return 1
    [ "${#ids[@]}" -eq 0 ] || handed_in_add "$by" "${ids[@]}" || return 1
    rm -f "$record" "$HANDED_IN/.seen-$row" "$HANDED_IN/.close-$row"
    return 0
  fi
  load_parent_channel_lib || return 1
  destination=$(fm_parent_channel_destination "$FM_HOME" "$STATE") || rc=$?
  [ "$rc" -ne 1 ] || return 0
  [ "$rc" -eq 0 ] || return 1
  [ -z "$pr" ] || fields="$fields pr=${pr// /%20}"
  [ -z "$report" ] || fields="$fields report=${report// /%20}"
  [ "${FM_HANDOFF_CLOSE_REPLY:-}" != skip ] || fields="$fields reply=skip"
  text=$(fm_parent_channel_clean_note "$text")
  for id in ${ids[@]+"${ids[@]}"}; do
    note="handoff $id $how"
    [ "$id" = "$row" ] || note="$note as $row"
    note="$note$fields"
    [ -z "$text" ] || note="$note: $text"
    handed_in_append "$destination" "$(status_stamp_line "done [key=$id]: $note")" || failed=1
  done
  [ "$failed" -eq 0 ] || return 1
  rm -f "$record" "$HANDED_IN/.seen-$row" "$HANDED_IN/.close-$row"
}

# Append one report line to the parent channel <path>. Not deduplicated against
# the key's latest line: a row id handed off again would match its earlier
# report, and the parent reads only lines after its new marker's offset; the
# parent answers a repeated line once (cmd_close_handed_off).
handed_in_append() {  # <path> <line>
  if [ -e "$1" ] || [ -L "$1" ]; then
    [ -f "$1" ] && [ ! -L "$1" ] || return 1
  else
    mkdir -p "$(dirname "$1")" || return 1
  fi
  printf '%s\n' "$2" >> "$1"
}

# Keep what the close step knows about <row>'s close (its outcome, links, the
# reply mode and note) beside its record, so a report that fails is retried
# by the poll with that, not with what the row alone shows.
handed_in_save_close() {  # <row> <done|removed> <pr> <report> <text>
  local tmp
  [ -f "$HANDED_IN/$1" ] && [ ! -L "$HANDED_IN/$1" ] || return 0
  tmp=$(mktemp "$HANDED_IN/.save.XXXXXX") || return 1
  if printf '%s\n%s\n%s\n%s\n%s\n' "$2" "$3" "$4" "${FM_HANDOFF_CLOSE_REPLY:-}" "$5" > "$tmp" \
    && mv -f "$tmp" "$HANDED_IN/.close-$1"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# Run this home's bin/fm-tasks-axi.sh, output as is.
home_tasks_axi() {
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    FM_CONFIG_OVERRIDE="$CONFIG" "$FM_ROOT/bin/fm-tasks-axi.sh" "$@" </dev/null
}

# The watcher poll's half of the handed-in report: each recorded row no longer
# open here is reported from the row itself, done with its links, or removed
# when it left the backlog and the Done archive does not hold it. That covers
# a close that ran no close step (a bare tasks-axi close, bin/fm-captain-hold.sh)
# and a report the close step could not write, which it retries from what
# the close step saved (handed_in_save_close). A row is reported on the
# second poll that finds it closed (its .seen-<row> mark), so a close step
# still running when the first poll looks reports it first, with its own note
# and reply=skip. An open row in a markdown backlog costs one grep.
handed_in_sweep() {
  local record row show state link pr report how text archive seen saved reply failed=0 backlog
  [ -d "$HANDED_IN" ] || return 0
  backlog=$(backlog_read_file) || return 1
  for record in "$HANDED_IN"/*; do
    [ -f "$record" ] && [ ! -L "$record" ] || continue
    row=${record##*/}
    handed_in_id_valid "$row" || continue
    seen="$HANDED_IN/.seen-$row"
    if grep -qF -- "- [ ] $row - " "$backlog" 2>/dev/null; then
      rm -f "$seen"
      continue
    fi
    pr='' report='' text='' reply=''
    saved="$HANDED_IN/.close-$row"
    case "$(sed -n 1p "$saved" 2>/dev/null)" in done|removed) ;; *) rm -f "$saved" ;; esac
    if [ -f "$saved" ] && [ ! -L "$saved" ]; then
      how=$(sed -n 1p "$saved") pr=$(sed -n 2p "$saved") report=$(sed -n 3p "$saved")
      reply=$(sed -n 4p "$saved") text=$(tail -n +5 "$saved")
    elif show=$(home_tasks_axi show "$row" --full 2>&1); then
      state=$(printf '%s\n' "$show" | sed -n 's/^  state: //p' | head -n 1)
      [ "$state" = "done" ] || { rm -f "$seen"; continue; }
      how="done"
      for link in $(printf '%s\n' "$show" | sed -n 's/^  links: //p' | head -n 1 | tr -d '"' | tr ',' ' '); do
        case "$link" in
          pr:?*) pr=${link#pr:} ;;
          report:?*) report=${link#report:} ;;
        esac
      done
    else
      case "$show" in *"code: NOT_FOUND"*) ;; *) continue ;; esac
      how=removed
      text='it left the backlog with no close step run'
      if archive=$(home_tasks_axi archive-path 2>/dev/null) && [ -n "$archive" ] \
        && grep -qF -- "- [x] $row - " "$archive" 2>/dev/null; then
        how="done" text=''
      fi
    fi
    if [ ! -e "$seen" ]; then
      : > "$seen" || failed=1
      continue
    fi
    FM_HANDOFF_CLOSE_REPLY=$reply handed_in_publish "$row" "$how" "$pr" "$report" "$text" '' || failed=1
  done
  return "$failed"
}

# The value of the last " <name>=<value>" token in <text>, or non-zero.
note_field() {  # <text> <name>
  local text=" $1" name=$2 value
  case "$text" in *" $name="*) ;; *) return 1 ;; esac
  value=${text##*" $name="}
  printf '%s' "${value%%[[:space:]]*}"
}

# What one parent-channel line says about handed-off item <item>: nothing
# (non-zero), or `<done|removed> <pr> <report> <reply> <text>` split by the
# unit separator, where <reply> is `skip` when the mate closed it with no
# handoff reply. Only the secondmate's handed-in report answers (the HANDED-IN
# ROWS section owns its grammar).
handed_off_outcome() {  # <item> <status-line>
  local item=$1 line=$2 verb key note rest head how pr report reply row='' text=''
  status_line_verb "$line" verb
  [ "$verb" = "done" ] || return 1
  key=$(_fm_decision_key "$line" '') || return 1
  [ "$key" = "$item" ] || return 1
  note=$(status_line_note "$line")
  case "$note" in "handoff $item "*) ;; *) return 1 ;; esac
  rest=${note#"handoff $item "}
  how=${rest%%[ :]*}
  case "$how" in done|removed) ;; *) return 1 ;; esac
  rest=${rest#"$how"}
  head=$rest
  case "$rest" in *": "*) head=${rest%%": "*} text=${rest#*": "} ;; esac
  pr=$(note_field "$head" pr) || pr=''
  report=$(note_field "$head" report) || report=''
  reply=$(note_field "$head" reply) || reply=''
  case "$head" in " as "*) row=${head#" as "} row=${row%% *} ;; esac
  [ -z "$row" ] || text="closed there as $row${text:+: $text}"
  printf '%s\037%s\037%s\037%s\037%s\n' "$how" "$pr" "$report" "$reply" "${text//$'\037'/ }"
}

# Close the forwarding rows of, and answer the handoff notes of, rows
# bin/fm-backlog-handoff.sh moved to a secondmate (fork patch,
# docs/fork-decisions/2026-12-07-handoff-closes-from-the-mate-row.md). Such a
# row closes in the mate's home, and the mate's own close of it reports the
# outcome on its parent channel, which this home holds as state/<mate-id>.status
# (docs/secondmate-parent-channel.md), as the HANDED-IN ROWS section says. For
# each state/inbox/.handed-off/<item> (holding the mate id) the latest handed-in
# report there for the item decides: done, with the PR, or removed.
# When the item's forwarding row (bin/fm-backlog-handoff.sh) is open here, the
# outcome closes it through bin/fm-tasks-axi.sh `done`, whose close writes the
# handoff note's reply when one is owed: a done with the PR as its link (the
# row reads `(merged <date>)`; a GitLab or Gerrit URL, which tasks-axi does not
# link, goes on the note and the row reads `(done <date>)`, as every close of
# one does) and the mate's note; a removed one first retitled
# `Failed at secondmate <id>: ...`, given the `Handoff failed:` line with the
# mate's reason (bin/fm-backlog-row-lib.sh), which is its failed verdict, and
# answered as removed with the reason. A report marked reply=skip closes it
# under FM_HANDOFF_CLOSE_REPLY=skip, so the note's reply is left to a person
# here too, as the mate's forced close left it there. Its external hold is
# lifted after the close, so the row is never ready work and its header ends
# in the close's verdict. Without a forwarding row (a move made before them) the outcome
# answers the note through close-reply. A note keeps one reply, so a requester
# that spent it at filing follows the forwarding row instead. The marker goes
# once no forwarding row is left open or held and the note, if any, has a
# reply or was left to a person (reply=skip), so a re-read or a duplicate line closes and answers nothing twice.
# Only lines appended after the move (the marker's second line, a byte offset)
# and ending in a newline are read. In a secondmate home this first runs
# handed_in_sweep, so one watcher command serves both sides. The watcher runs
# this on every poll.
cmd_close_handed_off() {
  local marker item mate offset status chunk line outcome pick note_id how pr report reply text out mode failed=0 fwd
  local -a flags
  [ "$#" -eq 0 ] || die "usage: fm-inbox.sh close-handed-off"
  handed_in_sweep || failed=1
  [ -d "$INBOX/.handed-off" ] || return "$failed"
  load_classify_lib || die "cannot load the status-line readers"
  load_row_lib || die "cannot load the backlog row readers"
  for marker in "$INBOX/.handed-off"/*; do
    [ -f "$marker" ] && [ ! -L "$marker" ] || continue
    item=${marker##*/}
    mate=$(sed -n 1p "$marker" | tr -d '\r')
    offset=$(sed -n 2p "$marker" | tr -d '\r')
    case "$mate" in ''|.*|*/*|*[!A-Za-z0-9._-]*) continue ;; esac
    case "$offset" in ''|*[!0-9]*) offset=0 ;; esac
    note_id=$(handoff_note_id "$item") || note_id=''
    fwd=$(forwarding_row_state "$item" "$mate") || { failed=1; continue; }
    if [ -z "$fwd" ] && handed_off_answered "$note_id"; then
      rm -f "$marker"
      continue
    fi
    status="$STATE/$mate.status"
    [ -f "$status" ] && [ ! -L "$status" ] || continue
    # A channel smaller than the offset was replaced since the move.
    [ "$(wc -c < "$status" | tr -d ' ')" -ge "$offset" ] || offset=0
    chunk=$(tail -c +"$((offset + 1))" "$status"; printf .)
    chunk=${chunk%.}
    case "$chunk" in *$'\n') ;; *$'\n'*) chunk=${chunk%$'\n'*}$'\n' ;; *) chunk='' ;; esac
    pick=''
    while IFS= read -r line; do
      outcome=$(handed_off_outcome "$item" "$line") || continue
      pick=$outcome
    done < <(printf '%s' "$chunk" | grep -F -- "handoff $item " || true)
    [ -n "$pick" ] || continue
    IFS=$'\037' read -r how pr report reply text <<<"$pick"
    if [ -n "$fwd" ]; then
      close_forwarding_row "$item" "$mate" "$fwd" "$how" "$pr" "$report" "$reply" "$text" || { failed=1; continue; }
    else
      flags=()
      if [ "$how" = "done" ]; then
        [ -z "$pr" ] || flags+=(--pr "$pr")
        [ -z "$report" ] || flags+=(--report "$report (as secondmate $mate reported it)")
        flags+=(--note "secondmate $mate reported it done${text:+: $text}")
      else
        flags+=(--reason "secondmate $mate removed it${text:+: $text}")
      fi
      mode=${FM_HANDOFF_CLOSE_REPLY:-}
      [ "$reply" != skip ] || mode=skip
      if out=$(FM_HANDOFF_CLOSE_REPLY=$mode cmd_close_reply "$item" "$how" "${flags[@]}"); then
        [ -z "$out" ] || printf '%s\n' "$out"
      else
        failed=1
        continue
      fi
    fi
    # A removed outcome is final, and so is a failed row's report.
    if [ -n "$fwd" ] && { [ "$fwd" = failed ] || [ "$how" = removed ]; }; then
      rm -f "$marker"
      continue
    fi
    fwd=$(forwarding_row_state "$item" "$mate") || { failed=1; continue; }
    [ -n "$fwd" ] || { [ "$reply" != skip ] && ! handed_off_answered "$note_id"; } \
      || rm -f "$marker"
  done
  return "$failed"
}

load_row_lib() {
  local lib="$FM_ROOT/bin/fm-backlog-row-lib.sh"
  command -v fm_backlog_forwarding_row >/dev/null 2>&1 && return 0
  [ -r "$lib" ] || return 1
  # shellcheck source=bin/fm-backlog-row-lib.sh
  . "$lib"
}

# Whether a handed-off item's note needs nothing more: it has none, or its
# reply is written.
handed_off_answered() {  # <note-id-or-empty>
  [ -z "$1" ] || [ -f "$REPLIES/$1" ]
}

# `open` when <item>'s forwarding row for <mate> is open in this home's
# backlog, `held` when it is closed but still carries its hold, `failed` when
# it is closed as `Failed at secondmate <mate>`, else nothing. It fails when
# the backlog cannot be read.
forwarding_row_state() {  # <item> <mate>
  local row backlog
  backlog=$(backlog_read_file) || return 1
  row=$(fm_backlog_forwarding_row "$backlog" "$1") || return 0
  [ "${row%% *}" = "$2" ] || return 0
  case "$row" in
    *' open '*) printf 'open' ;;
    *' done held') printf 'held' ;;
    *' done unheld')
      if grep -qF -- "- [x] $1 - Failed at secondmate $2: " "$backlog"; then
        printf 'failed'
      fi
      ;;
  esac
}

# Run this home's bin/fm-tasks-axi.sh, quietly; stderr comes back on failure.
forwarding_tasks_axi() {
  local out
  # This close owns forwarding rows, so the wrapper's refusal of them yields.
  if out=$(FM_TASKS_AXI_CALLER=fm-inbox home_tasks_axi "$@" 2>&1); then
    return 0
  fi
  printf 'fm-inbox: %s %s: %s\n' "$1" "${2:-}" "$(printf '%s\n' "$out" | head -n 3 | tr '\n' ' ')" >&2
  return 1
}

# <item>'s full title, decoded; fails when it cannot be read, so a caller
# retries on the next poll rather than closing a row it could not retitle.
forwarding_row_title() {  # <item>
  local title
  title=$(home_tasks_axi show "$1" --full 2>/dev/null | sed -n 's/^  title: //p' | head -n 1)
  case "$title" in '"'*) title=$(printf '%s' "$title" | jq -r . 2>/dev/null) || title='' ;; esac
  [ -n "$title" ] || return 1
  printf '%s\n' "$title"
}

# Close <item>'s forwarding row as done, with the mate's PR as its link.
close_forwarding_done() {  # <item> <mate> <pr> <report> <reply> <text>
  local item=$1 mate=$2 pr=$3 report=$4 reply=$5 text=$6 note label mode=${FM_HANDOFF_CLOSE_REPLY:-}
  local -a args
  note="secondmate $mate reported it done${text:+: $text}${report:+; report: $report in its home}"
  # tasks-axi links only GitHub and Forgejo PRs; bin/fm-backlog-transition-lib.sh
  # owns which other URLs go on the row as a note instead.
  if [ -n "$pr" ] && label=$(. "$FM_ROOT/bin/fm-backlog-transition-lib.sh" && fm_backlog_pr_note_label "$pr"); then
    note="$note; $label $pr"
    pr=''
  fi
  args=("done" "$item" --no-prune --note "$note")
  [ -z "$pr" ] || args+=(--pr "$pr")
  [ "$reply" != skip ] || mode=skip
  FM_HANDOFF_CLOSE_REPLY=$mode forwarding_tasks_axi "${args[@]}"
}

# Close <item>'s forwarding row from the mate's outcome, as the
# cmd_close_handed_off header says. <state> is forwarding_row_state's; a row
# whose close landed but whose hold did not (`held`) only has its hold lifted.
close_forwarding_row() {  # <item> <mate> <state> <done|removed> <pr> <report> <reply> <text>
  local item=$1 mate=$2 state=$3 how=$4 pr=$5 report=$6 reply=$7 text=$8 title failure mode=removed
  local prefix="Handed off to secondmate $mate: " failed_prefix="Failed at secondmate $mate: "
  if [ "$state" = failed ]; then
    # A row an older version closed as failed when a child failed and kept
    # watched for a later merge: a done report backfills the close with its PR
    # (once), brings the handoff title back, and clears the failure line last,
    # so a failed step leaves it failed and retried. Anything else ends the watch.
    [ "$how" = "done" ] || return 0
    local backlog
    backlog=$(backlog_read_file) || return 1
    if ! grep -qE -- "^- \[x\] $item - .*\(merged [^()]*\)[[:space:]]*$" "$backlog"; then
      close_forwarding_done "$item" "$mate" "$pr" "$report" "$reply" "$text" || return 1
    fi
    title=$(forwarding_row_title "$item") || return 1
    case "$title" in
      "$failed_prefix"*)
        forwarding_tasks_axi update "$item" --title "$prefix${title#"$failed_prefix"}" || return 1
        ;;
    esac
    forwarding_tasks_axi handoff-failed "$item" - || return 1
    return 0
  fi
  if [ "$state" = open ]; then
    if [ "$how" = "done" ]; then
      close_forwarding_done "$item" "$mate" "$pr" "$report" "$reply" "$text" || return 1
    else
      title=$(forwarding_row_title "$item") || return 1
      # Retitle before the close, and only a title still carrying the handoff
      # prefix, so a retry after a failed close never stacks a second prefix.
      case "$title" in
        "$prefix"*)
          forwarding_tasks_axi update "$item" --title "$failed_prefix${title#"$prefix"}" || return 1
          ;;
      esac
      # The failed verdict a follower reads (bin/fm-backlog-row-lib.sh), also
      # before the close: a close that lands first resumes as held, which only
      # lifts the hold. A bare `-` would clear the line, so it reads as no note.
      failure=$text
      case "$failure" in ''|-) failure="secondmate $mate gave no reason" ;; esac
      forwarding_tasks_axi handoff-failed "$item" "$failure" || return 1
      [ "$reply" != skip ] || mode=skip
      FM_HANDOFF_CLOSE_REPLY=$mode forwarding_tasks_axi "done" "$item" --no-prune \
        --note "secondmate $mate removed it${text:+: $text}" || return 1
    fi
  fi
  forwarding_tasks_axi unhold "$item"
}

cmd_receipts() {
  local after="" all_pending=0 all_handled=0 all_replies=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --after)
        [ "$#" -ge 2 ] || die "usage: fm-inbox.sh receipts [--after <cursor>] [--all-pending] [--all-handled] [--all-replies]"
        after=$2
        shift 2
        ;;
      --all-pending) all_pending=1; shift ;;
      --all-handled) all_handled=1; shift ;;
      --all-replies) all_replies=1; shift ;;
      -h|--help) die "usage: fm-inbox.sh receipts [--after <cursor>] [--all-pending] [--all-handled] [--all-replies]" ;;
      --*) die "unknown option for receipts: $1" ;;
      *) die "usage: fm-inbox.sh receipts [--after <cursor>] [--all-pending] [--all-handled] [--all-replies]" ;;
    esac
  done
  need_python
  python3 - "$INBOX" "$ANNOUNCED_DIR" "$REPLIES" "$FM_HOME" \
    "$RECEIPTS_PENDING_BOUND" "$RECEIPTS_HANDLED_BOUND" "$RECEIPTS_REPLIES_BOUND" \
    "$all_pending" "$all_handled" "$all_replies" "$after" \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" <<'PY'
import json, os, sys
from pathlib import Path

inbox, announced_dir, replies_dir, home = sys.argv[1:5]
pending_bound = int(sys.argv[5])
handled_bound = int(sys.argv[6])
replies_bound = int(sys.argv[7])
all_pending = sys.argv[8] == "1"
all_handled = sys.argv[9] == "1"
all_replies = sys.argv[10] == "1"
after = sys.argv[11]
generated = sys.argv[12]

# A record that vanishes between listing and reading - drain --ack moving a
# note to handled/ - is skipped, and undecodable bytes are replaced, so one bad
# or moving file never fails the whole view.
def parse_record(path):
    try:
        text = Path(path).read_bytes().decode("utf-8", errors="replace")
    except FileNotFoundError:
        return None
    headers, sep, body = text.partition("\n--\n")
    if not sep:
        headers, sep, body = text.partition("\n--")
        if sep:
            body = body[1:] if body.startswith("\n") else body
        else:
            body = ""
    meta = {}
    for line in headers.splitlines():
        if "=" in line:
            key, val = line.split("=", 1)
            meta[key] = val
    if body.endswith("\n"):
        body = body[:-1]
    return meta, body

def list_notes(folder):
    folder = Path(folder)
    if not folder.is_dir():
        return []
    notes = []
    for path in sorted(folder.glob("*.note"), key=lambda p: p.name, reverse=True):
        if path.name.startswith("."):
            continue
        record = parse_record(path)
        if record is None:
            continue
        meta, body = record
        note_id = meta.get("id") or path.name[:-5]
        notes.append({
            "id": note_id,
            "at": meta.get("at"),
            "source": meta.get("source"),
            "request_id": meta.get("request_id"),
            "announce_marker": meta.get("announce_marker") == "1",
            "body": body,
            "path": str(path),
        })
    return notes

# The cursor is the reply sequence, a strict total order in creation order.
# Every reply is recorded with one, so a reply without a valid sequence is
# malformed: it is reported in omitted[] rather than given a made-up position.
malformed_replies = []

def reply_record(note_id):
    path = Path(replies_dir) / note_id
    if not path.is_file():
        return None
    record = parse_record(path)
    if record is None:
        return None
    meta, body = record
    raw_seq = meta.get("seq") or ""
    if not (raw_seq.isascii() and raw_seq.isdigit()):
        malformed_replies.append(note_id)
        return None
    return {
        "id": note_id,
        "at": meta.get("at"),
        "body": body,
        "cursor": "%012d" % int(raw_seq),
    }

# announced is null - not false - for a note written before this home tracked
# announcement markers: it appended its own wake at creation and left no record
# of it, so "not announced" is not something anyone can read off this state.
def enrich(note, acknowledged):
    note_id = note["id"]
    rec = dict(note)
    rec["acknowledged"] = acknowledged
    if (Path(announced_dir) / note_id).is_file():
        rec["announced"] = True
    elif note.get("announce_marker"):
        rec["announced"] = False
    else:
        rec["announced"] = None
    rec["reply"] = reply_record(note_id)
    rec.pop("path", None)
    rec.pop("announce_marker", None)
    return rec

# Pending is listed before handled so a note acked mid-listing still appears
# in handled; one that was seen in both is reported once, as handled.
pending_notes = list_notes(inbox)
handled_notes = list_notes(Path(inbox) / "handled")
handled_ids = {n["id"] for n in handled_notes}
pending_all = [enrich(n, False) for n in pending_notes if n["id"] not in handled_ids]
handled_all = [enrich(n, True) for n in handled_notes]

def bound_list(rows, limit, unlimited):
    if unlimited or limit <= 0 or len(rows) <= limit:
        return rows, 0
    return rows[:limit], len(rows) - limit

pending, pending_omitted = bound_list(pending_all, pending_bound, all_pending)
handled, handled_omitted = bound_list(handled_all, handled_bound, all_handled)

replies_all = []
for group in (pending_all, handled_all):
    for note in group:
        if note.get("reply"):
            replies_all.append(note["reply"])
replies_all.sort(key=lambda r: r["cursor"])

if after:
    replies_all = [r for r in replies_all if r["cursor"] > after]

replies, replies_omitted = bound_list(replies_all, replies_bound, all_replies)
reply_cursor = replies[-1]["cursor"] if replies else (after or "")

omitted = []
if pending_omitted:
    omitted.append({
        "surface": "pending notes omitted by bound: %d" % pending_omitted,
        "reveal": "pass --all-pending",
    })
if handled_omitted:
    omitted.append({
        "surface": "handled notes omitted by bound: %d" % handled_omitted,
        "reveal": "pass --all-handled",
    })
if replies_omitted:
    omitted.append({
        "surface": "replies omitted by bound: %d" % replies_omitted,
        "reveal": "pass --all-replies",
    })
if malformed_replies:
    omitted.append({
        "surface": "malformed replies without a valid sequence: %d (%s)"
            % (len(malformed_replies), ", ".join(sorted(malformed_replies))),
        "reveal": "inspect %s" % replies_dir,
    })

home_label = "/".join(Path(home).parts[-2:]) if home else home
json.dump({
    "schema": "fm-inbox-receipts.v1",
    "home": home_label,
    "generated": generated,
    "pending": pending,
    "handled": handled,
    "replies": replies,
    "reply_cursor": reply_cursor,
    "omitted": omitted,
}, sys.stdout, separators=(",", ":"))
sys.stdout.write("\n")
PY
}

cmd_ready() {
  [ "$#" -eq 0 ] || die "usage: fm-inbox.sh ready"
  need_python
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$SELF_DIR/fm-session-lock-lib.sh"
  load_wake_lib || true
  local lock_state=unknown lock_pid="" live_harness=unknown
  local consumer_state=unknown consumer_reason="" beacon_age=""
  local posture=unknown can_receive=unknown observed
  observed=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  fm_session_lock_inspect "$STATE"
  lock_state=$FM_LOCK_INSPECT_STATE
  lock_pid=$FM_LOCK_INSPECT_PID
  live_harness=$FM_LOCK_INSPECT_LIVE_HARNESS

  if [ -e "$STATE/.afk" ]; then
    if command -v fm_afk_mode >/dev/null 2>&1; then
      posture=$(fm_afk_mode "$STATE")
    else
      posture=unknown
    fi
  elif [ -e "$STATE/.afk-contract" ]; then
    posture=away
  else
    posture=present
  fi

  # Only ever the age of a beacon that exists: fm_path_age prints a sentinel for
  # a missing path, and a home that never ran a watcher has no observation to
  # report an age for.
  local beat="$STATE/.last-watcher-beat" watch="$SELF_DIR/fm-watch.sh"
  if [ -e "$beat" ] && command -v fm_path_age >/dev/null 2>&1; then
    beacon_age=$(fm_path_age "$beat")
    case "$beacon_age" in
      ''|*[!0-9]*) beacon_age="" ;;
    esac
  fi

  # The supervision model belongs to the INSPECTED home, not to whoever ran
  # this command. An explicit FM_SUPERVISION_MODEL still wins; otherwise
  # classify the lock-holder pid through fm-harness.sh ancestry. No holder,
  # or a walk that names nothing, is honest unknown - never the caller's
  # own harness, and never a durable per-home model record.
  local resolved_model harness anc
  resolved_model=${FM_SUPERVISION_MODEL:-}
  if [ -z "$resolved_model" ] && [ "$lock_state" = held ] && [ -n "$lock_pid" ]; then
    anc=$("$SELF_DIR/fm-harness.sh" ancestry "$lock_pid" 2>/dev/null || true)
    harness=${anc#* }
    case "$harness" in
      claude|cursor|agy) resolved_model=autoarm ;;
      pi|pi-signed|omp) resolved_model=extension ;;
      '') ;;
      unknown) ;;
      *) resolved_model=persistent ;;
    esac
  fi
  if [ -z "$resolved_model" ]; then
    consumer_state=unknown
    consumer_reason="supervision-model-unknown-for-home"
  elif ! command -v fm_watcher_supervision_verdict >/dev/null 2>&1; then
    consumer_state=unknown
    consumer_reason="no-wake-lib"
  else
    FM_SUPERVISION_MODEL=$resolved_model \
      fm_watcher_supervision_verdict "$STATE" "$watch" "${FM_GUARD_GRACE:-300}" \
        "$FM_HOME" "$FM_ROOT"
    if [ "$FM_WATCHER_VERDICT_OK" = true ]; then
      consumer_state=healthy
      consumer_reason="supervised"
    elif [ "$FM_WATCHER_VERDICT_REASON" = no-watcher ]; then
      consumer_state=unknown
      consumer_reason="no-watcher"
    elif [ -e "$beat" ]; then
      consumer_state=down
      consumer_reason="stale-beacon"
    else
      consumer_state=down
      consumer_reason="no-beacon"
    fi
  fi

  case "$lock_state:$consumer_state" in
    held:healthy) can_receive=true ;;
    free:*|stale:*|*:down) can_receive=false ;;
    *) can_receive=unknown ;;
  esac

  python3 - "$lock_state" "$lock_pid" "$live_harness" \
    "$consumer_state" "$consumer_reason" "$beacon_age" \
    "$posture" "$can_receive" "$observed" "$FM_HOME" <<'PY'
import json, sys
from pathlib import Path
(lock_state, lock_pid, live_harness, consumer_state, consumer_reason,
 beacon_age, posture, can_receive, observed, home) = sys.argv[1:11]
live_val = True if live_harness == "true" else False if live_harness == "false" else None
recv = True if can_receive == "true" else False if can_receive == "false" else "unknown"
pid_val = int(lock_pid) if lock_pid.isdigit() else None
age_val = int(beacon_age) if beacon_age.isdigit() else None
home_label = "/".join(Path(home).parts[-2:]) if home else home
json.dump({
    "schema": "fm-primary-ready.v1",
    "home": home_label,
    "observed_at": observed,
    "lock": {
        "state": lock_state,
        "pid": pid_val,
        "live_harness": live_val,
    },
    "wake_consumer": {
        "state": consumer_state,
        "reason": consumer_reason or None,
        "beacon_age_seconds": age_val,
    },
    "posture": {"state": posture},
    "can_receive": recv,
}, sys.stdout, separators=(",", ":"))
sys.stdout.write("\n")
PY
}

# ---------------------------------------------------------------- say

cmd_say() {
  # Before the tool checks, so an unconfigured home is told what to configure
  # rather than what to install for a call it is not yet allowed to make.
  need_stt_model
  need aws
  need python3
  need base64

  local src wav raw transcript
  raw=$(mktemp /tmp/fm-inbox-audio-XXXXXX)
  wav=$(mktemp /tmp/fm-inbox-wav-XXXXXX.wav)
  # shellcheck disable=SC2064
  trap "rm -f '$raw' '$wav' '$wav.json'" EXIT

  if [ "$#" -ge 1 ] && [ "$1" != "-" ]; then
    src=$1
    [ -r "$src" ] || die "cannot read audio file: $src"
    cat "$src" >"$raw"
  else
    cat >"$raw"
  fi
  [ -s "$raw" ] || die "no audio received on stdin"

  # Accept a real WAV as-is; wrap headerless 16kHz mono s16le PCM if that is
  # what arrived. Anything else is rejected rather than silently mistranscribed.
  python3 - "$raw" "$wav" <<'PY'
import sys, wave
src, dst = sys.argv[1], sys.argv[2]
data = open(src, 'rb').read()
if data[:4] == b'RIFF':
    open(dst, 'wb').write(data)
    sys.stderr.write("fm-inbox: input is WAV, passing through\n")
elif data[:4] in (b'OggS', b'fLaC') or data[:3] == b'ID3':
    sys.exit("fm-inbox: got Ogg/FLAC/MP3; re-encode to WAV first")
else:
    if len(data) % 2:
        data = data[:-1]
    w = wave.open(dst, 'wb')
    w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
    w.writeframes(data); w.close()
    sys.stderr.write("fm-inbox: input looked like raw PCM, wrapped as 16kHz mono WAV\n")
PY

  local secs
  secs=$(python3 -c "
import wave,sys
w=wave.open('$wav'); print(round(w.getnframes()/w.getframerate(),2))")
  printf 'fm-inbox: %ss of audio, transcribing with %s in %s\n' "$secs" "$STT_MODEL" "$REGION" >&2

  python3 - "$wav" "$wav.json" <<'PY'
import base64, json, sys
b = base64.b64encode(open(sys.argv[1], 'rb').read()).decode()
json.dump([{"role": "user", "content": [
    {"audio": {"format": "wav", "source": {"bytes": b}}},
    {"text": "Transcribe the speech exactly. Output only the transcript, nothing else."},
]}], open(sys.argv[2], 'w'))
PY

  transcript=$(aws_call bedrock-runtime converse \
    --model-id "$STT_MODEL" \
    --messages "file://$wav.json" \
    --inference-config '{"maxTokens":600,"temperature":0}' \
    --query 'output.message.content[0].text' --output text) \
    || die "transcription failed"

  [ -n "${transcript//[[:space:]]/}" ] || die "transcription came back empty"
  printf 'fm-inbox: heard: %s\n' "$transcript" >&2
  queue_note voice "$transcript" "transcript_model=$STT_MODEL
audio_seconds=$secs"
}

# ---------------------------------------------------------------- status

cmd_status() {
  local pending=0
  [ -d "$INBOX" ] && pending=$(find "$INBOX" -maxdepth 1 -name '*.note' 2>/dev/null | wc -l | tr -d ' ')

  printf '=== firstmate status (read-only, no wake sent) ===\n'
  printf 'home     %s\n' "$FM_HOME"
  printf 'time     %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'inbox    %s note(s) waiting for firstmate\n' "$pending"

  local backlog
  backlog=$(backlog_read_file) || backlog=''
  if [ -f "$backlog" ]; then
    printf '\n--- in flight ---\n'
    awk '/^## In flight/{f=1;next} /^## /{f=0} f && /^- \[/{print}' \
      "$backlog" | sed 's/^- \[ \] /  /' | cut -c1-150
  else
    printf '\n(no backlog at %s)\n' "${backlog:-this home: its store could not be read}"
  fi

  local any=0
  for m in "$STATE"/*.meta; do
    [ -e "$m" ] || break
    if [ "$any" -eq 0 ]; then printf '\n--- workers ---\n'; any=1; fi
    local id kind mode last
    id=$(basename "$m" .meta)
    kind=$(sed -n 's/^kind=//p' "$m" | head -1)
    mode=$(sed -n 's/^mode=//p' "$m" | head -1)
    last=""
    [ -f "$STATE/$id.status" ] && last=$(tail -1 "$STATE/$id.status" 2>/dev/null | cut -c1-100)
    printf '  %-42s %-6s %-10s %s\n' "$id" "${kind:-?}" "${mode:--}" "${last:-(no events yet)}"
  done
  [ "$any" -eq 1 ] || printf '\n(no workers on deck)\n'

  printf '\nNote: the last event line is history, not current state.\n'
}

# ---------------------------------------------------------------- ask

cmd_ask() {
  [ "$#" -gt 0 ] || die "usage: fm-inbox.sh ask <question>..."
  need_ask_model
  need aws
  need python3
  local q="$*" msg
  msg=$(mktemp /tmp/fm-inbox-ask-XXXXXX.json)
  # shellcheck disable=SC2064
  trap "rm -f '$msg'" EXIT

  Q="$q" python3 - "$msg" <<'PY'
import json, os, sys
json.dump([{"role": "user", "content": [{"text": os.environ["Q"]}]}],
          open(sys.argv[1], 'w'))
PY

  aws_call bedrock-runtime converse \
    --model-id "$ASK_MODEL" \
    --messages "file://$msg" \
    --system '[{"text":"You are a terse engineering assistant answering a side question. Be direct and concrete. No preamble. If you are not sure, say so."}]' \
    --inference-config '{"maxTokens":700,"temperature":0.2}' \
    --query 'output.message.content[0].text' --output text \
    || die "ask failed"
}

# ---------------------------------------------------------------- list / drain

cmd_list() {
  [ -d "$INBOX" ] || { printf '(inbox empty)\n'; return 0; }
  local any=0
  for f in "$INBOX"/*.note; do
    [ -e "$f" ] || break
    any=1
    printf '%s\n' "$(basename "$f" .note)"
    sed -n '/^--$/,$p' "$f" | tail -n +2 | sed 's/^/    /'
  done
  [ "$any" -eq 1 ] || printf '(inbox empty)\n'
}

cmd_drain() {
  if [ "${1:-}" = "--ack" ]; then
    shift
    [ "$#" -gt 0 ] || die "usage: fm-inbox.sh drain --ack <id>..."
    mkdir -p "$INBOX/handled"
    local id locked=0
    # Under the wake-queue lock, so a concurrent rewake-due sees the note either
    # still pending or already acknowledged, never between the two.
    if load_wake_lib && fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK"; then
      locked=1
    fi
    for id in "$@"; do
      if [ -f "$INBOX/$id.note" ]; then
        mv "$INBOX/$id.note" "$INBOX/handled/$id.note"
        ! valid_note_id "$id" || rm -f -- "$REWOKEN_DIR/$id"
        if [ "$locked" -eq 1 ] && valid_note_id "$id"; then
          open_alert_for_note "$INBOX/handled/$id.note" "$id"
          close_alert_for_note_locked "$INBOX/handled/$id.note" "$id" || :
        fi
        printf 'acked %s\n' "$id"
      else
        printf 'already-acked %s\n' "$id"
      fi
    done
    [ "$locked" -eq 0 ] || fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 0
  fi
  cmd_list
  printf '\nAck with: fm-inbox.sh drain --ack <id>...\n'
}

# ---------------------------------------------------------------- unread / rewake-due

# Pending note ids, oldest first: every id starts with its capture epoch.
pending_note_ids() {
  local f
  for f in "$INBOX"/*.note; do
    [ -f "$f" ] || continue
    f=${f##*/}
    printf '%s\n' "${f%.note}"
  done | LC_ALL=C sort -t- -k1,1n -k2
}

# Acknowledged handoff notes (request id handoff:<item>) captured at least
# REWAKE_SECONDS ago that have no reply and whose backlog row is no longer open:
# a handoff closed without an answer, which nothing else would resurface. A row
# still queued, in flight or held gets its reply when it closes, so it is not
# listed, nor is a row bin/fm-backlog-handoff.sh moved to a secondmate
# (.handed-off/<item>), which closes in that home and is answered by
# close-handed-off from the mate's terminal line. A row that cannot be read is
# listed rather than hidden. One
# tab-separated line each, oldest first: note id, captured at, item, summary.
# handled/ only grows and few of its notes are handoffs, while the session-start
# digest runs this on its bounded blocking path, so one awk pass reads every
# note's header request id and only handoff notes cost a fork each.
# The loop reads that pass's rows on stdin, so no command inside it may read stdin.
unreplied_handoff_rows() {
  local now f id rid item captured at summary show state
  [ -d "$INBOX/handled" ] || return 0
  now=${FM_INBOX_NOW:-$(date +%s)}
  find "$INBOX/handled" -maxdepth 1 -type f -name '*.note' -exec awk '
    FNR == 1 { header = 1 }
    !header { next }
    /^--$/ { header = 0; next }
    /^request_id=/ { if (substr($0, 12) ~ /^handoff:./) print FILENAME "\t" substr($0, 12); header = 0 }
  ' {} + 2>/dev/null | while IFS=$'\t' read -r f rid; do
    [ -f "$f" ] || continue
    id=${f##*/}
    id=${id%.note}
    [ ! -f "$REPLIES/$id" ] || continue
    item=${rid#handoff:}
    [ ! -f "$INBOX/.handed-off/$item" ] || continue
    captured=${id%%-*}
    case "$captured" in ''|*[!0-9]*) continue ;; esac
    [ $((now - captured)) -ge "$REWAKE_SECONDS" ] || continue
    if show=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
        FM_CONFIG_OVERRIDE="$CONFIG" "$FM_ROOT/bin/fm-tasks-axi.sh" show "$item" 2>/dev/null </dev/null); then
      state=$(printf '%s\n' "$show" | sed -n 's/^  state: //p' | head -n 1)
      [ "$state" = "done" ] || continue
    fi
    at=$(sed -n '/^--$/q;s/^at=//p' "$f" | head -n 1)
    summary=$(note_summary_from_body "$(read_note_body "$f")")
    printf '%s\t%s\t%s\t%s\n' "$id" "${at:-unknown}" "$item" "$summary"
  done | LC_ALL=C sort -t- -k1,1n -k2
}

cmd_unread() {
  local json=0 ids total=0 id path at summary rows='' unreplied item
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) json=1; shift ;;
      *) die "usage: fm-inbox.sh unread [--json]" ;;
    esac
  done
  ids=$(pending_note_ids)
  for id in $ids; do
    path="$INBOX/$id.note"
    [ -f "$path" ] || continue
    total=$((total + 1))
    [ "$total" -le "$UNREAD_BOUND" ] || continue
    at=$(sed -n '/^--$/q;s/^at=//p' "$path" | head -n 1)
    summary=$(note_summary_from_body "$(read_note_body "$path")")
    rows="$rows$id"$'\t'"${at:-unknown}"$'\t'"$summary"$'\n'
  done
  unreplied=$(unreplied_handoff_rows)
  if [ "$json" -eq 1 ]; then
    need_python
    { printf '%s' "$rows"; printf '%s\n' '--unreplied--'; printf '%s' "$unreplied"; } | python3 -c '
import json, sys
total, bound = int(sys.argv[1]), int(sys.argv[2])
notes, unreplied = [], []
target = notes
for line in sys.stdin.read().splitlines():
    if line == "--unreplied--":
        target = unreplied
        continue
    if not line:
        continue
    if target is notes:
        note_id, at, summary = (line.split("\t", 2) + ["", ""])[:3]
        notes.append({"id": note_id, "at": at, "summary": summary})
    else:
        note_id, at, item, summary = (line.split("\t", 3) + ["", "", ""])[:4]
        unreplied.append({"id": note_id, "at": at, "item": item, "summary": summary})
json.dump({"schema": "fm-inbox-unread.v1", "total": total, "bound": bound,
           "notes": notes, "more": max(total - bound, 0),
           "unreplied_handoffs": unreplied}, sys.stdout, separators=(",", ":"))
sys.stdout.write("\n")' "$total" "$UNREAD_BOUND"
    return 0
  fi
  if [ "$total" -eq 0 ]; then
    printf '(no unread inbox notes)\n'
  else
    printf '%s unread inbox note(s), oldest first; acknowledge each handled note with fm-inbox.sh drain --ack <id>:\n' "$total"
    printf '%s' "$rows" | while IFS=$'\t' read -r id at summary; do
      printf '  %s  %s  %s\n' "$id" "$at" "$summary"
    done
    [ "$total" -le "$UNREAD_BOUND" ] \
      || printf '  ... and %s more (fm-inbox.sh list shows every note)\n' "$((total - UNREAD_BOUND))"
  fi
  [ -n "$unreplied" ] || return 0
  total=$(printf '%s\n' "$unreplied" | grep -c .)
  printf '%s acknowledged handoff note(s) with no reply and no open backlog row; the sender has heard nothing, so answer each with fm-inbox.sh reply <id>:\n' \
    "$total"
  printf '%s\n' "$unreplied" | head -n "$UNREAD_BOUND" | while IFS=$'\t' read -r id at item summary; do
    printf '  %s  %s  handoff %s  %s\n' "$id" "$at" "$item" "$summary"
  done
  [ "$total" -le "$UNREAD_BOUND" ] \
    || printf '  ... and %s more (fm-inbox.sh unread --json lists every one)\n' "$((total - UNREAD_BOUND))"
}

# One check wake per note that is still pending a full REWAKE_SECONDS after its
# capture or its last re-wake. The pending test, the append and the marker write
# share the wake-queue lock, so an acknowledgement that lands first wins and a
# note whose earlier wake is still queued gets no second row.
cmd_rewake_due() {
  local now id path last captured age summary queued
  [ "$#" -eq 0 ] || die "usage: fm-inbox.sh rewake-due"
  [ -d "$INBOX" ] || return 0
  now=${FM_INBOX_NOW:-$(date +%s)}
  for id in $(pending_note_ids); do
    last=$(cat "$REWOKEN_DIR/$id" 2>/dev/null || true)
    case "$last" in ''|*[!0-9]*) last=${id%%-*} ;; esac
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    [ $((now - last)) -ge "$REWAKE_SECONDS" ] || continue
    path="$INBOX/$id.note"
    [ -f "$path" ] || continue
    summary=$(note_summary_from_body "$(read_note_body "$path")")
    captured=${id%%-*}
    case "$captured" in ''|*[!0-9]*) captured=$last ;; esac
    age=$(( (now - captured) / 3600 ))
    load_wake_lib || die "cannot load the wake library to re-wake note $id"
    mkdir -p "$REWOKEN_DIR" || die "cannot create $REWOKEN_DIR to record re-wakes"
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || die "cannot take the wake-queue lock"
    queued=$(fm_wake_queued_keys_locked check)
    if [ -f "$path" ] && ! printf '%s\n' "$queued" | grep -Fxq "inbox:$id" \
      && fm_wake_append_locked check "inbox:$id" \
        "check: captain inbox note $id still unacknowledged after ${age}h - $summary"; then
      note_announced "$id" || mark_announced "$id" 2>/dev/null || true
      if printf '%s\n' "$now" 2>/dev/null >"$REWOKEN_DIR/$id"; then
        printf 'rewoke %s\n' "$id"
      else
        printf 'fm-inbox: re-woke note %s but could not record it under %s\n' "$id" "$REWOKEN_DIR" >&2
      fi
    fi
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  done
}

# ---------------------------------------------------------------- dispatch

case "${1:-}" in
  note)     shift; inbox_queue_lock_start; cmd_note "$@" ;;
  announce) shift; inbox_queue_lock_start; cmd_announce "$@" ;;
  reply)    shift; cmd_reply "$@" ;;
  close-reply) shift; cmd_close_reply "$@" ;;
  close-handed-off) shift; cmd_close_handed_off "$@" ;;
  handed-in) shift; cmd_handed_in "$@" ;;
  receipts) shift; cmd_receipts "$@" ;;
  ready)    shift; cmd_ready "$@" ;;
  say)      shift; cmd_say "$@" ;;
  status)   shift; cmd_status ;;
  ask)      shift; cmd_ask "$@" ;;
  list)     shift; cmd_list ;;
  drain)    shift; cmd_drain "$@" ;;
  unread)   shift; cmd_unread "$@" ;;
  rewake-due) shift; cmd_rewake_due "$@" ;;
  ''|-h|--help|help)
    # The whole header block, found rather than counted: everything after the
    # shebang up to the first line that is not a comment. A fixed line range
    # silently truncates this help the next time the header grows, and the last
    # thing to fall off the end is the PRIVACY paragraph, which is the one place
    # a new operator is told which subcommands send anything off this host.
    awk 'NR == 1 { next }
         /^#/ { sub(/^# ?/, ""); print; next }
         { exit }' "${BASH_SOURCE[0]}" ;;
  *) die "unknown subcommand: $1 (try --help)" ;;
esac

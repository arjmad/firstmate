#!/usr/bin/env bash
# Hand already-identified, in-scope backlog items off from the main firstmate
# backlog to a secondmate's own home backlog. Use this when a secondmate is
# created (or whenever an existing queued item should become its domain's work)
# so the secondmate owns its queue from day one instead of the item staying
# stranded in the main backlog.
#
# Scope-matching is firstmate's JUDGMENT: you pass the task-id keys you have
# already judged in-scope for the secondmate. This script performs only the
# fleet-level validation that the backlog backend cannot know, then DELEGATES
# the actual item move to `tasks-axi mv`, the single owner of the backlog
# format. Delegating the move is the durability end-state: it removes the awk
# that used to re-implement block extraction and insertion here, so the format
# has exactly one parser and cannot drift out of sync (the body-orphaning class
# of bug fixed in PR #401 was exactly that drift).
#
# What this script still owns (never delegated):
#   - resolving the secondmate home from data/secondmates.md;
#   - proving the destination is a genuine seeded secondmate home
#     (.fm-secondmate-home marker, AGENTS.md + bin/), never a project clone, the
#     active home, or the firstmate repo;
#   - moving only `## Queued` items, refusing `## In flight` and historical
#     `## Done` records, which must stay with their home for pruning or
#     archiving;
#   - the multi-key classification and idempotent per-key reporting: a key
#     already present in the secondmate backlog is reported and skipped, and if
#     any key matches neither backlog nothing is moved;
#   - warning, after a successful move, when a moved key still owes a public
#     relay reply bound to main/<key>, or when this home has an open public loop
#     with nothing owed, because routing work out does not close that loop. The
#     move is not blocked: rebinding or rechain is a relay-side decision the
#     caller makes.
#
# What `tasks-axi mv <id>... --to <dest>` owns: moving each full item BLOCK
# byte-exact (header, body lines, blank separators, and indented pseudo-headings
# such as `  ## Intent`), preserving destination section placement, and moving a
# whole connected set (a blocker and its dependents) atomically with blocked-by
# links preserved. It refuses a move that would strand a dependency across the
# two files; that error is surfaced verbatim and nothing is moved.
#
# Item bodies must use at least two leading spaces. The helper refuses a selected
# item with a single-space or tab-indented continuation rather than risk leaving
# it orphaned, because tasks-axi treats only two-or-more-space lines as body.
# The move needs compatible `tasks-axi` on PATH, including atomic multi-ID `mv`
# support. Bootstrap requires a compatible build fleet-wide, so this works
# everywhere; the `config/backlog-backend=manual` knob only governs firstmate's
# own hand-editing of its own backlog, not this validated helper. Idempotent:
# re-running converges. Atomic: on any move failure nothing moves.
# Every move names its markdown backlog files explicitly and pins
# `--backend markdown`, so a `.tasks.toml` in the caller's working directory
# cannot redirect the move to another backend.
# See AGENTS.md project management and task lifecycle.
# Remote routes use an outbox handoff: one atomic local tasks-axi mv removes the
# selected set from the dispatchable backlog into data/handoff/<id>.outbox.md,
# then an idempotent confined transfer and fm-backlog-receive.sh deliver it.
# A present outbox remains the remote retry trigger only until backlog receipt
# is confirmed, then it is released independently of the best-effort receiver
# wake. The wake remains separately tracked by one pending-reply correlation and
# is retried by later resumes and handoffs without blocking new backlog work.
# An undelivered wake stays retryable under that same correlation even after the
# watcher escalates its unknown delivery; only confirmed delivery prevents a
# resend. A prepared local wake is bound to the exact sorted
# requested-key batch; an unrelated handoff to that mate refuses until the
# original batch is retried, so it cannot discard wake intent for work that
# already moved. No two-phase journal exists.
# Every newly durable backlog delivery attempts one marked wake to the receiving
# endpoint. A local route moves directly into the destination backlog, and a
# missing or rejected local wake makes that command fail with the move intact so
# rerunning the same handoff retries its prepared wake intent. After a durable
# remote receipt, the outbox is released and the handoff succeeds regardless of
# the best-effort wake outcome; an undelivered remote wake remains separately
# tracked in wake-pending state and is retried under the same correlation by
# later resumes and handoffs. If wake-pending state cannot be recorded, the wake
# is reported as DROPPED and marker removal is attempted while the mate still
# owns reconciliation from its durable backlog. Any unsafe, invalid, delivered,
# or undeletable stale marker is reported and ignored by later resumes and
# handoffs, so wake-state cleanup neither suppresses a new wake nor fails a
# completed remote handoff.
#
# Forwarding rows (fork patch,
# docs/fork-decisions/2026-12-01-handoff-forwarding-row.md). A requester that
# follows the source row, such as Jade's my_handoffs reading the
# `jade-request: <id>` body line, would lose the row when it moves. So every
# handed-off row leaves a forwarding row under the same id in this home's
# backlog: its title opens `Handed off to secondmate <id>: `, its body holds the
# `Handed off to: <id>` line bin/fm-backlog-row-lib.sh defines, every
# `<name>-request: <id>` line the moved row carried, and `Owner: fleet`, and it
# is held `external` with no back-on date, so it is never ready work.
# The work's own body, deps, and Due, Batch, Asked and Covers lines stay only
# on the moved row, so closing the forwarding row fires none of their actions.
# It is built from the moved copy (the secondmate backlog, or the remote
# outbox before delivery), so a rerun or --resume-pending after an interrupted
# handoff rebuilds a missing one; a remote outbox is not delivered until its
# forwarding rows exist. A key whose forwarding row names the same secondmate
# is reported as already handed off, even after the mate's copy has left its
# backlog; one naming another secondmate refuses, so a forwarding row is never
# moved or handed on. Each handed-off key is also recorded under
# state/inbox/.handed-off/ (mark_handed_off) and as handed in to the mate
# (bin/fm-inbox.sh handed-in), so the mate's own close of its copy reports the
# outcome on its parent channel, and bin/fm-inbox.sh close-handed-off closes
# the forwarding row from that report, with its PR link.
# --resume-pending also records, local or remote, each row this home still
# watches that a mate holds from a handoff made before the mate recorded
# handed-in rows (adopt_handed_off_rows).
#
# A sender whose backend switch selects fleet-tasks (bin/fm-tasks-axi-lib.sh
# fm_tasks_axi_backend) keeps its rows in the Fleet Tasks store, which has no
# move, delete or dependency removal. Its rows are read through the one read
# seam (bin/fm-backlog-read-lib.sh fm_backlog_read_file) into a private
# markdown snapshot, which every check above reads; the same `tasks-axi mv`
# moves the rows out of a copy of it, through the stage below, into the
# destination, and data/backlog.md is never read or written. The store row itself becomes the forwarding row in place, under
# the row control locks the move holds: before the move it is held `external`
# with the forwarding row's reason (the parked lane), so it leaves dispatch
# before any copy lands, and that hold is this handoff's durable record (its
# copy, as read before the hold, waits in state/.backlog-handoff-<id>.stage.md
# until the move takes it, so a rerun keeps the row's own hold); after
# the move it is retitled and given the forwarding body, and each due_at,
# batch_tag or asked_person column whose Due:, Batch: or Asked: line moved with
# the copy is cleared (a column with no such line stays). A rerun or
# --resume-pending finishes a row so held whose copy is in the outbox or
# delivered; a copy whose store row is not so held is another row under the
# same id and is left alone, with a warning, as is a key the store lacks. Nothing is removed from the store. The row keeps its kind, repo,
# priority and any dependency edges, which the store cannot change or drop. A
# captain call or an idea refuses before anything moves, because the store
# holds the first only through his answer and closes the second only with his
# words, and so does a row an unfinished handoff to another secondmate holds.
# That route needs a receiver that keeps a markdown backlog, whatever
# TASKS_AXI_BACKEND says.
#
# A store sender first asks the receiver which backlog it keeps
# (receiver_backend: bin/fm-backlog-receive.sh --backend, through bin/fm-on.sh
# for a remote mate). A receiver that keeps its backlog in the same Fleet
# Tasks store, under its own home, takes the rows as one store edit each of
# the row's home, then the wake (store_home_handoff; fork patch,
# docs/fork-decisions/2026-12-11-fleet-tasks-homes.md): no move, no outbox,
# no forwarding row and no handoff record, with the same refusals and locks.
# It also refuses, naming the way by hand, beside an unfinished outbox
# handoff to the mate, a dependency link that would cross homes, and a row
# owed a handoff note's reply. A rerun of the same command finishes one that
# stopped, and a wake that did not go stays pending for --resume-pending. A
# receiver that cannot be asked now (a remote mate that does not answer), or
# answers anything else, refuses before any write.
# Usage: fm-backlog-handoff.sh <secondmate-id> <item-key>...
#        fm-backlog-handoff.sh --resume-pending
set -eu

case "${1:-}" in
  -h|--help) awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"; exit 0 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
REG="$DATA/secondmates.md"
MAIN_BACKLOG="$DATA/backlog.md"
# The local route's secondmate home, once resolved (record_handed_in).
SUB_HOME=
# shellcheck source=bin/fm-tasks-axi-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# The sender's backend, read from the backlog root, the data directory's
# parent, as every backlog path does (bin/fm-backlog-transition-lib.sh
# fm_backlog_root): markdown or fleet-tasks (the header's store sender). An
# unreadable configuration or any other backend refuses before any write.
# The transition and read libraries are sourced only in subshells, so the
# Fleet Tasks client identity they export (TASKS_AXI_BACKEND among it) never
# reaches the receive, wake or handed-in children this script runs.
# shellcheck disable=SC1091  # Sourced in a subshell to keep this script's shell state.
STORE_ROOT=$(. "$SCRIPT_DIR/fm-backlog-transition-lib.sh" && fm_backlog_root "$DATA" 2>/dev/null) || STORE_ROOT=
SENDER_BACKEND=$(fm_tasks_axi_backend "$STORE_ROOT" 2>/dev/null) || SENDER_BACKEND=unreadable
[ -n "$STORE_ROOT" ] || SENDER_BACKEND=unreadable
case "$SENDER_BACKEND" in
markdown | fleet-tasks) ;;
*)
  printf '%s: this home keeps its backlog in neither markdown nor Fleet Tasks (bin/fm-tasks-axi-lib.sh fm_tasks_axi_backend: %s); nothing was handed off\n' \
    "$(basename "$0")" "$SENDER_BACKEND" >&2
  exit 1
  ;;
esac
# How messages name the sender's backlog.
MAIN_LABEL=$MAIN_BACKLOG
STORE_CACHE=
if [ "$SENDER_BACKEND" = fleet-tasks ]; then
  STORE_CACHE=$(
    umask 077
    mktemp -d "${TMPDIR:-/tmp}/fm-handoff-store.XXXXXX"
  ) || {
    echo "error: no scratch directory for the Fleet Tasks snapshot; nothing was handed off" >&2
    exit 1
  }
  # The private snapshot store_snapshot_refresh writes; until the first read
  # it does not exist, so no check can fall back to data/backlog.md.
  MAIN_BACKLOG="$STORE_CACHE/backlog.fleet-tasks.md"
  MAIN_LABEL='the Fleet Tasks store'
fi
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-public-followup-lib.sh
. "$SCRIPT_DIR/fm-public-followup-lib.sh"
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$SCRIPT_DIR/fm-pending-reply-lib.sh"
# shellcheck source=bin/fm-backlog-row-lib.sh
. "$SCRIPT_DIR/fm-backlog-row-lib.sh"

RECEIVER_WAKE_MESSAGE='New routed work is in your backlog. Run bin/fm-session-start.sh now, then act on the routed task.'

ACTIVE_HANDOFF_LOCK=
ACTIVE_REGISTRY_LOCK=
RECEIVER_WAKE_IGNORE_ID=
MOVE_ROW_LOCKS=()

# The store's token, fetched once per run into STORE_TOKEN, which this shell
# never exports, so the children it starts outside the store subshells never
# see it; STORE_TOKEN_TRIED, passed into each store subshell as the
# library's FM_BACKLOG_FT_TOKEN_TRIED, keeps a failed fetch from being retried.
STORE_TOKEN=
STORE_TOKEN_TRIED=
store_token() {
  [ -z "$STORE_TOKEN_TRIED" ] || return 0
  STORE_TOKEN_TRIED=1
  # shellcheck disable=SC1091  # Sourced in a subshell to keep this script's shell state.
  STORE_TOKEN=$(. "$SCRIPT_DIR/fm-backlog-transition-lib.sh" && fm_backlog_fleet_tasks_token \
    && printf '%s' "${TASKS_AXI_FLEET_TASKS_TOKEN:-}") || STORE_TOKEN=
}

# Inside a store subshell: the token store_token fetched, else the mark that
# it was tried.
store_token_use() {
  if [ -n "$STORE_TOKEN" ]; then
    export TASKS_AXI_FLEET_TASKS_TOKEN="$STORE_TOKEN"
  else
    FM_BACKLOG_FT_TOKEN_TRIED=$STORE_TOKEN_TRIED
  fi
}

# A store sender's rows, read again into its private snapshot ($MAIN_BACKLOG),
# so a check that follows a store write sees the store as it now is.
store_snapshot_refresh() {
  local path
  store_token
  # shellcheck disable=SC1091  # Sourced in a subshell to keep this script's shell state.
  path=$(store_token_use && . "$SCRIPT_DIR/fm-backlog-transition-lib.sh" && . "$SCRIPT_DIR/fm-backlog-read-lib.sh" \
    && fm_backlog_read_file "$DATA" "$STORE_CACHE") || {
    echo "error: the Fleet Tasks store could not be read; nothing more was handed off" >&2
    return 1
  }
  [ "$path" = "$MAIN_BACKLOG" ] || {
    echo "error: the Fleet Tasks snapshot landed at $path, not $MAIN_BACKLOG" >&2
    return 1
  }
}

# Run one tasks-axi write against the store sender's Fleet Tasks rows, with
# this home's client identity, in a subshell (see the backend check above).
# Its output comes back only on failure.
store_axi() {  # <tasks-axi args...>
  local out
  store_token
  # shellcheck disable=SC1091  # Sourced in a subshell to keep this script's shell state.
  if out=$(store_token_use && . "$SCRIPT_DIR/fm-backlog-transition-lib.sh" && cd "$STORE_ROOT" \
    && fm_backlog_fleet_tasks_client "$STORE_ROOT" && unset TASKS_AXI_FILE \
    && tasks-axi "$@" --backend fleet-tasks 2>&1); then
    return 0
  fi
  [ -z "$out" ] || printf '%s\n' "$out" | head -n 3 >&2
  return 1
}

# The hold reason of a forwarding row for secondmate <id>.
forwarding_reason() {  # <secondmate-id>
  printf 'handed off to secondmate %s, closes when it reports the outcome' "$1"
}

# Whether <file> holds <key> open under the forwarding row's external hold for
# secondmate <id>: in the store snapshot, the record that this handoff took
# the row; in a moved copy, a hold the copy must not keep.
row_handoff_held() {  # <file> <key> <secondmate-id>
  awk -v key="$2" -v hold="(hold: $(forwarding_reason "$3"))" '
    /^- \[ \] / {
      rest = $0
      sub(/^- \[ \] +/, "", rest)
      id = rest
      sub(/[ \t].*/, "", id)
      if (id != key) next
      found = (index($0, hold) > 0 && index($0, "(hold-kind: external)") > 0)
      exit
    }
    END { exit !found }
  ' "$1"
}

# A store sender's move source: the durable per-mate stage that keeps each
# row's copy as it read before this handoff held it (store_hold_for_move);
# a markdown sender moves out of its backlog file.
move_source() {  # <secondmate-id>
  if [ "$SENDER_BACKEND" = fleet-tasks ]; then
    printf '%s\n' "$STATE/.backlog-handoff-$1.stage.md"
  else
    printf '%s\n' "$MAIN_BACKLOG"
  fi
}

# Stage each store row a move takes, then hold it with the forwarding row's
# reason, so it leaves dispatch before any copy lands. Staging is a tasks-axi
# mv out of a scratch copy of the snapshot into the stage, so a refusal (a
# dependency it would strand) comes before any row is held, and the staged
# copy keeps the row's own hold. A row an earlier run already staged and
# held keeps that copy; a staged copy whose store row is not held for this
# handoff is stale and is staged again. A failed hold leaves the rows staged
# and held so far for a rerun of the handoff.
store_hold_for_move() {  # <secondmate-id> <keys...>
  local id=$1 key trial out stage
  local -a fresh=()
  shift
  [ "$SENDER_BACKEND" = fleet-tasks ] || return 0
  stage=$(move_source "$id")
  validate_backlog_file "handoff stage" "$stage" || return 1
  seed_backlog_scaffold "$stage"
  for key in "$@"; do
    if backlog_key_section "$stage" "$key" >/dev/null 2>&1; then
      ! row_handoff_held "$MAIN_BACKLOG" "$key" "$id" || continue
      tasks-axi rm "$key" --file "$stage" --backend markdown >/dev/null 2>&1 || {
        echo "error: a stale staged copy of $key could not be cleared from $stage; nothing was moved" >&2
        return 1
      }
    fi
    fresh+=("$key")
  done
  if [ "${#fresh[@]}" -gt 0 ]; then
    trial=$(
      umask 077
      mktemp -d "${TMPDIR:-/tmp}/fm-handoff-trial.XXXXXX"
    ) || return 1
    if ! cp -- "$MAIN_BACKLOG" "$trial/source.md" ||
      ! out=$(tasks-axi mv "${fresh[@]}" --file "$trial/source.md" --to "$stage" --backend markdown 2>&1); then
      rm -rf -- "$trial"
      [ -z "${out:-}" ] || printf '%s\n' "$out" >&2
      echo "error: the move out of the Fleet Tasks store would fail; nothing was held or moved" >&2
      return 1
    fi
    rm -rf -- "$trial"
  fi
  for key in "$@"; do
    store_axi hold "$key" --kind external --reason "$(forwarding_reason "$id")" || {
      printf 'error: %s could not be held in the Fleet Tasks store; nothing was moved (rows staged and held so far wait for a rerun of this handoff)\n' "$key" >&2
      return 1
    }
  done
}

# The stage goes once the move has taken every row out of it.
release_stage() {  # <secondmate-id>
  local stage
  [ "$SENDER_BACKEND" = fleet-tasks ] || return 0
  stage=$(move_source "$1")
  [ ! -f "$stage" ] || [ "$(outbox_item_count "$stage")" -gt 0 ] || rm -f -- "$stage"
}

# A copy taken after its store row was held keeps that hold, which only a
# lost stage leaves to happen; the moved work must not keep it, so it is
# lifted in <dest>.
strip_handoff_holds() {  # <secondmate-id> <dest> <keys...>
  local id=$1 dest=$2 key
  shift 2
  [ "$SENDER_BACKEND" = fleet-tasks ] || return 0
  for key in "$@"; do
    row_handoff_held "$dest" "$key" "$id" || continue
    tasks-axi unhold "$key" --file "$dest" --backend markdown >/dev/null 2>&1 || {
      echo "error: the copy of $key in $dest kept its handoff hold" >&2
      return 1
    }
  done
}

# Why the store cannot hand <key> to secondmate <id>, or nothing: a captain
# call's hold changes only through his answer, and an idea closes only with
# his words, so the way back could not close it; and a row an unfinished
# handoff to another secondmate holds is that handoff's to finish.
store_row_refusal() {  # <key> <secondmate-id>
  [ "$SENDER_BACKEND" = fleet-tasks ] || return 0
  awk -v key="$1" -v mate="$2" '
    /^- \[[ x]\] / {
      rest = $0
      sub(/^- \[[ x]\] +/, "", rest)
      id = rest
      sub(/[ \t].*/, "", id)
      if (id != key) next
      if ($0 ~ /\(hold-kind: captain\)/ || $0 ~ /\(kind: captain\)/) print "it is a captain call, whose hold changes only through his answer"
      else if ($0 ~ /\(kind: idea\)/) print "it is an idea, which the store closes only with his words"
      else if (match($0, /\(hold: handed off to secondmate [A-Za-z0-9._-]+, closes when it reports the outcome\)/)) {
        other = substr($0, RSTART + 32)
        sub(/,.*/, "", other)
        if (other != mate) print "an unfinished handoff to secondmate " other " holds it; rerun that handoff"
      }
      exit
    }
  ' "$MAIN_BACKLOG"
}
# The rows a move takes hold their control locks (the ones bin/fm-tasks-axi.sh
# claim takes) from the claim re-check through the mv, so an operator's claim
# lands either before the check, which refuses it, or after the move.
lock_rows_for_move() {  # <keys...>
  local key claimer meta_lock
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    if ! fm_lock_acquire_wait_max "$STATE/.control-$key.lock" "${FM_HANDOFF_ROW_LOCK_SECS:-30}"; then
      echo "error: the control lock for $key was not freed; nothing was moved" >&2
      release_move_row_locks
      return 1
    fi
    MOVE_ROW_LOCKS+=("$STATE/.control-$key.lock")
  done < <(printf '%s\n' "$@" | LC_ALL=C sort -u)
  # A store sender's snapshot predates the locks, so it is read again and
  # each row must still be queued ordinary work, as the classification found.
  # A fresh dispatch holds the task's meta lock, not its control lock, from
  # its row check through its claim (bin/fm-spawn.sh), so a store sender
  # holds each row's meta lock too: a dispatch either claims the row before
  # the read below, which then refuses it, or reads it after the move, in
  # another home, as not found.
  if [ "$SENDER_BACKEND" = fleet-tasks ]; then
    while IFS= read -r key; do
      [ -n "$key" ] || continue
      if ! meta_lock=$(fm_meta_lock_path "$STATE/$key.meta") \
        || ! fm_lock_acquire_wait_max "$meta_lock" "${FM_HANDOFF_ROW_LOCK_SECS:-30}"; then
        echo "error: the dispatch lock for $key was not freed; nothing was moved" >&2
        release_move_row_locks
        return 1
      fi
      MOVE_ROW_LOCKS+=("$meta_lock")
    done < <(printf '%s\n' "$@" | LC_ALL=C sort -u)
    store_snapshot_refresh || {
      release_move_row_locks
      return 1
    }
    for key in "$@"; do
      if [ "$(backlog_key_section "$MAIN_BACKLOG" "$key" 2>/dev/null || true)" != '## Queued' ] ||
        fm_backlog_forwarding_row "$MAIN_BACKLOG" "$key" >/dev/null || [ -n "$(store_row_refusal "$key" "$ID")" ]; then
        printf 'error: %s changed in the Fleet Tasks store since it was read; nothing was moved\n' "$key" >&2
        release_move_row_locks
        return 1
      fi
    done
  fi
  for key in "$@"; do
    if claimer=$(backlog_key_claimed "$MAIN_BACKLOG" "$key"); then
      printf 'error: refusing to hand off %s: it is claimed by %s, whose work it is until it is released; nothing was moved\n' "$key" "$claimer" >&2
      release_move_row_locks
      return 1
    fi
  done
}
release_move_row_locks() {
  local lock
  for lock in ${MOVE_ROW_LOCKS[@]+"${MOVE_ROW_LOCKS[@]}"}; do
    fm_lock_release "$lock" || true
  done
  MOVE_ROW_LOCKS=()
}
release_remote_locks() {
  release_move_row_locks
  if [ -n "$ACTIVE_HANDOFF_LOCK" ]; then
    fm_lock_release "$ACTIVE_HANDOFF_LOCK"
    ACTIVE_HANDOFF_LOCK=
  fi
  if [ -n "$ACTIVE_REGISTRY_LOCK" ]; then
    fm_lock_release "$ACTIVE_REGISTRY_LOCK"
    ACTIVE_REGISTRY_LOCK=
  fi
}
on_exit() {
  release_remote_locks
  [ -z "$STORE_CACHE" ] || rm -rf -- "$STORE_CACHE"
}
trap on_exit EXIT
trap 'exit 1'"$FM_TRAP_SUBST_CLOSE" HUP INT TERM

sha256_file() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'; else sha256sum "$1" | awk '{print $1}'; fi
}

RESUME_PENDING=0
if [ "${1:-}" = --resume-pending ]; then
  [ "$#" -eq 1 ] || {
    echo "usage: fm-backlog-handoff.sh --resume-pending" >&2
    exit 1
  }
  RESUME_PENDING=1
  ID=
  shift
else
  [ "$#" -ge 2 ] || {
    echo "usage: fm-backlog-handoff.sh <secondmate-id> <item-key>..." >&2
    exit 1
  }
  ID=$1
  case "$ID" in '' | *[!A-Za-z0-9._-]*)
    echo "error: unsafe secondmate id: $ID" >&2
    exit 1
    ;;
  esac
  shift
fi

secondmate_home() {
  local id=$1 home
  [ -f "$REG" ] || {
    echo "error: no secondmate registry at $REG" >&2
    return 1
  }
  home=$(secondmate_registry_field "$REG" "$id" home || true)
  [ -n "$home" ] || {
    echo "error: secondmate $id has no home in $REG" >&2
    return 1
  }
  printf '%s\n' "$home"
}

path_is_ancestor_of() {
  local ancestor=$1 path=$2
  [ -n "$ancestor" ] || return 1
  [ -n "$path" ] || return 1
  [ "$ancestor" != "$path" ] || return 1
  case "$path" in
  "$ancestor"/*) return 0 ;;
  esac
  return 1
}

resolved_existing_dir() {
  local path=$1
  [ -d "$path" ] || {
    echo "error: firstmate home does not exist or is not a directory: $path" >&2
    return 1
  }
  cd "$path" && pwd -P
}

validate_operational_dirs() {
  local abs_home=$1 abs_active_home=$2 abs_root=$3 name dir abs_dir
  for name in data state config projects; do
    dir="$abs_home/$name"
    if [ -L "$dir" ] && [ ! -e "$dir" ]; then
      echo "error: secondmate $name directory must resolve inside the secondmate home: $dir" >&2
      return 1
    fi
    if [ -d "$dir" ]; then
      abs_dir=$(cd "$dir" && pwd -P)
    elif [ -e "$dir" ]; then
      echo "error: secondmate $name path is not a directory: $dir" >&2
      return 1
    else
      abs_dir="$abs_home/$name"
    fi
    if ! path_is_ancestor_of "$abs_home" "$abs_dir"; then
      echo "error: secondmate $name directory must resolve inside the secondmate home: $dir" >&2
      return 1
    fi
    if [ "$abs_dir" = "$abs_active_home" ] || path_is_ancestor_of "$abs_active_home" "$abs_dir"; then
      echo "error: secondmate $name directory cannot be inside the active firstmate home: $dir" >&2
      return 1
    fi
    if [ "$abs_dir" = "$abs_root" ] || path_is_ancestor_of "$abs_root" "$abs_dir"; then
      echo "error: secondmate $name directory cannot be inside the firstmate repo: $dir" >&2
      return 1
    fi
  done
}

validate_secondmate_home() {
  local id=$1 home=$2 abs_home abs_active_home abs_root marker_id
  abs_home=$(resolved_existing_dir "$home") || return 1
  abs_active_home=$(resolved_existing_dir "$FM_HOME")
  abs_root=$(resolved_existing_dir "$FM_ROOT")
  if [ "$abs_home" = "/" ]; then
    echo "error: secondmate home cannot be the filesystem root: $home" >&2
    return 1
  fi
  if [ "$abs_home" = "$abs_active_home" ]; then
    echo "error: secondmate home cannot be the active firstmate home: $home" >&2
    return 1
  fi
  if [ "$abs_home" = "$abs_root" ]; then
    echo "error: secondmate home cannot be the firstmate repo: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_active_home" "$abs_home"; then
    echo "error: secondmate home cannot be inside the active firstmate home: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_root" "$abs_home"; then
    echo "error: secondmate home cannot be inside the firstmate repo: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_home" "$abs_active_home"; then
    echo "error: secondmate home cannot be an ancestor of the active firstmate home: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_home" "$abs_root"; then
    echo "error: secondmate home cannot be an ancestor of the firstmate repo: $home" >&2
    return 1
  fi
  validate_operational_dirs "$abs_home" "$abs_active_home" "$abs_root" || return 1
  if [ ! -f "$abs_home/.fm-secondmate-home" ]; then
    echo "error: firstmate home $home is not a seeded secondmate home" >&2
    return 1
  fi
  marker_id=$(cat "$abs_home/.fm-secondmate-home" 2>/dev/null || true)
  if [ "$marker_id" != "$id" ]; then
    echo "error: firstmate home $home is marked for secondmate ${marker_id:-unknown}, expected $id" >&2
    return 1
  fi
  if [ ! -f "$abs_home/AGENTS.md" ]; then
    echo "error: $home is not a firstmate home (missing AGENTS.md)" >&2
    return 1
  fi
  if [ ! -d "$abs_home/bin" ]; then
    echo "error: $home is not a firstmate home (missing bin/)" >&2
    return 1
  fi
  printf '%s\n' "$abs_home"
}

validate_backlog_file() {
  local label=$1 path=$2
  if [ -L "$path" ]; then
    echo "error: $label must not be a symlink: $path" >&2
    return 1
  fi
  if [ -e "$path" ] && [ ! -f "$path" ]; then
    echo "error: $label is not a regular file: $path" >&2
    return 1
  fi
}

# Print the operator holding a key's row through a claim (bin/fm-tasks-axi.sh
# claim: an external hold whose reason is `claimed by <operator>`), or fail.
# A claimed row is that operator's work, so a handoff refuses it.
backlog_key_claimed() {
  local file=$1 key=$2
  [ -f "$file" ] || return 1
  awk -v key="$key" '
    /^- \[ \] / {
      rest = $0
      sub(/^- \[ \] +/, "", rest)
      id = rest
      sub(/[ \t].*/, "", id)
      if (id != key) next
      if ($0 !~ /\(hold-kind: external\)/) exit 1
      if (!match($0, /\(hold: claimed by [^()]*\)/)) exit 1
      print substr($0, RSTART + 18, RLENGTH - 19)
      found = 1
      exit 0
    }
    END { if (!found) exit 1 }
  ' "$file"
}

# Classify a single key by the section it lives under (## In flight /
# ## Queued / ## Done), or return non-zero if no `- [ ] <key>` / `- [x] <key>`
# header exists in the file. This reads only section headings and item header
# lines - never item bodies - so it drives the fleet-level classification (in-
# flight refusal, already-present idempotency, missing-key abort) without
# re-implementing the block/body move semantics that tasks-axi mv owns.
backlog_key_section() {
  local file=$1 key=$2
  [ -f "$file" ] || return 1
  awk -v key="$key" '
    BEGIN { section = "## Queued" }
    /^##[[:space:]]+/ {
      section = $0
      sub(/^##[[:space:]]+/, "## ", section)
      sub(/[[:space:]]+$/, "", section)
      next
    }
    /^- \[[ x]\] / {
      rest = $0
      sub(/^- \[[ x]\] +/, "", rest)
      id = rest
      sub(/[ \t].*/, "", id)
      if (id == key) { print section; found = 1; exit }
    }
    END { exit found ? 0 : 1 }
  ' "$file"
}

backlog_key_noncanonical_body_lines() {
  local file=$1 key=$2
  awk -v key="$key" '
    /^- \[[ x]\] / {
      rest = $0
      sub(/^- \[[ x]\] +/, "", rest)
      id = rest
      sub(/[ \t].*/, "", id)
      if (capturing) exit
      if (id == key) { capturing = 1 }
      next
    }
    capturing && /^##[[:space:]]+/ { exit }
    capturing && /^[[:space:]]/ && !/^  / && /[^[:space:]]/ { print }
  ' "$file"
}

seed_backlog_scaffold() { # <path>
  mkdir -p "$(dirname "$1")"
  [ -f "$1" ] || printf '## In flight\n\n## Queued\n\n## Done\n' >"$1"
}

# A public commitment made through the relay binds its work by home AND id, so an
# item that leaves this home takes that binding out of sync: reconciliation would
# still look for main/<key> while the work now lives in the secondmate's home.
# The move itself stays safe and is never blocked - rebinding is a relay-side
# decision the caller owns - but this is the one moment the staleness is
# detectable, so report it loudly instead of letting the promise go quiet.
# A home that never opted into the relay pays one presence check per key here.
warn_stale_public_commitments() { # <secondmate-id> <moved-key>...
  local id=$1 key out rc
  shift
  for key in "$@"; do
    rc=0
    out=$("$SCRIPT_DIR/fm-public-followup.sh" guard-work main "$key" 2>/dev/null) || rc=$?
    [ "$rc" -ne 0 ] || continue
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    printf 'warning: %s still owes a public reply bound to main/%s; rebind it to secondmate:%s (bin/fm-tasks-axi.sh public-followup bind-work, then bin/fm-public-followup.sh register <obligation-id> --relation <relation-id> --work-home secondmate:%s --work-id %s --generation <n>) or the promised reply will be reconciled against work this home no longer owns.\n' \
      "$key" "$key" "$id" "$id" "$key" >&2
  done
  if fm_pf_relay_active "$FM_HOME" && fm_pf_has_delivered_open_loops "$STATE"; then
    printf 'warning: this home has an open public loop with nothing owed; routing work to secondmate:%s does not close it. Hand it on with bin/fm-public-followup.sh rechain or close it with retire --reason.\n' \
      "$id" >&2
  fi
  # Reporting never changes the handoff's own success: the move already landed.
  return 0
}

# Wake a live receiver after its backlog has become durable. The marked message
# uses the normal endpoint route and verified submit for both placements. A
# failed local wake fails that local handoff, while a failed remote wake is
# handled as the best-effort state described in the script contract above. A
# seeded but not-yet-spawned home is a valid handoff destination, but its missing
# endpoint is reported rather than pretending the task was started.
receiver_wake_batch_id() { # <item-key>...
  local digest
  if command -v shasum >/dev/null 2>&1; then
    digest=$(printf '%s\n' "$@" | LC_ALL=C sort | shasum -a 256 2>/dev/null | awk '{print $1}')
  else
    digest=$(printf '%s\n' "$@" | LC_ALL=C sort | sha256sum 2>/dev/null | awk '{print $1}')
  fi
  printf '%s' "$digest" | grep -Eq '^[a-f0-9]{64}$' || return 1
  printf '%s' "${digest:0:16}"
}

receiver_wake_state_write() { # <secondmate-id> <state>
  local id=$1 value=$2 marker="$STATE/.backlog-handoff-$1.wake-pending" tmp
  case "$id" in '' | *[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$value" in
  pending | confirmed) ;;
  prepared:*) printf '%s' "$value" | grep -Eq '^prepared:[a-f0-9]{16}:[a-f0-9]{16}$' || return 1 ;;
  pending:*) printf '%s' "$value" | grep -Eq '^pending:[a-f0-9]{16}$' || return 1 ;;
  confirmed:*) printf '%s' "$value" | grep -Eq '^confirmed:[a-f0-9]{16}$' || return 1 ;;
  *) return 1 ;;
  esac
  tmp=$(
    umask 077
    mktemp "$STATE/.backlog-handoff-wake.XXXXXX"
  ) || return 1
  if ! printf '%s\n' "$value" >"$tmp" || ! chmod 600 "$tmp" || ! mv -f -- "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
}

receiver_wake_mark() { # <secondmate-id> <prepared|pending> [batch-id]
  local id=$1 wake_phase=$2 batch=${3:-} marker="$STATE/.backlog-handoff-$1.wake-pending" value corr rec
  local wake_state
  case "$wake_phase" in prepared | pending) ;; *) return 1 ;; esac
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
    value=$(cat "$marker" 2>/dev/null || true)
    case "$value" in
    prepared:*)
      corr=${value#*:}
      corr=${corr%%:*}
      rec=$(fm_pending_reply_path "$STATE" "$corr")
      [ -f "$rec" ] && [ ! -L "$rec" ] &&
        [ "$(fm_pending_reply_get "$rec" task_id)" = "$id" ]
      return $?
      ;;
    pending:*)
      receiver_wake_pending_valid "$id"
      return $?
      ;;
    pending) ;;
    *) return 1 ;;
    esac
  fi
  corr=$(fm_pending_reply_create "$FM_HOME" "$STATE" "$id" "$RECEIVER_WAKE_MESSAGE") || return 1
  wake_state="$wake_phase:$corr"
  if [ "$wake_phase" = prepared ]; then
    printf '%s' "$batch" | grep -Eq '^[a-f0-9]{16}$' || return 1
    wake_state="$wake_state:$batch"
  fi
  if ! receiver_wake_state_write "$id" "$wake_state"; then
    fm_pending_reply_discard_undelivered "$STATE" "$corr" || true
    return 1
  fi
}

receiver_wake_mark_pending() { # <secondmate-id>
  receiver_wake_mark "$1" pending
}

receiver_wake_mark_prepared() { # <secondmate-id> <batch-id>
  receiver_wake_mark "$1" prepared "$2"
}

receiver_wake_discard_prepared() { # <secondmate-id>
  local id=$1 marker="$STATE/.backlog-handoff-$1.wake-pending" value corr
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  value=$(cat "$marker" 2>/dev/null || true)
  case "$value" in
  prepared:*)
    corr=${value#prepared:}
    corr=${corr%%:*}
    ;;
  *) return 1 ;;
  esac
  fm_pending_reply_discard_undelivered "$STATE" "$corr" || return 1
  rm -f -- "$marker"
}

receiver_wake_promote_prepared() { # <secondmate-id> <batch-id>
  local id=$1 batch=$2 marker="$STATE/.backlog-handoff-$1.wake-pending" value corr
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  value=$(cat "$marker" 2>/dev/null || true)
  case "$value" in
  prepared:*:"$batch")
    corr=${value#prepared:}
    corr=${corr%%:*}
    ;;
  pending:*) return 0 ;;
  *) return 1 ;;
  esac
  receiver_wake_state_write "$id" "pending:$corr"
}

receiver_wake_discard_pending() { # <secondmate-id>
  local id=$1 marker="$STATE/.backlog-handoff-$1.wake-pending" value corr
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  value=$(cat "$marker" 2>/dev/null || true)
  case "$value" in
  pending:*)
    corr=${value#pending:}
    fm_pending_reply_discard_undelivered "$STATE" "$corr" || return 1
    ;;
  pending) ;;
  *) return 1 ;;
  esac
  rm -f -- "$marker"
}

receiver_wake_pending_valid() { # <secondmate-id>
  local id=$1 marker="$STATE/.backlog-handoff-$1.wake-pending" value corr rec delivered
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  value=$(cat "$marker" 2>/dev/null || true)
  case "$value" in pending:*) corr=${value#pending:} ;; *) return 1 ;; esac
  printf '%s' "$corr" | grep -Eq '^[a-f0-9]{16}$' || return 1
  rec=$(fm_pending_reply_path "$STATE" "$corr")
  [ -f "$rec" ] && [ ! -L "$rec" ] &&
    [ "$(fm_pending_reply_get "$rec" task_id)" = "$id" ] || return 1
  delivered=$(fm_pending_reply_get "$rec" delivered_epoch)
  [ -z "$delivered" ] || return 1
  fm_pending_reply_corr_reusable "$STATE" "$corr" "$id"
}

receiver_wake_pending_delivered_valid() { # <secondmate-id>
  local id=$1 marker="$STATE/.backlog-handoff-$1.wake-pending" value corr rec
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  value=$(cat "$marker" 2>/dev/null || true)
  case "$value" in pending:*) corr=${value#pending:} ;; *) return 1 ;; esac
  printf '%s' "$corr" | grep -Eq '^[a-f0-9]{16}$' || return 1
  rec=$(fm_pending_reply_path "$STATE" "$corr")
  [ -f "$rec" ] && [ ! -L "$rec" ] &&
    [ "$(fm_pending_reply_get "$rec" task_id)" = "$id" ] &&
    [ -n "$(fm_pending_reply_get "$rec" delivered_epoch)" ]
}

receiver_wake_confirmed_valid() { # <secondmate-id>
  local id=$1 marker="$STATE/.backlog-handoff-$1.wake-pending" value corr rec
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  value=$(cat "$marker" 2>/dev/null || true)
  [ "$value" != confirmed ] || return 0
  case "$value" in confirmed:*) corr=${value#confirmed:} ;; *) return 1 ;; esac
  printf '%s' "$corr" | grep -Eq '^[a-f0-9]{16}$' || return 1
  rec=$(fm_pending_reply_path "$STATE" "$corr")
  [ -f "$rec" ] && [ ! -L "$rec" ] &&
    [ "$(fm_pending_reply_get "$rec" task_id)" = "$id" ] &&
    [ -n "$(fm_pending_reply_get "$rec" delivered_epoch)" ]
}

receiver_wake_drop_marker() { # <secondmate-id> <reason>
  local id=$1 reason=$2 marker="$STATE/.backlog-handoff-$1.wake-pending"
  printf 'receiver wake state: DROPPED marker=%s\n' "$marker"
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    if rm -f -- "$marker"; then
      printf 'warning: best-effort receiver wake for secondmate %s was dropped; removed stale wake marker %s because %s\n' "$id" "$marker" "$reason" >&2
    else
      printf 'warning: best-effort receiver wake for secondmate %s was dropped; stale wake marker remains at %s because %s\n' "$id" "$marker" "$reason" >&2
    fi
  else
    printf 'warning: best-effort receiver wake for secondmate %s was dropped; no wake marker remains at %s because %s\n' "$id" "$marker" "$reason" >&2
  fi
  return 0
}

receiver_wake_clear_confirmed() { # <secondmate-id>
  local id=$1 marker="$STATE/.backlog-handoff-$1.wake-pending"
  RECEIVER_WAKE_IGNORE_ID=
  [ -e "$marker" ] || [ -L "$marker" ] || return 0
  if receiver_wake_pending_valid "$id"; then
    return 0
  fi
  if receiver_wake_pending_delivered_valid "$id" || receiver_wake_confirmed_valid "$id"; then
    if ! rm -f -- "$marker"; then
      RECEIVER_WAKE_IGNORE_ID=$id
      printf 'warning: confirmed receiver wake left a stale marker at %s; later handoffs will ignore it\n' "$marker" >&2
    fi
    return 0
  fi
  receiver_wake_drop_marker "$id" 'wake-pending state is unsafe or invalid'
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    RECEIVER_WAKE_IGNORE_ID=$id
  fi
}

wake_secondmate_receiver() { # <secondmate-id> <correlation-id>
  local id=$1 corr=$2 meta="$STATE/$1.meta" out rc=0
  if [ ! -f "$meta" ] || [ -L "$meta" ]; then
    printf 'error: handed off work to secondmate %s, but no live receiver endpoint is recorded; the destination backlog is durable and the receiver was not woken\n' "$id" >&2
    return 1
  fi
  [ "$(grep '^kind=' "$meta" | cut -d= -f2-)" = secondmate ] || {
    printf 'error: secondmate %s has non-secondmate endpoint metadata; backlog is durable but the receiver was not woken\n' "$id" >&2
    return 1
  }
  out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_ROOT_OVERRIDE="$FM_ROOT" \
    FM_PENDING_REPLY_EXISTING_CORR="$corr" \
    "$SCRIPT_DIR/fm-send.sh" "$id" "$RECEIVER_WAKE_MESSAGE" 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    printf 'error: backlog delivery to secondmate %s succeeded, but its receiver wake failed; retry a tracked remote wake with --resume-pending or a later new handoff, and retry a local wake by rerunning its handoff\n' "$id" >&2
    return 1
  fi
  [ -z "$out" ] || printf '%s\n' "$out"
}

wake_pending_secondmate_receiver() { # <secondmate-id> [retain-confirmed]
  local id=$1 retain=${2:-0} marker="$STATE/.backlog-handoff-$1.wake-pending" value corr rec delivered
  [ -e "$marker" ] || [ -L "$marker" ] || return 0
  if [ ! -f "$marker" ] || [ -L "$marker" ]; then
    printf 'error: receiver wake state for secondmate %s is unsafe or invalid\n' "$id" >&2
    return 1
  fi
  value=$(cat "$marker" 2>/dev/null || true)
  case "$value" in
  confirmed | confirmed:*) return 0 ;;
  prepared | prepared:*)
    printf 'error: receiver wake for secondmate %s was prepared before its backlog became durable\n' "$id" >&2
    return 1
    ;;
  pending)
    receiver_wake_mark_pending "$id" || return 1
    value=$(cat "$marker" 2>/dev/null || true)
    ;;
  esac
  case "$value" in pending:*) corr=${value#pending:} ;; *)
    printf 'error: receiver wake state for secondmate %s is unsafe or invalid\n' "$id" >&2
    return 1
    ;;
  esac
  rec=$(fm_pending_reply_path "$STATE" "$corr")
  [ -f "$rec" ] && [ ! -L "$rec" ] &&
    [ "$(fm_pending_reply_get "$rec" task_id)" = "$id" ] || return 1
  fm_pending_reply_reconcile_delivery "$STATE" "$corr" >/dev/null 2>&1 || true
  delivered=$(fm_pending_reply_get "$rec" delivered_epoch)
  if [ -z "$delivered" ]; then
    fm_pending_reply_corr_reusable "$STATE" "$corr" "$id" || {
      printf 'error: receiver wake delivery for secondmate %s is unresolved; refusing to resend correlation %s\n' "$id" "$corr" >&2
      return 1
    }
    wake_secondmate_receiver "$id" "$corr" || return 1
  fi
  if [ "$retain" = 1 ]; then
    receiver_wake_state_write "$id" "confirmed:$corr" || {
      printf 'error: receiver wake for secondmate %s was confirmed, but confirmed state could not be recorded\n' "$id" >&2
      return 1
    }
  else
    rm -f -- "$marker" || {
      printf 'error: receiver wake for secondmate %s was confirmed, but pending state could not be cleared\n' "$id" >&2
      return 1
    }
  fi
}

outbox_item_count() { # <path>
  awk '/^- \[[ x]\] / { count++ } END { print count + 0 }' "$1"
}

remote_deliver_outbox() { # <secondmate-id> <outbox-path>
  local id=$1 outbox=$2 remote_rel receive_out snapshot bytes hash generation counter counter_tmp current marker wake_rc=0 wake_state=pending
  [ -f "$outbox" ] && [ ! -L "$outbox" ] || {
    echo "error: pending outbox is unavailable or unsafe: $outbox" >&2
    return 1
  }
  # Forwarding rows come first, so no delivery leaves this home without them.
  local -a outbox_ids
  mapfile -t outbox_ids < <(backlog_file_ids "$outbox")
  if [ "${#outbox_ids[@]}" -gt 0 ] && ! ensure_forwarding_rows "$id" "$outbox" "${outbox_ids[@]}"; then
    echo "error: forwarding rows for the handoff to $id could not be written; outbox preserved at $outbox" >&2
    return 1
  fi
  snapshot=$(
    umask 077
    mktemp "${TMPDIR:-/tmp}/fm-handoff-payload.XXXXXX"
  ) || return 1
  if ! cp -p -- "$outbox" "$snapshot"; then
    rm -f -- "$snapshot"
    return 1
  fi
  bytes=$(LC_ALL=C wc -c <"$snapshot" | tr -d ' ')
  hash=$(sha256_file "$snapshot") || {
    rm -f -- "$snapshot"
    return 1
  }
  counter="$STATE/.remote-handoff-$id.generation"
  current=0
  if [ -e "$counter" ] || [ -L "$counter" ]; then
    [ -f "$counter" ] && [ ! -L "$counter" ] || {
      rm -f -- "$snapshot"
      return 1
    }
    IFS= read -r current <"$counter" || {
      rm -f -- "$snapshot"
      return 1
    }
    case "$current" in '' | *[!0-9]*)
      rm -f -- "$snapshot"
      return 1
      ;;
    esac
    [ "${#current}" -le 17 ] || {
      rm -f -- "$snapshot"
      return 1
    }
  fi
  generation=$((current + 1))
  counter_tmp=$(
    umask 077
    mktemp "$STATE/.remote-handoff-generation.XXXXXX"
  ) ||
    {
      rm -f -- "$snapshot"
      return 1
    }
  printf '%s\n' "$generation" >"$counter_tmp" ||
    {
      rm -f -- "$snapshot" "$counter_tmp"
      return 1
    }
  chmod 600 "$counter_tmp" ||
    {
      rm -f -- "$snapshot" "$counter_tmp"
      return 1
    }
  mv -f -- "$counter_tmp" "$counter" ||
    {
      rm -f -- "$snapshot" "$counter_tmp"
      return 1
    }
  remote_rel="state/handoff/$id.outbox.md"
  if ! "$SCRIPT_DIR/fm-on.sh" --stdin "$id" fm-remote-file.sh put "$remote_rel" 1048576 \
    "$bytes" "$hash" "$generation" <"$snapshot"; then
    rm -f -- "$snapshot"
    echo "error: handoff transfer to $id was unavailable or completion is unknown; outbox preserved at $outbox" >&2
    return 1
  fi
  rm -f -- "$snapshot"
  if ! receive_out=$("$SCRIPT_DIR/fm-on.sh" "$id" fm-backlog-receive.sh \
    "$remote_rel" "$bytes" "$hash" "$generation" </dev/null 2>&1); then
    [ -z "$receive_out" ] || printf '%s\n' "$receive_out" >&2
    echo "error: handoff receipt by $id was unavailable or completion is unknown; outbox preserved at $outbox" >&2
    return 1
  fi
  marker="$STATE/.backlog-handoff-$id.wake-pending"
  if [ "$RECEIVER_WAKE_IGNORE_ID" = "$id" ]; then
    wake_state=dropped
    wake_rc=1
  elif ! receiver_wake_pending_valid "$id" && ! receiver_wake_confirmed_valid "$id"; then
    receiver_wake_mark_pending "$id" || {
      wake_state=dropped
      wake_rc=1
    }
  fi
  if [ "$wake_rc" -eq 0 ]; then
    wake_pending_secondmate_receiver "$id" 1 || wake_rc=$?
  fi
  rm -f -- "$outbox" || {
    echo "error: remote backlog is durable at $id, but local outbox cleanup failed: $outbox" >&2
    return 1
  }
  if [ "$wake_rc" -eq 0 ]; then
    if ! rm -f -- "$marker"; then
      RECEIVER_WAKE_IGNORE_ID=$id
      echo "warning: remote outbox and receiver wake completed, but a stale confirmed wake marker remains at $marker; later handoffs will ignore it" >&2
    fi
  elif [ "$wake_state" = dropped ]; then
    receiver_wake_drop_marker "$id" 'wake-pending state could not be recorded'
    echo "warning: remote backlog is durable at $id and its outbox was released after the best-effort receiver wake was dropped" >&2
  else
    echo "warning: remote backlog is durable at $id and its outbox was released; the best-effort receiver wake remains pending for a later resume or handoff" >&2
  fi
  printf '%s\n' "$receive_out"
}

# A moved row closes in the secondmate's home, so neither its forwarding row
# nor a handoff note (request id handoff:<key>) it answers closes here on its
# own. Record the move under state/inbox/.handed-off/ so bin/fm-inbox.sh
# close-handed-off closes the forwarding row and answers the note from the
# report of the mate's close, and so fm-inbox.sh unread does not report the row
# as closed with its sender unanswered. The second line is the size of this
# home's copy of the mate's channel at the move, so a line an earlier task with
# the same key left there answers nothing. A third line, `handed-in`, says the
# mate home recorded the row (or no longer holds it open), so
# adopt_handed_off_rows leaves it; a remote move leaves it off, because only
# the mate's bin/fm-backlog-receive.sh records there, and a mate on older code
# does not. A rerun keeps a record that already
# names this secondmate; a new forwarding row passes `new` and always gets a
# fresh one, so an older task's record with the same key never tracks it.
# A row handed to a secondmate gets its placement line, so state/placement.log
# counts the split as well as the fallbacks (bin/fm-teardown.sh's header owns
# the line's fields; this one is placement=secondmate). Written once per row
# and mate, and a failed append only warns.
log_handoff_placement() { # <secondmate-id> <key> <kind> <repo>
  local log="$STATE/placement.log"
  if [ -f "$log" ] && awk -F '\t' -v id="$2" -v why="handed off to secondmate $1" \
    '$2 == id && $6 == "secondmate" && $7 == why { found = 1 } END { exit !found }' "$log" 2>/dev/null; then
    return 0
  fi
  printf '%s\t%s\t-\t%s\t%s\tsecondmate\thanded off to secondmate %s\t-\n' \
    "$(date +%s)" "$2" "${3:--}" "${4:--}" "$1" >>"$log" 2>/dev/null \
    || echo "warning: could not record $2's handoff in $log" >&2
}

mark_handed_off() { # <secondmate-id> <new|keep> <keys...>
  local id=$1 mode=$2 key offset=0 marker recorded
  shift 2
  [ ! -f "$STATE/$id.status" ] || offset=$(wc -c < "$STATE/$id.status" | tr -d ' ') || offset=0
  for key in "$@"; do
    # A local route also records the row in the mate home, whose close of it
    # reports the outcome back here; a remote mate's bin/fm-backlog-receive.sh
    # records it on receipt.
    recorded=''
    if [ -n "${SUB_HOME:-}" ] && record_handed_in "$SUB_HOME" "$key"; then
      recorded=handed-in
    fi
    marker="$STATE/inbox/.handed-off/$key"
    if [ "$mode" != new ] && [ -f "$marker" ] && [ "$(sed -n 1p "$marker" 2>/dev/null)" = "$id" ]; then
      [ -z "$recorded" ] || [ "$(sed -n 3p "$marker" 2>/dev/null)" = handed-in ] \
        || printf 'handed-in\n' >> "$marker" 2>/dev/null || true
      continue
    fi
    mkdir -p "$STATE/inbox/.handed-off" 2>/dev/null \
      && printf '%s\n%s\n%s' "$id" "${offset:-0}" "${recorded:+$recorded$'\n'}" > "$marker" 2>/dev/null \
      || echo "warning: could not record that $key moved to $id; its forwarding row will not close on its own" >&2
  done
}

# Record <key> as handed in to the local secondmate home <home>
# (bin/fm-inbox.sh handed-in --if-open), so the mate's close of its copy
# reports the outcome on its parent channel; a copy no longer open there is
# not recorded, because the poll would report it removed.
record_handed_in() { # <home> <key>
  # The mate's own backend decides, not a TASKS_AXI_BACKEND that chose this home's.
  env -u TASKS_AXI_BACKEND FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_DATA_OVERRIDE="$1/data" FM_CONFIG_OVERRIDE="$1/config" \
    "$SCRIPT_DIR/fm-inbox.sh" handed-in --if-open "$2" >/dev/null 2>&1 && return 0
  echo "warning: could not record $2 as handed in to $1; its forwarding row will not close on its own until --resume-pending records it" >&2
  return 1
}

# Adopt the rows a secondmate holds from a handoff made before the mate
# recorded handed-in rows, or before a remote mate's code did: each key this
# home still watches (state/inbox/.handed-off) whose marker lacks its
# `handed-in` line is recorded in the mate home with handed-in --if-open,
# through bin/fm-on.sh for a remote mate, and the line is added once that
# succeeds. A mate that cannot be reached, or whose code has no handed-in
# yet, is tried again on the next run; a copy the mate already closed is left
# to a person, since no report of its close will come.
adopt_handed_off_rows() {
  local marker key mate home rc skip=' '
  for marker in "$STATE/inbox/.handed-off"/*; do
    [ -f "$marker" ] && [ ! -L "$marker" ] || continue
    [ "$(sed -n 3p "$marker" 2>/dev/null)" != handed-in ] || continue
    key=${marker##*/}
    mate=$(sed -n 1p "$marker" | tr -d '\r')
    case "$mate" in '' | .* | *[!A-Za-z0-9._-]*) continue ;; esac
    case "$skip" in *" $mate "*) continue ;; esac
    if [ "$(secondmate_registry_field "$REG" "$mate" remote 2>/dev/null || true)" = 1 ]; then
      rc=0
      "$SCRIPT_DIR/fm-on.sh" "$mate" fm-inbox.sh handed-in --if-open "$key" </dev/null >/dev/null 2>&1 || rc=$?
      if [ "$rc" -ne 0 ]; then
        # 255 is an unreachable mate; anything else is most likely code
        # without handed-in. Either way the mate's other keys wait too.
        skip="$skip$mate "
        echo "warning: could not record $key as handed in to remote secondmate $mate (exit $rc); --resume-pending retries it" >&2
        continue
      fi
    else
      home=$(secondmate_home "$mate" 2>/dev/null) || continue
      home=$(validate_secondmate_home "$mate" "$home" 2>/dev/null) || continue
      record_handed_in "$home" "$key" || continue
    fi
    printf 'handed-in\n' >> "$marker" 2>/dev/null || true
  done
  return 0
}

# One `<field>: <value>` from `tasks-axi show` output, with a quoted value
# decoded; `-` (none) prints nothing.
show_field() { # <show-output> <field>
  local value
  value=$(printf '%s\n' "$1" | sed -n "s/^  $2: //p" | head -n 1)
  case "$value" in
  '"'*) value=$(printf '%s' "$value" | jq -r . 2>/dev/null) || return 1 ;;
  esac
  [ "$value" = - ] || printf '%s' "$value"
}

# Leave the forwarding row the script header describes for one handed-off key,
# built from the moved copy in <moved-file>, then record the key as handed off.
# Converges: an existing forwarding row for the same secondmate is only re-held
# when it is found open and unheld (a closed one is left as it is), a key whose
# moved copy is already
# closed gets none, and a key this home still holds as ordinary work (an
# interrupted remote move the duplicate cleanup has not removed) gets none,
# with a warning, because that row still stands for the work here. A store
# sender's row is that ordinary work until this converts it in place (the
# header's store sender), even when the moved copy is already closed.
ensure_forwarding_row() { # <secondmate-id> <moved-file> <key>
  local id=$1 moved=$2 key=$3 fwd mate show title kind repo body requests stage
  local reason
  reason=$(forwarding_reason "$1")
  local -a add_flags
  if fwd=$(fm_backlog_forwarding_row "$MAIN_BACKLOG" "$key"); then
    read -r mate _ <<<"$fwd"
    [ "$mate" = "$id" ] || {
      echo "error: $key is already handed off to secondmate $mate" >&2
      return 1
    }
    case "$fwd" in
    *' done unheld') return 0 ;;
    *' open unheld')
      if [ "$SENDER_BACKEND" = fleet-tasks ]; then
        store_axi hold "$key" --kind external --reason "$reason"
      else
        tasks-axi hold "$key" --kind external --reason "$reason" \
          --file "$MAIN_BACKLOG" --backend markdown >/dev/null 2>&1
      fi || {
        echo "error: forwarding row $key could not be held" >&2
        return 1
      }
      ;;
    esac
    mark_handed_off "$id" keep "$key"
    return 0
  fi
  # In the store the row stays under its id; only one this handoff held
  # (store_hold_for_move) is converted below.
  if [ "$SENDER_BACKEND" = fleet-tasks ]; then
    backlog_key_section "$MAIN_BACKLOG" "$key" >/dev/null 2>&1 || {
      echo "warning: $key is not in the Fleet Tasks store, so no forwarding row was written for it" >&2
      return 0
    }
    row_handoff_held "$MAIN_BACKLOG" "$key" "$id" || {
      echo "warning: $key is still ordinary work in the Fleet Tasks store, not held for this handoff; no forwarding row was written" >&2
      return 0
    }
  elif backlog_key_section "$MAIN_BACKLOG" "$key" >/dev/null 2>&1; then
    echo "warning: $key is still ordinary work in $MAIN_BACKLOG; no forwarding row was written" >&2
    return 0
  fi
  show=$(tasks-axi show "$key" --full --file "$moved" --backend markdown 2>/dev/null) || {
    echo "error: the moved copy of $key could not be read from $moved; no forwarding row was written" >&2
    return 1
  }
  if [ "$(show_field "$show" state)" = "done" ]; then
    # A markdown row left with its move; the store's would stay ready work.
    [ "$SENDER_BACKEND" = fleet-tasks ] || return 0
    echo "warning: secondmate $id already closed its copy of $key, so no report will close its forwarding row; close it by hand" >&2
  fi
  title=$(show_field "$show" title) || return 1
  kind=$(show_field "$show" kind) || return 1
  repo=$(show_field "$show" repo) || return 1
  body=$(show_field "$show" body) || return 1
  requests=$(printf '%s\n' "$body" | grep -E '^`?[a-z][a-z0-9-]*-request: ' || true)
  # Build the row already held in a scratch backlog, then move it in whole, so
  # this home never holds it unheld.
  stage=$(
    umask 077
    mktemp -d "${TMPDIR:-/tmp}/fm-handoff-forward.XXXXXX"
  ) || return 1
  seed_backlog_scaffold "$stage/backlog.md"
  {
    printf 'Handed off to: %s\n' "$id"
    [ -z "$requests" ] || printf '%s\n' "$requests"
    printf '\nOwner: fleet\n'
  } >"$stage/body"
  if [ "$SENDER_BACKEND" = fleet-tasks ]; then
    # Held before the move already; a failed retitle leaves it held, and a
    # rerun finishes it. A column whose body line moved is carried there.
    local -a columns=()
    local field
    for field in due:due_at batch:batch_tag asked:asked_person; do
      [ -z "$(fm_backlog_row_field_of_body "${field%%:*}" "$body")" ] || columns+=(--meta "${field#*:}=")
    done
    if ! store_axi update "$key" --title "Handed off to secondmate $id: $title" --body-file "$stage/body" \
      ${columns[@]+"${columns[@]}"}; then
      rm -rf -- "$stage"
      echo "error: forwarding row $key could not be written to $MAIN_LABEL" >&2
      return 1
    fi
    rm -rf -- "$stage"
    log_handoff_placement "$id" "$key" "$kind" "$repo"
    mark_handed_off "$id" new "$key"
    return 0
  fi
  add_flags=(--body-file "$stage/body")
  [ -z "$kind" ] || add_flags+=(--kind "$kind")
  [ -z "$repo" ] || add_flags+=(--repo "$repo")
  if ! tasks-axi add "$key" "Handed off to secondmate $id: $title" "${add_flags[@]}" \
    --file "$stage/backlog.md" --backend markdown >/dev/null 2>&1 ||
    ! tasks-axi hold "$key" --kind external --reason "$reason" \
      --file "$stage/backlog.md" --backend markdown >/dev/null 2>&1 ||
    ! tasks-axi mv "$key" --file "$stage/backlog.md" --to "$MAIN_BACKLOG" --backend markdown >/dev/null 2>&1; then
    rm -rf -- "$stage"
    echo "error: forwarding row $key could not be written to $MAIN_BACKLOG" >&2
    return 1
  fi
  rm -rf -- "$stage"
  log_handoff_placement "$id" "$key" "$kind" "$repo"
  mark_handed_off "$id" new "$key"
}

ensure_forwarding_rows() { # <secondmate-id> <moved-file> <keys...>
  local id=$1 moved=$2 key failed=0
  shift 2
  if [ "$SENDER_BACKEND" = fleet-tasks ]; then
    # Every route passes here before it delivers or wakes, so a copy taken
    # after its store row was held loses that hold first.
    strip_handoff_holds "$id" "$moved" "$@" || return 1
    store_snapshot_refresh || return 1
  fi
  for key in "$@"; do
    ensure_forwarding_row "$id" "$moved" "$key" || failed=1
  done
  return "$failed"
}

# The item ids a backlog-format file holds, one per line.
backlog_file_ids() { # <path>
  awk '/^- \[[ x]\] / { rest = $0; sub(/^- \[[ x]\] +/, "", rest); sub(/[ \t].*/, "", rest); print rest }' "$1"
}

remove_interrupted_source_duplicates() { # <outbox> <keys...>
  local outbox=$1 key progress remaining pass=0
  shift
  # A store row is never removed: ensure_forwarding_row converts it in place.
  [ "$SENDER_BACKEND" != fleet-tasks ] || return 0
  while :; do
    remaining=0
    progress=0
    for key in "$@"; do
      backlog_key_section "$outbox" "$key" >/dev/null 2>&1 || continue
      # A forwarding row is this handoff's own record, never a duplicate.
      ! fm_backlog_forwarding_row "$MAIN_BACKLOG" "$key" >/dev/null || continue
      if backlog_key_section "$MAIN_BACKLOG" "$key" >/dev/null 2>&1; then
        remaining=$((remaining + 1))
        if tasks-axi rm "$key" --file "$MAIN_BACKLOG" --backend markdown >/dev/null 2>&1; then
          progress=$((progress + 1))
        fi
      fi
    done
    [ "$remaining" -gt 0 ] || return 0
    [ "$progress" -gt 0 ] || {
      echo "error: could not complete interrupted source removal; outbox remains authoritative at $outbox" >&2
      return 1
    }
    pass=$((pass + 1))
    [ "$pass" -le "$#" ] || return 1
  done
}

# What secondmate <id>'s home keeps its backlog in, asked now, before any
# write: `<markdown|fleet-tasks> <id>` (its bin/fm-backlog-receive.sh
# --backend; a local home is read here). A remote mate whose code predates the
# probe answers with its usage (exit 2), which that code prints only after its
# own markdown check passed, so it reads as markdown. A mate that does not
# answer now, an unreadable answer, or one that names another home refuses,
# so an unknown receiver gets neither an outbox nor a store edit: a store
# sender hands rows only to a mate it can reach, since the wake that follows
# the rows needs the mate too.
receiver_backend() { # <secondmate-id> <remote:0|1>
  local mate=$1 remote=$2 out rc=0 raw sub
  if [ "$remote" = 1 ]; then
    out=$("$SCRIPT_DIR/fm-on.sh" "$mate" fm-backlog-receive.sh --backend </dev/null 2>&1) || rc=$?
    if [ "$rc" -eq 2 ] && printf '%s\n' "$out" | grep -q '^Receive one delivered remote-secondmate outbox'; then
      out="markdown $mate"
    elif [ "$rc" -ne 0 ]; then
      [ -z "$out" ] || printf '%s\n' "$out" | head -n 3 >&2
      printf 'error: could not ask remote secondmate %s which backlog it keeps (exit %s); nothing was handed off\n' "$mate" "$rc" >&2
      return 1
    else
      out=$(printf '%s\n' "$out" | tail -n 1)
    fi
  else
    if ! raw=$(secondmate_home "$mate") || [ -z "$raw" ] || ! sub=$(validate_secondmate_home "$mate" "$raw"); then
      printf 'error: secondmate %s has no valid home to read its backlog backend from; nothing was handed off\n' "$mate" >&2
      return 1
    fi
    out=$(local_receiver_backend "$sub")
  fi
  case "$out" in
  "markdown $mate" | "fleet-tasks $mate") ;;
  "fleet-tasks-unscoped $mate")
    printf 'error: secondmate %s keeps its backlog in Fleet Tasks, but tasks-axi here is too old or cannot keep to one home (install FM_TASKS_AXI_PACKAGE); nothing was handed off\n' "$mate" >&2
    return 1
    ;;
  *)
    printf 'error: secondmate %s answered an unknown backlog (%s); nothing was handed off\n' "$mate" "$out" >&2
    return 1
    ;;
  esac
  printf '%s\n' "$out"
}

# `<backend> <home>` of the local secondmate home <home>, as its own
# bin/fm-backlog-receive.sh --backend prints them; a fleet-tasks home whose
# tasks-axi is below the floor or cannot keep to one home prints
# `fleet-tasks-unscoped`.
local_receiver_backend() { # <home>
  # shellcheck disable=SC1091  # Sourced in a subshell to keep this script's shell state.
  (
    unset TASKS_AXI_BACKEND
    . "$SCRIPT_DIR/fm-backlog-transition-lib.sh" || exit 1
    backend=$(fm_tasks_axi_backend "$1" 2>/dev/null || printf unreadable)
    if [ "$backend" = markdown ]; then
      printf '%s %s\n' "$backend" "$(fm_secondmate_marker_id "$1" || printf unreadable)"
      exit 0
    fi
    [ "$backend" != fleet-tasks ] || { fm_tasks_axi_has_home_scope && fm_tasks_axi_at_floor; } || backend=fleet-tasks-unscoped
    printf '%s %s\n' "$backend" "$(fm_backlog_fleet_tasks_home "$1" || printf unreadable)"
  )
}

# `<home> <state>` of store row <key>, read by id whatever home holds it
# (`show --any-home`; `main` for none), or `absent`; fails when the store
# cannot be read. The read is bounded by FM_BACKLOG_ROW_TIMEOUT_SECS
# (fm_backlog_row_show), since its callers hold the registry and handoff
# locks.
store_row_home() { # <key>
  local out rc=0
  store_token
  # shellcheck disable=SC1091  # Sourced in a subshell to keep this script's shell state.
  out=$(store_token_use && . "$SCRIPT_DIR/fm-backlog-transition-lib.sh" && unset TASKS_AXI_FILE \
    && fm_backlog_row_show "$DATA" "$1" --json --any-home --backend fleet-tasks) || rc=$?
  if [ "$rc" -ne 0 ]; then
    if printf '%s\n' "$out" | grep -q 'NOT_FOUND'; then
      printf 'absent\n'
      return 0
    fi
    [ -z "$out" ] || printf '%s\n' "$out" | head -n 3 >&2
    return 1
  fi
  printf '%s' "$out" | jq -r '"\(.task.meta.home // "main") \(.task.state)"'
}

# Whether row <key> answers a saved handoff note here (request id
# handoff:<key>, as bin/fm-inbox.sh handoff_note_id finds it) that has no
# reply yet. That reply comes from the mate's close report
# (bin/fm-inbox.sh close-handed-off), which a store handoff does not carry,
# so such a row is not handed off through the store; a request record that
# cannot be read counts as owed.
store_note_owed() { # <key>
  local inbox="$STATE/inbox" rid note
  rid="$inbox/.requests/handoff:$1"
  [ -e "$rid" ] || [ -L "$rid" ] || return 1
  [ -f "$rid" ] && [ ! -L "$rid" ] || return 0
  note=$(tr -d '\r' <"$rid" 2>/dev/null) || return 0
  note=${note%%$'\n'*}
  case "$note" in '' | */* | *[[:space:]]* | *..* | *[!A-Za-z0-9._-]*) return 0 ;; esac
  [ -f "$inbox/$note.note" ] || [ -f "$inbox/handled/$note.note" ] || return 1
  [ ! -f "$inbox/.replies/$note" ]
}

# Each open row here that a key blocks and that does not move with it, as
# `<key> <dependent>` lines, from the store snapshot. Such a link would leave
# this home's work waiting on the mate's. A key's own blocker that stays
# behind, here or in another home, keeps its link: the store still names it
# as an open blocker, so the moved row stays blocked in the mate's home until
# it closes.
store_split_links() { # <keys...>
  awk -v keys=" $* " '
    /^## / { open = ($0 != "## Done"); next }
    /^- \[[ x]\] / {
      if (!open) next
      rest = $0
      sub(/^- \[[ x]\] +/, "", rest)
      id = rest
      sub(/[ \t].*/, "", id)
      if (index(keys, " " id " ") > 0) next
      s = rest
      while (match(s, /blocked-by: [^ \t)]+/)) {
        b = substr(s, RSTART + 12, RLENGTH - 12)
        if (index(keys, " " b " ") > 0) print b " " id
        s = substr(s, RSTART + RLENGTH)
      }
    }
  ' "$MAIN_BACKLOG"
}

# The `<name>-request: <id>` lines of row <key>'s body in the store snapshot,
# such as Jade's `jade-request:`. Its requester follows the row from this home
# (the forwarding row of an outbox handoff keeps each such line here), so a
# store handoff, which leaves no row here, would hide the request from it.
store_request_lines() { # <key>
  awk -v key="$1" '
    /^- \[[ x]\] / {
      if (capturing) exit
      rest = $0
      sub(/^- \[[ x]\] +/, "", rest)
      id = rest
      sub(/[ \t].*/, "", id)
      capturing = (id == key)
      next
    }
    capturing && /^##[[:space:]]+/ { exit }
    capturing && /^[[:space:]]/ { line = $0; sub(/^[[:space:]]+/, "", line); print line }
  ' "$MAIN_BACKLOG" | grep -E '^`?[a-z][a-z0-9-]*-request: ' || true
}

# One store edit of row <key>'s home to secondmate <id>, bounded by
# FM_HANDOFF_STORE_EDIT_SECS (default 30) since it runs under the registry,
# handoff and row locks: a store that stalls fails the edit, and the caller
# reads the row back.
store_home_edit() { # <key> <secondmate-id>
  local out secs=${FM_HANDOFF_STORE_EDIT_SECS:-30} rc=0
  case "$secs" in '' | *[!0-9]*) secs=30 ;; esac
  [ "$secs" -gt 0 ] 2>/dev/null || secs=30
  store_token
  # shellcheck disable=SC1091  # Sourced in a subshell to keep this script's shell state.
  out=$(store_token_use && . "$SCRIPT_DIR/fm-backlog-transition-lib.sh" && cd "$STORE_ROOT" \
    && fm_backlog_fleet_tasks_client "$STORE_ROOT" && unset TASKS_AXI_FILE \
    && fm_run_timed "$secs" tasks-axi update "$1" --meta "home=$2" --backend fleet-tasks 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || return 0
  if [ "$rc" -eq 124 ]; then
    printf 'the Fleet Tasks edit of %s did not finish within %ss\n' "$1" "$secs" >&2
  else
    [ -z "$out" ] || printf '%s\n' "$out" | head -n 3 >&2
  fi
  return 1
}

# Wake secondmate <id> for the rows a store handoff gave it, under the same
# pending-reply correlation the outbox route uses; a wake that does not go
# stays pending for a rerun or --resume-pending.
store_wake() { # <secondmate-id>
  receiver_wake_pending_valid "$1" || return 0
  wake_pending_secondmate_receiver "$1"
}

# The open rows of the sender's store snapshot that an outbox handoff to
# secondmate <id> took and did not finish, one per line: each carries that
# handoff's hold but is not yet its forwarding row (no `Handed off to:` line),
# so its copy may sit in the mate's markdown backlog with no row here to close.
store_handoff_held_rows() { # <secondmate-id>
  awk -v hold="(hold: $(forwarding_reason "$1"))" '
    function flush() { if (row != "" && !forwarded) print row; row = "" }
    /^##[[:space:]]/ { flush(); next }
    /^- \[[ x]\] / {
      flush()
      forwarded = 0
      if ($0 ~ /^- \[ \] / && index($0, hold) > 0 && index($0, "(hold-kind: external)") > 0) {
        row = $0
        sub(/^- \[ \] +/, "", row)
        sub(/[ \t].*/, "", row)
      }
      next
    }
    row != "" && /^[[:space:]]+Handed off to: [A-Za-z0-9._-]+[[:space:]]*$/ { forwarded = 1 }
    END { flush() }
  ' "$MAIN_BACKLOG"
}

# A store sender hands rows to a secondmate home that keeps its backlog in
# the same Fleet Tasks store as a row edit plus the wake: each row's home
# becomes the mate's id (`tasks-axi update <key> --meta home=<id>`, bounded by
# store_home_edit), and nothing moves, no forwarding row is left, no outbox
# is written and no handoff record is kept. The row leaves this home's lists
# and enters the mate's, under the same id, with its body, deps, lane and
# history, and the store refuses any later write to it from this home. Only
# queued, unclaimed ordinary work here is handed off (a captain call, an
# idea, an in-flight, closed or forwarding row refuses), under the rows'
# control and dispatch locks, read again once held. The whole batch refuses
# before any write, naming the way by hand, when:
# - an outbox handoff to the same mate is unfinished (its outbox or stage
#   holds rows, or a row here carries its hold), or an empty outbox to it
#   is left over, which would hold back a remote mate's pending wake
#   (resume_remote_wake);
# - an open row here that stays is blocked by a row that moves
#   (store_split_links), which would leave this home's work waiting on the
#   mate's, and the store cannot drop the link; a moving row's own blocker
#   may stay, since the store keeps the row blocked wherever it lives;
# - a row answers a handoff note here that has no reply yet
#   (store_note_owed), or carries a `<name>-request:` line its requester
#   follows from this home (store_request_lines), since only an outbox
#   handoff leaves a row here for either;
# - a key is in a third home or in no home.
# The wake is marked pending before the first edit, so a run that stops after
# any edit leaves a wake for --resume-pending (a remote mate) or a later
# handoff to deliver, and a run that moves nothing drops the wake it marked.
# A key already in the mate's home is reported and woken for again, so a
# rerun of the same keys finishes a run that stopped after its edits: an edit
# whose answer was lost is read back, and one that cannot be confirmed fails
# the command, naming it, for that rerun. A wake that does not go stays
# pending; a remote mate's warns, for --resume-pending, and a local one's
# fails the command, for a rerun.
store_home_handoff() { # <secondmate-id> <remote:0|1> <keys...>
  local id=$1 remote=$2 key section fwd home refusal claimer requests wake_rc=0 failed='' stage outbox held staged line marked=0
  local -a to_move=() already=() refused=() missing=() done_keys=() links=()
  shift 2
  stage=$(move_source "$id")
  outbox="$DATA/handoff/$id.outbox.md"
  held=$(store_handoff_held_rows "$id" | tr '\n' ' ')
  held=${held% }
  staged=$held
  if [ -f "$stage" ] && [ ! -L "$stage" ]; then
    while IFS= read -r line; do
      case " $staged " in *" $line "*) ;; *) staged="${staged:+$staged }$line" ;; esac
    done < <(backlog_file_ids "$stage" 2>/dev/null)
  fi
  if { { [ -e "$outbox" ] || [ -L "$outbox" ]; } && [ "$(outbox_item_count "$outbox" 2>/dev/null || echo 1)" -gt 0 ]; } \
    || { [ -e "$stage" ] && [ "$(outbox_item_count "$stage" 2>/dev/null || echo 1)" -gt 0 ]; } || [ -n "$held" ]; then
    printf 'error: an outbox handoff to secondmate %s is unfinished (%s or %s still holds rows%s), and a Fleet Tasks home takes no outbox; nothing was handed off\n' \
      "$id" "$outbox" "$stage" "${held:+, or its hold is on $held}" >&2
    printf '       while %s still keeps a markdown backlog, finish it there: deliver a pending outbox with bin/fm-backlog-handoff.sh --resume-pending, and rerun the handoff of its staged or held rows (bin/fm-backlog-handoff.sh %s %s)\n' \
      "$id" "$id" "${staged:-<keys>}" >&2
    printf '       once %s keeps Fleet Tasks, which takes no outbox, finish it by hand: lift each hold here (tasks-axi unhold <key> --backend fleet-tasks), give any row already made a forwarding row back its title and body from its copy in %s or %s, remove both files, then hand these rows off\n' \
      "$id" "$stage" "$outbox" >&2
    return 1
  fi
  if [ -e "$outbox" ] || [ -L "$outbox" ]; then
    printf 'error: an empty outbox from an older handoff to secondmate %s remains at %s, which a Fleet Tasks home never takes, so it would hold back the wake; remove it by hand (rm %s), then hand these rows off; nothing was handed off\n' \
      "$id" "$outbox" "$outbox" >&2
    return 1
  fi
  for key in "$@"; do
    if fwd=$(fm_backlog_forwarding_row "$MAIN_BACKLOG" "$key"); then
      refused+=("$key (the forwarding row of an outbox handoff to ${fwd%% *})")
    elif section=$(backlog_key_section "$MAIN_BACKLOG" "$key"); then
      if [ "$section" != '## Queued' ]; then
        refused+=("$key (${section#'## '} here; only queued work is handed off)")
      elif refusal=$(store_row_refusal "$key" "$id") && [ -n "$refusal" ]; then
        refused+=("$key ($refusal)")
      elif claimer=$(backlog_key_claimed "$MAIN_BACKLOG" "$key"); then
        refused+=("$key (claimed by $claimer, whose work it is until it is released)")
      elif store_note_owed "$key"; then
        refused+=("$key (it answers a handoff note here with no reply yet, which only an outbox handoff answers; reply to the note first, or hand the row off by hand: tasks-axi update $key --meta home=$id --backend fleet-tasks, then wake secondmate $id)")
      elif requests=$(store_request_lines "$key") && [ -n "$requests" ]; then
        refused+=("$key (it carries \`${requests%%$'\n'*}\`, whose requester follows the row from this home, and a store handoff leaves no row here; tell the requester, then hand the row off by hand: tasks-axi update $key --meta home=$id --backend fleet-tasks, then wake secondmate $id)")
      else
        to_move+=("$key")
      fi
    else
      home=$(store_row_home "$key") || {
        printf 'error: the Fleet Tasks store could not read %s; nothing was handed off\n' "$key" >&2
        return 1
      }
      case "$home" in
      absent) missing+=("$key") ;;
      "$id "*) already+=("$key") ;;
      "main "*) refused+=("$key (not queued work here)") ;;
      *) refused+=("$key (it is home ${home%% *}'s row)") ;;
      esac
    fi
  done
  if [ "${#to_move[@]}" -gt 0 ]; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      links+=("${line#* } waits on ${line%% *}")
    done < <(store_split_links "${to_move[@]}")
    [ "${#links[@]}" -eq 0 ] \
      || refused+=("an open row here would wait on a row going to secondmate $id (${links[*]}), and the store cannot drop that link; hand off each waiting row with its blocker")
  fi
  if [ "${#refused[@]}" -gt 0 ] || [ "${#missing[@]}" -gt 0 ]; then
    [ "${#refused[@]}" -eq 0 ] || printf 'error: refusing to hand off: %s\n' "${refused[*]}" >&2
    [ "${#missing[@]}" -eq 0 ] || printf 'error: no row in %s matched: %s\n' "$MAIN_LABEL" "${missing[*]}" >&2
    echo "       nothing was handed off." >&2
    return 1
  fi
  if [ "${#to_move[@]}" -gt 0 ]; then
    lock_rows_for_move "${to_move[@]}" || return 1
    # The wake is recorded before the first edit; one an earlier run left
    # pending is kept as it is.
    receiver_wake_pending_valid "$id" || marked=1
    receiver_wake_clear_confirmed "$id" || true
    if ! receiver_wake_mark_pending "$id"; then
      release_move_row_locks
      echo "error: receiver wake state for secondmate $id could not be recorded; nothing was handed off" >&2
      return 1
    fi
    for key in "${to_move[@]}"; do
      if ! store_home_edit "$key" "$id"; then
        # The store may have committed the edit and lost only its answer.
        case "$(store_row_home "$key" 2>/dev/null)" in
        "$id "*) ;;
        *)
          failed=$key
          break
          ;;
        esac
      fi
      done_keys+=("$key")
      log_handoff_placement "$id" "$key" - -
    done
    release_move_row_locks
    # a run that moved nothing drops the wake it marked
    if [ "${#done_keys[@]}" -eq 0 ] && [ "${#already[@]}" -eq 0 ] && [ "$marked" = 1 ]; then
      receiver_wake_discard_pending "$id" || true
    fi
  elif [ "${#already[@]}" -gt 0 ]; then
    receiver_wake_clear_confirmed "$id" || true
    if ! receiver_wake_mark_pending "$id"; then
      echo "error: receiver wake state for secondmate $id could not be recorded; rerun this handoff to wake it" >&2
      return 1
    fi
  fi
  if [ -n "$failed" ]; then
    printf 'error: %s could not be handed to secondmate %s in the Fleet Tasks store, or the store did not confirm it' "$failed" "$id" >&2
    [ "${#done_keys[@]}" -eq 0 ] || printf '; handed off before it: %s' "${done_keys[*]}" >&2
    printf '; rerun this handoff to finish (a row already in its home is woken for again)\n' >&2
    [ "${#done_keys[@]}" -eq 0 ] || warn_stale_public_commitments "$id" "${done_keys[@]}"
    [ "${#done_keys[@]}" -eq 0 ] && [ "${#already[@]}" -eq 0 ] || store_wake "$id" || true
    return 1
  fi
  store_wake "$id" || wake_rc=$?
  [ "${#to_move[@]}" -eq 0 ] || echo "handed off ${#to_move[@]} row(s) to secondmate $id in the Fleet Tasks store: ${to_move[*]}"
  [ "${#already[@]}" -eq 0 ] || echo "nothing to move: ${already[*]} already in secondmate $id's home"
  warn_stale_public_commitments "$id" "$@"
  if [ "$wake_rc" -ne 0 ]; then
    if [ "$remote" = 1 ]; then
      echo "warning: secondmate $id's wake stays pending for --resume-pending or a later handoff" >&2
    else
      echo "error: secondmate $id was not woken; rerun this handoff to wake it" >&2
      return 1
    fi
  fi
}

remote_handoff() { # <secondmate-id> <keys...>
  local id=$1 outbox section main_section out_section key mv_out fwd
  local -a requested to_move already missing in_flight done_items not_queued forwarded other_mate
  shift
  requested=("$@")
  outbox="$DATA/handoff/$id.outbox.md"
  validate_backlog_file "main backlog" "$MAIN_BACKLOG" || return 1
  validate_backlog_file "remote handoff outbox" "$outbox" || return 1
  if [ ! -e "$outbox" ] && [ ! -L "$outbox" ]; then
    receiver_wake_clear_confirmed "$id" || {
      echo "error: stale receiver wake state for secondmate $id could not be cleared" >&2
      return 1
    }
  fi
  fm_tasks_axi_compatible || {
    echo "error: a compatible tasks-axi with atomic multi-ID mv support is required to stage remote handoffs; run bin/fm-bootstrap.sh for the required version" >&2
    return 1
  }
  to_move=()
  already=()
  missing=()
  in_flight=()
  done_items=()
  not_queued=()
  forwarded=()
  other_mate=()
  for key in "${requested[@]}"; do
    out_section=$(backlog_key_section "$outbox" "$key" 2>/dev/null || true)
    if [ -z "$out_section" ] && fwd=$(fm_backlog_forwarding_row "$MAIN_BACKLOG" "$key"); then
      if [ "${fwd%% *}" = "$id" ]; then forwarded+=("$key"); else other_mate+=("$key (${fwd%% *})"); fi
      continue
    fi
    main_section=$(backlog_key_section "$MAIN_BACKLOG" "$key" 2>/dev/null || true)
    if [ -n "$out_section" ]; then
      [ "$out_section" = '## Queued' ] || not_queued+=("$key")
      already+=("$key")
      continue
    fi
    case "$main_section" in
    '## Queued') to_move+=("$key") ;;
    '## In flight') in_flight+=("$key") ;;
    '## Done') done_items+=("$key") ;;
    '') missing+=("$key") ;;
    *) not_queued+=("$key") ;;
    esac
  done
  if [ "${#in_flight[@]}" -gt 0 ] || [ "${#done_items[@]}" -gt 0 ] ||
    [ "${#not_queued[@]}" -gt 0 ] || [ "${#missing[@]}" -gt 0 ] || [ "${#other_mate[@]}" -gt 0 ]; then
    [ "${#other_mate[@]}" -eq 0 ] || echo "error: refusing to hand on forwarding rows of another secondmate: ${other_mate[*]}" >&2
    [ "${#in_flight[@]}" -eq 0 ] || echo "error: refusing to hand off in-flight backlog items: ${in_flight[*]}" >&2
    [ "${#done_items[@]}" -eq 0 ] || echo "error: refusing to hand off Done backlog items: ${done_items[*]}" >&2
    [ "${#not_queued[@]}" -eq 0 ] || echo "error: refusing to hand off non-Queued outbox or backlog items: ${not_queued[*]}" >&2
    [ "${#missing[@]}" -eq 0 ] || echo "error: no backlog or pending outbox item matched: ${missing[*]}" >&2
    echo "       nothing new was staged." >&2
    return 1
  fi
  if [ "${#to_move[@]}" -eq 0 ] && [ "${#already[@]}" -eq 0 ]; then
    echo "nothing to move: ${forwarded[*]} already handed off to $id (forwarding row present)"
    return 0
  fi
  for key in "${to_move[@]+"${to_move[@]}"}"; do
    if fwd=$(backlog_key_claimed "$MAIN_BACKLOG" "$key"); then
      printf 'error: refusing to hand off %s: it is claimed by %s, whose work it is until it is released\n' "$key" "$fwd" >&2
      echo "       nothing new was staged." >&2
      return 1
    fi
    fwd=$(store_row_refusal "$key" "$id")
    if [ -n "$fwd" ]; then
      printf 'error: refusing to hand off %s from the Fleet Tasks store: %s\n' "$key" "$fwd" >&2
      echo "       nothing new was staged." >&2
      return 1
    fi
    while IFS= read -r line; do
      printf 'error: refusing to hand off %s: non-2-space continuation line: %s\n' "$key" "$line" >&2
      return 1
    done < <(backlog_key_noncanonical_body_lines "$MAIN_BACKLOG" "$key")
  done
  # Do not append a fresh handoff to an older recovery batch. In particular, a
  # confirmed wake can survive when outbox cleanup fails; if new work were
  # staged into that outbox, the old confirmation would suppress the wake for
  # the new work. Finish receipt, wake reconciliation, and cleanup for the old
  # batch first. A failure leaves the fresh items dispatchable in main.
  if [ "${#to_move[@]}" -gt 0 ] && [ -f "$outbox" ] &&
    [ "$(outbox_item_count "$outbox")" -gt 0 ]; then
    remote_deliver_outbox "$id" "$outbox" || {
      echo "error: previous remote handoff for secondmate $id could not be completed; nothing new was staged" >&2
      return 1
    }
  fi
  seed_backlog_scaffold "$outbox"
  if [ "${#to_move[@]}" -gt 0 ]; then
    lock_rows_for_move "${to_move[@]}" || return 1
    store_hold_for_move "$id" "${to_move[@]}" || {
      release_move_row_locks
      return 1
    }
    if ! mv_out=$(tasks-axi mv "${to_move[@]}" --file "$(move_source "$id")" --to "$outbox" --backend markdown 2>&1); then
      release_move_row_locks
      [ -z "$mv_out" ] || printf '%s\n' "$mv_out" >&2
      echo "error: atomic outbox staging failed; nothing new was handed off" >&2
      return 1
    fi
    release_stage "$id"
    # A store row the move only copied becomes its forwarding row under the
    # same locks.
    if [ "$SENDER_BACKEND" = fleet-tasks ] && ! ensure_forwarding_rows "$id" "$outbox" "${to_move[@]}"; then
      release_move_row_locks
      echo "error: forwarding rows for the handoff to $id could not be written; outbox preserved at $outbox" >&2
      return 1
    fi
    release_move_row_locks
  fi
  # A hard local kill can land tasks-axi's target persist before its source
  # persist. The outbox is already authoritative in that state, so converge by
  # deleting only duplicates that tasks-axi itself confirms are dependency-safe.
  remove_interrupted_source_duplicates "$outbox" "${requested[@]}" || return 1
  remote_deliver_outbox "$id" "$outbox" || return 1
  local -a delivered=(${to_move[@]+"${to_move[@]}"} ${already[@]+"${already[@]}"})
  echo "handed off ${#delivered[@]} item(s) to remote secondmate $id: ${delivered[*]}"
  [ "${#already[@]}" -eq 0 ] || echo "  already staged (recovered): ${already[*]}"
  [ "${#forwarded[@]}" -eq 0 ] || echo "  already handed off (forwarding row present): ${forwarded[*]}"
  warn_stale_public_commitments "$id" "${requested[@]}"
}

with_remote_route_locks() { # <secondmate-id> <function> <args...>
  local id=$1 operation=$2 rc
  shift 2
  case "$id" in '' | *[!A-Za-z0-9._-]*)
    echo "error: unsafe remote handoff id: $id" >&2
    return 1
    ;;
  esac
  ACTIVE_REGISTRY_LOCK=$(secondmate_registry_lock_path "$STATE")
  fm_lock_acquire_wait "$ACTIVE_REGISTRY_LOCK"
  if [ "$(secondmate_registry_field "$REG" "$id" remote 2>/dev/null || true)" != 1 ]; then
    echo "error: pending outbox has no matching remote secondmate route: $id" >&2
    release_remote_locks
    return 1
  fi
  ACTIVE_HANDOFF_LOCK="$STATE/.backlog-handoff-$id.lock"
  fm_lock_acquire_wait "$ACTIVE_HANDOFF_LOCK"
  if "$operation" "$@"; then rc=0; else rc=$?; fi
  release_remote_locks
  return "$rc"
}

resume_remote_outbox() { # <secondmate-id> <outbox-path>
  local id=$1 outbox=$2
  [ -e "$outbox" ] || [ -L "$outbox" ] || return 0
  if [ ! -f "$outbox" ] || [ -L "$outbox" ]; then
    echo "error: unsafe pending handoff outbox: $outbox" >&2
    return 1
  fi
  remote_deliver_outbox "$id" "$outbox"
}

resume_pending_outboxes() {
  local outbox id failed=0
  [ -d "$DATA/handoff" ] || return 0
  for outbox in "$DATA/handoff"/*.outbox.md; do
    [ -e "$outbox" ] || [ -L "$outbox" ] || continue
    id=$(basename "$outbox" .outbox.md)
    case "$id" in '' | *[!A-Za-z0-9._-]*)
      echo "error: unsafe pending handoff id: $id" >&2
      failed=1
      continue
      ;;
    esac
    with_remote_route_locks "$id" resume_remote_outbox "$id" "$outbox" || failed=1
  done
  return "$failed"
}

resume_remote_wake() { # <secondmate-id>
  local id=$1
  [ -e "$DATA/handoff/$id.outbox.md" ] || [ -L "$DATA/handoff/$id.outbox.md" ] || {
    receiver_wake_clear_confirmed "$id"
    receiver_wake_pending_valid "$id" || return 0
    wake_pending_secondmate_receiver "$id"
  }
}

resume_pending_wakes() {
  local marker name id failed=0
  [ -d "$STATE" ] || return 0
  for marker in "$STATE"/.backlog-handoff-*.wake-pending; do
    [ -e "$marker" ] || [ -L "$marker" ] || continue
    name=$(basename "$marker")
    id=${name#.backlog-handoff-}
    id=${id%.wake-pending}
    case "$id" in '' | *[!A-Za-z0-9._-]*)
      echo "error: unsafe pending wake id: $id" >&2
      failed=1
      continue
      ;;
    esac
    [ "$(secondmate_registry_field "$REG" "$id" remote 2>/dev/null || true)" = 1 ] || continue
    with_remote_route_locks "$id" resume_remote_wake "$id" || failed=1
  done
  return "$failed"
}

if [ "$RESUME_PENDING" -eq 1 ]; then
  FAILED=0
  resume_pending_wakes || FAILED=1
  resume_pending_outboxes || FAILED=1
  adopt_handed_off_rows
  exit "$FAILED"
fi

# A store sender classifies from a first read of the store; the move reads it
# again under the row locks (lock_rows_for_move).
if [ "$SENDER_BACKEND" = fleet-tasks ]; then store_snapshot_refresh || exit 1; fi
ACTIVE_REGISTRY_LOCK=$(secondmate_registry_lock_path "$STATE")
fm_lock_acquire_wait "$ACTIVE_REGISTRY_LOCK"
REMOTE=$(secondmate_registry_field "$REG" "$ID" remote 2>/dev/null || true)
[ "$REMOTE" = 1 ] || REMOTE=0
# A store sender asks the receiver first: one in the same store takes the rows
# as a store edit of their home (store_home_handoff), never an outbox.
if [ "$SENDER_BACKEND" = fleet-tasks ]; then
  RECEIVER=$(receiver_backend "$ID" "$REMOTE") || {
    release_remote_locks
    exit 1
  }
  if [ "${RECEIVER%% *}" = fleet-tasks ]; then
    if [ "$REMOTE" != 1 ]; then
      SUB_HOME=$(validate_secondmate_home "$ID" "$(secondmate_home "$ID")") || {
        release_remote_locks
        exit 1
      }
    fi
    ACTIVE_HANDOFF_LOCK="$STATE/.backlog-handoff-$ID.lock"
    fm_lock_acquire_wait "$ACTIVE_HANDOFF_LOCK"
    if store_home_handoff "$ID" "$REMOTE" "$@"; then rc=0; else rc=$?; fi
    release_remote_locks
    exit "$rc"
  fi
fi
if [ "$REMOTE" = 1 ]; then
  ACTIVE_HANDOFF_LOCK="$STATE/.backlog-handoff-$ID.lock"
  fm_lock_acquire_wait "$ACTIVE_HANDOFF_LOCK"
  if remote_handoff "$ID" "$@"; then rc=0; else rc=$?; fi
  release_remote_locks
  exit "$rc"
fi
ACTIVE_HANDOFF_LOCK="$STATE/.backlog-handoff-$ID.lock"
fm_lock_acquire_wait "$ACTIVE_HANDOFF_LOCK"
fm_lock_release "$ACTIVE_REGISTRY_LOCK"
ACTIVE_REGISTRY_LOCK=

RAW_HOME=$(secondmate_home "$ID") || exit 1
[ -n "$RAW_HOME" ] || {
  echo "error: secondmate $ID has no home in $REG" >&2
  exit 1
}
SUB_HOME=$(validate_secondmate_home "$ID" "$RAW_HOME") || exit 1
# The receiver must keep its backlog in markdown, or the moved rows would
# land in a file its readers no longer read.
if [ "$(unset TASKS_AXI_BACKEND; fm_tasks_axi_backend "$SUB_HOME" 2>/dev/null || printf unreadable)" != markdown ]; then
  echo "error: secondmate $ID does not keep its backlog in markdown; handoffs deliver into markdown homes only" >&2
  exit 1
fi
SUB_BACKLOG="$SUB_HOME/data/backlog.md"
validate_backlog_file "main backlog" "$MAIN_BACKLOG" || exit 1
validate_backlog_file "secondmate backlog" "$SUB_BACKLOG" || exit 1

# Classify every key before changing anything: move-from-main, already-in-sub, or
# missing. Abort with no changes if any key matches neither backlog.
TO_MOVE=()
ALREADY=()
MISSING=()
IN_FLIGHT=()
DONE=()
NOT_QUEUED=()
FORWARDED=()
OTHER_MATE=()
for key in "$@"; do
  if backlog_key_section "$SUB_BACKLOG" "$key" >/dev/null; then
    ALREADY+=("$key")
  elif FWD=$(fm_backlog_forwarding_row "$MAIN_BACKLOG" "$key"); then
    if [ "${FWD%% *}" = "$ID" ]; then FORWARDED+=("$key"); else OTHER_MATE+=("$key (${FWD%% *})"); fi
  elif section=$(backlog_key_section "$MAIN_BACKLOG" "$key"); then
    case "$section" in
    "## Queued") TO_MOVE+=("$key") ;;
    "## In flight") IN_FLIGHT+=("$key") ;;
    "## Done") DONE+=("$key") ;;
    *) NOT_QUEUED+=("$key") ;;
    esac
  else
    MISSING+=("$key")
  fi
done

FAILED=0
if [ "${#OTHER_MATE[@]}" -gt 0 ]; then
  echo "error: refusing to hand on forwarding rows of another secondmate: ${OTHER_MATE[*]}" >&2
  FAILED=1
fi
if [ "${#IN_FLIGHT[@]}" -gt 0 ]; then
  echo "error: refusing to hand off in-flight backlog items: ${IN_FLIGHT[*]}" >&2
  FAILED=1
fi
if [ "${#DONE[@]}" -gt 0 ]; then
  echo "error: refusing to hand off Done (historical) backlog items: ${DONE[*]}; handoffs move in-scope queued work only - Done records stay with their home and are pruned/archived." >&2
  FAILED=1
fi
if [ "${#NOT_QUEUED[@]}" -gt 0 ]; then
  echo "error: refusing to hand off non-queued backlog items: ${NOT_QUEUED[*]}; handoffs move in-scope queued work only." >&2
  FAILED=1
fi
if [ "${#MISSING[@]}" -gt 0 ]; then
  echo "error: no backlog item matched these keys in $MAIN_LABEL: ${MISSING[*]}" >&2
  FAILED=1
fi
if [ "$FAILED" -ne 0 ]; then
  echo "       nothing was moved." >&2
  exit 1
fi

REQUESTED_BATCH=$(receiver_wake_batch_id "$@") || {
  echo "error: receiver wake batch identity could not be recorded; nothing was moved" >&2
  exit 1
}

if [ "${#TO_MOVE[@]}" -eq 0 ]; then
  WAKE_PENDING_MARKER="$STATE/.backlog-handoff-$ID.wake-pending"
  PROMOTE=0
  case "$(cat "$WAKE_PENDING_MARKER" 2>/dev/null || true)" in
  prepared:*:"$REQUESTED_BATCH") PROMOTE=1 ;;
  prepared:*)
    echo "error: a prepared receiver wake for secondmate $ID belongs to a different routed batch; retry that original handoff before handling ${ALREADY[*]}" >&2
    exit 1
    ;;
  esac
  # Rebuild a forwarding row an interrupted run did not finish. A store
  # sender's wake stays prepared for this batch until its store rows are
  # forwarding rows, so no other handoff sends it first.
  FORWARD_FAILED=0
  if [ "$SENDER_BACKEND" = fleet-tasks ] && ! ensure_forwarding_rows "$ID" "$SUB_BACKLOG" "$@"; then
    echo "error: a store row is not yet its forwarding row, so secondmate $ID was not woken; rerun this handoff to finish it" >&2
    exit 1
  fi
  [ "$PROMOTE" -eq 0 ] || receiver_wake_promote_prepared "$ID" "$REQUESTED_BATCH" || exit 1
  [ "${#ALREADY[@]}" -eq 0 ] || echo "nothing to move: ${ALREADY[*]} already present in $SUB_BACKLOG"
  [ "${#FORWARDED[@]}" -eq 0 ] || echo "nothing to move: ${FORWARDED[*]} already handed off to $ID (forwarding row present)"
  [ "$SENDER_BACKEND" = fleet-tasks ] || ensure_forwarding_rows "$ID" "$SUB_BACKLOG" "$@" || FORWARD_FAILED=1
  wake_pending_secondmate_receiver "$ID" || exit 1
  exit "$FORWARD_FAILED"
fi

FAILED=0
for key in "${TO_MOVE[@]}"; do
  if claimer=$(backlog_key_claimed "$MAIN_BACKLOG" "$key"); then
    printf 'error: refusing to hand off %s: it is claimed by %s, whose work it is until it is released\n' "$key" "$claimer" >&2
    FAILED=1
  fi
  REFUSAL=$(store_row_refusal "$key" "$ID")
  if [ -n "$REFUSAL" ]; then
    printf 'error: refusing to hand off %s from the Fleet Tasks store: %s\n' "$key" "$REFUSAL" >&2
    FAILED=1
  fi
  while IFS= read -r line; do
    printf 'error: refusing to hand off %s: non-2-space continuation line: %s\n' \
      "$key" "$line" >&2
    FAILED=1
  done < <(backlog_key_noncanonical_body_lines "$MAIN_BACKLOG" "$key")
done
if [ "$FAILED" -ne 0 ]; then
  echo "       nothing was moved." >&2
  exit 1
fi

if ! fm_tasks_axi_compatible; then
  echo "error: a compatible tasks-axi with atomic multi-ID mv support is required to move backlog items; run bin/fm-bootstrap.sh for the required version" >&2
  exit 1
fi
# Held through the mv below; the exit trap releases them on any refusal.
lock_rows_for_move "${TO_MOVE[@]}" || exit 1

WAKE_PENDING_MARKER="$STATE/.backlog-handoff-$ID.wake-pending"
if [ -e "$WAKE_PENDING_MARKER" ] || [ -L "$WAKE_PENDING_MARKER" ]; then
  case "$(cat "$WAKE_PENDING_MARKER" 2>/dev/null || true)" in
  prepared:*:"$REQUESTED_BATCH") receiver_wake_discard_prepared "$ID" || exit 1 ;;
  prepared:*)
    echo "error: a prepared receiver wake for secondmate $ID belongs to a different routed batch; retry that original handoff before moving ${TO_MOVE[*]}" >&2
    exit 1
    ;;
  *)
    wake_pending_secondmate_receiver "$ID" || {
      echo "error: previous receiver wake for secondmate $ID is unresolved; nothing new was moved" >&2
      exit 1
    }
    ;;
  esac
fi
receiver_wake_mark_prepared "$ID" "$REQUESTED_BATCH" || {
  echo "error: receiver wake state for secondmate $ID could not be recorded; nothing was moved" >&2
  exit 1
}

# Seed the destination with firstmate's standard three-section scaffold when it
# does not exist yet, so the moved item lands under the right section. (Left to
# create the file itself, tasks-axi mv writes its own `# Backlog` title format,
# which is not firstmate's home-backlog convention.)
mkdir -p "$SUB_HOME/data"
SUB_CREATED=0
if [ ! -f "$SUB_BACKLOG" ]; then
  printf '## In flight\n\n## Queued\n\n## Done\n' >"$SUB_BACKLOG"
  SUB_CREATED=1
fi

# Delegate the move to tasks-axi. Passing the whole in-scope set to one call is a
# single atomic transaction, so a connected set (blocker + dependents) moves
# together and, on any failure, neither backlog's content changes - the only
# cleanup is a scaffold we just created. tasks-axi writes both its success and
# error output to stdout, so capture it and surface it only on failure.
# A store row leaves dispatch before its copy lands (the header's store sender).
MV_OUT=
if ! store_hold_for_move "$ID" "${TO_MOVE[@]}" ||
  ! MV_OUT=$(tasks-axi mv "${TO_MOVE[@]}" --file "$(move_source "$ID")" --to "$SUB_BACKLOG" --backend markdown 2>&1); then
  if [ "$SUB_CREATED" -eq 1 ]; then
    rm -f "$SUB_BACKLOG"
  fi
  receiver_wake_discard_prepared "$ID" || {
    echo "error: tasks-axi mv failed and receiver wake state could not be cleared" >&2
    exit 1
  }
  if [ -n "$MV_OUT" ]; then
    printf '%s\n' "$MV_OUT" >&2
  fi
  echo "error: tasks-axi mv failed; nothing was moved." >&2
  exit 1
fi
release_stage "$ID"

FORWARD_FAILED=0
ensure_forwarding_rows "$ID" "$SUB_BACKLOG" "$@" || FORWARD_FAILED=1
# The receiver is not woken to work whose store row is not yet its forwarding
# row; the prepared wake waits for the rerun of this batch.
if [ "$FORWARD_FAILED" -ne 0 ] && [ "$SENDER_BACKEND" = fleet-tasks ]; then
  echo "error: the work moved, but its store row is not yet its forwarding row, so secondmate $ID was not woken; rerun this handoff to finish it" >&2
  exit 1
fi
release_move_row_locks
echo "handed off ${#TO_MOVE[@]} item(s) to $ID: ${TO_MOVE[*]}"
echo "  into $SUB_BACKLOG"
receiver_wake_promote_prepared "$ID" "$REQUESTED_BATCH" || {
  echo "error: handed off work to secondmate $ID, but durable receiver wake state could not be recorded" >&2
  exit 1
}
wake_pending_secondmate_receiver "$ID" || exit 1
if [ "${#ALREADY[@]}" -gt 0 ]; then
  echo "  already present (skipped): ${ALREADY[*]}"
fi
if [ "${#FORWARDED[@]}" -gt 0 ]; then
  echo "  already handed off (forwarding row present): ${FORWARDED[*]}"
fi
warn_stale_public_commitments "$ID" "${TO_MOVE[@]}"
if [ "$FORWARD_FAILED" -ne 0 ]; then
  echo "error: the work moved, but a forwarding row is missing; rerun this handoff to write it" >&2
  exit 1
fi

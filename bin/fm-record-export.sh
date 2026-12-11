#!/usr/bin/env bash
# fm-record-export.sh - export a fixed, versioned set of private fleet records.
#
# Usage:
#   fm-record-export.sh sync
#   fm-record-export.sh archive-task <task-id>
#
# config/record-export-root contains exactly one absolute directory path.
# Without that local config file, both commands exit before loading the Python
# filesystem engine or lock library. A configured export requires Python 3.
# The Python engine owns the dedicated root, descriptor-safe traversal, exact
# live snapshots, durable archive transactions, strict manifests, and retention.
# Direct archive calls hold the task metadata lock through source enumeration and
# commit. Teardown already owns that lock and sets FM_RECORD_EXPORT_META_LOCK_HELD.
# On a home whose backlog backend is fleet-tasks, data/backlog.md is the frozen
# copy the cutover left, so sync exports the store's rows instead: the markdown
# snapshot bin/fm-backlog-read-lib.sh fm_backlog_read_file renders (open and
# closed rows), as data/backlog.fleet-tasks.md. A store or backend that cannot
# be read fails the sync before anything is published.
set -eu

case "${1:-}" in
  -h|--help) awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"; exit 0 ;;
esac

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
FM_ROOT=${FM_ROOT_OVERRIDE:-$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd -P)}
FM_HOME=${FM_HOME:-$FM_ROOT}
CONFIG=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
CONFIG_FILE="$CONFIG/record-export-root"
ARCHIVE_META_LOCK=

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

record_export_configured() {
  if [ ! -e "$CONFIG" ] && [ ! -L "$CONFIG" ]; then
    return 1
  fi
  [ -d "$CONFIG" ] && [ ! -L "$CONFIG" ] \
    || die "record export config directory is unsafe: $CONFIG"
  [ -r "$CONFIG" ] && [ -x "$CONFIG" ] \
    || die "record export config directory is inaccessible: $CONFIG"
  if [ ! -e "$CONFIG_FILE" ] && [ ! -L "$CONFIG_FILE" ]; then
    return 1
  fi
  [ -f "$CONFIG_FILE" ] && [ ! -L "$CONFIG_FILE" ] && [ -r "$CONFIG_FILE" ] \
    || die "record export config is not a readable regular file: $CONFIG_FILE"
}

require_python() {
  command -v python3 >/dev/null 2>&1 || die "configured record export requires python3"
}

archive_lock_release() {
  [ -z "$ARCHIVE_META_LOCK" ] || fm_lock_release "$ARCHIVE_META_LOCK" || true
}

run_archive() {  # <task-id>
  local task=$1 rc=0
  record_export_configured || return 0
  require_python
  if [ "${FM_RECORD_EXPORT_META_LOCK_HELD:-0}" = 1 ]; then
    python3 "$SCRIPT_DIR/fm-record-export.py" archive-task "$task"
    return $?
  fi
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  ARCHIVE_META_LOCK=$(fm_meta_lock_path "$STATE/$task.meta") \
    || die "invalid task id for record export archive: $task"
  fm_lock_acquire_wait "$ARCHIVE_META_LOCK" \
    || die "cannot acquire task lock for record export archive: $task"
  trap 'archive_lock_release' EXIT
  trap 'exit 129'"$FM_TRAP_SUBST_CLOSE" HUP
  trap 'exit 130'"$FM_TRAP_SUBST_CLOSE" INT
  trap 'exit 143'"$FM_TRAP_SUBST_CLOSE" TERM
  python3 "$SCRIPT_DIR/fm-record-export.py" archive-task "$task" || rc=$?
  archive_lock_release
  ARCHIVE_META_LOCK=
  trap - EXIT HUP INT TERM
  return "$rc"
}

run_sync() {
  local data=${FM_DATA_OVERRIDE:-$FM_HOME/data} cache path rc=0
  # Only the snapshot read below may name one; never a caller's environment.
  unset FM_RECORD_EXPORT_BACKLOG_SNAPSHOT
  record_export_configured || return 0
  require_python
  # The physical path: the engine opens every component without following links.
  cache=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-record-export.XXXXXX") \
    || die "cannot stage the backlog read for record export"
  # The snapshot holds the whole backlog, so every exit removes it.
  SYNC_CACHE=$cache
  # shellcheck source=bin/fm-trap-lib.sh
  . "$SCRIPT_DIR/fm-trap-lib.sh"
  trap 'rm -rf -- "$SYNC_CACHE"' EXIT
  trap 'exit 129'"$FM_TRAP_SUBST_CLOSE" HUP
  trap 'exit 130'"$FM_TRAP_SUBST_CLOSE" INT
  trap 'exit 143'"$FM_TRAP_SUBST_CLOSE" TERM
  cache=$(CDPATH='' cd -- "$cache" && pwd -P) \
    || die "cannot stage the backlog read for record export"
  # shellcheck disable=SC1091  # Sourced in a subshell to keep this script's shell state.
  if ! path=$(. "$SCRIPT_DIR/fm-tasks-axi-lib.sh" && . "$SCRIPT_DIR/fm-backlog-transition-lib.sh" \
      && . "$SCRIPT_DIR/fm-backlog-read-lib.sh" && fm_backlog_read_file "$data" "$cache" "$data/backlog.md"); then
    rm -rf -- "$cache"
    die "this home's backlog could not be read, so nothing was exported"
  fi
  case "$path" in
    "$cache"/*) FM_RECORD_EXPORT_BACKLOG_SNAPSHOT=$path python3 "$SCRIPT_DIR/fm-record-export.py" sync || rc=$? ;;
    *) python3 "$SCRIPT_DIR/fm-record-export.py" sync || rc=$? ;;
  esac
  rm -rf -- "$cache"
  return "$rc"
}

[ "$#" -ge 1 ] || usage
command=$1
shift
case "$command:$#" in
  sync:0) run_sync ;;
  archive-task:1) run_archive "$1" ;;
  *) usage ;;
esac

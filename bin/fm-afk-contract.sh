#!/usr/bin/env bash
# One quiet record per home. The daemon flag and launch lock belong to
# fm-afk-launch.sh. Old or corrupt records cannot start a new session, hide
# decisions, or grant authority. Preserve them for manual inspection.
set -u

FM_AFK_CONTRACT_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$FM_AFK_CONTRACT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
FM_AFK_CONTRACT_STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
_FM_AFK_CONTRACT_LOCK_TIMEOUT=120
FM_AFK_CONTRACT_LOCK_HELD=
fm_afk_contract_path() {  # [state-dir]
  printf '%s/.afk-contract' "${1:-$FM_AFK_CONTRACT_STATE}"
}
fm_afk_contract_archive_dir() {  # [state-dir]
  printf '%s/afk-contracts' "${1:-$FM_AFK_CONTRACT_STATE}"
}

fm_afk_contract_present() {  # [state-dir]
  [ -f "$(fm_afk_contract_path "${1:-$FM_AFK_CONTRACT_STATE}")" ]
}

fm_afk_contract_live_ordinary_workers() {  # [state-dir]
  local state=${1:-$FM_AFK_CONTRACT_STATE} meta live=0
  for meta in "$state"/*.meta; do
    [ -f "$meta" ] || continue
    [ "$(grep '^kind=' "$meta" 2>/dev/null | tail -1 | cut -d= -f2-)" != secondmate ] || continue
    live=$((live + 1))
  done
  printf '%s\n' "$live"
}
fm_afk_contract_lock_path() {  # [state-dir]
  printf '%s/.afk-contract.lock' "${1:-$FM_AFK_CONTRACT_STATE}"
}

# Lazily reach the lock primitive. bin/fm-wake-lib.sh is a canonical lint root
# in its own right, so keep this an analysis boundary for the same reason
# bin/fm-lease-lib.sh's fm_lease_lock_helpers does.
fm_afk_contract_lock_helpers() {
  command -v fm_lock_acquire_wait_bounded >/dev/null 2>&1 && return 0
  # shellcheck source=/dev/null
  . "$FM_AFK_CONTRACT_DIR/fm-wake-lib.sh"
}

# fm_afk_contract_lock_hold [state-dir]: take the cross-subsystem lock described
# in the header. The acquire is bounded so a wedged holder is refused instead of
# blocking a merge or quiet shutdown forever, and returns 1 WITHOUT the lock so
# every caller refuses rather than proceeding unlocked. A caller that defers on
# contention instead of waiting for a merge passes its own shorter bound.
fm_afk_contract_lock_hold() {  # [state-dir] [timeout-seconds]
  local lock rc=0 STATE timeout
  STATE=${1:-$FM_AFK_CONTRACT_STATE}
  lock=$(fm_afk_contract_lock_path "$STATE")
  timeout=${2:-${FM_TEST_AFK_CONTRACT_LOCK_TIMEOUT:-$_FM_AFK_CONTRACT_LOCK_TIMEOUT}}
  fm_afk_contract_lock_helpers || {
    fm_afk_contract_log "could not load the lock primitive for $lock"
    return 1
  }
  fm_lock_acquire_wait_bounded "$lock" "$timeout" || rc=$?
  if [ "$rc" -ne 0 ]; then
    if [ "$rc" -eq 124 ] && [ -n "${FM_LOCK_HELD_PID:-}" ]; then
      fm_afk_contract_log "the quiet record is locked by live process $FM_LOCK_HELD_PID (an in-flight merge, or another change to this record); nothing was changed"
    else
      fm_afk_contract_log "could not take the quiet record lock at $lock; nothing was changed"
    fi
    return 1
  fi
  FM_AFK_CONTRACT_LOCK_HELD=$lock
}

# Release the lock taken by fm_afk_contract_lock_hold. Idempotent, so callers can
# invoke it unconditionally from their own cleanup.
fm_afk_contract_lock_release() {
  local lock=$FM_AFK_CONTRACT_LOCK_HELD
  [ -n "$lock" ] || return 0
  FM_AFK_CONTRACT_LOCK_HELD=
  fm_afk_contract_lock_helpers || return 1
  fm_lock_release "$lock"
}

fm_afk_contract_log() { printf 'fm-afk-contract: %s\n' "$*" >&2; }
fm_afk_contract_usage() {
  echo 'Usage: FM_AFK_MODE=quiet fm-afk-contract.sh enter | mode | validate | field <name> | archive | live-workers'
}

fm_afk_contract_write_atomic() {  # <path> (content on stdin)
  local path=$1 pending
  mkdir -p "$(dirname "$path")" || return 1
  pending=$(mktemp "$(dirname "$path")/.afk-contract.pending.XXXXXX") || return 1
  if ! cat > "$pending"; then
    rm -f "$pending"
    return 1
  fi
  mv "$pending" "$path" || { rm -f "$pending"; return 1; }
}
fm_afk_contract_read_field() {  # <path> <name>
  local path=$1 name=$2
  [ -f "$path" ] || return 1
  sed -n "s/^${name}: //p" "$path" | head -1
}
fm_afk_contract_validate() {
  local record=$1
  [ -f "$record" ] && [ ! -L "$record" ] || return 1
  [ "$(fm_afk_contract_read_field "$record" mode)" = quiet ] || return 1
  case "$(fm_afk_contract_read_field "$record" entered_epoch)" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ -n "$(fm_afk_contract_read_field "$record" entered)" ]
}

fm_afk_contract_mode() {
  fm_afk_contract_validate "$(fm_afk_contract_path "${1:-$FM_AFK_CONTRACT_STATE}")" || return 1
  printf 'quiet\n'
}

fm_afk_contract_cmd_enter() {
  local record entered
  record=$(fm_afk_contract_path)
  if [ ! -e "$record" ] && [ ! -L "$record" ]; then
    entered=$(date -u +%Y-%m-%dT%H:%M:%SZ) || return 1
    printf 'version: 3\nmode: quiet\nentered: %s\nentered_epoch: %s\n' "$entered" "$(date +%s)" |
      fm_afk_contract_write_atomic "$record" || return 1
  fi
  fm_afk_contract_validate "$record" || { fm_afk_contract_log "invalid record at $record"; return 1; }
  printf 'Quiet mode recorded at %s. Ordinary authority and decisions are unchanged.\n' "$(fm_afk_contract_read_field "$record" entered)"
}

fm_afk_contract_cmd_archive() {
  local record target dir
  record=$(fm_afk_contract_path)
  [ -e "$record" ] || return 0
  fm_afk_contract_validate "$record" || return 1
  dir=$(fm_afk_contract_archive_dir)
  mkdir -p "$dir" || return 1
  target="$dir/$(fm_afk_contract_read_field "$record" entered_epoch).afk-contract"
  [ ! -e "$target" ] || target="$target.$$"
  mv "$record" "$target" || return 1
  printf '%s\n' "$target"
}

fm_afk_contract_locked_cmd() {  # <command> [args...]
  local rc=0
  fm_afk_contract_lock_hold || return 1
  trap 'fm_afk_contract_lock_release || true' EXIT
  "$@" || rc=$?
  trap - EXIT
  fm_afk_contract_lock_release || true
  return "$rc"
}

fm_afk_contract_main() {
  case "${1:-}" in
    enter)
      [ "$#" -eq 1 ] && [ "${FM_AFK_MODE:-}" = quiet ] || { fm_afk_contract_usage >&2; return 2; }
      mkdir -p "$FM_AFK_CONTRACT_STATE" || return 1
      fm_afk_contract_locked_cmd fm_afk_contract_cmd_enter ;;
    mode) fm_afk_contract_mode ;;
    field) fm_afk_contract_read_field "$(fm_afk_contract_path)" "${2:?field required}" ;;
    validate) fm_afk_contract_validate "$(fm_afk_contract_path)" ;;
    live-workers) fm_afk_contract_live_ordinary_workers ;;
    archive) fm_afk_contract_locked_cmd fm_afk_contract_cmd_archive ;;
    -h|--help|help) fm_afk_contract_usage ;;
    *) fm_afk_contract_usage >&2; return 2 ;;
  esac
}
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  fm_afk_contract_main "$@"
fi

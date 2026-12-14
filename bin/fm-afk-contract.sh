#!/usr/bin/env bash
# One quiet record per home. The daemon flag and launch lock belong to
# fm-afk-launch.sh. Old or corrupt records cannot start a new session, hide
# decisions, or grant authority. Only complete retired records may be archived.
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
  local record
  record=$(fm_afk_contract_path "${1:-$FM_AFK_CONTRACT_STATE}")
  [ -e "$record" ] || [ -L "$record" ]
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
  echo 'Usage: FM_AFK_MODE=quiet fm-afk-contract.sh enter | mode | validate | field <name> | archive | retire-legacy | live-workers'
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
# Read just the format, never the stored instructions or grants. Versions 1
# and 2 used the same required scalars. Only v1 has opaque list sections.
fm_afk_contract_kind() {  # <record> -> quiet | legacy
  local record=$1 kind expected
  [ -f "$record" ] && [ ! -L "$record" ] || return 1
  kind=$(LC_ALL=C awk '
    function reject() { bad = 1; exit 1 }
    NR == 1 {
      if (!/^version: [123]$/) reject()
      v = $2; next
    }
    /^  / {
      if (!section) reject()
      if (section == "words") lines++
      next
    }
    {
      section = ""
      if (seen[$1]++) reject()
    }
    v == 1 && /^(clauses|refused):$/ && words { section = "list"; next }
    words { reject() }
    v == 1 && /^merge_grants: -$/ { next }
    v == 1 && /^merge_grants:$/ { section = "list"; next }
    /^entered: [0-9TZ:-]+$/ { entered = 1; next }
    /^entered_epoch: [0-9]+$/ { epoch = 1; next }
    /^mode: quiet$/ { quiet = 1; next }
    v == 3 { reject() }
    /^expected_return: [0-9TZ:-]+$/ { expected = 1; next }
    /^reach_channels: none$/ { reach = 1; next }
    /^reach_announced: .+$/ { announced = 1; next }
    /^spend_max_concurrent_workers: [0-9]+$/ && $2 > 0 { spend = 1; next }
    /^confirmed: [0-9TZ:-]+$/ { confirmed = 1; next }
    /^confirmed_epoch: [0-9]+$/ { stamp = 1; next }
    /^words: -$/ { words = 1; next }
    /^words: [|]-?$/ { words = block = 1; section = "words"; next }
    { reject() }
    END {
      if (bad || !entered || !epoch) exit 1
      if (v == 3 && !quiet) exit 1
      if (v != 3 && !(expected && reach && announced && spend && confirmed && stamp && words)) exit 1
      if (block && !lines) exit 1
      print quiet ? "quiet" : "legacy"
    }
  ' "$record") || return 1
  # Reuse the original writer's UTC date validation.
  if ! command -v fm_utc_iso_to_epoch >/dev/null; then
    # shellcheck source=bin/fm-classify-lib.sh
    . "$FM_AFK_CONTRACT_DIR/fm-classify-lib.sh" || return 1
  fi
  fm_utc_iso_to_epoch "$(fm_afk_contract_read_field "$record" entered)" >/dev/null || return 1
  if [ "$(fm_afk_contract_read_field "$record" version)" != 3 ]; then
    fm_utc_iso_to_epoch "$(fm_afk_contract_read_field "$record" confirmed)" >/dev/null || return 1
    expected=$(fm_afk_contract_read_field "$record" expected_return)
    [ "$expected" = - ] || fm_utc_iso_to_epoch "$expected" >/dev/null || return 1
  fi
  printf '%s\n' "$kind"
}

fm_afk_contract_validate() {
  [ "$(fm_afk_contract_kind "$1")" = quiet ]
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

fm_afk_contract_archive_record() {  # <validated record>, under the contract lock
  local record=$1 target dir epoch n=0
  dir=$(fm_afk_contract_archive_dir)
  [ ! -L "$dir" ] || return 1
  mkdir -p "$dir" || return 1
  epoch=$(fm_afk_contract_read_field "$record" entered_epoch) || return 1
  target="$dir/$epoch.afk-contract"
  while [ -e "$target" ] || [ -L "$target" ]; do
    n=$((n + 1))
    target="$dir/$epoch-$n.afk-contract"
  done
  mv "$record" "$target" || return 1
  printf '%s\n' "$target"
}

fm_afk_contract_retire_inactive() (
  local record=$1 lock
  lock="$STATE/.supervise-daemon.lock"
  # Never orphan a daemon, race its startup, or lose work it acknowledged.
  # Only the launcher can stop it and recover the escalation buffer.
  if ! fm_lock_try_acquire "$lock"; then
    fm_afk_contract_log "daemon ownership unresolved; run bin/fm-afk-launch.sh stop before retrying"
    return 1
  fi
  trap 'fm_lock_release "$lock"' EXIT
  # The daemon holds this lock for its lifetime. Its PID file can outlive
  # a crash and the OS can assign that number to an unrelated process.
  if [ -e "$STATE/.afk" ] || [ -e "$STATE/.afk-daemon-terminal" ] ||
    [ -s "$STATE/.subsuper-escalations" ]; then
    fm_afk_contract_log "daemon state remains; run bin/fm-afk-launch.sh stop before retrying"
    return 1
  fi
  # The former host may already have acknowledged the wakes. Keep its
  # outcomes visible across an opt-out, even if startup stops after archive.
  if [ -s "$STATE/branch-outcomes.jsonl" ]; then
    fm_afk_contract_write_atomic "$STATE/.afk-legacy-outcomes" </dev/null || return 1
  fi
  fm_afk_contract_archive_record "$record"
)

fm_afk_contract_cmd_archive() {
  local record kind
  record=$(fm_afk_contract_path)
  fm_afk_contract_present || return 0
  kind=$(fm_afk_contract_kind "$record") || {
    fm_afk_contract_log "invalid record at $record; preserve it for inspection"
    return 1
  }
  if [ "$kind" = legacy ]; then
    STATE=$FM_AFK_CONTRACT_STATE fm_afk_contract_retire_inactive "$record"
  elif [ "$#" -eq 0 ]; then
    fm_afk_contract_archive_record "$record"
  fi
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
    retire-legacy)
      fm_afk_contract_present || return 0
      fm_afk_contract_validate "$(fm_afk_contract_path)" && return 0
      _FM_AFK_CONTRACT_LOCK_TIMEOUT=1 fm_afk_contract_locked_cmd fm_afk_contract_cmd_archive legacy-only ;;
    -h|--help|help) fm_afk_contract_usage ;;
    *) fm_afk_contract_usage >&2; return 2 ;;
  esac
}
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  fm_afk_contract_main "$@"
fi

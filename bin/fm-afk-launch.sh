#!/usr/bin/env bash
# Quiet supervision owns one daemon and one watcher.
# Usage:
#   fm-afk-launch.sh quiet-check
#     0 means routine events are already quiet. 1 needs a daemon.
#   FM_AFK_MODE=quiet fm-afk-launch.sh enter
#     Record a quiet request before launching a daemon.
#   fm-afk-launch.sh start | start-native
#     Create a supported terminal or prepare the harness's own tracked job.
#   fm-afk-launch.sh stop | reconcile
#     Flush the daemon before removing the flag, or recover a stale terminal.
#   fm-afk-launch.sh recover-orphans
#     Recover an interrupted return when no record, terminal or daemon remains.
# Supported backends: see bin/fm-supervisor-target-lib.sh.
set -u

fm_afk_launch_usage() {
  sed -n '/^# Usage:/,/^# Supported backends:/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in
    -h|--help) fm_afk_launch_usage; exit 0 ;;
  esac
fi

FM_AFK_LAUNCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$FM_AFK_LAUNCH_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
case "$FM_HOME" in
  /*) ;;
  *)
    FM_AFK_LAUNCH_HOME_INPUT=$FM_HOME
    FM_HOME=$(CDPATH='' cd -- "$FM_AFK_LAUNCH_HOME_INPUT" 2>/dev/null && pwd -P) || {
      echo "error: FM_HOME directory cannot be resolved: $FM_AFK_LAUNCH_HOME_INPUT" >&2
      exit 1
    }
    ;;
esac
if [ -n "${FM_STATE_OVERRIDE:-}" ]; then
  case "$FM_STATE_OVERRIDE" in
    /*) ;;
    *)
      FM_AFK_LAUNCH_STATE_INPUT=$FM_STATE_OVERRIDE
      FM_STATE_OVERRIDE=$(CDPATH='' cd -- "$FM_AFK_LAUNCH_STATE_INPUT" 2>/dev/null && pwd -P) || {
        echo "error: FM_STATE_OVERRIDE directory cannot be resolved: $FM_AFK_LAUNCH_STATE_INPUT" >&2
        exit 1
      }
      ;;
  esac
fi
FM_AFK_LAUNCH_STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
FM_AFK_LAUNCH_RECORD="$FM_AFK_LAUNCH_STATE/.afk-daemon-terminal"
FM_AFK_LAUNCH_LOCK="$FM_AFK_LAUNCH_STATE/.afk-launch.lock"
FM_AFK_LAUNCH_WS_LABEL="firstmate-afk-daemon"

# shellcheck source=bin/fm-backend.sh
. "$FM_AFK_LAUNCH_DIR/fm-backend.sh"
# shellcheck source=bin/fm-trap-lib.sh
. "$FM_AFK_LAUNCH_DIR/fm-trap-lib.sh"
# shellcheck source=bin/fm-supervisor-target-lib.sh
. "$FM_AFK_LAUNCH_DIR/fm-supervisor-target-lib.sh"
# fm-afk-start.sh provides the daemon-lock liveness helpers and
# fm_afk_clear_stale_artifacts; it is sourceable (BASH_SOURCE guard) and its
# main does not run on source. It sets `set -eu`, so turn errexit back off for
# this script's best-effort flow immediately after.
# shellcheck source=bin/fm-afk-start.sh
. "$FM_AFK_LAUNCH_DIR/fm-afk-start.sh"
set +e
# The quiet record owner; sourced for its path helpers, driven as a
# command for every record mutation so its output reaches the captain.
# shellcheck source=bin/fm-afk-contract.sh
. "$FM_AFK_LAUNCH_DIR/fm-afk-contract.sh"
FM_AFK_CONTRACT_CMD="$FM_AFK_LAUNCH_DIR/fm-afk-contract.sh"
# The supervision host's home gate and attended readiness check.
# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$FM_AFK_LAUNCH_DIR/fm-supervision-engine-lib.sh"

fm_afk_launch_log() { printf 'fm-afk-launch: %s\n' "$*" >&2; }

fm_afk_launch_lock_owned() {
  local pid expected actual
  [ -d "$FM_AFK_LAUNCH_LOCK" ] || return 1
  pid=$(cat "$FM_AFK_LAUNCH_LOCK/pid" 2>/dev/null) || return 1
  expected=$(cat "$FM_AFK_LAUNCH_LOCK/pid-identity" 2>/dev/null) || return 1
  actual=$(fm_pid_identity "$pid" 2>/dev/null) || return 1
  [ -n "$expected" ] && [ "$actual" = "$expected" ]
}

fm_afk_launch_lock_acquire() {
  local attempt=0 incomplete=0 identity
  mkdir -p "$FM_AFK_LAUNCH_STATE" || return 1
  while [ "$attempt" -lt 200 ]; do
    attempt=$((attempt + 1))
    if mkdir "$FM_AFK_LAUNCH_LOCK" 2>/dev/null; then
      if ! printf '%s' "$$" > "$FM_AFK_LAUNCH_LOCK/pid"; then
        rm -rf "$FM_AFK_LAUNCH_LOCK"
        return 1
      fi
      identity=$(fm_pid_identity "$$" 2>/dev/null) || {
        rm -rf "$FM_AFK_LAUNCH_LOCK"
        return 1
      }
      if [ -z "$identity" ] || ! printf '%s' "$identity" > "$FM_AFK_LAUNCH_LOCK/pid-identity"; then
        rm -rf "$FM_AFK_LAUNCH_LOCK"
        return 1
      fi
      return 0
    fi
    if [ ! -s "$FM_AFK_LAUNCH_LOCK/pid" ] || [ ! -s "$FM_AFK_LAUNCH_LOCK/pid-identity" ]; then
      incomplete=$((incomplete + 1))
      if [ "$incomplete" -lt 20 ]; then
        sleep 0.05
        continue
      fi
    else
      incomplete=0
    fi
    if ! fm_afk_launch_lock_owned; then
      rm -rf "$FM_AFK_LAUNCH_LOCK" 2>/dev/null || return 1
      incomplete=0
      continue
    fi
    sleep 0.05
  done
  fm_afk_launch_log "timed out waiting for launcher lock"
  return 1
}

fm_afk_launch_lock_release() {
  local pid
  pid=$(cat "$FM_AFK_LAUNCH_LOCK/pid" 2>/dev/null || true)
  [ "$pid" = "$$" ] || return 0
  rm -rf "$FM_AFK_LAUNCH_LOCK"
}

fm_afk_launch_primary_harness() {
  fm_supervision_host_primary
}

# The primary harnesses whose arm owner runs the supervision host when the
# home runs it (docs/supervision-host.md).
fm_afk_launch_host_primary() {  # <harness>
  case "$1" in
    claude|cursor|opencode|omp|grok|codex|agy) return 0 ;;
  esac
  return 1
}

# True when the quiet record is a quiet entry's (bin/fm-afk-contract.sh mode).
fm_afk_launch_record_quiet() {
  [ "$(fm_afk_contract_mode "$FM_AFK_LAUNCH_STATE")" = quiet ]
}

# An explicit request takes precedence; otherwise the record owns the mode
# for both a new daemon and a refresh of an existing one.
fm_afk_launch_requested_mode() {
  if [ -n "${FM_AFK_MODE:-}" ]; then
    printf '%s' "$FM_AFK_MODE"
  else
    fm_afk_contract_mode "$FM_AFK_LAUNCH_STATE"
  fi
}

# Whether /quiet needs anything here (the header's QUIET MODE): 0 when it needs
# nothing; 2 on an unrecognized record;
# otherwise 1, with FM_AFK_LAUNCH_QUIET_WHY naming what the attended host
# lacks on a home that runs it, or empty where quiet mode is the daemon's as
# it is without the host (no host, another primary, or quiet mode already
# entered).
fm_afk_launch_quiet_needs_nothing() {
  local harness config
  FM_AFK_LAUNCH_QUIET_WHY=
  harness=$(fm_afk_launch_primary_harness)
  fm_afk_launch_host_primary "$harness" || return 1
  config=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}
  fm_supervision_host_enabled "$config" "$harness" || return 1
  if fm_afk_contract_present "$FM_AFK_LAUNCH_STATE"; then
    fm_afk_launch_record_quiet || return 2
    return 1
  fi
  [ ! -e "$FM_AFK_LAUNCH_STATE/.afk" ] || return 1
  if ! fm_supervision_host_attended_ready "$config" "$harness"; then
    FM_AFK_LAUNCH_QUIET_WHY="$FM_SUPERVISION_HOST_UNREADY${FM_SUPERVISION_ENGINE_PROBLEM:+: $FM_SUPERVISION_ENGINE_PROBLEM}"
  elif ! fm_supervision_host_main_key "$FM_AFK_LAUNCH_STATE" >/dev/null; then
    FM_AFK_LAUNCH_QUIET_WHY="the main session could not be identified"
  elif ! FM_STATE_OVERRIDE="$FM_AFK_LAUNCH_STATE" "$FM_AFK_LAUNCH_DIR/fm-host-mirror.sh" check; then
    FM_AFK_LAUNCH_QUIET_WHY="the dialog mirror is missing or could not be read"
  fi
  [ -z "$FM_AFK_LAUNCH_QUIET_WHY" ]
}

fm_afk_launch_quiet_check() {
  local rc retry
  fm_afk_launch_quiet_needs_nothing
  rc=$?
  if [ "$rc" -eq 2 ]; then
    printf 'Cannot start quiet mode with an unrecognized record. Check state/.afk-contract.\n'
    return 2
  fi
  if [ "$rc" -ne 0 ]; then
    [ -z "$FM_AFK_LAUNCH_QUIET_WHY" ] \
      || printf 'Quiet mode is not already the ordinary posture on this home, because %s, so every attended wake reaches this conversation; quiet mode enters through the quiet daemon instead.\n' "$FM_AFK_LAUNCH_QUIET_WHY"
    return 1
  fi
  if retry=$(fm_supervision_host_paused_until "$FM_AFK_LAUNCH_STATE"); then
    if [ "$(date +%s)" -lt "$retry" ]; then
      retry="its next retry is due at $(fm_supervision_host_clock "$retry")"
    else
      retry="its next wake retries it"
    fi
    printf 'Quiet mode starts nothing on this home, but its supervision session is paused after repeated engine errors: routine wakes reach this conversation until it recovers, and %s.\n' "$retry"
    return 0
  fi
  printf 'Quiet mode needs nothing on this home: the ordinary supervision session already handles the wakes it can while the captain is present, never opens a turn here for a routine outcome, and hands this conversation only what needs it; no daemon and no quiet record are used.\n'
}

fm_afk_launch_daemon_allowed() {
  case "$(fm_afk_launch_primary_harness)" in
    pi|pi-signed) fm_afk_launch_log "Pi handles routine wakes in its supervision branch"; return 1 ;;
  esac
  [ "${FM_AFK_MODE:-quiet}" = quiet ]
}

fm_afk_launch_record_require() {
  local record
  record=$(fm_afk_contract_path "$FM_AFK_LAUNCH_STATE")
  if ! fm_afk_contract_present "$FM_AFK_LAUNCH_STATE"; then
    fm_afk_launch_log "a quiet record is required; run enter before starting the daemon"
    return 1
  fi
  fm_afk_contract_validate "$record" || {
    fm_afk_launch_log "the quiet record is unreadable; run enter before starting the daemon"
    return 1
  }
}

fm_afk_launch_enter() {
  [ "${FM_AFK_MODE:-}" = quiet ] || { fm_afk_launch_usage >&2; return 2; }
  fm_afk_launch_quiet_needs_nothing
  case $? in
    0) fm_afk_launch_log "quiet mode writes no quiet record on this home. Run bin/fm-afk-launch.sh quiet-check"
       return 3 ;;
    2) fm_afk_launch_log "cannot start quiet mode over an unrecognized record"
       return 3 ;;
  esac
  "$FM_AFK_CONTRACT_CMD" enter "$@" || return
}

# The command run inside the created terminal. Real launch runs the shared
# daemon entry; a test overrides it with a harmless placeholder.
fm_afk_launch_entry_cmd() {
  printf '%s' "${FM_AFK_LAUNCH_ENTRY:-$FM_ROOT/bin/fm-afk-start.sh}"
}

# The shell command a created daemon terminal runs. The terminal is not in the
# captain's process tree, so the daemon cannot detect the captain's harness
# itself; the launcher names it here (bin/fm-supervise-daemon.sh
# fm_daemon_primary_harness).
fm_afk_launch_daemon_cmd() {  # <captain-target> <captain-backend>
  printf 'exec env FM_HOME=%q FM_SUPERVISOR_TARGET=%q FM_SUPERVISOR_BACKEND=%q FM_DAEMON_PRIMARY_HARNESS=%q %q' \
    "$FM_HOME" "$1" "$2" "$(fm_afk_launch_primary_harness)" "$(fm_afk_launch_entry_cmd)"
}

fm_afk_launch_record_write() {  # <backend> <target> <extra>
  local pending
  mkdir -p "$FM_AFK_LAUNCH_STATE" || return 1
  pending=$(mktemp "$FM_AFK_LAUNCH_STATE/.afk-daemon-terminal.pending.XXXXXX") || return 1
  printf '%s\t%s\t%s\n' "$1" "$2" "$3" > "$pending" || { rm -f "$pending"; return 1; }
  mv "$pending" "$FM_AFK_LAUNCH_RECORD" || { rm -f "$pending"; return 1; }
}

fm_afk_launch_flag_write() {
  fm_afk_flag_write "$FM_AFK_LAUNCH_STATE" "$(fm_afk_launch_requested_mode)"
}

# Read the recorded terminal into FM_AFK_REC_BACKEND/FM_AFK_REC_TARGET. The third
# field (a herdr workspace id, kept for the record's own documentation) is not
# needed to close by id, so it is discarded; a rex record's third field is the
# dedicated session id, kept in FM_AFK_REC_EXTRA because closing kills it.
# Returns 1 when no record exists.
fm_afk_launch_record_read() {
  local extra record
  FM_AFK_REC_BACKEND=""; FM_AFK_REC_TARGET=""; FM_AFK_REC_EXTRA=""; extra=""
  [ -f "$FM_AFK_LAUNCH_RECORD" ] || return 1
  record=$(cat "$FM_AFK_LAUNCH_RECORD" 2>/dev/null) || record=""
  IFS=$'\t' read -r FM_AFK_REC_BACKEND FM_AFK_REC_TARGET extra \
    < "$FM_AFK_LAUNCH_RECORD" || true
  if ! printf '%s\n' "$record" | awk -F '\t' 'NF != 3 { bad=1 } END { exit !(NR == 1 && !bad) }' \
    || [ -z "$FM_AFK_REC_BACKEND" ] || [ -z "$FM_AFK_REC_TARGET" ]; then
    fm_afk_launch_log "daemon terminal record is malformed; refusing to act on it"
    return 2
  fi
  FM_AFK_REC_EXTRA=$extra
  case "$FM_AFK_REC_BACKEND" in
    herdr) [ -n "$extra" ] ;;
    rex) [ "${extra%%:*}" = session ] && [ "${FM_AFK_REC_TARGET%%:*}" = "${extra#session:}" ] ;;
    tmux) : ;;
    none) [ "$FM_AFK_REC_TARGET" = - ] && [ "$extra" = native ] ;;
    *) return 2 ;;
  esac || { fm_afk_launch_log "daemon terminal record is malformed; refusing to act on it"; return 2; }
}

fm_afk_launch_record_validate_if_present() {
  local result
  fm_afk_launch_record_read
  result=$?
  [ "$result" -ne 2 ]
}

# Close a recorded terminal by EXACT id (never a broad sweep). The
# recorded workspace id (herdr) needs no separate close: closing the pane takes
# its single-tab dedicated workspace with it. A rex daemon owns a dedicated
# session, which is killed by its exact recorded id.
fm_afk_launch_close_terminal() {  # <backend> <target> [extra]
  local backend=$1 target=$2 extra=${3:-}
  case "$backend" in
    rex)
      fm_backend_source rex || return 1
      [ "${extra%%:*}" = session ] || return 1
      fm_backend_rex_cli kill "$extra" >/dev/null 2>&1
      ;;
    herdr)
      fm_backend_source herdr || return 1
      local session=${target%%:*} pane=${target#*:}
      [ -n "$session" ] && [ -n "$pane" ] && [ "$pane" != "$target" ] || return 1
      fm_backend_herdr_cli "$session" pane close "$pane" >/dev/null 2>&1
      ;;
    tmux)
      # target is the dedicated daemon session name - kill exactly it.
      tmux kill-session -t "$target" 2>/dev/null
      ;;
    none)
      return 0
      ;;
    *)
      fm_afk_launch_log "cannot close unknown recorded backend '$backend'"
      return 1
      ;;
  esac
}

fm_afk_launch_terminal_absent() {  # <backend> <target>
  local backend=$1 target=$2 session pane out result code
  case "$backend" in
    rex)
      fm_backend_source rex || return 1
      [ "$(fm_backend_rex_block_presence "$target")" = missing ]
      ;;
    herdr)
      session=${target%%:*}
      pane=${target#*:}
      [ -n "$session" ] && [ -n "$pane" ] && [ "$pane" != "$target" ] || return 1
      out=$(fm_backend_herdr_cli "$session" pane get "$pane" 2>&1)
      result=$?
      [ "$result" -ne 0 ] || return 1
      code=$(printf '%s' "$out" | jq -r '.error.code // empty' 2>/dev/null) || return 1
      [ "$code" = pane_not_found ]
      ;;
    tmux)
      out=$(tmux has-session -t "$target" 2>&1)
      result=$?
      [ "$result" -eq 1 ] || return 1
      printf '%s' "$out" | grep -Eq "can't find session"
      ;;
    none)
      return 0
      ;;
    *) return 1 ;;
  esac
}

fm_afk_launch_close_recorded() {
  local close_result=0
  fm_afk_launch_close_terminal "$FM_AFK_REC_BACKEND" "$FM_AFK_REC_TARGET" "${FM_AFK_REC_EXTRA:-}" || close_result=$?
  if fm_afk_launch_terminal_absent "$FM_AFK_REC_BACKEND" "$FM_AFK_REC_TARGET"; then
    rm -f "$FM_AFK_LAUNCH_RECORD" || return 1
    [ "$close_result" -eq 0 ] || fm_afk_launch_log "terminal close command failed, but exact absence was confirmed"
    return 0
  fi
  fm_afk_launch_log "recorded terminal teardown is unconfirmed; preserving exact id"
  return 1
}

fm_afk_launch_terminal_alive() {  # <backend> <target>
  local backend=$1 target=$2 session pane
  case "$backend" in
    rex)
      fm_backend_source rex || return 1
      fm_backend_rex_target_ready "$target"
      ;;
    herdr)
      session=${target%%:*}
      pane=${target#*:}
      [ -n "$session" ] && [ -n "$pane" ] && [ "$pane" != "$target" ] || return 1
      fm_backend_herdr_cli "$session" pane get "$pane" >/dev/null 2>&1
      ;;
    tmux)
      tmux has-session -t "$target" 2>/dev/null
      ;;
    *) return 1 ;;
  esac
}

fm_afk_launch_wait_ready() {  # <backend> <target>
  local backend=$1 target=$2 attempt=0
  if [ -n "${FM_AFK_LAUNCH_ENTRY:-}" ]; then
    fm_afk_launch_terminal_alive "$backend" "$target"
    return
  fi
  while [ "$attempt" -lt 100 ]; do
    attempt=$((attempt + 1))
    daemon_lock_held_by_live_daemon && return 0
    fm_afk_launch_terminal_alive "$backend" "$target" || return 1
    sleep 0.05
  done
  return 1
}

fm_afk_launch_commit_terminal() {  # <backend> <target> <extra> [already-recorded]
  local backend=$1 target=$2 extra=$3 already_recorded=${4:-0}
  if [ "$already_recorded" -ne 1 ] && ! fm_afk_launch_record_write "$backend" "$target" "$extra"; then
    fm_afk_launch_log "failed to persist daemon terminal record; closing $backend:$target"
    fm_afk_launch_close_terminal "$backend" "$target" "$extra"
    return 1
  fi
  if ! fm_afk_launch_wait_ready "$backend" "$target"; then
    fm_afk_launch_log "daemon did not become ready; closing $backend:$target"
    FM_AFK_REC_BACKEND=$backend
    FM_AFK_REC_TARGET=$target
    FM_AFK_REC_EXTRA=$extra
    fm_afk_launch_close_recorded
    return 1
  fi
}

fm_afk_launch_herdr_recover_created() {  # <session> <label>
  local session=$1 label=$2 workspaces ws_count wsid panes pane_count pane attempt=0
  while [ "$attempt" -lt 20 ]; do
    attempt=$((attempt + 1))
    workspaces=$(fm_backend_herdr_cli "$session" workspace list 2>/dev/null) || { sleep 0.05; continue; }
    ws_count=$(printf '%s' "$workspaces" | jq --arg want "$label" \
      '[.result.workspaces[]? | select(.label == $want)] | length' 2>/dev/null) || { sleep 0.05; continue; }
    if [ "$ws_count" = 0 ]; then
      sleep 0.05
      continue
    fi
    [ "$ws_count" = 1 ] || return 1
    wsid=$(printf '%s' "$workspaces" | jq -r --arg want "$label" \
      '.result.workspaces[]? | select(.label == $want) | .workspace_id' 2>/dev/null) || return 1
    [ -n "$wsid" ] || return 1
    panes=$(fm_backend_herdr_cli "$session" pane list --workspace "$wsid" 2>/dev/null) || { sleep 0.05; continue; }
    pane_count=$(printf '%s' "$panes" | jq '[.result.panes[]?] | length' 2>/dev/null) || { sleep 0.05; continue; }
    if [ "$pane_count" = 0 ]; then
      sleep 0.05
      continue
    fi
    [ "$pane_count" = 1 ] || return 1
    pane=$(printf '%s' "$panes" | jq -r '.result.panes[0].pane_id // empty' 2>/dev/null) || return 1
    [ -n "$pane" ] || return 1
    printf '%s\t%s' "$wsid" "$pane"
    return 0
  done
  return 1
}

# Reconcile a recorded-but-dead terminal: if a record exists and no live daemon
# owns it, close the leaked terminal by exact id and drop the record.
fm_afk_launch_reconcile() {
  local read_result
  if daemon_lock_held_by_live_daemon; then
    return 0
  fi
  fm_afk_launch_record_read
  read_result=$?
  if [ "$read_result" -eq 0 ]; then
    fm_afk_launch_log "reconciling leaked daemon terminal ${FM_AFK_REC_BACKEND}:${FM_AFK_REC_TARGET}"
    fm_afk_launch_close_recorded
  elif [ "$read_result" -eq 2 ]; then
    return 1
  fi
}

# The delivery buffer is durable work. A daemon may have appended to it or
# delivered it before a launch failure, so never restore a stale snapshot.
fm_afk_launch_restore_backup() {  # <backup> <had-afk>
  local backup=$1 had_afk=$2 artifact result=0
  rm -f "$FM_AFK_LAUNCH_STATE/.afk" \
    "$FM_AFK_LAUNCH_STATE/.subsuper-inject-wedged" \
    "$FM_AFK_LAUNCH_STATE/.subsuper-unknown-acked" \
    "$FM_AFK_LAUNCH_STATE"/.subsuper-stale-* \
    "$FM_AFK_LAUNCH_STATE"/.subsuper-reported-stale-* \
    "$FM_AFK_LAUNCH_STATE"/.subsuper-dialog-* \
    "$FM_AFK_LAUNCH_STATE"/.subsuper-paused-* \
    "$FM_AFK_LAUNCH_STATE"/.subsuper-pause-until-due-* || result=1
  if [ "$had_afk" -eq 1 ]; then
    cp "$backup/.afk" "$FM_AFK_LAUNCH_STATE/.afk" || result=1
  fi
  for artifact in .subsuper-inject-wedged .subsuper-unknown-acked "$backup"/.subsuper-stale-* "$backup"/.subsuper-reported-stale-* "$backup"/.subsuper-dialog-* "$backup"/.subsuper-paused-* "$backup"/.subsuper-pause-until-due-*; do
    artifact=${artifact##*/}
    if [ -e "$backup/$artifact" ]; then
      cp -p "$backup/$artifact" "$FM_AFK_LAUNCH_STATE/$artifact" || result=1
    fi
  done
  if [ "$result" -eq 0 ]; then
    rm -rf "$backup" || return 1
  else
    fm_afk_launch_log "rollback restoration incomplete; backup retained at $backup"
  fi
  return "$result"
}

# Launch the daemon in a non-visible herdr terminal in the CAPTAIN's session
# (so the daemon can inject into the captain pane, which lives there). A
# dedicated background workspace (--no-focus) holds exactly one tab/pane; it
# never touches the captain's active tab. Prints the record line on success.
fm_afk_launch_create_herdr() {  # <captain-target> <captain-backend>
  local captain_target=$1 captain_backend=$2 session out wsid pane cmd label recovered create_result
  session=${captain_target%%:*}
  if [ -z "$session" ] || [ "$session" = "$captain_target" ]; then
    fm_afk_launch_log "cannot derive herdr session from captain target '$captain_target'"
    return 1
  fi
  fm_backend_source herdr || return 1
  fm_backend_herdr_server_ensure "$session" || { fm_afk_launch_log "herdr server not ready for session '$session'"; return 1; }
  label=${FM_AFK_LAUNCH_LABEL:-"$FM_AFK_LAUNCH_WS_LABEL-$$-${RANDOM:-0}-$(date '+%s')"}
  out=$(fm_backend_herdr_cli "$session" workspace create --cwd "$FM_HOME" --label "$label" --no-focus 2>/dev/null)
  create_result=$?
  wsid=$(printf '%s' "$out" | jq -r '.result.workspace.workspace_id // empty' 2>/dev/null)
  pane=$(printf '%s' "$out" | jq -r '.result.root_pane.pane_id // empty' 2>/dev/null)
  if [ "$create_result" -ne 0 ] && [ -n "$wsid" ] && [ -n "$pane" ]; then
    fm_afk_launch_log "herdr create failed after returning exact ids; closing $session:$pane"
    if fm_afk_launch_record_write herdr "$session:$pane" "$wsid"; then
      FM_AFK_REC_BACKEND=herdr
      FM_AFK_REC_TARGET="$session:$pane"
      fm_afk_launch_close_recorded || true
    else
      fm_afk_launch_log "failed to persist exact id for failed herdr create"
    fi
    return 1
  fi
  if [ -z "$wsid" ] || [ -z "$pane" ]; then
    recovered=$(fm_afk_launch_herdr_recover_created "$session" "$label") || {
      fm_afk_launch_log "herdr create did not yield a recoverable exact workspace/pane id"
      return 1
    }
    IFS=$'\t' read -r wsid pane <<< "$recovered"
  fi
  cmd=$(fm_afk_launch_daemon_cmd "$captain_target" "$captain_backend")
  if ! fm_afk_launch_record_write herdr "$session:$pane" "$wsid"; then
    fm_afk_launch_log "failed to persist herdr daemon terminal record; closing $session:$pane"
    fm_afk_launch_close_terminal herdr "$session:$pane"
    return 1
  fi
  if ! fm_backend_herdr_cli "$session" pane run "$pane" "$cmd" >/dev/null 2>&1; then
    fm_afk_launch_log "failed to run daemon in herdr pane $session:$pane; closing it"
    FM_AFK_REC_BACKEND=herdr
    FM_AFK_REC_TARGET="$session:$pane"
    fm_afk_launch_close_recorded || true
    return 1
  fi
  fm_afk_launch_commit_terminal herdr "$session:$pane" "$wsid" 1 || return 1
  fm_afk_launch_log "daemon launched in non-visible herdr workspace $wsid (pane $session:$pane), supervising $captain_target"
}

# Launch the daemon in a dedicated Rex session of its own (never a tab in the
# captain's session), recorded by exact ids before the daemon command is typed
# into its shell, mirroring the herdr create-record-run order.
fm_afk_launch_create_rex() {  # <captain-target> <captain-backend>
  local captain_target=$1 captain_backend=$2 out sid bid target cmd label
  fm_backend_source rex || return 1
  fm_backend_rex_version_check || { fm_afk_launch_log "rex server not ready"; return 1; }
  label=${FM_AFK_LAUNCH_LABEL:-"$FM_AFK_LAUNCH_WS_LABEL-$$-${RANDOM:-0}-$(date '+%s')"}
  out=$(fm_backend_rex_cli new "$label" --cwd "$FM_HOME" --json 2>/dev/null) || {
    fm_afk_launch_log "rex could not create the daemon session '$label'"
    return 1
  }
  sid=$(printf '%s' "$out" | jq -r '.session_id // empty' 2>/dev/null)
  bid=$(printf '%s' "$out" | jq -r '.initial_windows[0].block_ids[0] // empty' 2>/dev/null)
  if ! fm_backend_rex_id_valid session "$sid" || ! fm_backend_rex_id_valid block "$bid"; then
    fm_afk_launch_log "rex create did not yield exact session/block ids for '$label'"
    return 1
  fi
  target=$(fm_backend_rex_target "$sid" "$bid")
  cmd=$(fm_afk_launch_daemon_cmd "$captain_target" "$captain_backend")
  if ! fm_afk_launch_record_write rex "$target" "$sid"; then
    fm_afk_launch_log "failed to persist rex daemon terminal record; closing $sid"
    fm_afk_launch_close_terminal rex "$target" "$sid"
    return 1
  fi
  if ! fm_backend_rex_send_text_line "$target" "$cmd"; then
    fm_afk_launch_log "failed to run daemon in rex block $target; closing its session"
    FM_AFK_REC_BACKEND=rex
    FM_AFK_REC_TARGET=$target
    FM_AFK_REC_EXTRA=$sid
    fm_afk_launch_close_recorded || true
    return 1
  fi
  fm_afk_launch_commit_terminal rex "$target" "$sid" 1 || return 1
  fm_afk_launch_log "daemon launched in dedicated rex session $sid (block $target), supervising $captain_target"
}

# Launch the daemon in a detached tmux session (never a split-window in the
# captain's window). tmux pane ids are server-global, so the daemon reaches the
# captain pane by its %id from this separate session.
fm_afk_launch_create_tmux() {  # <captain-target> <captain-backend>
  local captain_target=$1 captain_backend=$2 session cmd hash nonce
  hash=$(printf '%s' "$FM_HOME" | cksum | cut -d' ' -f1)
  nonce="$$-${RANDOM:-0}-$(date '+%s')"
  session="fm-afk-daemon-$hash-$nonce"
  cmd=$(fm_afk_launch_daemon_cmd "$captain_target" "$captain_backend")
  if ! fm_afk_launch_record_write tmux "$session" ""; then
    fm_afk_launch_log "failed to persist planned tmux daemon session '$session'"
    return 1
  fi
  if ! tmux new-session -d -s "$session" "$cmd" 2>/dev/null; then
    fm_afk_launch_log "failed to create detached tmux daemon session '$session'"
    if ! rm -f "$FM_AFK_LAUNCH_RECORD"; then
      fm_afk_launch_log "failed to remove planned tmux daemon record after creation failure"
    fi
    return 1
  fi
  fm_afk_launch_commit_terminal tmux "$session" "" 1 || return 1
  fm_afk_launch_log "daemon launched in detached tmux session '$session', supervising $captain_target"
}

fm_afk_launch_start() {
  local captain_target captain_backend backup artifact had_afk=0 result
  fm_afk_launch_daemon_allowed || return 1
  fm_afk_launch_record_require || return 1
  # Capture the captain endpoint FIRST, before creating anything.
  captain_target=$(discover_supervisor_target) || {
    fm_afk_launch_log "could not resolve the captain supervisor pane (set FM_SUPERVISOR_TARGET)"
    return 1; }
  captain_backend=$(discover_supervisor_backend) || {
    fm_afk_launch_log "could not resolve the captain supervisor backend (set FM_SUPERVISOR_BACKEND)"
    return 1; }
  if [ "$captain_backend" = t3code ]; then
    fm_afk_launch_log "backend t3code hosts no terminal to launch the daemon in; use 'fm-afk-launch.sh start-native' and run bin/fm-afk-start.sh through the harness's tracked background tool"
    return 1
  fi

  mkdir -p "$FM_AFK_LAUNCH_STATE"

  if daemon_lock_held_by_live_daemon; then
    fm_afk_launch_record_validate_if_present || return 1
    if ! fm_afk_launch_flag_write; then
      fm_afk_launch_log "failed to refresh quiet-mode flag"
      return 1
    fi
    fm_afk_launch_log "daemon already running; refreshed quiet-mode flag (no new terminal)"
    return 0
  fi

  backup=$(mktemp -d "$FM_AFK_LAUNCH_STATE/.afk-launch-backup.XXXXXX") || return 1
  if [ -f "$FM_AFK_LAUNCH_STATE/.afk" ]; then
    had_afk=1
    cp "$FM_AFK_LAUNCH_STATE/.afk" "$backup/.afk" || { rm -rf "$backup"; return 1; }
  fi
  for artifact in .subsuper-inject-wedged .subsuper-unknown-acked "$FM_AFK_LAUNCH_STATE"/.subsuper-stale-* "$FM_AFK_LAUNCH_STATE"/.subsuper-reported-stale-* "$FM_AFK_LAUNCH_STATE"/.subsuper-dialog-* "$FM_AFK_LAUNCH_STATE"/.subsuper-paused-* "$FM_AFK_LAUNCH_STATE"/.subsuper-pause-until-due-*; do
    artifact=${artifact##*/}
    if [ -e "$FM_AFK_LAUNCH_STATE/$artifact" ]; then
      cp -p "$FM_AFK_LAUNCH_STATE/$artifact" "$backup/$artifact" || { rm -rf "$backup"; return 1; }
    fi
  done
  if ! fm_afk_launch_reconcile; then
    result=1
  else
    if fm_afk_clear_stale_artifacts "$FM_AFK_LAUNCH_STATE"; then
      result=0
    else
      fm_afk_launch_log "failed to clear stale quiet-mode artifacts"
      result=1
    fi
  fi
  if [ "$result" -eq 0 ]; then
    if ! fm_afk_launch_flag_write; then
      fm_afk_launch_log "failed to write quiet-mode flag"
      result=1
    fi
  fi

  if [ "$result" -eq 0 ]; then
    case "$captain_backend" in
      herdr) fm_afk_launch_create_herdr "$captain_target" "$captain_backend"; result=$? ;;
      tmux)  fm_afk_launch_create_tmux "$captain_target" "$captain_backend"; result=$? ;;
      rex)   fm_afk_launch_create_rex "$captain_target" "$captain_backend"; result=$? ;;
      *)
        fm_afk_launch_log "no non-visible daemon-launch primitive for backend '$captain_backend' yet (supported: herdr, tmux, rex)"
        result=1
        ;;
    esac
  fi
  if [ "$result" -ne 0 ]; then
    fm_afk_launch_restore_backup "$backup" "$had_afk" || result=1
  else
    rm -rf "$backup" || result=1
  fi
  return "$result"
}

fm_afk_launch_start_native() {
  local backup artifact had_afk=0 result=0
  mkdir -p "$FM_AFK_LAUNCH_STATE" || return 1
  fm_afk_launch_daemon_allowed || return 1
  fm_afk_launch_record_require || return 1
  if daemon_lock_held_by_live_daemon; then
    fm_afk_launch_record_validate_if_present || return 1
    fm_afk_launch_flag_write || return 1
    fm_afk_launch_log "daemon already running; refreshed quiet-mode flag"
    return 0
  fi
  backup=$(mktemp -d "$FM_AFK_LAUNCH_STATE/.afk-launch-backup.XXXXXX") || return 1
  if [ -f "$FM_AFK_LAUNCH_STATE/.afk" ]; then
    had_afk=1
    cp "$FM_AFK_LAUNCH_STATE/.afk" "$backup/.afk" || { rm -rf "$backup"; return 1; }
  fi
  for artifact in .subsuper-inject-wedged .subsuper-unknown-acked "$FM_AFK_LAUNCH_STATE"/.subsuper-stale-* "$FM_AFK_LAUNCH_STATE"/.subsuper-reported-stale-* "$FM_AFK_LAUNCH_STATE"/.subsuper-dialog-* "$FM_AFK_LAUNCH_STATE"/.subsuper-paused-* "$FM_AFK_LAUNCH_STATE"/.subsuper-pause-until-due-*; do
    artifact=${artifact##*/}
    if [ -e "$FM_AFK_LAUNCH_STATE/$artifact" ]; then
      cp -p "$FM_AFK_LAUNCH_STATE/$artifact" "$backup/$artifact" || { rm -rf "$backup"; return 1; }
    fi
  done
  fm_afk_launch_reconcile || result=1
  if [ "$result" -eq 0 ]; then
    if ! fm_afk_clear_stale_artifacts "$FM_AFK_LAUNCH_STATE"; then
      fm_afk_launch_log "failed to clear stale quiet-mode artifacts"
      result=1
    elif ! fm_afk_launch_flag_write; then
      result=1
    fi
  fi
  if [ "$result" -eq 0 ]; then
    fm_afk_launch_record_write none - native || result=1
  fi
  if [ "$result" -ne 0 ]; then
    fm_afk_launch_restore_backup "$backup" "$had_afk" || result=1
  else
    rm -rf "$backup" || result=1
  fi
  return "$result"
}

# A successful daemon exit does not mean the last injection succeeded.
# Its original wakes may already be acknowledged. Give the normal drain
# one durable reference to the full buffer before ending the session.
fm_afk_launch_handoff_pending() (
  local buf="$FM_AFK_LAUNCH_STATE/.subsuper-escalations" dir digest name key note
  [ ! -L "$buf" ] || return 1
  [ -s "$buf" ] || [ -e "$buf.handoff" ] || [ -e "$buf.handoff.published" ] || [ -e "$buf.handoff.source" ] || return 0
  if [ -s "$buf" ]; then
    [ -f "$buf" ] && [ -r "$buf" ] && [ -w "$buf" ] || return 1
  fi
  # Stop owns the launcher lock. Never hold it behind a stalled drain.
  if ! fm_lock_acquire_wait_bounded "$FM_WAKE_QUEUE_LOCK" 2; then
    fm_afk_launch_log "could not acquire the wake queue lock, pending updates preserved"
    return 1
  fi
  trap 'fm_lock_release "$FM_WAKE_QUEUE_LOCK"' EXIT

  # Persist the digest name before publishing. A stop interrupted after append
  # can finish retiring this buffer under the same lock without another wake.
  dir="$FM_AFK_LAUNCH_STATE/.subsuper-digests"
  [ ! -L "$dir" ] || return 1
  mkdir -p "$dir" || return 1
  note="Check the session for prior delivery before acting."
  fm_afk_retire_published_locked "$FM_AFK_LAUNCH_STATE" || return 1
  [ -s "$buf" ] || { rm -f "$buf"; return; }
  name=$(cat "$buf.handoff" 2>/dev/null || true)
  if ! [[ "$name" =~ ^quiet\.[a-zA-Z0-9]{6}$ ]] || ! cmp -s "$buf" "$dir/$name"; then
    digest=$(mktemp "$dir/quiet.XXXXXX") || return 1
    name=${digest##*/}
    if ! cat "$buf" > "$digest" ||
       ! printf '%s\n' "$name" | fm_afk_contract_write_atomic "$buf.handoff"; then
      rm -f "$digest"
      return 1
    fi
  fi
  digest="$dir/$name"
  key="quiet-stop:$name"
  if [ -s "$buf.frozen" ]; then
    note="T3 delivery unconfirmed through line $(awk 'END {print NR-2}' "$buf.frozen"). $note"
  fi
  # Keep the published file's identity through restart and acknowledgement.
  # An unlink or replacement must distinguish even byte-identical updates.
  ln "$buf" "$buf.handoff.source" || return 1
  fm_wake_append_locked --marker-wait 2 check "$key" \
    "check: $note Read pending quiet updates at $digest" || return 1
  # If work arrived during publication, let retry retire just the prefix.
  [ "$buf" -ef "$buf.handoff.source" ] && cmp -s "$buf" "$digest" || return 1
  rm -f "$buf" || return 1
  fm_afk_launch_log "$note Read pending quiet updates via bin/fm-wake-drain.sh at $digest"
  rm -f "$buf.handoff" || return 1
  rm -f "$buf.handoff.source" "$buf.since" "$buf.frozen" "$buf.frozen-msg" "$buf.next-since"
)

# Locked startup can outlive an old return that cleared the record before
# reporting the buffer. Never stop a daemon or consume a new quiet request.
fm_afk_launch_recover_orphans() (
  local state=$FM_AFK_LAUNCH_STATE flag="$FM_AFK_LAUNCH_STATE/.afk"
  fm_afk_contract_lock_hold "$state" 1 || return 1
  trap 'fm_afk_contract_lock_release' EXIT
  if fm_afk_contract_present "$state" || [ -e "$FM_AFK_LAUNCH_RECORD" ] || [ -L "$FM_AFK_LAUNCH_RECORD" ]; then
    return 1
  fi
  fm_lock_try_acquire "$FM_AFK_LOCK" || return 1
  trap 'fm_lock_release "$FM_AFK_LOCK"; fm_afk_contract_lock_release' EXIT
  fm_lock_try_acquire "$state/.cursor-park-owner.lock" || return 1
  trap 'fm_lock_release "$state/.cursor-park-owner.lock"; fm_lock_release "$FM_AFK_LOCK"; fm_afk_contract_lock_release' EXIT
  if [ -e "$flag" ] || [ -L "$flag" ]; then
    [ -f "$flag" ] && [ ! -L "$flag" ] || return 1
    # Only known old flags (empty, timestamp, or away with a timestamp).
    LC_ALL=C awk '
      NR == 1 && /^away$/ { away=1; next }
      NR == 1+away && /^[0-9]+$/ { next }
      { exit 1 }
    ' "$flag" || return 1
  fi
  fm_afk_launch_handoff_pending || return 1
  rm -f "$flag"
)

fm_afk_launch_stop() {
  local pid pid_identity current_identity result=0 read_result archived closed_daemon_terminal=0
  fm_afk_launch_record_read
  read_result=$?
  if [ "$read_result" -eq 2 ]; then
    fm_afk_launch_log "malformed daemon terminal record; refusing to stop quiet mode"
    return 1
  fi
  # (1) SIGTERM the daemon so its cleanup trap flushes buffered escalations
  # WHILE state/.afk is still present (the exit-ordering fix: clearing .afk
  # first would make that flush a no-op via inject_msg's presence gate).
  pid=""
  pid_identity=""
  if daemon_lock_held_by_live_daemon; then
    pid=$(daemon_lock_pid 2>/dev/null) || return 1
    pid_identity=$(fm_pid_identity "$pid" 2>/dev/null) || return 1
  fi
  if [ -n "$pid" ]; then
    if ! kill -TERM "$pid" 2>/dev/null; then
      fm_afk_launch_log "failed to signal quiet-mode daemon pid=$pid"
      result=1
    fi
    for _ in $(seq 1 40); do
      fm_pid_alive "$pid" || break
      sleep 0.25
    done
  fi
  if [ -n "$pid" ] && fm_pid_alive "$pid"; then
    current_identity=$(fm_pid_identity "$pid" 2>/dev/null) || {
      fm_afk_launch_log "could not confirm quiet-mode daemon exit; preserving lifecycle state"
      return 1
    }
    if [ "$current_identity" = "$pid_identity" ]; then
      fm_afk_launch_log "quiet-mode daemon did not exit after SIGTERM; preserving lifecycle state"
      return 1
    fi
  fi
  # (2) Close the daemon's own terminal by exact id. A native/none record or
  # an absent record means no terminal existed for this entry (Pi never
  # launches one).
  if [ "$read_result" -eq 0 ]; then
    if [ "$FM_AFK_REC_BACKEND" != none ]; then
      closed_daemon_terminal=1
    fi
    fm_afk_launch_close_recorded || result=1
    [ "$result" -eq 0 ] || closed_daemon_terminal=0
  fi
  if ! fm_afk_launch_handoff_pending; then
    fm_afk_launch_log "could not hand off $FM_AFK_LAUNCH_STATE/.subsuper-escalations, retry stop before resuming"
    return 1
  fi
  # (3) Clear the quiet-mode flag, then (4) archive the quiet record LAST so the
  # posture ends only once every daemon-side artifact is down.
  if ! rm -f "$FM_AFK_LAUNCH_STATE/.afk"; then
    fm_afk_launch_log "failed to clear quiet-mode flag"
    result=1
  fi
  # The session's per-task supervision markers are episode state that ends with
  # it: left behind, the NEXT session's first housekeeping reads the stale/pause
  # clocks as its own and reports a possible wedge whose duration never
  # happened. A wait that still stands is re-declared and re-windowed fresh.
  if ! rm -f "$FM_AFK_LAUNCH_STATE"/.subsuper-stale-* \
    "$FM_AFK_LAUNCH_STATE"/.subsuper-reported-stale-* \
    "$FM_AFK_LAUNCH_STATE"/.subsuper-dialog-* \
    "$FM_AFK_LAUNCH_STATE"/.subsuper-paused-* \
    "$FM_AFK_LAUNCH_STATE"/.subsuper-pause-until-due-*; then
    fm_afk_launch_log "failed to clear the session's per-task supervision markers"
    result=1
  fi
  if [ "$result" -eq 0 ] && fm_afk_contract_present "$FM_AFK_LAUNCH_STATE"; then
    if archived=$("$FM_AFK_CONTRACT_CMD" archive); then
      fm_afk_launch_log "quiet record archived at $archived"
    else
      fm_afk_launch_log "failed to archive the quiet record; it still stands"
      result=1
    fi
  fi
  if [ "$result" -eq 0 ]; then
    if [ "$closed_daemon_terminal" -eq 1 ]; then
      fm_afk_launch_log "quiet mode stopped; daemon terminal torn down, .afk cleared, and the quiet record archived"
    else
      fm_afk_launch_log "quiet mode stopped; no daemon terminal was running, .afk cleared, and the quiet record archived"
    fi
  else
    fm_afk_launch_log "quiet mode stopped; terminal teardown or the record archive remains recorded for retry"
  fi
  return "$result"
}

# Roll back a failed quiet start (the header's QUIET MODE): with a quiet record
# and no live daemon, archive the record as `stop` does. Returns <status>.
fm_afk_launch_quiet_rollback() {  # <status>
  local status=$1
  if [ "$(fm_afk_launch_requested_mode)" = quiet ] && fm_afk_launch_record_quiet \
    && ! daemon_lock_held_by_live_daemon; then
    fm_afk_launch_log "the quiet daemon did not start; ending quiet mode so its record does not outlive it"
    fm_afk_launch_stop
  fi
  return "$status"
}

fm_afk_launch_main() {
  local result
  # Traps first, lock second. Acquiring before the handlers exist leaves a
  # window where a signal terminates this process by default action and leaks
  # the lock directory, which then blocks the next quiet-mode launch until the
  # stale-owner reclaim path clears it. fm_afk_launch_lock_release only removes
  # a lock this process owns, so arming it before acquisition is safe.
  trap fm_afk_launch_lock_release EXIT
  trap 'exit 130'"$FM_TRAP_SUBST_CLOSE" INT
  trap 'exit 143'"$FM_TRAP_SUBST_CLOSE" TERM
  fm_afk_launch_lock_acquire || return 1
  case "${1:-start}" in
    enter) shift; fm_afk_launch_enter "$@" ;;
    start) fm_afk_launch_start || fm_afk_launch_quiet_rollback $? ;;
    start-native) fm_afk_launch_start_native || fm_afk_launch_quiet_rollback $? ;;
    stop) fm_afk_launch_stop ;;
    recover-orphans) fm_afk_launch_recover_orphans ;;
    reconcile) fm_afk_launch_reconcile ;;
    quiet-check) fm_afk_launch_quiet_check ;;
    -h|--help|help) fm_afk_launch_usage ;;
    *) fm_afk_launch_usage >&2; return 2 ;;
  esac
  result=$?
  fm_afk_launch_lock_release || result=1
  trap - EXIT INT TERM
  return "$result"
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  fm_afk_launch_main "$@"
fi

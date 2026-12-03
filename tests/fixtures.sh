#!/usr/bin/env bash
# tests/fixtures.sh - shared fake-toolchain and spawn-world builders.
#
# Source this from a test file:
#   # shellcheck source=tests/fixtures.sh
#   . "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
#
# Generic reporters, temp roots, git fixtures, and fail/pass/fm_test_cleanup
# come from tests/lib.sh, pulled in below. This file owns the shared fake
# no-mistakes, gh, gh-axi, tmux, ssh, and spawn-world helpers. Wake-queue mocks
# stay in wake-helpers.sh; secondmate-lifecycle mocks stay in
# secondmate-helpers.sh.
#
# FM_TEST_NO_MISTAKES_VERSION is the single default version for the shared fake
# no-mistakes banner. Override a single case with FM_FAKE_NO_MISTAKES_VERSION
# rather than editing a stub body.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if [ -n "${FM_TEST_FIXTURES_SOURCED:-}" ]; then
  return 0
fi
FM_TEST_FIXTURES_SOURCED=1

# The fake banner's version. Bootstrap no longer checks no-mistakes
# (docs/fork-decisions/2026-11-15-no-mistakes-not-a-required-tool.md); the
# pipeline tests that still drive a fake no-mistakes read this.
export FM_TEST_NO_MISTAKES_VERSION=1.46.0
export FM_TEST_NO_MISTAKES_FAKE_VERSION="no-mistakes version v${FM_TEST_NO_MISTAKES_VERSION} (fake)"
export FM_TEST_NO_MISTAKES_FAKE_VERSION_TS="${FM_TEST_NO_MISTAKES_FAKE_VERSION} 2026-06-27T00:02:18Z"
export FM_TEST_GH_AXI_VERSION=0.1.29

# --- fake no-mistakes -------------------------------------------------------

# fm_test_fake_no_mistakes <fakebin>
# Drops a no-mistakes stub that answers --version with
# FM_TEST_NO_MISTAKES_FAKE_VERSION (or FM_FAKE_NO_MISTAKES_VERSION when set)
# and exits 0 for every other invocation.
fm_test_fake_no_mistakes() {
  local fakebin=$1
  cat > "$fakebin/no-mistakes" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = --version ]; then
  printf '%s\\n' "\${FM_FAKE_NO_MISTAKES_VERSION:-$FM_TEST_NO_MISTAKES_FAKE_VERSION}"
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/no-mistakes"
}

# fm_test_fake_no_mistakes_init_doctor <fakebin>
# Secondmate-lifecycle stub: init/doctor touch marker files; other verbs exit 2.
# Does not answer --version (those suites never probe the floor).
fm_test_fake_no_mistakes_init_doctor() {
  local fakebin=$1
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
set -eu
case "${1:-}" in
  init) touch .no-mistakes-init ;;
  doctor) touch .no-mistakes-doctor ;;
  *) exit 2 ;;
esac
SH
  chmod +x "$fakebin/no-mistakes"
}

# --- fake gh / gh-axi -------------------------------------------------------

# fm_test_fake_gh <fakebin>
# Authenticates (`gh auth status` exits 0) and otherwise exits 0.
fm_test_fake_gh() {
  local fakebin=$1
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = auth ] && [ "${2:-}" = status ]; then
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/gh"
}

# fm_test_fake_gh_axi <fakebin>
# Answers --version with FM_FAKE_GH_AXI_VERSION or FM_TEST_GH_AXI_VERSION.
fm_test_fake_gh_axi() {
  local fakebin=$1
  fm_fake_version_tool "$fakebin" gh-axi FM_FAKE_GH_AXI_VERSION "$FM_TEST_GH_AXI_VERSION"
}

# --- fake tmux / ssh / sleep ------------------------------------------------

# fm_test_fake_tmux_spawn <fakebin>
# Spawn-world tmux: pane_current_path from FM_FAKE_PANE_PATH, session named
# firstmate, window ops succeed, send-keys succeed. When FM_FAKE_LAUNCH_LOG is
# set, each send-keys -l payload is appended one per line. When FM_FAKE_PANE_LOG
# is set, each TEXT-LINE payload (the pre-launch pane lines, which type and press
# Enter in one call) is appended there instead, one per line in send order. Optional
# FM_FAKE_DUPLICATE_WINDOW is printed from list-windows. A staged OpenCode 2
# launch simulates its busy-state plugin per FM_FAKE_OPENCODE_TURN (see below),
# and FM_FAKE_ENTER_LOG records each bare Enter key.
#
# The pane path defaults to empty when FM_FAKE_PANE_PATH is unset. Window
# cleanup and option operations are no-ops. Launch logging is env-gated, so
# suites that do not set FM_FAKE_LAUNCH_LOG keep a silent send-keys.
#
# FM_FAKE_TMUX_WINDOWS opts a suite into a real window registry, which is what
# lets a test see whether a window outlived the spawn that created it. With it
# set, new-window records "<session>:<name>" in that file and FAILS when the name
# is already registered - the behavior that makes an orphaned window block every
# retry of the same task id, since fm_backend_tmux_create_task refuses a
# duplicate name from list-windows first. list-windows then answers from the
# registry for the requested session, and kill-window removes exactly the target
# it was given. Without the variable every window op stays the historical no-op,
# so suites that do not opt in are unaffected. FM_FAKE_TMUX_KILL_LOG, also
# optional, appends each kill-window target one per line.
fm_test_fake_tmux_spawn() {
  local fakebin=$1
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
fake_tmux_flag_value() {  # <flag> <argv...>
  local flag=$1 prev= a
  shift
  for a in "$@"; do
    if [ "$prev" = "$flag" ]; then
      printf '%s' "$a"
      return 0
    fi
    prev=$a
  done
  return 1
}
# Simulate the OpenCode 2 worker's busy-state plugin reporting its turn start,
# using the exact apply command fm-spawn generated into the worktree plugin.
fake_opencode_plugin() {
  printf '%s\n' "${FM_FAKE_PANE_PATH:-}/.opencode/plugins/fm-busy-state.js"
}
fake_opencode_turn_starts() {
  local plugin bin state id gen
  plugin=$(fake_opencode_plugin)
  [ -f "$plugin" ] || return 0
  bin=$(sed -n 's/.*execFile("\([^"]*fm-busy-event\.sh\)".*/\1/p' "$plugin" | head -1)
  state=$(sed -n 's/.*"apply", "\([^"]*\)", "\([^"]*\)", state,.*/\1/p' "$plugin" | head -1)
  id=$(sed -n 's/.*"apply", "\([^"]*\)", "\([^"]*\)", state,.*/\2/p' "$plugin" | head -1)
  gen=$(sed -n 's/.*"--gen", "\([^"]*\)".*/\1/p' "$plugin" | head -1)
  [ -n "$bin" ] && [ -n "$gen" ] || return 0
  "$bin" apply "$state" "$id" busy --gen "$gen" --source opencode-plugin \
    --event session-execution-started >/dev/null 2>&1 || true
}
# FM_FAKE_OPENCODE_TURN picks what a launched OpenCode 2 worker does with its
# brief: auto (default) starts the turn on launch, enter waits for one Enter,
# never leaves it unsent. The pending-Enter marker sits beside the plugin.
# Each composer cursor read is counted beside the plugin; the composer reads
# unknown (no numeric cursor row) unless FM_FAKE_OPENCODE_COMPOSER_UNKNOWN_READS
# is set, in which case the reads past that count render a drawn composer that
# holds the brief while the pending-Enter marker exists.
fake_opencode_launched() {
  case "${FM_FAKE_OPENCODE_TURN:-auto}" in
    auto) fake_opencode_turn_starts ;;
    enter)
      : > "$(fake_opencode_plugin).fake-pending"
      : > "$(fake_opencode_plugin).fake-launching"
      ;;
  esac
}
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
esac
fake_opencode_composer_drawn() {
  local reads
  reads=$(cat "$(fake_opencode_plugin).fake-composer-reads" 2>/dev/null) || reads=0
  [ -n "${FM_FAKE_OPENCODE_COMPOSER_UNKNOWN_READS:-}" ] \
    && [ "$reads" -gt "$FM_FAKE_OPENCODE_COMPOSER_UNKNOWN_READS" ]
}
window_file="$(dirname "$0")/.spawn-window"
case "${1:-}" in
  display-message)
    case "$*" in
      *"#{cursor_y}"*)
        if [ -f "$(fake_opencode_plugin)" ]; then
          reads=$(cat "$(fake_opencode_plugin).fake-composer-reads" 2>/dev/null) || reads=0
          printf '%s\n' "$((reads + 1))" > "$(fake_opencode_plugin).fake-composer-reads"
          if fake_opencode_composer_drawn; then printf '1\n'; exit 0; fi
        fi
        ;;
    esac
    printf 'firstmate\n'
    exit 0
    ;;
  capture-pane)
    if ! fake_opencode_composer_drawn; then
      :
    elif [ -f "$(fake_opencode_plugin).fake-pending" ]; then
      printf '╭──────────────╮\n│ prefilled    │\n╰──────────────╯\n'
    else
      printf '╭────╮\n│    │\n╰────╯\n'
    fi
    exit 0
    ;;
  list-windows)
    if [ -n "${FM_FAKE_TMUX_WINDOWS:-}" ]; then
      ses=$(fake_tmux_flag_value -t "$@") || ses=
      ses=${ses%%:*}
      # tmux's exact-match session form is "=<session>".
      ses=${ses#=}
      [ -f "$FM_FAKE_TMUX_WINDOWS" ] || exit 0
      while IFS= read -r entry; do
        case "$entry" in
          "$ses":*) printf '%s\n' "${entry#*:}" ;;
        esac
      done < "$FM_FAKE_TMUX_WINDOWS"
      exit 0
    fi
    if [ -n "${FM_FAKE_DUPLICATE_WINDOW:-}" ]; then
      printf '%s\n' "$FM_FAKE_DUPLICATE_WINDOW"
    fi
    [ ! -s "$window_file" ] || cat "$window_file"
    exit 0
    ;;
  new-window)
    if [ -n "${FM_FAKE_TMUX_WINDOWS:-}" ]; then
      ses=$(fake_tmux_flag_value -t "$@") || ses=
      ses=${ses%%:*}
      # tmux's exact-match session form is "=<session>".
      ses=${ses#=}
      name=$(fake_tmux_flag_value -n "$@") || name=
      if [ -f "$FM_FAKE_TMUX_WINDOWS" ] && grep -qxF "$ses:$name" "$FM_FAKE_TMUX_WINDOWS"; then
        printf 'create window failed: index in use\n' >&2
        exit 1
      fi
      printf '%s\n' "$ses:$name" >> "$FM_FAKE_TMUX_WINDOWS"
      printf '@%s\n' "$(grep -c '' "$FM_FAKE_TMUX_WINDOWS")"
      exit 0
    fi
    name=
    previous=
    for arg in "$@"; do
      [ "$previous" = -n ] && name=$arg
      previous=$arg
    done
    printf '%s\n' "$name" > "$window_file"
    exit 0
    ;;
  kill-window)
    target=$(fake_tmux_flag_value -t "$@") || target=
    if [ -n "${FM_FAKE_TMUX_KILL_LOG:-}" ]; then
      printf '%s\n' "$target" >> "$FM_FAKE_TMUX_KILL_LOG"
    fi
    if [ -n "${FM_FAKE_TMUX_WINDOWS:-}" ] && [ -f "$FM_FAKE_TMUX_WINDOWS" ]; then
      # tmux's exact-match target form is "=<session>:=<window>".
      target=${target//=/}
      grep -vxF "$target" "$FM_FAKE_TMUX_WINDOWS" > "$FM_FAKE_TMUX_WINDOWS.next" || :
      mv "$FM_FAKE_TMUX_WINDOWS.next" "$FM_FAKE_TMUX_WINDOWS"
    fi
    : > "$window_file"
    exit 0
    ;;
  has-session|new-session|set-window-option) exit 0 ;;
  send-keys)
    # The pre-launch pane lines ride the text-line form, one call that types
    # the text and then presses Enter
    # (`send-keys -t <target> -l [--] <text> \; send-keys -t <target> Enter`),
    # told apart from a launch literal by its standalone `;`. A suite that
    # asserts on what the pane shell received opts in with its own log, which
    # records only the payload, one per line, in send order.
    prev=
    for a in "$@"; do
      if [ "$a" = ';' ]; then
        if [ -n "${FM_FAKE_PANE_LOG:-}" ]; then
          prev=
          for a in "$@"; do
            case "$prev" in
              -l) [ "$a" = -- ] || { printf '%s\n' "$a" >> "$FM_FAKE_PANE_LOG"; break; } ;;
              --) printf '%s\n' "$a" >> "$FM_FAKE_PANE_LOG"; break ;;
            esac
            prev=$a
          done
        fi
        exit 0
      fi
    done
    for a in "$@"; do
      if [ "$prev" = "-l" ]; then
        case "$a" in
          ". '"*"'")
            staged=${a#". '"}
            staged=${staged%"'"}
            if [ -f "$staged" ] && grep -q -- 'opencode.* --standalone --prompt' "$staged"; then
              fake_opencode_launched
            fi
            ;;
        esac
      fi
      prev=$a
    done
    if [ "$#" -eq 4 ] && [ "$4" = Enter ]; then
      [ -z "${FM_FAKE_ENTER_LOG:-}" ] || printf 'enter\n' >> "$FM_FAKE_ENTER_LOG"
      # The first Enter runs the staged launch line; only a later one reaches
      # the OpenCode composer.
      if [ -f "$(fake_opencode_plugin).fake-launching" ]; then
        rm -f "$(fake_opencode_plugin).fake-launching"
      elif [ -f "$(fake_opencode_plugin).fake-pending" ]; then
        rm -f "$(fake_opencode_plugin).fake-pending"
        fake_opencode_turn_starts
      fi
    fi
    if [ -n "${FM_FAKE_LAUNCH_LOG:-}" ]; then
      prev=
      for a in "$@"; do
        if [ "$prev" = "-l" ]; then
          # A spawn types a short line sourcing its staged launch file; log
          # the staged command itself so suites assert what the pane runs.
          # Direct literals past the terminal line buffer are truncated, so a
          # long launch only survives when it arrived through that short source.
          case "$a" in
            ". '"*"'")
              staged=${a#". '"}
              staged=${staged%"'"}
              if [ -f "$staged" ]; then
                a=$(cat "$staged")
              elif [ "${#a}" -gt 1024 ]; then
                a=${a:0:1024}
              fi
              ;;
            *)
              if [ "${#a}" -gt 1024 ]; then
                a=${a:0:1024}
              fi
              ;;
          esac
          printf '%s\n' "$a" >> "$FM_FAKE_LAUNCH_LOG"
        fi
        prev=$a
      done
    fi
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
}

# fm_test_fake_tmux_send <fakebin>
# Send-world tmux: logs send-keys -l payloads to FM_SEND_LOG, reports a numeric
# cursor_y, and renders an empty bordered composer so the submit path reads
# empty. Env knobs:
#   FM_FAKE_TMUX_SEND_FAIL=1  send-keys exits 1
#   FM_FAKE_TMUX_COMPOSER=pending  capture-pane shows leftover composer text
fm_test_fake_tmux_send() {
  local fakebin=$1
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  send-keys)
    [ "${FM_FAKE_TMUX_SEND_FAIL:-0}" = 1 ] && exit 1
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    if [ "$literal" = 1 ]; then
      printf '%s' "${1:-}" >> "${FM_SEND_LOG:-/dev/null}"
    fi
    exit 0
    ;;
  display-message)
    for a in "$@"; do
      case "$a" in *cursor_y*) printf '1\n'; exit 0 ;; esac
    done
    printf 'fakepane\n'
    exit 0
    ;;
  capture-pane)
    if [ "${FM_FAKE_TMUX_COMPOSER:-}" = pending ]; then
      printf '╭──────────────╮\n│ leftover txt │\n╰──────────────╯\n'
    else
      printf '╭────╮\n│    │\n╰────╯\n'
    fi
    exit 0
    ;;
  list-windows) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
}

# fm_test_fake_ssh <fakebin> [name]
# Records argv to FM_SSH_LOG, consumes stdin, exits FM_FAKE_SSH_RC (default 0).
# Default name is fake-ssh so tests can point FM_SSH_BIN at it without
# shadowing a real ssh on PATH.
fm_test_fake_ssh() {
  local fakebin=$1 name=${2:-fake-ssh}
  cat > "$fakebin/$name" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf '%s\n' "$*" >> "${FM_SSH_LOG:-/dev/null}"
exit "${FM_FAKE_SSH_RC:-0}"
SH
  chmod +x "$fakebin/$name"
}

# fm_test_fake_linux_user_manager <fakebin>
# A Linux host's user manager as bin/fm-linux-slice-lib.sh sees it: `uname -s`
# prints Linux, `loginctl show-user` prints FM_FAKE_LINGER (default yes),
# `systemctl --user` exits FM_FAKE_USER_MANAGER_RC (default 0), and
# `systemd-run` appends its argv and its own pid to FM_SYSTEMD_RUN_LOG, then
# execs the command after its options in place, as a real `--scope` run does.
fm_test_fake_linux_user_manager() {
  local fakebin=$1
  cat > "$fakebin/uname" <<'SH'
#!/usr/bin/env bash
printf 'Linux\n'
SH
  cat > "$fakebin/loginctl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${FM_FAKE_LINGER-yes}"
SH
  cat > "$fakebin/systemctl" <<'SH'
#!/usr/bin/env bash
exit "${FM_FAKE_USER_MANAGER_RC:-0}"
SH
  cat > "$fakebin/systemd-run" <<'SH'
#!/usr/bin/env bash
printf 'pid=%s argv=%s\n' "$$" "$*" >> "${FM_SYSTEMD_RUN_LOG:-/dev/null}"
while [ "$#" -gt 0 ]; do
  case "$1" in -*) shift ;; *) break ;; esac
done
exec "$@"
SH
  chmod +x "$fakebin/uname" "$fakebin/loginctl" "$fakebin/systemctl" "$fakebin/systemd-run"
}

# fm_test_fake_sleep_noop <fakebin>
fm_test_fake_sleep_noop() {
  local fakebin=$1
  cat > "$fakebin/sleep" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/sleep"
}

# fm_test_fake_sleep_log <fakebin>
# Records each requested duration to FM_SLEEP_LOG instead of sleeping.
fm_test_fake_sleep_log() {
  local fakebin=$1
  cat > "$fakebin/sleep" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${1:-}" >> "${FM_SLEEP_LOG:-/dev/null}"
exit 0
SH
  chmod +x "$fakebin/sleep"
}

# --- spawn-world ------------------------------------------------------------

# fm_test_spawn_home <home> [harness]
# Minimal firstmate home layout plus watcher-liveness beat. Optional harness
# pin is written to config/crew-harness.
fm_test_spawn_home() {
  local home=$1 harness=${2-}
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config"
  touch "$home/state/.last-watcher-beat"
  if [ -n "$harness" ]; then
    printf '%s\n' "$harness" > "$home/config/crew-harness"
  fi
}

# fm_test_spawn_brief <home> <id> [captain-intent]
fm_test_spawn_brief() {
  local home=$1 id=$2 intent=${3:-brief for $2}
  mkdir -p "$home/data/$id"
  cat > "$home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
$intent

## Firstmate spec
Exercise the spawn behavior under test.
EOF
}

# fm_test_make_spawn_fakebin <dir> [extra-exit0-tool...]
# Creates <dir>/fakebin with the spawn tmux stub, a no-op treehouse, and any
# extra exit-0 tools. Echoes the fakebin path.
fm_test_make_spawn_fakebin() {
  local dir=$1 fakebin
  shift
  fakebin=$(fm_fakebin "$dir")
  fm_test_fake_tmux_spawn "$fakebin"
  fm_fake_exit0 "$fakebin" treehouse "$@"
  printf '%s\n' "$fakebin"
}

# Drop-in name used by the spawn suites. Extra args are additional exit-0 tools
# (gh, gh-axi, pi, ...).
make_spawn_fakebin() {
  fm_test_make_spawn_fakebin "$@"
}

# fm_test_run_spawn <home> <pane-path> <fakebin> [fm-spawn args...]
# Common spawn env. Extra variables in the caller (GROK_HOME, FM_FAKE_LAUNCH_LOG,
# CLAUDE_CONFIG_DIR, ...) are inherited. Does not add --mode/--yolo; ship tests
# that need a delivery contract pass those flags themselves.
fm_test_run_spawn() {
  local home=$1 pane=$2 fakebin=$3
  shift 3
  # A claude spawn pre-registers workspace trust in the launching user's own
  # store (bin/fm-claude-trust.sh), so every spawn here runs against a throwaway
  # HOME; without it the suite would write the developer's real ~/.claude.json.
  # CLAUDE_CONFIG_DIR must be pinned too, and pinned EMPTY: the script resolves
  # the store as ${CLAUDE_CONFIG_DIR:-${HOME:-}}, so a value inherited from the
  # developer's shell would beat the throwaway HOME and the sandbox would not
  # hold, while an empty value falls through to it. Empty rather than a path
  # because bin/fm-spawn.sh prefixes the launch only when the value is non-empty,
  # so every launch-shape assertion in the suite keeps reading the same command.
  # A test that needs the set case opts in through FM_TEST_CLAUDE_CONFIG_DIR.
  local spawn_home=$home/user-home
  mkdir -p "$spawn_home"
  FM_ROOT_OVERRIDE='' FM_HOME="$home" HOME="$spawn_home" \
    CLAUDE_CONFIG_DIR="${FM_TEST_CLAUDE_CONFIG_DIR:-}" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_CONFIG_OVERRIDE="$home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$pane" TMUX="${TMUX:-fake,1,0}" \
    PATH="$fakebin:$PATH" \
    "$ROOT/bin/fm-spawn.sh" "$@" 2>&1
}

# --- send-world stubs -------------------------------------------------------

# make_stubs <dir>
# Send-world fakebin: send tmux + no-op sleep. Echoes the fakebin path.
# Suites that need recording sleep, herdr, or ssh add those on top of this
# fakebin (or replace sleep via fm_test_fake_sleep_log).
make_stubs() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  fm_test_fake_tmux_send "$fakebin"
  fm_test_fake_sleep_noop "$fakebin"
  printf '%s\n' "$fakebin"
}

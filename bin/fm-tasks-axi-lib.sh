# shellcheck shell=bash
# Shared tasks-axi backend selection and compatibility probe for bootstrap,
# teardown, and secondmate backlog handoff.
# Usage: . bin/fm-tasks-axi-lib.sh
#
# Compatible means tasks-axi --version reports FM_TASKS_AXI_MIN or newer,
# `tasks-axi update --help` exposes --archive-body for recoverable note rewrites,
# and `tasks-axi mv --help` exposes [<id>...] for atomic multi-ID moves required
# by secondmate handoffs.
# FM_TASKS_AXI_MIN follows the axi-family floor policy owned beside the floor
# constants in bin/fm-bootstrap.sh.
# The feature probes are a separate concern and stay as defense in depth for
# stripped or forked builds that advertise a current version without those flags.
# `config/backlog-backend=manual` opts out of tasks-axi for routine firstmate
# backlog mutations, but validated secondmate handoffs always use `tasks-axi mv`.
# Absent or any other value keeps the default tasks-axi backend path, falling
# back to manual mutation when the tool is not compatible.
# fm_tasks_axi_backend_resolve owns backend precedence: TASKS_AXI_BACKEND when
# set, then the working root's local, gitignored config/tasks-axi-backend, then
# a backend in the working root's .tasks.toml, then one in
# $HOME/.tasks-axi/config.toml, then markdown. Lower-priority sources are read
# only when no earlier source supplies a backend; absent files keep that fallback.
# A detected unreadable or nonregular configuration file, including a dangling
# symlink, returns 2 with a path diagnostic on stderr and no backend on stdout.
# fm_tasks_axi_backend delegates to that resolver and preserves its status;
# callers must check it before selecting backend-specific flags or exemptions.
#
# This file is the single owner of FM_TASKS_AXI_MIN. bin/fm-bootstrap.sh turns a
# failing check into the operator-facing OUTDATED diagnostic, whose requirement
# text renders the check reason below.
#
# FM_TASKS_AXI_PACKAGE is the one install source for tasks-axi (fork patch,
# docs/fork-decisions/2026-12-10-tasks-axi-fleet-tasks-fork.md): the packed
# release of the arjmad/tasks-axi fork, which adds `--backend fleet-tasks`.
# It is a release tarball because npm cannot install the fork from git under
# firstmate's npm prefix. fm_tasks_axi_has_backend <name> reports whether the
# installed build lists that backend among the `--backend <a|b>` choices in its
# top-level help, and fm_tasks_axi_has_command <name> whether its help lists
# that command among its `(none)=...` commands,
# fm_tasks_axi_done_has_words_file whether `done --help` lists --words-file,
# and fm_tasks_axi_has_home_scope whether `show --help` lists --any-home.
# bin/fm-bootstrap.sh requires fleet-tasks, the backend this source supplies,
# the `answer` command that relays a captain's words on it, the
# `done`/`unhold --words-file` that relays his words on an idea's skip, drop or
# build (bin/fm-noticed.sh answer), the `renew` command that keeps a claim's
# lease from lapsing (bin/fm-ft-lease-renew.sh), the home scope that keeps
# each firstmate home to its own rows in the shared store
# (bin/fm-backlog-transition-lib.sh fm_backlog_fleet_tasks_client), and the
# `evidence-close` command that closes a captain call on recorded evidence
# (bin/fm-captain-hold.sh fleet_tasks_evidence_close), only for a
# home that resolves fleet-tasks, so it never changes the compatibility
# verdict above. v10 (0.2.7) speaks Fleet Tasks' 11 v2 lanes and is the floor:
# an older build reads `needs_you`, `ideas` and `running` rows as ready work,
# so every fleet-tasks call refuses one too (fm_tasks_axi_at_floor, through
# bin/fm-backlog-transition-lib.sh fm_backlog_fleet_tasks_scoped).
# The fleet-tasks-v1 to -v9 releases all say 0.2.6, so the floor refuses them
# all and cannot tell them apart; only v2 and later have `answer`,
# only v3 and later have --words-file on `done`, only v4 and later have
# `renew`, and only v6 and later scope a home (their `show --help` lists
# --any-home, the one read past it; an older build ignores
# TASKS_AXI_FLEET_TASKS_HOME and reads and writes every home's rows), and only
# v7 and later have `evidence-close`. Probe those commands and flags.
# v8 files scoped blockers with the task and keeps a transfer receipt.
# v9 keeps the noticed queue's intake hold in the store's triage lane, in one
# edit that needs a server accepting `expected_lane` (apps PR 156). The help of
# v8 and v9 is identical to v7, so verify the installed release by checksum. Only v5 and later
# bring a deferred captain call back before its date (an undated `hold --kind
# captain`); it shows no help-text marker, so nothing probes it: an older build
# refuses that hold, and bin/fm-captain-hold.sh fails without changing the call.
#
# COMPATIBILITY VERDICT REUSE. fm_tasks_axi_compatible costs three tasks-axi
# subprocesses, and one session start needs the same verdict twice: once in
# bin/fm-session-start.sh's backlog listing and once in the bin/fm-bootstrap.sh
# child it runs. Two reuse layers collapse that to a single probe:
#   - Within a process the first probe's answer is memoised, together with the
#     reason it reached.
#   - Across ONE process hop, a parent that already holds the verdict passes it
#     in FM_TASKS_AXI_COMPATIBLE=0|1 and its reason in FM_TASKS_AXI_CHECK_REASON.
#     Sourcing this file CONSUMES both variables (they are unset from the
#     environment and kept only as private shell variables), so they reach the
#     child that needs them and never leak onward into a spawned agent's
#     environment, where they could outlive a tasks-axi upgrade. Any verdict
#     other than exactly 0 or 1, and any reason outside the vocabulary below, is
#     ignored and the probe runs normally.
#
# CHECK REASON. A verdict alone cannot render the OUTDATED requirement text: a
# build below the floor is answered by the version, while a build at or above it
# is answered by the capability probe it fails. fm_tasks_axi_compatible_probe
# records the reason while it runs those probes, so fm_tasks_axi_missing_capabilities
# reuses its results instead of paying for the same `--help` probes a second
# time - in the same process or across the hop above. Both capability probes
# always run, so the reason names every one the build lacks rather than the first
# a short-circuit reached. The vocabulary is closed: compatible, version,
# update-archive-body, mv-multi-id, and update-archive-body,mv-multi-id.
#
# Both layers are bounded by process lifetime, so a tasks-axi install or upgrade
# is picked up by the next process rather than being cached to disk.

FM_TASKS_AXI_MIN=0.2.7
# shellcheck disable=SC2034  # read by bin/fm-bootstrap.sh, which sources this file
FM_TASKS_AXI_PACKAGE=https://github.com/arjmad/tasks-axi/releases/download/fleet-tasks-v10/tasks-axi-0.2.7.tgz

FM_TASKS_AXI_COMPATIBLE_MEMO=${FM_TASKS_AXI_COMPATIBLE:-}
unset FM_TASKS_AXI_COMPATIBLE
case "$FM_TASKS_AXI_COMPATIBLE_MEMO" in
  0|1) ;;
  *) FM_TASKS_AXI_COMPATIBLE_MEMO= ;;
esac

FM_TASKS_AXI_CHECK_REASON_MEMO=${FM_TASKS_AXI_CHECK_REASON:-}
unset FM_TASKS_AXI_CHECK_REASON
case "$FM_TASKS_AXI_CHECK_REASON_MEMO" in
  compatible|version|update-archive-body|mv-multi-id|update-archive-body,mv-multi-id) ;;
  *) FM_TASKS_AXI_CHECK_REASON_MEMO= ;;
esac

# One tasks-axi probe, bounded to 10 seconds where the caller sourced
# bin/fm-timeout-lib.sh (bin/fm-backlog-transition-lib.sh does), since a
# fleet-tasks call probes before its own bounded read and may hold a lock. The
# bound's own status, 124, reaches the caller. The bounded child may be a bash
# whose startup file resets PATH (stdin on a socket), so it gets no stdin and
# the build this shell resolves, by path.
fm_tasks_axi_probe() {  # <tasks-axi args...>
  local axi
  if declare -F fm_run_timed >/dev/null && axi=$(type -P tasks-axi); then
    fm_run_timed 10 "$axi" "$@" </dev/null
  else
    tasks-axi "$@"
  fi
}

fm_tasks_axi_version_parts() {
  local output
  command -v tasks-axi >/dev/null 2>&1 || return 1
  output=$(fm_tasks_axi_probe --version 2>/dev/null) || return $?
  printf '%s\n' "$output" |
    sed -n 's/.*\([0-9][0-9]*\)\.\([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1 \2 \3/p' |
    head -1
}

fm_tasks_axi_compatible() {
  case "$FM_TASKS_AXI_COMPATIBLE_MEMO" in
    1) return 0 ;;
    0) return 1 ;;
  esac
  if fm_tasks_axi_compatible_probe; then
    FM_TASKS_AXI_COMPATIBLE_MEMO=1
    return 0
  fi
  FM_TASKS_AXI_COMPATIBLE_MEMO=0
  return 1
}

# Whether the installed build's version is FM_TASKS_AXI_MIN or newer; 124 when
# the version probe hit its bound.
fm_tasks_axi_at_floor() {
  local parts major minor patch extra
  local min_major min_minor min_patch min_extra
  parts=$(fm_tasks_axi_version_parts) || return $?
  [ -n "$parts" ] || return 1
  IFS=' ' read -r major minor patch extra <<< "$parts"
  # An unparseable version is incompatible, never assumed current, so a
  # development or vendored build cannot pass a floor it was never checked against.
  [ -n "$major" ] && [ -n "$minor" ] && [ -n "$patch" ] && [ -z "$extra" ] || return 1
  IFS='.' read -r min_major min_minor min_patch min_extra <<< "$FM_TASKS_AXI_MIN"
  [ -n "$min_major" ] && [ -n "$min_minor" ] && [ -n "$min_patch" ] && [ -z "$min_extra" ] || return 1
  [ "$major" -gt "$min_major" ] ||
    { [ "$major" -eq "$min_major" ] && [ "$minor" -gt "$min_minor" ]; } ||
    { [ "$major" -eq "$min_major" ] && [ "$minor" -eq "$min_minor" ] && [ "$patch" -ge "$min_patch" ]; }
}

fm_tasks_axi_compatible_probe() {
  local missing
  # A failed floor check leaves the version reason behind, so a caller rendering
  # the requirement text never derives it a second time; the passing path below
  # replaces it with the capability result.
  FM_TASKS_AXI_CHECK_REASON_MEMO=version
  fm_tasks_axi_at_floor || return 1
  # Both probes run before either result decides the verdict, so the reason
  # names every missing capability rather than the first one reached.
  missing=
  fm_tasks_axi_update_has_archive_body || missing=update-archive-body
  fm_tasks_axi_mv_has_multi_id || missing="${missing:+$missing,}mv-multi-id"
  if [ -n "$missing" ]; then
    FM_TASKS_AXI_CHECK_REASON_MEMO=$missing
    return 1
  fi
  FM_TASKS_AXI_CHECK_REASON_MEMO=compatible
}

fm_tasks_axi_update_has_archive_body() {
  local output
  command -v tasks-axi >/dev/null 2>&1 || return 1
  output=$(tasks-axi update --help 2>&1) || return 1
  printf '%s\n' "$output" | grep -F -- '--archive-body' >/dev/null
}

fm_tasks_axi_has_backend() {  # <backend-name>
  local output choices
  command -v tasks-axi >/dev/null 2>&1 || return 1
  output=$(tasks-axi --help 2>&1) || return 1
  # The help advertises its backends as `--backend <a|b>`; any such
  # declaration (a usage line may only say `<name>`) must list it exactly.
  while IFS= read -r choices; do
    case "|$choices|" in
      *"|$1|"*) return 0 ;;
    esac
  done < <(printf '%s\n' "$output" | grep -o -- '--backend <[^>]*>' | sed 's/^--backend <//; s/>$//')
  return 1
}

fm_tasks_axi_has_command() {  # <command-name>
  local output name
  command -v tasks-axi >/dev/null 2>&1 || return 1
  output=$(tasks-axi --help 2>&1) || return 1
  # The help lists its commands on one `(none)=dashboard, add, ...` line; the
  # name must be one of them exactly.
  while IFS= read -r name; do
    [ "$name" = "$1" ] && return 0
  done < <(printf '%s\n' "$output" | sed -n 's/^[[:space:]]*(none)=//p' | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  return 1
}

fm_tasks_axi_done_has_words_file() {
  local output
  command -v tasks-axi >/dev/null 2>&1 || return 1
  output=$(tasks-axi "done" --help 2>&1) || return 1
  printf '%s\n' "$output" | grep -F -- '--words-file' >/dev/null
}

fm_tasks_axi_has_home_scope() {
  local output
  command -v tasks-axi >/dev/null 2>&1 || return 1
  output=$(fm_tasks_axi_probe show --help 2>&1) || return $?
  printf '%s\n' "$output" | grep -F -- '--any-home' >/dev/null
}

fm_tasks_axi_mv_has_multi_id() {
  local output
  command -v tasks-axi >/dev/null 2>&1 || return 1
  output=$(tasks-axi mv --help 2>&1) || return 1
  printf '%s\n' "$output" | grep -F -- '[<id>...]' >/dev/null
}

# The reason the compatibility probe reached its verdict: "compatible", "version"
# for an absent, unparseable, or below-floor build, or the capability probes the
# build fails. It reuses the probe's own results and runs the probe only when
# nothing has determined them yet, which is the case when a one-hop verdict
# arrives without its reason.
# The result is printed and left in the memo, so a caller inside a command
# substitution still reuses it within that subshell.
fm_tasks_axi_check_reason() {
  [ -n "$FM_TASKS_AXI_CHECK_REASON_MEMO" ] || fm_tasks_axi_compatible_probe >/dev/null 2>&1 || true
  printf '%s' "$FM_TASKS_AXI_CHECK_REASON_MEMO"
}

# The capabilities this build lacks, rendered with the labels the operator-facing
# requirement text uses and joined by " and ". Empty when the version explains
# the verdict by itself or every capability probe passed.
fm_tasks_axi_missing_capabilities() {
  local missing=
  fm_tasks_axi_check_reason >/dev/null
  case "$FM_TASKS_AXI_CHECK_REASON_MEMO" in
    *update-archive-body*) missing='update --archive-body' ;;
  esac
  case "$FM_TASKS_AXI_CHECK_REASON_MEMO" in
    *mv-multi-id*) missing="${missing:+$missing and }mv multi-ID" ;;
  esac
  printf '%s' "$missing"
}

fm_tasks_axi_backend_from_toml() {  # <toml-path>
  local toml=$1
  [ -f "$toml" ] || return 1
  LC_ALL=C awk '
    function trim(value) {
      sub(/^[[:space:]]+/, "", value)
      sub(/[[:space:]]+$/, "", value)
      return value
    }
    BEGIN { root=1; found=0; single=sprintf("%c", 39) }
    {
      line=$0
      sub(/[[:space:]]*#.*/, "", line)
      line=trim(line)
      if (line ~ /^\[[^]]+\]$/) {
        root=0
        next
      }
      if (root && line ~ /^backend[[:space:]]*=/) {
        sub(/^backend[[:space:]]*=[[:space:]]*/, "", line)
        line=trim(line)
        if ((substr(line, 1, 1) == "\"" && substr(line, length(line), 1) == "\"") ||
            (substr(line, 1, 1) == single && substr(line, length(line), 1) == single)) {
          print substr(line, 2, length(line) - 2)
          found=1
          exit
        }
      }
    }
    END { if (!found) exit 1 }
  ' "$toml"
}

# Section-aware extraction from a tasks-axi TOML file: only the named keys
# inside the named section, comments stripped. Prints "<key> <value>" lines.
fm_tasks_axi_toml_section_entries() {  # <toml-file> <section> <key-alternation>
  [ -f "$1" ] || return 0
  LC_ALL=C awk -v section="[$2]" -v keys="^($3)[[:space:]]*=" '
    function trim(v) { sub(/^[[:space:]]+/, "", v); sub(/[[:space:]]+$/, "", v); return v }
    BEGIN { insection = 0 }
    {
      line = $0
      sub(/[[:space:]]*#.*/, "", line)
      line = trim(line)
      if (line ~ /^\[[^]]+\]$/) { insection = (line == section); next }
      if (!insection) next
      if (line ~ keys) {
        key = line
        sub(/[[:space:]]*=.*/, "", key)
        sub(/^[^=]*=[[:space:]]*/, "", line)
        gsub(/^"|"$/, "", line); gsub(/^'\''|'\''$/, "", line)
        printf "%s %s\n", key, line
      }
    }
  ' "$1"
}

# The backend a home's own local, gitignored `config/tasks-axi-backend` names,
# beside its .tasks.toml at <root>/config/: `fleet-tasks` on one line, `#`
# comments and blank lines ignored. Only fleet-tasks, because only that choice
# is passed on to tasks-axi as TASKS_AXI_BACKEND; any other name would leave
# tasks-axi on the .tasks.toml adapter while firstmate addressed another. To go
# back, remove the file. Returns 1 when the file is absent or names nothing,
# and 2 with a path diagnostic on stderr when it cannot be read or names
# anything else.
fm_tasks_axi_home_backend() {  # <tasks-axi-working-directory>
  local file="$1/config/tasks-axi-backend" value
  [ -e "$file" ] || [ -L "$file" ] || return 1
  if { [ -d "${file%/*}" ] && [ ! -x "${file%/*}" ]; } || [ ! -f "$file" ] || [ ! -r "$file" ]; then
    printf 'tasks-axi backend configuration cannot be read at %s\n' "$file" >&2
    return 2
  fi
  value=$(sed 's/#.*//' "$file" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//') || {
    printf 'tasks-axi backend configuration cannot be read at %s\n' "$file" >&2
    return 2
  }
  [ -n "$value" ] || return 1
  case "$value" in
    fleet-tasks) ;;
    *)
      printf 'tasks-axi backend configuration at %s must name fleet-tasks, or be removed\n' "$file" >&2
      return 2
      ;;
  esac
  printf '%s\n' "$value"
}

# Resolve the active tasks-axi backend with the same precedence as tasks-axi,
# plus the home-local file above, which tasks-axi itself does not read: it
# ranks below TASKS_AXI_BACKEND and above the tracked .tasks.toml, so one home
# can leave the tracked markdown default while every other clone keeps it. A
# fleet-tasks call passes the choice on to tasks-axi as TASKS_AXI_BACKEND
# (bin/fm-backlog-transition-lib.sh fm_backlog_fleet_tasks_client).
fm_tasks_axi_backend_resolve() {  # <tasks-axi-working-directory>
  local root=$1 backend status
  if [ "${TASKS_AXI_BACKEND+x}" = x ]; then
    printf '%s\n' "$TASKS_AXI_BACKEND"
    return 0
  fi
  status=0
  backend=$(fm_tasks_axi_home_backend "$root") || status=$?
  if [ "$status" -eq 0 ]; then
    printf '%s\n' "$backend"
    return 0
  fi
  [ "$status" -eq 1 ] || return 2
  local config="$root/.tasks.toml"
  if { [ -d "${config%/*}" ] && [ ! -x "${config%/*}" ]; } ||
    { { [ -e "$config" ] || [ -L "$config" ]; } && { [ ! -f "$config" ] || [ ! -r "$config" ]; }; }; then
    printf 'tasks-axi backend configuration cannot be read at %s\n' "$config" >&2
    return 2
  fi
  if backend=$(fm_tasks_axi_backend_from_toml "$config"); then
    printf '%s\n' "$backend"
    return 0
  fi
  if [ -n "${HOME:-}" ]; then
    config="$HOME/.tasks-axi/config.toml"
    if { [ -d "${config%/*}" ] && [ ! -x "${config%/*}" ]; } ||
      { { [ -e "$config" ] || [ -L "$config" ]; } && { [ ! -f "$config" ] || [ ! -r "$config" ]; }; }; then
      printf 'tasks-axi backend configuration cannot be read at %s\n' "$config" >&2
      return 2
    fi
    if backend=$(fm_tasks_axi_backend_from_toml "$config"); then
      printf '%s\n' "$backend"
      return 0
    fi
  fi
  printf '%s\n' markdown
}

fm_tasks_axi_backend() {  # <tasks-axi-working-directory>
  fm_tasks_axi_backend_resolve "$1"
}

# Once the switch above selects fleet-tasks for a root, that home's markdown
# backlog (data/backlog.md) is the read-only copy left by the Fleet Tasks
# cutover: the rows live in Fleet Tasks, the reads bin/fm-tasks-axi.sh lists
# (the dashboard, list, show, view and ready) may still read the file, and every
# other command refuses it with fm_tasks_axi_markdown_frozen_reason. On the
# default markdown backend nothing is frozen.
fm_tasks_axi_markdown_frozen_reason() {  # <backlog-path>
  printf '%s is read-only: the tasks-axi backend switch (TASKS_AXI_BACKEND, then config/tasks-axi-backend, then the .tasks.toml backend, then ~/.tasks-axi/config.toml; bin/fm-tasks-axi-lib.sh fm_tasks_axi_backend_resolve) selects fleet-tasks, so its rows live in Fleet Tasks; write without --backend markdown\n' "$1"
}

fm_backlog_backend_value() {
  local config_dir=$1 backend_file value
  backend_file="$config_dir/backlog-backend"
  if [ -f "$backend_file" ]; then
    value=$(tr -d '[:space:]' < "$backend_file" 2>/dev/null || true)
    [ -n "$value" ] || value=tasks-axi
    printf '%s\n' "$value"
    return 0
  fi
  printf '%s\n' tasks-axi
}

fm_backlog_backend_manual() {
  local config_dir=$1
  [ "$(fm_backlog_backend_value "$config_dir")" = manual ]
}

fm_tasks_axi_backend_available() {
  local config_dir=$1
  fm_backlog_backend_manual "$config_dir" && return 1
  fm_tasks_axi_compatible
}

# fm_tasks_axi_retry_locked <command> [args...]: run one tasks-axi write and,
# while it fails with tasks-axi's own `code: LOCKED` (its backlog lock stayed
# busy past its 2.5 s wait), run it again, at most FM_TASKS_AXI_LOCK_ATTEMPTS
# times in all (default 4), so a write that meets another writer's lock waits
# its turn instead of failing. Only the last attempt's standard output is
# printed and its exit status kept; standard error passes through. Any other
# failure returns at once, because only LOCKED says nothing was written. With
# more than one writer on a backlog built for one (bin/fm-tasks-axi.sh owns the
# shared-writes contract), bin/fm-tasks-axi.sh and bin/fm-captain-hold.sh run
# their writes through this.
fm_tasks_axi_retry_locked() {
  local attempts=${FM_TASKS_AXI_LOCK_ATTEMPTS:-4} try=1 out status
  case "$attempts" in ''|0|*[!0-9]*) attempts=4 ;; esac
  while :; do
    status=0
    out=$("$@") || status=$?
    if [ "$status" -eq 0 ] || [ "$try" -ge "$attempts" ] \
      || ! printf '%s\n' "$out" | grep -qx 'code: LOCKED'; then
      [ -z "$out" ] || printf '%s\n' "$out"
      return "$status"
    fi
    try=$((try + 1))
    sleep 0.$((RANDOM % 5 + 1))
  done
}

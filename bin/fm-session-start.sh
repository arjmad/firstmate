#!/usr/bin/env bash
# fm-session-start.sh - one command for the whole session start.
#
# Collapses AGENTS.md sections 3 (bootstrap) and 5 (recovery) into ONE script
# producing ONE ordered digest, so a session starts in one or two turns
# instead of the six-plus separate reads the old docs required: run
# fm-bootstrap.sh, then separately read data/projects.md, data/secondmates.md,
# data/captain.md, data/captain-shared.md, data/learnings.md, then run
# fm-lock.sh, fm-wake-drain.sh, then read data/backlog.md, every state/*.meta,
# and every state/*.status.
# Every one of those reads is UNCONDITIONAL at every session start, so they
# belong in a script, not in N agent turns.
#
# COMPOSITION, NOT DUPLICATION: this script calls fm-lock.sh, fm-bootstrap.sh,
# fm-wake-drain.sh, and fm-startup-network.sh as real subprocesses and prints
# their real output. It never re-implements their logic; all
# sequencing/formatting logic added here stays local to this file. Those four
# scripts remain fully working
# standalone with unchanged default behavior - other flows (fm-bootstrap.sh
# install <tools> after consent, /updatefirstmate, the afk daemon, existing
# tests) still call them directly. The one seam this script needed -
# bootstrap running its detect-only diagnostics without its ten mutating
# sweeps - is an opt-in FM_BOOTSTRAP_DETECT_ONLY=1 flag on fm-bootstrap.sh
# itself (default unset/0 = unchanged behavior), not a fork.
#
# ORDERING, and why LOCK now runs before BOOTSTRAP (the old AGENTS.md order
# was bootstrap-then-lock):
#
#   1. lock          - acquire the per-home session lock FIRST, before any
#                       mutating step runs.
#   1b. home role    - the resolved firstmate-repository role line
#                      (bin/fm-role.sh report), purely local, no network.
#   2. bootstrap      - home-local stale Herdr projection cleanup and the
#                       retirement of polls a dead process-event runner left
#                       running (bin/fm-procevent.sh retire-orphans) run only
#                       when this session actually holds the lock. Detect-only
#                       diagnostics always run. Bootstrap's ten MUTATING sweeps
#                       (same-home backlog reconciliation, the state residue sweep,
#                       the data media retention prune, the state archive,
#                       secondmate convergence,
#                       secondmate liveness, pending remote handoff retry, X-mode
#                       artifact writes, the Lavish chrome patch, fleet sync)
#                       also run only when
#                       locked; the four network sweeps and the state residue
#                       sweep run in the deferred stage rather than this
#                       synchronous bootstrap section, as does contribution and
#                       PR health arming.
#   3. wake-drain     - presents durable wakes and advances recovery handling
#                       state, so it only runs when locked. The local bounded
#                       inactive-outcome startup scan runs in the deferred worker.
#                       First, on every harness, it seeds the
#                       outcome store's display tail copy when that is absent
#                       (bin/fm-branch-outcome.sh seed-tail).
#   4. supervision-instructions - the one emitted operating block for the
#                       detected primary harness. When the Claude runner set
#                       FM_SESSION_START_SUPERVISION_COPY and the lock is held,
#                       the block is saved there and only its short form prints
#                       (bin/fm-supervision-instructions.sh --pointer); a full
#                       start then forces its read (bin/fm-digest-read-check.sh).
#                       A re-emit does not, so its short form carries the
#                       BRANCH OUTCOMES rule and NEXT STEP names the copy only
#                       for the cases that short form lists.
#   5. read-once contract - the do-not-re-read contract covering every source
#                       represented by the two digests below.
#   6. fleet digest   - a compact data/backlog.md identity/metadata listing,
#                       every state/*.meta, a bounded state/*.status tail,
#                       the unread inbox notes (bin/fm-inbox.sh unread),
#                       quiet mode (state/.afk-contract and the
#                       state/.afk daemon flag), and a cheap per-task
#                       endpoint-liveness read, each bounded and crash-
#                       isolated so one task's read can never abort the
#                       digest: read-only, always runs. The per-task reads
#                       run serially, so with a wedged backend the stage's
#                       ceiling is tasks x the per-read bound
#                       (FM_SESSION_START_ENDPOINT_TIMEOUT, default 10s) and
#                       can itself reach the digest's runtime bound.
#   7. network checks - the result of the deferred network stage started back at
#                       step 1, harvested WITHOUT waiting for it.
#   8. context digest - data/projects.md, data/secondmates.md, data/captain.md,
#                       data/captain-shared.md, data/learnings.md: read-only,
#                       always safe, always runs. With config/pr-follow
#                       present, one line then points to the follow rules
#                       in docs/configuration.md.
#   9. closing reminder - prints the context-specific watcher next step; this
#                       script points back to the emitted harness supervision
#                       block and deliberately never arms the watcher itself.
#
# A --reemit shortens steps 5, 6 and 8 for a session that only lost its context
# (fork patch, docs/fork-decisions/2026-11-28-short-reemit-and-supervision-pointer.md):
# each task record becomes two lines (id, repo, kind, mode, PR, endpoint, then
# its newest status line), held rows other than live captain calls and the
# ready rows become totals with their list commands, orphan logs become a count
# with their ids, data/projects.md and data/secondmates.md become one line each,
# and the read-once contract names what was cut and how to read it.
#
# On a full start and a re-emit alike (fork patch,
# docs/fork-decisions/2026-11-29-reemit-short-form-and-folded-sections.md), a
# section with nothing to report - BOOTSTRAP silent, no unread inbox notes, AFK
# absent, no public commitments, NETWORK CHECKS silent - prints no heading and
# is named instead on one "Folded, nothing to report:" line at the end of the network-checks stage, and a live captain call
# whose backlog kind is idea prints as its id and title only.
#
# Those ten names are also the runtime-bound stage list below, so a truncated
# startup can name exactly which of them never ran - and the parent banners
# EVERY nonzero child exit, not only the bound: a child that dies or is killed
# mid-stage must never truncate the digest silently.
#
# NO NETWORK ON THE BLOCKING PATH. This digest runs on a session-open hook that
# blocks session initialization, so anything it waits for is time the captain
# waits before the first turn - and every external-network call it used to make
# was individually unbounded. One unreachable remote secondmate could burn the
# entire FM_SESSION_START_TIMEOUT and truncate the digest, so a slow network
# could cost the work queue itself.
# So no step between here and the last line below makes an external-network
# call. The five that did - `gh auth status`, secondmate liveness, secondmate
# convergence, pending remote handoff delivery, and the fleet-sync fetch - are
# started as one detached bounded worker right after the lock (step 1) and
# harvested at step 7 without ever blocking on it. The bounded inactive-outcome
# startup scan joins that worker because its local current-state reads can also
# be slow, and so does bootstrap's local housekeeping whose cost grows with the
# home's history (the state residue sweep and contribution arming), so a heavily
# loaded host still prints the digest inside its bound.
# bin/fm-startup-network.sh owns that stage and its safety argument;
# bin/fm-bootstrap.sh and bin/fm-inactive-reconcile.sh remain the owners of the
# work itself and still run it.
# The digest is therefore composed from bounded local reads and local
# subprocesses only, while slow network or inactive-state reconciliation delays
# a reported check rather than startup.
# What this deliberately trades: on a slow network the digest prints "IN
# PROGRESS" and names exactly which checks are not yet confirmed, instead of
# waiting for them. It never reports an unconfirmed check as passed.
#
# ORDERING, and why FLEET STATE now runs before CONTEXT: this digest is
# delivered through a harness that truncates an oversized payload from the TAIL,
# and it has really been truncated in practice - a 70KB digest arrived as lines
# 1-435 of 578, cutting off eight lines before the live-task inventory. What a
# truncated tail drops must therefore be the CHEAPEST thing to lose. Curated
# memory is stable session to session, is already governed by a captain-set
# budget (config/startup-memory-budget), and is recoverable with one targeted
# read; live fleet identity - which tasks exist, their windows, worktrees,
# backends, and endpoint liveness - changes every session and is exactly what
# recovery depends on. So fleet state goes first and the memory files absorb the
# truncation. The read-once contract moves ahead of both for the same reason: a
# contract that only arrives after the payload it governs is the first thing a
# truncated digest loses, and it carries the truncation caveat that keeps it
# honest when a stage below it never ran.
# The LOCK/BOOTSTRAP/WAKE-QUEUE safety preamble keeps its order: it establishes
# mutation authority and this turn's work queue before anything else is read.
#
# On a Pi primary, the supervision-block step also checks whether Pi's two
# tracked primary extensions are loaded and prints a PI_WATCH_EXTENSION
# reminder line when one is missing.
#
# Why lock first: the old documented order (bootstrap, THEN lock) let a
# SECOND concurrent session run bootstrap's mutating sweeps - converging
# secondmate homes, retrying pending handoff outboxes and receiver wakes, writing
# X-mode artifacts, and fetching or fast-forwarding every project clone - before
# ever discovering another session already holds the lock. Two sessions racing
# those sweeps is exactly the hazard the lock exists to prevent, so locking first closes the
# hole outright: only the session that actually wins the lock ever touches
# shared mutable state.
#
# The tradeoff this ordering accepts: a refused (read-only) session must not
# go dark. So on refusal, bootstrap still runs (in FM_BOOTSTRAP_DETECT_ONLY=1
# mode) for its local read-only detect lines - missing tools, the worktree-tangle
# check, the harness override, crew-dispatch validation, tasks-axi and quota-axi
# tool checks, and tasks-axi availability - none of which mutate shared state
# and all of which are safe to compute without verified lock ownership.
# It deliberately skips the network-only GitHub-auth probe because a read-only
# session has no dispatch, spawn, steer, or merge action for that verdict to gate.
# Only projection cleanup, the eight bootstrap mutating sweeps, and wake-queue
# presentation are skipped.
# The context and fleet-state digests
# below are always read-only, so they run unconditionally in both modes.
#
# BACKLOG DIGEST: the startup listing is a RECOVERY input, not a reporting
# surface, so it carries what this turn can act on and nothing else.
#   - `done` rows are never listed. Retained completion history belongs to the
#     reporting surfaces (bin/fm-bearings-snapshot.sh, /ahoy), and at startup it
#     is pure weight - 10 done rows cost 3.3KB in an observed main-home digest.
#   - Every in-flight and blocked row is listed IN FULL, with its
#     hold_kind/hold_reason and blocked_by. Those are the rows AGENTS.md
#     sections 7 and 10 make actionable at startup, so they are never bounded
#     away.
#   - A held row is listed in full only when the helm can act on it now: a
#     live captain call, or a row due or back within NEAR_DAYS (fork patch,
#     print_held_counted). Every other held row is counted in one line per
#     group naming the command that lists them all, and a held row the
#     in-flight or blocked group already lists is not printed twice.
#   - The ready (dispatchable-now) group is counted, not listed: one line per
#     kind split by repo, naming the command that lists every row (fork patch,
#     docs/fork-decisions/2026-11-27-ready-rows-counted.md). A row due within
#     NEAR_DAYS, or back from a dated hold that lapsed
#     (docs/fork-decisions/2026-12-01-lapsed-holds-and-similar-rows.md), is
#     always listed with its id, kind, repo, due date and back-on date, and
#     FM_SESSION_START_QUEUED_LIMIT (default 0) lists that many more. Anything
#     it omits is disclosed with an exact remainder count, so a deep queue
#     costs a counter rather than kilobytes.
#     (This replaces FM_SESSION_START_BACKLOG_LIMIT, which bounded the whole
#     listing indiscriminately and so could drop a held or blocked row.)
# When compatible tasks-axi is selected and available, the shared tasks-axi
# backend probe remains the compatibility owner and this script asks
# `tasks-axi list` for the compact identity fields plus blocked_by, hold_kind,
# and hold_reason, never body. The groups are the tool's own filters
# (`--state in_flight`, `--state held`, `--state queued --blocked`, and
# `tasks-axi ready`), so this script never reimplements task state; the groups
# can overlap, because an in-flight item that is also held appears under both.
# When manual mode is selected, or tasks-axi is unavailable or incompatible,
# this script prints only backlog section headings and item title lines, so
# title-line hold and blocked-by metadata remain visible while indented bodies
# stay out of the startup digest; that fallback keeps every held and blocked
# title line, recognized from the title line's own hold/blocked-by markers.
# Full bodies are targeted follow-up only: `bin/fm-tasks-axi.sh show <id> --full` when
# compatible tasks-axi is available, or `data/backlog.md` when the file body is
# truly needed.
#
# STATUS TAILS: FM_SESSION_START_STATUS_TAIL (default 3) bounds how many lines
# each task's tail prints, an orphan log (no task record) prints only its
# newest line, and bin/fm-line-cap-lib.sh bounds how long each line may be.
# The bounds are safe because the section names every full status log's path
# once, the wake drain's OPEN DECISIONS folds every still-open decision from
# whole logs, and AGENTS.md section 8 treats a status line as a wake EVENT
# rather than current state - bin/fm-crew-state.sh owns current state.
#
# RUNTIME BOUND: the digest is now executed through a native session-open
# adapter (see bin/fm-sessionstart-run.sh), which blocks either hook-driven
# session initialization or Pi's first provider preflight while it runs, so an
# unbounded digest is no longer merely slow - it can strand a whole session or
# first turn behind one hung subprocess. Every remaining step is local, but
# local is not the same as bounded: tool version probes and the backlog
# listing are unbounded subprocesses, while each per-task endpoint read runs
# in its own crash-isolated child under FM_SESSION_START_ENDPOINT_TIMEOUT
# (default 10s). So the whole digest still runs as ONE bounded child of this
# script (FM_SESSION_START_TIMEOUT, default 120s). The deferred network stage
# deliberately sits OUTSIDE that bound,
# in its own process group under its own aggregate deadline, so a truncated
# digest neither waits for it nor orphans it unbounded. The
# child writes the digest straight to this script's stdout, so everything it
# emitted before the child stopped is already delivered; the parent then prints
# a loud STARTUP TRUNCATED banner on ANY nonzero child exit - the runtime bound
# or an unexpected child death, named with its exit status - naming the stage
# that did not finish and the sections that were therefore never emitted, and
# still exits 0. The child
# records its progress in FM_SESSION_START_STAGE_FILE, which is also the flag
# that tells a child it is the child - the parent never recurses.
# Hosts without timeout, gtimeout, or perl use the shared pure-Bash watchdog, so
# the digest never runs without the same hard bound and process-group cleanup.
#
# Usage: fm-session-start.sh [--reemit] [--source <source>]
#   Prints the full ordered digest to stdout and always exits 0: this is a
#   reporting command, not a gate. A lock refusal is reported as a loud
#   banner inline, never a silent failure or a non-zero exit that would make
#   an agent skip the rest of the digest.
#
#   --reemit  This process ALREADY took the helm at its own startup and has
#             only lost its context (a /clear or a compaction). Skip the
#             mutating sweeps that startup already reconciled - the stale Herdr
#             projection cleanup and bootstrap's ten mutating sweeps (fleet
#             sync, same-home backlog reconciliation, the state residue sweep,
#             the data media retention prune, the state archive,
#             secondmate convergence and liveness, pending remote handoff retry,
#             X-mode artifact writes, the Lavish chrome patch) - and
#             re-emit the rest. Wake-queue presentation is NOT skipped: queued
#             records are this turn's work queue, they arrived after startup,
#             and a session that owns the lock is exactly the session that must
#             handle and acknowledge them. Lock acquisition still runs, because
#             ownership must be re-verified rather than assumed: fm-lock.sh
#             already treats a lock owned through shared ancestry or a trusted
#             same-session Claude id as its own, so the re-emit proceeds, while
#             a lock another live session took meanwhile still produces the
#             ordinary read-only path. A re-emit prints the shortened digest
#             described above, opened by a short RE-EMIT CUE; a startup opens
#             with a READ CUE. So a harness that spills a large
#             output and shows only its head still tells the model to read the
#             saved full output.
#
#   --source  The native session-open source, supplied only by
#             fm-sessionstart-run.sh. A genuine `startup` that owns the active
#             session lock records AGENTS.md's SHA-256 baseline only after the
#             digest completion record is published, keyed to that lock's
#             harness pid. No resume, clear, reset, compact, or other rebuild
#             creates or replaces it. Pi and pi-signed compaction are the only
#             supported stale-cache rebuild pair: a missing baseline, a baseline
#             for another harness pid, or a changed hash causes the complete
#             current AGENTS.md to print before the bulky digest. The baseline
#             remains immutable so every later drifted compaction refreshes
#             again, while an equal baseline emits no instruction refresh.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
COMPLETION_FILE="$STATE/.session-start-complete"
AGENTS_BASELINE_FILE="$STATE/.session-start-agents-baseline"

REEMIT=0
SESSION_SOURCE=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --reemit)
      REEMIT=1
      shift
      ;;
    --source)
      SESSION_SOURCE=${2:-}
      if [ "$#" -ge 2 ]; then shift 2; else shift; fi
      ;;
    --source=*)
      SESSION_SOURCE=${1#--source=}
      shift
      ;;
    -h|--help)
      sed -n '2,/^set -u$/p' "$SCRIPT_DIR/fm-session-start.sh" | sed 's/^# \{0,1\}//; $d'
      exit 0
      ;;
    *)
      printf 'fm-session-start: unknown argument: %s\n' "$1" >&2
      printf 'usage: fm-session-start.sh [--reemit] [--source <source>]\n' >&2
      exit 2
      ;;
  esac
done

# --- 0. runtime bound ---------------------------------------------------------
# The ordered stage list is the contract behind the truncation banner: the child
# names the stage it is entering, and the parent reports every stage at or after
# that one as never emitted. Keep it in the exact order the digest prints.
SESSION_START_STAGES='lock role bootstrap wake-queue supervision-instructions read-once fleet-state network-checks context next-step'

stage() {  # <stage-name>: breadcrumb for the parent's truncation banner
  [ -n "${FM_SESSION_START_STAGE_FILE:-}" ] || return 0
  printf '%s\n' "$1" > "$FM_SESSION_START_STAGE_FILE" 2>/dev/null || true
}

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"

if [ -z "${FM_SESSION_START_STAGE_FILE:-}" ]; then
  SESSION_START_BUDGET=${FM_SESSION_START_TIMEOUT:-120}
  # A non-positive or non-numeric budget is not a budget (`timeout 0` disables
  # the deadline outright), so an unusable value falls back to the default
  # rather than silently removing the bound.
  case "$SESSION_START_BUDGET" in ''|*[!0-9]*) SESSION_START_BUDGET=120 ;; esac
  [ "$SESSION_START_BUDGET" -gt 0 ] 2>/dev/null || SESSION_START_BUDGET=120
  SESSION_START_STAGE_FILE=$(mktemp "${TMPDIR:-/tmp}/fm-session-start-stage.XXXXXX" 2>/dev/null) || SESSION_START_STAGE_FILE=
  if [ -z "$SESSION_START_STAGE_FILE" ]; then
    # Without a breadcrumb the bound still holds; only the banner's precision
    # is lost, so the child still runs bounded.
    SESSION_START_STAGE_FILE=/dev/null
  fi
  if [ "$REEMIT" -eq 1 ]; then
    if [ -n "$SESSION_SOURCE" ]; then
      fm_run_timed "$SESSION_START_BUDGET" \
        env FM_SESSION_START_STAGE_FILE="$SESSION_START_STAGE_FILE" \
        "$SCRIPT_DIR/fm-session-start.sh" --reemit --source "$SESSION_SOURCE"
    else
      fm_run_timed "$SESSION_START_BUDGET" \
        env FM_SESSION_START_STAGE_FILE="$SESSION_START_STAGE_FILE" \
        "$SCRIPT_DIR/fm-session-start.sh" --reemit
    fi
  elif [ -n "$SESSION_SOURCE" ]; then
    fm_run_timed "$SESSION_START_BUDGET" \
      env FM_SESSION_START_STAGE_FILE="$SESSION_START_STAGE_FILE" \
      "$SCRIPT_DIR/fm-session-start.sh" --source "$SESSION_SOURCE"
  else
    fm_run_timed "$SESSION_START_BUDGET" \
      env FM_SESSION_START_STAGE_FILE="$SESSION_START_STAGE_FILE" \
      "$SCRIPT_DIR/fm-session-start.sh"
  fi
  SESSION_START_RC=$?
  # ANY nonzero child exit is a truncation: the banner contract promises that
  # a stage that cannot print is named. Exit 124 is the bound firing; any
  # other status means the child died or was killed mid-stage, which truncates
  # silently when unbanned - the parent must banner it, never exit 0 around it.
  if [ "$SESSION_START_RC" -ne 0 ]; then
    SESSION_START_LAST_STAGE=$(cat "$SESSION_START_STAGE_FILE" 2>/dev/null) || SESSION_START_LAST_STAGE=
    [ -n "$SESSION_START_LAST_STAGE" ] || SESSION_START_LAST_STAGE=unknown
    SESSION_START_PENDING=$(
      printf '%s\n' "$SESSION_START_STAGES" | tr ' ' '\n' |
        awk -v from="$SESSION_START_LAST_STAGE" '$0 == from {seen = 1} seen' | tr '\n' ' '
    )
    [ -n "${SESSION_START_PENDING# }" ] || SESSION_START_PENDING='(unknown - the digest may be incomplete anywhere)'
    BAR='●━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
    printf '\n%s\n' "$BAR"
    if [ "$SESSION_START_RC" -eq 124 ]; then
      printf '●  STARTUP TRUNCATED - SESSION START HIT ITS %ss RUNTIME BOUND\n' "$SESSION_START_BUDGET"
    else
      printf '●  STARTUP TRUNCATED - SESSION START DIED UNEXPECTEDLY (exit %s, not its runtime bound)\n' "$SESSION_START_RC"
    fi
    printf '●  It stopped during the "%s" stage, so everything above is COMPLETE\n' "$SESSION_START_LAST_STAGE"
    printf '●  only up to that point.\n'
    printf '●  RECONCILE these stages before acting on anything they would have shown:\n'
    printf '●    %s\n' "${SESSION_START_PENDING% }"
    printf '●  Rerun bin/fm-session-start.sh now to finish taking the helm. If it truncates\n'
    if [ "$SESSION_START_RC" -eq 124 ]; then
      printf '●  again, raise FM_SESSION_START_TIMEOUT and report the slow stage - a stage that\n'
      printf '●  cannot finish inside the bound is a fleet problem, not a reporting detail.\n'
    else
      printf '●  again, report the exit status and the stage - raising the runtime bound\n'
      printf '●  cannot help a digest that died, and a stage that dies is a fleet problem.\n'
    fi
    printf '%s\n' "$BAR"
  fi
  rm -f "$SESSION_START_STAGE_FILE" 2>/dev/null || true
  exit 0
fi

PRIMARY_HARNESS=$("$SCRIPT_DIR/fm-harness.sh" 2>/dev/null || printf unknown)

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-public-followup-lib.sh
. "$SCRIPT_DIR/fm-public-followup-lib.sh"
# shellcheck source=bin/fm-trace-context-lib.sh
. "$SCRIPT_DIR/fm-trace-context-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-line-cap-lib.sh
. "$SCRIPT_DIR/fm-line-cap-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"
# shellcheck source=bin/fm-backlog-row-lib.sh
. "$SCRIPT_DIR/fm-backlog-row-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-backlog-read-lib.sh
. "$SCRIPT_DIR/fm-backlog-read-lib.sh"

# One tasks-axi compatibility verdict per session start. The probe costs three
# tasks-axi subprocesses and this digest needs the same answer twice - here for
# the backlog listing and again inside the fm-bootstrap.sh child, which reports
# an incompatible build as OUTDATED. Computing it once and handing it, with the
# reason behind it, to that child collapses six subprocesses to three; the reason
# travels too so the child's OUTDATED requirement text names a missing capability
# without running the child's own `--help` probes over again. fm-tasks-axi-lib.sh
# owns both reuse layers and the one-hop consumption rule that keeps them out of
# any agent's environment.
if fm_tasks_axi_compatible; then TASKS_AXI_COMPATIBLE=1; else TASKS_AXI_COMPATIBLE=0; fi
TASKS_AXI_CHECK_REASON=$(fm_tasks_axi_check_reason)

STATUS_TAIL=${FM_SESSION_START_STATUS_TAIL:-3}
case "$STATUS_TAIL" in ''|*[!0-9]*) STATUS_TAIL=3 ;; esac
QUEUED_LIMIT=${FM_SESSION_START_QUEUED_LIMIT:-0}
case "$QUEUED_LIMIT" in ''|*[!0-9]*) QUEUED_LIMIT=0 ;; esac
# One per-task endpoint read may never outlive this bound: a hung backend CLI
# becomes that task's endpoint: error line instead of the digest's whole
# runtime budget.
ENDPOINT_TIMEOUT=${FM_SESSION_START_ENDPOINT_TIMEOUT:-10}
case "$ENDPOINT_TIMEOUT" in ''|*[!0-9]*) ENDPOINT_TIMEOUT=10 ;; esac
[ "$ENDPOINT_TIMEOUT" -gt 0 ] 2>/dev/null || ENDPOINT_TIMEOUT=10
BACKLOG_FIELDS=blocked_by,hold_kind,hold_reason

RULE='================================================================================'
SUBRULE='--------------------------------------------------------------------------------'

section() { printf '\n%s\n%s\n%s\n' "$RULE" "$1" "$RULE"; }
subsection() { printf '\n%s\n%s\n' "$1" "$SUBRULE"; }

# print_file_or_absent <path> <label>: full contents under a labeled
# subsection, or an explicit ABSENT marker. Absence is semantically
# meaningful for every one of these files (captain.md absent = firstmate
# repo built-in defaults, projects.md absent = rebuild from clones, etc. -
# AGENTS.md section 3) and must never be confused with an empty-but-present
# file, so the two cases print differently.
print_file_or_absent() {
  local path=$1 label=$2
  subsection "$label"
  if [ -f "$path" ]; then
    if [ -s "$path" ]; then
      cat "$path"
    else
      printf '(present, empty)\n'
    fi
  else
    printf 'ABSENT\n'
  fi
}

# print_file_pointer_or_absent <path> <label>: a re-emit's one line for a file
# the startup digest printed in full, keeping the ABSENT and empty markers
# print_file_or_absent gives, because absence still means something.
print_file_pointer_or_absent() {
  local path=$1 label=$2
  if [ ! -f "$path" ]; then
    printf '\n%s: ABSENT\n' "$label"
  elif [ ! -s "$path" ]; then
    printf '\n%s: (present, empty)\n' "$label"
  else
    printf '\n%s: %s lines, not reprinted on a re-emit; read %s when this turn needs it.\n' \
      "$label" "$(awk 'END { print NR }' "$path" 2>/dev/null)" "$path"
  fi
}

# FOLDED collects each section that has nothing to report: BOOTSTRAP silent,
# no unread inbox notes, AFK absent, no public commitments, NETWORK CHECKS
# silent; an absent data/captain-shared.md is not named at all. They print as
# one line at the end of the network-checks stage, ahead of CONTEXT as the ORDERING note wants, and
# each predicate fails toward printing its section as before (fork patch,
# docs/fork-decisions/2026-11-29-reemit-short-form-and-folded-sections.md).
FOLDED=()

print_backlog_pointer() {
  printf 'Full task bodies remain available on demand: bin/fm-tasks-axi.sh show <id> --full when compatible tasks-axi is available, or data/backlog.md.\n'
}

# A queued title line whose own text already marks it held or blocked. The
# manual renderer has no task model, so this is the only signal it gets, and it
# is the one tasks-axi's markdown backend writes: "(hold: ...)", "(hold-kind:
# ...)", and "blocked-by: ...". Bracket expressions rather than backslashes,
# because awk's -v applies escape processing before the regex is ever compiled.
MANUAL_KEEP_RE='[(]hold|blocked-by:'

print_backlog_manual_compact() {
  local path=$1 reason=$2 near
  near=$(date_in_days "$NEAR_DAYS") || near=''
  printf 'compact backlog listing (%s; done rows omitted; every in-flight, held, and blocked title line kept; other queued counted, listing only the title lines due within %s days plus the first %s; indented task bodies omitted)\n' \
    "$reason" "$NEAR_DAYS" "$QUEUED_LIMIT"
  # The row facts arrive as the first input file, not the environment, so a
  # large backlog cannot exceed the per-variable environment limit.
  awk -v max="$QUEUED_LIMIT" -v keep_re="$MANUAL_KEEP_RE" -v near="$near" '
    FILENAME == ARGV[1] { split($0, f, "\t"); if (f[2] ~ /^[0-9]/) due[f[1]] = f[2]; next }
    function state_for_heading(line, heading) {
      heading = line
      sub(/^##[[:space:]]+/, "", heading)
      sub(/[[:space:]]+$/, "", heading)
      if (heading == "In flight") return "in_flight"
      if (heading == "Queued") return "queued"
      if (heading == "Done") return "done"
      return ""
    }
    /^##[[:space:]]+/ {
      state = state_for_heading($0)
      # The Done heading is recognized so its items are skipped, never printed.
      if (state != "" && state != "done") print $0
      next
    }
    state == "in_flight" && /^[-*][[:space:]]+/ { in_flight++; print $0; next }
    state == "done" && /^[-*][[:space:]]+/ { done_total++; next }
    state == "queued" && /^[-*][[:space:]]+/ {
      queued_total++
      if ($0 ~ keep_re) { gated++; print $0; next }
      # A title line due within NEAR_DAYS is always listed and leaves the
      # limit to the other lines.
      id = $0; sub(/^[-*] \[.\] /, "", id); sub(/ .*$/, "", id)
      urgent = (near != "" && (id in due) && due[id] <= near)
      if (urgent || listed_plain < max) { plain_shown++; print $0; if (!urgent) listed_plain++ }
      next
    }
    END {
      plain_total = queued_total - gated
      if (in_flight + queued_total + done_total == 0) {
        print "(no backlog item title lines found)"
      } else {
        printf "(shown %d in-flight, %d held or blocked queued, %d of %d other queued title line(s); %d done row(s) omitted)\n", \
          in_flight, gated, plain_shown, plain_total, done_total
        if (plain_total > plain_shown) {
          printf "(%d more queued - raise FM_SESSION_START_QUEUED_LIMIT or read data/backlog.md for the rest)\n", plain_total - plain_shown
        }
      }
    }
  ' <(backlog_row_facts "$path") "$path" | fm_hold_reason_decode_stream markdown
}

# tasks-axi closes every listing with its own help block. This section composes
# four listings, so keeping them would repeat the same pointers four times, once
# per group, each carrying this home's full backlog path. The section prints one
# equivalent pointer of its own (print_backlog_pointer), so the per-group help
# blocks stop at their `help[` header instead.
strip_axi_help() {
  awk '/^help\[/ { exit } { print }'
}

# The re-entry listing (fork patch,
# docs/fork-decisions/2026-11-12-lean-reentry-digest.md, which replaces the
# 2026-11-08 count line per month). A held row prints in full only when it is a
# live captain call or is due or back within NEAR_DAYS; every other held row is
# counted in one line per group, using the groups of
# docs/fork-decisions/2026-11-11-calls-grouped-by-what-it-takes.md for captain
# calls (board, place, quick, hands) and the hold kind for the rest, each split
# by Batch: tag or repo. A held row that the in-flight or blocked group already
# prints is not printed twice. The ready group is counted, as
# print_ready_queued_bounded says.
#
# "Live" is bin/fm-fleet-snapshot.sh's hold_bucket "live", read from the same
# structured fields: a captain hold that is not blocked, whose hold_until is
# absent or not after today, and that is not an undated hold at least
# FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS whole days old (its `Captain hold set:`
# stamp, else its `since` date at midnight), all in UTC as the snapshot
# computes them. A row's back-on date is its hold_until, else a leading
# [YYYY-MM-DD] title date, and its due date is its `Due:` body line. Body facts
# come from the backlog file itself, because `tasks-axi list` cuts bodies, and
# bin/fm-backlog-row-lib.sh owns the Due: and Batch: patterns. Fields split as
# bin/fm-hold-reason-lib.sh splits them: a quoted value with backslash escapes,
# or a run of non-commas. An unrecognized listing passes through unchanged.
NEAR_DAYS=2
HOLD_AGE_DAYS=${FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS:-14}
case "$HOLD_AGE_DAYS" in ''|*[!0-9]*) HOLD_AGE_DAYS=14 ;; esac
HELD_LIST_COMMAND="bin/fm-tasks-axi.sh list --state held --fields $BACKLOG_FIELDS,hold_until"
IDEA_LIST_COMMAND="bin/fm-tasks-axi.sh list --state held --kind idea --fields $BACKLOG_FIELDS,hold_until"

# date_in_days <signed days> [<format>]: the UTC date (or <format>) that many
# days from now; UTC, because bin/fm-fleet-snapshot.sh decides hold buckets in
# UTC.
date_in_days() {
  local n=$1 format=${2:-%Y-%m-%d}
  case "$n" in -*) ;; *) n="+$n" ;; esac
  date -u -d "$n days" +"$format" 2>/dev/null || date -u -v"$n"d +"$format" 2>/dev/null
}

# backlog_row_facts <path>: one "<id> TAB <due> TAB <batch> TAB <hold-set> TAB
# <since> TAB <back>" line per backlog item in the markdown backend's
# `- [ ] <id> - ...` form, "-" for a fact the row lacks. <back> is the title
# line's `(hold-until: YYYY-MM-DD)`, the back-on date tasks-axi writes. The
# hold-set stamp is read from the first body line only, as
# bin/fm-fleet-snapshot.sh reads it; a reader takes the last Due: and Batch:
# line, as bin/fm-backlog-row-lib.sh says.
backlog_row_facts() {
  local due_re batch_re
  due_re=$(fm_backlog_row_field_pattern due) || return 0
  batch_re=$(fm_backlog_row_field_pattern batch) || return 0
  LC_ALL=C awk -v due_re="$due_re" -v batch_re="$batch_re" '
    function dash(v) { return v == "" ? "-" : v }
    function flush() {
      if (id != "") print id "\t" dash(due) "\t" dash(batch) "\t" dash(set) "\t" dash(since) "\t" dash(back)
      id = ""
    }
    /^[-*] \[.\] [^ ]+ / {
      flush()
      rest = $0; sub(/^[-*] \[.\] /, "", rest); split(rest, w, " "); id = w[1]
      due = ""; batch = ""; set = ""; since = ""; back = ""; first = 1
      if (match($0, /\(since [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\)/)) since = substr($0, RSTART + 7, 10)
      if (match($0, /\(hold-until: [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\)/)) back = substr($0, RSTART + 13, 10)
      next
    }
    /^[^[:space:]]/ { flush(); next }
    id != "" && /^[[:space:]]+[^[:space:]]/ {
      if (first) {
        first = 0
        if (match($0, /^[[:space:]]*Captain hold set:[[:space:]]*[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9](T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z)?[[:space:]]*$/)) {
          set = substr($0, RSTART, RLENGTH); sub(/^[[:space:]]*Captain hold set:[[:space:]]*/, "", set); sub(/[[:space:]]+$/, "", set)
        }
      }
      # A `-` value means the row has none (bin/fm-backlog-row-lib.sh).
      if ($0 ~ due_re) { v = $0; sub(/^[[:space:]]*Due:[[:space:]]*/, "", v); due = substr(v, 1, 10); if (due ~ /^-/) due = "" }
      if ($0 ~ batch_re) { v = $0; sub(/^[[:space:]]*Batch:[[:space:]]*/, "", v); sub(/[[:space:]]+$/, "", v); batch = (v == "-" ? "" : v) }
    }
    END { flush() }
  ' "$1" 2>/dev/null
}

# listing_ids: the row ids of every tasks-axi table on stdin, one per line.
listing_ids() {
  awk '/^[a-z_]+\[[0-9]+\]\{/ { rows = 1; next } rows && /^  / { split(substr($0, 3), f, ","); print f[1]; next } { rows = 0 }'
}

# tasks-axi marks a title it cut at 80 characters with a long pointer to
# `show <id> --full`; the section prints that pointer once, so each cut title
# keeps only "...".
shorten_axi_titles() {
  sed -E 's/\\n\.\.\. \(truncated, [0-9]+ chars total - use show [^ ]+ --full to see complete text\)/.../g'
}

# Count the dispatchable-now group and list only the rows that can be urgent:
# one count line per kind, split by repo, names the command that lists every
# row; a row due within NEAR_DAYS, or one that still carries a hold-until date,
# is always listed with its id, kind, repo, due date and back-on date, and
# QUEUED_LIMIT lists that many more. A ready row with a hold-until date is one
# whose dated hold (future, external, parked or captain) tasks-axi already
# lifted, so tasks-axi's own clock decides it lapsed; without this a dated
# check vanished into the count the day its hold lapsed. The brief and body are read
# at dispatch (`show <id> --full`). Every other line tasks-axi prints (its
# count, its public-followup line) passes through untouched and in order; the
# table header prints only when a row is listed under it.
print_ready_queued_bounded() {
  local ready=$1 near
  near=$(date_in_days "$NEAR_DAYS") || near=''
  # The row facts arrive as the first input file, as in print_backlog_manual_compact.
  printf '%s\n' "$ready" | LC_ALL=C awk -v max="$QUEUED_LIMIT" -v near="$near" -v near_days="$NEAR_DAYS" -v brief="$REEMIT" '
    function tally(kind, repo) {
      if (!(kind in kinds)) { kinds[kind] = 0; knames[++nkinds] = kind }
      kinds[kind]++
      if (!((kind, repo) in repos)) { repos[kind, repo] = 0; rnames[kind, ++nrepos[kind]] = repo }
      repos[kind, repo]++
    }
    FILENAME == ARGV[1] {
      split($0, f, "\t")
      if (f[2] ~ /^[0-9]/) due[f[1]] = f[2]
      if (f[6] ~ /^[0-9]/) back[f[1]] = f[6]
      next
    }
    /^help\[/ { exit }
    /^ready\[[0-9]+\]\{id,state,kind,repo,title\}:$/ {
      rows = 1; slim = 1; hdr = $0; sub(/\{.*$/, "{id,kind,repo,due,back}:", hdr); line[++lines] = hdr; hdr_at = lines; next
    }
    /^ready\[/ { rows = 1; slim = 0; line[++lines] = $0; hdr_at = lines; next }
    rows && /^[[:space:]]/ {
      total++
      split(substr($0, 3), f, ",")
      if (slim) tally(f[3], f[4])
      d = (f[1] in due) ? due[f[1]] : "-"
      b = (f[1] in back) ? back[f[1]] : "-"
      urgent = ((near != "" && d != "-" && d <= near) || b != "-")
      # An urgent row leaves the limit to the other rows.
      if (urgent || plain < max) {
        line[++lines] = (slim ? "  " f[1] "," f[3] "," f[4] "," d "," b : $0); shown++
        if (!urgent) plain++
      }
      next
    }
    { rows = 0; line[++lines] = $0 }
    END {
      for (i = 1; i <= lines; i++) if (i != hdr_at || shown > 0) print line[i]
      if (total == 0) exit
      # A re-emit keeps the totals and the always-listed urgent rows, and drops
      # the per-kind breakdown.
      if (nkinds > 0 && !brief) {
        # Kinds and repos by count, most first, then by name.
        for (a = 2; a <= nkinds; a++) {
          k = knames[a]
          for (b = a - 1; b >= 1 && (kinds[knames[b]] < kinds[k] || (kinds[knames[b]] == kinds[k] && knames[b] > k)); b--) knames[b + 1] = knames[b]
          knames[b + 1] = k
        }
        printf "counted ready rows, by kind (bin/fm-tasks-axi.sh ready lists every one):\n"
        for (a = 1; a <= nkinds; a++) {
          k = knames[a]; np = nrepos[k]
          for (c = 1; c <= np; c++) order[c] = rnames[k, c]
          for (c = 2; c <= np; c++) {
            r = order[c]
            for (b = c - 1; b >= 1 && (repos[k, order[b]] < repos[k, r] || (repos[k, order[b]] == repos[k, r] && order[b] > r)); b--) order[b + 1] = order[b]
            order[b + 1] = r
          }
          detail = ""
          for (c = 1; c <= np; c++) detail = detail (c > 1 ? ", " : "") order[c] " " repos[k, order[c]]
          printf "  %s: %d (%s)\n", k, kinds[k], detail
        }
      }
      printf "(listed %d of %d ready queued item(s); a row due within %d days or back from a lapsed dated hold is always listed)\n", shown, total, near_days
      if (total > shown) {
        printf "(%d more queued - bin/fm-tasks-axi.sh ready)\n", total - shown
      }
    }
  ' <(printf '%s\n' "$ROW_FACTS") -
}

# print_held_counted <listed-ids>: the held listing on stdin, decoded and with
# its help block stripped. Rows already listed in the in-flight or blocked
# group are dropped, live captain calls and rows due or back within NEAR_DAYS
# stay in full, and every other row is counted per group after the table.
# A live captain call whose backlog kind is idea leaves the table and prints as
# its id and title only, under one count line naming the command that lists
# those rows in full, on a full start and a re-emit alike (fork patch,
# docs/fork-decisions/2026-11-29-reemit-short-form-and-folded-sections.md).
print_held_counted() {
  local listed=$1 today near cutoff
  today=$(date -u +%Y-%m-%d)
  near=$(date_in_days "$NEAR_DAYS") || near=''
  # An undated hold is aged once whole days since its stamp reach the bound,
  # so its stamp is at or before this instant.
  cutoff=$(date_in_days "-$HOLD_AGE_DAYS" '%Y-%m-%dT%H:%M:%SZ') || cutoff=''
  if [ -z "$near" ] || [ -z "$cutoff" ]; then
    cat
    return 0
  fi
  # The row facts and listed ids arrive as the first two input files, as in
  # print_backlog_manual_compact.
  LC_ALL=C awk \
    -v today="$today" -v near="$near" -v cutoff="$cutoff" -v near_days="$NEAR_DAYS" \
    -v list_command="$HELD_LIST_COMMAND" -v idea_command="$IDEA_LIST_COMMAND" -v brief="$REEMIT" '
    function split_row(s, out,   n) {
      n = 0
      while (1) {
        if (match(s, /^"([^"\\]|\\.)*"/) || match(s, /^[^,]*/)) out[++n] = substr(s, 1, RLENGTH)
        s = substr(s, RLENGTH + 1)
        if (s == "") return n
        if (substr(s, 1, 1) != ",") return -1
        s = substr(s, 2)
      }
    }
    function unquote(v) { if (v ~ /^".*"$/) v = substr(v, 2, length(v) - 2); return v }
    function is_date(v) { return v ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/ }
    function stamp_time(v) {
      if (is_date(v)) return v "T00:00:00Z"
      return (v ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z$/) ? v : ""
    }
    function quick(r,   p, o) {
      p = index(r, "]"); o = index(r, "; options: ")
      return r ~ /^\[(reversible|arjun-only)/ && o > 0 && o < p
    }
    function count(g, part, back) {
      if (!(g in groups)) { groups[g] = 0; gnames[++ngroups] = g }
      groups[g]++
      if (!((g, part) in parts)) { parts[g, part] = 0; pnames[g, ++nparts[g]] = part }
      parts[g, part]++
      if (is_date(back) && back > today && (!(g in next_back) || back < next_back[g])) next_back[g] = back
    }
    function rank(g) {
      if (g == "captain board") return "0"
      if (g == "captain place") return "1"
      if (g == "captain quick") return "2"
      if (g == "captain hands") return "3"
      return "4" g
    }
    FILENAME == ARGV[1] {
      if (split($0, f, "\t") >= 5) { due[f[1]] = f[2]; batch[f[1]] = f[3]; hold_set[f[1]] = f[4]; since[f[1]] = f[5] }
      next
    }
    FILENAME == ARGV[2] { if ($0 != "") listed[$0] = 1; next }
    { line[++lines] = $0 }
    /^count: [0-9]+$/ && !count_at { count_at = lines; next }
    /^tasks\[[0-9]+\]\{.*,hold_until\}:$/ && !head_at {
      head_at = lines
      spec = $0; sub(/^tasks\[[0-9]+\]\{/, "", spec); sub(/\}:$/, "", spec)
      ncol = split(spec, names, ",")
      for (i = 1; i <= ncol; i++) col[names[i]] = i
      in_rows = 1
      next
    }
    in_rows && /^  / {
      last_row = lines
      total++
      # A row that does not split cleanly is printed whole, never guessed at.
      if (split_row(substr($0, 3), f) != ncol) { shown++; next }
      id = f[col["id"]]
      if (id in listed) { drop[lines] = 1; elsewhere++; next }
      hold_kind = unquote(f[col["hold_kind"]])
      until_date = unquote(f[col["hold_until"]])
      back = until_date
      if (!is_date(back)) {
        back = unquote(f[col["title"]])
        back = (back ~ /^\[[0-9-]+\]/) ? substr(back, 2, 10) : ""
      }
      d = (id in due) ? due[id] : ""
      soon = (is_date(back) && back <= near) || (is_date(d) && d <= near)
      live = 0
      if (hold_kind == "captain") {
        if (is_date(until_date)) live = (until_date <= today)
        else {
          stamp = stamp_time(hold_set[id])
          if (stamp == "") stamp = stamp_time(since[id])
          live = !(stamp != "" && stamp <= cutoff)
        }
      }
      # A re-emit lists only live captain calls and counts the rows due or
      # back soon with the rest.
      if (live || (soon && !brief)) {
        shown++
        if (live && unquote(f[col["kind"]]) == "idea") { drop[lines] = 1; idea_row[++nideas] = "  " id "," f[col["title"]] }
        next
      }
      if (soon) soon_counted++
      drop[lines] = 1; counted++
      repo = unquote(f[col["repo"]])
      tag = (id in batch && batch[id] != "-") ? batch[id] : ""
      part = (tag != "") ? tag : repo
      if (hold_kind == "captain" && tag != "") count((tag ~ /^board:/) ? "captain board" : "captain place", tag, back)
      else if (hold_kind == "captain") count(quick(unquote(f[col["hold_reason"]])) ? "captain quick" : "captain hands", repo, back)
      else count((hold_kind == "" || hold_kind == "-") ? "held" : hold_kind, part, back)
      next
    }
    in_rows { in_rows = 0 }
    END {
      if (head_at) {
        if (count_at) line[count_at] = "count: " (shown - nideas)
        sub(/^tasks\[[0-9]+\]/, "tasks[" (shown - nideas) "]", line[head_at])
      }
      for (i = 2; i <= ngroups; i++) {
        g = gnames[i]
        for (j = i - 1; j >= 1 && rank(gnames[j]) > rank(g); j--) gnames[j + 1] = gnames[j]
        gnames[j + 1] = g
      }
      at = last_row ? last_row : head_at
      for (i = 1; i <= lines; i++) {
        if (!drop[i]) print line[i]
        if (i != at || !head_at) continue
        if (nideas > 0) {
          printf "%d live captain call(s) of kind idea, by id and title only (%s lists them in full):\n", nideas, idea_command
          for (k = 1; k <= nideas; k++) print idea_row[k]
        }
        if (elsewhere + counted == 0) continue
        if (brief) {
          printf "(%d held: %d live captain call(s) above; %d listed under in flight or blocked queued; %d more not listed, %d of them due or back within %d days - %s)\n", \
            total, shown, elsewhere, counted, soon_counted, near_days, list_command
          continue
        }
        printf "(%d held: %d above - live captain calls and rows due or back within %d days; %d listed under in flight or blocked queued; %d counted below)\n", \
          total, shown, near_days, elsewhere, counted
        if (counted == 0) continue
        printf "counted held rows, by group (%s lists every one):\n", list_command
        for (k = 1; k <= ngroups; k++) {
          g = gnames[k]
          # Parts by count, most first, then by name.
          np = nparts[g]
          for (a = 1; a <= np; a++) order[a] = pnames[g, a]
          for (a = 2; a <= np; a++) {
            p = order[a]
            for (b = a - 1; b >= 1 && (parts[g, order[b]] < parts[g, p] || (parts[g, order[b]] == parts[g, p] && order[b] > p)); b--) order[b + 1] = order[b]
            order[b + 1] = p
          }
          detail = ""
          for (a = 1; a <= np; a++) detail = detail (a > 1 ? ", " : "") order[a] " " parts[g, order[a]]
          printf "  %s: %d (%s)%s\n", g, groups[g], detail, ((g in next_back) ? "; next back " next_back[g] : "")
        }
      }
    }
  ' <(printf '%s\n' "$ROW_FACTS") <(printf '%s\n' "$listed") -
}

print_backlog_tasks_axi_compact() {
  local path=$1 in_flight held blocked ready err listed
  # Every group asks for hold_until, so a held row the held group leaves to the
  # in-flight or blocked group still shows its back-on date there.
  if ! in_flight=$(tasks-axi list --file "$path" --state in_flight --fields "$BACKLOG_FIELDS,hold_until" 2>&1); then
    err=$in_flight
  elif ! held=$(tasks-axi list --file "$path" --state held --fields "$BACKLOG_FIELDS,hold_until" 2>&1); then
    err=$held
  elif ! blocked=$(tasks-axi list --file "$path" --state queued --blocked --fields "$BACKLOG_FIELDS,hold_until" 2>&1); then
    err=$blocked
  elif ! ready=$(tasks-axi ready --file "$path" 2>&1); then
    err=$ready
  else
    ROW_FACTS=$(backlog_row_facts "$path")
    listed=$(printf '%s\n%s\n' "$(printf '%s\n' "$in_flight" | strip_axi_help)" \
      "$(printf '%s\n' "$blocked" | strip_axi_help)" | listing_ids)
    if [ "$REEMIT" -eq 1 ]; then
      printf 'compact backlog listing for a re-emit (tasks-axi; every in-flight and blocked row and every live captain call in full except a live idea call, shown as id and title; other held and ready rows counted; titles cut at 80 characters end in "..."; task bodies omitted)\n'
    else
    printf 'compact backlog listing (tasks-axi; done rows omitted; every in-flight and blocked row in full; a held row in full only when it is a live captain call or due or back within %s days, a live idea call as id and title, every other held row counted per group; ready queued counted by kind and repo, listing as id, kind, repo, due date and back-on date only the rows due within %s days or back from a lapsed dated hold, plus the first %s (FM_SESSION_START_QUEUED_LIMIT); titles cut at 80 characters end in "..."; task bodies omitted)\n' \
      "$NEAR_DAYS" "$NEAR_DAYS" "$QUEUED_LIMIT"
    fi
    printf '\nin flight:\n'
    printf '%s\n' "$in_flight" | fm_hold_reason_decode_stream | strip_axi_help | shorten_axi_titles
    printf '\nheld (captain- or time-gated; a held row already listed under in flight or blocked queued is not repeated):\n'
    printf '%s\n' "$held" | fm_hold_reason_decode_stream | strip_axi_help | shorten_axi_titles | print_held_counted "$listed"
    printf '\nblocked queued:\n'
    printf '%s\n' "$blocked" | fm_hold_reason_decode_stream | strip_axi_help | shorten_axi_titles
    printf '\nready queued (dispatchable now):\n'
    print_ready_queued_bounded "$ready"
    return 0
  fi
  printf 'tasks-axi compact listing failed; falling back to title-line rendering.\n'
  printf '%s\n' "$err"
  print_backlog_manual_compact "$path" "fallback"
}

print_backlog_compact() {
  local path=$1 label=$2
  subsection "$label"
  if [ -f "$path" ]; then
    if [ -s "$path" ]; then
      if fm_tasks_axi_backend_available "$CONFIG"; then
        print_backlog_tasks_axi_compact "$path"
      elif fm_backlog_backend_manual "$CONFIG"; then
        print_backlog_manual_compact "$path" "manual backend"
      else
        print_backlog_manual_compact "$path" "tasks-axi unavailable or incompatible"
      fi
      print_backlog_pointer
    else
      printf '(present, empty)\n'
    fi
  else
    printf 'ABSENT\n'
  fi
}

# print_status_tail_legend: the terms every tail below shares, printed once per
# section rather than once per task.
print_status_tail_legend() {
  printf 'Each status tail below is the last %s line(s) of %s/<id>.status (an orphan log shows its last line), each capped at %s characters: wake-EVENT history, not current state.\n' \
    "$STATUS_TAIL" "$STATE" "$FM_LINE_CAP_DEFAULT"
}

print_status_tail() {  # <status-file> [<lines>]
  local status=$1 lines=${2:-$STATUS_TAIL} line
  printf 'status tail:\n'
  # A crewmate writes its own status lines, so their length is unbounded: one
  # observed line ran 865 characters. Cap each one the way the wake digest's
  # OPEN DECISIONS section does; the lede carries the state word and the key,
  # and the full log at the path the legend names reaches the rest.
  while IFS= read -r line || [ -n "$line" ]; do
    fm_cap_line "$line"
  done < <(tail -n "$lines" "$status")
}

# fm_session_start_endpoint_read <backend> <target> [expected-label]: ONE
# bounded, crash-isolated endpoint-liveness read. The read runs in its own
# bash under fm_run_timed's bound instead of in this digest process, because
# a per-task backend liveness read that dies mid-read would otherwise take
# every later stage with it. Isolation turns any death, hang, or nonzero
# surprise in one task's read into that task's own endpoint line - never a
# silently missing rest of digest. The inner bash re-sources fm-backend.sh
# per read; that cost is a few milliseconds per task and buys the isolation.
fm_session_start_endpoint_read() {  # <backend> <target> [expected-label]
  local backend=$1 target=$2 label=${3:-}
  # shellcheck disable=SC2016  # Positional parameters expand inside the child bash, not here.
  fm_run_timed "$ENDPOINT_TIMEOUT" bash -c '
    . "$1"
    fm_backend_target_exists "$2" "$3" "$4"
  ' _ "$SCRIPT_DIR/fm-backend.sh" "$backend" "$target" "$label"
}

hash_file_sha256() {
  local file=$1 digest
  [ -f "$file" ] || return 1
  if command -v shasum >/dev/null 2>&1; then
    digest=$(shasum -a 256 "$file" 2>/dev/null | awk '
      length($1) == 64 && $1 !~ /[^[:xdigit:]]/ { print "sha256:" $1; found=1; exit }
      END { if (!found) exit 1 }
    ') && [ -n "$digest" ] && { printf '%s\n' "$digest"; return 0; }
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(sha256sum "$file" 2>/dev/null | awk '
      length($1) == 64 && $1 !~ /[^[:xdigit:]]/ { print "sha256:" $1; found=1; exit }
      END { if (!found) exit 1 }
    ') && [ -n "$digest" ] && { printf '%s\n' "$digest"; return 0; }
  fi
  return 1
}

# The baseline describes instructions this true session started with, not the
# most recently emitted instructions. It is intentionally immutable for this
# lock owner: every later stale-context rebuild needs the current file again.
write_agents_baseline() {  # <lock-pid> <agents-hash>
  local lock_pid=$1 agents_hash=$2 tmp
  [ -n "$lock_pid" ] && [ -n "$agents_hash" ] || return 1
  tmp=$(mktemp "$STATE/.session-start-agents-baseline.XXXXXX" 2>/dev/null) || return 1
  if printf '%s\n%s\n' "$lock_pid" "$agents_hash" > "$tmp" 2>/dev/null \
    && mv -f "$tmp" "$AGENTS_BASELINE_FILE" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

agents_baseline_drifted() {  # <rebuilding-session-pid>
  local lock_pid=$1 baseline_pid baseline_hash current_hash
  [ -f "$AGENTS_BASELINE_FILE" ] && [ ! -L "$AGENTS_BASELINE_FILE" ] || return 0
  baseline_pid=$(sed -n '1p' "$AGENTS_BASELINE_FILE" 2>/dev/null || true)
  baseline_hash=$(sed -n '2p' "$AGENTS_BASELINE_FILE" 2>/dev/null || true)
  current_hash=$(hash_file_sha256 "$FM_ROOT/AGENTS.md" 2>/dev/null || true)
  [ -n "$current_hash" ] || return 0
  [ "$baseline_pid" = "$lock_pid" ] && [ "$baseline_hash" = "$current_hash" ] && return 1
  return 0
}

# Only run-tier source pairs with both a stale native instruction cache and a
# working Firstmate delivery path arrive here. Claude fresh-reads on reset, and
# Codex has no tracked interactive reset delivery path.
agents_refresh_required() {  # <rebuilding-session-pid>
  local lock_pid=$1
  case "$PRIMARY_HARNESS:$SESSION_SOURCE" in
    pi:compact|pi-signed:compact) ;;
    *) return 1 ;;
  esac
  agents_baseline_drifted "$lock_pid"
}

print_agents_refresh_if_required() {  # <rebuilding-session-pid>
  local lock_pid=$1
  agents_refresh_required "$lock_pid" || return 0
  section "CURRENT AGENTS.md - INSTRUCTION REFRESH"
  if [ -f "$FM_ROOT/AGENTS.md" ]; then
    cat <<'EOF'
The complete on-disk AGENTS.md below supersedes the instruction copy this session
started with. Apply it as the current Firstmate instruction contract.

EOF
    cat "$FM_ROOT/AGENTS.md"
  else
    printf 'The original AGENTS.md baseline no longer matches, but the current file is absent.\n'
  fi
}

AGENTS_START_HASH=
if [ "$REEMIT" -eq 0 ] && [ "$SESSION_SOURCE" = startup ]; then
  AGENTS_START_HASH=$(hash_file_sha256 "$FM_ROOT/AGENTS.md" 2>/dev/null || true)
fi

# First in the output on purpose, on every path: a harness that spills a large
# hook output delivers only a short head inline (Claude: about 2,000
# characters), and CONTEXT prints last, so this cue is the part that must
# survive the spill. fm-sessionstart-run.sh sets FM_SESSION_START_DIGEST_COPY
# when it saves this digest for bin/fm-digest-read-check.sh, which then refuses
# every other tool until the saved copy or the spill has been read.
CUE_LABEL='READ CUE'
[ "$REEMIT" -eq 0 ] || CUE_LABEL='RE-EMIT CUE'
printf '%s: if this output ends with "Output too large ... Full output saved to <path>",\n' "$CUE_LABEL"
SHARED_NAME=''
[ ! -f "$DATA/captain-shared.md" ] || SHARED_NAME=' data/captain-shared.md,'
printf 'read that whole file now, before acting. Otherwise read data/captain.md,%s\n' "$SHARED_NAME"
printf 'and data/learnings.md under %s now if any of them is missing below.\n' "$DATA"
if [ -n "${FM_SESSION_START_DIGEST_COPY:-}" ]; then
  printf 'It is also saved at %s; when it is cut to a preview, every other tool is refused until one of them is read in full.\n' \
    "$FM_SESSION_START_DIGEST_COPY"
fi
if [ "$REEMIT" -eq 1 ]; then
  section "SESSION START (CONTEXT RE-EMIT) - $FM_HOME"
  printf 'This session already took the helm at its own startup and has only lost its\n'
  printf 'context. Lock ownership is re-verified and the durable records below are\n'
  printf 'reprinted, but the sweeps startup already reconciled - project clone refresh,\n'
  printf 'secondmate convergence and liveness, pending remote handoff\n'
  printf 'retry, X-mode artifact writes, stale Herdr child cleanup, and orphaned poll\n'
  printf 'retirement - are NOT repeated.\n'
  printf 'Queued wakes ARE still drained: they arrived after startup and are this turn work.\n'
else
  section "SESSION START - $FM_HOME"
fi
# --- 1. lock -----------------------------------------------------------
stage lock
subsection "LOCK"
LOCK_OUT=$("$SCRIPT_DIR/fm-lock.sh" 2>&1)
LOCK_RC=$?
printf '%s\n' "$LOCK_OUT"
READ_ONLY=0
if [ "$LOCK_RC" -ne 0 ]; then
  READ_ONLY=1
  BAR='●━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
  {
    printf '%s\n' "$BAR"
    printf '●  READ-ONLY SESSION - FLEET LOCK OWNERSHIP WAS NOT VERIFIED\n'
    printf '●  %s\n' "$LOCK_OUT"
    printf '●  Skipping every mutating step: stale Herdr child cleanup, orphaned poll retirement,\n'
    printf '●  secondmate convergence, secondmate liveness, pending remote handoff retry,\n'
    printf '●  X-mode artifacts, fleet sync, and wake-queue drain. Detect-only bootstrap\n'
    printf '●  diagnostics and the rest of this read-only-safe digest still ran below.\n'
    printf '●  Operate read-only until this resolves - do not spawn, steer, merge, or\n'
    printf '●  otherwise mutate fleet state from this session.\n'
    printf '%s\n' "$BAR"
  }
fi
REBUILDING_SESSION_PID=$(fm_harness_ancestry_pid 2>/dev/null || true)
print_agents_refresh_if_required "$REBUILDING_SESSION_PID"

# --- 1b. home role -------------------------------------------------------
# This home's firstmate-repository role: user/operator unless an explicit
# local or receipt-proven inherited grant says otherwise (bin/fm-role-lib.sh).
# Purely local resolution - no network, no gh call.
stage role
subsection "HOME ROLE"
FM_HOME="$FM_HOME" FM_CONFIG_OVERRIDE="$CONFIG" "$SCRIPT_DIR/fm-role.sh" report 2>/dev/null \
  || printf 'fm-role: unknown (bin/fm-role.sh report failed)\n'

# Retire old supervision instructions before launching any startup work.
# Only a full session with the fleet lock may archive a record. A re-emit or
# read-only digest still reports records that prevent normal operations.
RECORD_BLOCKED=0
if [ -e "$STATE/.afk-contract" ] || [ -L "$STATE/.afk-contract" ]; then
  if [ "$READ_ONLY" -eq 0 ] && [ "$REEMIT" -eq 0 ]; then
    if RETIRED=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
      "$SCRIPT_DIR/fm-afk-contract.sh" retire-legacy 2>&1); then
      if [ -n "$RETIRED" ]; then
        printf 'Archived retired supervision record unchanged at %s. Pending holds and ordinary approvals still apply.\n' "$RETIRED"
      fi
    else
      RECORD_BLOCKED=1
      printf 'Supervision upgrade blocked. %s\n' "$RETIRED"
    fi
  elif ! FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-afk-contract.sh" validate >/dev/null 2>&1; then
    RECORD_BLOCKED=1
  fi
  if [ "$RECORD_BLOCKED" -eq 1 ]; then
    printf 'Check state/.afk-contract before merges, hold releases or helm changes. Preserve invalid data. The lock owner can retry bin/fm-afk-contract.sh retire-legacy.\n'
  fi
fi

quiet_flag_present() {
  [ -f "$STATE/.afk" ] && [ ! -L "$STATE/.afk" ] && [ "$(fm_afk_mode "$STATE")" = quiet ]
}

# A legacy return could remove its record and flag before delivering a
# buffered update. Recover it before the ordinary wake drain runs.
if ! quiet_flag_present && { [ -e "$STATE/.afk" ] || [ -L "$STATE/.afk" ] ||
  { [ ! -e "$STATE/.afk-contract" ] && [ -s "$STATE/.subsuper-escalations" ]; }; }; then
  if [ "$RECORD_BLOCKED" -eq 0 ] && [ "$READ_ONLY" -eq 0 ] && [ "$REEMIT" -eq 0 ] &&
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-afk-launch.sh" recover-orphans >/dev/null 2>&1; then
    printf 'Recovered retired supervision state. Pending updates use the ordinary wake queue.\n'
  else
    RECORD_BLOCKED=1
    printf 'Check state/.afk and state/.subsuper-escalations. Preserve unknown data. The lock owner can retry a full startup after resolving any daemon or record.\n'
  fi
fi

if [ "$READ_ONLY" -eq 0 ]; then
  if [ "$REEMIT" -eq 0 ]; then
    rm -f "$COMPLETION_FILE" 2>/dev/null || true
  fi
  fm_trace_context_session_start "$CONFIG" "$STATE/.trace-context-effective"
  # A full locked start publishes this home's current structured summary.
  # Publication is side-band and best-effort, so it can never change the
  # session-start result. A context re-emit is not another session start.
  if [ "$REEMIT" -eq 0 ]; then
    "$SCRIPT_DIR/fm-home-summary-refresh.sh" --best-effort || true
    # Side-band and best-effort too: record which Claude account this helm
    # runs on, for the opt-in account-move check (bin/fm-account-drain.sh).
    "$SCRIPT_DIR/fm-account-drain.sh" record-session >/dev/null 2>&1 || true
  fi
  # Every network call and the potentially slow inactive-outcome startup scan
  # are launched HERE, detached and bounded, so they run concurrently with the
  # whole digest below instead of in front of it. Step 7 harvests whatever has
  # finished, without ever waiting.
  # --reemit passes --locked 0 for the same reason it runs bootstrap detect-only:
  # this process already ran the mutating sweeps at its own startup, so only the
  # read-only GitHub-auth probe is owed. A read-only session starts nothing at
  # all: it holds no mutation authority for the sweeps, and it must not spawn,
  # steer, or merge anyway, so it has no action left for an auth verdict to gate.
  NETWORK_STAGE_LOCKED=1
  [ "$REEMIT" -eq 0 ] || NETWORK_STAGE_LOCKED=0
  "$SCRIPT_DIR/fm-startup-network.sh" start \
    --locked "$NETWORK_STAGE_LOCKED" --harvest-pid $$ >/dev/null 2>&1 || true
fi

# --- 2. bootstrap --------------------------------------------------------
# FM_BOOTSTRAP_NETWORK=skip on every path: bootstrap's own deferred half is what
# the deferred stage above is running right now, and running it twice would both
# re-block this digest and race the worker's sweeps against themselves.
stage bootstrap
if [ "$READ_ONLY" -eq 1 ]; then
  BOOT_OUT=$(FM_BOOTSTRAP_DETECT_ONLY=1 FM_BOOTSTRAP_NETWORK=skip \
    FM_TASKS_AXI_COMPATIBLE="$TASKS_AXI_COMPATIBLE" \
    FM_TASKS_AXI_CHECK_REASON="$TASKS_AXI_CHECK_REASON" "$SCRIPT_DIR/fm-bootstrap.sh" 2>&1)
elif [ "$REEMIT" -eq 1 ]; then
  BOOT_OUT=$(FM_BOOTSTRAP_DETECT_ONLY=1 FM_BOOTSTRAP_LOCKED=1 FM_BOOTSTRAP_NETWORK=skip \
    FM_TASKS_AXI_COMPATIBLE="$TASKS_AXI_COMPATIBLE" \
    FM_TASKS_AXI_CHECK_REASON="$TASKS_AXI_CHECK_REASON" "$SCRIPT_DIR/fm-bootstrap.sh" 2>&1)
else
  BOOT_OUT=$(
    "$SCRIPT_DIR/fm-herdr-session-cleanup.sh" 2>&1 || true
    { FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-procevent.sh" retire-orphans 2>&3 \
      | sed 's/^/BOOTSTRAP_INFO: /'; } 3>&1 || true
    FM_BOOTSTRAP_NETWORK=skip FM_TASKS_AXI_COMPATIBLE="$TASKS_AXI_COMPATIBLE" \
      FM_TASKS_AXI_CHECK_REASON="$TASKS_AXI_CHECK_REASON" \
      "$SCRIPT_DIR/fm-bootstrap.sh" 2>&1
  )
fi
if [ -n "$BOOT_OUT" ]; then
  subsection "BOOTSTRAP"
  printf '%s\n' "$BOOT_OUT"
else
  FOLDED+=("BOOTSTRAP (silent - all good)")
fi

# --- 3. wake-drain ---------------------------------------------------------
# The inactive-outcome startup scan runs in the deferred worker launched above,
# where its potentially slow current-state reads cannot block this digest. It
# publishes findings through the same durable queue drained here; the watcher's
# separate 900-second cadence remains unchanged.
# Presented records are this turn's first work queue and remain durable until
# post-handling acknowledgement. The drain's separate OPEN DECISIONS section
# remains actionable even when that queue is empty (AGENTS.md sections 3 and 8).
# The drain also runs fm-guard.sh internally on the locked path, so the
# tangle/watcher-liveness alarms land right here too, ahead of the bulk digest
# below. The read-only path never touches the queue because it lacks mutation
# authority, and another session may be actively handling it. It still runs
# fm-guard.sh directly with non-mutating advisory text, so the same alarms
# surface without repair commands.
stage wake-queue
subsection "WAKE QUEUE"
if [ "$READ_ONLY" -eq 1 ]; then
  QLEN=0
  [ -s "$STATE/.wake-queue" ] && QLEN=$(grep -c . "$STATE/.wake-queue" 2>/dev/null || printf '0')
  printf 'skipped (read-only session) - %s record(s) remain queued because this session lacks verified fleet-lock ownership.\n' "$QLEN"
  GUARD_OUT=$(FM_GUARD_READ_ONLY=1 "$SCRIPT_DIR/fm-guard.sh" 2>&1)
  [ -n "$GUARD_OUT" ] && printf '%s\n' "$GUARD_OUT"
else
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-branch-outcome.sh" seed-tail >/dev/null 2>&1 || true
  # Pi supervision-branch recovery, locked path only: clear leases whose
  # supervising session died, and surface outcomes the branch stored durably
  # that never reached main (docs/pi-supervision-branch.md). Gated to the
  # pi/pi-signed primary so a non-Pi home runs neither step - homes on any
  # other harness stay entirely untouched (captain-decided criterion).
  if [ "$PRIMARY_HARNESS" = pi ] || [ "$PRIMARY_HARNESS" = pi-signed ]; then
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-lease.sh" sweep 2>/dev/null || true
    BRANCH_REPLAY_OUT=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
      "$SCRIPT_DIR/fm-branch-outcome.sh" startup-replay 2>&1) || BRANCH_REPLAY_OUT=
    if [ -n "$BRANCH_REPLAY_OUT" ]; then
      printf '%s\n' "$BRANCH_REPLAY_OUT"
    fi
  fi
  # The drain advances the routine outcome cursor after printing. Give it
  # the digest's output directly so an interruption cannot lose that text.
  "$SCRIPT_DIR/fm-wake-drain.sh" 2>&1
fi

# --- 4. supervision operating instructions ----------------------------------
stage supervision-instructions
AFK_PRESENT=0
[ "$RECORD_BLOCKED" -eq 0 ] && quiet_flag_present && AFK_PRESENT=1
X_MODE_PRESENT=0
[ -f "$CONFIG/x-mode.env" ] && X_MODE_PRESENT=1

if [ "$PRIMARY_HARNESS" = pi ] || [ "$PRIMARY_HARNESS" = pi-signed ]; then
  PI_EXT="$FM_ROOT/.pi/extensions/fm-primary-pi-watch.ts"
  PI_TURNEND_EXT="$FM_ROOT/.pi/extensions/fm-primary-turnend-guard.ts"
  PI_WATCH_MARKER="$STATE/.pi-watch-extension-loaded"
  PI_TURNEND_MARKER="$STATE/.pi-turnend-extension-loaded"
  PI_LOCK="$STATE/.lock"
  PI_RESTART_COMMAND=$PRIMARY_HARNESS
  [ "$PRIMARY_HARNESS" != pi ] || PI_RESTART_COMMAND='plain pi'
  PI_WATCH_VERSION=$(fm_pi_extension_version "$PI_EXT" || printf '')
  PI_TURNEND_VERSION=$(fm_pi_extension_version "$PI_TURNEND_EXT" || printf '')
  if ! fm_pi_extension_loaded "$PI_WATCH_MARKER" "$PI_WATCH_VERSION" "$PI_LOCK" active \
    || ! fm_pi_extension_loaded "$PI_TURNEND_MARKER" "$PI_TURNEND_VERSION" "$PI_LOCK"; then
    printf 'PI_WATCH_EXTENSION: not loaded - approve Pi project trust once per clone, then restart %s so %s and %s auto-load for turn-end guard and background wake coverage; use -e %s -e %s only if project hooks are not trusted\n' "$PI_RESTART_COMMAND" "$PI_TURNEND_EXT" "$PI_EXT" "$PI_TURNEND_EXT" "$PI_EXT"
  fi
fi
# omp (Oh My Pi) has no project-trust gate: it auto-discovers <cwd>/.omp/extensions
# with no dialog, so the only ways both tracked primary extensions fail to load
# are a session started outside this home, an extension disabled in the omp
# config, or a build older than the tracked file. The markers carry the loaded
# build plus the loading pid, exactly as the Pi ones do (bin/fm-wake-lib.sh).
if [ "$PRIMARY_HARNESS" = omp ]; then
  OMP_EXT="$FM_ROOT/.omp/extensions/fm-primary-omp-watch.ts"
  OMP_TURNEND_EXT="$FM_ROOT/.omp/extensions/fm-primary-turnend-guard.ts"
  OMP_WATCH_MARKER="$STATE/.omp-watch-extension-loaded"
  OMP_TURNEND_MARKER="$STATE/.omp-turnend-extension-loaded"
  OMP_LOCK="$STATE/.lock"
  OMP_WATCH_VERSION=$(fm_pi_extension_version "$OMP_EXT" || printf '')
  OMP_TURNEND_VERSION=$(fm_pi_extension_version "$OMP_TURNEND_EXT" || printf '')
  if ! fm_pi_extension_loaded "$OMP_WATCH_MARKER" "$OMP_WATCH_VERSION" "$OMP_LOCK" \
    || ! fm_pi_extension_loaded "$OMP_TURNEND_MARKER" "$OMP_TURNEND_VERSION" "$OMP_LOCK"; then
    OMP_HOME_PHYS=$(cd -P "$FM_HOME" 2>/dev/null && pwd -P || printf '%s' "$FM_HOME")
    OMP_ROOT_PHYS=$(cd -P "$FM_ROOT" 2>/dev/null && pwd -P || printf '%s' "$FM_ROOT")
    if [ "$OMP_HOME_PHYS" = "$OMP_ROOT_PHYS" ]; then
      printf 'OMP_WATCH_EXTENSION: not loaded - restart omp with this home as its working directory so %s and %s auto-load from .omp/extensions/ for turn-end guard and background wake coverage; pass -e %s -e %s only when omp must start from another directory, never together with auto-discovery (omp loads a file named both ways twice)\n' "$OMP_TURNEND_EXT" "$OMP_EXT" "$OMP_TURNEND_EXT" "$OMP_EXT"
    else
      # shellcheck disable=SC2016  # backticks are literal text in the diagnostic
      printf 'OMP_WATCH_EXTENSION: not loaded - exit omp and relaunch through `fm <project>` (the launcher sets FM_HOME and --cwd) so %s and %s auto-load for this home; a bare omp or /resume from the firstmate checkout does not register the extensions for this home\n' "$OMP_TURNEND_EXT" "$OMP_EXT"
    fi
    # Warning only: name the cause when existing facts establish it.
    OMP_MARKER_PID=$(sed -n '2p' "$OMP_WATCH_MARKER" 2>/dev/null || true)
    OMP_CURRENT_PID=${REBUILDING_SESSION_PID:-$(sed -n '1p' "$OMP_LOCK" 2>/dev/null || true)}
    if [ -n "$OMP_MARKER_PID" ] && [ -n "$OMP_CURRENT_PID" ] && [ "$OMP_MARKER_PID" != "$OMP_CURRENT_PID" ]; then
      printf 'OMP_WATCH_CAUSE: the extension marker %s names pid %s, which is not this session (pid %s)\n' "$OMP_WATCH_MARKER" "$OMP_MARKER_PID" "$OMP_CURRENT_PID"
    fi
  fi
fi
# The short form replaces the block only where its full copy is saved for this
# session and, at a full start, its read is forced: fm-sessionstart-run.sh sets
# FM_SESSION_START_SUPERVISION_COPY on the Claude transport, which arms
# bin/fm-digest-read-check.sh on that copy. A manual rerun, another harness, and
# a read-only session keep the full block inline.
SUPERVISION_POINTER_ARGS=()
SUPERVISION_POINTER=0
if [ -n "${FM_SESSION_START_SUPERVISION_COPY:-}" ] && [ "$READ_ONLY" -eq 0 ]; then
  SUPERVISION_POINTER_REQUIRED=1
  [ "$REEMIT" -eq 0 ] || SUPERVISION_POINTER_REQUIRED=0
  SUPERVISION_POINTER_ARGS=(--pointer "$FM_SESSION_START_SUPERVISION_COPY" --pointer-required "$SUPERVISION_POINTER_REQUIRED")
fi
"$SCRIPT_DIR/fm-supervision-instructions.sh" \
  --harness "$PRIMARY_HARNESS" \
  --read-only "$READ_ONLY" \
  --afk "$AFK_PRESENT" \
  --x-mode "$X_MODE_PRESENT" \
  ${SUPERVISION_POINTER_ARGS[@]+"${SUPERVISION_POINTER_ARGS[@]}"}
[ "${#SUPERVISION_POINTER_ARGS[@]}" -eq 0 ] || [ ! -s "$FM_SESSION_START_SUPERVISION_COPY" ] || SUPERVISION_POINTER=1

# --- 5. read-once contract -------------------------------------------------
# Ahead of the two digests it governs, not after them: a truncated tail is
# exactly what drops a closing reminder, and this contract is what stops the
# next turn from re-reading everything the digest just printed. Because it now
# arrives BEFORE its subject, it also names the one condition that voids it -
# a stage that never ran, which the truncation banner names by stage.
stage read-once
section "READ-ONCE CONTRACT"
# A re-emit serves a session that only lost its context, so it reprints what
# such a helm acts on and names the rest as read-on-demand, with the command
# for each (fork patch,
# docs/fork-decisions/2026-11-28-short-reemit-and-supervision-pointer.md).
if [ "$REEMIT" -eq 1 ]; then
  cat <<EOF
This re-emit prints in full: lock, role, bootstrap, the wake queue and its OPEN
DECISIONS, the in-flight and blocked backlog rows and live captain calls (a
live idea call as id and title only; $IDEA_LIST_COMMAND
reads them in full), one line per live worker with its newest status line, unread inbox notes, AFK,
public commitments, network checks, data/captain.md,$SHARED_NAME
and data/learnings.md. Do NOT re-read those, and do NOT bulk-read
data/backlog.md or state/*.status.

It shortens these; read one only when this turn needs it:
  - a worker's full record or status log: state/<id>.meta, state/<id>.status,
  - held rows that are not live captain calls, ready rows, and task bodies: the
    commands the backlog listing below names, where it counted them,
  - orphan status logs (named below) and data/projects.md, data/secondmates.md.
Also go to a source when this digest flagged it ABSENT or corrupt, when NETWORK
CHECKS are still IN PROGRESS (bin/fm-startup-network.sh report), or when a
STARTUP TRUNCATED banner or a read cue for a cut-short output names it.
EOF
else
cat <<EOF
Everything below is printed in full for this session start: every state/*.meta,
a compact data/backlog.md listing (a live idea call as id and title only;
bin/fm-tasks-axi.sh list --state held --kind idea --fields blocked_by,hold_kind,hold_reason,hold_until
reads them in full), a bounded tail of every state/*.status,
the unread inbox notes (oldest 10), data/projects.md, data/secondmates.md,
data/captain.md,$SHARED_NAME and data/learnings.md.
Do NOT re-read any of them after reading this digest, and do NOT bulk-read
data/backlog.md or state/*.status: re-reading everything defeats the entire
point of this command.

Go to a source directly only when:
  - this digest flagged it ABSENT (then rebuild or create it per AGENTS.md),
  - its contents looked unparseable or corrupt,
  - an individual full status log is needed for older wake-event history, or a
    status line was capped and its tail matters (the status tail legend names
    each task's full log path),
  - a full task body or full title is needed (bin/fm-tasks-axi.sh show <id> --full,
    or data/backlog.md),
  - the backlog listing counted held or ready rows and this turn
    needs them (the listing names the command that lists them),
  - the NETWORK CHECKS section reported its checks still IN PROGRESS and this
    turn needs their verdict (bin/fm-startup-network.sh report),
  - or a STARTUP TRUNCATED banner named the stage that would have printed it, in
    which case that stage's sources were never emitted and must be reconciled,
  - or a context re-emit opened with a read cue because the
    harness cut the digest short.
EOF
fi

# --- 6. fleet-state digest ---------------------------------------------
# Before CONTEXT: see this file's ORDERING note. Live fleet identity is what a
# truncated tail must never take.
stage fleet-state
section "FLEET STATE"
# A fleet-tasks home reads a markdown snapshot of the store
# (bin/fm-backlog-read-lib.sh), parsed as markdown whatever the home selects.
if BACKLOG_READ=$(fm_backlog_read_file "$DATA" "$STATE" "$DATA/backlog.md" 2>&1); then
  # The path is the last line; a warning before it (a Fleet Tasks call that
  # got no token) is shown, not read as part of the path.
  case "$BACKLOG_READ" in
    *$'\n'*) printf '%s\n' "${BACKLOG_READ%$'\n'*}"; BACKLOG_READ=${BACKLOG_READ##*$'\n'} ;;
  esac
  if [ "$BACKLOG_READ" = "$DATA/backlog.md" ]; then
    print_backlog_compact "$BACKLOG_READ" "data/backlog.md"
  else
    (export TASKS_AXI_BACKEND=markdown; print_backlog_compact "$BACKLOG_READ" "Fleet Tasks backlog (snapshot)")
  fi
else
  subsection "Backlog"
  printf 'UNAVAILABLE: %s\n' "${BACKLOG_READ%%$'\n'*}"
fi

# print_endpoint_line <meta> <id>: one bounded endpoint-liveness line.
print_endpoint_line() {
  local meta=$1 id=$2 window target backend endpoint_rc remote_host
  # A remote secondmate's endpoint lives on its own host, so its recorded
  # remote:<id> window is no local pane, and reading its host here would put
  # the network on the blocking path. The deferred network stage probes it.
  remote_host=$(fm_meta_get "$meta" remote_host)
  if [ -n "$remote_host" ]; then
    printf 'endpoint: remote (host=%s; not read here: a SECONDMATE_LIVENESS line under NETWORK CHECKS names a problem, and bin/fm-crew-state.sh %s reads it now)\n' \
      "$remote_host" "$id"
    return 0
  fi
  window=$(fm_meta_get "$meta" window)
  target=$(fm_backend_target_of_meta "$meta")
  if [ -n "$window" ]; then
    backend=$(fm_backend_of_meta "$meta")
    endpoint_rc=0
    fm_session_start_endpoint_read "$backend" "${target:-$window}" "fm-$id" || endpoint_rc=$?
    # Only the timeout owner's own statuses mean the read itself failed: 124 is
    # the bound firing and >=128 is a signal death. Every other nonzero status
    # is the probe's own verdict that the endpoint is gone.
    if [ "$endpoint_rc" -eq 0 ]; then
      printf 'endpoint: alive (backend=%s window=%s)\n' "$backend" "$window"
    elif [ "$endpoint_rc" -eq 124 ] || [ "$endpoint_rc" -ge 128 ]; then
      printf 'endpoint: error (backend=%s window=%s - the endpoint read died or hit its %ss bound; the digest continued past it)\n' \
        "$backend" "$window" "$ENDPOINT_TIMEOUT"
    else
      printf 'endpoint: dead (backend=%s window=%s)\n' "$backend" "$window"
    fi
  else
    printf 'endpoint: unknown (no window recorded)\n'
  fi
}

# print_worker_brief <meta> <id>: a re-emit's two lines per worker - what
# names it (repo, kind, mode, PR) with its endpoint liveness, then its newest
# status line. The full record stays in state/<id>.meta.
print_worker_brief() {
  local meta=$1 id=$2 project kind mode pr status last
  project=$(fm_meta_get "$meta" project)
  kind=$(fm_meta_get "$meta" kind)
  mode=$(fm_meta_get "$meta" mode)
  pr=$(fm_meta_get "$meta" pr)
  status="$STATE/$id.status"
  # A worker declares its own PR at a fixed place in its status lines before
  # any record field carries it - `ready: PR <url>`, `done: PR <url>` and
  # `gate-wait: checks on PR <url>` - so the newest declaration stands in; a
  # URL anywhere else in a line may name someone else's PR.
  if [ -z "$pr" ] && [ -f "$status" ]; then
    pr=$(awk '
        /^(ready|done)( \[[^]]*\])*: PR https:\/\// || /^gate-wait( \[[^]]*\])*: checks on PR https:\/\// {
          u = $0; sub(/^[^:]*: (checks on )?PR /, "", u); sub(/[ );,].*$/, "", u); url = u
        } END { print url }' "$status" 2>/dev/null)
  fi
  printf '%s: repo=%s kind=%s%s pr=%s %s\n' "$id" "${project:+$(basename "$project")}" "${kind:--}" \
    "${mode:+ mode=$mode}" "${pr:--}" "$(print_endpoint_line "$meta" "$id")"
  if [ -f "$status" ]; then
    last=$(tail -n 1 "$status" 2>/dev/null)
    printf '  last: %s\n' "$(fm_cap_line "${last:-(empty status log)}")"
  else
    printf '  last: (no status file yet)\n'
  fi
}

subsection "Work under way (state/*.meta)"
if [ "$REEMIT" -eq 1 ]; then
  printf 'One entry per live worker: its id, repo, kind, mode, PR and endpoint, then the newest line of %s/<id>.status capped at %s characters (wake-EVENT history, not current state); the full record is state/<id>.meta.\n' \
    "$STATE" "$FM_LINE_CAP_DEFAULT"
else
  print_status_tail_legend
fi
META_FOUND=0
for meta in "$STATE"/*.meta; do
  [ -f "$meta" ] || continue
  META_FOUND=1
  id=$(basename "$meta" .meta)
  if [ "$REEMIT" -eq 1 ]; then
    print_worker_brief "$meta" "$id"
    continue
  fi
  printf '\n--- %s ---\n' "$id"
  cat "$meta"
  print_endpoint_line "$meta" "$id"

  status="$STATE/$id.status"
  if [ -f "$status" ]; then
    print_status_tail "$status"
  else
    printf 'status tail: (no status file yet: %s)\n' "$status"
  fi
done
[ "$META_FOUND" -eq 1 ] || printf '(none)\n'

subsection "Orphan status logs (state/*.status without matching .meta)"
ORPHAN_STATUS_FOUND=0
ORPHAN_IDS=
for status in "$STATE"/*.status; do
  [ -f "$status" ] || continue
  id=$(basename "$status" .status)
  [ -f "$STATE/$id.meta" ] && continue
  ORPHAN_STATUS_FOUND=$((ORPHAN_STATUS_FOUND + 1))
  ORPHAN_IDS="${ORPHAN_IDS:+$ORPHAN_IDS, }$id"
  [ "$REEMIT" -eq 0 ] || continue
  printf '\n--- %s ---\n' "$id"
  # No task record means no worker to recover: its open decisions are already
  # folded into the wake drain's OPEN DECISIONS, so its newest line is enough.
  print_status_tail "$status" 1
done
if [ "$ORPHAN_STATUS_FOUND" -eq 0 ]; then
  printf '(none)\n'
elif [ "$REEMIT" -eq 1 ]; then
  printf '%s orphan log(s), not reprinted on a re-emit (their open decisions are in the wake queue'"'"'s OPEN DECISIONS): %s\n' \
    "$ORPHAN_STATUS_FOUND" "$ORPHAN_IDS"
fi

INBOX_RC=0
INBOX_OUT=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-inbox.sh" unread 2>&1) || INBOX_RC=$?
if [ "$INBOX_RC" -eq 0 ] && [ "$INBOX_OUT" = '(no unread inbox notes)' ]; then
  FOLDED+=("unread inbox notes (none)")
else
  subsection "Unread inbox notes (state/inbox)"
  [ -z "$INBOX_OUT" ] || printf '%s\n' "$INBOX_OUT"
  [ "$INBOX_RC" -eq 0 ] || printf '(the inbox could not be read; run bin/fm-inbox.sh list)\n'
fi

if [ "$RECORD_BLOCKED" -eq 1 ]; then
  subsection "SUPERVISION RECORD"
  printf 'Resolve the startup warning before changing supervision. No authority comes from stored instructions.\n'
elif [ "$AFK_PRESENT" -eq 1 ]; then
  subsection "QUIET"
  printf 'quiet-mode supervision is active. The quiet daemon owns the watcher, only an explicit /quiet off exits it.\n'
elif [ -f "$STATE/.afk-contract" ] && [ "$("$SCRIPT_DIR/fm-afk-contract.sh" mode 2>/dev/null)" = quiet ]; then
  subsection "QUIET"
  printf 'Quiet mode was requested but no daemon flag is present. Check /quiet startup.\n'
fi

# Public commitments made through the myfirstmate relay. A promise to reply in a
# public thread must survive compaction and restart, so it is surfaced from disk
# here rather than from conversation memory. fm-public-followup-lib.sh owns both
# gates: a home that never opted into the relay runs one [ -f ] test, prints no
# subsection, and never reaches fm-public-followup.sh.
PUBLIC_FOLLOWUP=
PUBLIC_FOLLOWUP_RC=0
if fm_pf_relay_active "$FM_HOME" \
  && { fm_pf_has_registrations "$STATE" || fm_pf_has_events "$STATE"; }; then
  PUBLIC_FOLLOWUP=$("$SCRIPT_DIR/fm-public-followup.sh" pending 2>/dev/null) || { PUBLIC_FOLLOWUP=; PUBLIC_FOLLOWUP_RC=1; }
  if [ -n "$PUBLIC_FOLLOWUP" ]; then
    subsection "Public commitments"
    printf '%s\n' "$PUBLIC_FOLLOWUP"
    printf '\nEach line is a public loop this home still holds: a reply still owed, or an open loop with nothing owed.\n'
    printf 'Reconcile terminal results with %s/bin/fm-public-followup.sh consume, then deliver a ready one with\n' "$FM_ROOT"
    printf '%s/bin/fm-public-followup.sh deliver <id>. Hand a delivered loop on with rechain, or close it with\n' "$FM_ROOT"
    printf '%s/bin/fm-public-followup.sh retire <id> --reason "...". Load fmx-respond for the procedure.\n' "$FM_ROOT"
  fi
fi
# A failed read is not a known-empty one, so it never folds as none.
[ -n "$PUBLIC_FOLLOWUP" ] || [ "$PUBLIC_FOLLOWUP_RC" -ne 0 ] || FOLDED+=("public commitments (none)")

# --- 7. network checks ------------------------------------------------------
# Deliberately here and not later: these lines are actionable (a stuck clone, a
# secondmate that could not be relaunched, broken GitHub auth), and the section
# after this one is the curated memory a truncated tail is meant to take first.
# Deliberately here and not earlier: this is the last point in the digest, so the
# worker started at step 1 has had the whole composition above to finish in. It
# is a NON-BLOCKING read either way - whatever the worker has published by now is
# printed, and whatever it has not is named as not yet confirmed.
stage network-checks
if [ "$READ_ONLY" -eq 1 ]; then
  section "NETWORK CHECKS"
  printf 'skipped (read-only session) - GitHub authentication, project clone refresh,\n'
  printf 'secondmate liveness and convergence, and pending handoff delivery were not run.\n'
  printf 'They need the fleet lock, and this session must not spawn, steer, or merge, so it\n'
  printf 'has no action they would gate. The session holding the lock runs them.\n'
else
  NETWORK_OUT=$("$SCRIPT_DIR/fm-startup-network.sh" harvest --pid $$ 2>&1) || true
  # Only a clean finished stage with an empty report folds: its two lines are
  # the completion line and the silent marker. Anything else prints in full.
  if [ "$(printf '%s\n' "$NETWORK_OUT" | awk 'END { print NR }')" -eq 2 ] \
    && printf '%s\n' "$NETWORK_OUT" | sed -n '1p' | grep -Eq '^completed off the startup path in [0-9]+s: .*\.$' \
    && [ "$(printf '%s\n' "$NETWORK_OUT" | sed -n '2p')" = '(silent - no problems found)' ]; then
    FOLDED+=("NETWORK CHECKS (silent - no problems found)")
  else
    section "NETWORK CHECKS"
    [ -z "$NETWORK_OUT" ] || printf '%s\n' "$NETWORK_OUT"
  fi
fi
if [ "${#FOLDED[@]}" -gt 0 ]; then
  FOLDED_LINE=$(printf '%s; ' "${FOLDED[@]}")
  printf '\nFolded, nothing to report: %s.\n' "${FOLDED_LINE%; }"
fi

# --- 8. context digest -----------------------------------------------------
# Last of the bulk sections deliberately: curated memory is stable session to
# session, already governed by config/startup-memory-budget, and recoverable
# with one targeted read, so it is the cheapest thing for a truncated tail to
# take (see this file's ORDERING note).
stage context
section "CONTEXT"
if [ "$REEMIT" -eq 1 ]; then
  print_file_pointer_or_absent "$DATA/projects.md" "data/projects.md"
  print_file_pointer_or_absent "$DATA/secondmates.md" "data/secondmates.md"
else
  print_file_or_absent "$DATA/projects.md" "data/projects.md"
  print_file_or_absent "$DATA/secondmates.md" "data/secondmates.md"
fi
print_file_or_absent "$DATA/captain.md" "data/captain.md"
[ ! -f "$DATA/captain-shared.md" ] \
  || print_file_or_absent "$DATA/captain-shared.md" "data/captain-shared.md (shared, main-authoritative, read-only in secondmate homes)"
print_file_or_absent "$DATA/learnings.md" "data/learnings.md"
if [ -e "$CONFIG/pr-follow" ]; then
  printf 'PR following is enabled: for follow or unfollow requests, read %s/docs/configuration.md (Explicit PR follows).\n' "$FM_ROOT"
fi

# --- 9. closing reminder -----------------------------------------------
stage next-step
section "NEXT STEP"
SUP_REF='the supervision operating instructions block above'
if [ "$SUPERVISION_POINTER" -eq 1 ] && [ "$REEMIT" -eq 1 ]; then
  # A re-emit does not force the saved copy's read, so NEXT STEP names it only
  # for the cases the short form lists (fork patch,
  # docs/fork-decisions/2026-11-29-reemit-short-form-and-folded-sections.md).
  SUP_REF="the supervision short form above (read the full copy saved at $FM_SESSION_START_SUPERVISION_COPY only for a case it lists)"
elif [ "$SUPERVISION_POINTER" -eq 1 ]; then
  SUP_REF="the supervision operating instructions saved at $FM_SESSION_START_SUPERVISION_COPY (short form above)"
fi
if [ "$READ_ONLY" -eq 1 ]; then
  cat <<'EOF'
This session did not acquire the fleet lock. Stay read-only: do not arm,
drain, spawn, steer, merge, or repair fleet state from here. Only a session
with verified fleet-lock ownership may perform mutable follow-up.

EOF
elif [ "$RECORD_BLOCKED" -eq 1 ] && [ -e "$STATE/.afk" ]; then
  printf 'Resolve the supervision record warning before starting a replacement watcher or daemon.\n\n'
elif [ "$AFK_PRESENT" -eq 1 ]; then
  cat <<EOF
Quiet mode is active. Follow $SUP_REF:
load /quiet and ensure the daemon is running, because the daemon owns
watcher supervision. Ordinary captain chat does not exit it; only an
explicit /quiet off does.

EOF
elif [ -f "$CONFIG/x-mode.env" ]; then
  cat <<EOF
Follow $SUP_REF for harness '$PRIMARY_HARNESS'.
X mode is active, so the emitted block's cadence instruction applies.
This script never starts supervision itself.

EOF
else
cat <<EOF
Follow $SUP_REF for harness '$PRIMARY_HARNESS'.
This script never starts supervision itself.

EOF
fi
cat <<'EOF'
The digest above is complete for this session start. The READ-ONCE CONTRACT
section near the top of it governs what may still be read from disk.
EOF

if [ "$READ_ONLY" -eq 0 ] && [ "$REEMIT" -eq 0 ]; then
  COMPLETION_RECORDED=0
  COMPLETION_PID=$(cat "$STATE/.lock" 2>/dev/null || true)
  fm_session_pid_valid "$COMPLETION_PID" || COMPLETION_PID=
  COMPLETION_TMP=$(mktemp "$STATE/.session-start-complete.XXXXXX" 2>/dev/null || true)
  if [ -n "$COMPLETION_PID" ] && [ -n "$COMPLETION_TMP" ] \
    && printf '%s\n' "$COMPLETION_PID" > "$COMPLETION_TMP" 2>/dev/null \
    && mv -f "$COMPLETION_TMP" "$COMPLETION_FILE" 2>/dev/null; then
    COMPLETION_RECORDED=1
  else
    [ -z "$COMPLETION_TMP" ] || rm -f "$COMPLETION_TMP" 2>/dev/null || true
    printf '\nSESSION_START_COMPLETION: not recorded - the next clear or compact will run a full startup.\n'
  fi
  if [ "$SESSION_SOURCE" = startup ] && [ "$COMPLETION_RECORDED" -eq 1 ] && [ -n "$AGENTS_START_HASH" ]; then
    if ! write_agents_baseline "$COMPLETION_PID" "$AGENTS_START_HASH"; then
      printf '\nSESSION_START_AGENTS_BASELINE: not recorded - a later supported rebuild will re-emit AGENTS.md.\n'
    fi
  fi
fi

exit 0

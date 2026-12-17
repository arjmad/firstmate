#!/usr/bin/env bash
# fm-tasks-axi.sh - run tasks-axi against THIS home's backlog from any working directory.
#
# Usage: fm-tasks-axi.sh [<tasks-axi command> [args...]]
#        fm-tasks-axi.sh owner <id> [arjun|fleet]
#        fm-tasks-axi.sh due <id> [YYYY-MM-DD|-]
#        fm-tasks-axi.sh batch <id> [<tag>|-]
#        fm-tasks-axi.sh asked <id> [sapna|sunita [<ref>]|-]
#        fm-tasks-axi.sh handoff-failed <id> [<note>|-]
#        fm-tasks-axi.sh list --asked [sapna|sunita] [--json]
#        fm-tasks-axi.sh archive-path
#        fm-tasks-axi.sh apply <file> [--check]
#        fm-tasks-axi.sh claim <id> --by <operator> [--json]
#        fm-tasks-axi.sh release <id> --claim <generation> [--json]
#        fm-tasks-axi.sh done <id> --claim <generation> (--pr <url> | --report <path>) [...]
#        fm-tasks-axi.sh --help
#
# Shared writes (fork patch,
# docs/fork-decisions/2026-12-07-backlog-claim-and-safe-writes.md): operators
# beside the helm (Cade, a T3 Code thread, a Claude session) write this
# backlog too, so `done`, `close`, `hold`, `unhold`, `start`, `rm`, `delete` and an
# `update` with a new body take the row's control lock (the one `owner` takes,
# bounded the same way) for their read and write, and every write here retries
# while tasks-axi reports its own backlog lock busy (bin/fm-tasks-axi-lib.sh
# fm_tasks_axi_retry_locked owns the bound). `done`, `close` and `unhold`
# refuse a row held for the captain (his call closes or lifts only through
# bin/fm-captain-hold.sh), a row in the noticed queue's intake (his triage
# answer closes or lifts it through bin/fm-noticed.sh) and a secondmate
# forwarding row (bin/fm-inbox.sh close-handed-off closes it). A script that owns one of those closes says so
# with FM_TASKS_AXI_CALLER=fm-captain-hold, fm-inbox or fm-noticed (the
# noticed queue settles its own calls); it guards against a mistaken close,
# not a hostile caller. These writes take the task id right after the command
# (`task <command>` works as the bare command), and a row that cannot be read
# to check it is not written.
#
# Claims: an operator takes a queued row with `claim <id> --by <operator>`,
# where <operator> is `cade`, `t3:<thread id>` or `claude:<session id>`.
# bin/fm-backlog-row-lib.sh owns the record a claim writes (a `Claimed-by:
# <operator> <utc> <generation>` body line and an undated external hold whose
# reason is `claimed by <operator>`) and when a claim is live. The row stays
# queued and held, so the helm's ready list and bin/fm-spawn.sh pass it by. A
# claim runs under the row's control lock and then the task record lock
# bin/fm-spawn.sh holds until its dispatch commit re-reads the row, so a claim
# and a spawn of one row leave exactly one owner. It prints `ok: claimed <id>
# by <operator> at <utc> generation <generation>` (with --json, an object whose
# `claim` holds by, at and generation); a repeat by the same operator prints
# `ok: <id> already claimed ...` with the live generation. It refuses a row
# that is not queued, held, blocked, already claimed by another operator, or
# one only the helm may take: one with a task record (state/<id>.meta) or a
# pending close, one held for the captain (even past its date), a forwarding
# row, one whose owner is arjun, one whose kind is not ship, scout or task (a
# noticed row closes through bin/fm-noticed.sh, which keeps the queue's books),
# a `noticed-kept-checkout-*` row, one carrying a `Helm-only:` body
# line (the marker a filer of a scheduled sweep, an audit helm step, a fleet
# update round or a self-update row writes), or one whose id matches a glob
# in this home's optional config/claim-helm-only (one per line, `#` comments).
# `release <id> --claim <generation>` lifts the claim's hold and drops its
# line; an operator's close is `done <id> --claim <generation>` with `--pr` or
# `--report`, which closes the row with that link, then lifts the hold and
# turns the Claimed-by line into `Closed-by: <operator> <utc> <generation>`,
# the record of who closed it (no teardown will), which no reopen reads as a
# claim. On a claimed row, `done`, `close`, `rm` and `delete` need that
# generation, and `hold`, `unhold` and `start` are refused, so a session whose
# claim ended cannot act on a newer one. `hold` refuses a reason that opens with `claimed by `,
# and an `update` body may not write a Claimed-by line of its own; one that
# names none carries the recorded line. A claim never lapses by date: the fleet
# snapshot flags an old one for reconciliation.
#
# Every routine firstmate backlog read or mutation goes through this command
# rather than a bare `tasks-axi`; `fm-tasks-axi.sh <command> --help` prints
# tasks-axi's own help. Arguments reach tasks-axi as given, apart from one
# rewrite that keeps file arguments meaning what the caller meant: a relative
# value of `--to` or any `--*-file` flag (`--body-file`, `--relation-file`, ...)
# is made absolute against the caller's working directory, because tasks-axi
# starts from the backlog root instead. `--report` stays as given: tasks-axi
# stores it verbatim as a link, which lifecycle transitions record relative to
# that same root.
#
# On a home whose backend switch selects fleet-tasks, data/backlog.md is
# read-only (bin/fm-tasks-axi-lib.sh fm_tasks_axi_markdown_frozen_reason): a
# command naming `--backend markdown` is refused unless it is a read (the
# dashboard, list, show, view or ready).
#
# `show` (including `view`) and `list` decode stored captain-hold reasons
# through bin/fm-hold-reason-lib.sh, which owns the field-only decoding contract.
# Decoded reasons use quoted strings so embedded line breaks remain intact.
#
# Owner (bin/fm-backlog-owner-lib.sh owns the record and its meaning): every
# row this command adds names who owns its next move, `arjun` or `fleet`, on
# an `Owner:` body line. `add` (and `create`) takes `--owner arjun|fleet`,
# which the wrapper consumes; without it a row gets the default for its kind
# (fleet), except `--kind captain`, which must name one and is refused
# otherwise. An `Owner:` line already in the given body counts as naming one.
# A `--kind captain` row owned by `arjun` is a step only the captain can take,
# so once `add` succeeds, the new or already-present row tasks-axi reports (the
# `task.id` of an `add --json` result, else its text `ok:` line), if
# open and carrying no hold, is held for him through bin/fm-captain-hold.sh
# hold, which re-checks it under the row's control lock, keeps it out of
# dispatch and puts it among his calls (fork patch,
# docs/fork-decisions/2026-11-20-captain-kind-rows-held-at-filing.md); a row
# that cannot be held fails the command with exit 1 after the add.
# `update` with `--body` or `--body-file` carries the row's recorded owner
# into a new body that names none, so rewriting a note never drops it; such
# an update names the row id first and refuses when the row cannot be read.
# The wrapper-only subcommand `owner <id>` prints the recorded owner (`-` when
# none), and `owner <id> arjun|fleet` records it, idempotently, under the same
# per-task control lock bin/fm-captain-hold.sh takes, waiting at most
# FM_TASKS_AXI_OWNER_LOCK_SECS (default 30) for it. A row held for the
# captain, including a hold whose date has passed, waits on him, so neither
# `owner <id> fleet` nor an update whose body names the fleet may record fleet
# on it: re-hold fleet work that comes back on a date as a `future` hold first.
# Every row read here is bounded like the lifecycle transitions' reads
# (FM_BACKLOG_ROW_TIMEOUT_SECS).
#
# Row shape (fork patch, docs/fork-decisions/2026-11-08-backlog-row-shape.md;
# bin/fm-backlog-row-lib.sh owns the hold kinds and the line formats):
# `hold` takes one of the four hold kinds, `--kind captain|external|future|
# parked`, and a date: a back-on date, `--until YYYY-MM-DD`, which for an
# external wait is its recheck date, and which a captain call may replace
# with a `Due:` date the row already records. A hold without a kind or a date
# is refused (a help read is not checked), except the noticed queue's undated
# intake hold, which only FM_TASKS_AXI_CALLER=fm-noticed may write; a live captain call without
# `--until` goes through bin/fm-captain-hold.sh hold, which needs no date. `add`
# refuses a title that
# opens with a `[YYYY-MM-DD]` date, as does `update --title`. `add` also takes
# `--due YYYY-MM-DD`, the real deadline, and `--batch <tag>`, a group the
# captain moves together, which the wrapper consumes into `Due:` and `Batch:`
# body lines. `update` with a new body that names neither carries the row's
# recorded ones, as it carries the owner. The wrapper-only subcommands
# `due <id>` and `batch <id>` print the recorded value (`-` when none), and
# `due <id> YYYY-MM-DD|-` and `batch <id> <tag>|-` record or clear it under the
# same control lock as `owner`. `add` also takes `--domain
# ecomills|kempf|fleet|sapna`, written as a `domain=<domain>` first body line
# (refused when the body already names another), which bin/fm-spawn.sh reads to
# pick a Claude worker's kit (deep audit 5 a1-79); `update` carries it into a new
# body that names none, as the first line. Rows already in the backlog stay readable as
# they are.
#
# Asks to people outside the fleet (bin/fm-asks.sh owns what they do): the
# wrapper-only `asked <id>` prints the row's `Asked:` value (`-` when none),
# `asked <id> sapna|sunita [<ref>]` records `Asked: <person> <today> [<ref>]`
# under the same control lock (a repeat naming the same person and ref keeps
# the first date, so the ask's age stays true), and `asked <id> -` clears it.
# `update` carries it like the due date and batch tag. `list --asked
# [<person>]` runs bin/fm-asks.sh list, the open asks with their age; it is a
# `list` so a reader limited to list and show, such as Nova through the
# fleet-handoff skill's `backlog list`, can run it.
#
# The wrapper-only `handoff-failed <id>` prints a forwarding row's
# `Handoff failed:` note (`-` when none), and `handoff-failed <id> <note>|-`
# records or clears that line under the same control lock as `due`, and
# `update` carries it like the due date; bin/fm-backlog-row-lib.sh owns the line
# and bin/fm-inbox.sh close-handed-off is its writer.
#
# Handoff replies: after `done` (or `close`) and `rm` (or `delete`) succeed, the
# wrapper runs bin/fm-inbox.sh close-reply, which answers the row's handoff note
# (request id handoff:<id>) when it has no reply yet: done with the close's
# --pr/--report/--note, or removed with the reason `rm` takes as
# `--reason <text>`, which the wrapper consumes. A row no handoff filed is
# untouched, and the reply never changes the close's exit status or stdout.
# The same close-reply also reports the close of a row the parent home handed
# to this secondmate home on the parent channel (its `handed-in` section owns
# that). `rm <id> --superseded-by <new-id>`, which the wrapper consumes and
# which refuses a <new-id> not in this backlog, says the work goes on as
# <new-id>, such as an idea refiled as a ship row, so <new-id>'s close answers
# for it.
# A caller whose close is not the work being done sets FM_HANDOFF_CLOSE_REPLY:
# `removed` answers as removed with the --note as the reason (the weekly prune
# drops rows through `done`), and `skip` writes no reply, leaving it to a
# person (bin/fm-inbox.sh unread resurfaces it), though a handed-in row's
# close is still reported, marked reply=skip so the parent home leaves its
# reply to a person too. A help read writes nothing.
# Reply before closing when you have a fuller answer: a note keeps one reply.
# A row carrying an `Asked:` line is read just before the close, and after the
# close lands bin/fm-asks.sh settle runs with that value, the row's title and
# the same links or reason, under the same FM_HANDOFF_CLOSE_REPLY rules: for
# Sapna it sends Nova the settlement of the envelope the line names. Its lines
# go to stderr, and it never changes the close's exit status or stdout.
#
# Done archive: tasks-axi never reads back the rows that markdown retention
# moved out of the backlog. The wrapper-only subcommand `archive-path` prints
# where this home's configured archive lives (bin/fm-backlog-transition-lib.sh
# fm_backlog_markdown_archive owns the resolution), whether or not it exists
# yet; it prints nothing when the backend keeps no markdown archive, and
# refuses when the backend configuration cannot be read. A `done` (or `close`)
# that tasks-axi refuses as NOT_FOUND, of a row that archive holds, prints
# `ok: <id> already done (archived)` (with `--json`, a result object whose
# `already` and `archived` are true) and exits 0, writing no handoff reply, so
# a caller that closes a row retention already moved reads it as closed.
#
# Apply: the wrapper-only subcommand `apply <file>` files and sets many rows'
# fields from one reviewed list, such as a sweep's corrections or a batch
# plan's rows, as fields and never as body notes. <file> (relative to the
# caller's directory) holds a JSON array of rows; each names its `id` and at
# least one of:
#   "add": {"kind": "<kind>", "title": "<next action>", "repo": "<project>",
#           "body-file": "<path>", "blocked-by": "<id>" or ["<id>", ...]}
#                                      through `add`; kind and title required.
#                                      The id must be new; the kind one of
#                                      bin/fm-backlog-row-lib.sh's row kinds
#                                      but captain or public-followup (their
#                                      own commands file those); the repo a
#                                      project in this home's data/projects.md;
#                                      the body file (relative to <file>'s
#                                      directory) readable; each blocker an
#                                      existing row or one an earlier entry
#                                      adds. A later entry may name the same
#                                      id again to shape the added row; the
#                                      add entry may also carry batch, hold
#                                      and ask, but not title.
#   "title": "<next action>"           through `update <id> --title`
#   "batch": "<tag>" or "-"            through `batch <id>`
#   "hold": {"kind": "future|parked|external", "until": "YYYY-MM-DD",
#            "reason": "<one line>"}   through `hold`; no parentheses
#   "hold": {"kind": "captain", "reason": "<one line>",
#            "until": "YYYY-MM-DD", "call": "reversible|arjun-only"}
#                                      through bin/fm-captain-hold.sh hold
#                                      --keep-choices; until and call optional
#   "ask": "<question>"                his call's question: beside a captain
#                                      hold it rides on that hold, alone it
#                                      goes through fm-captain-hold.sh choices
# Every field of every row is checked first against the row as stored, or as
# an earlier entry adds it (an open row, a valid title, tag, kind and date, an
# ask only on a captain hold), and one field it cannot set, or an unknown key,
# refuses the whole file with exit 2 before anything is written, naming each
# refusal on stderr. `--check` stops there and prints the plan. Otherwise the
# entries run in file order, each entry's fields in the order add, title,
# batch, hold, ask, each through the command that owns it, so its guards and
# locks hold, from the body files as checked; a row stops at its first failed
# field, a later entry for a row whose add failed fails unrun, and the
# command prints one `ok:` or `failed:` line per field and a summary, and
# exits 1 when any field failed. A rerun of a file with no add converges; an
# add refuses a row that exists, so after a partial run drop the add of each
# row an `ok: apply <id> add` line names, merge what is left for that id into
# one entry (or drop the entry when nothing is left), and rerun.
#
# Superseded-ruling guard (opt-in): when the home-private `config/captain-name`
# names the captain (one name per line; blank and `#` lines ignored), `hold`,
# including a park (`hold --kind parked`), refuses a `--reason` that cites a
# dated captain quote - the name followed by an ISO date, as in
# "Arjun 2026-09-30:" - older than the newest such quote on record for that
# task: its row (`show <id> --full`), its brief `<data>/<id>/brief.md`, and its
# handled steers `<state>/<id>.inbox/handled/*.msg`. A hold that re-cites an
# older ruling would quietly undo the newer one. Pass `--cite-older-quote` to
# hold on the older quote deliberately; the wrapper consumes the flag. A reason
# that cites no dated captain quote is not checked, and an absent or empty
# file turns the guard off, so a home without it is unaffected.
#
# Why it exists: a bare `tasks-axi` resolves the tracked `.tasks.toml` paths
# against its working directory, so from the code root it forks the queue
# whenever the home lives elsewhere; docs/configuration.md ("Backlog backend")
# owns that rationale.
#
# Addressing is bin/fm-backlog-transition-lib.sh's fm_backlog_tasks_axi_addressing,
# the same resolution the lifecycle transitions use: tasks-axi runs from the
# configured data directory's parent, so that home's own `.tasks.toml` (or
# tasks-axi's built-in defaults, which keep the archive beside the backlog)
# supplies the adapter, done_keep, and the archive path; a markdown backlog is
# additionally pinned to `<data>/backlog.md` through TASKS_AXI_FILE. The
# environment carries the pin rather than a trailing --file so the no-command
# dashboard works too. A configured non-markdown adapter is addressed by that
# root alone, so an inherited TASKS_AXI_FILE is cleared for it.
#
# The data directory is FM_DATA_OVERRIDE, else $FM_HOME/data, else the code
# root's data/ (FM_HOME unset keeps the single-home layout unchanged).
#
# Refusals (exit 2, nothing run):
#   - tasks-axi missing from PATH;
#   - a caller-supplied --file, because this command owns the addressing and
#     tasks-axi would silently let the last --file win;
#   - `add` (or its `create` alias) with --start, so neither spelling places a
#     row In flight without the dispatch artifacts bin/fm-spawn.sh creates -
#     the task record, status file, and inbox that go with the row - which such
#     a row would lack, counting as live work nobody is doing that nothing
#     later would notice (`start <id>` stays a documented direct transition);
#   - a data directory that cannot be resolved, or whose backend configuration
#     cannot be read (bin/fm-tasks-axi-lib.sh owns that diagnostic);
#   - a markdown `<data>/backlog.md` that is itself a symlink, because the
#     first write would replace the link with a private copy, exactly the fork
#     this command exists to prevent. Lifecycle transitions refuse the same file;
#   - a `hold` whose reason cites a captain quote older than the newest one on
#     record for the task, without --cite-older-quote (see the guard above);
#   - an `add` of `--kind captain` that names no owner, an `--owner` value
#     other than arjun or fleet, `owner` on a row that does not exist,
#     fleet on a row held for the captain, a control lock not freed in time,
#     or an `update` with a new body whose row id is not first or whose row
#     cannot be read;
#   - a `hold` without one of the four kinds, or without a valid `--until`
#     date (a captain call: nor a recorded due date), a title that opens with a
#     date, an invalid `--due` date or
#     `--batch` tag (or a new body's `Batch:` line naming one that is not the
#     row's recorded tag), or `due`/`batch` on a row that does not exist.
# Otherwise the exit status is tasks-axi's own, unless decoding a read fails;
# in that case the decoder's nonzero status is returned.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
# shellcheck source=bin/fm-tasks-axi-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"
# shellcheck source=bin/fm-backlog-owner-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-backlog-owner-lib.sh"
# shellcheck source=bin/fm-backlog-row-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-backlog-row-lib.sh"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

fail() {
  printf 'fm-tasks-axi: %s\n' "$*" >&2
  exit 2
}

case "${1:-}" in
  -h|--help)
    usage
    exit 0
    ;;
esac
# tasks-axi also takes `task <command>`; drop that prefix so every guard below
# sees the command itself.
if [ "${1:-}" = task ] && [ "$#" -gt 1 ]; then
  shift
  [ "${1:-}" != task ] || fail "name the command once: task <command> or <command>, not task task"
fi

CALLER_DIR=$(pwd)

absolute_from_caller() {  # <path-value>
  case "$1" in
    ''|-|/*) printf '%s' "$1" ;;
    *) printf '%s/%s' "$CALLER_DIR" "$1" ;;
  esac
}

ARGS=()
CITE_OLDER_QUOTE=0
REASON=
reason_value_next=0
SUPERSEDED_BY=
superseded_value_next=0
OWNER=
DUE=
DUE_GIVEN=0
BATCH=
BATCH_GIVEN=0
DOMAIN=
DOMAIN_GIVEN=0
CLAIM_BY=
CLAIM_GEN=
CLAIM_GIVEN=0
path_value_next=0
owner_value_next=0
row_value_next=
for arg in "$@"; do
  if [ "$path_value_next" = 1 ]; then
    ARGS+=("$(absolute_from_caller "$arg")")
    path_value_next=0
    continue
  fi
  if [ "$owner_value_next" = 1 ]; then
    OWNER=$arg
    owner_value_next=0
    continue
  fi
  if [ "$reason_value_next" = 1 ]; then
    REASON=$arg
    reason_value_next=0
    continue
  fi
  if [ "$superseded_value_next" = 1 ]; then
    SUPERSEDED_BY=$arg
    superseded_value_next=0
    continue
  fi
  case "$row_value_next" in
    due) DUE=$arg; row_value_next=; continue ;;
    batch) BATCH=$arg; row_value_next=; continue ;;
    domain) DOMAIN=$arg; row_value_next=; continue ;;
    by) CLAIM_BY=$arg; row_value_next=; continue ;;
    claim) CLAIM_GEN=$arg; row_value_next=; continue ;;
  esac
  case "$arg" in
    --by|--by=*|--claim|--claim=*)
      # claim and release, and the writes that can end a claim, take these;
      # any other command gets them as given.
      case "${1:-}:$arg" in
        claim:--by) row_value_next='by' ;;
        claim:--by=*) CLAIM_BY=${arg#--by=} ;;
        release:--claim|done:--claim|close:--claim|hold:--claim|unhold:--claim|rm:--claim|delete:--claim)
          CLAIM_GIVEN=1; row_value_next='claim' ;;
        release:--claim=*|done:--claim=*|close:--claim=*|hold:--claim=*|unhold:--claim=*|rm:--claim=*|delete:--claim=*)
          CLAIM_GIVEN=1; CLAIM_GEN=${arg#--claim=} ;;
        *) ARGS+=("$arg") ;;
      esac
      continue
      ;;
  esac
  case "$arg" in
    --due|--due=*|--batch|--batch=*|--domain|--domain=*)
      case "${1:-}" in
        add|create)
          case "$arg" in
            --domain) DOMAIN_GIVEN=1; row_value_next='domain' ;;
            --domain=*) DOMAIN_GIVEN=1; DOMAIN=${arg#--domain=} ;;
            --due) DUE_GIVEN=1; row_value_next='due' ;;
            --due=*) DUE_GIVEN=1; DUE=${arg#--due=} ;;
            --batch) BATCH_GIVEN=1; row_value_next='batch' ;;
            --batch=*) BATCH_GIVEN=1; BATCH=${arg#--batch=} ;;
          esac
          ;;
        *) ARGS+=("$arg") ;;
      esac
      ;;
    --owner|--owner=*)
      case "${1:-}" in
        add|create)
          if [ "$arg" = --owner ]; then
            owner_value_next=1
          else
            OWNER=${arg#--owner=}
          fi
          ;;
        *) ARGS+=("$arg") ;;
      esac
      ;;
    --file|--file=*)
      fail "this command always addresses this home's backlog at $DATA; drop --file, or run tasks-axi directly for another backlog"
      ;;
    --start)
      case "${1:-}" in
        add|create)
          fail "add --start would place a row In flight with no dispatch record; add it Queued and let bin/fm-spawn.sh start it"
          ;;
      esac
      ARGS+=("$arg")
      ;;
    --reason|--reason=*)
      case "${1:-}" in
        rm|delete)
          if [ "$arg" = --reason ]; then
            reason_value_next=1
          else
            REASON=${arg#--reason=}
          fi
          ;;
        *) ARGS+=("$arg") ;;
      esac
      ;;
    --superseded-by|--superseded-by=*)
      case "${1:-}" in
        rm|delete)
          if [ "$arg" = --superseded-by ]; then
            superseded_value_next=1
          else
            SUPERSEDED_BY=${arg#--superseded-by=}
          fi
          ;;
        *) ARGS+=("$arg") ;;
      esac
      ;;
    --cite-older-quote)
      if [ "${1:-}" = hold ]; then
        CITE_OLDER_QUOTE=1
      else
        ARGS+=("$arg")
      fi
      ;;
    --to|--*-file)
      ARGS+=("$arg")
      path_value_next=1
      ;;
    --to=*|--*-file=*)
      ARGS+=("${arg%%=*}=$(absolute_from_caller "${arg#*=}")")
      ;;
    *)
      ARGS+=("$arg")
      ;;
  esac
done

[ "$owner_value_next" = 0 ] || fail "--owner needs a value: arjun or fleet"
[ "$reason_value_next" = 0 ] || fail "--reason needs a value"
[ "$superseded_value_next" = 0 ] || fail "--superseded-by needs the id of the row that carries the work on"
if [ -n "$OWNER" ] && ! fm_backlog_owner_valid "$OWNER"; then
  fail "--owner must be arjun or fleet, not $OWNER"
fi
[ -z "$row_value_next" ] || fail "--$row_value_next needs a value"
[ "$DUE_GIVEN" = 0 ] || fm_backlog_date_valid "$DUE" || fail "--due must be a YYYY-MM-DD date: $DUE"
[ "$BATCH_GIVEN" = 0 ] || fm_backlog_batch_valid "$BATCH" \
  || fail "--batch: $FM_BACKLOG_BATCH_RULE: $BATCH"
[ "$DOMAIN_GIVEN" = 0 ] || fm_backlog_domain_valid "$DOMAIN" \
  || fail "--domain must be ecomills, kempf, fleet or sapna, not $DOMAIN"
[ "$CLAIM_GIVEN" = 0 ] || fm_backlog_claim_generation_valid "$CLAIM_GEN" \
  || fail "--claim takes the generation claim printed, c<epoch>.<8 hex digits>, not $CLAIM_GEN"
[ -z "$CLAIM_BY" ] || fm_backlog_claim_operator_valid "$CLAIM_BY" \
  || fail "--by names the operator: cade, t3:<thread id> or claude:<session id>, not $CLAIM_BY"

# The value of the last <flag> in ARGS; fails when the flag is absent.
arg_value() {  # <flag>
  local flag=$1 i=0 value='' found=1
  while [ "$i" -lt "${#ARGS[@]}" ]; do
    case "${ARGS[$i]}" in
      "$flag") i=$((i + 1)); value=${ARGS[$i]:-}; found=0 ;;
      "$flag"=*) value=${ARGS[$i]#"$flag"=}; found=0 ;;
    esac
    i=$((i + 1))
  done
  printf '%s' "$value"
  return "$found"
}

# The body the caller passed with --body or --body-file, into GIVEN_BODY;
# fails when neither was passed.
GIVEN_BODY=
GIVEN_BODY_STDIN=0
given_body() {
  local text file have_text=1 have_file=1
  text=$(arg_value --body) && have_text=0
  file=$(arg_value --body-file) && have_file=0
  [ "$have_text" = 1 ] || [ "$have_file" = 1 ] || fail "pass --body or --body-file, not both"
  if [ "$have_text" = 0 ]; then
    GIVEN_BODY=$text
  elif [ "$have_file" = 0 ]; then
    if [ "$file" = - ]; then
      GIVEN_BODY=$(cat)
      GIVEN_BODY_STDIN=1
    else
      [ -f "$file" ] && [ -r "$file" ] || fail "cannot read --body-file $file"
      GIVEN_BODY=$(cat -- "$file")
    fi
  else
    return 1
  fi
}

# Replace the caller's --body/--body-file with a staged file holding <body>.
OWNER_BODY_FILE=
stage_body() {  # <body>
  local out=() i=0
  OWNER_BODY_FILE=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-tasks-axi-body.XXXXXX") \
    || fail "cannot stage the row body"
  printf '%s' "$1" > "$OWNER_BODY_FILE" || fail "cannot stage the row body"
  while [ "$i" -lt "${#ARGS[@]}" ]; do
    case "${ARGS[$i]}" in
      --body|--body-file) i=$((i + 2)); continue ;;
      --body=*|--body-file=*) i=$((i + 1)); continue ;;
    esac
    out+=("${ARGS[$i]}")
    i=$((i + 1))
  done
  ARGS=(${out[@]+"${out[@]}"} --body-file "$OWNER_BODY_FILE")
}

# On a fleet-tasks home, an add or update that writes a body also sets the
# Fleet Tasks column each of its Due:, Batch: and Asked: lines mirrors
# (due_at, batch_tag, asked_person), so the server and Launchpad read the same
# value. An update sends only a line the write changes from <previous-body>,
# and a line the body lacks leaves its column alone, since Launchpad may have
# set it; `due|batch|asked <id> [<value>|-]` sets or clears its own column
# alone (command_row_field).
# A column the caller passed its own --meta for is left to it. Owner is not
# mirrored: the store derives it from the lane (a needs_you row is arjun's; a
# ready, running, intake, noticed or ideas row the fleet's) and refuses an
# owner edit that disagrees.
fleet_column_of() {  # <due|batch|asked>
  case "$1" in
    due) printf due_at ;;
    batch) printf batch_tag ;;
    asked) printf asked_person ;;
    *) return 1 ;;
  esac
}

add_fleet_columns() {  # <body> [<previous-body>]
  local verb=${ARGS[0]:-} field column value i
  [ "${FM_BACKLOG_AXI_BACKEND:-}" = fleet-tasks ] || return 0
  case "$verb" in add|create|update|edit) ;; *) return 0 ;; esac
  for field in due batch asked; do
    column=$(fleet_column_of "$field")
    value=$(fm_backlog_row_field_of_body "$field" "$1")
    [ -n "$value" ] || continue
    [ "$#" -lt 2 ] || [ "$value" != "$(fm_backlog_row_field_of_body "$field" "$2")" ] || continue
    value=${value%% *}
    for ((i = 0; i + 1 < ${#ARGS[@]}; i++)); do
      [ "${ARGS[$i]}" != --meta ] || case "${ARGS[$((i + 1))]}" in "$column="*) continue 2 ;; esac
    done
    ARGS+=(--meta "$column=$value")
  done
}

# The current read of row <id> into SHOWN_ROW and its decoded body into
# SHOWN_BODY; fails when the row cannot be read.
SHOWN_ROW=
SHOWN_BODY=
# SHOWN_NOT_FOUND tells a row tasks-axi reports missing from a read that failed.
SHOWN_NOT_FOUND=0
shown_body() {  # <id>
  local data status=0
  SHOWN_NOT_FOUND=0
  data=$(fm_backlog_data_absolute "$DATA") || return 1
  SHOWN_ROW=$(fm_backlog_row_show "$data" "$1" --full 2>/dev/null) || status=$?
  if printf '%s\n' "$SHOWN_ROW" | grep -q '^code: NOT_FOUND$'; then
    SHOWN_NOT_FOUND=1
    return 1
  fi
  [ "$status" -eq 0 ] || return 1
  SHOWN_BODY=$(fm_backlog_owner_shown_body "$SHOWN_ROW") || return 1
}

# Whether the row last read by shown_body is held for the captain. A hold past
# its date reads `held: no` but keeps its captain kind and stays his call.
shown_captain_hold() {
  printf '%s\n' "$SHOWN_ROW" | grep -q '^  hold_kind: captain$' \
    && ! printf '%s\n' "$SHOWN_ROW" | grep -q '^  state: done$'
}

refuse_fleet_on_captain_hold() {  # <id>
  fail "$1 is held for the captain, so it waits on him; answer the hold, or re-hold fleet work that comes back on a date with hold --kind future --until, before naming the fleet"
}

# The row-shape refusals described in the header, before anything runs.
guard_row_shape() {
  local kind until reason title i arg
  # A help read writes nothing, so it reaches tasks-axi unchecked.
  for arg in ${ARGS[@]+"${ARGS[@]}"}; do
    case "$arg" in -h|--help) return 0 ;; esac
  done
  case "${ARGS[0]:-}" in
    hold)
      kind=$(arg_value --kind) || kind=
      fm_backlog_hold_kind_valid "$kind" \
        || fail "a hold needs --kind captain (the captain's answer or hands), external (someone else must act), future (nothing until a date) or parked (someday)"
      until=$(arg_value --until) || until=
      reason=$(arg_value --reason) || reason=
      # tasks-axi stores the reason trimmed, so check it trimmed.
      reason=${reason#"${reason%%[![:space:]]*}"}
      case "$reason" in
        "$FM_BACKLOG_CLAIM_REASON_PREFIX"*)
          fail "a hold reason that opens with '$FM_BACKLOG_CLAIM_REASON_PREFIX' reads as a claim; claim a row with: claim <id> --by <operator>"
          ;;
        "$FM_BACKLOG_INTAKE_REASON_PREFIX"*)
          # The noticed queue's intake hold is its own, undated by design.
          [ "${FM_TASKS_AXI_CALLER:-}" = fm-noticed ] \
            || fail "a hold reason that opens with '$FM_BACKLOG_INTAKE_REASON_PREFIX' is the noticed queue's intake hold; file the item with bin/fm-noticed.sh file"
          [ "$kind" = external ] && [ -z "$until" ] \
            || fail "the intake hold is an undated external hold"
          return 0
          ;;
      esac
      if [ -n "$until" ]; then
        fm_backlog_date_valid "$until" || fail "--until must be a YYYY-MM-DD date: $until"
        return 0
      fi
      # No back-on date: a captain call stays live, so its recorded due date
      # is its date. Other kinds need --until, which is what lifts them.
      case "$kind" in
        captain)
          case "${ARGS[1]:-}" in
            ''|-*) ;;
            *)
              if shown_body "${ARGS[1]}" && [ -n "$(fm_backlog_row_field_of_body due "$SHOWN_BODY")" ]; then
                return 0
              fi
              ;;
          esac
          fail "a live captain call goes through bin/fm-captain-hold.sh hold, which needs no date; or pass --until YYYY-MM-DD for when it comes back"
          ;;
        external) fail "an external wait needs its recheck date: pass --until YYYY-MM-DD for when to check on it" ;;
        *) fail "a hold needs its back-on date: pass --until YYYY-MM-DD for when the row comes back" ;;
      esac
      ;;
    add|create)
      for i in 1 2; do
        title=${ARGS[$i]:-}
        case "$title" in -*) break ;; esac
        ! fm_backlog_title_dated "$title" \
          || fail "a title names the next action, not a date: drop the leading date and record it as the hold's --until or the row's --due"
      done
      ;;
    update|edit)
      if title=$(arg_value --title) && fm_backlog_title_dated "$title"; then
        fail "a title names the next action, not a date: drop the leading date and record it as the hold's --until or the row's due date"
      fi
      ;;
  esac
}

# Hold bin/fm-captain-hold.sh's per-task control lock for the rest of this
# command, bounded, so an owner rewrite never replays a body that a
# concurrent hold or answer has just changed.
TASK_LOCK=
AXI_NOTED_OUT=
META_LOCK=
task_lock_secs() {
  local secs=${FM_TASKS_AXI_OWNER_LOCK_SECS:-30}
  case "$secs" in ''|*[!0-9]*) secs=30 ;; esac
  printf '%s' "$secs"
}

task_lock() {  # <id>
  local secs holder
  secs=$(task_lock_secs)
  # shellcheck source=bin/fm-wake-lib.sh disable=SC1091
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  # A caller that already holds this row's lock (bin/fm-noticed.sh's body
  # append, bin/fm-captain-hold.sh) runs this command inside its own critical
  # section, so the write goes ahead under that lock rather than waiting on it.
  holder=$(cat "$STATE/.control-$1.lock/pid" 2>/dev/null || true)
  case "$holder" in
    ''|*[!0-9]*) ;;
    *) if [ "$holder" != "$$" ] && fm_pid_alive "$holder" && fm_pid_descends_from "$$" "$holder"; then return 0; fi ;;
  esac
  fm_lock_acquire_wait_max "$STATE/.control-$1.lock" "$secs" \
    || fail "the control lock for $1 was not freed within ${secs}s (a hold, answer, spawn, or merge on it is still running); retry once it finishes"
  TASK_LOCK="$STATE/.control-$1.lock"
  trap task_unlock EXIT
}

# The per-task record lock bin/fm-spawn.sh holds from before it publishes a
# task record until its dispatch commit has re-read the row, taken after the
# control lock, so a claim and a spawn of one row serialize.
meta_lock() {  # <id>
  local secs path
  secs=$(task_lock_secs)
  path=$(fm_meta_lock_path "$STATE/$1.meta") || fail "cannot name the task record lock for $1"
  fm_lock_acquire_wait_max "$path" "$secs" \
    || fail "the task record lock for $1 was not freed within ${secs}s (a spawn, steer or teardown of it is running); it is not free to claim"
  META_LOCK=$path
}

# Free the locks this command took, newest first; safe to repeat.
task_unlock() {
  [ -z "$META_LOCK" ] || fm_lock_release "$META_LOCK"
  META_LOCK=
  [ -z "$TASK_LOCK" ] || fm_lock_release "$TASK_LOCK"
  TASK_LOCK=
}

# add/create of a captain-owned kind=captain row: hold it for him unless the
# row is closed or already carries a hold of any kind (see the header).
hold_added_captain_row() {  # <tasks-axi add output>
  local id kind arg title
  for arg in ${ARGS[@]+"${ARGS[@]}"}; do
    case "$arg" in -h|--help) return 0 ;; esac
  done
  kind=$(arg_value --kind) || kind=
  [ "$kind" = captain ] && [ "$OWNER" = arjun ] || return 0
  # The row tasks-axi reports it added, wherever the id sat or was minted:
  # `task.id` of an `add --json` result, else its text `ok:` line.
  id=$(printf '%s\n' "$1" | jq -r '.task.id // empty | strings' 2>/dev/null) || id=
  [ -n "$id" ] || id=$(printf '%s\n' "$1" | sed -n -e 's/^ok: added \([^ ]*\) .*/\1/p' -e 's/^ok: add \([^ ]*\) already exists.*/\1/p' | head -1)
  [ -n "$id" ] || { printf 'fm-tasks-axi: could not tell which row this add filed, so it was not held for the captain; hold it with bin/fm-captain-hold.sh hold before anything dispatches it\n' >&2; return 1; }
  shown_body "$id" || { printf 'fm-tasks-axi: %s was added but could not be read to hold it for the captain; hold it with bin/fm-captain-hold.sh hold before anything dispatches it\n' "$id" >&2; return 1; }
  # An idempotent add keeps the stored row, so judge the row as stored;
  # bin/fm-captain-hold.sh repeats this check under the row's control lock.
  printf '%s\n' "$SHOWN_ROW" | grep -q '^  state: done$' && return 0
  printf '%s\n' "$SHOWN_ROW" | grep -q '^  kind: captain$' || return 0
  [ "$(fm_backlog_owner_of_body "$SHOWN_BODY")" = arjun ] || return 0
  printf '%s\n' "$SHOWN_ROW" | grep -Eq '^  held: no$' || return 0
  [ "$(printf '%s\n' "$SHOWN_ROW" | grep -Ec '^  hold_(kind|reason|until): ("-"|-)$')" = 3 ] || return 0
  title=$(fm_backlog_owner_shown_body "$(printf '%s\n' "$SHOWN_ROW" | sed -n 's/^  title: /  body: /p' | head -1)") || title=$id
  FM_CAPTAIN_HOLD_IF_UNHELD_CAPTAIN_ROW=1 "$SCRIPT_DIR/fm-captain-hold.sh" hold "$id" --kind arjun-only \
    --reason "only you can take this step: ${title:-$id}" >/dev/null \
    || { printf 'fm-tasks-axi: %s was added but could not be held for the captain; hold it with bin/fm-captain-hold.sh hold before anything dispatches it\n' "$id" >&2; return 1; }
}

# A new body's own Batch: tag is written like `--batch`, so a bare legacy slug
# is refused unless it is the tag the row already records.
refuse_body_batch() {  # <new-body> <recorded-tag-or-empty>
  local named
  named=$(fm_backlog_row_field_of_body batch "$1")
  [ -z "$named" ] || [ "$named" = "$2" ] || fm_backlog_batch_valid "$named" \
    || fail "the body's Batch: line: $FM_BACKLOG_BATCH_RULE: $named"
}

# add/create: name the owner at filing (see the header), and record any
# --due and --batch lines above it.
prepare_add_owner() {
  local kind recorded body
  kind=$(arg_value --kind) || kind=
  if given_body; then :; else GIVEN_BODY=; fi
  if [ -z "$OWNER" ]; then
    recorded=$(fm_backlog_owner_of_body "$GIVEN_BODY")
    if [ -n "$recorded" ]; then
      OWNER=$recorded
    elif ! OWNER=$(fm_backlog_owner_default "$kind"); then
      fail "a kind=captain row must name its owner: --owner arjun when only the captain can move it, --owner fleet when the fleet does the work and reports to him"
    fi
  fi
  body=$GIVEN_BODY
  if [ "$DOMAIN_GIVEN" = 1 ]; then
    recorded=$(fm_backlog_row_domain_of_body "$body")
    [ -z "$recorded" ] || [ "$recorded" = "$DOMAIN" ] \
      || fail "--domain $DOMAIN disagrees with the body's domain=$recorded line"
    # The flag's domain is the first body line; a matching line elsewhere goes.
    [ -z "$recorded" ] || body=$(printf '%s\n' "$body" | awk '!done && /^[[:space:]]*domain=/ { done = 1; next } { print }')
    body="domain=$DOMAIN${body:+$'\n'$body}"
  fi
  [ "$BATCH_GIVEN" = 1 ] || refuse_body_batch "$body" ''
  [ "$DUE_GIVEN" = 0 ] || body=$(fm_backlog_row_field_body_with due "$body" "$DUE")
  [ "$BATCH_GIVEN" = 0 ] || body=$(fm_backlog_row_field_body_with batch "$body" "$BATCH")
  stage_body "$(fm_backlog_owner_body_with "$body" "$OWNER")"
  add_fleet_columns "$body"
}

# update with a new body: keep the recorded owner, due date, batch tag and
# domain when the new body names none.
prepare_update_owner() {
  local id=${ARGS[1]:-} named recorded='' body field value carried=0
  given_body || return 0
  named=$(fm_backlog_owner_of_body "$GIVEN_BODY")
  body=$GIVEN_BODY
  case "$id" in
    ''|-*) fail "name the row id right after update, so its owner, due date and batch tag can be checked and carried into the new body" ;;
  esac
  # Under the row's control lock, so the fields carried below are the row's
  # current ones and no locked write lands between the read and this write.
  task_lock "$id"
  shown_body "$id" || fail "cannot read $id to check and carry its owner, due date and batch tag into the new body"
  [ "$named" != fleet ] || ! shown_captain_hold || refuse_fleet_on_captain_hold "$id"
  refuse_body_batch "$body" "$(fm_backlog_row_field_of_body batch "$SHOWN_BODY")"
  value=$(fm_backlog_row_field_of_body claimed-by "$body")
  [ -z "$value" ] || [ "$value" = "$(fm_backlog_row_field_of_body claimed-by "$SHOWN_BODY")" ] \
    || fail "a new body may not write a Claimed-by line; claim and release own it"
  [ -n "$named" ] || recorded=$(fm_backlog_owner_of_body "$SHOWN_BODY")
  for field in due batch asked handoff-failed claimed-by; do
    [ -z "$(fm_backlog_row_field_of_body "$field" "$body")" ] || continue
    value=$(fm_backlog_row_field_of_body "$field" "$SHOWN_BODY")
    [ -n "$value" ] || continue
    body=$(fm_backlog_row_field_body_with "$field" "$body" "$value")
    carried=1
  done
  # The recorded domain= line stays the first body line, as add writes it.
  if [ -z "$(fm_backlog_row_domain_of_body "$body")" ]; then
    value=$(fm_backlog_row_domain_of_body "$SHOWN_BODY")
    if [ -n "$value" ]; then
      body="domain=$value"$'\n'"$body"
      carried=1
    fi
  fi
  if [ -z "$recorded" ] && [ "$carried" = 1 ]; then
    recorded=$(fm_backlog_owner_of_body "$body")
  fi
  if [ -n "$recorded" ]; then
    stage_body "$(fm_backlog_owner_body_with "$body" "$recorded")"
  elif [ "$GIVEN_BODY_STDIN" = 1 ] || [ "$carried" = 1 ]; then
    # Standard input is already read, so hand tasks-axi the body as a file.
    stage_body "$body"
  fi
  add_fleet_columns "$body" "$SHOWN_BODY"
}

# The wrapper-only `owner <id> [arjun|fleet]` subcommand.
command_owner() {
  local id=${ARGS[1]:-} want=${ARGS[2]:-} recorded
  case "$id" in ''|-*) fail "usage: owner <id> [arjun|fleet]" ;; esac
  [ "${#ARGS[@]}" -le 3 ] || fail "usage: owner <id> [arjun|fleet]"
  if [ -n "$want" ]; then
    fm_backlog_owner_valid "$want" || fail "owner must be arjun or fleet, not $want"
    task_lock "$id"
  fi
  shown_body "$id" || fail "no backlog row $id in this home"
  recorded=$(fm_backlog_owner_of_body "$SHOWN_BODY")
  if [ -z "$want" ]; then
    printf '%s\n' "${recorded:--}"
    return 0
  fi
  [ "$want" != fleet ] || ! shown_captain_hold || refuse_fleet_on_captain_hold "$id"
  if [ "$recorded" = "$want" ]; then
    printf 'ok: owner %s already %s\n' "$id" "$want"
    return 0
  fi
  ARGS=(update "$id")
  stage_body "$(fm_backlog_owner_body_with "$SHOWN_BODY" "$want")"
  if ! axi_write "${ARGS[@]}" >/dev/null; then
    rm -f -- "$OWNER_BODY_FILE"
    fail "could not record owner $want on $id"
  fi
  rm -f -- "$OWNER_BODY_FILE"
  printf 'ok: owner %s -> %s\n' "$id" "$want"
}

# The wrapper-only `due <id> [YYYY-MM-DD|-]`, `batch <id> [<tag>|-]`,
# `asked <id> [<value>|-]` and `handoff-failed <id> [<note>|-]` subcommands;
# command_asked builds asked's value.
command_row_field() {  # <due|batch|asked|handoff-failed>
  local field=$1 id=${ARGS[1]:-} want=${ARGS[2]:-} recorded body owner
  case "$id" in ''|-*) fail "usage: $field <id> [value|-]" ;; esac
  [ "${#ARGS[@]}" -le 3 ] || fail "usage: $field <id> [value|-]"
  if [ -n "$want" ] && [ "$want" != - ]; then
    case "$field" in
      due) fm_backlog_date_valid "$want" || fail "a due date must be YYYY-MM-DD: $want" ;;
      batch) fm_backlog_batch_valid "$want" \
        || fail "$FM_BACKLOG_BATCH_RULE: $want" ;;
      asked) fm_backlog_asked_valid "$want" \
        || fail "an ask names sapna or sunita, its date and an optional ref of letters, digits, dots, dashes and underscores: $want" ;;
      handoff-failed) case "$want" in *$'\n'*|*$'\r'*) fail "a handoff failure note is one line" ;; esac ;;
    esac
  fi
  [ -z "$want" ] || task_lock "$id"
  shown_body "$id" || fail "no backlog row $id in this home"
  recorded=$(fm_backlog_row_field_of_body "$field" "$SHOWN_BODY")
  if [ -z "$want" ]; then
    printf '%s\n' "${recorded:--}"
    return 0
  fi
  [ "$want" != - ] || want=
  if [ "$recorded" = "$want" ]; then
    # The body agrees; on a fleet-tasks home the column may still lag it
    # (a body written before it was mirrored, or set in Launchpad), so set it.
    if [ "${FM_BACKLOG_AXI_BACKEND:-}" = fleet-tasks ] && column=$(fleet_column_of "$field"); then
      axi_write update "$id" --meta "$column=${want%% *}" >/dev/null || fail "could not record $field ${want:--} on $id"
    fi
    printf 'ok: %s %s already %s\n' "$field" "$id" "${want:--}"
    return 0
  fi
  body=$(fm_backlog_row_field_body_with "$field" "$SHOWN_BODY" "$want")
  owner=$(fm_backlog_owner_of_body "$SHOWN_BODY")
  [ -z "$owner" ] || body=$(fm_backlog_owner_body_with "$body" "$owner")
  ARGS=(update "$id")
  stage_body "$body"
  # Its own column only; an empty value clears it.
  if [ "${FM_BACKLOG_AXI_BACKEND:-}" = fleet-tasks ] && column=$(fleet_column_of "$field"); then
    ARGS+=(--meta "$column=${want%% *}")
  fi
  if ! axi_write "${ARGS[@]}" >/dev/null; then
    rm -f -- "$OWNER_BODY_FILE"
    fail "could not record $field ${want:--} on $id"
  fi
  rm -f -- "$OWNER_BODY_FILE"
  printf 'ok: %s %s -> %s\n' "$field" "$id" "${want:--}"
}

# `asked <id> [sapna|sunita [<ref>]|-]` (see the header): today's date goes on
# a new ask, and the recorded date stays when the person and ref are the same.
command_asked() {
  local id=${ARGS[1]:-} person=${ARGS[2]:-} ref=${ARGS[3]:-} recorded r_person r_ref
  case "$id" in ''|-*) fail "usage: asked <id> [sapna|sunita [<ref>]|-]" ;; esac
  [ "${#ARGS[@]}" -le 4 ] || fail "usage: asked <id> [sapna|sunita [<ref>]|-]"
  case "$person" in
    ''|-) [ -z "$ref" ] || fail "usage: asked <id> [sapna|sunita [<ref>]|-]"; command_row_field asked; return ;;
    sapna|sunita) ;;
    *) fail "an ask names one of: $FM_BACKLOG_ASK_PEOPLE, not $person" ;;
  esac
  shown_body "$id" || fail "no backlog row $id in this home"
  recorded=$(fm_backlog_row_field_of_body asked "$SHOWN_BODY")
  read -r r_person _ r_ref <<<"$recorded"
  if [ -n "$recorded" ] && [ "$r_person" = "$person" ] && [ "$r_ref" = "$ref" ]; then
    # As in command_row_field: a fleet-tasks column may lag the body.
    if [ "${FM_BACKLOG_AXI_BACKEND:-}" = fleet-tasks ]; then
      axi_write update "$id" --meta "asked_person=$person" >/dev/null || fail "could not record asked $recorded on $id"
    fi
    printf 'ok: asked %s already %s\n' "$id" "$recorded"
    return 0
  fi
  ARGS=(asked "$id" "$person $(date -u +%Y-%m-%d)${ref:+ $ref}")
  command_row_field asked
}

# The `Asked:` value and title of the row a close names, read before the close
# so a removal still settles; both empty when it carries none or is unreadable.
CLOSE_ASKED=
CLOSE_TITLE=
read_close_asked() {
  CLOSE_ASKED=
  CLOSE_TITLE=
  [ "${FM_HANDOFF_CLOSE_REPLY:-}" != skip ] || return 0
  close_args || return 0
  [ -n "$CLOSE_ID" ] || return 0
  shown_body "$CLOSE_ID" 2>/dev/null || return 0
  CLOSE_ASKED=$(fm_backlog_row_field_of_body asked "$SHOWN_BODY")
  [ -n "$CLOSE_ASKED" ] || return 0
  CLOSE_TITLE=$(fm_backlog_owner_shown_body "$(printf '%s\n' "$SHOWN_ROW" | sed -n 's/^  title: /  body: /p' | head -1)") \
    || CLOSE_TITLE=$CLOSE_ID
}

# After the close landed: settle the row's ask through bin/fm-asks.sh.
settle_close_ask() {  # <verb>
  local how="done"
  [ -n "$CLOSE_ASKED" ] || return 0
  local -a flags=(--asked "$CLOSE_ASKED" --title "${CLOSE_TITLE:-$CLOSE_ID}")
  case "$1" in rm|delete) how=removed; flags+=(--reason "$REASON") ;; esac
  if [ "${FM_HANDOFF_CLOSE_REPLY:-}" = removed ]; then
    how=removed
    flags+=(--reason "${REASON:-$CLOSE_NOTE}")
  elif [ "$how" = "done" ]; then
    flags+=(${CLOSE_FLAGS[@]+"${CLOSE_FLAGS[@]}"})
  fi
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$SCRIPT_DIR/fm-asks.sh" settle "$CLOSE_ID" "$how" "${flags[@]}" >&2 \
    || printf 'fm-tasks-axi: %s %s landed, but its ask was not settled; see the line above\n' "$1" "$CLOSE_ID" >&2
  return 0
}

# Shared writes and claims (see the header). One field of the row last read by
# shown_body, its hold reason decoded, with quotes and tasks-axi's `-` dropped.
shown_value() {  # <field>
  local value
  value=$(printf '%s\n' "$SHOWN_ROW" | fm_hold_reason_decode_stream 2>/dev/null \
    | sed -n "s/^  $1: //p" | head -1)
  case "$value" in '"'*) value=$(printf '%s' "$value" | jq -r . 2>/dev/null) || value= ;; esac
  [ "$value" != - ] || value=
  printf '%s' "$value"
}

# The live claim of the row last read by shown_body, as
# `<operator> <utc> <generation>`; fails when it holds none.
shown_claim() {
  fm_backlog_claim_live "$(shown_value state)" "$(shown_value hold_kind)" \
    "$(shown_value hold_reason)" "$SHOWN_BODY"
}

# Whether the row last read by shown_body is a secondmate forwarding row
# (bin/fm-backlog-row-lib.sh owns the record). Another backend's row, such as
# a Fleet Tasks forwarding row bin/fm-backlog-handoff.sh converted in place,
# is checked from its shown body, set out as a one-row backlog for that reader.
shown_forwarding_row() {  # <id>
  local one status=0
  if [ -n "$FM_BACKLOG_AXI_FILE" ]; then
    fm_backlog_forwarding_row "$FM_BACKLOG_AXI_FILE" "$1" >/dev/null
    return
  fi
  one=$(mktemp "${TMPDIR:-/tmp}/fm-tasks-axi-row.XXXXXX") || return 1
  { printf -- '- [ ] %s - row\n' "$1"; printf '%s\n' "$SHOWN_BODY" | sed 's/^/  /'; } > "$one"
  fm_backlog_forwarding_row "$one" "$1" >/dev/null || status=$?
  rm -f -- "$one"
  return "$status"
}

# Whether this write comes from a script that owns closing or lifting a
# captain-held or forwarding row (see the header).
sanctioned_caller() {
  case "${FM_TASKS_AXI_CALLER:-}" in
    fm-captain-hold|fm-inbox|fm-noticed) return 0 ;;
  esac
  return 1
}

# Refuse <verb> on a claimed row unless it names the claim's generation; a
# claim's own close also needs its PR or report link (see the header).
CLAIM_CLOSE=
refuse_claim_mismatch() {  # <verb> <id> <live claim>
  local verb=$1 id=$2 claim=$3 operator at generation
  read -r operator at generation <<<"$claim"
  case "$verb" in
    unhold) fail "$id is claimed by $operator; its claim ends with: release $id --claim <generation>" ;;
    hold) fail "$id is claimed by $operator; release the claim (release $id --claim <generation>) before holding it" ;;
    start) fail "$id is claimed by $operator; it is that operator's work, not the helm's to start" ;;
  esac
  [ "$CLAIM_GIVEN" = 1 ] \
    || fail "$id is claimed by $operator since $at; $verb it with --claim <generation> from that claim, or leave it to that operator"
  [ "$CLAIM_GEN" = "$generation" ] \
    || fail "$id is claimed by $operator under generation $generation since $at; --claim $CLAIM_GEN names an earlier claim, so this session no longer holds it"
  case "$verb" in
    done|close)
      arg_value --pr >/dev/null || arg_value --report >/dev/null \
        || fail "a claim closes with its result: pass --pr <url> or --report <path>, since no teardown will record it"
      CLAIM_CLOSE=$id
      ;;
  esac
}

# GUARD_READ is 1 once guard_shared_write has read the row under its lock.
GUARD_READ=0
# done, close, hold, unhold, start, rm and delete: take the row's control lock, then
# refuse what the header lists. A help read and a missing id pass to tasks-axi.
guard_shared_write() {  # <verb>
  local verb=$1 id=${ARGS[1]:-} arg claim
  for arg in ${ARGS[@]+"${ARGS[@]}"}; do
    case "$arg" in -h|--help) return 0 ;; esac
  done
  case "$id" in
    '') return 0 ;;
    -*) fail "put the task id right after $verb (as in: $verb <id> [flags]), so the row it writes is the row it checks" ;;
  esac
  task_lock "$id"
  # A row tasks-axi reports missing is its own refusal (or, for a close, a
  # row retention archived), so it passes; a row it could not read is not
  # checked, so nothing is written.
  if ! shown_body "$id"; then
    [ "$SHOWN_NOT_FOUND" = 1 ] && return 0
    fail "could not read $id to check it before $verb, so nothing was written; try again"
  fi
  GUARD_READ=1
  if claim=$(shown_claim); then
    refuse_claim_mismatch "$verb" "$id" "$claim"
  elif [ "$CLAIM_GIVEN" = 1 ]; then
    fail "$id holds no live claim, so --claim $CLAIM_GEN names none; drop --claim"
  fi
  case "$verb" in
    done|close|unhold) ;;
    *) return 0 ;;
  esac
  sanctioned_caller && return 0
  if shown_captain_hold; then
    fail "$id is held for the captain; it closes or lifts only through bin/fm-captain-hold.sh (answer, or answer --release) with his own words"
  fi
  if [ "$(shown_value state)" != "done" ] \
    && fm_backlog_intake_hold "$(shown_value hold_kind)" "$(shown_value hold_reason)" "$(shown_value hold_until)"; then
    fail "$id waits in intake for the captain's Monday triage; it closes or lifts only through bin/fm-noticed.sh (answer with his words, or close --evidence \"same as <id>\" for a duplicate)"
  fi
  if shown_forwarding_row "$id"; then
    fail "$id is a forwarding row for work handed to a secondmate; it closes when the secondmate reports its outcome (bin/fm-inbox.sh close-handed-off)"
  fi
  return 0
}

# Run one tasks-axi write with the backlog-lock retry.
axi_write() {
  fm_tasks_axi_retry_locked tasks-axi "$@"
}

# A close or release of a row whose fleet-tasks claim this home keeps (a
# dispatch, or this wrapper's `start`) carries its generation and retires the
# record once it lands (FLEET TASKS CLAIMS in bin/fm-backlog-transition-lib.sh).
# A generation the caller set is used as given, and a help request writes
# nothing, so it keeps the record. A claim the store reports lost is dropped
# and the call retried without it. Prints the last attempt's output.
axi_write_claimed() {  # <id> <tasks-axi args...>
  local id=$1 arg status=0
  shift
  case "$id" in ''|-*|*[!A-Za-z0-9._-]*) axi_write "$@"; return ;; esac
  for arg in "$@"; do
    case "$arg" in -h|--help) axi_write "$@"; return ;; esac
  done
  if [ "${FM_BACKLOG_AXI_BACKEND:-}" != fleet-tasks ] || [ -n "${TASKS_AXI_FLEET_TASKS_CLAIM:-}" ]; then
    axi_write "$@"
    return
  fi
  AXI_NOTED_OUT=
  fm_backlog_with_ft_claim "$STATE" "$id" axi_write_noted "$@" || status=$?
  [ -z "$AXI_NOTED_OUT" ] || printf '%s\n' "$AXI_NOTED_OUT"
  return "$status"
}

# axi_write with its output held in AXI_NOTED_OUT and its refusal (tasks-axi
# prints it on stdout) in FM_BACKLOG_TRANSITION_ERROR, for the lost-claim retry.
axi_write_noted() {  # <tasks-axi args...>
  local status=0
  AXI_NOTED_OUT=$(axi_write "$@") || status=$?
  FM_BACKLOG_TRANSITION_ERROR=
  [ "$status" -eq 0 ] || FM_BACKLOG_TRANSITION_ERROR=$(printf '%s\n' "$AXI_NOTED_OUT" | sed -n '1p')
  return "$status"
}

# Keep a fresh claim's generation from a `start`'s text or --json output.
keep_started_claim() {  # <id> <start output>
  local generation
  case "$1" in ''|-*|*[!A-Za-z0-9._-]*) return 0 ;; esac
  generation=$(printf '%s\n' "$2" | jq -r '.task.meta.claim.generation // empty | strings' 2>/dev/null) || generation=
  case "$generation" in
    '') fm_backlog_ft_claim_keep "$STATE" "$1" "$2" ;;
    *[!A-Za-z0-9._-]*) ;;
    *) [ "${#generation}" -gt 200 ] || fm_backlog_ft_claim_write "$STATE" "$1" "$generation" ;;
  esac
}

# Whether the row last read by shown_body is one only the helm may take; prints
# why. See the header's claim section for the list.
helm_only_why() {  # <id>
  local id=$1 kind owner pattern
  if [ -e "$STATE/$id.meta" ] || [ -L "$STATE/$id.meta" ]; then
    printf 'it has a live task record (state/%s.meta): a helm worker owns it' "$id"; return 0
  fi
  if [ -e "$STATE/$id.backlog-close" ] || [ -L "$STATE/$id.backlog-close" ]; then
    printf 'a helm close of it is pending (state/%s.backlog-close)' "$id"; return 0
  fi
  if [ "$(shown_value hold_kind)" = captain ]; then
    printf 'it is held for the captain'; return 0
  fi
  if shown_forwarding_row "$id"; then
    printf 'it is a forwarding row for work handed to a secondmate'; return 0
  fi
  owner=$(fm_backlog_owner_of_body "$SHOWN_BODY")
  if [ "$owner" = arjun ]; then
    printf 'its next move is the captain'"'"'s (Owner: arjun)'; return 0
  fi
  kind=$(shown_value kind)
  case " $FM_BACKLOG_CLAIM_KINDS " in
    *" $kind "*) ;;
    *) printf 'its kind is %s; a claim takes only a %s row' "${kind:-unset}" "$(printf '%s' "$FM_BACKLOG_CLAIM_KINDS" | sed 's/ /, /g')"; return 0 ;;
  esac
  case "$id" in
    noticed-kept-checkout-*) printf 'it is a kept checkout only the helm may discard'; return 0 ;;
  esac
  if printf '%s\n' "$SHOWN_BODY" | grep -Eq '^[[:space:]]*Helm-only:'; then
    printf 'its Helm-only: line keeps it for the helm'; return 0
  fi
  if [ -f "$CONFIG/claim-helm-only" ]; then
    while IFS= read -r pattern || [ -n "$pattern" ]; do
      pattern=$(printf '%s' "$pattern" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
      case "$pattern" in ''|'#'*) continue ;; esac
      # shellcheck disable=SC2254  # the line is a glob on purpose
      case "$id" in $pattern) printf 'config/claim-helm-only keeps ids matching %s for the helm' "$pattern"; return 0 ;; esac
    done < "$CONFIG/claim-helm-only"
  fi
  return 1
}

# Print one claim result, as text or with --json as an object.
CLAIM_JSON=0
print_claim() {  # <verb: claimed|released|already> <id> <operator> <at> <generation>
  if [ "$CLAIM_JSON" = 1 ]; then
    jq -n --arg action "$1" --arg id "$2" --arg by "$3" --arg at "$4" --arg generation "$5" \
      '{ok: true, action: $action, id: $id, claim: {by: $by, at: $at, generation: $generation}}'
    return
  fi
  case "$1" in
    claimed) printf 'ok: claimed %s by %s at %s generation %s\n' "$2" "$3" "$4" "$5" ;;
    already) printf 'ok: %s already claimed by %s at %s generation %s\n' "$2" "$3" "$4" "$5" ;;
    released) printf 'ok: released %s (claimed by %s, generation %s)\n' "$2" "$3" "$5" ;;
  esac
}

# Write <body> as row <id>'s body, keeping its recorded owner line last.
write_body() {  # <id> <body>
  local owner body=$2
  owner=$(fm_backlog_owner_of_body "$body")
  [ -z "$owner" ] || body=$(fm_backlog_owner_body_with "$body" "$owner")
  ARGS=(update "$1")
  stage_body "$body"
  if ! axi_write "${ARGS[@]}" >/dev/null; then
    rm -f -- "$OWNER_BODY_FILE"
    return 1
  fi
  rm -f -- "$OWNER_BODY_FILE"
}

# The wrapper-only `claim <id> --by <operator> [--json]` subcommand.
command_claim() {
  local id=${ARGS[1]:-} claim operator at generation state why body
  case "$id" in ''|-*) fail "usage: claim <id> --by <operator> [--json]" ;; esac
  [[ "$id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || fail "a row id is letters, digits, dots, dashes and underscores: $id"
  [ -n "$CLAIM_BY" ] || fail "claim needs --by <operator>: cade, t3:<thread id> or claude:<session id>"
  for why in "${ARGS[@]:2}"; do
    [ "$why" = --json ] || fail "usage: claim <id> --by <operator> [--json]"
    CLAIM_JSON=1
  done
  task_lock "$id"
  meta_lock "$id"
  shown_body "$id" || fail "no backlog row $id in this home"
  if claim=$(shown_claim); then
    read -r operator at generation <<<"$claim"
    [ "$operator" = "$CLAIM_BY" ] \
      || fail "$id is already claimed by $operator since $at; it is that operator's until it is released"
    print_claim already "$id" "$operator" "$at" "$generation"
    return 0
  fi
  state=$(shown_value state)
  case "$state" in
    queued) ;;
    in_flight) fail "$id is in flight: the helm or a worker has it" ;;
    done) fail "$id is closed" ;;
    *) fail "$id is in state ${state:-unknown}, not queued" ;;
  esac
  if why=$(helm_only_why "$id"); then
    fail "$id is not open to a claim: $why"
  fi
  [ "$(shown_value held)" = no ] \
    || fail "$id is held ($(shown_value hold_kind): $(shown_value hold_reason)); it is not ready work to claim"
  [ "$(shown_value blocked)" = no ] || fail "$id waits on a blocker ($(shown_value blocked_by)); it is not ready work to claim"
  generation=$(fm_backlog_claim_generation_new)
  at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  # The hold first, because it is what keeps a spawn off the row; the line
  # after it, and the hold lifted again if the line cannot be written.
  axi_write hold "$id" --kind external --reason "$FM_BACKLOG_CLAIM_REASON_PREFIX$CLAIM_BY" >/dev/null \
    || fail "could not hold $id for the claim"
  body=$(fm_backlog_row_field_body_with claimed-by "$SHOWN_BODY" "$CLAIM_BY $at $generation")
  if ! write_body "$id" "$body"; then
    axi_write unhold "$id" >/dev/null \
      || fail "could not record the claim on $id, and its claim hold stayed; lift it with: tasks-axi unhold $id"
    fail "could not record the claim on $id; nothing changed"
  fi
  print_claim claimed "$id" "$CLAIM_BY" "$at" "$generation"
}

# The wrapper-only `release <id> --claim <generation> [--json]` subcommand.
command_release() {
  local id=${ARGS[1]:-} claim operator at generation arg body
  case "$id" in ''|-*) fail "usage: release <id> --claim <generation> [--json]" ;; esac
  for arg in "${ARGS[@]:2}"; do
    [ "$arg" = --json ] || fail "usage: release <id> --claim <generation> [--json]"
    CLAIM_JSON=1
  done
  [ "$CLAIM_GIVEN" = 1 ] || fail "release needs --claim <generation>, the one claim printed"
  task_lock "$id"
  shown_body "$id" || fail "no backlog row $id in this home"
  claim=$(shown_claim) || fail "$id holds no live claim"
  refuse_claim_mismatch release "$id" "$claim"
  read -r operator at generation <<<"$claim"
  axi_write unhold "$id" >/dev/null || fail "could not lift the claim hold on $id"
  body=$(fm_backlog_row_field_body_with claimed-by "$SHOWN_BODY" '')
  write_body "$id" "$body" \
    || printf 'fm-tasks-axi: %s is released, but its Claimed-by line stayed; with no claim hold it reads as no claim\n' "$id" >&2
  print_claim released "$id" "$operator" "$at" "$generation"
}

# The wrapper-only `apply <file> [--check]` subcommand (see the header).
# The shape refusals of the whole file, one line each; nothing when it is sound.
# shellcheck disable=SC2016  # a jq program, expanded by jq
APPLY_SHAPE_JQ='
  def row_errors($n):
    if type != "object" then "row \($n): a row must be a JSON object"
    else
      ((keys - ["id", "add", "title", "batch", "hold", "ask"])[] | "row \($n): unknown field \(.)"),
      (if (.id | type) != "string" or .id == "" then "row \($n): id must be a non-empty string" else empty end),
      (if (keys - ["id"]) == [] then "row \($n): names no field to set" else empty end),
      (("title", "batch", "ask") as $k
        | select(has($k) and (.[$k] | type) != "string") | "row \($n): \($k) must be a string"),
      (if has("add") then
         if (.add | type) != "object" then "row \($n): add must be a JSON object"
         else
           ((.add | keys - ["kind", "repo", "title", "body-file", "blocked-by"])[] | "row \($n): unknown add field \(.)"),
           (("kind", "title") as $k | select(.add | has($k) | not) | "row \($n): add needs \($k)"),
           (("kind", "repo", "title", "body-file") as $k
             | select(.add | has($k)) | .add[$k]
             | if type != "string" then "row \($n): add.\($k) must be a string"
               elif . == "" then "row \($n): add.\($k) is empty"
               else empty end),
           (if (.add | has("blocked-by")) and ([.add["blocked-by"]] | flatten
                | (length == 0) or any(type != "string" or . == "")) then
              "row \($n): add.blocked-by must be an id or a non-empty array of ids"
            elif (.add | has("blocked-by")) and ([.add["blocked-by"]] | flatten | length != (unique | length)) then
              "row \($n): add.blocked-by names an id more than once"
            else empty end),
           (if has("title") then "row \($n): give an added row its title as add.title" else empty end)
         end
       else empty end),
      (if has("hold") then
         if (.hold | type) != "object" then "row \($n): hold must be a JSON object"
         else
           ((.hold | keys - ["kind", "until", "reason", "call"])[] | "row \($n): unknown hold field \(.)"),
           (("kind", "until", "reason", "call") as $k
             | select((.hold | has($k)) and (.hold[$k] | type) != "string") | "row \($n): hold.\($k) must be a string")
         end
       else empty end),
      (if [.. | strings | select(test("[\r\n  ]"))] != [] then "row \($n): a value spans more than one line" else empty end),
      (if [.. | strings | select(test("\u0000"))] != [] then "row \($n): a value holds a NUL byte" else empty end)
    end;
  if length != 1 or (.[0] | type) != "array" then "the file must hold one JSON array of rows"
  elif (.[0] | length) == 0 then "the file holds no rows"
  else
    .[0]
    | (to_entries[] | .key as $i | .value | row_errors($i + 1)),
      # An id names one row, except that rows after the one adding it may shape it.
      ([to_entries[] | select(.value | type == "object") | select(.value.id | type == "string")
        | {n: .key, id: .value.id, add: (.value | has("add"))}]
       | group_by(.id)[] | select(length > 1) | sort_by(.n)
       | select((.[0].add | not) or any(.[1:][]; .add))
       | "id \(.[0].id) is named by more than one row"
         + (if any(.[]; .add) then "; only its first row may add it" else "" end))
  end'

# One field of row <index>: prints `+<value>` when the row sets it, nothing
# when it does not.
apply_get() {  # <file> <index> <jq path, such as .title or .hold.kind>
  jq -r --argjson i "$2" ".[\$i] | ($3) as \$v | if \$v == null then empty else \"+\" + \$v end" "$1"
}

# Run a backlog command as the caller did, from the caller's directory with
# the caller's home, for one field of `apply`; prints its output on failure.
apply_run() {  # <command> [args...]
  local out
  if out=$(cd "$CALLER_DIR" && "$@" 2>&1); then
    return 0
  fi
  printf '%s' "$out" | tr '\n' ' '
  return 1
}

# The kind, reversible or arjun-only, that the captain hold of the row last read
# by shown_body records on its reason (bin/fm-captain-hold.sh owns that
# prefix); fails when the row has no captain hold or its reason no kind.
shown_call_kind() {
  local kind
  printf '%s\n' "$SHOWN_ROW" | grep -q '^  hold_kind: captain$' || return 1
  kind=$(printf '%s\n' "$SHOWN_ROW" | fm_hold_reason_decode_stream 2>/dev/null \
    | grep -E '^  hold_reason: "?\[(reversible|arjun-only)[];]' | head -1 | grep -oE 'reversible|arjun-only' | head -1)
  [ -n "$kind" ] && printf '%s\n' "$kind"
}

# Whether tasks-axi takes <title> as a title, asked of tasks-axi itself on a
# scratch markdown backlog so its own title rules decide; prints its refusal.
apply_title_probe() {  # <title>
  local probe=$APPLY_SCRATCH/probe out
  if [ ! -f "$probe/backlog.md" ]; then
    if ! { mkdir -p "$probe" && printf '## In flight\n\n## Queued\n\n## Done\n' > "$probe/backlog.md" \
      && (cd "$probe" && unset TASKS_AXI_FILE TASKS_AXI_BACKEND \
        && tasks-axi add title-probe probe --backend markdown --file "$probe/backlog.md" >/dev/null); }; then
      printf 'the title check could not start'
      return 1
    fi
  fi
  out=$(cd "$probe" && unset TASKS_AXI_FILE TASKS_AXI_BACKEND \
    && tasks-axi update title-probe --title="$1" --backend markdown --file "$probe/backlog.md" 2>&1) && return 0
  printf '%s' "$out" | sed -n 's/^error: //p' | head -1
  return 1
}

# One refused field of the row command_apply is checking (its n and id).
apply_refuse() {  # <why>
  printf 'refused: row %s (%s): %s\n' "$n" "$id" "$*" >&2
  refused=$((refused + 1))
}

# Whether row <id> is known to be absent: only tasks-axi's NOT_FOUND says so,
# so a read that fails otherwise never lets an add through.
apply_row_absent() {  # <id>
  local data out
  data=$(fm_backlog_data_absolute "$DATA") || return 1
  out=$(fm_backlog_row_show "$data" "$1" --full 2>/dev/null)
  printf '%s\n' "$out" | grep -q '^code: NOT_FOUND$'
}

# The ids an entry's add.blocked-by names, one per line.
apply_blockers() {  # <file> <index>
  jq -r --argjson i "$2" '.[$i].add["blocked-by"] // empty | if type == "array" then .[] else . end' "$1"
}

# Whether tasks-axi files <id> with this title, kind, repo and body, asked of
# tasks-axi itself on a scratch markdown backlog; prints its refusal.
apply_add_probe() {  # <id> <title> <kind> <repo> <body-file>
  local probe=$APPLY_SCRATCH/adds out
  local -a args=(add "$1" "$2" --kind "$3")
  [ -z "$4" ] || args+=(--repo "$4")
  [ -z "$5" ] || args+=(--body-file "$5")
  if [ ! -f "$probe/backlog.md" ]; then
    if ! { mkdir -p "$probe" && printf '## In flight\n\n## Queued\n\n## Done\n' > "$probe/backlog.md"; }; then
      printf 'the add check could not start'
      return 1
    fi
  fi
  out=$(cd "$probe" && unset TASKS_AXI_FILE TASKS_AXI_BACKEND \
    && tasks-axi "${args[@]}" --backend markdown --file "$probe/backlog.md" 2>&1)
  printf '%s\n' "$out" | grep -qF "ok: added $1 " && return 0
  printf '%s' "$out" | sed -n 's/^error: //p' | head -1
  return 1
}

# This home's registered project names (data/projects.md), one per line.
apply_repos() {
  local data
  data=$(fm_backlog_data_absolute "$DATA") || return 1
  FM_DATA_OVERRIDE="$data" "$SCRIPT_DIR/fm-project-mode.sh" --postures | cut -f1
}

# Check the add of entry <index> (its n and id), staging its body file as
# $APPLY_SCRATCH/body-<n>; plans it when every field holds.
apply_check_add() {  # <file> <index> <source dir>
  local kind title repo body staged='' blocker blockers out before=$refused
  kind=$(apply_get "$1" "$2" .add.kind); kind=${kind#+}
  title=$(apply_get "$1" "$2" .add.title); title=${title#+}
  repo=$(apply_get "$1" "$2" .add.repo); repo=${repo#+}
  body=$(apply_get "$1" "$2" '.add["body-file"]'); body=${body#+}
  blockers=$(apply_blockers "$1" "$2")
  case "$kind" in
    captain) apply_refuse "add files no captain call: file it with bin/fm-captain-hold.sh hold, or add another kind with a hold of kind captain" ;;
    public-followup) apply_refuse "a public-followup row is filed only through tasks-axi public-followup" ;;
    *) fm_backlog_row_kind_valid "$kind" \
      || apply_refuse "add.kind must be one of: $(printf '%s' "$FM_BACKLOG_ROW_KINDS" | tr ' ' '\n' | grep -vxE 'captain|public-followup' | paste -sd, -) (not $kind)" ;;
  esac
  if [ -n "$repo" ]; then
    [ -n "$APPLY_REPOS" ] || APPLY_REPOS=$(apply_repos) || APPLY_REPOS=
    printf '%s\n' "$APPLY_REPOS" | grep -qxF -- "$repo" \
      || apply_refuse "add.repo must be a project in this home's data/projects.md, not $repo"
  fi
  if [ -z "$title" ]; then apply_refuse "add.title is empty"
  elif [ "${title:0:1}" = - ]; then apply_refuse "add.title must not begin with -"
  elif fm_backlog_title_dated "$title"; then apply_refuse "a title names the next action, not a date"
  fi
  if [ -n "$body" ]; then
    case "$body" in /*) ;; *) body=$3/$body ;; esac
    if [ ! -f "$body" ] || [ ! -r "$body" ]; then
      apply_refuse "cannot read add.body-file $body"
    elif ! cp -- "$body" "$APPLY_SCRATCH/body-$n"; then
      apply_refuse "cannot stage add.body-file $body"
    else
      staged=$APPLY_SCRATCH/body-$n
      out=$(fm_backlog_row_field_of_body batch "$(cat -- "$staged")")
      [ -z "$out" ] || fm_backlog_batch_valid "$out" \
        || apply_refuse "the body's Batch: line: $FM_BACKLOG_BATCH_RULE: $out"
    fi
  fi
  while IFS= read -r blocker; do
    [ -n "$blocker" ] || continue
    case " $added_ids " in *" $blocker "*) continue ;; esac
    if ! [[ "$blocker" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || ! shown_body "$blocker"; then
      apply_refuse "add.blocked-by $blocker is neither a backlog row in this home nor added by an earlier row"
    fi
  done <<< "$blockers"
  [ "$refused" = "$before" ] || return 0
  if ! out=$(apply_add_probe "$id" "$title" "$kind" "$repo" "$staged"); then
    apply_refuse "tasks-axi refuses this add: $out"
    return 0
  fi
  plan+=("$id add: $kind${repo:+ in $repo} - $title${blockers:+ (blocked by $(printf '%s\n' "$blockers" | paste -sd, -))}")
}

command_apply() {
  local file=${ARGS[1]:-} check=0 shape count i n id title batch ask hold kind until reason call out
  local has_title has_batch has_ask has_hold has_add refused=0 changes=0 failed=0 field status
  local added_ids='' failed_adds='' row_open virtual held akind arepo atitle ablocker
  local -a aargs=()
  local -a plan=() row_ids=() cargs=()
  case "${ARGS[2]:-}" in
    '') ;;
    --check) check=1 ;;
    *) fail "usage: apply <file> [--check]" ;;
  esac
  [ "${#ARGS[@]}" -le 3 ] || fail "usage: apply <file> [--check]"
  case "$file" in ''|-*) fail "usage: apply <file> [--check]" ;; esac
  file=$(absolute_from_caller "$file")
  [ -f "$file" ] && [ -r "$file" ] || fail "cannot read the apply file $file"
  command -v jq >/dev/null 2>&1 || fail "apply needs jq on PATH"
  # Check and write from one copy of the list and of each body file, so an
  # edit mid-run applies nothing unchecked; the scratch backlogs beside them
  # are apply_title_probe's and apply_add_probe's.
  APPLY_SCRATCH=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-tasks-axi-apply.XXXXXX") || fail "cannot stage the apply file"
  trap 'rm -rf -- "$APPLY_SCRATCH"' EXIT
  cp -- "$file" "$APPLY_SCRATCH/list.json" || fail "cannot stage the apply file $file"
  local source=$file
  file=$APPLY_SCRATCH/list.json
  shape=$(jq -rs "$APPLY_SHAPE_JQ" "$file" 2>&1) || fail "the apply file is not JSON: $(printf '%s' "$shape" | head -1)"
  if [ -n "$shape" ]; then
    printf '%s\n' "$shape" | sed 's/^/refused: /' >&2
    fail "apply refused the file; nothing was changed"
  fi
  count=$(jq 'length' "$file")
  # Every field each row sets, checked against the row as stored, or as an
  # earlier entry adds it, before any write.
  APPLY_REPOS=
  i=0
  while [ "$i" -lt "$count" ]; do
    n=$((i + 1))
    id=$(apply_get "$file" "$i" .id); id=${id#+}
    row_ids+=("$id")
    title=$(apply_get "$file" "$i" .title); has_title=${title:0:1}; title=${title#+}
    batch=$(apply_get "$file" "$i" .batch); has_batch=${batch:0:1}; batch=${batch#+}
    ask=$(apply_get "$file" "$i" .ask); has_ask=${ask:0:1}; ask=${ask#+}
    hold=$(jq -r --argjson i "$i" '.[$i] | has("hold")' "$file")
    kind=$(apply_get "$file" "$i" .hold.kind); kind=${kind#+}
    until=$(apply_get "$file" "$i" .hold.until); until=${until#+}
    reason=$(apply_get "$file" "$i" .hold.reason); reason=${reason#+}
    call=$(apply_get "$file" "$i" .hold.call); call=${call#+}
    has_add=$(jq -r --argjson i "$i" '.[$i] | has("add")' "$file")
    has_hold=0
    [ "$hold" != true ] || has_hold=1
    row_open=0
    if ! [[ "$id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
      apply_refuse "the id is not slug-shaped"
    elif [ "$has_add" = true ]; then
      if ! apply_row_absent "$id"; then
        apply_refuse "row $id already exists in this home, or could not be read; add files only a new row"
      else
        apply_check_add "$file" "$i" "$(dirname -- "$source")"
        added_ids="$added_ids $id"
        row_open=1
      fi
    elif case " $added_ids " in *" $id "*) true ;; *) false ;; esac; then
      row_open=1
    elif ! shown_body "$id"; then
      apply_refuse "no backlog row $id in this home"
    elif printf '%s\n' "$SHOWN_ROW" | grep -q '^  state: done$'; then
      apply_refuse "the row is closed"
    elif printf '%s\n' "$SHOWN_ROW" | grep -q '^  kind: public-followup$'; then
      apply_refuse "a public-followup row changes only through tasks-axi public-followup"
    else
      row_open=1
    fi
    # A row an entry of this file adds is open, and held only as an earlier
    # entry of this file holds it, when this entry's fields run.
    virtual=0
    if [ "$row_open" = 1 ] && case " $added_ids " in *" $id "*) true ;; *) false ;; esac; then
      virtual=1
      SHOWN_ROW=$(cat -- "$APPLY_SCRATCH/held-$id" 2>/dev/null) || SHOWN_ROW=
      SHOWN_BODY=
    fi
    if [ "$row_open" = 1 ]; then
      if [ "$has_title" = + ]; then
        if fm_backlog_title_dated "$title"; then apply_refuse "a title names the next action, not a date"
        elif ! out=$(apply_title_probe "$title"); then
          apply_refuse "tasks-axi refuses this title: $out"
        else plan+=("$id title: $title"); fi
      fi
      if [ "$has_batch" = + ]; then
        if [ "$batch" = - ] || fm_backlog_batch_valid "$batch"; then plan+=("$id batch: $batch")
        else apply_refuse "$FM_BACKLOG_BATCH_RULE: $batch"; fi
      fi
      if [ "$has_hold" = 1 ]; then
        if ! fm_backlog_hold_kind_valid "$kind"; then
          apply_refuse "hold.kind must be captain, external, future or parked"
        elif [ -z "$reason" ]; then
          apply_refuse "hold.reason is empty"
        elif [ -n "$until" ] && ! fm_backlog_date_valid "$until"; then
          apply_refuse "hold.until must be a YYYY-MM-DD date: $until"
        elif [ "$kind" != captain ] && [ -z "$until" ]; then
          apply_refuse "a $kind hold needs hold.until, the date that lifts it"
        elif [ "$kind" != captain ] && [ -n "$call" ]; then
          apply_refuse "hold.call classifies a captain hold only"
        elif [ "$kind" != captain ] && [ "$has_ask" = + ]; then
          apply_refuse "an ask rides on a captain hold, not a $kind one"
        elif [ "$kind" != captain ] && [[ "$reason" == *[\(\)]* ]]; then
          apply_refuse "tasks-axi refuses parentheses in a $kind hold reason"
        elif [ -n "$call" ] && [ "$call" != reversible ] && [ "$call" != arjun-only ]; then
          apply_refuse "hold.call must be reversible or arjun-only: $call"
        elif [ "$kind" = captain ] && [[ "$reason" =~ ^\[(reversible|arjun-only)[]\;] ]]; then
          apply_refuse "hold.reason must not begin with a kind prefix; give hold.call instead"
        else
          plan+=("$id hold: $kind${until:+ until $until}${call:+ ($call)} - $reason")
          # How the hold reads to a later entry for a row this file adds: a
          # captain re-hold with no call keeps the recorded one, and tasks-axi
          # lifts a hold on its date.
          if [ "$virtual" = 1 ]; then
            [ "$kind" != captain ] || [ -n "$call" ] || call=$(shown_call_kind) || call=
            held=yes
            [ -z "$until" ] || [[ "$until" > "$(date +%Y-%m-%d)" ]] || held=no
            printf '  held: %s\n  hold_kind: %s\n  hold_reason: "%s"\n' \
              "$held" "$kind" "${call:+[$call] }held" > "$APPLY_SCRATCH/held-$id"
          fi
        fi
      fi
      if [ "$has_ask" = + ]; then
        if [ -z "$ask" ]; then
          apply_refuse "ask is empty"
        elif [[ "$ask" == *[\]\;]* ]] || [ "$(printf '%s' "$ask" | wc -c | tr -d ' ')" -gt 200 ]; then
          apply_refuse "ask must be at most 200 bytes, with no ] or ;"
        elif [ "$has_hold" = 0 ] && ! { printf '%s\n' "$SHOWN_ROW" | grep -q '^  hold_kind: captain$' \
            && printf '%s\n' "$SHOWN_ROW" | grep -q '^  held: yes$'; }; then
          apply_refuse "an ask needs a captain hold: the row is not held for the captain, so give it a hold of kind captain"
        elif [ "$has_hold" = 0 ] && ! shown_call_kind >/dev/null; then
          apply_refuse "an ask rides on the call's kind, which this row's hold does not record: give it a hold of kind captain with hold.call"
        elif [ "$has_hold" = 1 ] && [ "$kind" = captain ] && [ -z "$call" ] && ! shown_call_kind >/dev/null; then
          apply_refuse "an ask rides on the call's kind: give hold.call reversible or arjun-only"
        elif [ "$has_hold" = 0 ] || [ "$kind" = captain ]; then
          plan+=("$id ask: $ask")
        fi
      fi
    fi
    i=$((i + 1))
  done
  [ "$refused" = 0 ] || fail "apply refused $refused field(s) of $source; nothing was changed"
  if [ "$check" = 1 ]; then
    [ "${#plan[@]}" = 0 ] || printf 'plan: %s\n' "${plan[@]}"
    printf 'apply: %s rows, %s changes checked; nothing was changed\n' "$count" "${#plan[@]}"
    return 0
  fi
  # Each field through the command that owns it, so its own guards and locks
  # hold; a row's later fields stop at its first failure, and a later entry
  # for a row whose add failed does not run.
  i=0
  while [ "$i" -lt "$count" ]; do
    id=${row_ids[$i]}
    has_add=$(jq -r --argjson i "$i" '.[$i] | has("add")' "$file")
    title=$(apply_get "$file" "$i" .title); has_title=${title:0:1}; title=${title#+}
    batch=$(apply_get "$file" "$i" .batch); has_batch=${batch:0:1}; batch=${batch#+}
    ask=$(apply_get "$file" "$i" .ask); has_ask=${ask:0:1}; ask=${ask#+}
    kind=$(apply_get "$file" "$i" .hold.kind); kind=${kind#+}
    until=$(apply_get "$file" "$i" .hold.until); until=${until#+}
    reason=$(apply_get "$file" "$i" .hold.reason); reason=${reason#+}
    call=$(apply_get "$file" "$i" .hold.call); call=${call#+}
    for field in add title batch hold ask; do
      status=0
      case "$field" in
        add)
          if [ "$has_add" != true ]; then
            case " $failed_adds " in *" $id "*) ;; *) continue ;; esac
            out="an earlier entry's add of this row failed, so this entry was not run"
            status=1
          else
            akind=$(apply_get "$file" "$i" .add.kind); akind=${akind#+}
            arepo=$(apply_get "$file" "$i" .add.repo); arepo=${arepo#+}
            atitle=$(apply_get "$file" "$i" .add.title); atitle=${atitle#+}
            aargs=(add "$id" "$atitle" --kind "$akind")
            [ -z "$arepo" ] || aargs+=(--repo "$arepo")
            [ ! -f "$APPLY_SCRATCH/body-$((i + 1))" ] || aargs+=(--body-file "$APPLY_SCRATCH/body-$((i + 1))")
            while IFS= read -r ablocker; do
              [ -z "$ablocker" ] || aargs+=(--blocked-by "$ablocker")
            done <<< "$(apply_blockers "$file" "$i")"
            # Captured whole: add is idempotent, so a row that appeared since
            # the check reads `already exists` with exit 0, and that is a failure.
            if ! out=$(cd "$CALLER_DIR" && "$SCRIPT_DIR/fm-tasks-axi.sh" "${aargs[@]}" 2>&1) \
              || ! printf '%s\n' "$out" | grep -qF "ok: added $id "; then
              out=$(printf '%s' "$out" | head -3 | tr '\n' ' ')
              status=1
            fi
            [ "$status" = 0 ] || failed_adds="$failed_adds $id"
          fi
          ;;
        title)
          [ "$has_title" = + ] || continue
          # The = form keeps a value such as --help a value.
          out=$(apply_run "$SCRIPT_DIR/fm-tasks-axi.sh" update "$id" --title="$title") || status=1
          ;;
        batch)
          [ "$has_batch" = + ] || continue
          out=$(apply_run "$SCRIPT_DIR/fm-tasks-axi.sh" batch "$id" "$batch") || status=1
          ;;
        hold)
          [ -n "$kind" ] || continue
          if [ "$kind" = captain ]; then
            cargs=(hold "$id" --reason "$reason" --keep-choices)
            [ -z "$until" ] || cargs+=(--until "$until")
            [ -z "$call" ] || cargs+=(--kind "$call")
            [ "$has_ask" != + ] || cargs+=(--ask "$ask")
            out=$(apply_run "$SCRIPT_DIR/fm-captain-hold.sh" "${cargs[@]}") || status=1
          else
            out=$(apply_run "$SCRIPT_DIR/fm-tasks-axi.sh" hold "$id" --kind "$kind" --until "$until" --reason="$reason") \
              || status=1
          fi
          ;;
        ask)
          # An ask beside a captain hold rode on that hold.
          [ "$has_ask" = + ] && [ -z "$kind" ] || continue
          out=$(apply_run "$SCRIPT_DIR/fm-captain-hold.sh" choices "$id" --ask "$ask") || status=1
          ;;
      esac
      if [ "$status" = 0 ]; then
        changes=$((changes + 1))
        printf 'ok: apply %s %s\n' "$id" "$field"
      else
        failed=$((failed + 1))
        printf 'failed: apply %s %s: %s\n' "$id" "$field" "$out"
        break
      fi
    done
    i=$((i + 1))
  done
  printf 'apply: %s rows, %s changes, %s failed\n' "$count" "$changes" "$failed"
  [ "$failed" = 0 ] || return 1
}

# The superseded-ruling guard described in the header. Each helper prints
# nothing when it finds no dated captain quote.
captain_names() {
  [ -f "$CONFIG/captain-name" ] || return 0
  sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e '/^$/d' -e '/^#/d' "$CONFIG/captain-name"
}

# Newest date that follows a configured captain name in stdin, as YYYY-MM-DD.
newest_captain_quote() {  # <names, newline-separated>
  local name_list=$1
  NAMES=$name_list perl -ne '
    BEGIN {
      my @n = grep { length } split /\n/, $ENV{NAMES};
      $re = join "|", map { quotemeta } @n;
    }
    while (/(?<![[:alnum:]_])(?:$re)(?![[:alnum:]_])[\s,:(]*(?:on\s+)?(\d{4}-\d{2}-\d{2})(?!\d)/g) {
      $max = $1 if !defined($max) || $1 gt $max;
    }
    END { print $max if defined $max }
  '
}

guard_superseded_quote() {
  local names reason='' id='' cited newest='' source='' found file i=1
  [ "${ARGS[0]:-}" = hold ] || return 0
  [ "$CITE_OLDER_QUOTE" = 0 ] || return 0
  names=$(captain_names)
  [ -n "$names" ] || return 0
  case "${ARGS[1]:-}" in
    ''|-*) return 0 ;;
    */*|.|..) return 0 ;;
  esac
  id=${ARGS[1]}
  while [ "$i" -lt "${#ARGS[@]}" ]; do
    case "${ARGS[$i]}" in
      --reason) i=$((i + 1)); reason=${ARGS[$i]:-} ;;
      --reason=*) reason=${ARGS[$i]#--reason=} ;;
    esac
    i=$((i + 1))
  done
  cited=$(printf '%s\n' "$reason" | newest_captain_quote "$names")
  [ -n "$cited" ] || return 0

  found=$( (cd "$FM_BACKLOG_AXI_ROOT" && tasks-axi show "$id" --full 2>/dev/null) \
    | fm_hold_reason_decode_stream 2>/dev/null | newest_captain_quote "$names")
  if [ -n "$found" ]; then
    newest=$found
    source="its backlog row"
  fi
  for file in "$DATA/$id/brief.md" "$STATE/$id.inbox/handled/"*.msg; do
    [ -f "$file" ] || continue
    found=$(newest_captain_quote "$names" < "$file")
    if [ -n "$found" ] && { [ -z "$newest" ] || [[ "$found" > "$newest" ]]; }; then
      newest=$found
      source=$file
    fi
  done
  if [ -n "$newest" ] && [[ "$cited" < "$newest" ]]; then
    fail "the hold reason for $id cites a captain quote dated $cited, but the newest dated captain quote on record for it is $newest (in $source); cite the newer ruling, or pass --cite-older-quote if the older one deliberately stands"
  fi
}

# After a successful done/close or rm/delete, answer the row's handoff note
# through bin/fm-inbox.sh close-reply, which owns the reply and does nothing
# for a row no handoff filed. The close already landed, so a failure here only
# warns on stderr and never changes the exit status or stdout (--json stays
# parseable).
# The row a close or removal names, into CLOSE_ID, and the close's links and
# note into CLOSE_FLAGS and CLOSE_NOTE; fails for a help read.
CLOSE_ID=
CLOSE_NOTE=
CLOSE_FLAGS=()
close_args() {
  local arg i=1
  CLOSE_ID=
  CLOSE_NOTE=
  CLOSE_FLAGS=()
  while [ "$i" -lt "${#ARGS[@]}" ]; do
    arg=${ARGS[$i]}
    case "$arg" in
      --note) CLOSE_NOTE=${ARGS[$((i + 1))]:-}; CLOSE_FLAGS+=("$arg" "$CLOSE_NOTE"); i=$((i + 1)) ;;
      --note=*) CLOSE_NOTE=${arg#--note=}; CLOSE_FLAGS+=("$arg") ;;
      --pr|--report) CLOSE_FLAGS+=("$arg" "${ARGS[$((i + 1))]:-}"); i=$((i + 1)) ;;
      --pr=*|--report=*) CLOSE_FLAGS+=("$arg") ;;
      --keep) i=$((i + 1)) ;;
      -h|--help) return 1 ;;
      -*) ;;
      *) [ -n "$CLOSE_ID" ] || CLOSE_ID=$arg ;;
    esac
    i=$((i + 1))
  done
}

# A done or close that tasks-axi refused as NOT_FOUND (<its output>) of a row
# the Done archive holds: report it already done, in the caller's format, and
# succeed. Fails, printing nothing, for any other refusal.
archived_close() {  # <tasks-axi output>
  local archive arg
  close_args || return 1
  [ -n "$CLOSE_ID" ] || return 1
  printf '%s\n' "$1" | grep -qx 'code: NOT_FOUND' || return 1
  archive=$(fm_backlog_markdown_archive "$DATA" 2>/dev/null) && [ -f "$archive" ] || return 1
  ID=$CLOSE_ID awk 'index($0, "- [x] " ENVIRON["ID"] " - ") == 1 { found = 1; exit } END { exit !found }' "$archive" \
    || return 1
  for arg in "${ARGS[@]}"; do
    if [ "$arg" = --json ]; then
      jq -n --arg id "$CLOSE_ID" '{ok: true, action: "done", already: true, archived: true, task: {id: $id, state: "done"}}'
      return
    fi
  done
  printf 'ok: %s already done (archived)\n' "$CLOSE_ID"
}

# FM_HANDOFF_CLOSE_REPLY reaches close-reply through the environment, which
# owns what skip still writes.
close_reply() {  # <verb>
  local verb=$1 id how="done" note
  local -a flags=()
  close_args || return 0
  id=$CLOSE_ID
  note=$CLOSE_NOTE
  flags=(${CLOSE_FLAGS[@]+"${CLOSE_FLAGS[@]}"})
  [ -n "$id" ] || return 0
  case "$verb" in rm|delete) how=removed; flags=(--reason "$REASON") ;; esac
  [ "${FM_HANDOFF_CLOSE_REPLY:-}" != removed ] || { how=removed; flags=(--reason "${REASON:-$note}"); }
  [ -z "$SUPERSEDED_BY" ] || flags+=(--superseded-by "$SUPERSEDED_BY")
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$SCRIPT_DIR/fm-inbox.sh" close-reply "$id" "$how" ${flags[@]+"${flags[@]}"} >&2 \
    || printf 'fm-tasks-axi: %s %s landed, but its handoff reply or its report to the parent home was not written; the watcher poll retries the report, and bin/fm-inbox.sh reply answers a note\n' "$verb" "$id" >&2
  return 0
}

# A command that names the markdown backend reaches data/backlog.md even when
# this home's switch selects fleet-tasks, where that file is the cutover's
# read-only copy (bin/fm-tasks-axi-lib.sh fm_tasks_axi_markdown_frozen_reason):
# a read of it (the dashboard, list, show, view or ready) still runs, and every
# other command is refused before it writes. FM_BACKLOG_AXI_BACKEND is the
# switch as fm_backlog_tasks_axi_addressing resolved it.
guard_frozen_markdown() {  # <the command line as given>
  local verb=${1:-}
  [ "${FM_BACKLOG_AXI_BACKEND:-}" = fleet-tasks ] || return 0
  case "$verb" in '' | list | show | view | ready) return 0 ;; esac
  names_backend markdown "$@" || return 0
  fail "$(fm_tasks_axi_markdown_frozen_reason "$DATA/backlog.md")"
}

# Whether the command line names backend <name> (`--backend <name>` or
# `--backend=<name>`).
names_backend() {  # <name> <the command line as given>
  local name=$1 arg value_next=0
  shift
  for arg in "$@"; do
    if [ "$value_next" = 1 ]; then
      [ "$arg" != "$name" ] || return 0
      value_next=0
      continue
    fi
    case "$arg" in
      --backend) value_next=1 ;;
      --backend="$name") return 0 ;;
    esac
  done
  return 1
}

command -v tasks-axi >/dev/null 2>&1 || fail "tasks-axi is not on PATH; run bin/fm-bootstrap.sh for the install command"

FM_BACKLOG_TRANSITION_ERROR=
if ! fm_backlog_tasks_axi_addressing "$DATA"; then
  # Past the backend switch only the store client fails (a tasks-axi without
  # the home scope). A command naming the markdown backend never reaches the
  # store, so a write to the frozen file is refused for that and a read of it
  # still runs, whatever tasks-axi is installed.
  if [ "${FM_BACKLOG_AXI_BACKEND:-}" != fleet-tasks ] || ! names_backend markdown "$@"; then
    fail "${FM_BACKLOG_TRANSITION_ERROR:-data directory cannot be resolved: $DATA}"
  fi
fi

# A command naming fleet-tasks on a home that does not select it reaches the
# same store, so its tasks-axi passes the same check.
if [ "${FM_BACKLOG_AXI_BACKEND:-}" != fleet-tasks ] && names_backend fleet-tasks "$@"; then
  fm_backlog_fleet_tasks_scoped "$FM_BACKLOG_AXI_ROOT" || fail "this tasks-axi cannot be used with Fleet Tasks"
fi

if [ -n "$FM_BACKLOG_AXI_FILE" ]; then
  if [ -L "$FM_BACKLOG_AXI_FILE" ]; then
    fail "$FM_BACKLOG_AXI_FILE is a symlink; a tasks-axi write would replace it with a regular file and fork the backlog - make it this home's real file"
  fi
  export TASKS_AXI_FILE="$FM_BACKLOG_AXI_FILE"
else
  unset TASKS_AXI_FILE
fi

guard_frozen_markdown "$@"
guard_row_shape
# A plain hold checks the quote it cites under the row's control lock below,
# so a captain answer landing between the check and the write is seen.
[ "${1:-}" = hold ] || guard_superseded_quote

cd "$FM_BACKLOG_AXI_ROOT" || fail "cannot enter the backlog root $FM_BACKLOG_AXI_ROOT"
case "${1:-}" in
  list)
    for arg in ${ARGS[@]+"${ARGS[@]}"}; do
      [ "$arg" = --asked ] || continue
      asks_args=()
      for asks_arg in "${ARGS[@]:1}"; do
        [ "$asks_arg" = --asked ] || asks_args+=("$asks_arg")
      done
      exec env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
        "$SCRIPT_DIR/fm-asks.sh" list ${asks_args[@]+"${asks_args[@]}"}
    done
    ;;
esac
case "${1:-}" in
  show|view|list)
    set -o pipefail
    tasks-axi ${ARGS[@]+"${ARGS[@]}"} | fm_hold_reason_decode_stream
    exit $?
    ;;
  owner)
    command_owner
    exit $?
    ;;
  due|batch|handoff-failed)
    command_row_field "$1"
    exit $?
    ;;
  asked)
    command_asked
    exit $?
    ;;
  apply)
    command_apply
    exit $?
    ;;
  claim)
    command_claim
    exit $?
    ;;
  release)
    command_release
    exit $?
    ;;
  archive-path)
    [ "$#" -eq 1 ] || fail "archive-path takes no arguments"
    archive_status=0
    archive=$(fm_backlog_markdown_archive "$DATA") || archive_status=$?
    case "$archive_status" in
      0) printf '%s\n' "$archive" ;;
      1) ;;
      *) fail "the Done archive of $DATA cannot be resolved" ;;
    esac
    exit 0
    ;;
  add|create)
    prepare_add_owner
    ;;
  update|edit)
    prepare_update_owner
    ;;
esac
if [ -n "$OWNER_BODY_FILE" ]; then
  status=0
  case "${1:-}" in
    add|create)
      # Captured, then printed as is, so the filing hold knows the row's id.
      added=$(axi_write ${ARGS[@]+"${ARGS[@]}"}) || status=$?
      [ -z "$added" ] || printf '%s\n' "$added"
      ;;
    *) axi_write ${ARGS[@]+"${ARGS[@]}"} || status=$? ;;
  esac
  task_unlock
  rm -f -- "$OWNER_BODY_FILE"
  case "${1:-}" in add|create) [ "$status" -ne 0 ] || hold_added_captain_row "$added" || status=1 ;; esac
  exit "$status"
fi
case "${1:-}" in
  hold|unhold|start)
    guard_shared_write "$1"
    guard_superseded_quote
    # A captain hold with no --until stands on the row's due date; read it
    # again under the lock, so a due date cleared meanwhile is seen.
    if [ "$1" = hold ] && [ "$GUARD_READ" = 1 ] && [ "$(arg_value --kind)" = captain ] && ! arg_value --until >/dev/null \
      && [ -z "$(fm_backlog_row_field_of_body due "$SHOWN_BODY")" ]; then
      fail "a live captain call goes through bin/fm-captain-hold.sh hold, which needs no date; or pass --until YYYY-MM-DD for when it comes back"
    fi
    status=0
    if [ "$1" = start ] && [ "${FM_BACKLOG_AXI_BACKEND:-}" = fleet-tasks ]; then
      # Keep the claim's one-time generation for its close (FLEET TASKS CLAIMS
      # in bin/fm-backlog-transition-lib.sh).
      started=$(axi_write ${ARGS[@]+"${ARGS[@]}"}) || status=$?
      [ -z "$started" ] || printf '%s\n' "$started"
      [ "$status" -ne 0 ] || keep_started_claim "${ARGS[1]:-}" "$started"
    else
      axi_write ${ARGS[@]+"${ARGS[@]}"} || status=$?
    fi
    task_unlock
    exit "$status"
    ;;
  done|close)
    guard_shared_write "$1"
    read_close_asked
    # A claim's close skips retention, so a busy lock in that later pass
    # cannot fail a close that already landed and strand its hold; the next
    # close prunes.
    if [ -n "$CLAIM_CLOSE" ]; then
      no_prune=0
      for arg in "${ARGS[@]}"; do [ "$arg" != --no-prune ] || no_prune=1; done
      [ "$no_prune" = 1 ] || ARGS+=(--no-prune)
    fi
    # Captured, so a refusal of a row retention already archived reads as done.
    status=0
    closed=$(axi_write_claimed "${ARGS[1]:-}" ${ARGS[@]+"${ARGS[@]}"}) || status=$?
    # A claim's close lifts its hold once the row is closed, as a forwarding
    # row's close does, so the row is never open and unheld in between.
    if [ "$status" -eq 0 ] && [ -n "$CLAIM_CLOSE" ]; then
      close_args_kept=("${ARGS[@]}")
      if ! axi_write unhold "$CLAIM_CLOSE" >/dev/null; then
        printf 'fm-tasks-axi: %s is closed, but its claim hold stayed on the closed row; lift it with: bin/fm-tasks-axi.sh unhold %s\n' "$CLAIM_CLOSE" "$CLAIM_CLOSE" >&2
      elif ! shown_body "$CLAIM_CLOSE" \
        || ! write_body "$CLAIM_CLOSE" "$(printf '%s\n' "$SHOWN_BODY" | sed -E 's/^([[:space:]]*)Claimed-by:/\1Closed-by:/')"; then
        printf 'fm-tasks-axi: %s is closed and unheld, but its Claimed-by line stayed; with no claim hold it reads as no claim\n' "$CLAIM_CLOSE" >&2
      fi
      ARGS=("${close_args_kept[@]}")
    fi
    task_unlock
    if [ "$status" -ne 0 ] && archived_close "$closed"; then
      exit 0
    fi
    [ -z "$closed" ] || printf '%s\n' "$closed"
    [ "$status" -eq 0 ] && close_reply "$1" && settle_close_ask "$1"
    exit "$status"
    ;;
  rm|delete)
    if [ -n "$SUPERSEDED_BY" ]; then
      close_args && [ -n "$CLOSE_ID" ] || fail "rm --superseded-by needs the id of the row it removes"
      [ "$SUPERSEDED_BY" != "$CLOSE_ID" ] || fail "a row cannot supersede itself: $CLOSE_ID"
      tasks-axi show "$SUPERSEDED_BY" >/dev/null 2>&1 \
        || fail "--superseded-by names $SUPERSEDED_BY, which is not a row in this backlog; add the row that carries the work on first"
    fi
    guard_shared_write "$1"
    read_close_asked
    handed_in=''
    [ -n "$SUPERSEDED_BY" ] || ! close_args || [ ! -f "$STATE/inbox/.handed-in/${CLOSE_ID:-.}" ] || handed_in=$CLOSE_ID
    status=0
    axi_write ${ARGS[@]+"${ARGS[@]}"} || status=$?
    task_unlock
    [ "$status" -eq 0 ] && close_reply "$1" && settle_close_ask "$1"
    # A refile written as a plain removal reads as failed in the parent home.
    [ "$status" -ne 0 ] || [ -z "$handed_in" ] || printf 'fm-tasks-axi: %s came from the parent home, which now shows it removed undone; when a row carries its work on, remove it with --superseded-by <new-id> instead\n' "$handed_in" >&2
    exit "$status"
    ;;
esac
# A locked update (a new body the wrapper passed on unchanged) frees its lock
# after the write, so it cannot exec away from it.
if [ -n "$TASK_LOCK" ]; then
  status=0
  axi_write ${ARGS[@]+"${ARGS[@]}"} || status=$?
  task_unlock
  exit "$status"
fi
if [ "${1:-}" = reopen ] && [ "${FM_BACKLOG_AXI_BACKEND:-}" = fleet-tasks ]; then
  # Under the row's lock, as a wrapper start is, so a start racing this release
  # cannot have its new claim record retired here.
  case "${ARGS[1]:-}" in ''|-*) ;; *) task_lock "${ARGS[1]}" ;; esac
  status=0
  axi_write_claimed "${ARGS[1]:-}" ${ARGS[@]+"${ARGS[@]}"} || status=$?
  [ -z "$TASK_LOCK" ] || task_unlock
  exit "$status"
fi
exec tasks-axi ${ARGS[@]+"${ARGS[@]}"}

#!/usr/bin/env bash
# fm-noticed.sh - firstmate's noticed and idea queue: problems an agent notices
# outside its task, and ideas that could make the ecosystem better.
#
# Usage:
#   fm-noticed.sh file noticed|idea <slug> --title <text> --why <text>
#                 [--from <task-or-agent>] [--repo <name>] [--evidence <text>]
#                 [--now] [--call ask-first|ruling|retire|machinery] [--hint-any-repo]
#   fm-noticed.sh collect <task-id> [--scout] [--repo <name>]
#   fm-noticed.sh list [noticed|idea]
#   fm-noticed.sh unseen
#   fm-noticed.sh shown <id>...
#   fm-noticed.sh close <id> --evidence <text> [--fixed --pr <url> | --dropped]
#   fm-noticed.sh waiting [--shown <id>...]
#   fm-noticed.sh sightings [--drop <id>...]
#   fm-noticed.sh intake
#   fm-noticed.sh snooze <id>...
#   fm-noticed.sh answer <id> build|skip|keep|drop --words <his words>
#
# .agents/skills/noticed-queue/SKILL.md owns the policy: who files, when, how
# to match a duplicate, and what the Monday sweep and triage do. This script
# owns the mechanics. Firstmate is its only caller, directly or through
# bin/fm-teardown.sh, which files the lines a finished task left (collect) and
# a scratch checkout it kept.
#
# AN ITEM IS ITS SLUG. The task id is noticed-<slug> or idea-<slug>, and the
# backlog kind is noticed or idea, so `fm-tasks-axi.sh list --kind noticed`
# finds them. A slug that itself starts noticed- or idea- is refused (exit 2,
# nothing written), naming the slug to file, so no id is ever doubled into
# noticed-noticed-<slug>; an open row already doubled before that guard still
# takes its sightings under its doubled slug. A noticed item is routine by default: the fleet's own work,
# held for no one (docs/fork-decisions/2026-11-17-noticed-routine-default.md).
#
# THE INTAKE LANE. An idea, and a noticed item filed --call, waits in intake,
# not as a captain hold (fork patch,
# docs/fork-decisions/2026-12-10-noticed-intake-lane.md): an undated external
# hold whose reason is fm_backlog_intake_reason (bin/fm-backlog-row-lib.sh),
# `intake: waits for the Monday triage[, call: <kind>]`, with the fleet as
# owner. The hold keeps it out of dispatch, and no reader counts it as a
# captain call: not the snapshot's hold buckets, the session-start digest's
# live calls, or Launchpad's Work page, which skips a fleet-owned external
# wait. Fleet Tasks' importer reads such a row (kind noticed or idea, no
# captain hold, no back-on date, not parked) into its inbox lane. Only this
# script writes the hold (FM_TASKS_AXI_CALLER=fm-noticed), and only the
# Monday triage brings an intake item to the captain, inside its one
# triage-weekly call. Each triage that brings an item and gets no answer for
# it records a snooze (`snooze`), one `Intake snoozed <date>.` body line; from
# the third snooze since its last keep, its one question becomes keep or
# drop (no longer build or skip), and each later triage carries that same
# question, uncounted, until he answers it. His answer is one `Intake answer <date>: <verb> - <his words>` body
# line (`answer`). Nothing here ever starts work, and firstmate never builds
# or drops an idea itself: `close` refuses an open idea unless it folds a
# duplicate or his answer is recorded.
#
# file     File one item, or attach evidence to the item its slug already
#          names. One line per call:
#            filed: <id>       a new item
#            matched: <id>     already open; a dated "Seen again" line was
#                              added to its body; an open idea no hold ever
#                              landed on goes to intake now and adds ` (put it
#                              in intake: no hold had landed)`
#            reopened: <id>    a closed noticed item came back, routine or
#                              back in intake as this filing says (refiled
#                              fresh once Done retention archived it); a
#                              routine reopen that lifted the captain hold the
#                              item closed with adds ` (lifted its earlier
#                              captain hold)`, or ` (lifted its earlier intake
#                              hold)` for an intake hold
#            skipped: <id> (answered earlier)   a closed idea is never re-asked,
#                              archived or not; in a secondmate home, neither
#                              is an idea already handed to the main home
#            handed-up: <id>   in a secondmate home, an idea or a --call
#                              item went to the main home instead (below)
#          A new row (filed, or reopened after archiving) that names a file
#          path or a quoted case also gets a read-only hint on stderr: up to
#          three `fm-noticed: similar: <id> ... also names <key> (...)` lines
#          for other rows of the same kind and --repo (of any repo when the
#          filing names none or passes --hint-any-repo, as collect does,
#          since a task's project is often not the repo its line is about)
#          whose text names the
#          same path (a test file by its file name, any other file only with
#          a directory) or the same quoted case of three or more words (such
#          as a test's 'a removed request did not stop the owner'), and how to
#          fold the new row into one. It reads this home's open rows, then its
#          rows closed in the last 7 days (backlog and Done archive), then the
#          queued rows of each remote secondmate summary this home cached
#          (titles only, as of the summary's date; no home caches a mate on
#          its own host or its main home's queue), and each line says which. Nothing merges, and stdout and the exit
#          status are unchanged.
#          In a secondmate home (a .fm-secondmate-home marker) an idea or a
#          --call item is not filed here: it is appended to the parent channel
#          through bin/fm-parent-channel-lib.sh as one
#          `needs-decision [key=noticed-queue-<id>]: noticed-queue <kind> <id>
#          [(launched by this secondmate: <from>)] [(call: <kind>)] [(now: ...)]:
#          <title> - why: ... - from: ...` line with any repo and evidence
#          fields, and no local row is kept. The launched part is there when
#          --from is a worker this mate home launched. An id
#          with an open row in this home files locally as before, because that
#          row tracks this home's own work; a --call there holds it for the
#          captain, and bin/fm-captain-hold.sh publishes the hold to the main
#          home, whose answer comes back to this row (a mate's intake would
#          reach no triage, since the main home's tools read only its own
#          backlog).
#          Evidence is cut to fit the channel's 1200-byte note, and an item
#          whose other fields do not fit is refused (exit 2) before anything is
#          sent. A channel that cannot be written exits 1. Routine noticed
#          items still file locally.
#          A noticed item is filed routine unless --call is given: firstmate
#          fixes or drops it on its own, so the row is not held, its owner is
#          the fleet, and it joins no unseen list until `close --fixed` or
#          `--dropped` lists it for the Monday triage. --call <kind> puts a
#          noticed item in intake instead, naming the call it needs from the
#          captain: ask-first (an ask-first action), ruling (a rule or
#          ruling), retire (retiring a part) or machinery (adding new
#          machinery); its intake reason records the kind, and a filed or
#          reopened intake item joins the unseen list labelled `noticed`,
#          where it waits for the Monday triage. An idea always goes to
#          intake, gets no unseen row, and the Monday sweep reads it from
#          `intake` or `list idea`; it refuses --call. A row whose intake hold
#          fails right after this filing added it is removed again (exit 1),
#          so no unheld row is left to dispatch, and a row the first read
#          missed but the add finds is left as it is (exit 1). An open idea
#          filed again goes to intake only while queued with a record that
#          shows no hold or answer ever landed; one the captain answered
#          stays as he left it, and one
#          held once with no recorded answer exits 1 unheld, because a failed
#          hold cannot be told from a release there. --now
#          marks a noticed item urgent or doing harm (money, customers,
#          account health, security), routine or held: filed, matched or
#          reopened, it joins the unseen list labelled `now`, the only label
#          the wake drain prints, and an idea refuses it. Once `now`, a row
#          stays `now` until marked shown. --routine is accepted for older
#          callers and changes nothing; it refuses an idea and --call. An
#          open item filed again gains its evidence, and --call also puts
#          it in intake under the same record test as an open idea: one he answered
#          or whose deferral date passed stays as he left it (each says so
#          on stderr), and one held once with no recorded answer exits 1
#          unheld. The record is the row's whole body: a hold a routine
#          reopen lifted counts as none, so --call takes that row again,
#          while a hold set since that reopen (its lift note names the
#          `Captain hold set:` stamp it lifted, and a new hold through
#          bin/fm-captain-hold.sh rewrites the stamp) and then lifted with
#          no answer is unclear, as is a lift
#          note that names no stamp; an answer of his from before the row
#          closed still stands.
#          --from names who saw it (a
#          task id or an agent); one naming nova or sapna is refused, because
#          Sapna's agents never file into this backlog, unless it is the id of
#          a worker this home launched (its data/<id>/launch-brief.md), such
#          as a firstmate ship on the nova repo, or of one a secondmate this
#          home registered launched: that mate's channel here
#          (state/<mate-id>.status) carries a hand-up line naming --from in
#          its launched part, for this item or one folded into it. A
#          routine row a mate keeps is never handed up, so it carries no such
#          line. A body rewrite takes
#          bin/fm-captain-hold.sh's per-task control lock, so it never replays
#          a body a hold or answer just changed.
# collect  File the last `Noticed:` and the last `Idea:` line a finished task
#          left - the end-of-task lines, after any jotted mid-task - from
#          data/<task-id>/report.md, else data/<task-id>/notes.md; with
#          --scout from the report alone, where a scout's brief puts them
#          (its notes.md holds mid-task jots). It files each as `file`
#          does with slug left-by-<task-id> (lowercased, each run of other
#          characters one `-`), the line as --why, its first 120 bytes as
#          --title, --from the task and the file as --evidence, so the row
#          exists whoever ran the teardown that called it. A task id that
#          is itself a collected row's (noticed-left-by-..., however
#          nested) loses those prefixes, and that slug, or any slug past 56
#          characters, keeps its first 48 (`left-by-` and 40 of the task id)
#          and ends in `-<7-hex hash of the
#          task id>`, so every id it files fits fm_task_id_creation_valid's 64
#          and never folds into the row the task was working.
#          The row's --repo is the one a line names first as `[repo=<name>]`
#          (that token is dropped from the line, and a name the repo field
#          cannot carry counts as none), else collect's --repo,
#          which teardown passes as the task's project (one that does not
#          open with a letter or digit counts as none); with neither the row
#          has no repo. A report line
#          reading `none` settles that label: the notes are not read for it.
#          One line per label found: `file`'s outcome
#          line plus ` (the <Label> line in <task-id>/<file>)`, or, when `file`
#          failed (its reason on stderr), `unfiled: <Label>: <line>
#          (<task-id>/<file>)`, the line opening with `[repo=<name>]` when it
#          has a repo, which names an idea row `file` added but could
#          neither hold nor remove again, or one held once with no recorded
#          answer, which waits for the captain.
#          Prints nothing when the task left neither. Exit 1 when a line was
#          left unfiled, else 0.
#          A Noticed line is a row only on its second sighting (the
#          noticed-queue skill's feedback-loop reference owns the rule): when
#          its id has no row and was never filed, collect records it in the
#          sightings list instead and prints `recorded: <id>` plus the same
#          suffix; a repeat collect of the task records nothing more. A row
#          comes from `file` with that slug, which carries the recorded line
#          into the row as a `First seen <date> by <task>: <line>` body line,
#          takes its recorded repo when given no --repo, and drops the sighting, or from a repeat collect once a row exists.
#          A sighting that cannot be written is printed `unfiled:`. An Idea
#          line is filed at once, as before.
# list     The open items of one kind, or both, held or not, with the date
#          each was filed (tasks-axi's list; the sweep reads age from
#          `created`).
# unseen   Print what firstmate has not yet shown the captain, one
#          `<id><TAB><label><TAB><title>` line each, label `now`, `noticed`,
#          `fixed` or `dropped`. bin/fm-wake-drain.sh prints its `now` rows
#          every drain, and the Monday triage reads the rest. It tidies the
#          list first: a `noticed` row whose item is no longer open (closed
#          by any path, or archived) leaves it, and a title an older `close`
#          split over two lines with tasks-axi's truncation pointer is
#          rejoined, the pointer cut to `...`. A backlog read that fails or
#          cannot be parsed prunes nothing.
# shown    Mark items shown after the captain message or Monday triage that
#          brought them to him.
#          Prints `shown: <id>` for each id that was unseen.
# close    Close an item that is settled (fixed, or replaced by other work):
#          add a dated `Settled:` line with the evidence and any --pr URL,
#          mark it done, and drop it from the unseen list, except a `now`
#          row the captain has not been told yet. --fixed, which needs --pr,
#          says firstmate fixed a noticed item on its own: the item rejoins
#          the unseen list labelled `fixed`, titled `<title> - <evidence>` and
#          the PR URL, for the Monday triage's "Handled for you" list,
#          unless a `now` row keeps it; an idea refuses it. --dropped says
#          firstmate dropped a noticed item on its own: it joins that list
#          labelled `dropped`, titled `<title> - <evidence>`; an idea refuses
#          it, and it does not combine with --fixed. A later sighting replaces
#          a `fixed` or `dropped` row. A row already closed (a routine item
#          whose ship's teardown closed it) is recorded without a second
#          close. An open idea closes only with evidence that opens `same as `
#          (a duplicate folded into another row) or once its record holds his
#          answer; otherwise close refuses (exit 2), naming `answer`. Prints
#          `closed: <id>`.
# waiting  Print each captain call held 14 days or more with no date - the
#          canonical snapshot's `aged` bucket, read through
#          bin/fm-fleet-snapshot.sh --contribution-input - that no Monday
#          triage has shown yet, one `<id><TAB><days held><TAB><title>` line
#          each, for the triage's "Waiting 2+ weeks" section. --shown marks
#          ids shown, so each call shows there once; prints `shown: <id>`.
# sightings  Print each recorded first sighting no row took yet, one
#          `<id><TAB><date><TAB><task><TAB><evidence><TAB><line><TAB><repo>`
#          line each (the repo collect gave the line, empty for none or for a
#          sighting recorded before that column; `file` with no --repo takes it),
#          for firstmate's match at teardown and the Monday re-check. --drop
#          forgets each named sighting (its problem folded into another row,
#          fixed, or judged not an item); prints `dropped: <id>`, or
#          `absent: <id>` for one not recorded.
# intake   Print each open intake row, one
#          `<id><TAB><kind><TAB><created><TAB><call><TAB><snoozes><TAB><ask><TAB><title>`
#          line each, for the Monday triage: <call> is the kind a noticed
#          item's filing named (`-` for an idea), <snoozes> counts the
#          snoozes since its last keep, and <ask> is `build-or-skip`, or
#          `keep-or-drop` once <snoozes> reaches 3.
# snooze   Record that the triage brought an intake item and got no answer
#          for it: one `Intake snoozed <date>.` line, at most one a day, and
#          print `snoozed: <id> <count>`. From the third snooze the item's
#          question is keep or drop: snooze records no more and prints
#          `keep-or-drop: <id> (...)` instead, the line the triage turns into
#          its one question, which stays until he answers it. A row not in
#          intake, or closed, is named on stderr (exit 1).
# answer   Record the captain's own answer on an intake item, in his words
#          (--words, required): one `Intake answer <date>: <verb> - <words>`
#          line, then build lifts the intake hold so the row is fleet work
#          ready to dispatch, skip or drop closes it (a closed idea is never
#          asked again), and keep leaves it in intake with its snoozes reset.
#          On a fleet-tasks home the lift or close carries his words to the
#          store too (tasks-axi --words-file), which keeps an idea his build
#          or skip and refuses either without them.
#          Refuses a row not in intake (exit 1). Prints `built:`, `closed:` or
#          `kept:` with the id.
#
# State: state/noticed/unseen.tsv (the unseen list), state/noticed/filed (every id ever filed, so
# an item Done retention archived out of the backlog is still known), and
# state/noticed/waiting-shown (the calls a triage showed as waiting), and
# state/noticed/sightings.tsv (first sightings waiting for a second), written
# under state/noticed/lock (bin/fm-wake-lib.sh's lock, with its stale-owner
# recovery).
# FM_NOTICED_NOW (YYYY-MM-DD) fixes the date for tests.
set -u
# Answer help before fm-wake-lib.sh below prepares the home's state.
case "${1:-}" in -h | --help | help) awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; exit 0 ;; esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
DIR="$STATE/noticed"
UNSEEN="$DIR/unseen.tsv"
FILED="$DIR/filed"
WAITING_SHOWN="$DIR/waiting-shown"
LOCK="$DIR/lock"
SIGHTINGS="$DIR/sightings.tsv"
TODAY=${FM_NOTICED_NOW:-$(date -u +%Y-%m-%d)}
TASKS="$SCRIPT_DIR/fm-tasks-axi.sh"
TAB=$'\t'
# The note a routine reopen leaves when it lifts the hold the row closed with:
# `Its earlier captain hold, set <stamp>, was lifted; it is routine now.`, where
# <stamp> is the row's `Captain hold set:` stamp at the lift (without one, the
# `, set <stamp>,` part is left out). See lift_cleared.
LIFTED_HEAD='Its earlier captain hold'
# The body lines an intake row's triage leaves (see `snooze` and `answer`).
INTAKE_SNOOZED='Intake snoozed'
INTAKE_ANSWER='Intake answer'
INTAKE_SNOOZE_LIMIT=3
LIFTED_TAIL='was lifted; it is routine now.'
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-parent-channel-lib.sh
. "$SCRIPT_DIR/fm-parent-channel-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-backlog-row-lib.sh
. "$SCRIPT_DIR/fm-backlog-row-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}

refuse() {
  printf 'fm-noticed: %s\n' "$*" >&2
  exit 2
}

one_line() {  # <name> <value>
  case "$2" in
    *[![:space:]]*) ;;
    *) refuse "$1 must not be empty" ;;
  esac
  case "$2" in
    *$'\n'* | *$'\r'*) refuse "$1 must be one line" ;;
  esac
}

valid_slug() {
  [[ $1 =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]]
}

# own_task <id>: the id is a worker firstmate launched from this home. Every
# ship or scout spawn renders data/<id>/launch-brief.md, which outlives the
# task's backlog row. The id must be a safe path name, the rule
# fm_task_id_path_safe (bin/fm-pr-lib.sh) gives every task id.
own_task() {
  case "$1" in '' | .* | *[!A-Za-z0-9._-]*) return 1 ;; esac
  [ -f "$DATA/$1/launch-brief.md" ]
}

# mate_task <from>: a secondmate this home registered (data/secondmates.md)
# launched <from>. Its own channel, which this home holds as
# state/<mate-id>.status, carries a line hand_up_to_parent wrote, whose
# structured head names the task after its own_task check there:
# `needs-decision [key=noticed-queue-<id>] ...: noticed-queue <kind> <id>
# (launched by this secondmate: <from>)`, then `:` or the next ` (` part. The
# head comes before every free-text field, so a title, why or evidence cannot
# pose as it. Any such line proves the task, so the main home may fold the
# item into another row, and it counts after the key is resolved.
mate_task() {
  local from=$1 status mate
  case "$from" in '' | .* | *[!A-Za-z0-9._-]*) return 1 ;; esac
  for status in "$STATE"/*.status; do
    [ -f "$status" ] && [ ! -L "$status" ] && [ -r "$status" ] || continue
    mate=${status##*/}
    mate=${mate%.status}
    secondmate_registry_line_for_id "$DATA/secondmates.md" "$mate" || continue
    awk -v tag="needs-decision [key=noticed-queue-" -v proof=" (launched by this secondmate: $from)" '
      index($0, tag) == 1 {
        rest = substr($0, length(tag) + 1)
        id = substr(rest, 1, index(rest, "]") - 1)
        kind = substr(id, 1, index(id, "-") - 1)
        if (kind != "idea" && kind != "noticed") next
        rest = substr(rest, length(id) + 2)
        while (match(rest, /^ \[[^]]*\]/)) rest = substr(rest, RLENGTH + 1)
        head = ": noticed-queue " kind " " id proof
        if (index(rest, head) != 1) next
        after = substr(rest, length(head) + 1, 2)
        if (substr(after, 1, 1) == ":" || after == " (") { found = 1; exit }
      }
      END { exit !found }' "$status" && return 0
  done
  return 1
}

# One writer at a time, for the rest of the command.
lock_state() {
  mkdir -p "$DIR"
  fm_lock_acquire_wait_max "$LOCK" 30 || { echo "fm-noticed: $LOCK was not freed within 30s" >&2; exit 1; }
  trap 'fm_lock_release "$LOCK"' EXIT
}

shown_field() {  # <show-output> <field>: the decoded value of one shown field
  local value
  value=$(printf '%s\n' "$1" | sed -n "s/^  $2: //p" | head -1)
  case "$value" in
    \"*\")
      printf '%s' "$value" | perl -MJSON::PP -e '
        local $/;
        my $v = JSON::PP->new->utf8->allow_nonref->decode(<STDIN>);
        binmode STDOUT, ":raw";
        utf8::encode($v) if utf8::is_utf8($v);
        print $v;
      '
      ;;
    *) printf '%s' "$value" ;;
  esac
}

add_unseen() {  # <id> <label> <title>; call under lock_state
  grep -q "^$1$TAB" "$UNSEEN" 2>/dev/null && return 0
  printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$UNSEEN"
}

drop_unseen() {  # <id>; call under lock_state
  local tmp
  [ -f "$UNSEEN" ] || return 0
  grep -q "^$1$TAB" "$UNSEEN" || return 0
  tmp=$(mktemp "$UNSEEN.XXXXXX") || exit 1
  # Drop the entry with the second half of a title an older close split off
  # it, paired as tidy_unseen pairs them.
  awk -F "$TAB" -v id="$1" '
    $1 == id && NF >= 3 { skip = ($2 == "fixed" || $2 == "dropped") && length($3) == 80; next }
    skip && /^\.\.\. \(truncated, [0-9]+ chars total - use [^)]*to see complete text\)/ { skip = 0; next }
    { skip = 0; print }
  ' "$UNSEEN" > "$tmp"
  mv "$tmp" "$UNSEEN"
}

# A noticed item joins the unseen list to wait for the Monday triage, or as
# `now` when urgent; an existing `noticed` row is relabelled `now`, and a
# `fixed` or `dropped` row is replaced, because the item is broken again.
list_noticed() {  # <id> <title> <now 0|1>; call under lock_state
  if [ "$3" = 1 ]; then
    grep -q "^$1${TAB}now$TAB" "$UNSEEN" 2>/dev/null && return 0
    drop_unseen "$1"
    add_unseen "$1" now "$2"
  else
    ! grep -Eq "^$1$TAB(fixed|dropped)$TAB" "$UNSEEN" 2>/dev/null || drop_unseen "$1"
    add_unseen "$1" noticed "$2"
  fi
}

# sighting_line <id>: the recorded first sighting of <id>, if any.
sighting_line() {
  [ -f "$SIGHTINGS" ] || return 0
  awk -F "$TAB" -v id="$1" '$1 == id { print; exit }' "$SIGHTINGS"
}

drop_sighting() {  # <id>; call under lock_state
  local tmp
  [ -n "$(sighting_line "$1")" ] || return 0
  tmp=$(mktemp "$SIGHTINGS.XXXXXX") || exit 1
  awk -F "$TAB" -v id="$1" '$1 != id' "$SIGHTINGS" > "$tmp"
  mv "$tmp" "$SIGHTINGS"
}

# first_sighting <id> <task> <evidence> <line> [<repo>]: record a collected
# Noticed line whose id has no row and was never filed, once, and print
# `recorded: <id>`. Status 1 leaves the line to `file`; status 2 is a record
# that could not be written, a lock not taken included, so a busy lock never
# files the row early. It runs in a subshell, so its lock is released before
# collect calls `file`.
first_sighting() {
  (
    mkdir -p "$DIR" || exit 2
    fm_lock_acquire_wait_max "$LOCK" 30 || { echo "fm-noticed: $LOCK was not freed within 30s" >&2; exit 2; }
    trap 'fm_lock_release "$LOCK"' EXIT
    if "$TASKS" show "$1" >/dev/null 2>&1 || grep -Fxq -- "$1" "$FILED" 2>/dev/null; then
      exit 1
    fi
    if [ -z "$(sighting_line "$1")" ]; then
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$TODAY" "$2" "$3" "${4//$TAB/ }" "${5:-}" >> "$SIGHTINGS" || exit 2
    fi
    printf 'recorded: %s\n' "$1"
  )
}

# Read, extend and write back a row's full body under the per-task control
# lock bin/fm-captain-hold.sh takes for its own body writes.
append_body() {  # <id> <line>
  local lock="$STATE/.control-$1.lock" show body tmp rc=1
  fm_lock_acquire_wait_max "$lock" 30 || { echo "fm-noticed: the control lock for $1 was not freed within 30s" >&2; return 1; }
  if show=$("$TASKS" show "$1" --full) && tmp=$(mktemp "${TMPDIR:-/tmp}/fm-noticed-body.XXXXXX"); then
    body=$(shown_field "$show" body)
    printf '%s\n\n%s\n' "$body" "$2" > "$tmp" && "$TASKS" update "$1" --body-file "$tmp" >/dev/null && rc=0
    rm -f "$tmp"
  fi
  fm_lock_release "$lock"
  return "$rc"
}

# In a secondmate home, hand an idea or a --call item to the main home on the
# parent channel instead of holding it here, because the main home's Monday
# sweep and answer tools never read a mate backlog (docs/secondmate-parent-channel.md
# "Ideas and captain calls belong to the main home"). The line is a
# needs-decision keyed noticed-queue-<id>, a key no backlog row carries,
# holding every field the main home refiles it from; the main home closes it
# with bin/fm-send.sh --resolve-key once filed. Returns 1 in a main home, or
# when this home has an open row of the id, which then file locally as before;
# exits 1 when the channel cannot be written, so the item is never dropped.
hand_up_to_parent() {  # <id> <kind> <title> <why> <from> <repo> <evidence> <call> <now>
  local id=$1 key="noticed-queue-$1" rc=0 fields head room
  # A main home files locally, whatever the item's length.
  fm_parent_channel_home_id "$FM_HOME" >/dev/null || rc=$?
  [ "$rc" != 1 ] || return 1
  rc=0
  # An open row here tracks work this home owns, such as its own kept
  # checkouts, so it stays on the local path: the evidence attaches, and a
  # --call holds it through bin/fm-captain-hold.sh, which publishes that hold
  # to the main home, so the decision still goes up and the record stays here.
  if show=$("$TASKS" show "$id" --full 2>/dev/null) && [ "$(shown_field "$show" state)" != "done" ]; then
    return 1
  fi
  # An idea handed up before, or filed and closed here, is never re-asked, as
  # in a main home.
  if [ "$2" = idea ] && grep -Fxq -- "$id" "$FILED" 2>/dev/null; then
    printf 'skipped: %s (handed to the main home or answered earlier)\n' "$id"
    return 0
  fi
  # The call and urgency lead, so the channel's length cap can only cut evidence.
  # A worker this home launched is named in the head, which no free text
  # precedes, so the main home can file an item from an id that names nova or
  # sapna (mate_task there).
  head="$2 $id"
  ! own_task "$5" || head="$head (launched by this secondmate: $5)"
  head="$head${8:+ (call: $8)}"
  [ "$9" = 0 ] || head="$head (now: urgent or doing harm)"
  fields="$head: $3 - why: $4 - from: $5${6:+ - repo: $6}"
  # The channel keeps 1200 bytes of a note: evidence takes only what is left,
  # and an item whose own fields do not fit is refused before anything is sent.
  room=$((1200 - $(LC_ALL=C; printf '%s' "${#fields}")))
  [ "$room" -ge 0 ] || refuse "$id is too long to hand to the main home; shorten its title or why"
  # The byte cut may split a multibyte character; drop its bytes until the
  # evidence is valid UTF-8 again.
  [ -z "$7" ] || [ "$room" -eq 0 ] || fields="$fields$(
    LC_ALL=C
    ev=$(printf '%s' " - evidence: $7" | cut -b1-"$room")
    while [ -n "$ev" ] && ! printf '%s' "$ev" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1; do ev=${ev%?}; done
    printf '%s' "$ev"
  )"
  fm_parent_channel_report "$FM_HOME" "$STATE" \
    "needs-decision [key=$key]: noticed-queue $(fm_parent_channel_clean_note "$fields")" "$key" || rc=$?
  case "$rc" in
    0)
      # An idea is recorded as filed, so a later sighting is skipped above; a
      # noticed call that comes back is asked again, as a main home reopens it.
      if [ "$2" = idea ]; then
        lock_state
        grep -Fxq -- "$id" "$FILED" 2>/dev/null || printf '%s\n' "$id" >> "$FILED"
      fi
      printf 'handed-up: %s\n' "$id"
      return 0
      ;;
    1) return 1 ;;
  esac
  echo "fm-noticed: this secondmate home could not hand $id to the main home on its parent channel (rc=$rc); hand it up as a fleet-handoff notice instead" >&2
  exit 1
}

# The keys a filing names, for the similar hint: file paths and named cases.
# A path is a path-like word with an extension in the title, why and evidence.
# A test file matches by its file name, so `tests/x.test.sh` and `x.test.sh`
# meet; any other file needs a directory (`docs/a.md`, matched as written),
# because a bare `README.md` names nothing in particular. URLs and domain names
# are not paths. A path is a whole word of path characters, so `docs/a.md-old`
# or `docs/a.md.1` never yields `docs/a.md`.
# A named case is a quoted phrase of at least three words and 12 characters,
# such as a test's 'a removed request did not stop the owner', in single,
# double or curly quotes, matched case-blind with its spacing and closing
# punctuation normalized, and keyed `case:<phrase>`. A quote opens only after a
# non-word character and closes only before one, so the apostrophes in
# "Fafnir's" or "doesn't" open nothing.
# Reads lines on stdin and prints `<label><TAB><key>` once per key a line
# names, the label being the line number, or in a listing mode the text before
# the line's first comma: `csv` reads a tasks-axi listing, whose escaped `\n`
# counts as a break and whose field quoting is undone, and `rows` reads
# `  <label>,<text>` lines whose text is taken as written.
row_keys() {  # [csv|rows]
  awk -v mode="${1:-}" '
    function word(c) { return c ~ /[A-Za-z0-9]/ }
    function phrase(p,    w, key) {
      p = tolower(p); gsub(/[[:space:]]+/, " ", p); sub(/^ /, "", p); sub(/[ .,;:!?]+$/, "", p)
      if (length(p) < 12 || length(p) > 160 || split(p, w, " ") < 3) return
      key = "case:" p
      if (!(key in seen)) { seen[key] = 1; print label "\t" key }
    }
    function quoted(text, q,    i, n, c, start) {
      n = length(text); start = 0
      for (i = 1; i <= n; i++) {
        if (substr(text, i, 1) != q) continue
        c = (i > 1) ? substr(text, i - 1, 1) : ""
        if (start == 0) {
          if (!word(c) && substr(text, i + 1, 1) ~ /[^[:space:]]/) start = i
        } else if (c ~ /[^[:space:]]/ && !word(substr(text, i + 1, 1))) {
          phrase(substr(text, start + 1, i - start - 1)); start = 0
        }
      }
    }
    {
      line = $0; split("", seen)
      label = NR
      if (mode != "") { label = line; sub(/^  /, "", label); sub(/,.*/, "", label); gsub(/"/, "", label) }
      if (mode == "csv") {
        gsub(/\\n/, " ", line)
        # tasks-axi escapes the quotes inside a field it quotes: keep those,
        # and drop the field quoting itself.
        gsub(/\\"/, "\001", line); gsub(/"/, " ", line); gsub(/\001/, "\"", line)
      }
      gsub(/\342\200\230|\342\200\231/, "\047", line); gsub(/\342\200\234|\342\200\235/, "\"", line)
      quoted(line, "\047"); quoted(line, "\"")
      while (match(line, /[A-Za-z0-9_.\/-]+/)) {
        tok = substr(line, RSTART, RLENGTH); line = substr(line, RSTART + RLENGTH)
        sub(/\.+$/, "", tok)
        if (tok ~ /^\/\// || tok ~ /^www\./) continue
        sub(/^\.\//, "", tok)
        base = tok; sub(/.*\//, "", base)
        if (index(base, ".") == 0) continue
        ext = base; sub(/.*\./, "", ext)
        if (ext !~ /^[A-Za-z][A-Za-z0-9]*$/ || length(ext) > 8 || ext ~ /^(com|org|net|io|dev|ai|app)$/) continue
        if (base ~ /(^test_|[._-]test\.|^test\.)/) key = base
        else if (index(tok, "/") > 1) key = tok
        else continue
        if (!(key in seen)) { seen[key] = 1; print label "\t" key }
      }
    }'
}

named_keys() {  # <text>
  printf '%s\n' "$1" | row_keys | cut -f2 | awk '!seen[$0]++'
}

# date_days_before <YYYY-MM-DD> <n>: the UTC date n days earlier.
date_days_before() {
  date -u -d "$1 -$2 days" +%Y-%m-%d 2>/dev/null || date -u -j -v-"$2"d -f %Y-%m-%d "$1" +%Y-%m-%d 2>/dev/null
}

# closed_rows <kind> <repo> <since>: one `  closed <date>|<id>,<text>` line per
# row of that kind and repo closed on or after <since>, from the backlog's own
# done rows (tasks-axi's `closed`) and from the Done archive, which tasks-axi
# never reads back (each `- [x]` row's `(done|merged|reported|closed <date>)`,
# else its `## Archived <date>` heading).
closed_rows() {  # <kind> <repo> <since>
  local archive
  "$TASKS" list --state "done" --kind "$1" ${2:+--repo "$2"} --fields body,closed --limit 1000000 2>/dev/null \
    | awk -v since="$3" '/^  "?[A-Za-z0-9]/ {
        n = split($0, f, ","); d = f[n]; id = f[1]; sub(/^  /, "", id); gsub(/"/, "", id)
        if (d ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/ && d >= since) {
          # Undo the listing quoting as row_keys csv does.
          t = $0; sub(/^[^,]*,/, "", t); gsub(/\\n/, " ", t)
          gsub(/\\"/, "\001", t); gsub(/"/, " ", t); gsub(/\001/, "\"", t)
          print "  closed " d "|" id "," t
        }
      }'
  archive=$("$TASKS" archive-path 2>/dev/null) || return 0
  [ -n "$archive" ] && [ -f "$archive" ] || return 0
  awk -v kind="$1" -v repo="$2" -v since="$3" '
    function flush() {
      if (id != "" && d >= since && index(text, "(kind: " kind ")") && (repo == "" || index(text, "(repo: " repo ")"))) print "  closed " d "|" id "," text
      id = ""
    }
    /^## Archived [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/ { flush(); heading = substr($0, 13, 10); next }
    /^- \[x\] [^ ]+ / {
      flush()
      id = $0; sub(/^- \[x\] /, "", id); sub(/ .*/, "", id); text = $0; d = heading
      if (match($0, /\((done|merged|reported|closed) [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\)/)) d = substr($0, RSTART + RLENGTH - 11, 10)
      next
    }
    /^[^[:space:]]/ { flush(); next }
    id != "" { text = text " " $0 }
    END { flush() }
  ' "$archive" 2>/dev/null
}

# other_home_rows <kind> <repo>: one `  home <name> <date>|<id>,<title>` line
# per queued row of that kind and repo in each secondmate summary this home
# cached (bin/fm-fleet-snapshot.sh writes them under FM_SNAPSHOT_CACHE_DIR,
# default state/secondmate-summary-cache), <name> being the last part of the
# summary's home path and <date> the day it was generated, because the row may
# have closed there since. A copy generated more than 7 days ago is skipped. A
# summary marked invalid still counts: its invalidity names in-flight or child
# inventory, never its queued rows, and a live mate summary is often invalid
# for a child that just finished. The snapshot caches only a remote mate's
# summary, so a mate on this host is not read, and a summary row carries its
# title, not its body.
other_home_rows() {  # <kind> <repo>
  local dir=${FM_SNAPSHOT_CACHE_DIR:-$STATE/secondmate-summary-cache} file now
  [ -d "$dir" ] || return 0
  now=$(date +%s)
  for file in "$dir"/*.json; do
    [ -f "$file" ] || continue
    jq -r --arg kind "$1" --arg repo "$2" --argjson now "$now" '
      select(.schema == "fm-secondmate-home-summary.v1"
             and ((.generated_epoch // 0) >= $now - 604800))
      | ((.home // "") | sub("/+$"; "") | split("/") | last // "" | gsub("[ |,]"; "-")) as $home
      | (.generated_epoch | strftime("%Y-%m-%d")) as $date
      | (.queued // [])[]
      | select(.kind == $kind and ($repo == "" or .repo == $repo) and (.id | type) == "string")
      | "  home \($home) \($date)|\(.id),\(.title // "" | gsub("[\n\r]"; " "))"' "$file" 2>/dev/null
  done
}

# similar_hint <kind> <new-id> <repo> <text>: after a new filing, name on
# stderr at most three rows of the same kind and repo (any repo when <repo> is
# empty) whose text names one of
# the same paths or named cases (named_keys), so the filer can fold the new row
# into one by hand. It reads, in this order, this home's open rows, its rows
# closed in the 7 days before today (closed_rows), and each cached secondmate
# summary's queued rows (other_home_rows). Read-only and best effort: it never
# merges, never changes the exit status or stdout, and a failed read prints
# nothing. It reads each open row as `tasks-axi list` shows it, so a key cited
# only past the listing's body cut is missed, and a secondmate's row by its
# title alone. A secondmate home caches no summary of its main home, and a
# main home caches none for a mate on its own host, so neither is read.
similar_hint() {
  local kind=$1 id=$2 repo=$3 keys listing hits state since
  keys=$(named_keys "$4") || return 0
  [ -n "$keys" ] || return 0
  listing=
  for state in queued in_flight; do
    listing="$listing$("$TASKS" list --state "$state" --kind "$kind" ${repo:+--repo "$repo"} --fields body --limit 1000000 2>/dev/null)"$'\n' || return 0
  done
  since=$(date_days_before "$TODAY" 7) || since=
  # One `<source>|<id> TAB <key>` line per key a row names; a path matches only
  # as a whole path, never inside a longer one. This home's own row is never
  # its own match, but a secondmate's row of the same id is.
  hits=$(
    {
      printf '%s\n' "$listing" | grep -E '^  "?[A-Za-z0-9]' | row_keys csv | sed 's/^/open|/'
      [ -z "$since" ] || closed_rows "$kind" "$repo" "$since" | row_keys rows
      other_home_rows "$kind" "$repo" | row_keys rows
    } | KEYS="$keys" awk -F '\t' -v self="$id" '
      BEGIN { n = split(ENVIRON["KEYS"], p, "\n"); for (i = 1; i <= n; i++) if (p[i] != "") want[p[i]] = 1 }
      ($2 in want) { split($1, s, "|"); if (s[1] ~ /^home / || s[2] != self) print s[1] "\t" s[2] "\t" $2 }')
  [ -n "$hits" ] || return 0
  printf '%s\n' "$hits" | awk -F '\t' -v id="$id" -v kind="$kind" '
    function named(key) { return key ~ /^case:/ ? "the case \047" substr(key, 6) "\047" : key }
    !(($1, $2) in seen) {
      seen[$1, $2] = 1; n++
      slug = $2; sub("^" kind "-", "", slug)
      if (n > 3) next
      if ($1 == "open") printf "fm-noticed: similar: %s also names %s (to add to it: file %s %s)\n", $2, named($3), kind, slug
      else if ($1 ~ /^closed / && kind == "idea") printf "fm-noticed: similar: %s, closed %s, also names %s (answered earlier; an idea is never re-asked)\n", $2, substr($1, 8), named($3)
      else if ($1 ~ /^closed /) printf "fm-noticed: similar: %s, closed %s, also names %s (if it is back, file %s %s to reopen it)\n", $2, substr($1, 8), named($3), kind, slug
      else { split($1, h, " "); printf "fm-noticed: similar: %s, queued in the %s home as of %s, also names %s (if still open there, that home keeps it; filing here cannot add to it)\n", $2, h[2], h[3], named($3) }
    }
    END {
      if (n > 3) printf "fm-noticed: similar: and %d more\n", n - 3
      if (n > 0) printf "fm-noticed: nothing was merged; if one is the same problem, act as its line says and close %s --evidence \"same as <that id>\"\n", id
    }' >&2
  return 0
}

# intake_hold <id> [<call>]: put a row in intake, the undated external hold
# bin/fm-backlog-row-lib.sh names, and record the fleet as its owner, so it
# never dispatches and is no captain call. On a fleet-tasks home, tasks-axi's
# undated external hold moves the row to parked; move it back to inbox so
# Launchpad's Intake view and snooze rules still see it while preserving its
# options_json hold metadata. Fails only when the hold did not land; an owner
# or inbox-restore that could not be written warns.
intake_hold() {
  local reason backend ft_url ft_token ft_actor ft_session
  local -a curl_args
  reason=$(fm_backlog_intake_reason "${2:-}")
  FM_TASKS_AXI_CALLER=fm-noticed "$TASKS" hold "$1" --kind external --reason "$reason" >/dev/null \
    || return 1
  "$TASKS" owner "$1" fleet >/dev/null \
    || echo "fm-noticed: $1 is in intake, but its owner could not be set to the fleet; run bin/fm-tasks-axi.sh owner $1 fleet" >&2
  backend=$(backlog_backend 2>/dev/null || true)
  if [ "$backend" = fleet-tasks ]; then
    ft_url=${TASKS_AXI_FLEET_TASKS_URL:-${FLEET_TASKS_URL:-http://127.0.0.1:3109}}
    ft_token=${TASKS_AXI_FLEET_TASKS_TOKEN:-${FLEET_TASKS_TOKEN:-}}
    if [ -z "$ft_token" ]; then
      fm_backlog_fleet_tasks_token >/dev/null 2>&1 || true
      ft_token=${TASKS_AXI_FLEET_TASKS_TOKEN:-}
    fi
    ft_actor=${TASKS_AXI_FLEET_TASKS_ACTOR:-firstmate}
    ft_session=${TASKS_AXI_FLEET_TASKS_SESSION:-firstmate:fm-noticed}
    curl_args=(
      -fsS -X POST "${ft_url%/}/api/tasks/$1/lane"
      -H "Content-Type: application/json"
      -H "x-fleet-actor: $ft_actor"
      -H "x-fleet-harness: firstmate"
      -H "x-fleet-session: $ft_session"
      -d '{"lane":"inbox","reason":"intake hold stays in inbox"}'
    )
    [ -z "$ft_token" ] || curl_args+=(-H "Authorization: Bearer $ft_token")
    curl "${curl_args[@]}" >/dev/null 2>&1 \
      || echo "fm-noticed: $1 is held for intake, but returning it to inbox failed" >&2
  fi
  return 0
}

# mate_home: this is a secondmate home (the parent channel names its main home).
mate_home() {
  local rc=0
  # Exit 1 means a main home; any other failure is a mate home whose channel
  # could not be read, which still must not keep a call to itself.
  fm_parent_channel_home_id "$FM_HOME" >/dev/null 2>&1 || rc=$?
  [ "$rc" != 1 ]
}

# call_hold <id> <call> <kind> <title> <why> <from>: an open local row that
# turns out to need his call. A main home puts it in intake; a secondmate home
# holds it for the captain, because bin/fm-captain-hold.sh publishes that hold
# to the main home and brings his answer back, while a mate's intake reaches
# no triage (docs/secondmate-parent-channel.md).
call_hold() {
  if mate_home; then
    "$SCRIPT_DIR/fm-captain-hold.sh" hold "$1" --kind reversible \
      --reason "$(printf '%s by %s on %s%s: %s Why it may matter: %s' \
        "$([ "$3" = idea ] && echo Idea || echo Noticed)" "$6" "$TODAY" "${2:+ (call: $2)}" "$4" "$5")" >/dev/null
  else
    intake_hold "$1" "$2"
  fi
}

# hold_record <show --full output>: what an open row's own record says of a
# captain hold or the intake hold. `intake`: it is in intake. `held`: it
# carries a hold of any other kind, or any hold field (a deferral whose date
# passed reads unheld but is still his call). `released`: it records an answer,
# which bin/fm-captain-hold.sh writes before any release and `answer` writes
# before it lifts or closes an intake row. `unclear`: it keeps a
# hold-set stamp but no answer, so a hold that failed cannot be told from one
# lifted by hand. `never`: it records neither, so no hold ever landed (a failed
# hold restores the body it stamped). `absent`: the row could not be read.
hold_record() {
  local body field
  [ -n "$(shown_field "$1" state)" ] || { echo absent; return; }
  if fm_backlog_intake_hold "$(shown_field "$1" hold_kind)" "$(shown_field "$1" hold_reason)" "$(shown_field "$1" hold_until)"; then
    echo intake
    return
  fi
  [ "$(shown_field "$1" held)" != yes ] || { echo held; return; }
  for field in hold_kind hold_reason hold_until; do
    case "$(shown_field "$1" "$field")" in '' | - | null) ;; *) echo held; return ;; esac
  done
  body=$(shown_field "$1" body)
  if printf '%s\n' "$body" | grep -Eq '^Resolution recorded by fm-(captain|decision)-hold\.$' \
    || printf '%s\n' "$body" | grep -Eq "^$INTAKE_ANSWER [0-9]{4}-[0-9]{2}-[0-9]{2}: (build|skip|drop) - "; then
    echo released
  elif printf '%s\n' "$body" | grep -q '^Captain hold set: '; then
    echo unclear
  else
    echo never
  fi
}

# hold_stamp <body>: the `Captain hold set:` stamp on a row body's first line,
# where bin/fm-captain-hold.sh writes it; every new hold replaces it.
hold_stamp() {
  printf '%s\n' "$1" | sed -n '1s/^Captain hold set: //p'
}

# lift_cleared <body>: true when the row's last lift note names the hold-set
# stamp the row carries now and no hold is noted after it, so the only hold
# the row records is one a routine reopen lifted. A hold bin/fm-captain-hold.sh
# set since then rewrote the stamp; a note with no stamp proves nothing. A
# hold made without that script leaves no stamp, so, as on a row never
# stamped, nothing records it.
lift_cleared() {
  local stamp
  stamp=$(hold_stamp "$1")
  [ -n "$stamp" ] || return 1
  case "$1" in *" $LIFTED_TAIL"*) ;; *) return 1 ;; esac
  case "${1%" $LIFTED_TAIL"*}" in *"$LIFTED_HEAD, set $stamp,") ;; *) return 1 ;; esac
  case "${1##*" $LIFTED_TAIL"}" in *"Held for the captain"*) return 1 ;; esac
  return 0
}

# take_back <id>: after a hold failed on a row this filing's own add created,
# remove the row while it is still queued with no hold record on it, so an
# unheld row is never left to dispatch. A row that stays is recorded as filed,
# so an idea is never re-asked once answered and archived. Say what was done,
# or what to do.
take_back() {
  local show
  show=$("$TASKS" show "$1" --full 2>/dev/null) || show=
  if [ "$(shown_field "$show" state)" = queued ] && [ "$(hold_record "$show")" = never ] \
    && FM_HANDOFF_CLOSE_REPLY=skip "$TASKS" rm "$1" >/dev/null; then
    echo "fm-noticed: $1 could not be held, so the row this filing added was taken back; file it again" >&2
    return 0
  fi
  grep -Fxq -- "$1" "$FILED" 2>/dev/null || printf '%s\n' "$1" >> "$FILED"
  echo "fm-noticed: $1 was added but could not be put in intake; file it again before anything dispatches" >&2
}

cmd_file() {
  local kind=${1:-} slug=${2:-} title='' why='' from=firstmate repo='' hint_repo='' hint_any=0 evidence='' now=0 routine=0 old_routine=0 call='' call_given=0 id show state held_now='' record
  [ $# -ge 2 ] || refuse "file needs noticed|idea and a slug"
  shift 2
  while [ $# -gt 0 ]; do
    case "$1" in
      --title) title=${2-}; shift ;;
      --why) why=${2-}; shift ;;
      --from) from=${2-}; shift ;;
      --repo) repo=${2-}; shift ;;
      --evidence) evidence=${2-}; shift ;;
      --now) now=1 ;;
      --hint-any-repo) hint_any=1 ;;
      --call) call=${2-}; call_given=1; shift ;;
      --routine) old_routine=1 ;;
      *) refuse "unknown option $1" ;;
    esac
    shift
  done
  case "$kind" in noticed | idea) ;; *) refuse "kind must be noticed or idea (got $kind)" ;; esac
  [ "$now" = 0 ] || [ "$kind" = noticed ] || refuse "--now marks an urgent noticed item; an idea waits for the Monday triage"
  [ "$old_routine" = 0 ] || [ "$kind" = noticed ] || refuse "--routine files a noticed item firstmate fixes or drops; an idea waits for the Monday triage"
  if [ "$call_given" = 1 ]; then
    case "$call" in ask-first | ruling | retire | machinery) ;; *) refuse "--call must be ask-first, ruling, retire or machinery (got $call)" ;; esac
    [ "$kind" = noticed ] || refuse "--call holds a noticed item; every idea is already held for the captain"
    [ "$old_routine" = 0 ] || refuse "--call holds the item for the captain; --routine files it as the fleet's"
  fi
  # A noticed item is routine unless --call names the call it needs from him.
  [ "$kind" = noticed ] && [ -z "$call" ] && routine=1
  valid_slug "$slug" || refuse "slug must be lowercase-kebab (got $slug)"
  [ "$hint_any" = 1 ] || hint_repo=$repo
  # A row doubled before this guard keeps taking its sightings while open.
  case "$slug" in
    noticed-* | idea-*)
      case "$(shown_field "$("$TASKS" show "$kind-$slug" 2>/dev/null)" state)" in
        '' | done) refuse "the slug is the id without its kind prefix: file $kind ${slug#*-}, not $slug" ;;
      esac
      ;;
  esac
  one_line --title "$title"
  one_line --why "$why"
  one_line --from "$from"
  [ -z "$evidence" ] || one_line --evidence "$evidence"
  id="$kind-$slug"
  if [[ $(printf '%s' "$from" | tr '[:upper:]' '[:lower:]') =~ (^|[^a-z])(nova|sapna)([^a-z]|$) ]] \
    && ! own_task "$from" && ! mate_task "$from"; then
    refuse "Sapna's agents never file into this backlog (--from $from)"
  fi
  if [ "$routine" = 0 ]; then
    hand_up_to_parent "$id" "$kind" "$title" "$why" "$from" "$repo" "$evidence" "$call" "$now" && return 0
  fi
  lock_state
  if show=$("$TASKS" show "$id" --full 2>/dev/null); then
    state=$(shown_field "$show" state)
    if [ "$state" != "done" ]; then
      append_body "$id" "Seen again $TODAY by $from: ${evidence:-$why}" \
        || { echo "fm-noticed: could not attach evidence to $id" >&2; exit 1; }
      # --call holds an open row only when its record shows no hold or answer
      # ever landed: one he released, or whose deferral date passed, stays as
      # he left it. A hold this script lifted on a routine reopen, with no
      # hold set since, is no hold of his.
      record=
      if [ -n "$call" ]; then
        show=$("$TASKS" show "$id" --full) || { echo "fm-noticed: could not read $id back" >&2; exit 1; }
        record=$(hold_record "$show")
        if [ "$record" = unclear ] && lift_cleared "$(shown_field "$show" body)"; then
          record=never
        fi
      fi
      if [ "$record" = unclear ]; then
        [ "$now" = 0 ] || list_noticed "$id" "$(shown_field "$show" title)" 1
        echo "fm-noticed: $id is open and unheld, and its record cannot tell a failed hold from a release, so it was not held again; ask the captain before holding it" >&2
        exit 1
      elif [ "$record" = released ]; then
        echo "fm-noticed: $id records the captain's answer, which still stands, so --call did not hold it again; act on that answer, or ask him before holding it" >&2
      elif [ "$record" = held ] && [ "$(shown_field "$show" held)" != yes ]; then
        echo "fm-noticed: $id is his call deferred to a date that has passed, so --call left his deferral as it is" >&2
      fi
      if [ "$record" = never ]; then
        # An open routine row that turns out to need his call goes to intake
        # (in a secondmate home, a published captain hold: call_hold).
        call_hold "$id" "$call" "$kind" "$title" "$why" "$from" \
          || { echo "fm-noticed: $id is open but could not be put in intake or held; file it again before anything dispatches" >&2; exit 1; }
        if ! mate_home; then
          append_body "$id" "Into intake for the Monday triage $TODAY (call: $call)." \
            || { echo "fm-noticed: $id is in intake but that was not noted in its body" >&2; exit 1; }
        fi
        list_noticed "$id" "$(shown_field "$show" title)" "$now"
      elif [ "$kind" = idea ]; then
        # Every idea waits in intake; a queued one no hold ever landed on (an
        # older failed hold) goes there now, and one the captain may have
        # released never does. One already in flight is left to its work.
        show=$("$TASKS" show "$id" --full) || { echo "fm-noticed: could not read $id back" >&2; exit 1; }
        case "$(hold_record "$show")" in
          never)
            [ "$(shown_field "$show" state)" = queued ] || { printf 'matched: %s\n' "$id"; return 0; }
            call_hold "$id" "" "$kind" "$title" "$why" "$from" \
              || { echo "fm-noticed: $id is open but could not be put in intake or held; file it again before anything dispatches" >&2; exit 1; }
            grep -Fxq -- "$id" "$FILED" 2>/dev/null || printf '%s\n' "$id" >> "$FILED"
            held_now=' (put it in intake: no hold had landed)'
            ! mate_home || held_now=' (held it: no hold had landed)'
            ;;
          unclear)
            echo "fm-noticed: $id is open and unheld, and its record cannot tell a failed hold from a release, so it was not held again; ask the captain before holding it" >&2
            exit 1
            ;;
        esac
      elif [ "$now" = 1 ]; then
        list_noticed "$id" "$(shown_field "$show" title)" 1
      fi
      printf 'matched: %s%s\n' "$id" "$held_now"
      return 0
    fi
    if [ "$kind" = idea ]; then
      printf 'skipped: %s (answered earlier)\n' "$id"
      return 0
    fi
    "$TASKS" reopen "$id" >/dev/null || { echo "fm-noticed: could not reopen $id" >&2; exit 1; }
    if [ "$routine" = 1 ]; then
      # A reopen restores the hold it closed with, even one whose date has
      # passed; a routine recurrence is the fleet's, so lift it first, and say
      # so, because the caller cannot see that the closed row was a call. An
      # intake hold it lifts is named as one, and no captain hold record.
      local lifted='' note=''
      show=$("$TASKS" show "$id" --full 2>/dev/null) || show=
      case "$(shown_field "$show" hold_kind)" in '' | - | null) ;; *)
        FM_TASKS_AXI_CALLER=fm-noticed "$TASKS" unhold "$id" >/dev/null || { echo "fm-noticed: $id is reopened but still held; unhold it before anything else" >&2; exit 1; }
        if fm_backlog_intake_hold "$(shown_field "$show" hold_kind)" "$(shown_field "$show" hold_reason)" "$(shown_field "$show" hold_until)"; then
          note=" Its earlier intake hold was lifted; it is routine now."
          lifted=' (lifted its earlier intake hold)'
        else
          note=$(hold_stamp "$(shown_field "$show" body)")
          note=" $LIFTED_HEAD${note:+, set $note,} $LIFTED_TAIL"
          lifted=' (lifted its earlier captain hold)'
        fi ;;
      esac
      "$TASKS" owner "$id" fleet >/dev/null \
        || { echo "fm-noticed: $id is reopened but its owner could not be set to the fleet" >&2; exit 1; }
      append_body "$id" "Back $TODAY, seen by $from: ${evidence:-$why}$note" \
        || { echo "fm-noticed: $id is reopened but its new evidence was not attached" >&2; exit 1; }
      # Broken again: its fix or drop no longer stands.
      ! grep -Eq "^$id$TAB(fixed|dropped)$TAB" "$UNSEEN" 2>/dev/null || drop_unseen "$id"
      [ "$now" = 0 ] || list_noticed "$id" "$title" 1
      printf 'reopened: %s%s\n' "$id" "$lifted"
      return 0
    fi
    # Reopened rows are dispatchable until held, so put it in intake at once,
    # and close the row again if that fails.
    if ! intake_hold "$id" "$call"; then
      FM_TASKS_AXI_CALLER=fm-noticed "$TASKS" "done" "$id" >/dev/null 2>&1 \
        || echo "fm-noticed: $id is reopened but unheld; hold or close it before anything dispatches" >&2
      echo "fm-noticed: could not re-hold $id" >&2
      exit 1
    fi
    append_body "$id" "Back $TODAY, seen by $from: ${evidence:-$why} Into intake for the Monday triage (call: $call)." \
      || { echo "fm-noticed: $id is back in intake but its new evidence was not attached" >&2; exit 1; }
    list_noticed "$id" "$title" "$now"
    printf 'reopened: %s\n' "$id"
    return 0
  fi
  local body outcome=filed first
  if grep -Fxq -- "$id" "$FILED" 2>/dev/null; then
    # Filed before, and archived out of the backlog since it closed.
    if [ "$kind" = idea ]; then
      printf 'skipped: %s (answered earlier)\n' "$id"
      return 0
    fi
    outcome=reopened
  fi
  body="$( [ "$kind" = idea ] && echo Idea || echo Noticed ) $TODAY by $from: $title
Why it may matter: $why"
  [ "$outcome" = filed ] || body="$body
Back after an earlier $id closed; its record is in the Done archive."
  [ -z "$evidence" ] || body="$body
Evidence: $evidence"
  # A second sighting: the row carries the first one, recorded by collect.
  first=$(sighting_line "$id")
  # With no --repo it takes the repo collect recorded, read under the same
  # lock; its similar hint still searches every repo, as a collected row's does.
  [ -n "$repo" ] || [ -z "$first" ] || repo=$(printf '%s\n' "$first" | awk -F "$TAB" '{ print $6 }')
  [ -z "$first" ] || body="$body
$(printf '%s\n' "$first" | awk -F "$TAB" '{ print "First seen " $2 " by " $3 ": " $5 " (" $4 ")" }')"
  if [ "$routine" = 1 ]; then
    "$TASKS" add "$id" "$title" --kind "$kind" --owner fleet ${repo:+--repo "$repo"} --body "$body
Routine: firstmate fixes or drops this on its own." >/dev/null \
      || { echo "fm-noticed: could not add $id" >&2; exit 1; }
    grep -Fxq -- "$id" "$FILED" 2>/dev/null || printf '%s\n' "$id" >> "$FILED"
    drop_sighting "$id"
    ! grep -Eq "^$id$TAB(fixed|dropped)$TAB" "$UNSEEN" 2>/dev/null || drop_unseen "$id"
    [ "$now" = 0 ] || list_noticed "$id" "$title" 1
    printf '%s: %s\n' "$outcome" "$id"
    similar_hint "$kind" "$id" "$hint_repo" "$title $why $evidence" || true
    return 0
  fi
  local added
  added=$("$TASKS" add "$id" "$title" --kind "$kind" ${repo:+--repo "$repo"} --body "$body" --json) \
    || { echo "fm-noticed: could not add $id" >&2; exit 1; }
  # A row the read above missed may be one the captain answered, so a row the
  # add found is never held; an add result that cannot be read holds only a
  # queued row no hold or answer ever landed on.
  added=$(printf '%s' "$added" | jq -r --arg id "$id" \
    'if .task.id != $id then "" elif .already == true then "already" else "created" end' 2>/dev/null) || added=
  [ "$added" = created ] || { [ -z "$added" ] && show=$("$TASKS" show "$id" --full 2>/dev/null) \
    && [ "$(shown_field "$show" state)" = queued ] && [ "$(hold_record "$show")" = never ]; } \
    || { echo "fm-noticed: $id was already there, though the first read missed it, so nothing was held or attached; file it again" >&2; exit 1; }
  if ! intake_hold "$id" "$call"; then
    if [ "$added" = created ]; then
      take_back "$id"
    else
      echo "fm-noticed: $id was added but could not be put in intake; file it again before anything dispatches" >&2
    fi
    exit 1
  fi
  grep -Fxq -- "$id" "$FILED" 2>/dev/null || printf '%s\n' "$id" >> "$FILED"
  drop_sighting "$id"
  [ "$kind" = noticed ] && list_noticed "$id" "$title" "$now"
  printf '%s: %s\n' "$outcome" "$id"
  similar_hint "$kind" "$id" "$hint_repo" "$title $why $evidence" || true
}

# A title of at most 120 bytes, cut on a character boundary and marked with
# "...", because the line itself can run to a paragraph; --why keeps it whole.
short_title() {  # <text>
  local LC_ALL=C cut
  if [ "${#1}" -le 120 ]; then printf '%s' "$1"; return; fi
  cut=$(printf '%s' "$1" | cut -b1-117)
  while [ -n "$cut" ] && ! printf '%s' "$cut" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1; do cut=${cut%?}; done
  printf '%s...' "$cut"
}

# collect_slug <task-id>: the left-by slug collect files a task's lines under
# (the collect paragraph in the header owns the rule).
collect_slug() {
  local base nested=0 crc
  base=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')
  while [[ $base =~ ^(noticed|idea)-left-by-(.+)$ ]]; do
    base=${BASH_REMATCH[2]} nested=1
  done
  if [ "$nested" = 0 ] && [ "${#base}" -le 48 ]; then
    printf 'left-by-%s' "$base"
    return
  fi
  read -r crc _ < <(printf '%s' "$1" | cksum)
  base=${base:0:40}
  while [ "${base%-}" != "$base" ]; do base=${base%-}; done
  printf 'left-by-%s-%07x' "$base" "$((crc % 268435456))"
}

cmd_collect() {
  local id=${1:-} scout='' task_repo='' repo file label line shown kind slug rel outcome rc=0 files record
  [ $# -ge 1 ] || refuse "collect takes one task id, an optional --scout and an optional --repo <name>"
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --scout) scout=--scout ;;
      --repo) task_repo=${2-}; shift ;;
      *) refuse "collect takes one task id, an optional --scout and an optional --repo <name>" ;;
    esac
    shift
  done
  [[ $id =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || refuse "bad task id $id"
  # A project name the row's repo field cannot carry files the lines with none.
  [[ $task_repo =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || task_repo=
  slug=$(collect_slug "$id")
  # A scout's brief puts its closing lines in its report, and its notes.md
  # holds what it jotted mid-task, so a scout's notes are never read.
  files=("$DATA/$id/report.md" "$DATA/$id/notes.md")
  [ -z "$scout" ] || files=("$DATA/$id/report.md")
  for label in Noticed Idea; do
    for file in "${files[@]}"; do
      [ -f "$file" ] || continue
      line=$(sed -nE "s/^[[:space:]]*([-*][[:space:]]+)?(\*\*)?$label:(\*\*)?[[:space:]]*//p" "$file" | tail -1)
      [ -n "$line" ] || continue
      repo=$task_repo
      # The token leaves the line; a name the repo field cannot carry is none.
      if [[ $line =~ ^\[repo=([^]]*)\][[:space:]]*(.*)$ ]]; then
        repo=${BASH_REMATCH[1]} line=${BASH_REMATCH[2]}
        [[ $repo =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || repo=
      fi
      # An unfiled line keeps its repo, so a hand filing can pass it on.
      shown=${repo:+[repo=$repo] }$line
      if ! printf '%s\n' "$line" | grep -qiE '^(none\.?|n/a)?[[:space:]]*$'; then
        kind=$(printf '%s' "$label" | tr '[:upper:]' '[:lower:]')
        rel=${file#"$DATA"/}
        if [ "$kind" = noticed ]; then
          local sighted=0
          outcome=$(first_sighting "$kind-$slug" "$id" "data/$rel" "$line" "$repo") || sighted=$?
          case "$sighted" in
            0) printf '%s (the %s line in %s)\n' "$outcome" "$label" "$rel"; break ;;
            2) printf 'unfiled: %s: %s (%s)\n' "$label" "$shown" "$rel"; rc=1; break ;;
          esac
        fi
        if outcome=$("$SCRIPT_DIR/fm-noticed.sh" file "$kind" "$slug" --title "$(short_title "$line")" --why "$line" \
          --from "$id" ${repo:+--repo "$repo"} --hint-any-repo --evidence "data/$rel"); then
          printf '%s (the %s line in %s)\n' "$(printf '%s\n' "$outcome" | head -1)" "$label" "$rel"
        elif [ "$kind" = idea ] && record=$(hold_record "$("$TASKS" show "$kind-$slug" --full 2>/dev/null)") \
          && [ "$record" = unclear ]; then
          # Held once and unheld with no recorded answer: filing it again
          # fails the same way, so it waits for his word.
          printf 'unfiled: %s: %s (%s; %s is open and unheld, held once with no recorded answer: ask the captain before holding it)\n' \
            "$label" "$shown" "$rel" "$kind-$slug"
          rc=1
        elif [ "$kind" = idea ] && [ "$record" = never ]; then
          # Added, its hold failed, and file could not take it back: an
          # unheld idea is dispatchable work.
          printf 'unfiled: %s: %s (%s; %s was added but not put in intake: file it again before anything dispatches)\n' \
            "$label" "$shown" "$rel" "$kind-$slug"
          rc=1
        else
          printf 'unfiled: %s: %s (%s)\n' "$label" "$shown" "$rel"
          rc=1
        fi
      fi
      break
    done
  done
  return "$rc"
}

cmd_list() {
  local kind
  case "${1:-}" in
    '') set -- noticed idea ;;
    noticed | idea) ;;
    *) refuse "list takes noticed or idea" ;;
  esac
  for kind in "$@"; do
    "$TASKS" list --state queued --kind "$kind" --fields created,held
    "$TASKS" list --state in_flight --kind "$kind" --fields created
  done
}

# The ids of every open (queued or in-flight) backlog row, one per line, read
# from one listing of every row; fails when the listing fails, or unless its
# count line, its table's size and its rows agree and every row carries an id,
# a known state, and the table's five columns.
open_row_ids() {
  local listing
  listing=$("$TASKS" list --limit 1000000 2>/dev/null) || return 1
  printf '%s\n' "$listing" | awk '
    /^count: [0-9]+$/ && count == "" { count = $2 + 0; next }
    /^tasks\[[0-9]+\]\{id,state,/ { size = substr($0, 7); sub(/\].*/, "", size); size += 0; rows = 1; table = 1; next }
    rows && /^  / {
      n++
      nf = split(substr($0, 3), f, ",")
      if (f[1] ~ /^"[^"]*"$/) f[1] = substr(f[1], 2, length(f[1]) - 2)
      if (nf < 5 || f[1] !~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/ || f[2] !~ /^(queued|in_flight|done)$/) bad = 1
      if (f[2] == "queued" || f[2] == "in_flight") ids = ids f[1] "\n"
      next
    }
    { rows = 0 }
    END {
      if (bad || count == "" || (table && size != count) || (count > 0 && !table) || n != count) exit 1
      printf "%s", ids
    }'
}

# Rewrite the unseen list as `unseen` describes; call under lock_state.
tidy_unseen() {
  local open_ids='' prune_ok=1 tmp
  [ -s "$UNSEEN" ] || return 0
  if grep -q "^[^$TAB]*${TAB}noticed$TAB" "$UNSEEN"; then
    open_ids=$(open_row_ids) || prune_ok=0
  fi
  tmp=$(mktemp "$UNSEEN.XXXXXX") || return 1
  if OPEN_IDS="$open_ids" awk -v prune="$prune_ok" -F "$TAB" '
    BEGIN {
      POINTER = "^\\.\\.\\. \\(truncated, [0-9]+ chars total - use [^)]*to see complete text\\)"
      n = split(ENVIRON["OPEN_IDS"], ids, "\n"); for (i = 1; i <= n; i++) if (ids[i] != "") open[ids[i]] = 1
    }
    function flush() {
      if (entry == "") return
      split(entry, f, "\t")
      if (!(prune && f[2] == "noticed" && !(f[1] in open))) print entry
      entry = ""
    }
    $0 ~ /^[^\t]+\t(now|noticed|fixed|dropped)\t/ { flush(); entry = $0; joinable = ($2 == "fixed" || $2 == "dropped") && length($3) == 80; next }
    # The second half of a title tasks-axi cut at 80 characters, right after
    # the fixed or dropped entry it was cut from; any other line stays as it is.
    joinable && $0 ~ POINTER {
      line = $0
      sub(POINTER, "...", line)
      sub(/[ ]+$/, "", entry)
      entry = entry line
      joinable = 0
      next
    }
    { flush(); print; joinable = 0 }
    END { flush() }
  ' "$UNSEEN" > "$tmp"; then
    if cmp -s "$tmp" "$UNSEEN"; then rm -f "$tmp"; else mv "$tmp" "$UNSEEN"; fi
  else
    rm -f "$tmp"
    return 1
  fi
}

cmd_unseen() {
  [ $# -eq 0 ] || refuse "unseen takes no arguments"
  [ -f "$UNSEEN" ] || return 0
  lock_state
  tidy_unseen || echo "fm-noticed: could not tidy $UNSEEN; listing it as it is" >&2
  cat "$UNSEEN"
}

cmd_shown() {
  local id
  [ $# -ge 1 ] || refuse "shown needs at least one id"
  lock_state
  [ -f "$UNSEEN" ] || return 0
  for id in "$@"; do
    grep -q "^$id$TAB" "$UNSEEN" || continue
    drop_unseen "$id"
    printf 'shown: %s\n' "$id"
  done
}

cmd_close() {
  local id=${1:-} evidence='' fixed=0 dropped=0 pr='' settled show title='' label=''
  [ $# -ge 1 ] || refuse "close needs an id"
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --evidence) evidence=${2-}; shift ;;
      --fixed) fixed=1 ;;
      --dropped) dropped=1 ;;
      --pr) pr=${2-}; shift ;;
      *) refuse "unknown option $1" ;;
    esac
    shift
  done
  case "$id" in noticed-* | idea-*) ;; *) refuse "close takes a noticed- or idea- id (got $id)" ;; esac
  one_line --evidence "$evidence"
  [ -z "$pr" ] || one_line --pr "$pr"
  [ "$fixed" = 0 ] || [ "${id%%-*}" = noticed ] || refuse "--fixed records a noticed item firstmate fixed; an idea waits for his pick"
  [ "$fixed" = 0 ] || [ -n "$pr" ] || refuse "--fixed needs --pr <url>, so the Monday triage can link the fix"
  [ "$dropped" = 0 ] || [ "$fixed" = 0 ] || refuse "--fixed and --dropped do not combine"
  [ "$dropped" = 0 ] || [ "${id%%-*}" = noticed ] || refuse "--dropped records a noticed item firstmate dropped; an idea waits for his pick"
  settled="Settled $TODAY: $evidence${pr:+ ($pr)}"
  [ "$fixed" = 0 ] || { settled="$settled Fixed by firstmate on its own."; label=fixed; }
  [ "$dropped" = 0 ] || { settled="$settled Dropped by firstmate on its own."; label=dropped; }
  lock_state
  show=$("$TASKS" show "$id" --full 2>/dev/null) || { echo "fm-noticed: could not read $id" >&2; exit 1; }
  title=$(shown_field "$show" title)
  # Every idea is his build or skip: firstmate closes an open one only as a
  # duplicate it folds, or once his answer is recorded.
  if [ "${id%%-*}" = idea ] && [ "$(shown_field "$show" state)" != "done" ]; then
    case "$evidence" in
      "same as "*) ;;
      *)
        [ "$(hold_record "$show")" = released ] \
          || refuse "$id is an idea, his build or skip: close it only as a fold (--evidence \"same as <id>\"), or record his answer with: answer $id build|skip|keep|drop --words <his words>"
        ;;
    esac
  fi
  append_body "$id" "$settled" || { echo "fm-noticed: could not record the evidence on $id" >&2; exit 1; }
  if [ "$(shown_field "$show" state)" != "done" ]; then
    # Settling a noticed item closes its call too (the noticed-queue skill).
    FM_TASKS_AXI_CALLER=fm-noticed "$TASKS" "done" "$id" >/dev/null || { echo "fm-noticed: could not close $id" >&2; exit 1; }
  fi
  # An urgent row he has not been told about yet stays for the drain.
  if ! grep -q "^$id${TAB}now$TAB" "$UNSEEN" 2>/dev/null; then
    drop_unseen "$id"
    case "$label" in
      fixed) add_unseen "$id" fixed "$title - $evidence ($pr)" ;;
      dropped) add_unseen "$id" dropped "$title - $evidence" ;;
    esac
  fi
  printf 'closed: %s\n' "$id"
}

cmd_sightings() {
  local id
  if [ "${1:-}" = --drop ]; then
    shift
    [ $# -ge 1 ] || refuse "sightings --drop needs at least one id"
    for id in "$@"; do
      [[ $id =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || refuse "bad task id $id"
    done
    lock_state
    for id in "$@"; do
      if [ -n "$(sighting_line "$id")" ]; then
        drop_sighting "$id"
        printf 'dropped: %s\n' "$id"
      else
        printf 'absent: %s\n' "$id"
      fi
    done
    return 0
  fi
  [ $# -eq 0 ] || refuse "sightings takes no arguments, or --drop <id>..."
  [ ! -f "$SIGHTINGS" ] || cat "$SIGHTINGS"
}

cmd_waiting() {
  local id snapshot rows days title
  if [ "${1:-}" = --shown ]; then
    shift
    [ $# -ge 1 ] || refuse "waiting --shown needs at least one id"
    lock_state
    for id in "$@"; do
      [[ $id =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || refuse "bad task id $id"
      grep -Fxq -- "$id" "$WAITING_SHOWN" 2>/dev/null || printf '%s\n' "$id" >> "$WAITING_SHOWN"
      printf 'shown: %s\n' "$id"
    done
    return 0
  fi
  [ $# -eq 0 ] || refuse "waiting takes no arguments, or --shown <id>..."
  snapshot=$("$SCRIPT_DIR/fm-fleet-snapshot.sh" --contribution-input) \
    || { echo "fm-noticed: could not read the backlog snapshot" >&2; exit 1; }
  rows=$(printf '%s' "$snapshot" | jq -r '
    .backlog.records[]
    | select(.structured and .hold_bucket == "aged")
    | [.id, ((.hold_age_days // "?") | tostring), .title] | @tsv') \
    || { echo "fm-noticed: could not read the aged calls from the snapshot" >&2; exit 1; }
  [ -n "$rows" ] || return 0
  while IFS=$TAB read -r id days title; do
    grep -Fxq -- "$id" "$WAITING_SHOWN" 2>/dev/null && continue
    printf '%s\t%s\t%s\n' "$id" "$days" "$title"
  done <<< "$rows"
}

# intake_ids: the ids of every open (queued or in flight) noticed or idea row,
# one per line; fails when a listing fails.
intake_ids() {
  local state kind listing
  for state in queued in_flight; do
    for kind in noticed idea; do
      listing=$("$TASKS" list --state "$state" --kind "$kind" --fields hold_kind --limit 1000000) || return 1
      printf '%s\n' "$listing" | awk '/^tasks\[[0-9]+\]\{/ { rows = 1; next } rows && /^  / { id = substr($0, 3); sub(/,.*/, "", id); gsub(/"/, "", id); print id; next } { rows = 0 }'
    done
  done
}

# intake_snoozes <body>: the snoozes recorded since the row's last keep answer.
intake_snoozes() {
  printf '%s\n' "$1" | awk -v snoozed="^$INTAKE_SNOOZED [0-9]{4}-[0-9]{2}-[0-9]{2}[.]$" -v keep="^$INTAKE_ANSWER [0-9]{4}-[0-9]{2}-[0-9]{2}: keep - " '
    $0 ~ keep { n = 0; next }
    $0 ~ snoozed { n++ }
    END { print n + 0 }'
}

# intake_call <decoded-hold-reason>: the call an intake reason names, else -.
intake_call() {
  case "$1" in
    *", call: "*) printf '%s' "${1##*, call: }" ;;
    *) printf '%s' - ;;
  esac
}

# intake_show <id>: read an open intake row into INTAKE_SHOW, or say why not.
intake_show() {
  INTAKE_SHOW=$("$TASKS" show "$1" --full 2>/dev/null) || { echo "fm-noticed: could not read $1" >&2; return 1; }
  # A closed row keeps its hold fields, so it is refused first.
  [ "$(shown_field "$INTAKE_SHOW" state)" != "done" ] || { echo "fm-noticed: $1 is closed" >&2; return 1; }
  [ "$(hold_record "$INTAKE_SHOW")" = intake ] || { echo "fm-noticed: $1 is not in intake" >&2; return 1; }
}

cmd_intake() {
  local ids id show snoozes ask
  [ $# -eq 0 ] || refuse "intake takes no arguments"
  ids=$(intake_ids) || { echo "fm-noticed: could not list the backlog" >&2; exit 1; }
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    show=$("$TASKS" show "$id" --full 2>/dev/null) || { echo "fm-noticed: could not read $id" >&2; exit 1; }
    [ "$(hold_record "$show")" = intake ] || continue
    snoozes=$(intake_snoozes "$(shown_field "$show" body)")
    ask=build-or-skip
    [ "$snoozes" -lt "$INTAKE_SNOOZE_LIMIT" ] || ask=keep-or-drop
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$(shown_field "$show" kind)" "$(shown_field "$show" created)" \
      "$(intake_call "$(shown_field "$show" hold_reason)")" "$snoozes" "$ask" "$(shown_field "$show" title)"
  done <<< "$ids"
}

cmd_snooze() {
  local id snoozes body rc=0
  [ $# -ge 1 ] || refuse "snooze needs at least one id"
  lock_state
  for id in "$@"; do
    intake_show "$id" || { rc=1; continue; }
    body=$(shown_field "$INTAKE_SHOW" body)
    snoozes=$(intake_snoozes "$body")
    # From the limit on, the item is asked keep or drop, and no snooze counts.
    if [ "$snoozes" -lt "$INTAKE_SNOOZE_LIMIT" ]; then
      # One snooze a day, so a triage run again counts once.
      if ! printf '%s\n' "$body" | grep -Fxq "$INTAKE_SNOOZED $TODAY."; then
        append_body "$id" "$INTAKE_SNOOZED $TODAY." || { echo "fm-noticed: could not record the snooze on $id" >&2; rc=1; continue; }
        snoozes=$((snoozes + 1))
      fi
      printf 'snoozed: %s %s\n' "$id" "$snoozes"
    fi
    [ "$snoozes" -lt "$INTAKE_SNOOZE_LIMIT" ] \
      || printf 'keep-or-drop: %s (snoozed %s times: ask him keep or drop)\n' "$id" "$snoozes"
  done
  return "$rc"
}

# The backend this home's backlog resolves to (markdown, fleet-tasks, ...),
# or a diagnostic on stderr and status 1.
backlog_backend() {
  local data root
  data=$(fm_backlog_data_absolute "$DATA") || { echo "fm-noticed: data directory cannot be resolved: $DATA" >&2; return 1; }
  root=$(fm_backlog_root "$data") || { echo "fm-noticed: the backlog root cannot be resolved for $data" >&2; return 1; }
  fm_tasks_axi_backend "$root" || return 1
}

# The staged copy of his words an answer relays, removed at exit.
ANSWER_WORDS_FILE=''
cmd_answer() {
  local id=${1:-} verb=${2:-} his_words='' line backend
  local -a relay=()
  [ $# -ge 2 ] || refuse "answer needs an id and build, skip, keep or drop"
  shift 2
  while [ $# -gt 0 ]; do
    case "$1" in
      --words) his_words=${2-}; shift ;;
      *) refuse "unknown option $1" ;;
    esac
    shift
  done
  case "$verb" in build | skip | keep | drop) ;; *) refuse "answer takes build, skip, keep or drop (got $verb)" ;; esac
  case "$id" in noticed-* | idea-*) ;; *) refuse "answer takes a noticed- or idea- id (got $id)" ;; esac
  one_line --words "$his_words"
  lock_state
  intake_show "$id" || exit 1
  # A Fleet Tasks store keeps an idea his build or skip, so the close or the
  # lift that relays his answer carries his words (--words-file, sent as the
  # store's captain_words); a markdown backlog keeps them in the body line
  # alone, and its tasks-axi refuses the flag.
  if [ "$verb" != keep ]; then
    backend=$(backlog_backend) || exit 1
    if [ "$backend" = fleet-tasks ]; then
      ANSWER_WORDS_FILE=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-noticed-words.XXXXXX") \
        || { echo "fm-noticed: cannot stage the captain's words for $id" >&2; exit 1; }
      trap 'rm -f -- "$ANSWER_WORDS_FILE"; fm_lock_release "$LOCK"' EXIT
      printf '%s\n' "$his_words" > "$ANSWER_WORDS_FILE" \
        || { echo "fm-noticed: cannot stage the captain's words for $id" >&2; exit 1; }
      relay=(--words-file "$ANSWER_WORDS_FILE")
    fi
  fi
  line="$INTAKE_ANSWER $TODAY: $verb - $his_words"
  append_body "$id" "$line" || { echo "fm-noticed: could not record the answer on $id" >&2; exit 1; }
  case "$verb" in
    keep)
      printf 'kept: %s (in intake, its snoozes reset)\n' "$id"
      ;;
    build)
      FM_TASKS_AXI_CALLER=fm-noticed "$TASKS" unhold "$id" ${relay[@]+"${relay[@]}"} >/dev/null \
        || { echo "fm-noticed: $id records his build, but its intake hold could not be lifted; run FM_TASKS_AXI_CALLER=fm-noticed bin/fm-tasks-axi.sh unhold $id${relay[*]:+ --words-file <a private file holding his quoted words>}" >&2; exit 1; }
      printf 'built: %s (out of intake, ready to dispatch)\n' "$id"
      ;;
    skip | drop)
      append_body "$id" "Settled $TODAY: the captain answered $verb." \
        || { echo "fm-noticed: could not record the close on $id" >&2; exit 1; }
      FM_TASKS_AXI_CALLER=fm-noticed "$TASKS" "done" "$id" ${relay[@]+"${relay[@]}"} >/dev/null \
        || { echo "fm-noticed: $id records his $verb, but could not be closed" >&2; exit 1; }
      drop_unseen "$id"
      printf 'closed: %s (the captain answered %s)\n' "$id" "$verb"
      ;;
  esac
}

case "${1:-}" in
  file) shift; cmd_file "$@" ;;
  intake) shift; cmd_intake "$@" ;;
  snooze) shift; cmd_snooze "$@" ;;
  answer) shift; cmd_answer "$@" ;;
  waiting) shift; cmd_waiting "$@" ;;
  sightings) shift; cmd_sightings "$@" ;;
  close) shift; cmd_close "$@" ;;
  collect) shift; cmd_collect "$@" ;;
  list) shift; cmd_list "$@" ;;
  unseen) shift; cmd_unseen "$@" ;;
  shown) shift; cmd_shown "$@" ;;
  -h | --help | help) usage ;;
  *) usage >&2; exit 2 ;;
esac

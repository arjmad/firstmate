# shellcheck shell=bash
# fm-backlog-row-lib.sh - the shape of a backlog row: hold kinds, dates, and
# the Due: and Batch: body lines.
# Usage: . bin/fm-backlog-row-lib.sh
#
# Fork patch (docs/fork-decisions/2026-11-08-backlog-row-shape.md). A row
# answers who moves next (the `Owner:` line, bin/fm-backlog-owner-lib.sh), why
# not now (its hold kind), and when (its dates), in fixed fields; the title is
# the next action in plain words and carries no date.
#
# Hold kinds, used strictly:
#   captain   needs the captain's answer or his hands;
#   external  someone else must act, even when the captain owns the follow-up;
#   future    nothing to do until a date;
#   parked    someday.
# Future, parked and external holds carry their back-on date (tasks-axi's
# hold-until, which for an external wait is the recheck date), since that is
# what lifts them, except two undated external holds a script writes itself:
# a claim's (below) and the noticed queue's intake hold, an undated external
# hold whose reason opens with FM_BACKLOG_INTAKE_REASON_PREFIX, which keeps an
# idea or a noticed call out of dispatch and off the captain's calls until the
# Monday triage (fork patch, docs/fork-decisions/2026-12-10-noticed-intake-lane.md;
# bin/fm-noticed.sh owns it). A new captain call stays live with no back-on date, because
# tasks-axi lifts a hold on its date, and carries a due date only when an
# outside deadline exists (bin/fm-captain-hold.sh --due;
# docs/fork-decisions/2026-11-20-captain-call-due-is-a-real-deadline.md).
#
# Two dates stay apart. The back-on date is when the row comes back; the due
# date is the real deadline, and a snooze never moves it. tasks-axi has no due
# field and no labels, so both extra fields are body lines of their own, like
# the owner:
#
#   Due: YYYY-MM-DD
#   Batch: <tag>
#
# A Batch tag groups rows the captain works off together, and names its group
# by structured fields only (fork patch,
# docs/fork-decisions/2026-11-11-calls-grouped-by-what-it-takes.md):
#   Batch: place:<name>      an errand list for one place, such as
#                            `place:office`; <name> is a lowercase slug
#   Batch: board:<task-id>   a member of the board that task id carries
# A bare lowercase slug (`Batch: office`, written before the prefixes) still
# reads, and counts as a place list, but no writer takes one: a row is retagged
# `place:<name>` (docs/fork-decisions/2026-11-26-backlog-wrapper-audit-1124.md).
# fm_backlog_batch_class owns the group
# class a tag gives. bin/fm-captain-hold.sh `defer-batch` defers, and
# `answer-batch` answers, every captain call carrying one tag. A reader takes
# the last matching line, a writer replaces only that line, and a body that
# names none has none. Startup and board readers outside this file depend on
# this exact `Due:` format, and bin/fm-fleet-snapshot.sh reads the `Batch:`
# line with the same pattern.
#
# A row that waits on an ask to someone outside the fleet names that person
# on one more such line (fork patch, docs/fork-decisions/2026-11-28-asks-to-outside-people.md):
#
#   Asked: <person> YYYY-MM-DD [<ref>]
#
# <person> is one of FM_BACKLOG_ASK_PEOPLE, the date is the day the ask went
# out, and <ref> is where the ask lives: for sapna the id of the envelope
# firstmate left Nova, for sunita her list's item. bin/fm-asks.sh owns what
# each person's close does and lists the open asks with their age.
#
# A ship's row may also name the open rows its work carries, so its landing
# closes or rewrites them (fork patch,
# docs/fork-decisions/2026-11-26-landing-covers.md):
#
#   Covers: <id>[, <id>...]
#
# Only a line that opens with `Covers:` counts, and it holds row ids alone.
# bin/fm-teardown.sh reads it when it closes the ship's row and prints one
# `covers:` line per named row still open; the one row it closes itself is a
# released captain call the ship carried out (bin/fm-captain-hold.sh carried
# owns which qualify).
#
# A forwarding row is the row bin/fm-backlog-handoff.sh leaves in the source
# home when it hands a row to a secondmate, under the same id (fork patch,
# docs/fork-decisions/2026-12-01-handoff-forwarding-row.md). One body line
# names the secondmate that now holds the work:
#
#   Handed off to: <secondmate-id>
#
# The script header owns what else the row carries and when it is written;
# bin/fm-inbox.sh close-handed-off closes it. fm_backlog_forwarding_row is the
# one reader of that line. A forwarding row whose secondmate removed the work
# undone also carries the mate's reason on one field line, since its header
# reads done like any close:
#
#   Handoff failed: <the mate's reason>
#
# That line is the row's failed verdict: it is the field a requester that
# follows the row reads for a failure (Jade's my_handoffs, through the row's
# `jade-request:` line, once its reader takes this line over the header word).
# bin/fm-tasks-axi.sh `handoff-failed` reads, writes and clears it.
#
# A row an operator outside the helm has taken (a claim; fork patch,
# docs/fork-decisions/2026-12-07-backlog-claim-and-safe-writes.md) carries one
# more field line and an undated `external` hold whose reason opens with
# FM_BACKLOG_CLAIM_REASON_PREFIX, the hold that keeps the helm from
# dispatching it:
#
#   Claimed-by: <operator> <YYYY-MM-DDTHH:MM:SSZ> <generation>
#   (hold-kind: external) (hold: claimed by <operator>)
#
# <operator> is `cade`, `t3:<thread id>` or `claude:<session id>`
# (fm_backlog_claim_operator_valid); the time is the claim's, in UTC; the
# generation is `c<epoch seconds>.<8 hex digits>`, minted fresh by each claim,
# and is what a release or close of that claim must present; an operator's
# close leaves `Closed-by:` with the same three values in its place. A claim is live
# only while the row is open and both records agree (fm_backlog_claim_live);
# a line without its hold, or a hold without its line, is a claim to
# reconcile, never one to honor. bin/fm-tasks-axi.sh `claim` and `release`
# are its only writers and own the eligibility and generation checks.
#
# This file defines functions only.

# fm_backlog_hold_kind_valid <kind>: succeed for one of the four hold kinds.
fm_backlog_hold_kind_valid() {
  case "${1:-}" in
    captain|external|future|parked) return 0 ;;
  esac
  return 1
}

# Row kinds (tasks-axi's `kind` field, not a hold kind). tasks-axi stores any
# word, so this is the set firstmate files and reads: a ship, scout or task to
# run, a captain call (bin/fm-captain-hold.sh), a noticed problem or idea
# (the noticed-queue skill), ops work, and a public-followup (Relay).
# shellcheck disable=SC2034  # read by the scripts that source this file
FM_BACKLOG_ROW_KINDS='ship scout task captain noticed idea ops public-followup'

# fm_backlog_row_kind_valid <kind>: succeed for one of FM_BACKLOG_ROW_KINDS.
fm_backlog_row_kind_valid() {
  [[ "${1:-}" =~ ^[a-z-]+$ ]] || return 1
  case " $FM_BACKLOG_ROW_KINDS " in
    *" $1 "*) return 0 ;;
  esac
  return 1
}

# fm_backlog_date_valid <value>: succeed for a real YYYY-MM-DD calendar date.
fm_backlog_date_valid() {
  local value=${1:-} year month day max
  [[ "$value" =~ ^([0-9]{4})-([0-9]{2})-([0-9]{2})$ ]] || return 1
  year=$((10#${BASH_REMATCH[1]}))
  month=$((10#${BASH_REMATCH[2]}))
  day=$((10#${BASH_REMATCH[3]}))
  [ "$month" -ge 1 ] && [ "$month" -le 12 ] && [ "$day" -ge 1 ] || return 1
  case "$month" in
    4|6|9|11) max=30 ;;
    2)
      if [ $((year % 4)) -eq 0 ] && { [ $((year % 100)) -ne 0 ] || [ $((year % 400)) -eq 0 ]; }; then
        max=29
      else
        max=28
      fi
      ;;
    *) max=31 ;;
  esac
  [ "$day" -le "$max" ]
}

# fm_backlog_batch_valid <tag>: succeed for a tag a writer may record or a
# batch command may name, `place:<slug>` or `board:<task-id>`, each part
# lowercase; a bare legacy slug is refused. A board id is at most 116
# characters, so the board's `batch.board.<id>` item key stays within 128.
fm_backlog_batch_valid() {
  [[ "${1:-}" =~ ^place:[a-z0-9][a-z0-9-]{0,39}$ ]] \
    || [[ "${1:-}" =~ ^board:[a-z0-9][a-z0-9._-]{0,115}$ ]]
}

# fm_backlog_batch_class <tag>: print the group class a tag gives, `board` or
# `place` (a bare legacy slug is a place list).
fm_backlog_batch_class() {
  case "${1:-}" in
    board:*) printf 'board' ;;
    *) printf 'place' ;;
  esac
}

# shellcheck disable=SC2034  # read by the scripts that source this file
FM_BACKLOG_BATCH_RULE='a batch tag is place:<name> or board:<task-id> in lowercase letters, digits and dashes (a task id may also hold dots and underscores); a bare legacy slug still reads but is retagged place:<name>'

# fm_backlog_title_dated <title>: succeed when the title opens with a
# `[YYYY-MM-DD]` date, which belongs in the hold or the Due: line instead.
fm_backlog_title_dated() {
  [[ "${1:-}" =~ ^[[:space:]]*\[[0-9]{4}-[0-9]{2}-[0-9]{2}\] ]]
}

# The line pattern of a field. It avoids interval expressions so every awk
# reads it; fm_backlog_batch_valid bounds a tag's length where one is written.
# A reader takes the last matching line, and a value of `-` means the row has
# none: the writers put that line after quoted text, such as the captain's
# recorded words, that still holds a line of the field's shape, so the quoted
# line never reads as the row's own.
fm_backlog_row_field_pattern() {  # <due|batch|asked|handoff-failed|claimed-by>
  case "$1" in
    due) printf '%s' '^[[:space:]]*Due:[[:space:]]*([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]|-)[[:space:]]*$' ;;
    batch) printf '%s' '^[[:space:]]*Batch:[[:space:]]*((place:)?[a-z0-9][a-z0-9-]*|board:[a-z0-9][a-z0-9._-]*|-)[[:space:]]*$' ;;
    asked) printf '%s' '^[[:space:]]*Asked:[[:space:]]*((sapna|sunita) [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]( [A-Za-z0-9][A-Za-z0-9._-]*)?|-)[[:space:]]*$' ;;
    handoff-failed) printf '%s' '^[[:space:]]*Handoff failed:[[:space:]]*(.*[^[:space:]])[[:space:]]*$' ;;
    claimed-by) printf '%s' '^[[:space:]]*Claimed-by:[[:space:]]*((cade|t3:[A-Za-z0-9][A-Za-z0-9._-]*|claude:[A-Za-z0-9][A-Za-z0-9._-]*) [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z c[0-9][0-9]*\.[0-9a-f][0-9a-f]*|-)[[:space:]]*$' ;;
    *) return 1 ;;
  esac
}

fm_backlog_row_field_label() {  # <due|batch|asked|handoff-failed|claimed-by>
  case "$1" in
    due) printf 'Due' ;;
    batch) printf 'Batch' ;;
    asked) printf 'Asked' ;;
    handoff-failed) printf 'Handoff failed' ;;
    claimed-by) printf 'Claimed-by' ;;
    *) return 1 ;;
  esac
}

# The people an `Asked:` line may name; keep in step with its pattern above.
# shellcheck disable=SC2034  # read by the scripts that source this file
FM_BACKLOG_ASK_PEOPLE='sapna sunita'

# fm_backlog_asked_valid <value>: succeed for an `Asked:` value a writer may
# record, `<person> YYYY-MM-DD [<ref>]`, single-spaced.
fm_backlog_asked_valid() {
  local person date ref extra
  read -r person date ref extra <<<"${1:-}"
  [ -z "$extra" ] && [ "${1:-}" = "$person $date${ref:+ $ref}" ] || return 1
  case "$person" in sapna|sunita) ;; *) return 1 ;; esac
  fm_backlog_date_valid "$date" || return 1
  [ -z "$ref" ] || [[ "$ref" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,119}$ ]]
}

# fm_backlog_row_field_of_body <due|batch> <decoded-body>: print the recorded
# value, or nothing.
fm_backlog_row_field_of_body() {
  local pattern value
  pattern=$(fm_backlog_row_field_pattern "$1") || return 1
  value=$(printf '%s\n' "${2:-}" | sed -En "s/$pattern/\\1/p" | tail -1)
  [ "$value" = - ] || printf '%s\n' "$value"
}

# A row's domain (deep audit 5 a1-79): the first `domain=<domain>` body line,
# where <domain> is one of fleet-handoff's --domain values (its
# scripts/fm-handoff.sh owns the list, and its handoff rows already carry the
# line in their envelope). bin/fm-tasks-axi.sh add --domain writes it as the
# row's first body line, and bin/fm-spawn.sh reads it to pick a Claude worker's
# kit. The first line counts, not the last, because the writers put it first
# and a later one would sit in quoted text.
fm_backlog_domain_valid() {
  case "${1:-}" in ecomills|kempf|fleet|sapna) return 0 ;; esac
  return 1
}

# fm_backlog_row_domain_of_body <decoded-body>: print the value of the body's
# first `domain=` line, or nothing; a caller checks it with
# fm_backlog_domain_valid, so an unknown first value is never passed over for
# a later one.
fm_backlog_row_domain_of_body() {
  printf '%s\n' "${1:-}" \
    | sed -En 's/^[[:space:]]*domain=(.*[^[:space:]])?[[:space:]]*$/\1/p' | head -1
}

# fm_backlog_row_covers_of_body <decoded-body>: print each row id the body's
# `Covers:` lines name, once each and in order; a trailing `.`, `;` or `:` is
# dropped and ends that line's ids, since prose may follow it ("Covers: a.
# method=poteto-mode. Part of b."), and a token not shaped like a row id is
# skipped.
fm_backlog_row_covers_of_body() {
  printf '%s\n' "${1:-}" \
    | sed -En 's/^[[:space:]]*Covers:[[:space:]]*//p' \
    | awk '{
        n = split($0, tok, /[, \t]+/)
        for (i = 1; i <= n; i++) {
          t = tok[i]
          last = (t ~ /[.;:]+$/)
          sub(/[.;:]+$/, "", t)
          if (t ~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/ && !seen[t]++) print t
          if (last) break
        }
      }'
}

fm_backlog_row_trim_trailing_blank() {  # <text>
  local text=${1:-}
  while [ -n "$text" ] && [ -z "$(printf '%s\n' "$text" | tail -1 | tr -d '[:space:]')" ]; do
    text=$(printf '%s\n' "$text" | sed '$d')
  done
  printf '%s' "$text"
}

# fm_backlog_row_field_body_without <due|batch> <decoded-body>: print the body
# with its canonical (last) line of that field removed, adding nothing.
fm_backlog_row_field_body_without() {
  local pattern kept
  pattern=$(fm_backlog_row_field_pattern "$1") || return 1
  # Removing the line also drops a blank line before it that would otherwise
  # double up with the one after it.
  kept=$(printf '%s\n' "${2:-}" | PATTERN=$pattern awk '
    function blank(s) { return s ~ /^[[:space:]]*$/ }
    { line[NR] = $0 }
    $0 ~ ENVIRON["PATTERN"] { last = NR }
    END {
      drop = 0
      if (last > 1 && blank(line[last - 1]) && (last == NR || blank(line[last + 1]))) drop = last - 1
      for (i = 1; i <= NR; i++) if (i != last && i != drop) print line[i]
    }
  ')
  kept=$(fm_backlog_row_trim_trailing_blank "$kept")
  [ -z "$kept" ] || printf '%s\n' "$kept"
}

# fm_backlog_row_field_body_with <due|batch> <decoded-body> <value-or-empty>:
# print the body with its canonical (last) line of that field removed and,
# for a non-empty value, a new one at the end, above a trailing owner line so
# the owner stays last. Clearing a field whose shape still shows on an earlier
# line writes `-` instead, so that line never becomes the row's value.
fm_backlog_row_field_body_with() {
  local field=$1 body=${2:-} value=${3:-} pattern kept
  pattern=$(fm_backlog_row_field_pattern "$field") || return 1
  kept=$(fm_backlog_row_field_body_without "$field" "$body") || return 1
  if [ -z "$value" ] && printf '%s\n' "$kept" | grep -Eq "$pattern"; then
    value=-
  fi
  if [ -z "$value" ]; then
    [ -z "$kept" ] || printf '%s\n' "$kept"
    return 0
  fi
  fm_backlog_row_field_body_append "$field" "$kept" "$value"
}

# fm_backlog_row_field_body_append <due|batch> <decoded-body> <value>: print the
# body with a `<Label>: <value>` line added at the end, above a trailing owner
# line, removing nothing.
fm_backlog_row_field_body_append() {
  local field=$1 kept=${2:-} value=$3 label owner_line
  label=$(fm_backlog_row_field_label "$field") || return 1
  kept=$(fm_backlog_row_trim_trailing_blank "$kept")
  # A trailing owner line stays last (bin/fm-backlog-owner-lib.sh): detach it,
  # write the field on the rest, and put it back.
  owner_line=$(printf '%s\n' "$kept" | tail -1)
  if printf '%s\n' "$owner_line" | grep -Eq '^[[:space:]]*Owner:[[:space:]]*(arjun|fleet)[[:space:]]*$'; then
    kept=$(fm_backlog_row_trim_trailing_blank "$(printf '%s\n' "$kept" | sed '$d')")
  else
    owner_line=
  fi
  if [ -z "$kept" ]; then
    printf '%s: %s\n' "$label" "$value"
  elif printf '%s\n' "$kept" | tail -1 | grep -Eq '^(Due|Batch|Asked): '; then
    # Row fields written together stay one block.
    printf '%s\n%s: %s\n' "$kept" "$label" "$value"
  else
    printf '%s\n\n%s: %s\n' "$kept" "$label" "$value"
  fi
  [ -z "$owner_line" ] || printf '\n%s\n' "$owner_line"
}

# The reason prefix of a claim's hold; a hold reason may not open with it
# unless `claim` writes it.
# shellcheck disable=SC2034  # read by the scripts that source this file
FM_BACKLOG_CLAIM_REASON_PREFIX='claimed by '
# The reason prefix of the noticed queue's intake hold (see the header); a hold
# reason may not open with it unless bin/fm-noticed.sh writes it.
FM_BACKLOG_INTAKE_REASON_PREFIX='intake: '

# fm_backlog_intake_reason [<call>]: print the intake hold's reason, naming the
# call a noticed item needs when given. Plain text, never encoded, so every
# reader, Fleet Tasks' importer included, reads it as no captain hold.
fm_backlog_intake_reason() {
  printf '%swaits for the Monday triage%s' "$FM_BACKLOG_INTAKE_REASON_PREFIX" "${1:+, call: $1}"
}

# fm_backlog_intake_hold <hold-kind> <decoded-hold-reason> [<hold-until>]:
# succeed when those fields are an intake hold.
fm_backlog_intake_hold() {
  [ "${1:-}" = external ] || return 1
  case "${3:-}" in '' | - | null) ;; *) return 1 ;; esac
  case "${2:-}" in "$FM_BACKLOG_INTAKE_REASON_PREFIX"*) return 0 ;; esac
  return 1
}
# The row kinds a claim may take: work an operator can carry out itself. A
# captain call, an idea (his pick), a noticed row (bin/fm-noticed.sh closes
# it and keeps the queue's books), ops and public-followup rows stay the helm's.
# shellcheck disable=SC2034  # read by the scripts that source this file
FM_BACKLOG_CLAIM_KINDS='ship scout task'

# fm_backlog_claim_operator_valid <operator>: succeed for `cade`,
# `t3:<thread id>` or `claude:<session id>`, an id of letters, digits, dots,
# dashes and underscores, at most 128 characters, that opens with a letter or
# digit.
fm_backlog_claim_operator_valid() {
  [ "${1:-}" = cade ] \
    || [[ "${1:-}" =~ ^(t3|claude):[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]]
}

# fm_backlog_claim_generation_valid <generation>: succeed for a generation a
# claim mints, `c<epoch seconds>.<8 hex digits>`.
fm_backlog_claim_generation_valid() {
  [[ "${1:-}" =~ ^c[0-9]{1,12}\.[0-9a-f]{8}$ ]]
}

# fm_backlog_claim_generation_new: print a fresh generation.
fm_backlog_claim_generation_new() {
  local hex
  hex=$(od -An -N4 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
  [ "${#hex}" = 8 ] || hex=$(printf '%04x%04x' "$RANDOM" "$RANDOM")
  printf 'c%s.%s\n' "$(date -u +%s)" "$hex"
}

# fm_backlog_claim_live <state> <hold-kind> <decoded-hold-reason> <decoded-body>:
# when the row holds a live claim (see the header), print its
# `<operator> <utc> <generation>` and succeed; otherwise fail.
fm_backlog_claim_live() {
  local state=${1:-} kind=${2:-} reason=${3:-} value operator
  case "$state" in done) return 1 ;; esac
  [ "$kind" = external ] || return 1
  value=$(fm_backlog_row_field_of_body claimed-by "${4:-}")
  [ -n "$value" ] || return 1
  operator=${value%% *}
  [ "$reason" = "$FM_BACKLOG_CLAIM_REASON_PREFIX$operator" ] || return 1
  printf '%s\n' "$value"
}

# fm_backlog_forwarding_row <markdown-backlog> <id>: when the row <id> in that
# file is a forwarding row, print `<secondmate-id> <open|done> <held|unheld>`
# and succeed; otherwise fail. It reads the file itself, so a caller that pins
# a markdown backlog (the handoff and its watcher-side close) needs no
# tasks-axi process to tell a forwarding row from the work it stands for.
fm_backlog_forwarding_row() {
  [ -f "${1:-}" ] && [ -n "${2:-}" ] || return 1
  awk -v key="$2" '
    /^##[[:space:]]/ { if (capturing) exit; next }
    /^- \[[ x]\] / {
      if (capturing) exit
      rest = $0
      sub(/^- \[[ x]\] +/, "", rest)
      id = rest
      sub(/[ \t].*/, "", id)
      if (id == key) {
        capturing = 1
        closed = ($0 ~ /^- \[x\] /)
        held = ($0 ~ /\(hold-kind: [^()]*\)/ || $0 ~ /\(hold: [^()]*\)/)
      }
      next
    }
    capturing && /^[[:space:]]+Handed off to: [A-Za-z0-9._-]+[[:space:]]*$/ {
      mate = $0
      sub(/^[[:space:]]+Handed off to: /, "", mate)
      sub(/[[:space:]]+$/, "", mate)
    }
    END {
      if (mate == "") exit 1
      print mate, (closed ? "done" : "open"), (held ? "held" : "unheld")
    }
  ' "$1"
}

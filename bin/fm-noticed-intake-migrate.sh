#!/usr/bin/env bash
# fm-noticed-intake-migrate.sh - move a main home's open idea and noticed
# captain holds into the noticed queue's intake lane, or move them back.
#
# Usage:
#   fm-noticed-intake-migrate.sh [--reverse] [--apply]
#
# Without --apply it only prints what it would do (a dry run), one line per
# row it looks at; --apply does it. Run it in a main home, by this home's own
# absolute path; a secondmate home is refused, since its ideas and calls go to
# the main home. bin/fm-noticed.sh's header owns the intake lane (fork patch,
# docs/fork-decisions/2026-12-10-noticed-intake-lane.md).
#
# Forward looks at every open idea and noticed row held for the captain:
#   move: <id> (...)       an idea, or a noticed item's filing hold (its
#                          reason opens `Noticed by`), whose hold is undated
#                          or whose back-on date has passed
#   skipped: <id> (...)    with its reason: still deferred to a later date
#                          (his deferral stands; run again after it), a
#                          member of a Batch: group (it moves with its group's
#                          call), a secondmate's call mirrored here, an idea
#                          in flight, or a noticed row whose hold asks some
#                          other question
#   already: <id> (...)    already in intake
# A move closes and drops nothing. It writes the row's original hold (its
# stored reason, back-on date and owner) to state/noticed/intake-migration.tsv
# before it changes the row, then, under the row's control lock, replaces the
# captain hold with the intake hold, records the fleet as owner, and adds one
# dated `Moved to intake` body line. The body keeps every earlier line, the
# `Captain hold set:` stamp included.
#
# --reverse reads that file back. A row still in intake as the move left it,
# with no answer of his recorded since, gets its captain hold back exactly
# (the stored reason and back-on date; its stamp was never touched, so its
# hold age is unchanged), the captain as owner, and one `Moved back` body
# line, and its entry leaves the file:
#   restore: <id>          restored (or would be, in a dry run)
#   already: <id>          already held for the captain as recorded
#   skipped: <id> (...)    closed, answered or changed since the move; the
#                          entry stays
#
# Both directions are idempotent and resumable: a run stopped part way is run
# again. A row a stopped run left with its new hold but not its owner and note
# (forward: in intake with no `Moved to intake` line; reverse: held for the
# captain again with another owner than the file records) is finished, as a
# `move:` or `restore:` line saying so; a forward one that records his answer
# since is left for a hand fix and named on stderr, so no move note lands
# after his answer. Exit 0 when every row was settled or skipped, 1 when a row could not
# be read or written (named on stderr), 2 for a bad argument.
set -u
case "${1:-}" in -h | --help | help) awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; exit 0 ;; esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
TODAY=${FM_NOTICED_NOW:-$(date -u +%Y-%m-%d)}
TASKS="$SCRIPT_DIR/fm-tasks-axi.sh"
MANIFEST="$STATE/noticed/intake-migration.tsv"
RUN_LOCK="$STATE/noticed/intake-migration.lock"
TAB=$'\t'
MOVED_NOTE="Moved to intake $TODAY from a captain hold (bin/fm-noticed-intake-migrate.sh; --reverse restores it)."
BACK_NOTE="Moved back to a captain hold $TODAY (bin/fm-noticed-intake-migrate.sh --reverse)."

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"
# shellcheck source=bin/fm-backlog-owner-lib.sh
. "$SCRIPT_DIR/fm-backlog-owner-lib.sh"
# shellcheck source=bin/fm-backlog-row-lib.sh
. "$SCRIPT_DIR/fm-backlog-row-lib.sh"
# shellcheck source=bin/fm-parent-channel-lib.sh
. "$SCRIPT_DIR/fm-parent-channel-lib.sh"

refuse() {
  printf 'fm-noticed-intake-migrate: %s\n' "$*" >&2
  exit 2
}

warn() {
  printf 'fm-noticed-intake-migrate: %s\n' "$*" >&2
}

reverse=0 apply=0
while [ $# -gt 0 ]; do
  case "$1" in
    --reverse) reverse=1 ;;
    --apply) apply=1 ;;
    *) refuse "unknown argument $1 (usage: [--reverse] [--apply])" ;;
  esac
  shift
done

rc=0
fm_parent_channel_home_id "$FM_HOME" >/dev/null || rc=$?
[ "$rc" = 1 ] || refuse "$FM_HOME is a secondmate home; its ideas and calls belong to the main home, so run this there"

# The backlog as tasks-axi stores it, reasons undecoded, as
# bin/fm-captain-hold.sh reaches it.
raw_axi() {
  local data root backend file
  data=$(fm_backlog_data_absolute "$DATA") || return 1
  root=$(fm_backlog_root "$data") || return 1
  backend=$(fm_tasks_axi_backend "$root") || return 1
  if [ "$backend" = markdown ]; then
    file=$(fm_backlog_file "$data") || return 1
    (cd "$root" && fm_tasks_axi_retry_locked tasks-axi "$@" --file "$file")
  elif [ "$backend" = fleet-tasks ]; then
    (cd "$root" && fm_backlog_fleet_tasks_client "$root" && fm_tasks_axi_retry_locked tasks-axi "$@")
  else
    (cd "$root" && fm_tasks_axi_retry_locked tasks-axi "$@")
  fi
}

# Every raw_axi call runs in a command substitution, so a Fleet Tasks home's
# token is fetched once here, in this shell, for all of them to inherit.
if raw_root=$(fm_backlog_root "$(fm_backlog_data_absolute "$DATA" 2>/dev/null)" 2>/dev/null) \
    && [ "$(fm_tasks_axi_backend "$raw_root" 2>/dev/null)" = fleet-tasks ]; then
  fm_backlog_fleet_tasks_token
fi

# shown_field <show-output> <field>: the decoded value of one shown field,
# empty for tasks-axi's `-` marker.
shown_field() {
  local value
  value=$(printf '%s\n' "$1" | sed -n "s/^  $2: //p" | head -1)
  case "$value" in
    \"*\")
      value=$(printf '%s' "$value" | perl -MJSON::PP -e '
        local $/;
        my $v = JSON::PP->new->utf8->allow_nonref->decode(<STDIN>);
        binmode STDOUT, ":raw";
        utf8::encode($v) if utf8::is_utf8($v);
        print $v;
      ') || return 1
      ;;
  esac
  [ "$value" = - ] || printf '%s' "$value"
}

# open_ids <state>: the ids of that state's idea and noticed rows.
open_ids() {
  local kind listing
  for kind in idea noticed; do
    listing=$("$TASKS" list --state "$1" --kind "$kind" --fields hold_kind --limit 1000000) || return 1
    printf '%s\n' "$listing" | awk '/^tasks\[[0-9]+\]\{/ { rows = 1; next } rows && /^  / { id = substr($0, 3); sub(/,.*/, "", id); gsub(/"/, "", id); print id; next } { rows = 0 }'
  done
}

manifest_put() {  # <id> <raw-reason> <until> <owner>
  local tmp
  tmp=$(mktemp "$MANIFEST.XXXXXX") || return 1
  { [ ! -f "$MANIFEST" ] || awk -F "$TAB" -v id="$1" '$1 != id' "$MANIFEST"
    printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "${3:--}" "${4:--}" "$TODAY"; } > "$tmp" && mv "$tmp" "$MANIFEST"
}

manifest_drop() {  # <id>
  local tmp
  [ -f "$MANIFEST" ] || return 0
  tmp=$(mktemp "$MANIFEST.XXXXXX") || return 1
  awk -F "$TAB" -v id="$1" '$1 != id' "$MANIFEST" > "$tmp" && mv "$tmp" "$MANIFEST"
}

# body_with_note <body> <note> <owner|->: the body with <note> added as its
# last paragraph before the owner line, the owner being <owner>, or the one
# the body names for -.
body_with_note() {
  local owner=$3 kept
  [ "$owner" != - ] || owner=$(fm_backlog_owner_of_body "$1")
  [ -n "$owner" ] || { printf '%s\n\n%s\n' "$1" "$2"; return; }
  kept=$(fm_backlog_owner_body_with "$1" "$owner" | sed '$d')
  if [ -n "$kept" ]; then
    fm_backlog_owner_body_with "$kept

$2" "$owner"
  else
    fm_backlog_owner_body_with "$2" "$owner"
  fi
}

# write_body <id> <body>: replace a row's body through the wrapper.
write_body() {
  local tmp status=0
  tmp=$(mktemp "${TMPDIR:-/tmp}/fm-noticed-intake-migrate.XXXXXX") || return 1
  printf '%s\n' "$2" > "$tmp" && "$TASKS" update "$1" --body-file "$tmp" >/dev/null || status=1
  rm -f "$tmp"
  return "$status"
}

ROW_LOCK=
row_lock() {  # <id>
  ROW_LOCK="$STATE/.control-$1.lock"
  fm_lock_acquire_wait_max "$ROW_LOCK" 30 || { ROW_LOCK=; warn "the control lock for $1 was not freed within 30s; run again"; return 1; }
}

row_unlock() {
  [ -z "$ROW_LOCK" ] || fm_lock_release "$ROW_LOCK"
  ROW_LOCK=
}

# shellcheck disable=SC2329 # Registered by the EXIT trap below.
cleanup() {
  row_unlock
  fm_lock_release "$RUN_LOCK" 2>/dev/null || true
}

# forward_verdict <raw show>: print `move <call>` or `skipped <why>` or
# `already <why>` or nothing for a row that is no captain hold.
forward_verdict() {
  local show=$1 kind hold_kind until reason body call
  kind=$(shown_field "$show" kind)
  hold_kind=$(shown_field "$show" hold_kind)
  until=$(shown_field "$show" hold_until)
  reason=$(fm_hold_reason_decode "$(shown_field "$show" hold_reason)")
  if fm_backlog_intake_hold "$hold_kind" "$reason" "$until"; then
    echo "already in intake"
    return
  fi
  [ "$hold_kind" = captain ] || return 0
  body=$(shown_field "$show" body)
  if [ "$(shown_field "$show" state)" != queued ]; then
    echo "skipped an idea in flight; its work decides it"
  elif [ -n "$until" ] && [[ $until > $TODAY ]]; then
    echo "skipped his deferral to $until stands; run again after it"
  elif [ -n "$(fm_backlog_row_field_of_body batch "$body")" ]; then
    echo "skipped a member of Batch: $(fm_backlog_row_field_of_body batch "$body"); it moves with its group's call"
  elif printf '%s\n' "$body" | grep -q '^Secondmate call: '; then
    echo "skipped a secondmate's call mirrored here; it is answered there"
  elif [ "$kind" = noticed ] && ! [[ ${reason#\[*\] } == "Noticed by "* ]]; then
    echo "skipped its hold asks another question than its filing"
  else
    call=-
    [[ $reason =~ \(call:\ ([a-z-]+)\) ]] && call=${BASH_REMATCH[1]}
    echo "move $call"
  fi
}

forward_one() {  # <id>
  local id=$1 show verdict call raw until owner body note=''
  show=$(raw_axi show "$id" --full) || { warn "could not read $id"; return 1; }
  verdict=$(forward_verdict "$show")
  [ -n "$verdict" ] || return 0
  case "$verdict" in
    "already "*)
      if manifest_has "$id" && ! move_open "$(shown_field "$show" body)"; then
        finish_forward "$id" "$(shown_field "$show" body)"
        return
      fi
      printf 'already: %s (%s)\n' "$id" "${verdict#already }"; return 0 ;;
    "skipped "*) printf 'skipped: %s (%s)\n' "$id" "${verdict#skipped }"; return 0 ;;
  esac
  call=${verdict#move }
  case "$id" in noticed-kept-checkout-*) note='; a kept-checkout discard list, which the triage asks' ;; esac
  note="$(shown_field "$show" kind)$( [ "$call" = - ] || printf ', call: %s' "$call")$note"
  if [ "$apply" = 0 ]; then
    printf 'move: %s (%s)\n' "$id" "$note"
    return 0
  fi
  row_lock "$id" || return 1
  # Read again under the lock: the row may have moved since.
  show=$(raw_axi show "$id" --full) || { row_unlock; warn "could not read $id"; return 1; }
  [ "$(forward_verdict "$show")" = "$verdict" ] || { row_unlock; warn "$id changed while it was read; run again"; return 1; }
  raw=$(shown_field "$show" hold_reason)
  until=$(shown_field "$show" hold_until)
  body=$(shown_field "$show" body)
  owner=$(fm_backlog_owner_of_body "$body")
  manifest_put "$id" "$raw" "$until" "${owner:--}" || { row_unlock; warn "could not record $id's hold in $MANIFEST, so it was not moved"; return 1; }
  [ "$call" != - ] || call=
  FM_TASKS_AXI_CALLER=fm-noticed "$TASKS" hold "$id" --kind external --reason "$(fm_backlog_intake_reason "$call")" >/dev/null \
    || { row_unlock; warn "$id could not be put in intake; it is still held for the captain"; return 1; }
  write_body "$id" "$(body_with_note "$body" "$MOVED_NOTE" fleet)" \
    || { row_unlock; warn "$id is in intake, but its owner and move note were not written; run again"; return 1; }
  row_unlock
  printf 'move: %s (%s)\n' "$id" "$note"
}

manifest_has() {  # <id>
  [ -f "$MANIFEST" ] && awk -F "$TAB" -v id="$1" '$1 == id { found = 1 } END { exit !found }' "$MANIFEST"
}

# move_open <body>: the body records a move to intake that no move back
# followed (a row can go and come back more than once).
move_open() {
  printf '%s\n' "$1" | awk '/^Moved to intake .*bin\/fm-noticed-intake-migrate\.sh/ { n++ } /^Moved back to a captain hold .*bin\/fm-noticed-intake-migrate\.sh/ { n-- } END { exit !(n > 0) }'
}

# answered_since_back <body>: an answer of his is recorded after the last move
# back (or anywhere, when the row never came back).
answered_since_back() {
  printf '%s\n' "$1" | awk '/^Moved back to a captain hold .*bin\/fm-noticed-intake-migrate\.sh/ { a = 0; next } /^Intake answer / { a = 1 } END { exit !a }'
}

# finish_forward <id> <body as first read>: a row an earlier run put in intake
# but stopped before its owner and move note were written; write them now.
finish_forward() {
  local id=$1 show body
  # A move note after his answer would hide that answer from --reverse.
  answered_since_back "$2" && { warn "$id is in intake from a stopped run and records his answer since; set its owner by hand rather than add a move note after his answer"; return 1; }
  if [ "$apply" = 0 ]; then
    printf 'move: %s (finishing an earlier run: its owner and move note)\n' "$id"
    return 0
  fi
  row_lock "$id" || return 1
  show=$(raw_axi show "$id" --full) || { row_unlock; warn "could not read $id"; return 1; }
  body=$(shown_field "$show" body)
  if [ "$(forward_verdict "$show")" != "already in intake" ] || move_open "$body"; then
    row_unlock; warn "$id changed while it was read; run again"; return 1
  fi
  # A move note after his answer would hide that answer from --reverse.
  if answered_since_back "$body"; then
    row_unlock; warn "$id is in intake from a stopped run and records his answer since; set its owner by hand rather than add a move note after his answer"; return 1
  fi
  write_body "$id" "$(body_with_note "$body" "$MOVED_NOTE" fleet)" \
    || { row_unlock; warn "$id is in intake, but its owner and move note were not written; run again"; return 1; }
  row_unlock
  printf 'move: %s (finished an earlier run: its owner and move note)\n' "$id"
}

reverse_one() {  # <manifest line>
  local id raw until owner show body
  IFS=$TAB read -r id raw until owner _ <<< "$1"
  [ "$until" != - ] || until=
  # A captain hold always records him as owner; an entry with none gets him.
  [ "$owner" != - ] || owner=arjun
  show=$(raw_axi show "$id" --full 2>/dev/null) || { printf 'skipped: %s (no longer in the backlog)\n' "$id"; return 0; }
  if [ "$(shown_field "$show" hold_kind)" = captain ] && [ "$(shown_field "$show" hold_reason)" = "$raw" ]; then
    body=$(shown_field "$show" body)
    # An earlier run that restored the hold but stopped before the owner and
    # note: finish it before the entry goes.
    if move_open "$body" && [ "$(fm_backlog_owner_of_body "$body")" != "$owner" ]; then
      if [ "$apply" = 0 ]; then
        printf 'restore: %s (finishing an earlier run: its owner and note)\n' "$id"
        return 0
      fi
      row_lock "$id" || return 1
      show=$(raw_axi show "$id" --full) || { row_unlock; warn "could not read $id"; return 1; }
      body=$(shown_field "$show" body)
      write_body "$id" "$(body_with_note "$body" "$BACK_NOTE" "$owner")" \
        || { row_unlock; warn "$id is held for the captain again, but its owner and note were not written; run again"; return 1; }
      row_unlock
      manifest_drop "$id" || { warn "$id is restored, but $MANIFEST still names it"; return 1; }
      printf 'restore: %s (finished an earlier run: its owner and note)\n' "$id"
      return 0
    fi
    [ "$apply" = 0 ] || manifest_drop "$id" || { warn "could not update $MANIFEST"; return 1; }
    printf 'already: %s\n' "$id"
    return 0
  fi
  reverse_check "$show" || { printf 'skipped: %s (%s)\n' "$id" "$REVERSE_WHY"; return 0; }
  if [ "$apply" = 0 ]; then
    printf 'restore: %s\n' "$id"
    return 0
  fi
  row_lock "$id" || return 1
  show=$(raw_axi show "$id" --full) || { row_unlock; warn "could not read $id"; return 1; }
  reverse_check "$show" || { row_unlock; printf 'skipped: %s (%s)\n' "$id" "$REVERSE_WHY"; return 0; }
  body=$(shown_field "$show" body)
  raw_axi hold "$id" --reason "$raw" --kind captain ${until:+--until "$until"} >/dev/null \
    || { row_unlock; warn "$id could not get its captain hold back; it is still in intake"; return 1; }
  write_body "$id" "$(body_with_note "$body" "$BACK_NOTE" "$owner")" \
    || { row_unlock; warn "$id is held for the captain again, but its owner and note were not written; run again"; return 1; }
  row_unlock
  manifest_drop "$id" || { warn "$id is restored, but $MANIFEST still names it"; return 1; }
  printf 'restore: %s\n' "$id"
}

# reverse_check <raw show>: the row is open and in intake as a move left it,
# with no answer of his since; else REVERSE_WHY says why not.
REVERSE_WHY=
reverse_check() {
  local show=$1 body
  REVERSE_WHY=
  [ "$(shown_field "$show" state)" != "done" ] || { REVERSE_WHY="closed since the move"; return 1; }
  fm_backlog_intake_hold "$(shown_field "$show" hold_kind)" "$(shown_field "$show" hold_reason)" "$(shown_field "$show" hold_until)" \
    || { REVERSE_WHY="no longer in intake"; return 1; }
  body=$(shown_field "$show" body)
  move_open "$body" || { REVERSE_WHY="no move note in its body"; return 1; }
  if printf '%s\n' "$body" | awk '/^Moved to intake .*bin\/fm-noticed-intake-migrate\.sh/ { moved = 1; answered = 0; next } moved && /^Intake answer / { answered = 1 } END { exit !answered }'; then
    REVERSE_WHY="his answer is recorded since the move"
    return 1
  fi
  return 0
}

mkdir -p "$STATE/noticed" || exit 1
fm_lock_acquire_wait_max "$RUN_LOCK" 5 || refuse "another migration run holds $RUN_LOCK"
trap cleanup EXIT

status=0
[ "$apply" = 1 ] || echo "dry run: nothing is changed; pass --apply to do it"
if [ "$reverse" = 0 ]; then
  ids=$( { open_ids queued && open_ids in_flight; } ) || { warn "could not list the backlog"; exit 1; }
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    forward_one "$id" || status=1
  done <<< "$ids"
else
  [ -f "$MANIFEST" ] || { echo "nothing to reverse: $MANIFEST is absent"; exit 0; }
  entries=$(cat "$MANIFEST")
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    reverse_one "$line" || status=1
  done <<< "$entries"
fi
exit "$status"

#!/usr/bin/env bash
# fm-mate-calls.sh - one main-home row for each call a secondmate holds for the
# captain, and his answer on it delivered once to that secondmate's own hold.
#
# Usage: fm-mate-calls.sh sync [<secondmate-id>]
#
# A secondmate's bin/fm-captain-hold.sh `hold` keeps its row as the gate's
# record and publishes `needs-decision [key=captain-hold-<task>-<n>]: captain
# hold <task>: <reason>` on its parent channel, which this home holds as
# state/<secondmate-id>.status (docs/secondmate-parent-channel.md). The main
# home holds the call for the captain, so every surface that reads this
# backlog (Launchpad, bearings, the helm) shows it once and answers it through
# the one keyed intake. `sync` reads each registered secondmate's channel and,
# for each task's newest call there (an older key left open is one the
# secondmate moved past, and never takes the mirror back):
#
#   - mirror: a call still open there that this backlog does not carry is held
#     here under the same task id through `fm-captain-hold.sh hold
#     --secondmate <id> --secondmate-key <key>`, with the reason, kind and
#     choices its own hold stored, its title the call's question (else its
#     reason's first sentence), and a `Secondmate call: <id> <key>` body line.
#     A forwarding row bin/fm-backlog-handoff.sh left for the same row in the
#     same secondmate is held as the mirror. A mirror answered for an earlier
#     key reopens for the new one. A mirror Done retention archived before
#     its answer landed is never asked again: its answer is delivered from the
#     Done archive. Any other row under that id is a
#     `conflict:`, which firstmate settles: no second id is minted, because
#     Launchpad hides a secondmate's call by the id this backlog carries.
#     A secondmate home that keeps its backlog in the same Fleet Tasks store
#     holds its call as its own row (the row's `home` is its id): no mirror is
#     held for it and nothing is reported, because Launchpad shows that row
#     once as the secondmate's call, and only its own script answers it. A
#     row that a third home holds under the id is a `conflict:` (fork patch,
#     docs/fork-decisions/2026-12-11-fleet-tasks-homes.md).
#   - deliver: a call still open there whose mirror records the captain's
#     answer (`fm-captain-hold.sh mate-answer`) gets those exact words through
#     the secondmate's own `fm-captain-hold.sh deliver`, run with this home's
#     code under the secondmate home's paths for a local secondmate, and
#     through bin/fm-on.sh for a remote one. Its `answer` path keeps every
#     guard: an exact replay is a no-op, a second different answer is refused
#     (the first stands), and an answer for an earlier occurrence never lands
#     on a later call. The secondmate's `resolved` line for the key is the
#     receipt; until it arrives, every sync delivers again. A delivery that
#     can never land (exit 3) is recorded on the mirror with `mate-stale` and
#     reported `stale:` for firstmate; an unreachable secondmate, one whose
#     code has no `deliver` yet, or a backlog read here that failed or timed
#     out, is `pending:` and retried.
#   - retire: a call the secondmate's own script settled (its `resolved` line
#     reads `captain hold <task>: ...`: answered there, reconciled, or settled
#     by its PR) closes the open mirror bound to that key under a `reconciled`
#     record with the line as evidence (`mate-resolved`), never as his words.
#     A resolve the secondmate wrote by hand, such as handing its call up to
#     this home, leaves the mirror standing, because this home now holds it.
#     A mirror that is the forwarding row is never closed for the call: his
#     answer, or the secondmate's own settlement, puts it back on its
#     external hold for the outcome bin/fm-inbox.sh close-handed-off closes it
#     on, and the settlement marks it handed back once (`handed-back:`).
#
# A deferral ("Remind me" to a date) stays on the mirror: it schedules his own
# list, and the secondmate's work keeps waiting on the same call either way.
#
# Output: one line per change - `mirrored:`, `delivered:`, `already:`,
# `retired:`, `handed-back:`, `stale:`, `pending:` or `conflict:`, each naming the task id,
# the secondmate and the key; `unreadable:` names a secondmate whose sync was
# skipped because the backlog could not be read. Exits 0 when everything
# converged, 1 when any call is pending, stale or in conflict or a sync was
# skipped (the next sync retries those),
# 2 on a usage or setup error. bin/fm-watch.sh runs it (mate_calls_tick).
set -u

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  sync) shift ;;
  *) usage >&2; exit 2 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
REG="$DATA/secondmates.md"
HOLD="$SCRIPT_DIR/fm-captain-hold.sh"
# The remote route; FM_MATE_CALLS_ON stands in for bin/fm-on.sh in tests.
ON=${FM_MATE_CALLS_ON:-$SCRIPT_DIR/fm-on.sh}
export FM_HOME

# shellcheck source=bin/fm-classify-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-backlog-read-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-backlog-read-lib.sh"
# shellcheck source=bin/fm-backlog-row-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-backlog-row-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"

only=${1:-}
case "$only" in *[!A-Za-z0-9._-]*) echo "fm-mate-calls: invalid secondmate id: $only" >&2; exit 2 ;; esac
[ -f "$REG" ] && [ ! -L "$REG" ] || exit 0
command -v tasks-axi >/dev/null 2>&1 || { echo 'fm-mate-calls: tasks-axi is required' >&2; exit 2; }
DATA_ABS=$(fm_backlog_data_absolute "$DATA") || { echo "fm-mate-calls: data directory cannot be resolved: $DATA" >&2; exit 2; }

WORK=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-mate-calls.XXXXXX") || exit 2
trap 'rm -rf -- "$WORK"' EXIT
FAILED=0

# The task id and occurrence a `captain-hold-<task>-<n>` key names.
key_task() { local t=${1#captain-hold-}; printf '%s' "${t%-*}"; }
key_valid() {  # <key>
  local n=${1##*-} t
  case "$1" in captain-hold-?*-*) ;; *) return 1 ;; esac
  case "$n" in ''|0*|*[!0-9]*) return 1 ;; esac
  t=$(key_task "$1")
  case "$t" in ''|-*|*[!A-Za-z0-9._-]*) return 1 ;; esac
}

# The newest line in <status-file> whose own tag is <key>, never one whose
# prose quotes it.
key_line() {  # <status-file> <key>
  awk -v tag="[key=$2]" '{ sp = index($0, " ") } sp > 1 && substr($0, sp + 1, length(tag)) == tag { last = $0 } END { if (last != "") print last }' "$1" 2>/dev/null
}

# The text after a status line's tags: `verb [k=v]...: <note>`.
line_note() {  # <line>
  local rest=${1#*]: }
  [ "$rest" != "$1" ] || rest=${1#*: }
  printf '%s' "$rest"
}

# `<state> <hold-kind> <binding>` of the row <id> here, where hold-kind is
# `-` when unheld and binding is the newest `Secondmate call:` pair or `-`;
# `absent` when there is no such row, and `unreadable <why>` when the read
# failed (timed out, or the backend erred), which is no answer either way.
ROW_SHOW=
row_read() {  # <id>
  local state kind body binding
  if ! ROW_SHOW=$(fm_backlog_row_show "$DATA_ABS" "$1" --full 2>/dev/null); then
    if printf '%s\n' "$ROW_SHOW" | grep -q '^code: NOT_FOUND$'; then
      printf 'absent'
    else
      printf 'unreadable %s' "$(printf '%s' "$ROW_SHOW" | head -n 1 | cut -c1-200)"
    fi
    return 0
  fi
  state=$(printf '%s\n' "$ROW_SHOW" | sed -n 's/^  state: //p' | head -n 1)
  kind=$(printf '%s\n' "$ROW_SHOW" | sed -n 's/^  hold_kind: //p' | head -n 1)
  body=$(printf '%s\n' "$ROW_SHOW" | sed -n 's/^  body: //p' | head -n 1)
  case "$body" in \"*\") body=$(printf '%s' "$body" | jq -r . 2>/dev/null) || body='' ;; esac
  binding=$(printf '%s\n' "$body" | sed -n 's/^Secondmate call: \([A-Za-z0-9._-]* captain-hold-[A-Za-z0-9._-]*\)$/\1/p' | tail -n 1)
  case "$kind" in ''|null|'""') kind=- ;; esac
  printf '%s %s %s' "${state:-unknown}" "$kind" "${binding:--}"
}

# The Fleet Tasks home that holds row <id>, read past this home's scope
# (`show --any-home`): `main` for none, and for every row of a home that keeps
# its backlog elsewhere; `absent` when no home holds it; else `unreadable`.
row_home_of() {  # <id>
  local json
  [ "$(fm_tasks_axi_backend "$(fm_backlog_root "$DATA_ABS" 2>/dev/null)" 2>/dev/null)" = fleet-tasks ] || { printf 'main'; return 0; }
  if ! json=$(fm_backlog_row_show "$DATA_ABS" "$1" --json --any-home 2>&1); then
    case "$json" in *NOT_FOUND*) printf 'absent' ;; *) printf 'unreadable' ;; esac
    return 0
  fi
  printf '%s' "$json" | jq -r '.task.meta.home // "main"' 2>/dev/null || printf 'unreadable'
}

# A channel reason as its mirror stores it: an older hold's retired
# `default: X; releases <at>` segment becomes the `(recommended: X)` that
# `fm-captain-hold.sh hold` carries for a call with no options, and drops
# when the call has options (their `recommended:` already says it).
stored_form() {  # <reason>
  local r=$1
  local re='^\[(reversible); default: ([^]]+); releases [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z(; options: [^];]+; recommended: [^];]+)?(; ask: [^]]+)?\] (.*)$'
  if [[ "$r" =~ $re ]]; then
    if [ -n "${BASH_REMATCH[3]}" ]; then
      r="[${BASH_REMATCH[1]}${BASH_REMATCH[3]}${BASH_REMATCH[4]}] ${BASH_REMATCH[5]}"
    else
      r="[${BASH_REMATCH[1]}${BASH_REMATCH[4]}] ${BASH_REMATCH[5]} (recommended: ${BASH_REMATCH[2]})"
    fi
  fi
  printf '%s' "$r"
}

# Re-hold an open, unanswered mirror whose secondmate changed the call under
# the same key (its `choices`), keeping this home's deferral date.
refresh() {  # <mate> <key> <note> <until>
  local mate=$1 key=$2 note=$3 until=$4 id show stored reason held_until
  id=$(key_task "$key")
  reason=${note#"captain hold $id: "}
  [ -n "$reason" ] || return 0
  show=$(fm_backlog_row_show "$DATA_ABS" "$id" --full 2>/dev/null) || return 0
  # A Fleet Tasks mirror keeps its choices as options_json; compare the
  # reason they stand for.
  show=$(fm_ft_show_reason "$DATA_ABS" "$id" "$show")
  stored=$(printf '%s\n' "$show" | sed -n 's/^  hold_reason: //p' | head -n 1)
  case "$stored" in \"*\") stored=$(printf '%s' "$stored" | jq -r . 2>/dev/null) || return 0 ;; esac
  [ "$(fm_hold_reason_decode "$stored" 2>/dev/null)" != "$(stored_form "$reason")" ] || return 0
  held_until=$(printf '%s\n' "$show" | sed -n 's/^  hold_until: \([0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}\).*/\1/p' | head -n 1)
  mirror "$mate" "$key" "$note" "${until:-$held_until}" present
}

# Run `fm-captain-hold.sh deliver` in <mate>'s home, the decision on stdin.
deliver_to() {  # <mate> <id> <key> <decision-file>
  local mate=$1 id=$2 key=$3 file=$4 home
  if [ "$(secondmate_registry_field "$REG" "$mate" remote 2>/dev/null || true)" = 1 ]; then
    "$ON" --stdin "$mate" fm-captain-hold.sh deliver "$id" --key "$key" < "$file"
    return
  fi
  home=$(secondmate_registry_field "$REG" "$mate" home 2>/dev/null) || return 2
  [ -n "$home" ] && [ -d "$home" ] && [ -f "$home/.fm-secondmate-home" ] || {
    printf 'failed: %s (secondmate %s has no seeded home at %s)\n' "$id" "$mate" "${home:-?}"
    return 2
  }
  [ "$(cd "$home" && pwd -P)" != "$(cd "$FM_HOME" && pwd -P)" ] || return 2
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$HOLD" deliver "$id" --key "$key" < "$file"
}

# Hold the call <key> of <mate> here as its mirror. <row> is row_read's output.
mirror() {  # <mate> <key> <note> <until> <row>
  local mate=$1 key=$2 note=$3 until=$4 row=$5 id reason title ask out
  local -a args
  id=$(key_task "$key")
  reason=${note#"captain hold $id: "}
  [ -n "$reason" ] || reason="Secondmate $mate holds this call for you."
  ask=$(printf '%s' "$reason" | sed -n 's/^\[[^]]*; ask: \([^]]*\)\] .*/\1/p')
  title=${ask:-$(printf '%s' "$reason" | sed 's/^\[[^]]*\] //; s/[.!?] .*//')}
  title=$(printf '%s' "$title" | sed 's/^\[[^]]*\] *//' | cut -c1-120)
  [ -n "$title" ] || title="Secondmate $mate's call $id"
  args=(hold "$id" --reason "$reason" --secondmate "$mate" --secondmate-key "$key")
  [ "$row" != absent ] || args+=(--title "$title")
  [ -z "$until" ] || args+=(--until "$until")
  if out=$("$HOLD" "${args[@]}" 2>&1 >/dev/null); then
    printf 'mirrored: %s (secondmate %s, %s)\n' "$id" "$mate" "$key"
    return 0
  fi
  printf 'conflict: %s (secondmate %s, %s): %s\n' "$id" "$mate" "$key" \
    "$(printf '%s' "$out" | tr '\n' ' ' | sed 's/^fm-captain-hold: //' | cut -c1-300)"
  FAILED=1
}

# Deliver the answer the mirror of <key> records to <mate>.
deliver() {  # <mate> <key>
  local mate=$1 key=$2 id head bound rc out
  id=$(key_task "$key")
  rc=0
  "$HOLD" mate-answer "$id" > "$WORK/answer" 2>"$WORK/answer.err" || rc=$?
  [ "$rc" -ne 4 ] || return 0
  if [ "$rc" -ne 0 ]; then
    [ -s "$WORK/answer.err" ] || return 0
    out=$(sed 's/^fm-captain-hold: //' "$WORK/answer.err" | tr '\n' ' ' | sed 's/ *$//')
    # Only exit 5 is final (no words to deliver); a failed read (a timeout,
    # a backend error) is retried on the next sync.
    if [ "$rc" -ne 5 ]; then
      printf 'pending: %s (secondmate %s, %s): exit %s %s\n' "$id" "$mate" "$key" "$rc" "$(printf '%s' "$out" | cut -c1-300)"
      FAILED=1
      return 0
    fi
    # Final here; record it so it is reported once.
    "$HOLD" mate-stale "$id" --key "$key" --why "$out" >/dev/null 2>&1 || true
    printf 'stale: %s (secondmate %s, %s): %s\n' "$id" "$mate" "$key" "$out"
    FAILED=1
    return 0
  fi
  head=$(head -n 1 "$WORK/answer")
  bound=${head#* }
  [ "$bound" = "$mate $key" ] || return 0
  tail -n +2 "$WORK/answer" > "$WORK/decision"
  rc=0
  out=$(deliver_to "$mate" "$id" "$key" "$WORK/decision" 2>"$WORK/deliver.err") || rc=$?
  case "$rc" in
    0)
      case "$out" in
        delivered:*) printf 'delivered: %s (secondmate %s, %s)\n' "$id" "$mate" "$key" ;;
        *) printf 'already: %s (secondmate %s, %s)\n' "$id" "$mate" "$key" ;;
      esac
      ;;
    3)
      "$HOLD" mate-stale "$id" --key "$key" --why "${out#*"$id "}" >/dev/null 2>&1 \
        || printf 'fm-mate-calls: could not mark %s stale; the next sync reports it again\n' "$id" >&2
      printf 'stale: %s (secondmate %s, %s): %s\n' "$id" "$mate" "$key" "${out#*"$id "}"
      FAILED=1
      ;;
    *)
      printf 'pending: %s (secondmate %s, %s): exit %s %s\n' "$id" "$mate" "$key" "$rc" \
        "$(printf '%s %s' "$out" "$(head -c 300 "$WORK/deliver.err")" | tr '\n' ' ' | cut -c1-300)"
      FAILED=1
      ;;
  esac
}

# Close the open mirror of <key>, which <mate>'s own script settled.
retire() {  # <mate> <key> <line>
  local mate=$1 key=$2 line=$3 id out
  id=$(key_task "$key")
  printf 'Secondmate %s settled %s in its own home: %s\n' "$mate" "$key" "$(line_note "$line")" > "$WORK/evidence"
  if out=$("$HOLD" mate-resolved "$id" --secondmate "$mate" --key "$key" --evidence-file "$WORK/evidence" 2>&1); then
    case "$out" in
      retired:*) printf 'retired: %s (secondmate %s, %s)\n' "$id" "$mate" "$key" ;;
      handed-back:*) printf 'handed-back: %s (secondmate %s, %s)\n' "$id" "$mate" "$key" ;;
    esac
    return 0
  fi
  printf 'pending: %s (secondmate %s, %s): %s\n' "$id" "$mate" "$key" "$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-300)"
  FAILED=1
}

sync_mate() {  # <mate>
  local mate=$1 status=$STATE/$1.status open newest key verb note line until row state binding id tokens resolve ids archive archived fwd backlog row_home
  [ -f "$status" ] && [ -r "$status" ] && [ ! -L "$status" ] || return 0
  # The forwarding-row checks below parse this file (a fleet-tasks home's
  # snapshot, bin/fm-backlog-read-lib.sh); an unreadable store stops this
  # mate's sync rather than reading every row as absent.
  if ! backlog=$(fm_backlog_read_file "$DATA_ABS" "$STATE" "$DATA_ABS/backlog.md" 2>/dev/null); then
    printf 'unreadable: secondmate %s: the backlog could not be read; its calls wait for the next sync\n' "$mate"
    FAILED=1
    return 0
  fi
  open=$(status_open_decisions "$status" secondmate)
  # Keys a line declares as its own tag, never ones its prose quotes.
  tokens=$(sed -n 's/^[A-Za-z-]* \[key=\(captain-hold-[A-Za-z0-9._-]*\)\].*/\1/p' "$status" 2>/dev/null | LC_ALL=C sort -u)
  # Each task's newest call on the channel: an older key still open (its
  # occurrence closed without a receipt) is one the secondmate moved past.
  newest=$(printf '%s\n' "$tokens" | awk '/^captain-hold-.+-[1-9][0-9]*$/ {
      n = $0; sub(/.*-/, "", n); t = $0; sub(/^captain-hold-/, "", t); sub(/-[^-]*$/, "", t)
      if (!(t in max) || n + 0 > max[t] + 0) max[t] = n
    } END { for (t in max) print "captain-hold-" t "-" max[t] }')
  while IFS=$'\t' read -r key verb note; do
    [ "$verb" = needs-decision ] || continue
    key_valid "$key" || continue
    printf '%s\n' "$newest" | grep -qxF -- "$key" || continue
    id=$(key_task "$key")
    line=$(key_line "$status" "$key")
    until=$(printf '%s' "$line" | sed -n 's/.*\[until=\([0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}\)\].*/\1/p')
    row=$(row_read "$id")
    state=${row%% *}
    binding=${row#* }
    binding=${binding#* }
    case "$row" in
      unreadable*)
        # Retried on the next sync: a read that failed says nothing of the row.
        printf 'pending: %s (secondmate %s, %s): %s\n' "$id" "$mate" "$key" "$row"
        FAILED=1
        ;;
      absent)
        # This home reads by id only its own rows, so a call the secondmate's
        # own home holds in the store reads absent here: it is the mate's own
        # row, which Launchpad already shows once as that secondmate's, so no
        # mirror is held here and nothing is reported. A row another home
        # holds under that id is no mirror of this call either.
        row_home=$(row_home_of "$id")
        case "$row_home" in
          "$mate") continue ;;
          absent | main) ;;
          unreadable)
            printf 'pending: %s (secondmate %s, %s): its row'"'"'s home could not be read\n' "$id" "$mate" "$key"
            FAILED=1
            continue
            ;;
          *)
            printf 'conflict: %s (secondmate %s, %s): home %s holds the row under that id\n' "$id" "$mate" "$key" "$row_home"
            FAILED=1
            continue
            ;;
        esac
        # Done retention moved an answered mirror out before its delivery
        # landed: never ask him again, and deliver it from the archive. One
        # already marked stale was reported then.
        archived=''
        if archive=$(fm_backlog_markdown_archive "$DATA_ABS" 2>/dev/null) && [ -f "$archive" ]; then
          archived=$(awk -v want="Secondmate call: $mate $key" -v gone="Secondmate call stale: $key " '
            { sub(/^[ \t]+/, ""); sub(/[ \t]+$/, "") }
            $0 == want { found = 1 }
            index($0 " ", gone) == 1 { stale = 1 }
            END { print (stale ? "stale" : found ? "archived" : "") }' "$archive")
        fi
        case "$archived" in
          stale) ;;
          archived) deliver "$mate" "$key" ;;
          *) mirror "$mate" "$key" "$(line_note "$line")" "$until" absent ;;
        esac
        ;;
      *)
        # A row this home reads by id is its own (another home's reads absent).
        if [ "$binding" = "$mate $key" ]; then
          # Still held for him: refresh its question. Otherwise (closed, or a
          # forwarding row back on its outcome) deliver what it records.
          if [ "$state" != "done" ] && [ "$(printf '%s' "$row" | cut -d' ' -f2)" = captain ]; then
            refresh "$mate" "$key" "$(line_note "$line")" "$until"
          else
            deliver "$mate" "$key"
          fi
        elif [ "${binding%% *}" = "$mate" ]; then
          mirror "$mate" "$key" "$(line_note "$line")" "$until" "$row"
        elif [ "$binding" = - ] && [ "$state" != "done" ] \
          && [ "$(fm_backlog_forwarding_row "$backlog" "$id" 2>/dev/null | cut -d' ' -f1)" = "$mate" ]; then
          mirror "$mate" "$key" "$(line_note "$line")" "$until" "$row"
        else
          printf 'conflict: %s (secondmate %s, %s): this backlog holds another row under that id (%s)\n' \
            "$id" "$mate" "$key" "$binding"
          FAILED=1
        fi
        ;;
    esac
  done <<EOF
$open
EOF
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  # Only a row still open here can be retired, so one listing narrows the
  # channel's settled keys before any row is read.
  ids=$(fm_backlog_row_list "$DATA_ABS" 2>/dev/null | awk -F, '/^  [A-Za-z0-9._-]+,/ { id = $1; sub(/^ +/, "", id); if ($2 != "done") print id }')
  while IFS= read -r key; do
    key_valid "$key" || continue
    printf '%s\n' "$open" | cut -f1 | grep -qxF -- "$key" && continue
    id=$(key_task "$key")
    fwd=$(fm_backlog_forwarding_row "$backlog" "$id" 2>/dev/null || true)
    [ "${fwd%% *}" = "$mate" ] || printf '%s\n' "$ids" | grep -qxF -- "$id" || continue
    row=$(row_read "$id")
    case "$row" in unreadable*) continue ;; esac
    state=${row%% *}
    binding=${row#* }
    binding=${binding#* }
    # Bound to this call, or to an earlier one of this secondmate's whose
    # receipt was lost before this newer call settled.
    if [ "$binding" != "$mate $key" ]; then
      [ "${binding%% *}" = "$mate" ] || continue
      key_valid "${binding#* }" || continue
      [ "$(key_task "${binding#* }")" = "$id" ] && [ "${binding##*-}" -lt "${key##*-}" ] || continue
      printf '%s\n' "$newest" | grep -qxF -- "$key" || continue
    fi
    # A forwarding row is settled once whatever its state (its binding then
    # becomes a handed-back line); any other mirror only while still open.
    [ "${fwd%% *}" = "$mate" ] || [ "$state" != "done" ] || continue
    [ "$(status_key_closing_verb "$status" "$key")" = "$resolve" ] || continue
    line=$(key_line "$status" "$key")
    case "$(line_note "$line")" in "captain hold $id: "*) retire "$mate" "$key" "$line" ;; esac
  done <<EOF
$tokens
EOF
}

for status in "$STATE"/*.status; do
  [ -f "$status" ] || continue
  mate=${status##*/}
  mate=${mate%.status}
  [ -z "$only" ] || [ "$mate" = "$only" ] || continue
  secondmate_registry_line_for_id "$REG" "$mate" 2>/dev/null || continue
  sync_mate "$mate"
done
exit "$FAILED"

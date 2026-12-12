#!/usr/bin/env bash
# fm-ft-orphans.sh - find rows filed natively in Fleet Tasks that this home's
# backlog does not carry, and with --file carry each into it.
#
# Usage:
#   fm-ft-orphans.sh            report what --file would do; writes nothing
#   fm-ft-orphans.sh --file     file each orphan here, then mark its Fleet Tasks row
#   fm-ft-orphans.sh --help
#
# Interim bridge (backlog row noticed-launchpad-fleet-tasks-cutover-firstmate-writers,
# plan step 3): until the fresh re-import makes data/backlog.md read-only, an
# agent can file a row only in Fleet Tasks (apps/tasks) that firstmate never
# sees. This script lists this home's open rows over Fleet Tasks' HTTP API
# (GET /api/tasks?limit=2000&home=<home>, which returns every lane but done
# and dropped; the home is `main`, or a secondmate home's marker id)
# and treats a row as native when it carries no legacy_id and was not created
# by the importer (created_by legacy-import). An imported row keeps its
# firstmate id, so it is never an orphan, closed here or not.
#
# Each native row is routed by what it is:
#   captain call (lane captain, kind captain or owner arjun)
#       bin/fm-tasks-axi.sh add <ft-id> --kind captain with its whole body
#       (the add itself holds it for the captain), then bin/fm-captain-hold.sh hold <ft-id> --reason ... --kind ...
#       (--until the day after its wake date when scheduled). Its options_json choices ride
#       along as --options/--recommend/--ask only when the source names a
#       recommendation among them, and a set the hold command refuses is held
#       again without them; the options always stay verbatim in the body. A
#       tier of arjun-only or reversible becomes --kind; any other tier, or
#       none, files arjun-only.
#   noticed / idea
#       bin/fm-noticed.sh file noticed|idea <ft-id> (row noticed-<ft-id> or
#       idea-<ft-id>), so the noticed queue keeps its books.
#   ship / task / scout
#       bin/fm-tasks-axi.sh add <ft-id> --kind <kind> --priority <0-3>; a
#       scheduled row is then held --kind future --until the day after its
#       wake date (wake_date says why) and a
#       parked row --kind parked --until 30 days out, so neither becomes
#       dispatchable here.
# Every filed row names the Fleet Tasks id on a `Fleet Tasks row: <ft-id>`
# body line and keeps its original title on a `Fleet Tasks title:` line (the
# row's title drops a leading `[YYYY-MM-DD]`, which this backlog refuses); a
# due_at becomes --due. The firstmate id is the Fleet Tasks id itself whenever
# that is a valid slug (fm_id owns the mapping), so the step-4 re-import, which
# matches by id, meets the same row instead of a second one. Each row is
# re-read (GET /api/tasks/<id>) just before it is filed, so one claimed,
# linked or moved (to another lane or home) since the list was read is
# skipped. Every request names this home as x-fleet-expected-home, so the
# store refuses the close of a row a handoff took after that re-read.
#
# Not filed, only reported: a row with any claim, live or expired (another
# session holds it, and the operator token cannot close it until the claim is
# released or reaped); a row with a Fleet Tasks dependency on either end
# (closing it there would release its dependents while the work waits here,
# and the filing would drop the link); and a row in Sapna's domain or asked of
# her (her work stays outside this backlog).
#
# A second run files nothing twice. A row is already filed when its firstmate
# id shows in this backlog (open or Done) or as an archived `- [x] <id> ` row in
# the Done archive. A filing a run left part way (a scheduled or parked work
# row with no hold, or a captain row whose own hold was never recorded) is
# finished on the next --file run.
# After filing, and on any later run that finds the
# filed row carrying its `Fleet Tasks row:` line, --file marks the Fleet Tasks row:
# POST /api/tasks/<id>/done with a reason naming the firstmate row and
# expected_lane set to the lane just read. That is the only Fleet Tasks write.
# The operator token cannot close a captain row, so a captain call stays open
# in Fleet Tasks (reported `left-open`); the id check above keeps it from being
# filed twice. A refused mark is reported and retried on the next run.
#
# Output, one line each:
#   would-file: <ft-id> as <route> <fm-id> - <title>     (read-only run)
#   filed: <ft-id> as <route> <fm-id>
#   already-filed: <ft-id> (firstmate <fm-id>)
#   held: <ft-id> (<why>)                                (a retried hold)
#   note: <ft-id> <what changed>
#   marked: <ft-id> done in Fleet Tasks (firstmate <fm-id>)
#   left-open: <ft-id> (<why>)
#   skipped: <ft-id> (<why>)
#   error: <ft-id> <what failed>
#   FT_ORPHANS: <summary or warning>
#
# Environment:
#   FM_FT_URL       Fleet Tasks base URL; default the first line of
#                   config/fleet-tasks-orphans when it has one, else
#                   http://127.0.0.1:3109
#   FLEET_TASKS_TOKEN  bearer token; when unset, `fleet-api-key fleet-tasks
#                   --headers` supplies the headers when it is on PATH, and
#                   otherwise the request goes unauthenticated
#   FM_FT_AUTH_CMD  replaces that fleet-api-key command (JSON object of headers)
#   FM_FT_TIMEOUT   curl --max-time seconds per request (default 10)
# The token only ever travels in a 0600 header file curl reads (-H @file),
# never on a command line.
#
# Session start runs `--file` in its deferred half when config/fleet-tasks-orphans
# exists (bin/fm-bootstrap.sh); an unreachable Fleet Tasks there is a warning.
#
# A home whose backlog backend is fleet-tasks (bin/fm-tasks-axi-lib.sh
# fm_tasks_axi_backend) keeps its rows in Fleet Tasks itself, so no row there
# is an orphan: the script prints one `FT_ORPHANS: not needed` line, reads and
# writes nothing, and exits 0, and session start does not run it. A backend
# that cannot be resolved checks nothing and exits 3.
#
# Exit: 0 done (also nothing to do); 1 at least one row failed to file or
# mark; 2 usage; 3 Fleet Tasks unreachable or answered unusably (nothing filed).
set -u

case "${1:-}" in
  -h | --help | help) awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; exit 0 ;;
esac

MODE="report"
while [ $# -gt 0 ]; do
  case "$1" in
    --file) MODE="file" ;;
    *) echo "fm-ft-orphans: unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
  shift
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
export FM_HOME

TASKS_AXI="$SCRIPT_DIR/fm-tasks-axi.sh"
CAPTAIN_HOLD="$SCRIPT_DIR/fm-captain-hold.sh"
NOTICED="$SCRIPT_DIR/fm-noticed.sh"

# shellcheck source=bin/fm-tasks-axi-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
if ! backlog_root=$(fm_backlog_root "${FM_DATA_OVERRIDE:-$FM_HOME/data}" 2>/dev/null) \
  || ! backend=$(fm_tasks_axi_backend "$backlog_root" 2>/dev/null); then
  echo "FT_ORPHANS: this home's backlog backend cannot be resolved; orphan rows were not checked"
  exit 3
fi
if [ "$backend" = fleet-tasks ]; then
  echo "FT_ORPHANS: not needed: this home's backlog is the Fleet Tasks store, so no row there is an orphan"
  exit 0
fi

ft_home=$(fm_backlog_fleet_tasks_home "$backlog_root") || {
  echo "FT_ORPHANS: this home's .fm-secondmate-home marker holds no secondmate id; orphan rows were not checked"
  exit 3
}
command -v jq >/dev/null 2>&1 || { echo "FT_ORPHANS: jq is not installed; Fleet Tasks was not checked"; exit 3; }
command -v curl >/dev/null 2>&1 || { echo "FT_ORPHANS: curl is not installed; Fleet Tasks was not checked"; exit 3; }

url=${FM_FT_URL:-}
if [ -z "$url" ] && [ -f "$CONFIG/fleet-tasks-orphans" ]; then
  url=$(sed -n '/^[[:space:]]*#/d; /^[[:space:]]*$/d; s/[[:space:]]//g; p; q' "$CONFIG/fleet-tasks-orphans")
fi
url=${url:-http://127.0.0.1:3109}
url=${url%/}
timeout=${FM_FT_TIMEOUT:-10}
case "$timeout" in '' | *[!0-9]*) timeout=10 ;; esac

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-ft-orphans.XXXXXX") || { echo "FT_ORPHANS: could not create a scratch directory"; exit 3; }
trap 'rm -rf "$WORK"' EXIT
chmod 700 "$WORK"
HEADERS="$WORK/headers"
( umask 077; : > "$HEADERS" )

# Build the request headers without putting the token on any argv.
if [ -n "${FLEET_TASKS_TOKEN:-}" ]; then
  printf 'Authorization: Bearer %s\n' "$FLEET_TASKS_TOKEN" >> "$HEADERS"
else
  auth_cmd=${FM_FT_AUTH_CMD:-}
  if [ -z "$auth_cmd" ] && command -v fleet-api-key >/dev/null 2>&1; then
    auth_cmd='fleet-api-key fleet-tasks --headers'
  fi
  if [ -n "$auth_cmd" ]; then
    # shellcheck disable=SC2086 # the command is a word list by contract
    if ! $auth_cmd 2>/dev/null | jq -r 'to_entries[] | "\(.key): \(.value)"' >> "$HEADERS" 2>/dev/null; then
      echo "FT_ORPHANS: could not read Fleet Tasks credentials ($auth_cmd); Fleet Tasks was not checked"
      exit 3
    fi
  fi
fi
printf 'x-fleet-actor: firstmate-ft-orphans\nx-fleet-harness: firstmate\nx-fleet-expected-home: %s\nAccept: application/json\n' \
  "$ft_home" >> "$HEADERS"

# api <method> <path> [<json-body-file>]: prints the body to $WORK/resp and the
# HTTP status on stdout; a transport failure prints 000.
api() {
  local method=$1 path=$2 body=${3:-} code
  if [ -n "$body" ]; then
    code=$(curl -sS -m "$timeout" -X "$method" -H @"$HEADERS" -H 'Content-Type: application/json' \
      --data-binary @"$body" -o "$WORK/resp" -w '%{http_code}' "$url$path" 2>"$WORK/curl.err") || code=000
  else
    code=$(curl -sS -m "$timeout" -X "$method" -H @"$HEADERS" \
      -o "$WORK/resp" -w '%{http_code}' "$url$path" 2>"$WORK/curl.err") || code=000
  fi
  printf '%s' "${code:-000}"
}

api_error() {  # one line describing the last failed response
  local msg
  msg=$(jq -r '[.error, .message] | map(select(. != null)) | join(": ")' "$WORK/resp" 2>/dev/null)
  [ -n "$msg" ] || msg=$(head -c 200 "$WORK/curl.err" 2>/dev/null | tr '\n' ' ')
  printf '%s' "${msg:-no detail}"
}

# Every home's rows are read, so a row another home's open work depends on is
# still seen as a blocker; only this home's rows are candidates, since another
# firstmate home's native rows are that home's own (fork patch,
# docs/fork-decisions/2026-12-11-fleet-tasks-homes.md).
code=$(api GET "/api/tasks?limit=2000")
if [ "$code" != 200 ]; then
  if [ "$code" = 000 ]; then
    echo "FT_ORPHANS: Fleet Tasks at $url is unreachable ($(api_error)); orphan rows were not checked"
  else
    echo "FT_ORPHANS: Fleet Tasks at $url answered HTTP $code ($(api_error)); orphan rows were not checked"
  fi
  exit 3
fi
if ! jq -e '.tasks | type == "array"' "$WORK/resp" >/dev/null 2>&1; then
  echo "FT_ORPHANS: Fleet Tasks at $url answered without a task list; orphan rows were not checked"
  exit 3
fi
cp "$WORK/resp" "$WORK/list.json"
total=$(jq '.tasks | length' "$WORK/list.json")
[ "$total" -lt 2000 ] || echo "FT_ORPHANS: warning: Fleet Tasks returned its 2000-row limit; rows past it were not checked"

# One line per native row, oldest first: id, route, skip reason, lane, split
# by the unit separator (a tab would collapse an empty skip field).
jq -r --arg home "$ft_home" '
  [.tasks[] | (.blocked_by // [])[]] as $blockers
  | .tasks
  | map(select((.home // "main") == $home))
  | map(select((.legacy_id // null) == null and (.created_by // "") != "legacy-import"))
  | sort_by(.created_at // "")
  | .[]
  | (if .lane == "captain" or .kind == "captain" or .owner == "arjun" then "captain"
     elif .kind == "noticed" then "noticed"
     elif .kind == "idea" then "idea"
     else "task" end) as $route
  | (if .domain == "sapna" or .asked_person == "sapna" then "Sapna'"'"'s domain; not filed here"
     elif .claim != null
       then "claimed by \(.claim.claimed_by // "unknown"); not filed until its claim is released or reaped"
     elif ((.blocked_by // []) | length) > 0 or (.id | IN($blockers[]))
       then "it has Fleet Tasks dependency links this filing would lose; left in Fleet Tasks"
     else "" end) as $skip
  | [.id, $route, $skip, .lane] | join("\u001f")
' "$WORK/list.json" > "$WORK/native.rows" || { echo "FT_ORPHANS: could not read Fleet Tasks' task list"; exit 3; }

ARCHIVE=$("$TASKS_AXI" archive-path 2>/dev/null) || ARCHIVE=''

row_json() { jq -c --arg id "$1" '.tasks[] | select(.id == $id)' "$WORK/list.json"; }

shown_body() {  # <fm-id>: the row's decoded body, empty when absent
  local show value
  show=$("$TASKS_AXI" show "$1" --full 2>/dev/null) || return 1
  value=$(printf '%s\n' "$show" | sed -n 's/^  body: //p' | head -1)
  case "$value" in
    \"*\") printf '%s' "$value" | jq -r . 2>/dev/null ;;
    -) ;;
    *) printf '%s' "$value" ;;
  esac
}

# known <fm-id>: 0 when the backlog or the Done archive has the row; sets
# KNOWN_MARKED=1 when it carries the Fleet Tasks marker for $2.
known() {
  local id=$1 ft=$2 body
  KNOWN_MARKED=0
  if body=$(shown_body "$id"); then
    case "$body" in *"Fleet Tasks row: $ft"*) KNOWN_MARKED=1 ;; esac
    return 0
  fi
  if [ -n "$ARCHIVE" ] && [ -f "$ARCHIVE" ] && grep -qF -- "- [x] $id " "$ARCHIVE"; then
    # The marker must sit in that same archived row: from its `- [x] <id> `
    # line up to the next row or section.
    awk -v head="- [x] $id " -v mark="Fleet Tasks row: $ft" '
      index($0, head) == 1 { inrow = 1 }
      inrow && /^(- \[|## )/ && index($0, head) != 1 { inrow = 0 }
      inrow && index($0, mark) { found = 1; exit }
      END { exit !found }' "$ARCHIVE" && KNOWN_MARKED=1
    return 0
  fi
  return 1
}

one_line() { tr '\r\n\t' '   ' | sed 's/  */ /g; s/^ //; s/ $//'; }

# safe_title: a title no command reads as a flag, and with no leading
# `[YYYY-MM-DD]` date, which fm-tasks-axi.sh refuses (the body keeps the
# original title).
safe_title() {
  local t
  t=$(printf '%s' "$1" | one_line | sed -E 's/^\[[0-9]{4}-[0-9]{2}-[0-9]{2}\][[:space:]]*//')
  case "$t" in -*) t="Fleet Tasks: $t" ;; esac
  printf '%s' "${t:-Fleet Tasks row}"
}

# fm_id <ft-id> <route>: the firstmate id for a Fleet Tasks row. It is the
# Fleet Tasks id itself whenever that is a valid lowercase-kebab slug (every
# generated ft-<hex> id is), so step 4's re-import meets the same row; an
# id Fleet Tasks allows but this backlog does not (capitals, `_`, `.`) is
# lowercased with each other run of characters turned into one `-`. A noticed
# or idea row gets fm-noticed.sh's noticed-<slug> or idea-<slug> id.
fm_id() {
  local slug
  slug=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')
  case "$2" in
    noticed | idea) slug=${slug#noticed-}; slug=${slug#idea-}; printf '%s-%s' "$2" "$slug" ;;
    *) printf '%s' "$slug" ;;
  esac
}

add_due() {  # <args-array-name> <row-json>: append --due when the row has one
  local due
  due=$(jq -r '.due_at // "" | .[0:10]' <<<"$2")
  [ -z "$due" ] || eval "$1+=(--due \"\$due\")"
}

# still_fileable <ft-id> <lane>: re-read one row; print why not and fail when
# it is gone, closed, moved to another lane or home, claimed or now has a
# dependency.
still_fileable() {
  local code
  code=$(api GET "/api/tasks/$1")
  if [ "$code" != 200 ]; then
    printf 'could not re-read it before filing (HTTP %s: %s)' "$code" "$(api_error)"
    return 1
  fi
  jq -r --arg lane "$2" --arg home "$ft_home" '
    if (.task.home // "main") != $home then "it moved to home \(.task.home // "main") since the list was read"
    elif .task.lane != $lane then "it moved to lane \(.task.lane) since the list was read"
    elif .claim != null then "claimed by \(.claim.claimed_by // "unknown") since the list was read"
    elif ((.deps // []) | length) > 0 then "it has Fleet Tasks dependency links this filing would lose; left in Fleet Tasks"
    else empty end' "$WORK/resp" | grep . && return 1
  return 0
}

# The body block every filed row carries, then the row's own body.
write_body() {  # <row-json> <file>
  jq -r '
    "Filed from Fleet Tasks by bin/fm-ft-orphans.sh.",
    "Fleet Tasks title: \(.title // "")",
    "Fleet Tasks row: \(.id) (lane \(.lane), kind \(.kind), priority \(.priority // "-"), domain \(.domain // "-"), created \(.created_at // "-") by \(.created_by // "-"))",
    (if .options_json != null then "Fleet Tasks options: \(.options_json | tojson)" else empty end),
    (if .wake_at != null then "Fleet Tasks wake_at: \(.wake_at)" else empty end),
    (if .due_at != null then "Fleet Tasks due_at: \(.due_at)" else empty end),
    (if (.body // "") != "" then "", .body else empty end)
  ' <<<"$1" > "$2"
}

# wake_date <row-json>: the back-on date for a scheduled row's hold. A hold
# lifts at the start of its --until date, so this is the day after the wake
# time's local date: the row comes back up to a day late, never early.
wake_date() {
  # Local calendar date first, then one calendar day on in UTC arithmetic, so
  # a daylight-saving change cannot leave the date unchanged.
  jq -r '(.wake_at // "") | if . == "" then "" else
    (sub("\\.[0-9]+"; "") | fromdateiso8601? // empty | strflocaltime("%Y-%m-%d")
      | strptime("%Y-%m-%d") | mktime + 86400 | strftime("%Y-%m-%d")) end' <<<"$1"
}

# The reason fm-tasks-axi.sh's add gives the generic filing hold it places on a
# new captain-kind row; while a row still carries exactly that hold, the call's
# own hold has not landed.
FILING_HOLD_REASON='[arjun-only] only you can take this step: '

# hold_captain <ft-id> <row-json>: hold the filed row for the captain. Its
# choices ride along only when the source names a recommendation among them;
# fm-captain-hold.sh owns their limits, so a refused set of choices is held
# again without them (the body already carries the options verbatim).
hold_captain() {  # <fm-id> <row-json>
  local fm=$1 row=$2 ft reason tier kind until joined rec ask
  local -a base args
  ft=$(jq -r .id <<<"$row")
  reason=$(jq -r '.options_json.note // .options_json.ask // .title // "Fleet Tasks captain call"' <<<"$row" 2>/dev/null | one_line)
  case "$reason" in '['*) reason="Fleet Tasks: $reason" ;; esac
  tier=$(jq -r '.options_json.tier // ""' <<<"$row" 2>/dev/null)
  case "$tier" in arjun-only | reversible) kind=$tier ;; *) kind=arjun-only ;; esac
  base=(hold "$fm" --reason "$reason" --kind "$kind")
  until=$(wake_date "$row")
  [ "$(jq -r .lane <<<"$row")" != scheduled ] || [ -z "$until" ] || base+=(--until "$until")
  # A label holding `|` would split into extra choices, so such a set rides
  # only in the body.
  joined=$(jq -r '[.options_json.options // [] | .[] | if type == "string" then . else (.label // .title // .text // "") end
    | gsub("[\r\n\t]"; " ")] | if any(.[]; contains("|")) then "" else join("|") end' <<<"$row" 2>/dev/null)
  rec=$(jq -r '.options_json.recommended // .options_json.recommend // ""' <<<"$row" 2>/dev/null | one_line)
  args=("${base[@]}")
  case "|$joined|" in
    '||') ;;
    *"|$rec|"*)
      if [ -n "$rec" ]; then
        args+=(--options "$joined" --recommend "$rec")
        ask=$(jq -r '.options_json.ask // ""' <<<"$row" | one_line)
        [ -z "$ask" ] || args+=(--ask "$ask")
      fi
      ;;
  esac
  if ! "$CAPTAIN_HOLD" "${args[@]}" >"$WORK/out" 2>&1; then
    if [ "${#args[@]}" = "${#base[@]}" ]; then
      echo "error: $ft captain hold failed: $(one_line < "$WORK/out" | cut -c1-300); the next run retries the hold"
      return 1
    fi
    echo "note: $ft choices did not fit a captain hold ($(one_line < "$WORK/out" | cut -c1-200)); held without them, options kept in the body"
    "$CAPTAIN_HOLD" "${base[@]}" >"$WORK/out" 2>&1 \
      || { echo "error: $ft captain hold failed: $(one_line < "$WORK/out" | cut -c1-300); the next run retries the hold"; return 1; }
  fi
}

# The row is added with its whole body first. fm-tasks-axi.sh holds a new
# captain-kind row for the captain on add (its filing hold); hold_captain then
# records the call's own kind, reason, choices and date, and a run cut off
# anywhere before that record is finished by the next run (needs_hold).
file_captain() {  # <fm-id> <row-json>
  local fm=$1 row=$2 ft title repo prio
  local -a args
  ft=$(jq -r .id <<<"$row")
  title=$(safe_title "$(jq -r '.title // ""' <<<"$row")")
  repo=$(jq -r '.repo // "firstmate"' <<<"$row")
  prio=$(jq -r '(.priority // "p2") | ltrimstr("p")' <<<"$row")
  case "$prio" in [0-3]) ;; *) prio=2 ;; esac
  write_body "$row" "$WORK/body"
  printf '\nOwner: arjun\n' >> "$WORK/body"
  args=(add "$fm" "$title" --kind captain --repo "$repo" --priority "$prio" --body-file "$WORK/body")
  add_due args "$row"
  "$TASKS_AXI" "${args[@]}" >"$WORK/out" 2>&1 \
    || { echo "error: $ft add failed: $(one_line < "$WORK/out" | cut -c1-300)"; return 1; }
  hold_captain "$fm" "$row"
}

# hold_deferred <ft-id> <row-json>: a scheduled or parked work row stays out of
# dispatch here as it was there.
# Every hold here needs a back-on date: a scheduled row's wake date, else (a
# parked row, or a scheduled one with none) a review 30 days out.
hold_deferred() {  # <fm-id> <row-json>
  local fm=$1 row=$2 ft lane until review
  ft=$(jq -r .id <<<"$row")
  lane=$(jq -r .lane <<<"$row")
  review=$(jq -rn 'now + 30 * 86400 | strftime("%Y-%m-%d")')
  case "$lane" in
    scheduled)
      until=$(wake_date "$row")
      if [ -n "$until" ]; then
        "$TASKS_AXI" hold "$fm" --reason "scheduled in Fleet Tasks to wake $(jq -r .wake_at <<<"$row")" --kind future --until "$until" >"$WORK/out" 2>&1
      else
        "$TASKS_AXI" hold "$fm" --reason "scheduled in Fleet Tasks with no wake date" --kind parked --until "$review" >"$WORK/out" 2>&1
      fi
      ;;
    parked) "$TASKS_AXI" hold "$fm" --reason "parked in Fleet Tasks" --kind parked --until "$review" >"$WORK/out" 2>&1 ;;
    *) return 0 ;;
  esac || { echo "error: $ft deferral hold failed: $(one_line < "$WORK/out" | cut -c1-300); the next run retries the hold"; return 1; }
}

# needs_hold <route> <fm-id> <lane>: 0 when an open filed row still lacks the
# hold its filing owes (a run cut off part way). For a work row that is a
# scheduled or parked row with no hold; for a captain row, one that still
# carries only the generic filing hold its add placed (or no hold and no
# captain resolution), so a call someone answered, deferred or re-held is
# never touched.
needs_hold() {
  local route=$1 fm=$2 lane=$3 show body
  case "$route" in
    task) case "$lane" in scheduled | parked) ;; *) return 1 ;; esac ;;
    captain) ;;
    *) return 1 ;;
  esac
  show=$("$TASKS_AXI" show "$fm" --full 2>/dev/null) || return 1
  printf '%s\n' "$show" | grep -q '^  state: queued$' || return 1
  if [ "$route" = task ]; then
    printf '%s\n' "$show" | grep -q '^  held: no$'
    return
  fi
  if printf '%s\n' "$show" | grep -q '^  held: no$'; then
    body=$(shown_body "$fm") || return 1
    case "$body" in *'Resolution recorded by fm-captain-hold'*) return 1 ;; esac
    return 0
  fi
  printf '%s\n' "$show" | grep -q '^  hold_until: "*-"*$' || return 1
  printf '%s\n' "$show" | grep -qF "  hold_reason: \"$FILING_HOLD_REASON"
}

file_noticed() {  # <fm-id> <row-json> <noticed|idea>
  local fm=$1 row=$2 kind=$3 ft slug title why from evidence repo
  local -a args
  ft=$(jq -r .id <<<"$row")
  slug=${fm#"$kind"-}
  title=$(safe_title "$(jq -r '.title // ""' <<<"$row")")
  why=$(jq -r '(.body // "") | split("\n") | map(select(test("\\S"))) | .[0] // ""' <<<"$row" | one_line | cut -c1-400)
  [ -n "$why" ] || why=$title
  from="fleet-tasks:$(jq -r '.created_by // "unknown"' <<<"$row" | one_line)"
  write_body "$row" "$WORK/block"
  evidence=$(one_line < "$WORK/block")
  args=(file "$kind" "$slug" --title "$title" --why "$why" --from "$from" --evidence "$evidence")
  repo=$(jq -r '.repo // ""' <<<"$row")
  [ -z "$repo" ] || args+=(--repo "$repo")
  "$NOTICED" "${args[@]}" >"$WORK/out" 2>&1 || { echo "error: $ft noticed filing failed: $(one_line < "$WORK/out" | cut -c1-300)"; return 1; }
}

file_task() {  # <fm-id> <row-json>
  local fm=$1 row=$2 ft title kind prio repo
  local -a args
  ft=$(jq -r .id <<<"$row")
  title=$(safe_title "$(jq -r '.title // ""' <<<"$row")")
  kind=$(jq -r '.kind // "task"' <<<"$row")
  case "$kind" in ship | scout | task) ;; *) kind=task ;; esac
  prio=$(jq -r '(.priority // "p2") | ltrimstr("p")' <<<"$row")
  case "$prio" in [0-3]) ;; *) prio=2 ;; esac
  write_body "$row" "$WORK/body"
  args=(add "$fm" "$title" --kind "$kind" --priority "$prio" --body-file "$WORK/body")
  repo=$(jq -r '.repo // ""' <<<"$row")
  [ -z "$repo" ] || args+=(--repo "$repo")
  add_due args "$row"
  "$TASKS_AXI" "${args[@]}" >"$WORK/out" 2>&1 || { echo "error: $ft add failed: $(one_line < "$WORK/out" | cut -c1-300)"; return 1; }
  hold_deferred "$fm" "$row"
}

mark() {  # <ft-id> <fm-id> <lane>
  local ft=$1 fm=$2 lane=$3 code
  jq -n --arg fm "$fm" --arg lane "$lane" \
    '{reason: "Filed in the firstmate backlog as \($fm) by bin/fm-ft-orphans.sh until the Fleet Tasks cutover", expected_lane: $lane}' \
    > "$WORK/mark.json"
  code=$(api POST "/api/tasks/$ft/done" "$WORK/mark.json")
  if [ "$code" = 200 ]; then
    echo "marked: $ft done in Fleet Tasks (firstmate $fm)"
    return 0
  fi
  echo "error: $ft mark refused by Fleet Tasks (HTTP $code: $(api_error)); the next run retries it"
  return 1
}

orphans=0 filed=0 already=0 skipped=0 failed=0
while IFS=$'\x1f' read -r ft route skip lane; do
  [ -n "$ft" ] || continue
  if [ -n "$skip" ]; then
    echo "skipped: $ft ($skip)"
    skipped=$((skipped + 1))
    continue
  fi
  fm=$(fm_id "$ft" "$route")
  row=$(row_json "$ft")
  if known "$fm" "$ft"; then
    already=$((already + 1))
    if [ "$KNOWN_MARKED" = 0 ]; then
      echo "skipped: $ft (firstmate already has a row $fm that does not name this Fleet Tasks row; check it by hand)"
      continue
    fi
    echo "already-filed: $ft (firstmate $fm)"
    if [ "$MODE" = file ]; then
      if needs_hold "$route" "$fm" "$lane"; then
        if [ "$route" = captain ]; then hold_captain "$fm" "$row"; else hold_deferred "$fm" "$row"; fi \
          || { failed=$((failed + 1)); continue; }
        echo "held: $ft (firstmate $fm; an earlier run filed it without its hold)"
      fi
      if [ "$route" = captain ]; then
        echo "left-open: $ft (captain call; the operator token cannot close it in Fleet Tasks)"
      else
        mark "$ft" "$fm" "$lane" || failed=$((failed + 1))
      fi
    fi
    continue
  fi
  orphans=$((orphans + 1))
  if [ "$MODE" = report ]; then
    echo "would-file: $ft as $route $fm - $(jq -r '.title // ""' <<<"$row" | one_line | cut -c1-120)"
    continue
  fi
  # The list is a snapshot: re-read the row just before filing, so one claimed,
  # linked or moved since is left alone.
  if ! fresh=$(still_fileable "$ft" "$lane"); then
    echo "skipped: $ft ($fresh)"
    skipped=$((skipped + 1))
    orphans=$((orphans - 1))
    continue
  fi
  rc=0
  case "$route" in
    captain) file_captain "$fm" "$row" || rc=1 ;;
    noticed | idea) file_noticed "$fm" "$row" "$route" || rc=1 ;;
    *) file_task "$fm" "$row" || rc=1 ;;
  esac
  if [ "$rc" != 0 ] || ! known "$fm" "$ft" || [ "$KNOWN_MARKED" != 1 ]; then
    [ "$rc" != 0 ] || echo "error: $ft filing reported success but $fm does not read back with its Fleet Tasks line"
    failed=$((failed + 1))
    continue
  fi
  echo "filed: $ft as $route $fm"
  filed=$((filed + 1))
  if [ "$route" = captain ]; then
    echo "left-open: $ft (captain call; the operator token cannot close it in Fleet Tasks)"
  else
    mark "$ft" "$fm" "$lane" || failed=$((failed + 1))
  fi
done < "$WORK/native.rows"

if [ "$MODE" = report ]; then
  echo "FT_ORPHANS: $orphans native Fleet Tasks row(s) to file, $already already filed, $skipped skipped (read-only; --file files them)"
else
  echo "FT_ORPHANS: filed $filed, $already already filed, $skipped skipped, $failed failed"
fi
[ "$failed" = 0 ] || exit 1
exit 0

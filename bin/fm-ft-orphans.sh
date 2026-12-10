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
# sees. This script lists the open rows over Fleet Tasks' HTTP API
# (GET /api/tasks?limit=2000, which returns every lane but done and dropped)
# and treats a row as native when it carries no legacy_id and was not created
# by the importer (created_by legacy-import). An imported row keeps its
# firstmate id, so it is never an orphan, closed here or not.
#
# Each native row is routed by what it is:
#   captain call (lane captain, kind captain or owner arjun)
#       bin/fm-captain-hold.sh hold <ft-id> --title ... --reason ... --kind ...,
#       carrying its options_json choices as --options/--recommend/--ask when
#       they fit that command's limits (2-3 choices of at most 60 bytes, no
#       `|`, `;` or `]`); otherwise the hold is filed without choices and the
#       options stay verbatim in the body. A tier of arjun-only or reversible
#       becomes --kind; any other tier, or none, files arjun-only.
#   noticed / idea
#       bin/fm-noticed.sh file noticed|idea <ft-id> (row noticed-<ft-id> or
#       idea-<ft-id>), so the noticed queue keeps its books.
#   ship / task / scout
#       bin/fm-tasks-axi.sh add <ft-id> --kind <kind> --priority <0-3>.
# Every filed row names the Fleet Tasks id on a `Fleet Tasks row: <ft-id>`
# body line. Keeping the Fleet Tasks id as the firstmate id means the step-4
# re-import, which matches by id, meets the same row instead of a second one.
#
# Not filed, only reported: a row with a live claim (another session is
# working it; filing it here would invite a second dispatch), and a row in
# Sapna's domain or asked of her (her work stays outside this backlog).
#
# A second run files nothing twice. A row is already filed when its firstmate
# id shows in this backlog (open or Done) or as an archived `- [x] <id> ` row in
# the Done archive. After filing, and on any later run that finds the filed
# row carrying its `Fleet Tasks row:` line, --file marks the Fleet Tasks row:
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
#   FM_FT_NOW       epoch seconds used for live-claim checks (tests)
# The token only ever travels in a 0600 header file curl reads (-H @file),
# never on a command line.
#
# Session start runs `--file` in its deferred half when config/fleet-tasks-orphans
# exists (bin/fm-bootstrap.sh); an unreachable Fleet Tasks there is a warning.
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
printf 'x-fleet-actor: firstmate-ft-orphans\nx-fleet-harness: firstmate\nAccept: application/json\n' >> "$HEADERS"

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

code=$(api GET '/api/tasks?limit=2000')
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

now=${FM_FT_NOW:-$(date +%s)}
# One line per native row, oldest first: id, route, skip reason, lane, split
# by the unit separator (a tab would collapse an empty skip field).
jq -r --argjson now "$now" '
  def epoch: (sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601? // 0);
  .tasks
  | map(select((.legacy_id // null) == null and (.created_by // "") != "legacy-import"))
  | sort_by(.created_at // "")
  | .[]
  | (if .lane == "captain" or .kind == "captain" or .owner == "arjun" then "captain"
     elif .kind == "noticed" then "noticed"
     elif .kind == "idea" then "idea"
     else "task" end) as $route
  | (if .domain == "sapna" or .asked_person == "sapna" then "Sapna'"'"'s domain; not filed here"
     elif .claim != null and ((.claim.lease_expires_at // "") | epoch) > $now
       then "live claim by \(.claim.claimed_by // "unknown"); not filed while it is worked"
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
    grep -qF -- "Fleet Tasks row: $ft" "$ARCHIVE" && KNOWN_MARKED=1
    return 0
  fi
  return 1
}

one_line() { tr '\r\n\t' '   ' | sed 's/  */ /g; s/^ //; s/ $//'; }

safe_title() {  # a title no command can read as a flag
  local t
  t=$(printf '%s' "$1" | one_line)
  case "$t" in -*) t="Fleet Tasks: $t" ;; esac
  printf '%s' "${t:-Fleet Tasks row}"
}

# The body block every filed row carries, then the row's own body.
write_body() {  # <row-json> <file>
  jq -r '
    "Filed from Fleet Tasks by bin/fm-ft-orphans.sh.",
    "Fleet Tasks row: \(.id) (lane \(.lane), kind \(.kind), priority \(.priority // "-"), domain \(.domain // "-"), created \(.created_at // "-") by \(.created_by // "-"))",
    (if .options_json != null then "Fleet Tasks options: \(.options_json | tojson)" else empty end),
    (if .wake_at != null then "Fleet Tasks wake_at: \(.wake_at)" else empty end),
    (if .due_at != null then "Fleet Tasks due_at: \(.due_at)" else empty end),
    (if (.body // "") != "" then "", .body else empty end)
  ' <<<"$1" > "$2"
}

choice_ok() {  # <text>: fits fm-captain-hold.sh --options limits
  [ -n "$1" ] && [ "${#1}" -le 60 ] && [ "$(printf '%s' "$1" | wc -c | tr -d ' ')" -le 60 ] || return 1
  case "$1" in *'|'* | *';'* | *']'*) return 1 ;; esac
  return 0
}

file_captain() {  # <ft-id> <row-json>
  local ft=$1 row=$2 title reason tier kind repo n opt rec ask joined='' ok=1
  local -a args
  title=$(safe_title "$(jq -r '.title // ""' <<<"$row")")
  reason=$(jq -r '.options_json.note // .options_json.ask // .title // "Fleet Tasks captain call"' <<<"$row" 2>/dev/null | one_line)
  case "$reason" in '['*) reason="Fleet Tasks: $reason" ;; esac
  tier=$(jq -r '.options_json.tier // ""' <<<"$row" 2>/dev/null)
  case "$tier" in arjun-only | reversible) kind=$tier ;; *) kind=arjun-only ;; esac
  repo=$(jq -r '.repo // "firstmate"' <<<"$row")
  args=(hold "$ft" --title "$title" --reason "$reason" --repo "$repo" --kind "$kind")
  n=$(jq -r '[.options_json.options // [] | .[] | if type == "string" then . else (.label // .title // .text // "") end] | length' <<<"$row" 2>/dev/null)
  if [ "${n:-0}" -ge 2 ] && [ "${n:-0}" -le 3 ]; then
    while IFS= read -r opt; do
      choice_ok "$opt" || ok=0
      joined=${joined:+$joined|}$opt
    done < <(jq -r '.options_json.options[] | if type == "string" then . else (.label // .title // .text // "") end | gsub("[\r\n\t]"; " ")' <<<"$row")
    if [ "$ok" = 1 ]; then
      rec=$(jq -r '.options_json.recommended // (.options_json.recommend // "")' <<<"$row" | one_line)
      case "|$joined|" in *"|$rec|"*) ;; *) rec=${joined%%|*} ;; esac
      args+=(--options "$joined" --recommend "$rec")
      ask=$(jq -r '.options_json.ask // ""' <<<"$row" | one_line)
      case "$ask" in '' | *']'* | *';'* | *'|'*) ;; *) args+=(--ask "$ask") ;; esac
    fi
  fi
  "$CAPTAIN_HOLD" "${args[@]}" >"$WORK/out" 2>&1 || { echo "error: $ft captain hold failed: $(one_line < "$WORK/out" | cut -c1-300)"; return 1; }
  # The hold created the row with its own body lines; append the Fleet Tasks block.
  local current
  current=$(shown_body "$ft") || { echo "error: $ft was held but could not be read back"; return 1; }
  write_body "$row" "$WORK/block"
  { printf '%s\n\n' "$current"; cat "$WORK/block"; } > "$WORK/body"
  "$TASKS_AXI" update "$ft" --body-file "$WORK/body" >"$WORK/out" 2>&1 \
    || { echo "error: $ft was held but its Fleet Tasks body could not be recorded: $(one_line < "$WORK/out" | cut -c1-300)"; return 1; }
}

file_noticed() {  # <ft-id> <row-json> <noticed|idea>
  local ft=$1 row=$2 kind=$3 slug title why from evidence repo
  local -a args
  slug=${ft#noticed-}
  slug=${slug#idea-}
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

file_task() {  # <ft-id> <row-json>
  local ft=$1 row=$2 title kind prio repo
  local -a args
  title=$(safe_title "$(jq -r '.title // ""' <<<"$row")")
  kind=$(jq -r '.kind // "task"' <<<"$row")
  case "$kind" in ship | scout | task) ;; *) kind=task ;; esac
  prio=$(jq -r '(.priority // "p2") | ltrimstr("p")' <<<"$row")
  case "$prio" in [0-3]) ;; *) prio=2 ;; esac
  write_body "$row" "$WORK/body"
  args=(add "$ft" "$title" --kind "$kind" --priority "$prio" --body-file "$WORK/body")
  repo=$(jq -r '.repo // ""' <<<"$row")
  [ -z "$repo" ] || args+=(--repo "$repo")
  "$TASKS_AXI" "${args[@]}" >"$WORK/out" 2>&1 || { echo "error: $ft add failed: $(one_line < "$WORK/out" | cut -c1-300)"; return 1; }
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
  case "$route" in
    noticed) slug=${ft#noticed-}; fm="noticed-${slug#idea-}" ;;
    idea) slug=${ft#noticed-}; fm="idea-${slug#idea-}" ;;
    *) fm=$ft ;;
  esac
  row=$(row_json "$ft")
  if known "$fm" "$ft"; then
    already=$((already + 1))
    if [ "$KNOWN_MARKED" = 0 ]; then
      echo "skipped: $ft (firstmate already has a row $fm that does not name this Fleet Tasks row; check it by hand)"
      continue
    fi
    echo "already-filed: $ft (firstmate $fm)"
    if [ "$MODE" = file ]; then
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
  rc=0
  case "$route" in
    captain) file_captain "$ft" "$row" || rc=1 ;;
    noticed | idea) file_noticed "$ft" "$row" "$route" || rc=1 ;;
    *) file_task "$ft" "$row" || rc=1 ;;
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

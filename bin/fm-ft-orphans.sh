#!/usr/bin/env bash
# fm-ft-orphans.sh - report rows filed natively in Fleet Tasks that this
# home's markdown backlog does not carry. It only reads Fleet Tasks and writes
# nothing anywhere.
#
# Usage:
#   fm-ft-orphans.sh            report the orphans
#   fm-ft-orphans.sh --help
#
# Filing is retired (`--file` refuses and exits 2). Before the Fleet Tasks
# cutover this script copied each orphan into the markdown backlog and closed
# its Fleet Tasks row as done. A transfer is not delivery: the backlog.md
# re-import never reopens a closed row (apps/tasks policy.js
# normalizeImportUpdate), so each such close stood as delivered work, and
# leaving the row open instead would keep two dispatchable copies of one task
# with nothing holding them in step. Every firstmate home now keeps its rows in
# Fleet Tasks itself, so a row filed there is worked there, under its one id.
#
# The script lists this home's open rows over Fleet Tasks' HTTP API (GET
# /api/tasks?limit=2000, which returns every lane but done and dropped; the
# home is `main`, or a secondmate home's marker id) and treats a row as native
# when it carries no legacy_id and was not created by the importer (created_by
# legacy-import). A native row in Sapna's domain or asked of her is skipped
# (her work stays outside this backlog). The firstmate id the report names is
# the Fleet Tasks id whenever that is a valid slug (fm_id owns the mapping).
# A row is already filed when that id shows in this backlog (open or Done), or
# as an archived `- [x] <id> ` row in the Done archive, with a `Fleet Tasks
# row: <ft-id>` body line, which the retired filing wrote.
#
# Output, one line each:
#   orphan: <ft-id> as <route> <fm-id> - <title>
#   already-filed: <ft-id> (firstmate <fm-id>)
#   skipped: <ft-id> (<why>)
#   FT_ORPHANS: <summary or warning>
#
# Environment:
#   FM_FT_URL       Fleet Tasks base URL; default http://127.0.0.1:3109
#   FLEET_TASKS_TOKEN  bearer token; when unset, `fleet-api-key fleet-tasks
#                   --headers` supplies the headers when it is on PATH, and
#                   otherwise the request goes unauthenticated
#   FM_FT_AUTH_CMD  replaces that fleet-api-key command (JSON object of headers)
#   FM_FT_TIMEOUT   curl --max-time seconds per request (default 10)
# The token only ever travels in a 0600 header file curl reads (-H @file),
# never on a command line.
#
# A home whose backlog backend is fleet-tasks (bin/fm-tasks-axi-lib.sh
# fm_tasks_axi_backend) keeps its rows in Fleet Tasks itself, so no row there
# is an orphan: the script prints one `FT_ORPHANS: not needed` line, reads
# nothing, and exits 0. A backend that cannot be resolved checks nothing and
# exits 3.
#
# Exit: 0 done (also nothing to report); 2 usage, or the retired --file;
# 3 Fleet Tasks unreachable or answered unusably.
set -u

[ $# -le 1 ] || { echo "fm-ft-orphans: takes at most one argument (see --help)" >&2; exit 2; }
case "${1:-}" in
  -h | --help | help) awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; exit 0 ;;
  --file)
    echo "FT_ORPHANS: --file is retired: a copy here would be a second dispatchable copy of the Fleet Tasks row, and closing that row on transfer would record it as delivered; work the row in Fleet Tasks (see --help)"
    exit 2
    ;;
  '') ;;
  *) echo "fm-ft-orphans: unknown argument: $1 (see --help)" >&2; exit 2 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
export FM_HOME

TASKS_AXI="$SCRIPT_DIR/fm-tasks-axi.sh"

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

url=${FM_FT_URL:-http://127.0.0.1:3109}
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

# The one request: every home's open rows, of which only this home's are
# candidates, since another firstmate home's native rows are that home's own
# (fork patch, docs/fork-decisions/2026-12-11-fleet-tasks-homes.md).
code=$(curl -sS -m "$timeout" -H @"$HEADERS" -o "$WORK/list.json" -w '%{http_code}' \
  "$url/api/tasks?limit=2000" 2>"$WORK/curl.err") || code=000
if [ "$code" != 200 ]; then
  detail=$(jq -r '[.error, .message] | map(select(. != null)) | join(": ")' "$WORK/list.json" 2>/dev/null)
  [ -n "$detail" ] || detail=$(head -c 200 "$WORK/curl.err" 2>/dev/null | tr '\n' ' ')
  if [ "$code" = 000 ]; then
    echo "FT_ORPHANS: Fleet Tasks at $url is unreachable (${detail:-no detail}); orphan rows were not checked"
  else
    echo "FT_ORPHANS: Fleet Tasks at $url answered HTTP $code (${detail:-no detail}); orphan rows were not checked"
  fi
  exit 3
fi
if ! jq -e '.tasks | type == "array"' "$WORK/list.json" >/dev/null 2>&1; then
  echo "FT_ORPHANS: Fleet Tasks at $url answered without a task list; orphan rows were not checked"
  exit 3
fi
[ "$(jq '.tasks | length' "$WORK/list.json")" -lt 2000 ] \
  || echo "FT_ORPHANS: warning: Fleet Tasks returned its 2000-row limit; rows past it were not checked"

# One line per native row of this home, oldest first: id, route, skip reason,
# title, split by the unit separator (a tab would collapse an empty field).
jq -r --arg home "$ft_home" '
  .tasks
  | map(select((.home // "main") == $home))
  | map(select((.legacy_id // null) == null and (.created_by // "") != "legacy-import"))
  | sort_by(.created_at // "")
  | .[]
  | (if .lane == "needs_you" or .kind == "captain" or .owner == "arjun" then "captain"
     elif .kind == "noticed" then "noticed"
     elif .kind == "idea" then "idea"
     else "task" end) as $route
  | (if .domain == "sapna" or .asked_person == "sapna" then "Sapna'"'"'s domain; not this backlog'"'"'s" else "" end) as $skip
  | [.id, $route, $skip, ((.title // "") | gsub("[\r\n\t\u001f]"; " "))] | join("\u001f")
' "$WORK/list.json" > "$WORK/native.rows" || { echo "FT_ORPHANS: could not read Fleet Tasks' task list"; exit 3; }

ARCHIVE=$("$TASKS_AXI" archive-path 2>/dev/null) || ARCHIVE=''

# known <fm-id> <ft-id>: 0 when the backlog or the Done archive has the row;
# sets KNOWN_MARKED=1 when it carries the Fleet Tasks marker for <ft-id>.
known() {
  local id=$1 ft=$2 show body
  KNOWN_MARKED=0
  if show=$("$TASKS_AXI" show "$id" --full 2>/dev/null); then
    body=$(printf '%s\n' "$show" | sed -n 's/^  body: //p' | head -1)
    case "$body" in \"*\") body=$(printf '%s' "$body" | jq -r . 2>/dev/null) ;; esac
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

# fm_id <ft-id> <route>: the firstmate id for a Fleet Tasks row. It is the
# Fleet Tasks id itself whenever that is a valid lowercase-kebab slug (every
# generated ft-<hex> id is); an id Fleet Tasks allows but this backlog does not
# (capitals, `_`, `.`) is lowercased with each other run of characters turned
# into one `-`. A noticed or idea row gets fm-noticed.sh's noticed-<slug> or
# idea-<slug> id.
fm_id() {
  local slug
  slug=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')
  case "$2" in
    noticed | idea) slug=${slug#noticed-}; slug=${slug#idea-}; printf '%s-%s' "$2" "$slug" ;;
    *) printf '%s' "$slug" ;;
  esac
}

orphans=0 already=0 skipped=0
while IFS=$'\x1f' read -r ft route skip title; do
  [ -n "$ft" ] || continue
  if [ -n "$skip" ]; then
    echo "skipped: $ft ($skip)"
    skipped=$((skipped + 1))
    continue
  fi
  fm=$(fm_id "$ft" "$route")
  if known "$fm" "$ft"; then
    if [ "$KNOWN_MARKED" = 0 ]; then
      echo "skipped: $ft (firstmate already has a row $fm that does not name this Fleet Tasks row; check it by hand)"
      skipped=$((skipped + 1))
      continue
    fi
    echo "already-filed: $ft (firstmate $fm)"
    already=$((already + 1))
    continue
  fi
  echo "orphan: $ft as $route $fm - $(printf '%s' "$title" | cut -c1-120)"
  orphans=$((orphans + 1))
done < "$WORK/native.rows"

echo "FT_ORPHANS: $orphans native Fleet Tasks row(s) this backlog lacks, $already already filed, $skipped skipped (read-only; filing is retired)"
exit 0

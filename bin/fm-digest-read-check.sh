#!/usr/bin/env bash
# Forced read of a session-start digest that Claude Code cut to a preview.
#
# Why it exists: Claude Code injects SessionStart hook output into context only
# up to a size cap; a larger output is saved to
# `<project>/<session>/tool-results/hook-<uuid>-stdout.txt` and the model sees
# "Output too large ... Full output saved to <path>" over a 2,000-character
# preview. A firstmate digest is far larger than that cap, and its CONTEXT
# section (data/captain.md, data/learnings.md) prints last, so a helm that acts
# on the preview acts without its captain's standing rulings. A read cue at the
# head of the digest was not enough on its own, so this check enforces it: until
# the digest has been read in full, the session may use only the Read tool on
# the digest, and the one Skill call bin/fm-stow-guard.sh asks for: a Stop-hook
# ask reaches an unread session too, and a refused one is not asked again soon.
# That call only loads the stow skill; every tool the skill then uses is still
# refused until the digest has been read.
#
# This is a fork patch (docs/fork-decisions/2026-11-07-forced-digest-read.md).
# It is Claude-only: bin/fm-sessionstart-run.sh arms it only when
# .claude/settings.json invokes it with --claude, and only the tracked Claude
# settings register the check and record hooks. Other harnesses keep the cue.
#
# A full session start also saves the supervision operating instructions
# beside the digest and prints only their short form, so that copy must be
# read in full too, whatever the digest's size (fork patch,
# docs/fork-decisions/2026-11-28-short-reemit-and-supervision-pointer.md).
#
# Usage:
#   fm-digest-read-check.sh arm <session-id> <digest-copy> [<supervision-copy>]
#       Called by fm-sessionstart-run.sh after it saved the digest it printed.
#       Arms the session when the copy is larger than the spill threshold
#       (FM_DIGEST_SPILL_BYTES, default 10000 characters, Claude Code's hook
#       output cap), replacing any earlier arm of the same session, so a
#       post-compaction re-emit must be read again. A supervision copy, when
#       given and present, is required on its own, so it arms the session even
#       when the digest fits inline. Also prunes other sessions' records older
#       than two days. Prints nothing; always exits 0.
#   <PreToolUse JSON on stdin> | fm-digest-read-check.sh check --claude
#       ALLOW (exit 0, no output) when the session is not armed, when the tool
#       is Read on the digest copy, on this session's saved hook output that
#       holds exactly this digest, or on the required supervision copy, when
#       the tool is Skill with exactly the stow skill and no argument, an empty
#       one or `quick` (Claude Code 2.1.333 sends {"skill":"stow",
#       "args":"quick"}; any other input is refused, so a changed shape
#       denies), when
#       FM_ALLOW_UNREAD_DIGEST=1, outside a genuine primary home, and on
#       malformed transport or missing jq.
#       DENY (exit 2, Claude deny object on stderr, stdout empty) otherwise,
#       naming each required copy and the lines still unread in it.
#   <PostToolUse JSON on stdin> | fm-digest-read-check.sh record
#       After a successful Read of an accepted path, records the lines it
#       covered (offset, default 1; limit, default 2000) and disarms the
#       session once every line of every required copy is covered. Prints
#       nothing.
#   fm-digest-read-check.sh limits
#       Prints `spill_threshold_bytes=<n>` (the arm threshold above) and
#       `read_chunk_lines=<n>` (the offset/limit chunk the deny message asks
#       for), one per line, so bin/fm-startup-memory-budget.sh measures a saved
#       digest against the same numbers this check enforces.
#
# State: $STATE/.digest-read/<session-id>.txt is the saved digest,
# <session-id>.supervision.md the saved supervision instructions, and
# <session-id>.pending the arm record: a `copy <path>` line when the digest
# spilled, a `doc <path>` line when the supervision copy is required, and one
# `range S E` (digest) or `docrange S E` (supervision copy) line per covered
# read. A missing copy is dropped from the requirement (fail open), so a
# cleaned state directory can never lock a session out of its tools.
set -u

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"
}

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || exit 0
FM_ROOT=${FM_ROOT_OVERRIDE:-$(CDPATH='' cd -- "$SCRIPT_DIR/.." 2>/dev/null && pwd -P)} || exit 0
FM_HOME=${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
DIR="$STATE/.digest-read"
DEFAULT_READ_LIMIT=2000
READ_CHUNK_LINES=600

valid_session() {
  case "$1" in
    ''|*[!A-Za-z0-9_-]*) return 1 ;;
  esac
  return 0
}

line_count() {
  awk 'END { print NR }' "$1" 2>/dev/null
}

spill_threshold() {
  case "${FM_DIGEST_SPILL_BYTES:-}" in
    ''|0*|*[!0-9]*) printf '10000\n' ;;
    *) printf '%s\n' "$FM_DIGEST_SPILL_BYTES" ;;
  esac
}

cmd_arm() {
  local session=${1:-} copy=${2:-} doc=${3:-} size pending record=''
  valid_session "$session" || return 0
  mkdir -p "$DIR" 2>/dev/null || return 0
  find "$DIR" -maxdepth 1 -type f -mtime +2 -exec rm -f {} + 2>/dev/null || true
  pending="$DIR/$session.pending"
  if [ -f "$copy" ]; then
    size=$(wc -c < "$copy" 2>/dev/null | tr -d '[:space:]')
    case "$size" in
      ''|*[!0-9]*) ;;
      *) [ "$size" -le "$(spill_threshold)" ] || record="copy $copy"$'\n' ;;
    esac
  fi
  if [ -n "$doc" ] && [ -s "$doc" ]; then
    record="${record}doc $doc"$'\n'
  fi
  if [ -z "$record" ]; then
    rm -f "$pending" 2>/dev/null || true
    return 0
  fi
  printf '%s' "$record" > "$pending" 2>/dev/null || true
}

# Prints "<session> <tool> <file_path> <offset> <limit> <stow-ask>" from a hook
# payload, <stow-ask> being stow for the stow guard's exact Skill call, else empty,
# separated by the 0x1f unit separator: a whitespace separator such as a tab
# would let `read` collapse an empty offset and shift the limit into its place.
parse_payload() {
  local payload=$1
  [ -n "$payload" ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  printf '%s' "$payload" | jq -r '
    [ (.session_id // ""), (.tool_name // ""),
      ((.tool_input // {}) | .file_path // ""),
      ((.tool_input // {}) | (.offset // "") | tostring),
      ((.tool_input // {}) | (.limit // "") | tostring),
      (if .tool_name == "Skill" and (.tool_input | . == {skill: "stow"}
          or . == {skill: "stow", args: ""} or . == {skill: "stow", args: "quick"})
        then "stow" else "" end) ]
    | map(gsub("[\u001f\n]"; " ")) | join("\u001f")
  ' 2>/dev/null
}

# accepted_path <session> <copy> <path>: the copy itself, or this session's
# saved hook output when it holds exactly this digest. Claude saves the hook
# stdout with its final newline trimmed (verified live, Claude Code 2.1.318),
# so the saved file must equal the copy with at most that one byte missing; an
# older digest of the same session, or another hook's output, never matches.
accepted_path() {
  local session=$1 copy=$2 path=$3 copy_size path_size
  [ -n "$path" ] || return 1
  [ "$path" = "$copy" ] && return 0
  case "$path" in
    */"$session"/tool-results/hook-*-stdout.txt) ;;
    *) return 1 ;;
  esac
  [ -f "$path" ] || return 1
  copy_size=$(wc -c < "$copy" 2>/dev/null | tr -d '[:space:]')
  path_size=$(wc -c < "$path" 2>/dev/null | tr -d '[:space:]')
  case "$copy_size$path_size" in ''|*[!0-9]*) return 1 ;; esac
  [ "$path_size" -eq "$copy_size" ] || [ "$path_size" -eq $((copy_size - 1)) ] || return 1
  head -c "$path_size" "$copy" 2>/dev/null | cmp -s - "$path"
}

# unread_ranges <pending> <total> [<kind>]: the uncovered line ranges of the
# digest copy (kind range, the default) or the supervision copy (docrange),
# "a-b, c-d".
unread_ranges() {
  awk -v total="$2" -v kind="${3:-range}" '
    $1 == kind { for (i = $2; i <= $3 && i <= total; i++) seen[i] = 1 }
    END {
      out = ""; start = 0
      for (i = 1; i <= total + 1; i++) {
        if (i <= total && !(i in seen)) { if (!start) start = i; continue }
        if (start) { out = out (out == "" ? "" : ", ") start "-" (i - 1); start = 0 }
      }
      print out
    }
  ' "$1" 2>/dev/null
}

any_armed() {
  local f
  for f in "$DIR"/*.pending; do
    [ -f "$f" ] && return 0
  done
  return 1
}

load_arm() {
  # Sets SESSION TOOL FILE_PATH OFFSET LIMIT STOW_ASK PENDING COPY DOC; returns 1 when
  # the session is not armed or the payload cannot be read. COPY or DOC is
  # empty when that copy is not required, including when it has gone missing.
  local payload parsed
  payload=$(cat 2>/dev/null || true)
  parsed=$(parse_payload "$payload") || return 1
  IFS=$'\037' read -r SESSION TOOL FILE_PATH OFFSET LIMIT STOW_ASK <<EOF_PARSED
$parsed
EOF_PARSED
  valid_session "${SESSION:-}" || return 1
  PENDING="$DIR/$SESSION.pending"
  [ -f "$PENDING" ] || return 1
  COPY=$(awk '$1 == "copy" { sub(/^copy /, ""); print; exit }' "$PENDING" 2>/dev/null)
  DOC=$(awk '$1 == "doc" { sub(/^doc /, ""); print; exit }' "$PENDING" 2>/dev/null)
  [ -z "$COPY" ] || [ -f "$COPY" ] || COPY=
  [ -z "$DOC" ] || [ -f "$DOC" ] || DOC=
  if [ -z "$COPY" ] && [ -z "$DOC" ]; then
    rm -f "$PENDING" 2>/dev/null || true
    return 1
  fi
  return 0
}

# still_unread: one "<path>: <n> lines, still unread: <ranges>" clause per
# required copy with lines left, joined by "; ". Empty when all are covered.
still_unread() {
  local out='' total unread
  if [ -n "$COPY" ]; then
    total=$(line_count "$COPY")
    unread=$(unread_ranges "$PENDING" "$total" range)
    [ -z "$unread" ] || out="$COPY: $total lines, still unread: $unread"
  fi
  if [ -n "$DOC" ]; then
    total=$(line_count "$DOC")
    unread=$(unread_ranges "$PENDING" "$total" docrange)
    [ -z "$unread" ] || out="${out:+$out; }$DOC (the supervision operating instructions): $total lines, still unread: $unread"
  fi
  printf '%s' "$out"
}

cmd_check() {
  local unread reason escaped
  [ "${FM_ALLOW_UNREAD_DIGEST:-}" != "1" ] || return 0
  # This runs on every tool call, so a home with no arm record at all returns
  # before reading the payload; the scope check then keeps a linked task
  # worktree inert.
  any_armed || return 0
  load_arm || return 0
  # shellcheck source=bin/fm-primary-scope-lib.sh
  . "$SCRIPT_DIR/fm-primary-scope-lib.sh"
  fm_primary_scope_matches "$FM_ROOT" "$STATE" || return 0
  [ "$STOW_ASK" != stow ] || return 0
  if [ "$TOOL" = Read ]; then
    if [ -n "$DOC" ] && [ "$FILE_PATH" = "$DOC" ]; then
      return 0
    fi
    if [ -n "$COPY" ] && accepted_path "$SESSION" "$COPY" "$FILE_PATH"; then
      return 0
    fi
  fi
  unread=$(still_unread)
  if [ -n "$COPY" ] && [ -n "$(unread_ranges "$PENDING" "$(line_count "$COPY")" range)" ]; then
    reason="[digest-read] this session's start digest was cut to a preview, so its captain rulings, learnings, and fleet state are not in context yet (AGENTS.md section 3)."
  else
    reason="[digest-read] this session's start digest printed only the short form of its supervision operating instructions, so the full rules are not in context yet."
  fi
  reason="$reason Read each of these in full with the Read tool before anything else - ${unread:-none}; read in offset/limit chunks of about $READ_CHUNK_LINES lines when one read is too large. Every other tool is refused until then (blocked tool: ${TOOL:-unknown}). Launch the session with FM_ALLOW_UNREAD_DIGEST=1 for a deliberate exception."
  escaped=$(printf '%s' "$reason" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr '\n' ' ')
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny"},"systemMessage":"%s"}\n' "$escaped" >&2
  exit 2
}

cmd_record() {
  local start limit end kind
  any_armed || return 0
  load_arm || return 0
  [ "$TOOL" = Read ] || return 0
  if [ -n "$DOC" ] && [ "$FILE_PATH" = "$DOC" ]; then
    kind=docrange
  elif [ -n "$COPY" ] && accepted_path "$SESSION" "$COPY" "$FILE_PATH"; then
    kind=range
  else
    return 0
  fi
  case "$OFFSET" in ''|null|*[!0-9]*) start=1 ;; *) start=$OFFSET ;; esac
  [ "$start" -ge 1 ] || start=1
  case "$LIMIT" in ''|null|0|*[!0-9]*) limit=$DEFAULT_READ_LIMIT ;; *) limit=$LIMIT ;; esac
  end=$((start + limit - 1))
  printf '%s %s %s\n' "$kind" "$start" "$end" >> "$PENDING" 2>/dev/null || return 0
  [ -n "$(still_unread)" ] || rm -f "$PENDING" 2>/dev/null || true
  return 0
}

case "${1:-}" in
  arm) shift; cmd_arm "$@"; exit 0 ;;
  check) cmd_check; exit 0 ;;
  record) cmd_record; exit 0 ;;
  limits)
    printf 'spill_threshold_bytes=%s\nread_chunk_lines=%s\n' "$(spill_threshold)" "$READ_CHUNK_LINES"
    exit 0
    ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 0 ;;
esac

#!/usr/bin/env bash
# fm-question-call.sh - files each question of an open helm picker as a held
# captain call, and records the picker's answer on that same call, so a
# question to the captain can be answered at the helm or wherever his held
# calls show (Launchpad's Your calls), and the first answer wins.
#
# The captain's rule (Arjun, 2026-12-04, Launchpad grill Q2, "Both places"):
# every open question to him is also a call Launchpad shows with the same
# options; he answers in either place, the first answer wins, and the other
# place shows it answered. The helm's live picker stays as it is.
# docs/fork-decisions/2026-12-04-helm-picker-questions-are-held-calls.md
# records the decision.
#
# There is one record per question: the backlog row bin/fm-captain-hold.sh
# holds for the captain. Every answer goes through that script's keyed-answer
# intake (`answers`), whose per-task lock and closed-row refusal make the first
# answer win, so this script never closes or edits a row itself.
#
# Usage:
#   fm-question-call.sh open <tool-use-id>    (the picker's tool input JSON on stdin)
#   fm-question-call.sh answered              (Claude's PostToolUse payload on stdin)
#   fm-question-call.sh find <question>        (the open call a question was filed as)
#
# `open` is run by bin/fm-question-pretool-check.sh when it ALLOWS a blocking
# question tool in a genuine primary home, never on a deny, so a refused
# picker files nothing. For each question in the tool input it holds one row
# for the captain:
#   - id `helm-q-<12 hex of the question text's sha256>`, so asking the same
#     question again while its call is open (after another hook refused the
#     picker, or he cancelled it) re-holds that row instead of minting a
#     second; when that id names a closed row, the first of `-2` to `-99` that
#     is absent or still open is used;
#   - kind `reversible`, its title the picker's header and question, its ask
#     the question (cut to the hold's 200-byte ask), and its reason the whole
#     question with every option's label and description;
#   - the picker's labels as the call's options, with a trailing
#     "(Recommended)" dropped and the label that carried it (else the first)
#     recommended, when they fit a hold's choices: a single-select question
#     with two or three labels of at most 60 bytes, none holding `]`, `;` or
#     `|`, none the reserved `later` or `reconcile`, and no two equal ignoring
#     case. A question that does not fit (multi-select, four options) is held
#     with its ask alone, its options listed in the reason.
# As each hold is tried, it appends which row the question went to in
# `state/question-calls/<tool-use-id>` (`<question index>\t<row id>`, or `-`
# when the hold failed), which `answered` reads; records older than 30 days
# are pruned. It prints nothing and always exits 0: a failed hold leaves the
# picker unmirrored, never blocked.
#
# `answered` is the PostToolUse hook on the picker (registered in tracked
# .claude/settings.json). Claude runs it when the captain submits answers,
# and not when he cancels with Escape, so a cancelled picker's call stays open
# on Launchpad. For each question `open` recorded, it feeds
# `<row>\t<answer>\t<answer>` (a trailing "(Recommended)" dropped; a label
# that is exactly the intake's reserved `later` or `reconcile` is recorded as
# "<label> (picked in the helm picker)") to
# `fm-captain-hold.sh answers --source "the helm picker"`. It then prints one
# Claude PostToolUse object whose additionalContext tells main:
#   - which calls the picker's answers closed, so it records none again;
#   - for a call already answered elsewhere, the first answer and where it came
#     from: that answer stands and the picker's was refused;
#   - a question that was never filed, or that the picker left unanswered.
# It is silent when `open` recorded nothing for the tool use, and outside a
# genuine primary home. It always exits 0. Only a row whose state is done counts
# as answered elsewhere; any other refusal is reported as not recorded.
#
# `find` prints the open call a question was filed as, given the question's
# text as the picker asked it, and exits 1 when none is open. A picker
# cancelled with Escape runs no hook, so this is how main records an answer he
# then gives in chat on that call.
set -u

usage() {
  cat <<'EOF'
Usage: fm-question-call.sh open <tool-use-id>   (picker tool input JSON on stdin)
       fm-question-call.sh answered             (PostToolUse payload on stdin)
       fm-question-call.sh find <question>      (prints the open call it was filed as)

Files each question of an allowed helm picker as one held captain call, and
records the picker's answer on that call through fm-captain-hold.sh's keyed
intake, so the first answer, at the helm or on Launchpad, wins.
EOF
}

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || exit 0
FM_ROOT=${FM_ROOT_OVERRIDE:-$(CDPATH='' cd -- "$SCRIPT_DIR/.." 2>/dev/null && pwd -P)} || exit 0
FM_HOME=${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
export FM_HOME
CALLS_DIR="$STATE/question-calls"
HOLD="$SCRIPT_DIR/fm-captain-hold.sh"
SOURCE='the helm picker'

tool_use_id_valid() {  # <id>
  case "$1" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  [ "${#1}" -le 128 ]
}

sha256_text() {  # <text>
  if command -v shasum >/dev/null 2>&1; then
    printf '%s' "$1" | shasum -a 256 | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | awk '{print $1}'
  else
    return 1
  fi
}

in_scope() {
  command -v jq >/dev/null 2>&1 || return 1
  # shellcheck source=bin/fm-primary-scope-lib.sh
  . "$SCRIPT_DIR/fm-primary-scope-lib.sh"
  fm_primary_scope_matches "$FM_ROOT" "$STATE"
}

# The jq definitions both subcommands share: one line of text with control
# characters as blanks, and a label without its "(Recommended)" marker.
# shellcheck disable=SC2016 # jq's own $n, never a shell expansion
JQ_DEFS='
  def clean: tostring | explode | map(if . < 32 or . == 127 then 32 else . end) | implode
    | gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "");
  def unrec: sub("\\s*\\(recommended\\)$"; ""; "i");
  def cut($n): if utf8bytelength <= $n then . else
    (until(utf8bytelength <= ($n - 3); .[0:length - 1]) | sub(" $"; "")) + "..." end;
'

# Free row id for a question, as "<id>\t<absent|open>": its base id when
# absent or still an open captain call, else the first free suffix. Fails when
# the backlog cannot be read.
row_for() {  # <question-text>
  local base hash id n=1 rc
  hash=$(sha256_text "$1") || return 1
  base="helm-q-${hash:0:12}"
  while [ "$n" -le 99 ]; do
    id=$base
    [ "$n" -eq 1 ] || id="$base-$n"
    rc=0
    "$HOLD" open "$id" --distinguish-absent >/dev/null 2>&1 || rc=$?
    case "$rc" in
      0) printf '%s\topen\n' "$id"; return 0 ;;
      3) printf '%s\tabsent\n' "$id"; return 0 ;;
      1) n=$((n + 1)) ;;
      *) return 1 ;;
    esac
  done
  return 1
}

command_open() {
  local tool_id=${1:-} input plan record line i text title ask reason options recommend id row found
  local -a args
  tool_use_id_valid "$tool_id" || exit 0
  input=$(cat 2>/dev/null || true)
  [ -n "$input" ] || exit 0
  in_scope || exit 0
  plan=$(printf '%s' "$input" | jq -c --arg asked "$(date -u +%Y-%m-%dT%H:%MZ)" "$JQ_DEFS"'
    [.questions[]? | select(type == "object")] | to_entries[] | .key as $i | .value as $q
    | ($q.question // "" | clean) as $text
    | select($text != "")
    | ($q.header // "" | clean) as $header
    | [$q.options[]? | if type == "object"
        then {label: (.label // "" | clean), desc: (.description // "" | clean)}
        else {label: (tostring | clean), desc: ""} end] as $opts
    | [$opts[] | .label | unrec] as $labels
    | ($q.multiSelect == true) as $multi
    | ((first($opts[] | select(.label | test("\\(recommended\\)$"; "i")) | .label | unrec)) // $labels[0] // "") as $rec
    | ((($multi | not) and ($labels | length) >= 2 and ($labels | length) <= 3
        and all($labels[]; length > 0 and (test("[\\];|]") | not) and utf8bytelength <= 60
          and (ascii_downcase | . != "later" and . != "reconcile"))
        and (($labels | map(ascii_downcase) | unique | length) == ($labels | length)))) as $fits
    | {i: $i, text: $text,
       title: ((if $header != "" then $header + ": " else "" end) + $text | cut(120)),
       ask: ($text | gsub("\\]"; ")") | gsub(";"; ",") | cut(200)),
       options: (if $fits then $labels | join("|") else "" end),
       recommend: (if $fits then $rec else "" end),
       reason: ("Asked in the helm picker at \($asked): answer it here or at the helm, and the first answer stands.\n"
         + "Question: \($text)\n"
         + (if ($opts | length) > 0
            then "Options" + (if $multi then " (pick any)" else "" end) + ": "
              + ([$opts[] | (.label | unrec) + (if .desc != "" then " - " + .desc else "" end)] | join(" | "))
            else "" end))}' 2>/dev/null) || exit 0
  [ -n "$plan" ] || exit 0
  mkdir -p "$CALLS_DIR" 2>/dev/null || exit 0
  find "$CALLS_DIR" -type f -mtime +30 -exec rm -f {} + 2>/dev/null || true
  record="$CALLS_DIR/$tool_id"
  # Each question's line lands as soon as its hold is tried, so a hook killed
  # part way still leaves the calls it filed findable by `answered`.
  : > "$record" 2>/dev/null || exit 0
  while IFS= read -r line; do
    i=$(printf '%s' "$line" | jq -r '.i')
    text=$(printf '%s' "$line" | jq -r '.text')
    title=$(printf '%s' "$line" | jq -r '.title')
    ask=$(printf '%s' "$line" | jq -r '.ask')
    reason=$(printf '%s' "$line" | jq -r '.reason')
    options=$(printf '%s' "$line" | jq -r '.options')
    recommend=$(printf '%s' "$line" | jq -r '.recommend')
    id=-
    if found=$(row_for "$text"); then
      row=${found%%$'\t'*}
      args=(hold "$row" --reason "$reason" --kind reversible --ask "$ask")
      # An open call keeps the title it was filed with: hold refuses a new one.
      [ "${found#*$'\t'}" = open ] || args+=(--title "$title")
      [ -z "$options" ] || args+=(--options "$options" --recommend "$recommend")
      if "$HOLD" "${args[@]}" >/dev/null 2>&1; then
        id=$row
      fi
    fi
    printf '%s\t%s\n' "$i" "$id" >> "$record"
  done <<< "$plan"
  exit 0
}

# The newest answer a closed call records and where it came from, as two
# lines, <source> then <answer>, either empty, read from its resolution
# record; the newest record leads the body.
recorded_answer() {  # <row>
  "$SCRIPT_DIR/fm-tasks-axi.sh" show "$1" --full 2>/dev/null \
    | sed -n 's/^  body: //p' | head -n 1 | jq -r '
        (if type == "string" then . else "" end) as $b
        | ([$b | scan("Captain answered this call through ([^\n]*)\\.")] | first // [""])[0] as $src
        | ([$b | scan("(?:^|\n)Answer: ([^\n]*)")] | first // [""])[0] as $ans
        | "\($src)\n\($ans)"' 2>/dev/null
}

row_closed() {  # <row>
  [ "$("$SCRIPT_DIR/fm-tasks-axi.sh" show "$1" --full 2>/dev/null | sed -n 's/^  state: //p' | head -n 1)" = "done" ]
}

command_answered() {
  local payload tool_id record response i row text answer words out rc source said
  local closed='' notes=''
  payload=$(cat 2>/dev/null || true)
  [ -n "$payload" ] || exit 0
  command -v jq >/dev/null 2>&1 || exit 0
  tool_id=$(printf '%s' "$payload" | jq -r '(.tool_use_id // empty)' 2>/dev/null) || exit 0
  tool_use_id_valid "$tool_id" || exit 0
  in_scope || exit 0
  record="$CALLS_DIR/$tool_id"
  [ -f "$record" ] || exit 0
  response=$(printf '%s' "$payload" | jq -c '(.tool_response // .tool_input // {}) | if type == "object" then . else {} end' 2>/dev/null) || response='{}'
  while IFS="$(printf '\t')" read -r i row; do
    case "$i" in ''|*[!0-9]*) continue ;; esac
    text=$(printf '%s' "$response" | jq -r --argjson i "$i" "$JQ_DEFS"'(.questions[$i].question // "") | clean' 2>/dev/null) || text=
    if [ "$row" = - ]; then
      notes="$notes Question \"$text\" was never filed as a held call, so only the helm saw it."
      continue
    fi
    answer=$(printf '%s' "$response" | jq -r --argjson i "$i" "$JQ_DEFS"'
        (.questions[$i].question // null) as $q
        | if $q == null then "" else ((.answers // {})[$q] // "") | clean | unrec end' 2>/dev/null) || answer=
    if [ -z "$answer" ]; then
      notes="$notes The picker gave no answer for held call $row (\"$text\"), so it stays open for him on Launchpad."
      continue
    fi
    # The intake reserves the exact words `later` and `reconcile`; a picker
    # label that is one of them is still his pick, so it keeps the label and
    # records the answer with where it was picked.
    words=$answer
    case "$answer" in later|reconcile) words="$answer (picked in the helm picker)" ;; esac
    rc=0
    out=$(printf '%s\t%s\t%s\n' "$row" "$words" "$answer" | "$HOLD" answers --source "$SOURCE" 2>&1) || rc=$?
    if [ "$rc" -eq 0 ] && printf '%s\n' "$out" | grep -qxF "closed: $row"; then
      closed="${closed:+$closed, }$row"
      continue
    fi
    # Closed already, or by an answer that won the row's lock after the
    # intake's first read: either way an earlier answer stands.
    if printf '%s\n' "$out" | grep -qF "skipped: $row (already closed)" \
      || row_closed "$row"; then
      { IFS= read -r source; IFS= read -r said; } <<< "$(recorded_answer "$row")"
      [ -n "$source" ] || source='another place'
      if [ -n "$said" ] && [ "$(printf '%s' "$said" | tr '[:upper:]' '[:lower:]')" = "$(printf '%s' "$answer" | tr '[:upper:]' '[:lower:]')" ]; then
        notes="$notes Held call $row was already answered \"$said\" through $source, the same as the picker; nothing more to record."
      else
        notes="$notes Arjun answered held call $row first, through $source: \"${said:-see the row}\". That first answer stands: the picker's \"$answer\" was refused as already answered and recorded nothing. Act on \"${said:-the recorded answer}\" and tell him the earlier answer stood."
      fi
      continue
    fi
    notes="$notes The picker's answer \"$answer\" could not be recorded on held call $row: $(printf '%s' "$out" | head -n 1). Record it with bin/fm-captain-hold.sh answer."
  done < "$record"
  rm -f "$record" 2>/dev/null || true
  [ -z "$closed" ] || notes=" The picker's answers closed their held calls ($closed), which Launchpad now shows answered; do not record them again.$notes"
  [ -n "$notes" ] || exit 0
  jq -cn --arg ctx "[question-call]$notes" \
    '{hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $ctx}}'
  exit 0
}

# Prints the open call a question was filed as, so an answer given in chat
# after an Escape cancel can be recorded on it; fails when there is none.
command_find() {  # <question text as asked>
  local text found
  [ "$#" -eq 1 ] && [ -n "$1" ] || { usage >&2; exit 2; }
  command -v jq >/dev/null 2>&1 || exit 1
  text=$(jq -rn --arg q "$1" "$JQ_DEFS"'$q | clean') || exit 1
  found=$(row_for "$text") || exit 1
  [ "${found#*$'\t'}" = open ] || exit 1
  printf '%s\n' "${found%%$'\t'*}"
}

case "${1:-}" in
  open) shift; command_open "$@" ;;
  find) shift; command_find "$@" ;;
  answered) shift; [ "$#" -eq 0 ] || { usage >&2; exit 2; }; command_answered ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

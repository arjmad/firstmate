#!/usr/bin/env bash
# PreToolUse guard against a primary parking its turn on a blocking question.
#
# A blocking question tool, such as Claude Code's AskUserQuestion, holds the
# current turn open until the captain answers. A Claude primary's supervision
# re-arms only at a turn end (the Stop asyncRewake hook,
# bin/fm-claude-stop-autoarm.sh), and a supervision host that handed main a
# wake has already stopped its own cycle, so with nothing else running every
# wake - captain inbox notes, merges, blockers - waits behind the question.
# The captain's rule: while a question to him is unanswered, keep working
# everything else; only the item that needs his answer waits.
#
# So in a genuine primary home whose fleet needs supervision
# (fm_supervision_needed in bin/fm-supervision-lib.sh), this guard allows the
# known blocking question tools (bin/fm-question-lib.sh owns the names) only
# when both hold:
#   - the captain is present: his newest prompt or question answer in this
#     main session is inside the presence window (fm_question_captain_present,
#     bin/fm-question-lib.sh), and
#   - a keeper can keep supervision running while the question waits: this is
#     the Claude transport, the home runs the attended supervision host, and
#     the session transcript is readable (fm_question_keepable). The keeper,
#     bin/fm-question-keeper.sh, is the async hook registered beside this one.
# Otherwise it denies with a reason that names the non-blocking route: ask in
# the turn's final message and end the turn. An idle home, where nothing can
# park, keeps the tool. That deny hands back the refused question's text and
# option labels, read from the payload's tool input, with the captain hold
# (bin/fm-captain-hold.sh hold --ask --options) that re-offers it, so a refused
# question is carried forward rather than silently dropped.
#
# Every allow in a genuine primary home - a present captain, an idle home, or
# the FM_ALLOW_QUESTION_TOOL escape - first files each question of the picker
# as a held captain call through bin/fm-question-call.sh open, so he can also
# answer it on Launchpad and the first answer wins; that script's header owns
# the filing and its PostToolUse half. A deny files nothing. The filing needs
# the payload's tool_use_id and tool input, so --tool mode files nothing, and a
# failed filing still allows silently. Claude runs every PreToolUse hook on the
# picker and any one deny refuses it, so a call filed here for a picker another
# hook refuses would wait on Launchpad for a question nobody asked. The one
# other tracked hook that can refuse it, the forced digest read
# (bin/fm-digest-read-check.sh check, read-only), is asked first, and a picker
# it refuses files nothing.
#
# A link inside the picker cannot be clicked there. So in any genuine primary
# home, idle or not and present captain or not, a blocking question whose tool
# input holds an http(s) URL is refused first with a `[question-link]` reason
# that hands back each link to print as plain text in the turn, then ask again
# without it. The read is the whole tool input as text, not a field name, so a
# schema change cannot blind it.
#
# Usage:
#   <PreToolUse JSON on stdin> | bin/fm-question-pretool-check.sh [--claude]
#   bin/fm-question-pretool-check.sh --tool '<tool-name>' [--transcript <path>] [--claude]
#
# Stdin mode extracts .tool_name for Claude and Codex, or .toolName for Grok,
# and Claude's .transcript_path.
#
# Exit/output contract (identical shape to bin/fm-subagent-pretool-check.sh):
#   ALLOW - exit 0 and no output.
#   DENY - exit 2, a Claude-shaped deny object on stderr, and a Grok-shaped
#          deny object on stdout unless --claude was supplied.
#   INERT - not a genuine primary home (a crewmate/scout task worktree or a
#           non-firstmate repo), or a home with no supervision need: exit 0
#           with no output, exactly like ALLOW.
#   ESCAPE - FM_ALLOW_QUESTION_TOOL=1 in the environment allows deliberately.
#   FAIL OPEN - malformed or empty stdin, or missing jq for stdin transport.
#
# Claude requires stdout to remain empty on deny.
set -u

TOOL=""
TRANSCRIPT=""
TOOL_INPUT=""
TOOL_ID=""
PAYLOAD=""
TOOL_SET=0
CLAUDE_MODE=0

usage() {
  cat <<'EOF'
Usage: fm-question-pretool-check.sh [--tool <tool-name>] [--transcript <path>] [--claude]

With no --tool, reads a PreToolUse-style JSON payload on stdin (Claude/Codex
tool_name, or Grok toolName, and Claude transcript_path).
In a genuine primary home whose fleet needs supervision, allows a blocking
question tool (Claude's AskUserQuestion) only while the captain is present
(his newest prompt or answer in this session is recent) and the supervision
host can keep wakes moving while the question waits; otherwise denies it,
because the open question holds the turn.
Silent no-op in a crewmate/scout task worktree, a non-firstmate repo, or a
home with nothing to supervise.
Exits 0 to allow and 2 to deny, naming the non-blocking way to ask.
Set FM_ALLOW_QUESTION_TOOL=1 in the session environment to allow deliberately.
Malformed transport fails open.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --tool)
      [ "$#" -gt 1 ] || { echo "error: --tool requires a value" >&2; exit 2; }
      TOOL=$2
      TOOL_SET=1
      shift 2
      ;;
    --tool=*)
      TOOL=${1#--tool=}
      TOOL_SET=1
      shift
      ;;
    --transcript)
      [ "$#" -gt 1 ] || { echo "error: --transcript requires a value" >&2; exit 2; }
      TRANSCRIPT=$2
      shift 2
      ;;
    --claude)
      CLAUDE_MODE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [ "$TOOL_SET" -eq 0 ]; then
  PAYLOAD=$(cat 2>/dev/null || true)
  [ -n "$PAYLOAD" ] || exit 0
  command -v jq >/dev/null 2>&1 || exit 0
  TOOL=$(printf '%s' "$PAYLOAD" | jq -r '(.tool_name // .toolName // empty)' 2>/dev/null) || exit 0
  TRANSCRIPT=$(printf '%s' "$PAYLOAD" | jq -r '(.transcript_path // empty)' 2>/dev/null) || TRANSCRIPT=
  TOOL_INPUT=$(printf '%s' "$PAYLOAD" | jq -c '(.tool_input // .toolInput // empty)' 2>/dev/null) || TOOL_INPUT=
  TOOL_ID=$(printf '%s' "$PAYLOAD" | jq -r '(.tool_use_id // empty)' 2>/dev/null) || TOOL_ID=
fi

[ -n "$TOOL" ] || exit 0

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || exit 0
# shellcheck source=bin/fm-question-lib.sh
. "$SCRIPT_DIR/fm-question-lib.sh"
fm_question_tool_blocks "$TOOL" || exit 0

FM_ROOT=${FM_ROOT_OVERRIDE:-$(CDPATH='' cd -- "$SCRIPT_DIR/.." 2>/dev/null && pwd -P)} || exit 0
FM_HOME=${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
CONFIG=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}

# A crewmate never addresses the captain, and a non-firstmate repo has no fleet
# to park, so only a genuine primary home (plain checkout or marked secondmate
# home) is in scope. Any failure to confirm the home is inert, never a block.
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0

# Allow, after filing the picker's questions as held calls (header above).
allow() {
  if [ -n "$TOOL_ID" ] && [ -n "$TOOL_INPUT" ] && [ "$CLAUDE_MODE" -eq 1 ] \
    && printf '%s' "$PAYLOAD" | FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-digest-read-check.sh" check --claude >/dev/null 2>&1; then
    printf '%s' "$TOOL_INPUT" | FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-question-call.sh" open "$TOOL_ID" >/dev/null 2>&1 || true
  fi
  exit 0
}

# Like FM_ALLOW_SUBAGENT, an environment variable set at launch, so no
# in-session tool call can release the guard for the call that follows.
[ "${FM_ALLOW_QUESTION_TOOL:-}" != "1" ] || allow

json_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr '\n' ' '
}

deny() {  # <reason>
  local escaped
  escaped=$(json_escape "$1")
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny"},"systemMessage":"%s"}\n' "$escaped" >&2
  [ "$CLAUDE_MODE" -eq 1 ] || printf '{"decision":"deny","reason":"%s"}\n' "$escaped"
  exit 2
}

LINKS=$(fm_question_input_links "$TOOL_INPUT" | tr '\n' ' ')
LINKS=${LINKS% }
if [ -n "$LINKS" ]; then
  deny "[question-link] A link inside the $TOOL picker cannot be clicked there: $LINKS. Print each link as plain text in this turn's message first, then ask again with the link out of the picker's question and options (blocked tool: $TOOL)."
fi

# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"
fm_supervision_needed "$STATE" || allow

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$SCRIPT_DIR/fm-supervision-engine-lib.sh"

WHY=
if [ "$CLAUDE_MODE" -ne 1 ]; then
  WHY="only a Claude primary has a keeper that keeps supervision running while a question waits"
elif ! fm_question_keepable "$STATE" "$CONFIG" "$TRANSCRIPT"; then
  WHY="nothing can keep supervision running while it waits: $FM_QUESTION_UNKEEPABLE"
elif fm_question_captain_present "$STATE" "$SCRIPT_DIR"; then
  allow
elif [ -n "$FM_QUESTION_CAPTAIN_AGE" ]; then
  WHY="the captain's last message or answer in this session was $(((FM_QUESTION_CAPTAIN_AGE + 59) / 60)) minutes ago, outside the $(( $(fm_question_present_window) / 60 ))-minute presence window"
else
  WHY="the captain has sent no message in this session"
fi

# The refused question itself, so none of it is lost when the turn moves on.
ASKED=
if [ -n "$TOOL_INPUT" ]; then
  ASKED=$(printf '%s' "$TOOL_INPUT" | jq -r '
      [.questions[]? | select(type == "object")
        | "\"\(.question // "")\" options: \([.options[]? | if type == "object"
            then (.label // "" | tostring) + (if (.description // "") != "" then " (\(.description))" else "" end)
            else tostring end] | join(" | "))"]
      | join("; ") | explode | map(if . < 32 or . == 127 then 32 else . end) | implode | gsub("  +"; " ")' 2>/dev/null) || ASKED=
fi
CARRY=
[ -z "$ASKED" ] \
  || CARRY=" The refused question, to carry forward whole: $ASKED. Re-offer it as that hold's call: bin/fm-captain-hold.sh hold <task-id> --reason \"<why it waits for him>\" --kind reversible|arjun-only --ask \"<question>\" --options \"<A>|<B>[|<C>]\" --recommend \"<A>\"."

REASON="[question-park] $TOOL holds this turn open until the captain answers, and $WHY, so while it waits fleet work under way could stall behind it. Instead, put the question in this turn's final message (context, options, your recommendation), hold the item it gates for the captain (AGENTS.md section 10), and end the turn: keep working everything else, and only the item that needs the answer waits (blocked tool: $TOOL).$CARRY Launch the session with FM_ALLOW_QUESTION_TOOL=1 for a deliberate exception."

deny "$REASON"

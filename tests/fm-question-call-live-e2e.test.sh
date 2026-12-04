#!/usr/bin/env bash
# Opt-in credentialed live guard for a helm picker's questions as held captain
# calls (bin/fm-question-call.sh, filed by bin/fm-question-pretool-check.sh).
#
# Proves against the real installed Claude Code, in an isolated idle lab copy
# of this checkout (never a live fleet home), the facts the mirror rests on:
#   1. the tracked PreToolUse guard receives the picker's tool_use_id and its
#      questions, so an allowed picker is filed as one held call carrying the
#      picker's options while the selector is open;
#   2. submitting the picker runs the tracked PostToolUse hook with the answers
#      keyed by question text, which closes that call through the helm picker;
#   3. a call answered elsewhere first (the keyed intake Launchpad uses) keeps
#      that answer when the picker is submitted later with another choice, and
#      the hook's additionalContext reaches the model naming the first answer.
# Each picker is one model turn. Evidence lines start with "# ".
#
#   FM_QUESTION_CALL_LIVE_E2E=1 tests/fm-question-call-live-e2e.test.sh
#
# FM_QUESTION_CALL_LIVE_MODEL (default haiku) picks the primary's model.
# Claude keeps its existing managed authentication; the lab path's project
# transcript directory in Claude's own store is removed at exit.
# shellcheck disable=SC2016 # single-quoted scripts expand inside their own shells
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate opt-in FM_QUESTION_CALL_LIVE_E2E claude tmux jq tasks-axi git

CLAUDE_VERSION=$(claude --version 2>/dev/null | head -n 1)
MODEL=${FM_QUESTION_CALL_LIVE_MODEL:-haiku}
LAB=$(fm_test_tmproot fm-question-call-live)
LAB=$(cd -P "$LAB" && pwd -P)
FM="$LAB/fm"
SOCK="fmqcl-$$"
PROJECTS="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects"
unset FM_HOME FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE FM_ALLOW_QUESTION_TOOL \
  TMUX TMUX_PANE PI_CODING_AGENT NO_MISTAKES_GATE
while IFS= read -r name; do
  unset "$name"
done < <(env | grep -E '^(CLAUDECODE|CLAUDE_CODE_[A-Z_]+|CLAUDE_PID|CLAUDE_EFFORT)=' | cut -d= -f1 | sort -u)

evidence() { printf '# %s %s\n' "$(date '+%H:%M:%S')" "$*"; }

cleanup() {
  tmux -L "$SOCK" kill-server >/dev/null 2>&1 || true
  rm -rf "${PROJECTS:?}/$(printf '%s' "$FM" | sed 's/[^A-Za-z0-9]/-/g')"
  fm_test_cleanup
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

wait_until() {  # <polls of 0.5s> <command...>
  local limit=$1 i=0
  shift
  while [ "$i" -lt "$limit" ]; do
    "$@" && return 0
    sleep 0.5
    i=$((i + 1))
  done
  return 1
}
screen() { tmux -L "$SOCK" capture-pane -p -t primary 2>/dev/null; }
selector_open() { screen | grep -q 'Esc to cancel'; }
diagnose() {
  printf -- '--- calls\n%s\n--- backlog\n%s\n--- screen\n%s\n' \
    "$(head -n 5 "$FM"/state/question-calls/* 2>/dev/null)" "$(cat "$FM/data/backlog.md" 2>/dev/null)" "$(screen | grep -v '^ *$' | tail -n 40)"
}
lab() { env FM_HOME="$FM" "$@"; }
# The one picker record the guard wrote, and the row its first question went to.
record() { find "$FM/state/question-calls" -type f ! -name '.*' 2>/dev/null | head -n 1; }
recorded() { [ -n "$(record)" ]; }
no_record() { [ -z "$(record)" ]; }
row_now() { awk -F '\t' '$1 == 0 { print $2 }' "$(record)"; }
show_row() { lab "$FM/bin/fm-tasks-axi.sh" show "$1" --full; }
row_state() { show_row "$1" | sed -n 's/^  state: //p'; }
row_done() { [ "$(row_state "$1")" = "done" ]; }
# An extended pattern on the screen; a reply line opens with "● ", which the
# prompt echoed above it never does.
said() { screen | grep -Eq "$1"; }

choose() {  # <screen> <option>
  local cursor target moves key
  cursor=$(printf '%s\n' "$1" | grep -n '❯' | head -n 1 | cut -d: -f1)
  target=$(printf '%s\n' "$1" | grep -nF -- "$2" | head -n 1 | cut -d: -f1)
  [ -n "$cursor" ] && [ -n "$target" ] || return 0
  moves=$((target - cursor))
  key=Down
  [ "$moves" -ge 0 ] || { key=Up; moves=$((0 - moves)); }
  while [ "$moves" -gt 0 ]; do
    tmux -L "$SOCK" send-keys -t primary "$key"
    sleep 0.3
    moves=$((moves - 1))
  done
  tmux -L "$SOCK" send-keys -t primary Enter
  sleep 2
}
submit() {  # <prompt>
  tmux -L "$SOCK" send-keys -t primary -l "$1"
  sleep 1
  tmux -L "$SOCK" send-keys -t primary Enter
}

# --- the lab: an idle primary home, so the guard allows the picker -----------
# The lab session skips the forced digest read (FM_ALLOW_UNREAD_DIGEST=1), whose
# refusal of the picker tests/fm-question-call.test.sh covers.

mkdir -p "$FM"
git -C "$ROOT" ls-files -z -co --exclude-standard \
  | (cd "$ROOT" && tar --null -T - -cf -) | (cd "$FM" && tar -xf -)
git -C "$FM" init -q -b main
git -C "$FM" add -A >/dev/null
git -C "$FM" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -q -m lab
rm -rf "$FM/state" "$FM/data"
mkdir -p "$FM/state" "$FM/config" "$FM/data"
fm_test_tasks_toml "$FM/.tasks.toml"
printf '## In flight\n\n## Queued\n\n## Done\n' > "$FM/data/backlog.md"
jq -e '[.hooks.PostToolUse[] | select(.matcher == "AskUserQuestion") | .hooks[]
    | select(.command | contains("fm-question-call.sh answered"))] | length == 1' \
  "$FM/.claude/settings.json" >/dev/null || fail "the lab lacks the tracked PostToolUse registration"

tmux -L "$SOCK" new-session -d -s primary -x 220 -y 50 -c "$FM" \
  "env FM_HOME='$FM' FM_ALLOW_UNREAD_DIGEST=1 CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude --model $MODEL --effort low --dangerously-skip-permissions" \
  || fail "the tmux session did not start"
i=0
while [ "$i" -lt 90 ]; do
  s=$(screen)
  case "$s" in
    *'Yes, I trust this folder'*) choose "$s" 'Yes, I trust this folder' ;;
    *'Yes, I accept'*) choose "$s" 'Yes, I accept' ;;
    *'external CLAUDE.md'*|*'external imports'*) choose "$s" 'Yes, allow external imports' ;;
    *'❯'*) break ;;
  esac
  sleep 1
  i=$((i + 1))
done
[ "$i" -lt 90 ] || fail "Claude $CLAUDE_VERSION never showed its composer"$'\n'"$(diagnose)"
sleep 3

# 1 and 2. A picker is filed as a held call, and its answer closes that call.
submit 'This is an isolated test lab. Use no tool except one AskUserQuestion call: one question, "Pick a color for the lab", header "Color", options "Red (Recommended)" and "Blue". After it returns, reply with exactly DONE.'
wait_until 240 selector_open || fail "step 1: the selector never opened"$'\n'"$(diagnose)"
wait_until 60 recorded || fail "step 1: the guard filed no held call for the open picker"$'\n'"$(diagnose)"
row=$(row_now)
case "$row" in helm-q-*) ;; *) fail "step 1: the picker's question was not filed: '$row'"$'\n'"$(diagnose)" ;; esac
show_row "$row" | grep -qF 'options: Red|Blue; recommended: Red' \
  || fail "step 1: the held call lacks the picker's options"$'\n'"$(show_row "$row")"
evidence "step 1: selector open; held call $row filed with options Red|Blue ($CLAUDE_VERSION, model $MODEL)"
tmux -L "$SOCK" send-keys -t primary Enter
sleep 1
selector_open && tmux -L "$SOCK" send-keys -t primary Enter
wait_until 120 row_done "$row" || fail "step 2: the picker's answer did not close $row"$'\n'"$(diagnose)"
show_row "$row" | grep -qF 'Captain answered this call through the helm picker.' \
  || fail "step 2: $row was not closed through the helm picker"$'\n'"$(show_row "$row")"
show_row "$row" | grep -qF 'Answer: Red' || fail "step 2: $row lost the picked answer"$'\n'"$(show_row "$row")"
wait_until 60 no_record || fail "step 2: the picker record was not removed"
evidence "step 2: PostToolUse closed $row with 'Red' through the helm picker"
wait_until 240 said '● DONE' || fail "step 2: the turn never ended"$'\n'"$(diagnose)"

# 3. A call answered elsewhere first keeps that answer, and main is told.
submit 'Use no tool except one AskUserQuestion call: one question, "Pick a size for the lab", header "Size", options "Small" and "Large". After it returns, if you received hook context starting [question-call] that names a first answer that stands, reply with exactly FIRST=<that answer>; otherwise reply with exactly NONE.'
wait_until 240 selector_open || fail "step 3: the selector never opened"$'\n'"$(diagnose)"
wait_until 60 recorded || fail "step 3: the guard filed no held call"$'\n'"$(diagnose)"
row=$(row_now)
printf '%s\tLarge\tLarge\n' "$row" | lab "$FM/bin/fm-captain-hold.sh" answers --source launchpad >/dev/null \
  || fail "step 3: the keyed intake did not take the first answer for $row"
evidence "step 3: $row answered 'Large' through the keyed intake while the selector stayed open"
tmux -L "$SOCK" send-keys -t primary Enter
sleep 1
selector_open && tmux -L "$SOCK" send-keys -t primary Enter
wait_until 60 no_record || fail "step 3: the PostToolUse hook never ran"$'\n'"$(diagnose)"
wait_until 240 said '● (FIRST=|NONE)' || fail "step 3: the turn never ended"$'\n'"$(diagnose)"
said '● FIRST=Large' || fail "Claude $CLAUDE_VERSION did not hand the hook's first-answer context to the model"$'\n'"$(diagnose)"
show_row "$row" | grep -qF 'Answer: Large' || fail "step 3: the first answer did not stand"$'\n'"$(show_row "$row")"
show_row "$row" | grep -qF 'through the helm picker' && fail "step 3: the refused picker answer was recorded"
evidence "step 3: the picker's 'Small' was refused; $row keeps 'Large'; the model quoted FIRST=Large"

pass "question call live ($CLAUDE_VERSION): a helm picker is one held call, its answer closes it, and a first answer elsewhere stands with main told"

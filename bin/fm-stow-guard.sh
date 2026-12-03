#!/usr/bin/env bash
# fm-stow-guard.sh - Claude Stop hook that asks a primary session to /stow
# before context compaction, and with `prompt`, the UserPromptSubmit hook that
# records a fresh-restart offer for a /stow the captain types.
#
# Opt in by creating the home-local config/stow-guard file. Absent means off.
# docs/configuration.md "Stow guard" owns that gate and its tunables. This
# header owns the transcript read, the state file, and the block message.
#
# With the file present, defaults are 300000 context tokens and 24 hours since
# the newest /stow this hook has seen. Optional lines are tokens=<n>,
# hours=<n>, restart=1 and daily=1. Blank lines and lines starting with # are
# ignored; a line this hook does not know, such as the notify_command line
# bin/fm-helm-refresh.sh reads, is skipped.
# An unusable value keeps its default. An hour above 87600 or a token count above
# 100000000 is unusable, so the shell comparison stays inside integer range.
# FM_STOW_CONTEXT_TOKENS and FM_STOW_MAX_AGE_HOURS override those two lines
# when they are usable integers. FM_STOW_GUARD_NOW overrides the clock for tests.
#
# The context ask fires once when the newest usage in the transcript tail is at
# or above the token line, then again only after a later read falls below
# two-thirds of that line. It asks for the stow skill's quick save
# (`/stow quick`), because a full pass does not fit between the line and
# compaction. The age ask fires when the newest seen full /stow is older than
# the hour line, and then not again for an hour; it asks for the full pass.
# It waits while the context reading is at or above the token line, so the
# full pass comes after a compaction or a fresh start, never in the gap before
# compaction. When both are due on one stop, the context ask wins, and its ask
# time holds the age ask off for the next hour. The age ask is skipped when
# a /stow timestamp cannot be read, including when python3 is missing, so a
# just-completed /stow is not asked for again from a stale clock. The stored
# state is what makes each ask once per crossing, so a continuation stop
# (stop_hook_active / stopHookActive) is handled like any other stop. The first
# opt-in stop with no /stow in the tail starts the age clock instead of asking.
#
# Context size is the same sum warm-cache compaction uses: input + cache_read
# + cache_creation on the newest usage object in the last 2MB of the transcript.
# A full /stow is a Skill tool call whose skill is stow, in that same tail,
# unless the first word of its args is quick (any case). A quick save does not
# move the clock, so the full pass still comes due after quick saves. The
# newest full one is remembered in state/.stow-guard.json as last_stow, so a
# later tail that no longer contains it does not rewind the clock.
#
# Neither ask offers a fresh restart or writes an offer, so the /stow it asks
# for saves and keeps the session. It carries an existing offer through
# unchanged.
#
# With daily=1, the age ask is the daily one. When the session asking holds
# state/.lock under the same id in state/.lock-session and runs in a tmux or
# Herdr pane bin/fm-primary-pane-lib.sh can name, the ask also records
# daily:{sid, at} in the state file, and its message says the pass is the
# daily one; the stow skill's receipt then runs `bin/fm-helm-refresh.sh
# daily`, which owns every check after it. For that session the age ask also
# waits while state/.helm-refresh-last-captain shows a captain prompt for it
# within FM_HELM_REFRESH_DAILY_QUIET seconds (default 1800), so the daily pass
# lands in a quiet spell; 6 hours past the age line it gives the plain age ask
# instead, so the full pass is never lost to a busy day. A daily record is
# carried through like the offer.
#
# With restart=1, `fm-stow-guard.sh prompt` is the one writer of that offer:
# it records offer:{sid, at} for the session, and changes nothing else in the
# state file, when a submitted prompt is /stow itself: after trimming
# whitespace, exactly /stow or /stow followed by whitespace and arguments
# (Claude Code 2.1.328 puts a typed /stow in the payload's prompt as typed;
# docs/verification/supervision.md "Helm refresh by /clear"), except when its
# first argument word is quick, in any case: a quick save never claims reset-safe, so a
# /stow quick records no offer. It also needs a
# Claude session id, this session holding state/.lock under that same id in
# state/.lock-session, and a tmux or Herdr pane bin/fm-primary-pane-lib.sh
# can name. Anything that reaches the session as fleet input (a from-firstmate
# marker, an operational doorbell, a <task-notification> rewake) does not
# start with /stow, so it records nothing. The limit: a bare /stow typed into
# the helm's pane counts as the captain's, whoever typed it. The offer lets
# `bin/fm-helm-refresh.sh request`, which owns what happens next, run after a
# reset-safe receipt; with no request, the session compacts as before.
# With restart=1 or daily=1, while state/.helm-refresh-pending names this
# session, the same hook also
# writes state/.helm-refresh-last-prompt, one line `<epoch> <kind> <sid>`
# (tab-separated) for every submitted prompt: kind fleet for a from-firstmate
# marker, an operational envelope or doorbell, or a <task-notification>, and
# captain for anything else; a later fleet prompt never replaces a captain or
# fleet-said record, and one that finds a fleet turn no Stop judged (an
# interrupted turn) records fleet-said. While that request is pending, the Stop hook judges the
# fleet turn's end from the payload's last_assistant_message, with its
# surrounding whitespace trimmed: exactly `Captain, shipshape.`, or the first
# line of the last reply that was not a no-op repeated alone (the no-op
# replies of AGENTS.md section 9), rewrites the record's kind to fleet-quiet;
# any other message, or none, to fleet-said. Every Stop that is not judged
# quiet keeps its message's first line in state/.helm-refresh-last-reply as
# `<sid> <line>` (tab-separated) for a later turn's repeat; the first is the
# stow turn's own reply, and since every later one is fleet-said or follows a
# captain prompt, the stow receipt is the only line a quiet repeat can carry. With daily=1 it writes every captain prompt to the
# session state/.lock-session names, at any time, to
# state/.helm-refresh-last-captain as `<epoch> <sid>`
# (tab-separated). bin/fm-helm-refresh.sh reads both. This
# mode prints nothing and always exits 0, because UserPromptSubmit output
# enters the context and a non-zero exit can block the prompt.
#
# The hook prints one Claude block decision, or nothing. Any unreadable
# payload, missing jq, scope miss, or state-write failure exits 0 and prints
# nothing, so a Stop is never stuck on this hook. It is silent for a Cursor
# payload, for Grok, in a marked secondmate home, and outside a plain primary
# checkout. A Stop block in a secondmate home would leave its parent recording
# idle while that session was still working.
set -u
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh" || exit 0
# shellcheck source=bin/fm-primary-pane-lib.sh
. "$SCRIPT_DIR/fm-primary-pane-lib.sh" || exit 0

usage() {
  cat <<'EOF'
usage: fm-stow-guard.sh [prompt]

Claude Stop hook, or with `prompt`, its UserPromptSubmit hook.
Reads the hook payload on stdin.
Create config/stow-guard to enable it. See the script header.
EOF
}

mode=stop
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  "") ;;
  prompt) mode=prompt ;;
  *) usage >&2; exit 2 ;;
esac

if [ -n "${GROK_AGENT:-}${GROK_HOOK_EVENT:-}" ]; then
  exit 0
fi

if [ -t 0 ]; then
  usage
  exit 0
fi

payload=$(cat || true)
[ -n "$payload" ] || exit 0
command -v jq >/dev/null 2>&1 || exit 0

if ! jq -e . >/dev/null 2>&1 <<<"$payload"; then
  exit 0
fi

cursor=$(jq -r '.cursor_version // .cursorVersion // empty' <<<"$payload" 2>/dev/null || true)
[ -z "$cursor" ] || exit 0

sid=$(jq -r '.session_id // .sessionId // empty' <<<"$payload" 2>/dev/null || true)
[ -n "$sid" ] || sid=session
transcript=$(jq -r '.transcript_path // .transcriptPath // empty' <<<"$payload" 2>/dev/null || true)

fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0
fm_root_is_secondmate_home "$FM_ROOT" && exit 0
[ -f "$CONFIG/stow-guard" ] || exit 0

threshold=300000
hours=24
restart=0
daily=0
line='' key='' value=''
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in
    ''|'#'*) continue ;;
  esac
  key=${line%%=*}
  value=${line#*=}
  case "$value" in
    ''|*[!0-9]*|0*) continue ;;
  esac
  case "$key" in
    tokens) threshold=$value ;;
    hours) hours=$value ;;
    restart) [ "$value" != 1 ] || restart=1 ;;
    daily) [ "$value" != 1 ] || daily=1 ;;
  esac
done < "$CONFIG/stow-guard"

# write_line <path> <line>: replace a one-line record atomically, or leave it.
write_line() {
  local tmp
  tmp=$(mktemp "$1.XXXXXX" 2>/dev/null) || return 0
  if ! printf '%s\n' "$2" > "$tmp" 2>/dev/null || ! mv -f "$tmp" "$1" 2>/dev/null; then
    rm -f "$tmp"
  fi
}

if [ "$mode" = prompt ]; then
  { [ "$restart" -eq 1 ] || [ "$daily" -eq 1 ]; } && [ "$sid" != session ] || exit 0
  prompt=$(jq -r '.prompt // empty | strings' <<<"$payload" 2>/dev/null) || exit 0
  prompt_now=${FM_STOW_GUARD_NOW:-$(date +%s)}
  pending="$STATE/.helm-refresh-pending"
  # Who started this turn: a fleet wake (a from-firstmate marker, an
  # operational envelope or doorbell, or a rewake), or the captain. Only the
  # two records below need the answer.
  prompt_kind=captain
  if [ "$daily" -eq 1 ] || [ -f "$pending" ]; then
    # shellcheck source=bin/fm-operational-input.sh
    if . "$SCRIPT_DIR/fm-operational-input.sh" >/dev/null 2>&1; then
      if fm_message_from_firstmate "$prompt" \
        || fm_operational_input_classify "$prompt" _kind \
        || fm_operational_doorbell_kind "$prompt" "$STATE" _kind; then
        prompt_kind=fleet
      fi
    fi
    case "${prompt#"${prompt%%[![:space:]]*}"}" in
      '<task-notification>'*) prompt_kind=fleet ;;
    esac
  fi
  # The daily refresh waits for, and refuses on, a recent captain prompt.
  if [ "$daily" -eq 1 ] && [ "$prompt_kind" = captain ] \
    && [ "$(cat "$STATE/.lock-session" 2>/dev/null)" = "$sid" ]; then
    write_line "$STATE/.helm-refresh-last-captain" "$prompt_now"$'\t'"$sid"
  fi
  # While a helm refresh waits for this session, tell its owner who started
  # each new turn: a fleet wake it may wait through, or the captain.
  if [ -f "$pending" ] \
    && [ "$(jq -r '.sid // empty' "$pending" 2>/dev/null)" = "$sid" ]; then
    record="$STATE/.helm-refresh-last-prompt"
    # A captain prompt, or a fleet turn that ended with a message for the
    # captain, since the request stays recorded, so a later fleet prompt
    # never hides it from the owner.
    pending_at=$(jq -r '.at // 0' "$pending" 2>/dev/null) || pending_at=0
    IFS=$'\t' read -r last_at last_kind last_sid 2>/dev/null < "$record" || last_kind=
    case "$pending_at" in ''|*[!0-9]*) pending_at=0 ;; esac
    case "${last_at:-}" in ''|*[!0-9]*) last_at=0 ;; esac
    if [ "$prompt_kind" = fleet ] && { [ "$last_kind" = captain ] || [ "$last_kind" = fleet-said ]; } \
      && [ "${last_sid:-}" = "$sid" ] && [ "$last_at" -ge "$pending_at" ]; then
      prompt_kind=
    fi
    # A fleet turn that never reached a Stop, such as an interrupted one, was
    # never judged, so it counts as one that ended with a message.
    if [ "$prompt_kind" = fleet ] && [ "$last_kind" = fleet ] \
      && [ "${last_sid:-}" = "$sid" ] && [ "$last_at" -ge "$pending_at" ]; then
      prompt_kind=fleet-said
    fi
    if [ -n "$prompt_kind" ] && tmp=$(mktemp "$record.XXXXXX" 2>/dev/null); then
      if ! printf '%s\t%s\t%s\n' "$prompt_now" "$prompt_kind" "$sid" > "$tmp" 2>/dev/null \
        || ! mv -f "$tmp" "$record" 2>/dev/null; then
        rm -f "$tmp"
      fi
    fi
  fi
  # Only restart=1 makes a typed /stow offer a fresh start.
  [ "$restart" -eq 1 ] || exit 0
  prompt=${prompt#"${prompt%%[![:space:]]*}"}
  prompt=${prompt%"${prompt##*[![:space:]]}"}
  case "$prompt" in
    /stow|/stow[[:space:]]*) ;;
    *) exit 0 ;;
  esac
  # A quick save never claims reset-safe, so its offer could only expire.
  stow_args=${prompt#/stow}
  stow_args=${stow_args#"${stow_args%%[![:space:]]*}"}
  case "$stow_args" in
    [Qq][Uu][Ii][Cc][Kk]|[Qq][Uu][Ii][Cc][Kk][[:space:]]*) exit 0 ;;
  esac
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$SCRIPT_DIR/fm-session-lock-lib.sh" >/dev/null 2>&1 || exit 0
  fm_session_lock_owned_by_self "$STATE" >/dev/null 2>&1 || exit 0
  [ "$(cat "$STATE/.lock-session" 2>/dev/null)" = "$sid" ] || exit 0
  fm_primary_pane_transport --default-session || exit 0
  now=${FM_STOW_GUARD_NOW:-$(date +%s)}
  case "$now" in
    ''|*[!0-9]*) exit 0 ;;
  esac
  state_path="$STATE/.stow-guard.json"
  current='{}'
  if [ -f "$state_path" ]; then
    current=$(jq -c 'if type == "object" then . else {} end' "$state_path" 2>/dev/null) || current='{}'
    [ -n "$current" ] || current='{}'
  fi
  tmp=$(mktemp "$state_path.XXXXXX" 2>/dev/null) || exit 0
  if ! jq -n --argjson current "$current" --arg sid "$sid" --argjson at "$now" \
      '$current + {offer:{sid:$sid, at:$at}}' > "$tmp" 2>/dev/null \
    || ! mv -f "$tmp" "$state_path" 2>/dev/null; then
    rm -f "$tmp"
  fi
  exit 0
fi

# While a helm refresh waits for this session, judge how each fleet turn
# ended, from the turn's final message: a no-op reply (exactly
# `Captain, shipshape.`, or the first line of the last reply that was not a
# no-op repeated alone, AGENTS.md section 9) is fleet-quiet, and anything else
# is fleet-said, which may be an ask the captain sees only in chat. The header
# owns the records.
pending="$STATE/.helm-refresh-pending"
if { [ "$restart" -eq 1 ] || [ "$daily" -eq 1 ]; } && [ "$sid" != session ] && [ -f "$pending" ] \
  && [ "$(jq -r '.sid // empty' "$pending" 2>/dev/null)" = "$sid" ]; then
  reply=$(jq -r '.last_assistant_message // empty | strings' <<<"$payload" 2>/dev/null) || reply=
  reply=${reply#"${reply%%[![:space:]]*}"}
  reply=${reply%"${reply##*[![:space:]]}"}
  record="$STATE/.helm-refresh-last-prompt"
  replied="$STATE/.helm-refresh-last-reply"
  pending_at=$(jq -r '.at // 0' "$pending" 2>/dev/null) || pending_at=0
  case "$pending_at" in ''|*[!0-9]*) pending_at=0 ;; esac
  last_at='' last_kind='' last_sid='' verdict=''
  IFS=$'\t' read -r last_at last_kind last_sid 2>/dev/null < "$record" || last_kind=
  case "$last_at" in ''|*[!0-9]*) last_at=0 last_kind= ;; esac
  if [ "$last_sid" = "$sid" ] && [ "$last_at" -ge "$pending_at" ] \
    && { [ "$last_kind" = fleet ] || [ "$last_kind" = fleet-quiet ]; }; then
    before='' before_sid=''
    IFS=$'\t' read -r before_sid before 2>/dev/null < "$replied" || before=
    [ "$before_sid" = "$sid" ] || before=
    verdict=fleet-said
    if [ "$reply" = 'Captain, shipshape.' ] || { [ -n "$before" ] && [ "$reply" = "$before" ]; }; then
      verdict=fleet-quiet
    fi
    write_line "$record" "$last_at"$'\t'"$verdict"$'\t'"$sid"
  fi
  # A no-op reply keeps the line it may repeat, so the next no-op can too.
  first=${reply%%$'\n'*}
  first=${first%"${first##*[![:space:]]}"}
  [ "$verdict" = fleet-quiet ] || [ -z "$first" ] || write_line "$replied" "$sid"$'\t'"$first"
fi

if [ -n "${FM_STOW_CONTEXT_TOKENS:-}" ]; then
  case "$FM_STOW_CONTEXT_TOKENS" in
    ''|*[!0-9]*|0*) ;;
    *) threshold=$FM_STOW_CONTEXT_TOKENS ;;
  esac
fi
if [ -n "${FM_STOW_MAX_AGE_HOURS:-}" ]; then
  case "$FM_STOW_MAX_AGE_HOURS" in
    ''|*[!0-9]*|0*) ;;
    *) hours=$FM_STOW_MAX_AGE_HOURS ;;
  esac
fi
# Reject an over-long digit string before the shell compares it. A value past
# these widths is already above the caps below, and an unbounded integer would
# overflow the later arithmetic.
if [ "${#threshold}" -gt 9 ] || [ "$threshold" -gt 100000000 ]; then
  threshold=300000
fi
if [ "${#hours}" -gt 5 ] || [ "$hours" -gt 87600 ]; then
  hours=24
fi
max_age=$((hours * 3600))
rearm_below=$((threshold * 2 / 3))

now=${FM_STOW_GUARD_NOW:-$(date +%s)}
case "$now" in
  ''|*[!0-9]*) exit 0 ;;
esac

state_path="$STATE/.stow-guard.json"
last_stow=
asked=0
fired='{}'
offer=null
daily_record=null
if [ -f "$state_path" ]; then
  last_stow=$(jq -r '.last_stow // empty' "$state_path" 2>/dev/null || true)
  asked=$(jq -r '.asked // 0' "$state_path" 2>/dev/null || echo 0)
  fired=$(jq -c '.fired // {}' "$state_path" 2>/dev/null || echo '{}')
  offer=$(jq -c '.offer // null' "$state_path" 2>/dev/null || echo null)
  daily_record=$(jq -c '.daily // null' "$state_path" 2>/dev/null || echo null)
fi
case "$last_stow" in
  ''|*[!0-9]*) last_stow= ;;
esac
case "$asked" in
  ''|*[!0-9]*) asked=0 ;;
esac
if ! jq -e 'type == "object"' >/dev/null 2>&1 <<<"$fired"; then
  fired='{}'
fi
if ! jq -e 'type == "object" or . == null' >/dev/null 2>&1 <<<"$offer"; then
  offer=null
fi
if ! jq -e 'type == "object" or . == null' >/dev/null 2>&1 <<<"$daily_record"; then
  daily_record=null
fi

tokens=0
seen_stow=
saves_readable=0
if [ -n "$transcript" ] && [ -r "$transcript" ]; then
  tokens=$(tail -c 2000000 "$transcript" | jq -R -r '
      fromjson? | .message.usage // empty | select(type == "object")
      | (.input_tokens // 0) + (.cache_read_input_tokens // 0) + (.cache_creation_input_tokens // 0)
    ' | awk 'NF { n = $0 } END { if (n == "") print 0; else print n + 0 }') || tokens=0
  case "$tokens" in
    ''|*[!0-9]*) tokens=0 ;;
  esac
  if command -v python3 >/dev/null 2>&1; then
    if seen_stow=$(tail -c 2000000 "$transcript" | jq -R -r '
        fromjson? | .timestamp as $ts | select($ts != null)
        | .message.content[]?
        | select(.type == "tool_use" and .name == "Skill" and .input.skill == "stow")
        | select((.input.args // "" | tostring | ascii_downcase
            | [splits("[[:space:]]+")] | map(select(. != "")) | .[0] // "") != "quick")
        | $ts
      ' | python3 -c 'import datetime, sys
best = 0
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        stamp = int(datetime.datetime.fromisoformat(line.replace("Z", "+00:00")).timestamp())
    except Exception:
        continue
    if stamp > best:
        best = stamp
if best:
    print(best)
'); then
      saves_readable=1
    else
      seen_stow=
    fi
    case "$seen_stow" in
      ''|*[!0-9]*) seen_stow= ;;
    esac
  fi
fi

if [ "$tokens" -gt 0 ] && [ "$tokens" -lt "$rearm_below" ]; then
  fired=$(jq -c --arg sid "$sid" 'del(.[$sid])' <<<"$fired") || exit 0
fi
if [ -n "$seen_stow" ]; then
  if [ -z "$last_stow" ] || [ "$seen_stow" -gt "$last_stow" ]; then
    last_stow=$seen_stow
  fi
fi

# daily_session: with daily=1, this stop is the lock-holding primary's own,
# in a pane a refresh can prove, so its age ask is the daily one.
daily_session() {
  [ "$daily" -eq 1 ] && [ "$sid" != session ] || return 1
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$SCRIPT_DIR/fm-session-lock-lib.sh" >/dev/null 2>&1 || return 1
  fm_session_lock_owned_by_self "$STATE" >/dev/null 2>&1 || return 1
  [ "$(cat "$STATE/.lock-session" 2>/dev/null)" = "$sid" ] || return 1
  fm_primary_pane_transport --default-session
}

# captain_recent: the captain prompted this session within the quiet window.
captain_recent() {
  local at=0 who='' quiet
  quiet=${FM_HELM_REFRESH_DAILY_QUIET:-}
  case "$quiet" in ''|0*|*[!0-9]*) quiet=1800 ;; esac
  IFS=$'\t' read -r at who 2>/dev/null < "$STATE/.helm-refresh-last-captain" || return 1
  case "$at" in ''|*[!0-9]*) return 1 ;; esac
  [ "$who" = "$sid" ] && [ $((now - at)) -lt "$quiet" ]
}

reason=
has_fired=$(jq -r --arg sid "$sid" 'if .[$sid] == true then "1" else "0" end' <<<"$fired") || exit 0
if [ "$tokens" -ge "$threshold" ] && [ "$has_fired" -eq 0 ]; then
  reason="fm-stow-guard: context is ${tokens} tokens, near auto-compaction."
  reason="$reason Run the stow skill now with the argument quick (/stow quick) for a quick save, then continue the turn you were in."
  fired=$(jq -c --arg sid "$sid" '.[$sid] = true' <<<"$fired") || exit 0
elif [ "$saves_readable" -eq 1 ] && [ -z "$last_stow" ]; then
  last_stow=$now
elif [ "$saves_readable" -eq 1 ] && [ "$tokens" -lt "$threshold" ] \
    && [ $((now - last_stow)) -ge "$max_age" ] && [ $((now - asked)) -ge 3600 ]; then
  # The daily pass waits for a quiet spell, at most 6 hours past the age
  # line, and records its daily ask; past that bound, the plain ask fires.
  if daily_session && ! captain_recent; then
    reason="fm-stow-guard: the last full /stow is older than ${hours}h, and this is the daily pass that can start the helm fresh."
    reason="$reason Run the /stow skill now (full pass, no argument); its receipt says what follows, then continue the turn you were in."
    daily_record=$(jq -nc --arg sid "$sid" --argjson at "$now" '{sid:$sid, at:$at}') || exit 0
  elif daily_session && [ $((now - last_stow)) -lt $((max_age + 21600)) ]; then
    :
  else
    reason="fm-stow-guard: the last full /stow is older than ${hours}h."
    reason="$reason Run the /stow skill now (full pass, no argument), then continue the turn you were in."
  fi
fi
if [ -n "$reason" ]; then
  asked=$now
fi

tmp=$(mktemp "$STATE/.stow-guard.json.XXXXXX") || exit 0
if [ -n "$last_stow" ]; then
  jq -n --argjson last_stow "$last_stow" --argjson asked "$asked" --argjson fired "$fired" \
    --argjson offer "$offer" --argjson daily "$daily_record" \
    '{last_stow:$last_stow, asked:$asked, fired:$fired} + (if $offer == null then {} else {offer:$offer} end)
      + (if $daily == null then {} else {daily:$daily} end)' \
    > "$tmp" || { rm -f "$tmp"; exit 0; }
else
  jq -n --argjson asked "$asked" --argjson fired "$fired" --argjson offer "$offer" \
    --argjson daily "$daily_record" \
    '{asked:$asked, fired:$fired} + (if $offer == null then {} else {offer:$offer} end)
      + (if $daily == null then {} else {daily:$daily} end)' \
    > "$tmp" || { rm -f "$tmp"; exit 0; }
fi
mv -f "$tmp" "$state_path" || { rm -f "$tmp"; exit 0; }

if [ -n "$reason" ]; then
  jq -nc --arg reason "$reason" '{decision:"block", reason:$reason}'
fi
exit 0

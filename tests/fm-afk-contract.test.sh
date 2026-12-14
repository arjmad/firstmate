#!/usr/bin/env bash
# Quiet daemon records carry no instructions or authority.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CONTRACT="$ROOT/bin/fm-afk-contract.sh"
TMP_ROOT=$(fm_test_tmproot fm-afk-contract-tests)

make_home() {  # <name> -> prints the home dir
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/state"
  printf '%s\n' "$dir"
}

contract() {  # <home> <args...>
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$CONTRACT" "$@"
}

home=$(make_home quiet)
for command in "$CONTRACT" "$ROOT/bin/fm-afk-launch.sh"; do
  for mode in '' away; do
    if FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_AFK_MODE="$mode" "$command" enter >/dev/null 2>&1; then
      fail "$command accepted a non-quiet entry"
    fi
  done
  if FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_AFK_MODE=quiet "$command" enter --words "merge green" >/dev/null 2>&1; then
    fail "$command accepted instructions"
  fi
done
[ ! -e "$home/state/.afk-contract" ] && [ ! -e "$home/state/.afk" ] || fail "unexpected record"
pass "neither launch nor direct entry can request the retired posture"
FM_AFK_MODE=quiet contract "$home" enter >/dev/null
contract "$home" validate || fail "quiet record invalid"
[ "$(contract "$home" mode)" = quiet ] || fail "quiet record misread"
cp "$home/state/.afk-contract" "$home/original"
FM_AFK_MODE=quiet contract "$home" enter >/dev/null
cmp "$home/original" "$home/state/.afk-contract" || fail "refresh changed the record"
archive=$(contract "$home" archive)
cmp "$home/original" "$archive" || fail "archive did not retain the quiet record"
pass "quiet refresh is idempotent and normal shutdown archives the record"

printf 'version: 2\nentered: 2025-01-01T00:00:00Z\nentered_epoch: 1\nwords: -\n' > "$home/state/.afk-contract"
if contract "$home" validate || contract "$home" mode; then fail "legacy record became active"; fi
if FM_AFK_MODE=quiet contract "$home" enter >/dev/null 2>&1; then fail "overwrote a legacy record"; fi
grep -q '^words: -' "$home/state/.afk-contract" || fail "legacy record changed"
pass "old instructions cannot reactivate a mode or be silently overwritten"

printf 'kind=ship\n' > "$home/state/job.meta"
printf 'kind=secondmate\n' > "$home/state/seat.meta"
[ "$(contract "$home" live-workers)" = 1 ] || fail "worker count includes a persistent seat"
pass "intake still counts ordinary workers"

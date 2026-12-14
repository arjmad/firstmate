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

# Old records are evidence only. Never re-enable them or render their words.
write_legacy() {
  local home=$1 version=$2
  {
    printf 'version: %s\n' "$version"
    cat <<'EOF'
entered: 2026-09-20T01:00:00Z
entered_epoch: 1789600000
expected_return: 2026-09-20T09:00Z
reach_channels: none
reach_announced: Previous policy
spend_max_concurrent_workers: 3
EOF
    if [ "$version" = 1 ]; then printf 'merge_grants:\n  - task-a\n'; fi
    printf 'confirmed: 2026-09-20T01:00:05Z\nconfirmed_epoch: 1789600005\n'
    printf 'words: |-\n  RECORDED_TEXT\n  mode: quiet\n'
    if [ "$version" = 1 ]; then printf 'clauses:\n  - id: 1\n    action: merge\nrefused:\n'; fi
  } > "$home/state/.afk-contract"
}

home=$(make_home upgrade)
record="$home/state/.afk-contract"
for version in 1 2; do
  write_legacy "$home" "$version"
  cp "$record" "$home/original-$version"
  if contract "$home" validate || contract "$home" mode; then fail "activated a retired v$version"; fi
  archive=$(contract "$home" retire-legacy) || fail "could not upgrade v$version"
  [ ! -e "$record" ] || fail "v$version not retired"
  cmp "$home/original-$version" "$archive" || fail "v$version not preserved"
  [ -z "$(contract "$home" retire-legacy)" ] || fail "replayed retirement"
done
cmp "$home/original-1" "$home/state/afk-contracts/1789600000.afk-contract" || fail "overwrote an earlier archive"
[ ! -e "$home/state/.supervise-daemon.lock" ] || fail "retirement leaked the daemon lock"
pass "retirement archives v1 and v2 unchanged, once, without interpreting words or overwriting another archive"

write_legacy "$home" 2
sed '/^words:/i\
mode: quiet
' "$home/original-2" > "$record"
cp "$record" "$home/prior-quiet"
contract "$home" validate || fail "refused prior quiet record"
[ -z "$(contract "$home" retire-legacy)" ] || fail "reported retirement for quiet mode"
cmp "$record" "$home/prior-quiet" || fail "retired quiet mode"
contract "$home" archive >/dev/null || fail "prior quiet record no longer stoppable"
pass "the upgrade leaves a legitimate earlier quiet session alone"

for damage in '/^confirmed_epoch:/d' 's/^version: 2/version: 4/' 's/^expected_return:.*/expected_return: invalid/' \
  's/^words:.*/words: -/' '/^  /d' '/^entered_epoch:/p' 's/^confirmed:.*/mode: broken/'; do
  sed "$damage" "$home/original-2" > "$record"
  cp "$record" "$home/before"
  if contract "$home" retire-legacy >/dev/null 2>&1 || contract "$home" archive >/dev/null 2>&1; then
    fail "archived damaged data ($damage)"
  fi
  cmp "$record" "$home/before" || fail "modified damaged data"
done
rm "$record"
ln -s "$home/original-2" "$record"
if contract "$home" retire-legacy >/dev/null 2>&1; then fail "archived a symlink"; fi
rm "$record"
pass "corrupt, partial, foreign and linked records stay blocked for inspection"

write_legacy "$home" 2
for artifact in .afk .afk-daemon-terminal .subsuper-escalations; do
  printf '%s\n' "$$" > "$home/state/$artifact"
  if contract "$home" retire-legacy >/dev/null 2>&1; then fail "retired despite $artifact"; fi
  cmp "$record" "$home/original-2" && [ -s "$home/state/$artifact" ] || fail "lost $artifact"
  rm "$home/state/$artifact"
done
# A crash may leave this advisory PID in use by a different process.
printf '%s\n' "$$" > "$home/state/.supervise-daemon.pid"
mkdir "$home/state/.supervise-daemon.lock"
printf '%s\n' "$$" > "$home/state/.supervise-daemon.lock/pid"
if contract "$home" archive >/dev/null 2>&1; then fail "archived under a live daemon"; fi
rm "$home/state/.supervise-daemon.lock/pid"
rmdir "$home/state/.supervise-daemon.lock"
archive=$(contract "$home" retire-legacy) || fail "a reused PID prevented retirement"
[ "$(cat "$home/state/.supervise-daemon.pid")" = "$$" ] || fail "retirement rewrote the stale PID"
cmp "$home/original-2" "$archive" || fail "shutdown changed the old record"
pass "shutdown must finish and recover outstanding escalations before the archive"

# The supported recovery path consumes a leftover daemon flag, then archives.
write_legacy "$home" 2
printf '1789600000\n' > "$home/state/.afk"
(
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-merge-authority-lib.sh"
  if fm_merge_authority_resolve "$home" "$home/state" "$home/state/task.meta" task; then
    fail "old record was used as authority"
  fi
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-afk-launch.sh" stop >/dev/null 2>&1 \
    || fail "launcher could not finish a legacy shutdown"
  [ ! -e "$home/state/.afk" ] && [ ! -e "$record" ] || fail "launcher kept stale state"
  fm_merge_authority_resolve "$home" "$home/state" "$home/state/task.meta" task || fail "merge gate stayed blocked"
  [ "$FM_MERGE_AUTHORITY" = attended ] || fail "migration granted special merge authority"
)
pass "a stale PID blocks neither startup nor launcher shutdown, and ordinary merge authority returns"

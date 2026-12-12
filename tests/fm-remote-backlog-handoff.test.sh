#!/usr/bin/env bash
# Outbox-based remote secondmate backlog handoff and dropped-link recovery.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
TMP_ROOT=$(fm_test_tmproot fm-remote-handoff)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
PARENT="$TMP_ROOT/parent"
REMOTE_ROOT="$TMP_ROOT/remote-root"
REMOTE="$TMP_ROOT/remote"
FAKEBIN=$(fm_fakebin "$TMP_ROOT/fake")
SSH_COUNT="$TMP_ROOT/ssh.count"
WAKE_LOG="$TMP_ROOT/wake.log"
mkdir -p "$PARENT/data" "$PARENT/state" "$REMOTE_ROOT/bin" \
  "$REMOTE/data" "$REMOTE/state" "$REMOTE/config" "$REMOTE/projects" "$REMOTE/bin"
# Tear down deterministically. Releasing the blocked stages and killing the
# detached remote worker is not enough on its own: kill only signals, so the
# worker (and this shell's own background stages) could still be writing into
# $TMP_ROOT when rm -rf ran, which surfaced as a real CI flake:
#   rm: cannot remove '/tmp/fm-remote-handoff.XXXXXX': Directory not empty
# So wait for the worker to actually exit and drain the shell's background jobs
# before removing the tree, then retry rm -rf until the now-quiesced tree is gone.
fm_remote_handoff_teardown() {
  local worker_pid i
  [ -z "${STORE_STUB_PID:-}" ] || kill "$STORE_STUB_PID" 2>/dev/null || true
  touch "$TMP_ROOT/put.release" "$TMP_ROOT/route.release" 2>/dev/null || true
  if [ -f "$TMP_ROOT/remote-jobs/worker.pid" ]; then
    worker_pid=$(cat "$TMP_ROOT/remote-jobs/worker.pid" 2>/dev/null || true)
    if [ -n "$worker_pid" ]; then
      kill "$worker_pid" 2>/dev/null || true
      i=0
      while [ "$i" -lt 500 ] && kill -0 "$worker_pid" 2>/dev/null; do
        sleep 0.01
        i=$((i + 1))
      done
    fi
  fi
  wait 2>/dev/null || true
  i=0
  while [ "$i" -lt 50 ]; do
    rm -rf -- "$TMP_ROOT" 2>/dev/null && return 0
    sleep 0.02
    i=$((i + 1))
  done
  rm -rf -- "$TMP_ROOT" 2>/dev/null || true
}
trap fm_remote_handoff_teardown EXIT
printf 'fixture\n' > "$REMOTE_ROOT/AGENTS.md"
cp "$ROOT/bin/fm-remote-entrypoint.sh" "$ROOT/bin/fm-remote-job-lib.sh" \
  "$ROOT/bin/fm-remote-job-worker.sh" "$ROOT/bin/fm-remote-file.sh" \
  "$ROOT/bin/fm-backlog-receive.sh" "$ROOT/bin/fm-tasks-axi-lib.sh" \
  "$ROOT/bin/fm-wake-lib.sh" "$ROOT/bin/fm-path-lib.sh" "$ROOT/bin/fm-trap-lib.sh" "$ROOT/bin/fm-inbox.sh" \
  "$ROOT/bin/fm-tasks-axi.sh" "$ROOT/bin/fm-backlog-transition-lib.sh" "$ROOT/bin/fm-hold-reason-lib.sh" \
  "$ROOT/bin/fm-backlog-owner-lib.sh" "$ROOT/bin/fm-backlog-row-lib.sh" \
  "$ROOT/bin/fm-timeout-lib.sh" "$ROOT/bin/fm-pr-lib.sh" "$REMOTE_ROOT/bin/"
ln -s "$(command -v tasks-axi)" "$REMOTE_ROOT/bin/tasks-axi"
ln -s "$(command -v node)" "$REMOTE_ROOT/bin/node"
chmod +x "$REMOTE_ROOT/bin"/*.sh
git -C "$REMOTE_ROOT" init -q -b main
git -C "$REMOTE_ROOT" config user.email test@example.com
git -C "$REMOTE_ROOT" config user.name Test
git -C "$REMOTE_ROOT" add AGENTS.md bin
git -C "$REMOTE_ROOT" commit -qm 'tracked remote fixture'
printf 'fixture\n' > "$REMOTE/AGENTS.md"
printf 'ios\n' > "$REMOTE/.fm-secondmate-home"
cat > "$PARENT/data/secondmates.md" <<EOF
- ios - iOS delivery (host: remote-mac; root: $REMOTE_ROOT; home: $REMOTE; scope: iOS work; projects: alpha; added 2026-08-02)
EOF
cat > "$PARENT/state/ios.meta" <<EOF
window=fm-remote:w1:p1
endpoint_task_id=ios
harness=claude
kind=secondmate
mode=secondmate
remote_host=remote-mac
remote_root=$REMOTE_ROOT
remote_backend=herdr
remote_herdr_session=fm-remote
remote_target=fm-remote:w1:p1
EOF
: > "$WAKE_LOG"

cat > "$FAKEBIN/fake-ssh" <<'SH'
#!/usr/bin/env bash
count=$(cat "$FM_FAKE_SSH_COUNT" 2>/dev/null || echo 0)
printf '%s\n' "$((count + 1))" > "$FM_FAKE_SSH_COUNT"
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    --) shift; break ;;
    *) exit 90 ;;
  esac
done
host=$1
entry=$2
shift 2
[ "$host" = remote-mac ] || exit 91
[ "$entry" = fm-remote-entrypoint.sh ] || exit 92
argv_b64=$4
command_name=$(perl -MMIME::Base64=decode_base64 -e '$d=decode_base64($ARGV[0]); ($c)=split(/\0/, $d); print $c' "$argv_b64")
case "${FM_FAKE_SSH_MODE:-normal}:$command_name" in
  *:fm-remote-secondmate-control.sh)
    printf '%s\n' "$command_name" >> "$FM_FAKE_REMOTE_WAKE_LOG"
    [ "${FM_FAKE_REMOTE_WAKE_RC:-0}" -eq 0 ] || printf 'remote receiver wake failed\n' >&2
    exit "${FM_FAKE_REMOTE_WAKE_RC:-0}"
    ;;
  unreachable:*) exit 255 ;;
  serialize:fm-backlog-receive.sh)
    if mkdir "$FM_FAKE_SERIALIZE_ONCE" 2>/dev/null; then
      touch "$FM_FAKE_SERIALIZE_ENTERED"
      while [ ! -f "$FM_FAKE_SERIALIZE_RELEASE" ]; do sleep 0.02; done
    fi
    exec "$FM_FAKE_REMOTE_ENTRYPOINT" "$@"
    ;;
  after-put:fm-remote-file.sh)
    "$FM_FAKE_REMOTE_ENTRYPOINT" "$@"
    exit 255
    ;;
  after-receive:fm-backlog-receive.sh)
    "$FM_FAKE_REMOTE_ENTRYPOINT" "$@"
    exit 255
    ;;
  store-mate:fm-inbox.sh)
    # The remote job clears its command's environment, which would send a
    # store mate's reads to the default store address; here the mate's
    # command keeps the test store's address and token.
    FM_HOME="$FM_FAKE_REMOTE_HOME" exec perl -MMIME::Base64=decode_base64 -e \
      '@a = split(/\0/, decode_base64(shift)); $c = shift @a; exec("$ENV{FM_FAKE_REMOTE_ROOT}/bin/$c", @a) or exit 127' "$argv_b64"
    ;;
  *) exec "$FM_FAKE_REMOTE_ENTRYPOINT" "$@" ;;
esac
SH
chmod +x "$FAKEBIN/fake-ssh"

handoff_env() {
  FM_HOME="$PARENT" \
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_SSH_BIN="$FAKEBIN/fake-ssh" \
  FM_FAKE_SSH_COUNT="$SSH_COUNT" \
  FM_FAKE_REMOTE_WAKE_LOG="$WAKE_LOG" \
  FM_FAKE_REMOTE_WAKE_RC="${FM_FAKE_REMOTE_WAKE_RC:-0}" \
  FM_FAKE_SERIALIZE_ONCE="$TMP_ROOT/serialize.once" \
  FM_FAKE_SERIALIZE_ENTERED="$TMP_ROOT/serialize.entered" \
  FM_FAKE_SERIALIZE_RELEASE="$TMP_ROOT/serialize.release" \
  FM_FAKE_REMOTE_ENTRYPOINT="$REMOTE_ROOT/bin/fm-remote-entrypoint.sh" \
  FM_FAKE_REMOTE_ROOT="$REMOTE_ROOT" \
  FM_FAKE_REMOTE_HOME="$REMOTE" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux \
  FM_REMOTE_JOB_STATE_ROOT="$TMP_ROOT/remote-jobs" \
  "$@"
}

sha256_file() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'; else sha256sum "$1" | awk '{print $1}'; fi
}

printf 'complete handoff payload\n' > "$TMP_ROOT/complete-payload"
complete_bytes=$(LC_ALL=C wc -c < "$TMP_ROOT/complete-payload" | tr -d ' ')
complete_hash=$(sha256_file "$TMP_ROOT/complete-payload")
if printf 'complete' | FM_HOME="$REMOTE" "$REMOTE_ROOT/bin/fm-remote-file.sh" \
  put state/handoff/integrity.outbox.md 1024 "$complete_bytes" "$complete_hash" 1 >/dev/null 2>&1; then
  fail "confined put published a truncated payload"
fi
assert_absent "$REMOTE/state/handoff/integrity.outbox.md" "truncated confined put published a destination"
FM_HOME="$REMOTE" "$REMOTE_ROOT/bin/fm-remote-file.sh" \
  put state/handoff/integrity.outbox.md 1024 "$complete_bytes" "$complete_hash" 2 \
  < "$TMP_ROOT/complete-payload" >/dev/null
printf 'stale handoff payload\n' > "$TMP_ROOT/stale-payload"
stale_bytes=$(LC_ALL=C wc -c < "$TMP_ROOT/stale-payload" | tr -d ' ')
stale_hash=$(sha256_file "$TMP_ROOT/stale-payload")
if FM_HOME="$REMOTE" "$REMOTE_ROOT/bin/fm-remote-file.sh" \
  put state/handoff/integrity.outbox.md 1024 "$stale_bytes" "$stale_hash" 1 \
  < "$TMP_ROOT/stale-payload" >/dev/null 2>&1; then
  fail "confined put accepted a superseded payload generation"
fi
cmp -s "$TMP_ROOT/complete-payload" "$REMOTE/state/handoff/integrity.outbox.md" \
  || fail "superseded confined put replaced the current payload"
pass "confined put rejects incomplete and superseded payload generations"
rm -f "$REMOTE/state/handoff/integrity.outbox.md" "$REMOTE/state/handoff/.integrity.upload-generation"

mkdir -p "$REMOTE/state/handoff" "$TMP_ROOT/external-handoff"
printf 'race-safe handoff\n' > "$TMP_ROOT/race-payload"
race_bytes=$(LC_ALL=C wc -c < "$TMP_ROOT/race-payload" | tr -d ' ')
race_hash=$(sha256_file "$TMP_ROOT/race-payload")
(
  set -o pipefail
  (
    while [ ! -f "$TMP_ROOT/put.release" ]; do sleep 0.02; done
    cat "$TMP_ROOT/race-payload"
  ) | FM_HOME="$REMOTE" "$REMOTE_ROOT/bin/fm-remote-file.sh" \
    put state/handoff/race.outbox.md 1024 "$race_bytes" "$race_hash" 1
) > "$TMP_ROOT/put-race.out" 2>&1 &
put_race_pid=$!
put_wait=0
while ! find "$REMOTE/state/handoff" -maxdepth 1 -name '.put.*' -print -quit | grep -q .; do
  kill -0 "$put_race_pid" 2>/dev/null || fail "confined put exited before staging input"
  put_wait=$((put_wait + 1))
  [ "$put_wait" -le 250 ] || fail "confined put never staged input"
  sleep 0.02
done
mv "$REMOTE/state/handoff" "$TMP_ROOT/pinned-handoff"
ln -s "$TMP_ROOT/external-handoff" "$REMOTE/state/handoff"
touch "$TMP_ROOT/put.release"
if wait "$put_race_pid"; then
  fail "confined put reported success after its destination directory changed"
fi
if find "$TMP_ROOT/external-handoff" -mindepth 1 -print -quit | grep -q .; then
  fail "confined put followed a replacement handoff symlink"
fi
assert_absent "$TMP_ROOT/pinned-handoff/race.outbox.md" "confined put retained a publication outside the named handoff directory"
rm -f "$REMOTE/state/handoff"
mv "$TMP_ROOT/pinned-handoff" "$REMOTE/state/handoff"
pass "confined put rejects directory replacement without external writes"

write_backlog() {
  cat > "$PARENT/data/backlog.md" <<EOF
## In flight

## Queued
$1

## Done
EOF
}

# Completion can become unknown after the remote atomic move. The local outbox
# remains the whole recovery record, the primary dispatch queue is already
# empty, and a blind retry is not performed inside the transport call.
write_backlog $'- [ ] ios-a - first iOS task (repo: alpha)\n- [ ] ios-b - dependent iOS task (repo: alpha) blocked-by: ios-a - waits'
: > "$SSH_COUNT"
set +e
FM_FAKE_SSH_MODE=after-receive handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios ios-a ios-b \
  > "$TMP_ROOT/ambiguous.out" 2>&1
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "handoff claimed success after ambiguous remote receipt"
assert_forwarding_row "$PARENT/data/backlog.md" ios-a ios "ambiguous handoff left ios-a dispatchable in the primary backlog"
assert_forwarding_row "$PARENT/data/backlog.md" ios-b ios "ambiguous handoff left ios-b dispatchable in the primary backlog"
assert_present "$PARENT/data/handoff/ios.outbox.md" "ambiguous handoff lost its durable outbox"
if [ ! -f "$REMOTE/data/backlog.md" ]; then
  printf 'handoff output:\n%s\n' "$(cat "$TMP_ROOT/ambiguous.out")" >&2
  fail "remote atomic receipt created no destination backlog before the dropped acknowledgement"
fi
if ! grep -F ios-a "$REMOTE/data/backlog.md" >/dev/null; then
  printf 'handoff output:\n%s\nremote backlog:\n%s\n' "$(cat "$TMP_ROOT/ambiguous.out")" "$(cat "$REMOTE/data/backlog.md")" >&2
  fail "remote atomic receipt did not deliver ios-a before the dropped acknowledgement"
fi
assert_grep 'ios-b' "$REMOTE/data/backlog.md" "remote atomic receipt did not deliver ios-b before the dropped acknowledgement"
[ "$(cat "$SSH_COUNT")" -eq 2 ] || fail "transport retried an ambiguously completed command"
pass "ambiguous receipt leaves one durable outbox and no duplicate dispatchable source"

out=$(handoff_env "$ROOT/bin/fm-backlog-handoff.sh" --resume-pending)
assert_contains "$out" 'received: ios moved=0 already=2' "retry did not classify already-delivered keys idempotently"
[ "$(grep -cF fm-remote-secondmate-control.sh "$WAKE_LOG")" -eq 1 ] \
  || fail "confirmed remote receipt did not wake its supported receiver endpoint exactly once"
assert_absent "$PARENT/data/handoff/ios.outbox.md" "confirmed retry did not clean the local outbox"
[ "$(grep -cF -- '- [ ] ios-a - first iOS task' "$REMOTE/data/backlog.md")" -eq 1 ] \
  || fail "receipt retry duplicated ios-a"
[ "$(grep -cF -- '- [ ] ios-b - dependent iOS task' "$REMOTE/data/backlog.md")" -eq 1 ] \
  || fail "receipt retry duplicated ios-b"
pass "re-delivery after unknown completion converges without duplication"

# A dropped transfer can leave a complete atomically published scratch file but
# cannot apply half a backlog mutation. The next explicit recovery overwrites
# that scratch and receives it normally.
rm -f "$REMOTE/data/backlog.md"
write_backlog '- [ ] transfer-cut - survives a dropped transfer (repo: alpha)'
: > "$SSH_COUNT"
set +e
FM_FAKE_SSH_MODE=after-put handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios transfer-cut \
  > "$TMP_ROOT/transfer-cut.out" 2>&1
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "handoff claimed success after a dropped transfer acknowledgement"
assert_forwarding_row "$PARENT/data/backlog.md" transfer-cut ios "dropped transfer left the item dispatchable"
assert_present "$PARENT/data/handoff/ios.outbox.md" "dropped transfer lost the local outbox"
assert_present "$REMOTE/state/handoff/ios.outbox.md" "dropped transfer did not atomically publish its remote scratch copy"
assert_absent "$REMOTE/data/backlog.md" "dropped transfer applied a destination mutation"
handoff_env "$ROOT/bin/fm-backlog-handoff.sh" --resume-pending >/dev/null \
  || fail "recovery after dropped transfer failed"
assert_grep 'transfer-cut' "$REMOTE/data/backlog.md" "recovery after dropped transfer lost the item"
assert_absent "$PARENT/data/handoff/ios.outbox.md" "recovery after dropped transfer left the local outbox"
pass "dropped transfer recovery overwrites scratch and delivers exactly once"

rm -f "$REMOTE/data/backlog.md" "$TMP_ROOT/serialize.entered" "$TMP_ROOT/serialize.release"
rm -rf "$TMP_ROOT/serialize.once"
write_backlog '- [ ] serialized-a - first concurrent handoff (repo: alpha)'
FM_FAKE_SSH_MODE=serialize handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios serialized-a \
  > "$TMP_ROOT/serialized-a.out" 2>&1 &
handoff_a=$!
wait_for_serialization=0
while [ ! -f "$TMP_ROOT/serialize.entered" ]; do
  kill -0 "$handoff_a" 2>/dev/null || fail "first serialized handoff exited before receipt"
  wait_for_serialization=$((wait_for_serialization + 1))
  [ "$wait_for_serialization" -le 250 ] || fail "first serialized handoff never reached receipt"
  sleep 0.02
done
# Filed beside the forwarding row the first handoff already wrote.
tasks-axi add serialized-b "second concurrent handoff" --repo alpha \
  --file "$PARENT/data/backlog.md" --backend markdown >/dev/null \
  || fail "could not file the second concurrent handoff's row"
FM_FAKE_SSH_MODE=serialize handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios serialized-b \
  > "$TMP_ROOT/serialized-b.out" 2>&1 &
handoff_b=$!
sleep 0.2
assert_grep 'serialized-b' "$PARENT/data/backlog.md" "concurrent handoff staged while the first transaction was in flight"
assert_no_grep 'serialized-b' "$PARENT/data/handoff/ios.outbox.md" "concurrent handoff mutated the in-flight outbox"
touch "$TMP_ROOT/serialize.release"
wait "$handoff_a" || fail "first serialized handoff failed"
wait "$handoff_b" || fail "second serialized handoff failed"
assert_forwarding_row "$PARENT/data/backlog.md" serialized-a ios "first serialized handoff remained dispatchable"
assert_forwarding_row "$PARENT/data/backlog.md" serialized-b ios "second serialized handoff remained dispatchable"
[ "$(grep -cF serialized-a "$REMOTE/data/backlog.md")" -eq 1 ] \
  || fail "first serialized handoff was lost or duplicated"
[ "$(grep -cF serialized-b "$REMOTE/data/backlog.md")" -eq 1 ] \
  || fail "second serialized handoff was lost or duplicated"
assert_absent "$PARENT/data/handoff/ios.outbox.md" "serialized handoffs left a pending outbox"
pass "concurrent handoffs serialize staging through confirmed cleanup"

# The route of the Jade incident: a row Jade follows by its `jade-request:` line
# goes to a remote secondmate. This home keeps a forwarding row her request id
# still finds, a rerun after delivery changes nothing on either side, and the
# mate's merged line on this home's copy of its channel closes the row with
# the PR, its header ending in the verdict her reader parses.
rm -f "$REMOTE/data/backlog.md"
write_backlog $'- [ ] jade-remote - Jade asks for a report (repo: business) (kind: ship)\n  jade-request: handoff-R-1127-01\n  The full spec stays with the mate.'
fm_test_tasks_toml "$PARENT/.tasks.toml"
handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios jade-remote > "$TMP_ROOT/jade-remote.out" 2>&1 \
  || fail "remote handoff of a Jade row failed: $(cat "$TMP_ROOT/jade-remote.out")"
assert_forwarding_row "$PARENT/data/backlog.md" jade-remote ios "a remote handoff left no forwarding row"
assert_grep '  jade-request: handoff-R-1127-01' "$PARENT/data/backlog.md" \
  "the forwarding row lost the request id its follower reads"
assert_grep 'Handed off to secondmate ios: Jade asks for a report' "$PARENT/data/backlog.md" \
  "the forwarding row's title does not name the secondmate"
assert_no_grep 'The full spec stays with the mate.' "$PARENT/data/backlog.md" \
  "the forwarding row copied the work's body"
assert_grep 'The full spec stays with the mate.' "$REMOTE/data/backlog.md" "the work did not reach the remote mate"
before=$(cat "$PARENT/data/backlog.md")
: > "$SSH_COUNT"
out=$(handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios jade-remote 2>&1) \
  || fail "a repeat remote handoff of a delivered row failed: $out"
assert_contains "$out" 'already handed off to ios' "a repeat remote handoff did not report the forwarding row"
[ "$before" = "$(cat "$PARENT/data/backlog.md")" ] || fail "a repeat remote handoff changed this home's backlog"
[ ! -s "$SSH_COUNT" ] || fail "a repeat remote handoff of a delivered row reached the remote host"
[ "$(grep -cF -- '- [ ] jade-remote - ' "$REMOTE/data/backlog.md")" -eq 1 ] \
  || fail "a repeat remote handoff duplicated the remote row"
# The remote mate closes its copy; its report lands on its own parent channel,
# which the parent's remote reply adapter mirrors into state/ios.status.
printf 'schema=fm-secondmate-parent.v1\nroute=remote\nparent_host=parent-host\n' > "$REMOTE/.fm-secondmate-parent"
fm_test_tasks_toml "$REMOTE/.tasks.toml"
FM_HOME="$REMOTE" FM_STATE_OVERRIDE="$REMOTE/state" FM_DATA_OVERRIDE="$REMOTE/data" FM_CONFIG_OVERRIDE="$REMOTE/config" \
  "$ROOT/bin/fm-tasks-axi.sh" "done" jade-remote --pr https://github.com/o/business/pull/1002 > "$TMP_ROOT/jade-remote-done.out" 2>&1 \
  || fail "the remote mate's close failed: $(cat "$TMP_ROOT/jade-remote-done.out")"
assert_grep 'handoff jade-remote done pr=https://github.com/o/business/pull/1002' "$REMOTE/state/parent-replies.status" \
  "the remote mate's close of a received row did not report it on its parent channel"
cat "$REMOTE/state/parent-replies.status" >> "$PARENT/state/ios.status"
FM_HOME="$PARENT" FM_STATE_OVERRIDE="$PARENT/state" FM_DATA_OVERRIDE="$PARENT/data" \
  "$ROOT/bin/fm-inbox.sh" close-handed-off > "$TMP_ROOT/jade-remote-close.out" 2>&1 \
  || fail "close-handed-off failed: $(cat "$TMP_ROOT/jade-remote-close.out")"
grep -Eq '^- \[x\] jade-remote - Handed off to secondmate ios: .*https://github\.com/o/business/pull/1002.* \(merged [0-9-]+\)$' \
  "$PARENT/data/backlog.md" \
  || fail "the mate's close report did not close the forwarding row with its PR and a trailing verdict: $(grep -F jade-remote "$PARENT/data/backlog.md")"
assert_absent "$PARENT/state/inbox/.handed-off/jade-remote" "a closed forwarding row kept its handed-off record"
pass "a remote handoff keeps a forwarding row that closes when the remote mate closes its copy"

# A row handed to a remote mate before its code recorded handed-in rows is
# adopted by --resume-pending (run at bootstrap) through bin/fm-on.sh, once the
# mate can be reached, and then never again.
write_backlog '- [ ] remote-old - an older remote handoff (repo: business)'
handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios remote-old > "$TMP_ROOT/remote-old.out" 2>&1 \
  || fail "remote handoff of remote-old failed: $(cat "$TMP_ROOT/remote-old.out")"
[ "$(sed -n 3p "$PARENT/state/inbox/.handed-off/remote-old")" != handed-in ] \
  || fail "a remote move marked its row recorded before the mate confirmed it"
rm -f "$REMOTE/state/inbox/.handed-in/remote-old"
FM_FAKE_SSH_MODE=unreachable handoff_env "$ROOT/bin/fm-backlog-handoff.sh" --resume-pending \
  > "$TMP_ROOT/remote-adopt-offline.out" 2>&1 || true
assert_grep 'could not record remote-old as handed in to remote secondmate ios' "$TMP_ROOT/remote-adopt-offline.out" \
  "an unreachable mate's adoption failed silently"
[ "$(sed -n 3p "$PARENT/state/inbox/.handed-off/remote-old")" != handed-in ] \
  || fail "an unreachable mate's row was marked recorded"
handoff_env "$ROOT/bin/fm-backlog-handoff.sh" --resume-pending > "$TMP_ROOT/remote-adopt.out" 2>&1 \
  || fail "--resume-pending failed: $(cat "$TMP_ROOT/remote-adopt.out")"
assert_grep 'remote-old' "$REMOTE/state/inbox/.handed-in/remote-old" \
  "--resume-pending did not record the older row in the remote mate home: $(cat "$TMP_ROOT/remote-adopt.out")"
[ "$(sed -n 3p "$PARENT/state/inbox/.handed-off/remote-old")" = handed-in ] \
  || fail "--resume-pending did not mark the adopted row as recorded"
rm -f "$REMOTE/state/inbox/.handed-in/remote-old"
handoff_env "$ROOT/bin/fm-backlog-handoff.sh" --resume-pending >/dev/null 2>&1 \
  || fail "a second --resume-pending failed"
assert_absent "$REMOTE/state/inbox/.handed-in/remote-old" "a second --resume-pending adopted an adopted row again"
pass "--resume-pending adopts a remote mate's older rows once it can reach the mate"

# A stale tasks-axi lock is removed only on the destination host after the first
# move refusal proves a retry is needed. The dead pid and age satisfy the same
# conservative procedure tasks-axi prints.
write_backlog '- [ ] stale-lock-item - remote stale lock recovery (repo: alpha)'
printf '999999:abandoned:0:1\n' > "$REMOTE/data/backlog.md.lock"
touch -t 202001010000 "$REMOTE/data/backlog.md.lock"
handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios stale-lock-item >/dev/null \
  || fail "host-local stale lock recovery did not retry receipt"
assert_grep 'stale-lock-item' "$REMOTE/data/backlog.md" "stale-lock receipt lost the item"
assert_absent "$REMOTE/data/backlog.md.lock" "stale destination lock survived successful receipt"
pass "receiver removes one proven dead stale lock and retries once"

# Unreachable delivery keeps the backlog-format outbox visible to bootstrap.
write_backlog '- [ ] pending-offline - waits for the remote Mac (repo: alpha)'
set +e
FM_FAKE_SSH_MODE=unreachable handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios pending-offline \
  > "$TMP_ROOT/offline.out" 2>&1
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "offline handoff claimed success"
bootstrap_out=$(FM_HOME="$PARENT" FM_ROOT_OVERRIDE="$ROOT" FM_BACKEND=tmux \
  FM_BOOTSTRAP_DETECT_ONLY=1 "$ROOT/bin/fm-bootstrap.sh" 2>&1)
assert_contains "$bootstrap_out" 'SECONDMATE_HANDOFF: secondmate ios: pending delivery: 1 item(s)' \
  "bootstrap did not surface the pending outbox count"
handoff_env "$ROOT/bin/fm-backlog-handoff.sh" --resume-pending >/dev/null \
  || fail "pending bootstrap-visible outbox did not later converge"
pass "bootstrap detects pending outbox handoffs without a journal"

write_backlog '- [ ] remote-wake-fail - receiver failure stays recoverable (repo: alpha)'
FM_FAKE_REMOTE_WAKE_RC=1 handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios remote-wake-fail \
  > "$TMP_ROOT/remote-wake-fail.out" 2>&1 \
  || fail "durably received remote handoff failed only because its best-effort wake failed"
assert_contains "$(cat "$TMP_ROOT/remote-wake-fail.out")" 'receiver wake failed' \
  "remote receiver wake failure was not surfaced"
assert_absent "$PARENT/data/handoff/ios.outbox.md" \
  "remote receiver wake failure retained the durably received outbox"
assert_present "$PARENT/state/.backlog-handoff-ios.wake-pending" \
  "remote receiver wake failure was not tracked separately"
handoff_env "$ROOT/bin/fm-backlog-handoff.sh" --resume-pending >/dev/null \
  || fail "remote receiver wake failure did not recover through resume-pending"
assert_absent "$PARENT/state/.backlog-handoff-ios.wake-pending" \
  "remote receiver wake recovery left separate wake state pending"
pass "remote handoff releases durable work and separately retries its receiver wake"

# The receiver wake is a best-effort live nudge sent AFTER the backlog receipt
# is durable. A wake whose remote transport is lost leaves its correlation
# undelivered with delivery unknown, and the watcher's very next pending-reply
# tick escalates that correlation. That escalated-but-undelivered wake must
# stay retryable: the outbox otherwise jams every later handoff to this mate
# behind a correlation the resume refuses to resend forever.
write_backlog '- [ ] wake-escalated - escalated undelivered wake stays retryable (repo: alpha)'
wakes_before=$(grep -cF fm-remote-secondmate-control.sh "$WAKE_LOG")
FM_FAKE_REMOTE_WAKE_RC=255 handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios wake-escalated \
  > "$TMP_ROOT/wake-escalated.out" 2>&1 \
  || fail "durably received handoff failed only because its wake transport was lost"
assert_grep 'wake-escalated' "$REMOTE/data/backlog.md" "lost wake transport did not leave the backlog durably received"
assert_absent "$PARENT/data/handoff/ios.outbox.md" "lost wake transport retained the durably received outbox"
wake_marker=$(cat "$PARENT/state/.backlog-handoff-ios.wake-pending" 2>/dev/null || true)
case "$wake_marker" in
  pending:*) escalated_corr=${wake_marker#pending:} ;;
  *) fail "lost wake transport did not leave a pending correlated wake, got '$wake_marker'" ;;
esac
escalated_rec="$PARENT/state/pending-replies/$escalated_corr"
[ -f "$escalated_rec" ] || fail "lost wake transport left no pending-reply record for $escalated_corr"
[ "$(grep '^phase=' "$escalated_rec" | cut -d= -f2-)" = delivery_unknown ] \
  || fail "lost wake transport did not record delivery unknown"
# The watcher's pending-reply tick (bin/fm-watch.sh -> fm_pending_reply_tick)
# escalates an undelivered delivery-unknown correlation before any resume runs.
bash -c '. "$1"; fm_pending_reply_tick "$2"' _ "$ROOT/bin/fm-pending-reply-lib.sh" "$PARENT/state" \
  || fail "pending-reply tick failed on the undelivered wake"
[ "$(grep '^phase=' "$escalated_rec" | cut -d= -f2-)" = escalated ] \
  || fail "watcher tick did not escalate the undelivered wake, got $(grep '^phase=' "$escalated_rec")"
[ -z "$(grep '^delivered_epoch=' "$escalated_rec" | cut -d= -f2-)" ] \
  || fail "escalation must not invent a delivery for the undelivered wake"
[ "$(grep -cF "blocked [key=pending-reply-$escalated_corr]" "$PARENT/state/ios.status")" -eq 1 ] \
  || fail "undelivered wake escalation was not published exactly once"
set +e
handoff_env "$ROOT/bin/fm-backlog-handoff.sh" --resume-pending > "$TMP_ROOT/wake-escalated-resume.out" 2>&1
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  printf 'resume output:\n%s\n' "$(cat "$TMP_ROOT/wake-escalated-resume.out")" >&2
  fail "resume refused to retry the escalated undelivered wake (outbox deadlock)"
fi
assert_absent "$PARENT/data/handoff/ios.outbox.md" "escalated wake retry recreated a released outbox"
assert_absent "$PARENT/state/.backlog-handoff-ios.wake-pending" "escalated wake retry left wake state behind"
[ "$(grep -cF fm-remote-secondmate-control.sh "$WAKE_LOG")" -eq $((wakes_before + 3)) ] \
  || fail "escalated wake retry did not resend the wake exactly once after the two lost attempts"
[ -n "$(grep '^delivered_epoch=' "$escalated_rec" | cut -d= -f2-)" ] \
  || fail "successful wake retry did not confirm delivery on the same correlation"
[ "$(grep '^phase=' "$escalated_rec" | cut -d= -f2-)" = awaiting_report ] \
  || fail "delivered wake retry did not return the correlation to awaiting its report"
[ "$(grep -cF "blocked [key=pending-reply-$escalated_corr]" "$PARENT/state/ios.status")" -eq 1 ] \
  || fail "wake retry duplicated the published escalation"
write_backlog '- [ ] after-escalated - next handoff flows once the escalated wake is retried (repo: alpha)'
handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios after-escalated >/dev/null \
  || fail "handoff after the escalated wake retry did not flow"
[ "$(grep -cF after-escalated "$REMOTE/data/backlog.md")" -eq 1 ] \
  || fail "handoff after the escalated wake retry was lost or duplicated"
assert_absent "$PARENT/data/handoff/ios.outbox.md" "handoff after the escalated wake retry left an outbox pending"
pass "an escalated undelivered receiver wake stays retryable instead of jamming the outbox"

write_backlog '- [ ] wake-permanent-a - first handoff with permanently lost wake (repo: alpha)'
wakes_before=$(grep -cF fm-remote-secondmate-control.sh "$WAKE_LOG")
FM_FAKE_REMOTE_WAKE_RC=255 handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios wake-permanent-a \
  > "$TMP_ROOT/wake-permanent-a.out" 2>&1 \
  || fail "first durably received handoff was held hostage to a permanently lost wake"
assert_absent "$PARENT/data/handoff/ios.outbox.md" "permanently lost wake retained the first durable outbox"
[ "$(grep -cF wake-permanent-a "$REMOTE/data/backlog.md")" -eq 1 ] \
  || fail "first handoff under a permanently lost wake was lost or duplicated"
permanent_marker=$(cat "$PARENT/state/.backlog-handoff-ios.wake-pending" 2>/dev/null || true)
case "$permanent_marker" in
  pending:*) permanent_corr=${permanent_marker#pending:} ;;
  *) fail "permanently lost wake was not separately tracked, got '$permanent_marker'" ;;
esac
wakes_after_first=$(grep -cF fm-remote-secondmate-control.sh "$WAKE_LOG")
[ "$wakes_after_first" -gt "$wakes_before" ] || fail "first permanently lost wake was not attempted"
set +e
FM_FAKE_REMOTE_WAKE_RC=255 handoff_env "$ROOT/bin/fm-backlog-handoff.sh" --resume-pending \
  > "$TMP_ROOT/wake-permanent-resume.out" 2>&1
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "resume claimed that the permanently lost wake was confirmed"
[ "$(cat "$PARENT/state/.backlog-handoff-ios.wake-pending")" = "pending:$permanent_corr" ] \
  || fail "failed wake resume did not preserve the original correlation"
wakes_after_resume=$(grep -cF fm-remote-secondmate-control.sh "$WAKE_LOG")
[ "$wakes_after_resume" -gt "$wakes_after_first" ] || fail "resume did not retry the separately pending wake"
write_backlog '- [ ] wake-permanent-b - second handoff despite permanently lost wake (repo: alpha)'
FM_FAKE_REMOTE_WAKE_RC=255 handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios wake-permanent-b \
  > "$TMP_ROOT/wake-permanent-b.out" 2>&1 \
  || fail "second durable handoff was blocked by the permanently lost wake"
assert_absent "$PARENT/data/handoff/ios.outbox.md" "permanently lost wake retained the second durable outbox"
[ "$(grep -cF wake-permanent-a "$REMOTE/data/backlog.md")" -eq 1 ] \
  || fail "later handoff duplicated the first durably received item"
[ "$(grep -cF wake-permanent-b "$REMOTE/data/backlog.md")" -eq 1 ] \
  || fail "later handoff was lost or duplicated behind the pending wake"
[ "$(cat "$PARENT/state/.backlog-handoff-ios.wake-pending")" = "pending:$permanent_corr" ] \
  || fail "later handoff did not retain the same pending wake correlation"
[ "$(grep -cF fm-remote-secondmate-control.sh "$WAKE_LOG")" -gt "$wakes_after_resume" ] \
  || fail "later handoff did not retry the separately pending wake"
pass "a permanently unconfirmable wake never jams later durable handoffs"

RM_FAKEBIN="$TMP_ROOT/rm-fakebin"
mkdir -p "$RM_FAKEBIN"
REAL_RM=$(command -v rm)
cat > "$RM_FAKEBIN/rm" <<'SH'
#!/usr/bin/env bash
last=${!#}
if [ "$last" = "$FM_FAIL_RM_PATH" ]; then
  exit 1
fi
exec "$FM_REAL_RM" "$@"
SH
chmod +x "$RM_FAKEBIN/rm"
write_backlog '- [ ] cleanup-retry - confirmed wake survives cleanup retry (repo: alpha)'
wakes_before=$(grep -cF fm-remote-secondmate-control.sh "$WAKE_LOG")
set +e
PATH="$RM_FAKEBIN:$PATH" FM_REAL_RM="$REAL_RM" \
  FM_FAIL_RM_PATH="$PARENT/data/handoff/ios.outbox.md" \
  handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios cleanup-retry \
  > "$TMP_ROOT/cleanup-retry.out" 2>&1
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "remote handoff ignored local outbox cleanup failure"
assert_present "$PARENT/data/handoff/ios.outbox.md" \
  "remote cleanup failure did not preserve the outbox"
case "$(cat "$PARENT/state/.backlog-handoff-ios.wake-pending")" in
  confirmed:*) ;;
  *) fail "remote cleanup failure did not preserve confirmed wake state" ;;
esac
wakes_after=$(grep -cF fm-remote-secondmate-control.sh "$WAKE_LOG")
[ "$wakes_after" -eq $((wakes_before + 1)) ] \
  || fail "remote cleanup failure did not perform exactly one receiver wake"
write_backlog '- [ ] after-cleanup - fresh work after confirmed cleanup failure (repo: alpha)'
handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios after-cleanup >/dev/null \
  || fail "fresh handoff did not converge an older confirmed cleanup failure"
[ "$(grep -cF fm-remote-secondmate-control.sh "$WAKE_LOG")" -eq $((wakes_after + 1)) ] \
  || fail "fresh handoff reused the older confirmed wake instead of waking its receiver"
[ "$(grep -cF cleanup-retry "$REMOTE/data/backlog.md")" -eq 1 ] \
  || fail "cleanup recovery lost or duplicated the older delivered item"
[ "$(grep -cF after-cleanup "$REMOTE/data/backlog.md")" -eq 1 ] \
  || fail "fresh handoff after cleanup recovery was lost or duplicated"
assert_absent "$PARENT/data/handoff/ios.outbox.md" \
  "fresh handoff left the recovered outbox pending"
assert_absent "$PARENT/state/.backlog-handoff-ios.wake-pending" \
  "fresh handoff left confirmed wake state behind"
pass "fresh remote work gets a new wake after confirmed cleanup recovery"

write_backlog '- [ ] confirmed-marker-stale - completed handoff ignores marker cleanup failure (repo: alpha)'
wakes_before=$(grep -cF fm-remote-secondmate-control.sh "$WAKE_LOG")
PATH="$RM_FAKEBIN:$PATH" FM_REAL_RM="$REAL_RM" \
  FM_FAIL_RM_PATH="$PARENT/state/.backlog-handoff-ios.wake-pending" \
  handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios confirmed-marker-stale \
  > "$TMP_ROOT/confirmed-marker-stale.out" 2>&1 \
  || fail "confirmed marker cleanup failure falsely failed a completed handoff"
assert_absent "$PARENT/data/handoff/ios.outbox.md" \
  "confirmed marker cleanup failure retained a completed outbox"
case "$(cat "$PARENT/state/.backlog-handoff-ios.wake-pending")" in
  confirmed:*) ;;
  *) fail "forced confirmed marker cleanup failure did not preserve confirmed state" ;;
esac
assert_contains "$(cat "$TMP_ROOT/confirmed-marker-stale.out")" \
  "stale confirmed wake marker remains at $PARENT/state/.backlog-handoff-ios.wake-pending" \
  "confirmed marker cleanup failure did not name the stale marker"
[ "$(grep -cF fm-remote-secondmate-control.sh "$WAKE_LOG")" -eq $((wakes_before + 1)) ] \
  || fail "confirmed marker cleanup failure changed the completed wake count"
[ "$(grep -cF -- '- [ ] confirmed-marker-stale -' "$REMOTE/data/backlog.md")" -eq 1 ] \
  || fail "confirmed marker cleanup failure lost or duplicated durable work"
rm -f -- "$PARENT/state/.backlog-handoff-ios.wake-pending"
pass "confirmed marker cleanup cannot fail a completed remote handoff"

CONFIRM_MV_FAKEBIN="$TMP_ROOT/confirm-mv-fakebin"
mkdir -p "$CONFIRM_MV_FAKEBIN"
REAL_MV=$(command -v mv)
cat > "$CONFIRM_MV_FAKEBIN/mv" <<'SH'
#!/usr/bin/env bash
last=${!#}
if [ "$last" = "$FM_CONFIRM_MV_PATH" ]; then
  count=$(cat "$FM_CONFIRM_MV_COUNT" 2>/dev/null || echo 0)
  count=$((count + 1))
  printf '%s\n' "$count" > "$FM_CONFIRM_MV_COUNT"
  [ "$count" -ne 2 ] || exit 1
fi
exec "$FM_REAL_MV" "$@"
SH
chmod +x "$CONFIRM_MV_FAKEBIN/mv"
write_backlog '- [ ] delivered-pending-old - wake confirms before state promotion fails (repo: alpha)'
wakes_before=$(grep -cF fm-remote-secondmate-control.sh "$WAKE_LOG")
PATH="$CONFIRM_MV_FAKEBIN:$PATH" FM_REAL_MV="$REAL_MV" \
  FM_CONFIRM_MV_PATH="$PARENT/state/.backlog-handoff-ios.wake-pending" \
  FM_CONFIRM_MV_COUNT="$TMP_ROOT/confirm-mv.count" \
  handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios delivered-pending-old \
  > "$TMP_ROOT/delivered-pending-old.out" 2>&1 \
  || fail "confirmed wake state promotion failure failed durable work"
delivered_pending_marker=$(cat "$PARENT/state/.backlog-handoff-ios.wake-pending" 2>/dev/null || true)
case "$delivered_pending_marker" in
  pending:*) delivered_pending_corr=${delivered_pending_marker#pending:} ;;
  *) fail "confirmed wake state promotion failure did not leave pending correlation state" ;;
esac
delivered_pending_rec="$PARENT/state/pending-replies/$delivered_pending_corr"
[ -n "$(grep '^delivered_epoch=' "$delivered_pending_rec" | cut -d= -f2-)" ] \
  || fail "pending marker fixture did not retain confirmed delivery evidence"
write_backlog '- [ ] delivered-pending-new - new work after delivered pending marker (repo: alpha)'
handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios delivered-pending-new >/dev/null \
  || fail "delivered pending marker blocked the next handoff"
[ "$(grep -cF fm-remote-secondmate-control.sh "$WAKE_LOG")" -eq $((wakes_before + 2)) ] \
  || fail "delivered pending marker suppressed the new handoff wake"
[ "$(grep -cF -- '- [ ] delivered-pending-old -' "$REMOTE/data/backlog.md")" -eq 1 ] \
  || fail "state promotion failure lost or duplicated the older item"
[ "$(grep -cF -- '- [ ] delivered-pending-new -' "$REMOTE/data/backlog.md")" -eq 1 ] \
  || fail "handoff after delivered pending state was lost or duplicated"
assert_present "$delivered_pending_rec" \
  "clearing delivered pending state discarded its pending-reply record"
[ -n "$(grep '^delivered_epoch=' "$delivered_pending_rec" | cut -d= -f2-)" ] \
  || fail "clearing delivered pending state reset confirmed delivery"
assert_absent "$PARENT/state/.backlog-handoff-ios.wake-pending" \
  "new handoff left delivered pending state behind"
pass "delivered pending state cannot suppress a new handoff wake"

MV_FAKEBIN="$TMP_ROOT/mv-fakebin"
mkdir -p "$MV_FAKEBIN"
REAL_MV=$(command -v mv)
cat > "$MV_FAKEBIN/mv" <<'SH'
#!/usr/bin/env bash
last=${!#}
if [ "$last" = "$FM_FAIL_MV_PATH" ]; then
  exit 1
fi
exec "$FM_REAL_MV" "$@"
SH
chmod +x "$MV_FAKEBIN/mv"
write_backlog '- [ ] wake-state-drop - durable work survives lost wake state (repo: alpha)'
pending_records_before=$(find "$PARENT/state/pending-replies" -maxdepth 1 -type f | wc -l | tr -d ' ')
wakes_before=$(grep -cF fm-remote-secondmate-control.sh "$WAKE_LOG")
PATH="$MV_FAKEBIN:$PATH" FM_REAL_MV="$REAL_MV" \
  FM_FAIL_MV_PATH="$PARENT/state/.backlog-handoff-ios.wake-pending" \
  handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios wake-state-drop \
  > "$TMP_ROOT/wake-state-drop.out" 2>&1 \
  || fail "wake-state write failure held the durable outbox hostage"
assert_contains "$(cat "$TMP_ROOT/wake-state-drop.out")" 'receiver wake state: DROPPED' \
  "wake-state write failure did not report an honest dropped state"
assert_contains "$(cat "$TMP_ROOT/wake-state-drop.out")" 'best-effort receiver wake was dropped' \
  "wake-state write failure did not log the dropped wake"
assert_absent "$PARENT/data/handoff/ios.outbox.md" \
  "wake-state write failure retained the durably received outbox"
assert_absent "$PARENT/state/.backlog-handoff-ios.wake-pending" \
  "wake-state write failure left a marker claiming the wake was pending"
pending_records_after=$(find "$PARENT/state/pending-replies" -maxdepth 1 -type f | wc -l | tr -d ' ')
[ "$pending_records_after" -eq "$pending_records_before" ] \
  || fail "wake-state write failure left an unreferenced pending-reply record"
[ "$(grep -cF fm-remote-secondmate-control.sh "$WAKE_LOG")" -eq "$wakes_before" ] \
  || fail "wake-state write failure attempted an untracked wake"
handoff_env "$ROOT/bin/fm-backlog-handoff.sh" --resume-pending >/dev/null \
  || fail "resume treated the dropped wake as pending"
[ "$(grep -cF fm-remote-secondmate-control.sh "$WAKE_LOG")" -eq "$wakes_before" ] \
  || fail "resume retried a wake whose state was dropped"
write_backlog '- [ ] after-wake-state-drop - later handoff after dropped wake state (repo: alpha)'
handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios after-wake-state-drop >/dev/null \
  || fail "later handoff was blocked by dropped wake state"
[ "$(grep -cF -- '- [ ] wake-state-drop -' "$REMOTE/data/backlog.md")" -eq 1 ] \
  || fail "wake-state failure lost or duplicated its durably received item"
[ "$(grep -cF -- '- [ ] after-wake-state-drop -' "$REMOTE/data/backlog.md")" -eq 1 ] \
  || fail "later handoff after dropped wake state was lost or duplicated"
assert_absent "$PARENT/state/.backlog-handoff-ios.wake-pending" \
  "later successful handoff left stale wake state"
pass "unrecordable best-effort wake state drops without blocking later handoffs"

stale_wake_marker="$PARENT/state/.backlog-handoff-ios.wake-pending"
printf 'invalid wake state\n' > "$stale_wake_marker"
PATH="$RM_FAKEBIN:$PATH" FM_REAL_RM="$REAL_RM" FM_FAIL_RM_PATH="$stale_wake_marker" \
  handoff_env "$ROOT/bin/fm-backlog-handoff.sh" --resume-pending \
  > "$TMP_ROOT/stale-wake-resume.out" 2>&1 \
  || fail "resume was blocked by an undeletable invalid wake marker"
assert_present "$stale_wake_marker" "invalid wake marker did not survive the forced removal failure"
assert_contains "$(cat "$TMP_ROOT/stale-wake-resume.out")" 'receiver wake state: DROPPED' \
  "resume did not report the invalid wake marker as dropped"
assert_contains "$(cat "$TMP_ROOT/stale-wake-resume.out")" "stale wake marker remains at $stale_wake_marker" \
  "resume did not name the surviving stale wake marker"
write_backlog '- [ ] after-stale-wake - later handoff ignores stale wake state (repo: alpha)'
PATH="$RM_FAKEBIN:$PATH" FM_REAL_RM="$REAL_RM" FM_FAIL_RM_PATH="$stale_wake_marker" \
  handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios after-stale-wake \
  > "$TMP_ROOT/after-stale-wake.out" 2>&1 \
  || fail "later handoff was blocked by an undeletable invalid wake marker"
assert_absent "$PARENT/data/handoff/ios.outbox.md" \
  "stale wake marker retained the later handoff outbox"
[ "$(grep -cF -- '- [ ] after-stale-wake -' "$REMOTE/data/backlog.md")" -eq 1 ] \
  || fail "handoff past a stale wake marker was lost or duplicated"
assert_contains "$(cat "$TMP_ROOT/after-stale-wake.out")" 'receiver wake state: DROPPED' \
  "later handoff did not report the stale wake as dropped"
assert_contains "$(cat "$TMP_ROOT/after-stale-wake.out")" "stale wake marker remains at $stale_wake_marker" \
  "later handoff did not name the surviving stale wake marker"
assert_present "$stale_wake_marker" "later handoff concealed the forced stale-marker removal failure"
rm -f -- "$stale_wake_marker"
pass "undeletable invalid wake state cannot block remote handoffs"

# A parent whose local config/tasks-axi-backend selects fleet-tasks keeps its
# rows in the Fleet Tasks store, here tests/assets/fleet-tasks-stub.py on a loopback
# port. Its handoff reads the rows through the read seam, stages them in the
# outbox, and converts each store row in place into its held forwarding row;
# the receiver stays markdown and data/backlog.md is never touched. The way
# back closes the store row from the mate's report. The real tasks-axi fork is
# needed; an upstream build without `update --meta` skips these cases.
if tasks-axi update --help 2>&1 | grep -q -- '--meta' && command -v python3 >/dev/null 2>&1 \
  && command -v jq >/dev/null 2>&1; then
  STORE_DIR="$TMP_ROOT/store"
  mkdir -p "$STORE_DIR" "$PARENT/config"
  store_row() {  # <id> <lane> <kind> [extra-json]
    jq -cn --arg id "$1" --arg lane "$2" --arg kind "$3" --argjson extra "${4:-{\}}" \
      '{id: $id, legacy_id: null, title: "Row \($id)", body: "First line.\nSecond line.",
        lane: $lane, kind: $kind, repo: "alpha", domain: "fleet", priority: "p1", owner: "fleet",
        options_json: null, created_by: "operator", created_at: "2026-12-10T12:00:00.000Z",
        updated_at: "2026-12-10T12:00:00.000Z", wake_at: null, due_at: null, asked_person: null,
        batch_tag: null, claim: null} + $extra'
  }
  store_field() {  # <id> <jq-filter>
    jq -c --arg id "$1" ".tasks[] | select(.id == \$id) | $2" "$STORE_DIR/tasks.json"
  }
  store_posts() {  # <log-line-offset>: the writes logged after it
    tail -n +"$(($1 + 1))" "$STORE_DIR/requests.log" | jq -c 'select(.method == "POST")'
  }
  printf '{"tasks": [%s, %s, %s, %s, %s, %s, %s]}\n' \
    "$(store_row ft-a ready ship '{"body":"Ship it.\n\njade-request: j-7\nDue: 2026-12-20\nBatch: wk51\n\nOwner: fleet","due_at":"2026-12-20","batch_tag":"wk51","asked_person":"sapna"}')" \
    "$(store_row ft-b parked task '{"options_json":{"note":"handed off to secondmate ios, closes when it reports the outcome","hold_kind":"external"}}')" \
    "$(store_row ft-cap captain captain '{"owner":"arjun","options_json":{"ask":"Which?"}}')" \
    "$(store_row ft-idea ready idea)" \
    "$(store_row ft-other parked task '{"options_json":{"note":"handed off to secondmate design, closes when it reports the outcome","hold_kind":"external"}}')" \
    "$(store_row ft-p ready task)" "$(store_row ft-q ready task '{"blocked_by":["ft-p"]}')" \
    > "$STORE_DIR/tasks.json"
  : > "$STORE_DIR/requests.log"
  python3 -I "$ROOT/tests/assets/fleet-tasks-stub.py" "$STORE_DIR/tasks.json" "$STORE_DIR/port" "$STORE_DIR/requests.log" &
  STORE_STUB_PID=$!
  stub_wait=0
  while [ ! -s "$STORE_DIR/port" ]; do
    stub_wait=$((stub_wait + 1))
    [ "$stub_wait" -le 200 ] || fail "the Fleet Tasks stub did not start"
    sleep 0.05
  done
  store_env() {
    FLEET_TASKS_TOKEN=test-operator-token TASKS_AXI_FLEET_TASKS_URL="http://127.0.0.1:$(cat "$STORE_DIR/port")" "$@"
  }
  # The store snapshot a markdown reader of this home sees.
  store_snapshot() {
    # shellcheck disable=SC2016  # Expansion is deliberately deferred to the child shell.
    store_env bash -c '. "$1/bin/fm-tasks-axi-lib.sh" && . "$1/bin/fm-backlog-transition-lib.sh" \
      && . "$1/bin/fm-backlog-read-lib.sh" && fm_backlog_read_file "$2/data" "$3"' _ "$ROOT" "$PARENT" "$STORE_DIR"
  }
  printf 'fleet-tasks\n' > "$PARENT/config/tasks-axi-backend"
  write_backlog '- [ ] md-frozen - the frozen file is never read (repo: alpha)'
  frozen_sum=$(cksum < "$PARENT/data/backlog.md")

  # ft-p alone would strand its dependent ft-q, so the move refuses before
  # any hold.
  for refused in ft-cap ft-idea ft-other ft-p; do
    before=$(wc -l < "$STORE_DIR/requests.log")
    set +e
    store_env handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios "$refused" > "$TMP_ROOT/store-refused.out" 2>&1
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "a store handoff of $refused was not refused"
    assert_grep 'Fleet Tasks store' "$TMP_ROOT/store-refused.out" "$refused was refused for another reason: $(cat "$TMP_ROOT/store-refused.out")"
    [ -z "$(store_posts "$before")" ] || fail "the refused handoff of $refused wrote to the store: $(store_posts "$before")"
    # A refused move may leave the empty outbox scaffold, as a markdown one does.
    [ ! -e "$PARENT/data/handoff/ios.outbox.md" ] \
      || assert_no_regex '^- \[' "$PARENT/data/handoff/ios.outbox.md" "the refused handoff of $refused staged a row"
  done
  pass "a store handoff refuses a captain call, an idea, a row another handoff holds and a split dependency before any write"

  # The transfer fails, so the row stays staged in the outbox; the store row
  # is already the held forwarding row, with its work's columns cleared.
  set +e
  FM_FAKE_SSH_MODE=unreachable store_env handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios ft-a \
    > "$TMP_ROOT/store-staged.out" 2>&1
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a store handoff claimed delivery over an unreachable route"
  assert_grep 'outbox preserved' "$TMP_ROOT/store-staged.out" "the store handoff failed before staging: $(cat "$TMP_ROOT/store-staged.out")"
  assert_grep 'Ship it.' "$PARENT/data/handoff/ios.outbox.md" "the outbox lacks the store row's body"
  # Due and Batch moved on body lines, so their columns clear; Asked has no
  # line to carry it, so its column stays.
  [ "$(store_field ft-a '[.lane, .options_json.hold_kind, .title, .due_at, .batch_tag, .asked_person]')" \
    = '["parked","external","Handed off to secondmate ios: Row ft-a",null,null,"sapna"]' ] \
    || fail "the store row is not the held forwarding row: $(store_field ft-a .)"
  [ "$(store_field ft-a .body)" = '"Handed off to: ios\njade-request: j-7\n\nOwner: fleet\n"' ] \
    || [ "$(store_field ft-a .body)" = '"Handed off to: ios\njade-request: j-7\n\nOwner: fleet"' ] \
    || fail "the forwarding row's body is not the forwarding body: $(store_field ft-a .body)"
  snap=$(store_snapshot) || fail "the store could not be read back"
  assert_forwarding_row "$snap" ft-a ios "the store's forwarding row does not read as one"
  assert_no_regex '^- \[ \] ft-a .*hold' "$PARENT/data/handoff/ios.outbox.md" "the staged copy kept a hold"
  set +e
  store_env env FM_HOME="$PARENT" "$ROOT/bin/fm-tasks-axi.sh" unhold ft-a > "$TMP_ROOT/store-unhold.out" 2>&1
  rc=$?
  set -e
  if [ "$rc" -eq 0 ] || ! grep -q 'forwarding row' "$TMP_ROOT/store-unhold.out"; then
    fail "the wrapper lifted a store forwarding row: $rc $(cat "$TMP_ROOT/store-unhold.out")"
  fi
  [ "$(store_field ft-a .lane)" = '"parked"' ] || fail "the refused unhold moved the forwarding row"
  [ "$(cksum < "$PARENT/data/backlog.md")" = "$frozen_sum" ] || fail "the store handoff changed data/backlog.md"
  pass "a store handoff stages the row and holds its store row as the forwarding row before delivery"

  # A copy staged by a run interrupted after its store row was held for the
  # handoff but before it was converted.
  # Its copy was taken after that hold, so it carries it.
  tasks-axi add ft-b "Row ft-b" --repo alpha --kind task --body $'First line.\nSecond line.' \
    --file "$PARENT/data/handoff/ios.outbox.md" --backend markdown >/dev/null || fail "could not stage ft-b in the outbox"
  tasks-axi hold ft-b --kind external --reason 'handed off to secondmate ios, closes when it reports the outcome' \
    --file "$PARENT/data/handoff/ios.outbox.md" --backend markdown >/dev/null || fail "could not hold ft-b in the outbox"
  [ "$(store_field ft-b .title)" = '"Row ft-b"' ] || fail "the fixture's ft-b is already converted"
  store_env handoff_env "$ROOT/bin/fm-backlog-handoff.sh" --resume-pending > "$TMP_ROOT/store-resume.out" 2>&1 \
    || fail "--resume-pending from the store failed: $(cat "$TMP_ROOT/store-resume.out")"
  assert_absent "$PARENT/data/handoff/ios.outbox.md" "--resume-pending did not deliver the store outbox"
  assert_grep 'Ship it.' "$REMOTE/data/backlog.md" "the remote mate did not receive ft-a's work"
  assert_grep '- [ ] ft-b - Row ft-b' "$REMOTE/data/backlog.md" "the remote mate did not receive ft-b"
  assert_no_regex '^- \[ \] ft-b .*hold' "$REMOTE/data/backlog.md" "the remote mate received ft-b still held for the handoff"
  [ "$(store_field ft-b '[.lane, .options_json.hold_kind, .title]')" = '["parked","external","Handed off to secondmate ios: Row ft-b"]' ] \
    || fail "--resume-pending did not convert the staged row's store row: $(store_field ft-b .)"
  before=$(wc -l < "$STORE_DIR/requests.log")
  out=$(store_env handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios ft-a 2>&1) || fail "a store rerun failed: $out"
  assert_contains "$out" 'already handed off to ios (forwarding row present)' "a store rerun did not find the forwarding row"
  [ -z "$(store_posts "$before")" ] || fail "a store rerun wrote to the store: $(store_posts "$before")"
  [ "$(cksum < "$PARENT/data/backlog.md")" = "$frozen_sum" ] || fail "the store resume changed data/backlog.md"
  pass "--resume-pending finishes a staged row's held store row before delivery, and a rerun converges"

  # The way back: the mate's reports close both forwarding rows in the store.
  printf 'done [key=ft-a] [at=1794600200]: handoff ft-a done pr=https://github.com/o/alpha/pull/7\n' >> "$PARENT/state/ios.status"
  printf 'done [key=ft-b] [at=1794600300]: handoff ft-b removed: the API is gone\n' >> "$PARENT/state/ios.status"
  store_env env FM_HOME="$PARENT" FM_STATE_OVERRIDE="$PARENT/state" FM_DATA_OVERRIDE="$PARENT/data" \
    FM_CONFIG_OVERRIDE="$PARENT/config" "$ROOT/bin/fm-inbox.sh" close-handed-off > "$TMP_ROOT/store-close.out" 2>&1 \
    || fail "close-handed-off against the store failed: $(cat "$TMP_ROOT/store-close.out")"
  [ "$(store_field ft-a '[.lane, .proof_json.pr_url]')" = '["done","https://github.com/o/alpha/pull/7"]' ] \
    || fail "the done report did not close ft-a's store row with its PR: $(store_field ft-a .)"
  if [ "$(store_field ft-b '.lane')" != '"done"' ] || ! store_field ft-b .title | grep -qF 'Failed at secondmate ios: ' \
    || ! store_field ft-b .body | grep -qF 'Handoff failed: the API is gone'; then
    fail "the removed report did not close ft-b's store row as failed: $(store_field ft-b .)"
  fi
  [ ! -e "$PARENT/state/inbox/.handed-off/ft-a" ] && [ ! -e "$PARENT/state/inbox/.handed-off/ft-b" ] \
    || fail "the closed forwarding rows are still watched"
  [ "$(cksum < "$PARENT/data/backlog.md")" = "$frozen_sum" ] || fail "the way back changed data/backlog.md"
  pass "close-handed-off closes a store forwarding row from the mate's done or removed report"

  # A run interrupted after it held ft-h left the row's own copy, with its
  # vendor hold, in the stage; the rerun moves that copy, not the held one.
  # An outbox row the store never had (staged before the flip) is delivered
  # with a warning rather than blocking the batch.
  jq --argjson row "$(store_row ft-h parked task '{"options_json":{"note":"handed off to secondmate ios, closes when it reports the outcome","hold_kind":"external"}}')" \
    '.tasks += [$row]' "$STORE_DIR/tasks.json" > "$STORE_DIR/tasks.next" && mv "$STORE_DIR/tasks.next" "$STORE_DIR/tasks.json"
  printf '## In flight\n\n## Queued\n- [ ] ft-h - Row ft-h (repo: alpha) (kind: task) (hold: waiting on vendor) (hold-kind: external)\n  First line.\n\n## Done\n' \
    > "$PARENT/state/.backlog-handoff-ios.stage.md"
  out=$(store_env handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios ft-h 2>&1) || fail "the rerun of an interrupted store handoff failed: $out"
  assert_grep '- [ ] ft-h - Row ft-h (repo: alpha) (kind: task) (hold: waiting on vendor) (hold-kind: external)' \
    "$REMOTE/data/backlog.md" "the rerun lost the row's own hold: $(grep -F ft-h "$REMOTE/data/backlog.md")"
  assert_absent "$PARENT/state/.backlog-handoff-ios.stage.md" "the stage outlived the move"
  [ "$(store_field ft-h .title)" = '"Handed off to secondmate ios: Row ft-h"' ] || fail "the rerun did not convert ft-h: $(store_field ft-h .)"
  printf '## In flight\n\n## Queued\n- [ ] md-only - staged before the flip (repo: alpha)\n\n## Done\n' > "$PARENT/data/handoff/ios.outbox.md"
  out=$(store_env handoff_env "$ROOT/bin/fm-backlog-handoff.sh" --resume-pending 2>&1) || fail "an outbox row the store lacks blocked delivery: $out"
  assert_contains "$out" 'md-only is not in the Fleet Tasks store' "the missing store row was not named"
  assert_grep '- [ ] md-only - staged before the flip' "$REMOTE/data/backlog.md" "the outbox row the store lacks was not delivered"
  [ "$(cksum < "$PARENT/data/backlog.md")" = "$frozen_sum" ] || fail "the reruns changed data/backlog.md"
  pass "a store rerun moves the staged pre-hold copy, and an outbox row the store lacks still delivers"

  # A remote mate on code from before homes knows no --backend: its receive
  # script prints its usage and exits 2, which reads as a markdown mate, so a
  # store sender stages and delivers the row as before and keeps that answer.
  mv "$REMOTE_ROOT/bin/fm-backlog-receive.sh" "$REMOTE_ROOT/bin/fm-backlog-receive.current"
  cat > "$REMOTE_ROOT/bin/fm-backlog-receive.sh" <<'OLD'
#!/usr/bin/env bash
# Receive one delivered remote-secondmate outbox into this home's backlog.
# A stand-in for that script before homes: any call but delivery's four
# arguments prints this usage and exits 2.
[ "$#" -eq 4 ] || { sed -n '2,4p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
exec "$(dirname "$0")/fm-backlog-receive.current" "$@"
OLD
  chmod +x "$REMOTE_ROOT/bin/fm-backlog-receive.sh"
  jq --argjson o "$(store_row ft-o ready task)" '.tasks += [$o]' "$STORE_DIR/tasks.json" > "$STORE_DIR/tasks.next" \
    && mv "$STORE_DIR/tasks.next" "$STORE_DIR/tasks.json"
  rm -f "$PARENT/state/.backlog-handoff-ios.receiver"
  out=$(store_env handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios ft-o 2>&1) \
    || fail "a store handoff to a mate on code from before homes failed: $out"
  mv -f "$REMOTE_ROOT/bin/fm-backlog-receive.current" "$REMOTE_ROOT/bin/fm-backlog-receive.sh"
  assert_grep '- [ ] ft-o - Row ft-o' "$REMOTE/data/backlog.md" "the row did not reach the older mate's backlog: $out"
  [ "$(store_field ft-o .title)" = '"Handed off to secondmate ios: Row ft-o"' ] \
    || fail "the store row is not the forwarding row: $(store_field ft-o .)"
  [ "$(sed -n 1p "$PARENT/state/.backlog-handoff-ios.receiver" 2>/dev/null)" = 'markdown ios' ] \
    || fail "the older mate's answer was not kept as markdown: $(cat "$PARENT/state/.backlog-handoff-ios.receiver" 2>&1)"
  [ "$(sed -n 2p "$PARENT/state/.backlog-handoff-ios.receiver" 2>/dev/null)" = "route: remote-mac $REMOTE" ] \
    || fail "the older mate's answer was not kept with its route: $(cat "$PARENT/state/.backlog-handoff-ios.receiver" 2>&1)"
  pass "a remote mate on code from before homes reads as a markdown mate, and its rows deliver as before"

  # A remote mate that keeps its backlog in the same store, as it answers
  # (bin/fm-backlog-receive.sh --backend), takes a row as one edit of the
  # row's home: no outbox and no forwarding row; it records the row as handed
  # in through bin/fm-on.sh and is woken. While it is unreachable, its last
  # answer still routes the edit, and --resume-pending finishes its record.
  # Its report then clears the watch without a write to its row. Needs the
  # fork's home scope.
  if tasks-axi list --help 2>&1 | grep -q TASKS_AXI_FLEET_TASKS_HOME; then
    jq --argjson s "$(store_row ft-s ready task)" --argjson u "$(store_row ft-u ready task)" \
      '.tasks += [$s, $u]' "$STORE_DIR/tasks.json" > "$STORE_DIR/tasks.next" && mv "$STORE_DIR/tasks.next" "$STORE_DIR/tasks.json"
    printf 'fleet-tasks\n' > "$REMOTE/config/tasks-axi-backend"
    wakes=$(wc -l < "$WAKE_LOG")
    before=$(wc -l < "$STORE_DIR/requests.log")
    out=$(FM_FAKE_SSH_MODE=store-mate store_env handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios ft-s 2>&1) \
      || fail "the store handoff to a store mate failed: $out"
    assert_contains "$out" 'handed off 1 row(s) to secondmate ios in the Fleet Tasks store: ft-s' "the store edit was not reported: $out"
    [ "$(store_field ft-s '[.lane, .home, .title]')" = '["ready","ios","Row ft-s"]' ] \
      || fail "ft-s did not become the remote mate's row, unchanged: $(store_field ft-s .)"
    [ "$(store_posts "$before" | jq -c '[.path, (.body | fromjson)]')" = '["/api/tasks/ft-s/edit",{"home":"ios"}]' ] \
      || fail "the store edit wrote more than the row's home: $(store_posts "$before")"
    [ -f "$REMOTE/state/inbox/.handed-in/ft-s" ] || fail "the remote mate did not record ft-s as handed in"
    [ "$(sed -n 3p "$PARENT/state/inbox/.handed-off/ft-s" 2>/dev/null)" = handed-in ] \
      || fail "the parent did not record ft-s as handed in to its mate"
    [ "$(wc -l < "$WAKE_LOG")" -gt "$wakes" ] || fail "the remote store mate was not woken"
    [ ! -e "$PARENT/data/handoff/ios.outbox.md" ] \
      || assert_no_regex '^- \[' "$PARENT/data/handoff/ios.outbox.md" "the store edit staged an outbox row"
    assert_no_regex 'ft-s' "$REMOTE/data/backlog.md" "the store edit wrote a markdown copy into the remote mate's backlog"

    wakes=$(wc -l < "$WAKE_LOG")
    out=$(FM_FAKE_SSH_MODE=unreachable store_env handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios ft-u 2>&1) \
      || fail "an unreachable store mate blocked its store edit: $out"
    assert_contains "$out" 'is unreachable; handing off by its last answer (fleet-tasks ios)' "the last answer was not named: $out"
    [ "$(store_field ft-u .home)" = '"ios"' ] || fail "ft-u was not handed off while its mate was unreachable: $(store_field ft-u .)"
    [ "$(sed -n 3p "$PARENT/state/inbox/.handed-off/ft-u" 2>/dev/null)" != handed-in ] \
      || fail "ft-u was recorded as handed in while its mate was unreachable"
    out=$(FM_FAKE_SSH_MODE=store-mate store_env handoff_env "$ROOT/bin/fm-backlog-handoff.sh" --resume-pending 2>&1) \
      || fail "--resume-pending for a store mate failed: $out"
    [ -f "$REMOTE/state/inbox/.handed-in/ft-u" ] || fail "--resume-pending did not record ft-u in the remote mate"
    [ "$(sed -n 3p "$PARENT/state/inbox/.handed-off/ft-u" 2>/dev/null)" = handed-in ] \
      || fail "--resume-pending did not mark ft-u as handed in"
    [ "$(wc -l < "$WAKE_LOG")" -gt "$wakes" ] || fail "the unreachable store mate's wake was lost"
    assert_absent "$PARENT/state/.backlog-handoff-ios.wake-pending" "the store mate's wake stayed pending"

    # A legacy outbox to the store mate carries no wake it can deliver, since
    # that mate refuses outboxes: --resume-pending still wakes it for the rows
    # a store edit handed it.
    jq --argjson w "$(store_row ft-w ready task)" '.tasks += [$w]' "$STORE_DIR/tasks.json" > "$STORE_DIR/tasks.next" \
      && mv "$STORE_DIR/tasks.next" "$STORE_DIR/tasks.json"
    FM_FAKE_SSH_MODE=unreachable FM_FAKE_REMOTE_WAKE_RC=255 store_env handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios ft-w > "$TMP_ROOT/store-wake.out" 2>&1 \
      || fail "an unreachable store mate blocked its store edit: $(cat "$TMP_ROOT/store-wake.out")"
    [ -f "$PARENT/state/.backlog-handoff-ios.wake-pending" ] || fail "the unreachable store mate's wake was not kept pending: $(cat "$TMP_ROOT/store-wake.out")"
    mkdir -p "$PARENT/data/handoff"
    tasks-axi add legacy-o "A legacy outbox row" --repo alpha --kind task \
      --file "$PARENT/data/handoff/ios.outbox.md" --backend markdown >/dev/null || fail "could not stage the legacy outbox row"
    wakes=$(wc -l < "$WAKE_LOG")
    FM_FAKE_SSH_MODE=store-mate store_env handoff_env "$ROOT/bin/fm-backlog-handoff.sh" --resume-pending > "$TMP_ROOT/store-wake.out" 2>&1 || true
    [ "$(wc -l < "$WAKE_LOG")" -gt "$wakes" ] || fail "a legacy outbox held back the store mate's wake: $(cat "$TMP_ROOT/store-wake.out")"
    assert_absent "$PARENT/state/.backlog-handoff-ios.wake-pending" "the store mate's wake stayed pending beside a legacy outbox"
    rm -f "$PARENT/data/handoff/ios.outbox.md"

    # The cached answer belongs to the route it came over: the same id on
    # another route, unreachable, is not routed by it, and nothing is written.
    jq --argjson v "$(store_row ft-v ready task)" '.tasks += [$v]' "$STORE_DIR/tasks.json" > "$STORE_DIR/tasks.next" \
      && mv "$STORE_DIR/tasks.next" "$STORE_DIR/tasks.json"
    cp "$PARENT/data/secondmates.md" "$TMP_ROOT/secondmates.saved"
    awk -v home="$REMOTE" '{ sub("home: " home ";", "home: " home "-again;"); print }' "$TMP_ROOT/secondmates.saved" > "$PARENT/data/secondmates.md"
    grep -q -- "home: $REMOTE-again;" "$PARENT/data/secondmates.md" || fail "the fixture could not move the route"
    before=$(wc -l < "$STORE_DIR/requests.log")
    out=$(FM_FAKE_SSH_MODE=unreachable store_env handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios ft-v 2>&1) \
      && fail "a cached answer from another route routed a handoff: $out"
    cp "$TMP_ROOT/secondmates.saved" "$PARENT/data/secondmates.md"
    assert_contains "$out" 'could not ask remote secondmate ios which backlog it keeps (exit 255)' "the stale route was refused for another reason: $out"
    [ -z "$(store_posts "$before")" ] || fail "a handoff by another route's answer wrote to the store: $(store_posts "$before")"
    [ "$(store_field ft-v .home)" = null ] || fail "ft-v moved by another route's answer: $(store_field ft-v .)"

    printf 'done [key=ft-s] [at=1794600400]: handoff ft-s done pr=https://github.com/o/alpha/pull/8\n' >> "$PARENT/state/ios.status"
    before=$(wc -l < "$STORE_DIR/requests.log")
    store_env env FM_HOME="$PARENT" FM_STATE_OVERRIDE="$PARENT/state" FM_DATA_OVERRIDE="$PARENT/data" \
      FM_CONFIG_OVERRIDE="$PARENT/config" "$ROOT/bin/fm-inbox.sh" close-handed-off > "$TMP_ROOT/store-mate-close.out" 2>&1 \
      || fail "close-handed-off for a store mate's row failed: $(cat "$TMP_ROOT/store-mate-close.out")"
    assert_absent "$PARENT/state/inbox/.handed-off/ft-s" "the reported row is still watched"
    [ -z "$(store_posts "$before")" ] || fail "the parent wrote to its mate's row: $(store_posts "$before")"
    [ "$(cksum < "$PARENT/data/backlog.md")" = "$frozen_sum" ] || fail "the store-mate handoff changed data/backlog.md"
    rm -f "$REMOTE/config/tasks-axi-backend" "$PARENT/state/.backlog-handoff-ios.receiver"
    pass "a store mate takes a row as one edit of its home, offline too, is woken beside a legacy outbox, is not routed by another route's answer, and its report clears the watch"
  else
    echo "skip: this tasks-axi has no home scope; the store-mate cases need the fork build"
  fi

  kill "$STORE_STUB_PID" 2>/dev/null || true
  STORE_STUB_PID=
  rm -f "$PARENT/config/tasks-axi-backend"
else
  echo "skip: this tasks-axi has no update --meta; the Fleet Tasks sender cases need the fork build"
fi

write_backlog '- [ ] route-race - remains dispatchable through retirement (repo: alpha)'
registry_lock="$PARENT/state/.secondmate-registry.lock"
handoff_lock="$PARENT/state/.backlog-handoff-ios.lock"
FM_HOME="$PARENT" /bin/bash -c '
  . "$1"
  fm_lock_acquire_wait "$2"
  fm_lock_acquire_wait "$3"
  touch "$4"
  while [ ! -f "$5" ]; do sleep 0.02; done
  tmp="$6.tmp.$$"
  grep -vE "^- ios( |$)" "$6" > "$tmp" || true
  mv -f -- "$tmp" "$6"
  fm_lock_release "$3"
  fm_lock_release "$2"
' _ "$ROOT/bin/fm-wake-lib.sh" "$registry_lock" "$handoff_lock" \
  "$TMP_ROOT/route.entered" "$TMP_ROOT/route.release" "$PARENT/data/secondmates.md" &
route_holder_pid=$!
route_wait=0
while [ ! -f "$TMP_ROOT/route.entered" ]; do
  kill -0 "$route_holder_pid" 2>/dev/null || fail "route lock holder exited before acquiring lifecycle locks"
  route_wait=$((route_wait + 1))
  [ "$route_wait" -le 250 ] || fail "route lock holder never acquired lifecycle locks"
  sleep 0.02
done
handoff_env "$ROOT/bin/fm-backlog-handoff.sh" ios route-race \
  > "$TMP_ROOT/route-race.out" 2>&1 &
route_handoff_pid=$!
sleep 0.2
kill -0 "$route_handoff_pid" 2>/dev/null || fail "handoff bypassed the lifecycle lock boundary"
touch "$TMP_ROOT/route.release"
wait "$route_holder_pid" || fail "route lock holder failed to retire the route"
if wait "$route_handoff_pid"; then
  fail "handoff accepted a route removed at its lifecycle boundary"
fi
assert_grep 'route-race' "$PARENT/data/backlog.md" "route retirement stranded queued work outside the primary backlog"
assert_absent "$PARENT/data/handoff/ios.outbox.md" "route retirement left an orphaned handoff outbox"
pass "route classification serializes with retirement before staging"

# With no handoff directory or remote route, bootstrap neither invokes SSH nor
# emits a remote handoff line.
FRESH="$TMP_ROOT/fresh"
mkdir -p "$FRESH/data" "$FRESH/state"
: > "$SSH_COUNT"
fresh_out=$(FM_HOME="$FRESH" FM_ROOT_OVERRIDE="$ROOT" FM_BACKEND=tmux \
  FM_BOOTSTRAP_DETECT_ONLY=1 "$ROOT/bin/fm-bootstrap.sh" 2>&1)
assert_not_contains "$fresh_out" 'SECONDMATE_HANDOFF:' "unconfigured bootstrap emitted a remote handoff diagnostic"
[ ! -s "$SSH_COUNT" ] || fail "unconfigured bootstrap touched SSH"
pass "unconfigured bootstrap has no remote handoff behavior"

# A .tasks.toml for another backend in the receiver's working directory must
# not redirect the receipt, which names explicit markdown files.
RECV_HOME="$TMP_ROOT/decoy-receive-home"
RECV_DECOY="$TMP_ROOT/decoy-receive-cwd"
mkdir -p "$RECV_HOME/bin" "$RECV_HOME/data" "$RECV_HOME/state/handoff" "$RECV_DECOY"
printf 'fixture\n' > "$RECV_HOME/AGENTS.md"
printf 'ios\n' > "$RECV_HOME/.fm-secondmate-home"
printf '## Queued\n\n## Done\n' > "$RECV_HOME/data/backlog.md"
printf '## Queued\n- [ ] decoy-recv - received despite a cwd beads config (repo: alpha)\n\n## Done\n' \
  > "$RECV_HOME/state/handoff/ios.outbox.md"
recv_bytes=$(LC_ALL=C wc -c < "$RECV_HOME/state/handoff/ios.outbox.md" | tr -d ' ')
recv_hash=$(sha256_file "$RECV_HOME/state/handoff/ios.outbox.md")
printf '1\n%s\n%s\n' "$recv_bytes" "$recv_hash" > "$RECV_HOME/state/handoff/.ios.upload-generation"
printf 'backend = "beads"\n\n[beads]\ndb = "%s/missing/beads.db"\n' "$RECV_DECOY" > "$RECV_DECOY/.tasks.toml"
recv_out=$(cd "$RECV_DECOY" && FM_HOME="$RECV_HOME" "$ROOT/bin/fm-backlog-receive.sh" \
  state/handoff/ios.outbox.md "$recv_bytes" "$recv_hash" 1 2>&1) \
  || fail "receipt from a cwd with a beads .tasks.toml failed: $recv_out"
assert_contains "$recv_out" 'received: ios moved=1 already=0' "decoy-cwd receipt did not move the item"
assert_grep 'decoy-recv' "$RECV_HOME/data/backlog.md" "decoy-cwd receipt did not reach the destination backlog"
assert_absent "$RECV_HOME/state/handoff/ios.outbox.md" "decoy-cwd receipt kept the delivered outbox"
pass "a cwd .tasks.toml for another backend does not redirect a markdown receipt"

# A sender asks the receiver which backlog it keeps before any write: a seeded
# home answers `<backend> <home>` and changes nothing; a home with no usable
# marker or an unreadable backend refuses, and an outbox delivered to a
# fleet-tasks home is refused.
out=$(FM_HOME="$RECV_HOME" "$ROOT/bin/fm-backlog-receive.sh" --backend 2>&1) || fail "a markdown home did not answer: $out"
assert_equals 'markdown ios' "$out" "a markdown home answered wrong"
mkdir -p "$RECV_HOME/config"
printf 'fleet-tasks\n' > "$RECV_HOME/config/tasks-axi-backend"
out=$(FM_HOME="$RECV_HOME" "$ROOT/bin/fm-backlog-receive.sh" --backend 2>&1) || fail "a fleet-tasks home did not answer: $out"
assert_equals 'fleet-tasks ios' "$out" "a fleet-tasks home answered wrong"
printf '## Queued\n- [ ] late-recv - sent to a fleet-tasks home (repo: alpha)\n\n## Done\n' > "$RECV_HOME/state/handoff/ios.outbox.md"
recv_bytes=$(LC_ALL=C wc -c < "$RECV_HOME/state/handoff/ios.outbox.md" | tr -d ' ')
recv_hash=$(sha256_file "$RECV_HOME/state/handoff/ios.outbox.md")
backlog_sum=$(cksum < "$RECV_HOME/data/backlog.md")
out=$(FM_HOME="$RECV_HOME" "$ROOT/bin/fm-backlog-receive.sh" state/handoff/ios.outbox.md "$recv_bytes" "$recv_hash" 2 2>&1) \
  && fail "a fleet-tasks home received an outbox: $out"
assert_contains "$out" 'takes a handoff as a Fleet Tasks edit' "the outbox refusal was not named: $out"
[ "$(cksum < "$RECV_HOME/data/backlog.md")" = "$backlog_sum" ] || fail "a refused outbox changed the backlog"
printf 'nonsense\n' > "$RECV_HOME/config/tasks-axi-backend"
out=$(FM_HOME="$RECV_HOME" "$ROOT/bin/fm-backlog-receive.sh" --backend 2>&1) && fail "an unreadable backend answered: $out"
rm -f "$RECV_HOME/config/tasks-axi-backend"
printf 'main\n' > "$RECV_HOME/.fm-secondmate-home"
out=$(FM_HOME="$RECV_HOME" "$ROOT/bin/fm-backlog-receive.sh" --backend 2>&1) && fail "a marker naming main answered: $out"
rm -f "$RECV_HOME/.fm-secondmate-home"
out=$(FM_HOME="$RECV_HOME" "$ROOT/bin/fm-backlog-receive.sh" --backend 2>&1) && fail "an unseeded home answered: $out"
pass "a receiver answers which backlog it keeps, refuses an unusable one, and a fleet-tasks home refuses an outbox"

echo "ALL TESTS PASSED"

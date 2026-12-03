#!/usr/bin/env bash
# Behavior tests for the processes one armed Lavish board costs while it waits,
# and for several boards of one home answering and retiring side by side.
#
# A waiting board is its runner, the Lavish poll wrapper, the runner's output
# bound, the `lavish-axi poll` child and the wrapper's interruption filter -
# five processes in the runner's group - plus the runner's owner guard, which
# leads its own group and waits between checks without a `sleep` child. These
# tests drive the real adapter and runner against a fake `lavish-axi` that is
# one process per poll, so every count here is a count of firstmate's own
# processes. Three boards of one home - two task-owned, one firstmate-owned -
# then each answer their own owner, and retiring one leaves the others
# listening.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP_ROOT=$(fm_test_tmproot fm-procevent-board-listener)
export FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims"
export LAVISH_AXI_STATE_DIR="$TMP_ROOT/lavish-state"
export FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=1
# Half of this is the guard's wait, so a short window spans many guard waits.
export FM_PROCEVENT_OWNER_CHECK_SECONDS=1
export FM_PROCEVENT_OWNER_LEASE_SECONDS=600
mkdir -p "$LAVISH_AXI_STATE_DIR"
trap fm_test_cleanup EXIT

# One process per poll: it records itself as the board's listener, waits
# without starting any child until the board's answer file appears, then
# prints that answer as Lavish feedback.
FAKEBIN=$(fm_fakebin "$TMP_ROOT/lavish-stub")
cat > "$FAKEBIN/lavish-axi" <<'PERL'
#!/usr/bin/env perl
use strict;
use warnings;
if (@ARGV && $ARGV[0] eq "--version") { print "0.1.80\n"; exit 0; }
exit 0 unless @ARGV >= 2 && $ARGV[0] eq "poll";
(my $base = $ARGV[1]) =~ s/\.html\z//;
open my $held, ">", "$base.listener" or die "cannot record listener: $!";
print $held "$$\n";
close $held;
$SIG{TERM} = sub { unlink "$base.listener"; exit 143 };
until (-e "$base.answer") { select(undef, undef, undef, 0.05); }
open my $in, "<", "$base.answer" or die "cannot read answer: $!";
chomp(my $answer = <$in> // "");
unlink "$base.listener";
print "session:\n  status: feedback\nprompts[1]{uid,prompt,selector,tag,text}:\n";
print "  \"1\",\"$answer\",\"\",\"message\",\"\"\n";
exit 0;
PERL
chmod +x "$FAKEBIN/lavish-axi"
export PATH="$FAKEBIN:$PATH"

lavish_session() {  # <artifact>
  perl -MJSON::PP -MCwd=realpath -MDigest::SHA=sha256_hex -MEncode=decode -e '
    my ($path, $artifact) = @ARGV;
    my $real = realpath($artifact) // die "missing fixture artifact";
    my $key = substr(sha256_hex($real), 0, 16);
    my $state = { sessions => {} };
    if (-f $path) { open my $in, "<", $path or die $!; local $/; $state = decode_json(<$in>); }
    $state->{sessions}{$key} = {
      key => $key, file => decode("UTF-8", $real), status => "open",
      url => "http://127.0.0.1:14387/session/$key",
    };
    open my $out, ">", $path or die $!;
    print $out encode_json($state);
  ' "$LAVISH_AXI_STATE_DIR/state.json" "$1"
}

until_true() {  # <tenths> <command...>
  local limit=$1 i=0
  shift
  while [ "$i" -lt "$limit" ]; do
    "$@" && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

pe() { FM_HOME="$HOME_DIR" "$ROOT/bin/fm-procevent.sh" "$@"; }
listener_pid() { cat "$BOARDS/$1.listener" 2>/dev/null; }
listening() { [ -s "$BOARDS/$1.listener" ] && kill -0 "$(listener_pid "$1")" 2>/dev/null; }
pid_gone() { ! kill -0 "$1" 2>/dev/null; }
group_gone() { ! kill -0 -"$1" 2>/dev/null; }
group_members() {  # <pgid>: "<pid><TAB><args>" per member
  ps -axo pgid=,pid=,args= | awk -v g="$1" '$1 == g { pid = $2; $1 = ""; $2 = ""; sub(/^ +/, ""); print pid "\t" $0 }'
}
group_size() { group_members "$1" | grep -c .; }
runner_of() { cat "$HOME_DIR/state/procevent/$(source_id "$1").runner" 2>/dev/null; }
source_id() { "$ROOT/bin/fm-procevent-lavish.sh" source-id "$BOARDS/$1.html"; }
guard_of() {  # <board>
  ps -axo pid=,pgid=,args= \
    | awk -v id="$(source_id "$1")" '$1 == $2 && index($0, "_owner-watchdog " id " ") { print $1; exit }'
}
wake_queue() { cat "$HOME_DIR/state/.wake-queue" 2>/dev/null; }
inbox_text() { cat "$HOME_DIR/state/$1.inbox/"*.msg 2>/dev/null; }

HOME_DIR="$TMP_ROOT/home"
BOARDS="$TMP_ROOT/boards"
mkdir -p "$HOME_DIR/state" "$BOARDS"
fm_test_track_procevent_home "$HOME_DIR"
for task in worker-a worker-b; do
  printf 'window=fmtest:fm-%s\nworktree=%s/worktree-%s\nproject=fmtest\n' "$task" "$HOME_DIR" "$task" \
    > "$HOME_DIR/state/$task.meta"
done

# arm_board <board> [task]: a board armed through the real adapter.
arm_board() {
  printf '<h1>%s</h1>\n' "$1" > "$BOARDS/$1.html"
  lavish_session "$BOARDS/$1.html"
  if [ -n "${2-}" ]; then
    FM_HOME="$HOME_DIR" "$ROOT/bin/fm-procevent-lavish.sh" arm "$BOARDS/$1.html" --for "$2" >/dev/null \
      || fail "$1: arm for $2 failed"
  else
    FM_HOME="$HOME_DIR" "$ROOT/bin/fm-procevent-lavish.sh" arm "$BOARDS/$1.html" >/dev/null \
      || fail "$1: arm failed"
  fi
  until_true 100 listening "$1" || fail "$1: the board never started listening"
}

arm_board alpha worker-a
arm_board beta worker-b
arm_board gamma

# --- a waiting board costs five runner-group processes and a lone guard ----
for board in alpha beta gamma; do
  runner=$(runner_of "$board")
  [ -n "$runner" ] || fail "$board: no runner record"
  guard=$(guard_of "$board")
  [ -n "$guard" ] || fail "$board: no owner guard leads its own group"
  # Sample across several guard waits, so a wait that starts a child is seen.
  for _ in $(seq 1 25); do
    size=$(group_size "$runner")
    [ "$size" -eq 5 ] \
      || fail "$board: a waiting board's runner group should hold 5 processes, held $size:"$'\n'"$(group_members "$runner")"
    # Each check runs short-lived helpers; only a wait that starts a child
    # keeps one in the guard's group between checks.
    members=$(group_members "$guard")
    ! printf '%s\n' "$members" | grep -q "$(printf '\tsleep ')" \
      || fail "$board: the owner guard waits through a sleep child:"$'\n'"$members"
    sleep 0.1
  done
  members=$(group_members "$runner")
  assert_equals 1 "$(printf '%s\n' "$members" | grep -c 'fm-procevent-lavish.sh poll')" \
    "$board: one Lavish poll wrapper, with no shell beside it"
  assert_equals 2 "$(printf '%s\n' "$members" | grep -c "$(printf '\tperl -e ')")" \
    "$board: the runner's output bound and the wrapper's interruption filter are its two perl children"
done
pass "each waiting board is five runner-group processes and an owner guard with no sleep child"

# --- the owner guard still stops a runner whose home went away -------------
# The guard's wait must still end on time: with the lease gone stale it stops
# the runner's whole group within one check interval. The lease
# is per home, so this board lives in a home of its own.
LEASE_HOME="$TMP_ROOT/lease-home"
mkdir -p "$LEASE_HOME/state"
fm_test_track_procevent_home "$LEASE_HOME"
printf '<h1>delta</h1>\n' > "$BOARDS/delta.html"
lavish_session "$BOARDS/delta.html"
FM_HOME="$LEASE_HOME" "$ROOT/bin/fm-procevent-lavish.sh" arm "$BOARDS/delta.html" >/dev/null \
  || fail "delta: arm failed"
until_true 100 listening delta || fail "delta: the board never started listening"
DELTA_RUNNER=$(cat "$LEASE_HOME/state/procevent/$(source_id delta).runner")
DELTA_GUARD=$(guard_of delta)
[ -n "$DELTA_GUARD" ] || fail "delta: no owner guard"
# A home that is gone has no lease the guard can read.
rm -f -- "$LEASE_HOME/state/procevent/.owner-lease"
until_true 100 group_gone "$DELTA_RUNNER" \
  || fail "the owner guard did not stop a runner whose home lease went stale:"$'\n'"$(group_members "$DELTA_RUNNER")"
until_true 50 pid_gone "$DELTA_GUARD" || fail "the owner guard outlived the runner it stopped"
FM_HOME="$LEASE_HOME" "$ROOT/bin/fm-procevent.sh" retire "$(source_id delta)" >/dev/null \
  || fail "delta: retire after the guard stop failed"
for board in alpha beta gamma; do
  listening "$board" || fail "$board: a board of another home stopped when this home's guard fired"
done
pass "the owner guard's builtin wait still stops a runner whose home lease went stale"

# --- retiring one board leaves its siblings listening -----------------------
GAMMA_RUNNER=$(runner_of gamma)
GAMMA_LISTENER=$(listener_pid gamma)
ALPHA_LISTENER=$(listener_pid alpha)
BETA_LISTENER=$(listener_pid beta)
FM_HOME="$HOME_DIR" "$ROOT/bin/fm-procevent-lavish.sh" retire "$BOARDS/gamma.html" >/dev/null \
  || fail "gamma: retire failed"
until_true 50 group_gone "$GAMMA_RUNNER" || fail "the retired board's runner group survived"
until_true 50 pid_gone "$GAMMA_LISTENER" || fail "the retired board's poll survived"
[ ! -e "$HOME_DIR/state/procevent/$(source_id gamma).source" ] || fail "the retired board stayed registered"
assert_equals "$ALPHA_LISTENER" "$(listener_pid alpha)" "retiring one board must not restart a sibling's poll"
assert_equals "$BETA_LISTENER" "$(listener_pid beta)" "retiring one board must not restart a sibling's poll"
for board in alpha beta; do
  listening "$board" || fail "$board: a sibling board stopped listening when another was retired"
done
pass "retiring one board stops only that board"

# --- each board's answer reaches its own owner -----------------------------
arm_board epsilon
printf 'beta answer\n' > "$BOARDS/beta.answer"
until_true 100 test -e "$HOME_DIR/state/worker-b.inbox/001.msg" \
  || fail "beta's answer did not reach worker-b's inbox"
assert_contains "$(cat "$HOME_DIR/state/procevent-inbox/$(source_id beta).1.result")" "beta answer" \
  "beta's captured round must hold beta's answer"
[ ! -e "$HOME_DIR/state/worker-a.inbox/001.msg" ] || fail "beta's answer reached worker-a"
[ -z "$(wake_queue)" ] || fail "a task-owned board's answer woke firstmate: $(wake_queue)"
for board in alpha epsilon; do
  listening "$board" || fail "$board: one board's answer stopped a sibling's poll"
done
printf 'alpha answer\n' > "$BOARDS/alpha.answer"
until_true 100 test -e "$HOME_DIR/state/worker-a.inbox/001.msg" \
  || fail "alpha's answer did not reach worker-a's inbox"
assert_contains "$(cat "$HOME_DIR/state/procevent-inbox/$(source_id alpha).1.result")" "alpha answer" \
  "alpha's captured round must hold alpha's answer"
assert_not_contains "$(inbox_text worker-b)" "$(source_id alpha)" "alpha's answer reached worker-b"
printf 'epsilon answer\n' > "$BOARDS/epsilon.answer"
until_true 100 test -e "$HOME_DIR/state/procevent-inbox/$(source_id epsilon).1.result" \
  || fail "epsilon's answer was not captured"
woke_for() { wake_queue | grep -qF "$1"; }
until_true 100 woke_for "$(source_id epsilon)" || fail "the firstmate-owned board's answer did not wake firstmate"
assert_not_contains "$(wake_queue)" "$(source_id alpha)" "a task-owned answer reached firstmate's wake queue"
assert_not_contains "$(inbox_text worker-a)$(inbox_text worker-b)" "$(source_id epsilon)" \
  "the firstmate-owned board's answer reached a worker"
pass "each board's answer reaches its own owner"

printf 'all fm-procevent-board-listener tests passed\n'

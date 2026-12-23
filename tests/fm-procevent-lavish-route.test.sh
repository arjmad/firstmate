#!/usr/bin/env bash
# Behavior tests for the server address bin/fm-procevent-lavish.sh hands
# lavish-axi for a board's saved session link.
#
# A real socket fixture plays both ends of a host whose tailnet address accepts
# a connection and never answers while its loopback answers /health, and a fake
# lavish-axi records the LAVISH_AXI_HOST and LAVISH_AXI_PORT each command got.
# What the real client then does with that address is
# tests/fm-procevent-lavish-route-live-e2e.test.sh's to prove.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LAVISH="$ROOT/bin/fm-procevent-lavish.sh"
TMP_ROOT=$(fm_test_tmproot fm-procevent-lavish-route)
command -v jq >/dev/null 2>&1 || fail "the serve lookup reads tailscale's JSON with jq, which was not found"
export FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims"
export FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=1
export FM_HOME="$TMP_ROOT/home"
export LAVISH_AXI_STATE_DIR="$TMP_ROOT/lavish-state"
export ROUTES="$TMP_ROOT/routes" RELEASE="$TMP_ROOT/release" GATE="$TMP_ROOT/gate"
mkdir -p "$FM_HOME/state" "$LAVISH_AXI_STATE_DIR"
fm_test_track_procevent_home "$FM_HOME"

SERVER_PIDS=()
cleanup() {
  local pid
  : > "$RELEASE"
  for pid in ${SERVER_PIDS[@]+"${SERVER_PIDS[@]}"}; do kill "$pid" 2>/dev/null; done
  fm_test_cleanup
}
trap cleanup EXIT

# An address of this machine that is not the loopback Lavish always serves:
# a second loopback address on Linux, the machine's own address on macOS.
THIS_HOST=$(perl -MIO::Socket::INET -e '
  if (IO::Socket::INET->new(LocalAddr => "127.0.0.2", Listen => 1)) { print "127.0.0.2"; exit }
  my $s = IO::Socket::INET->new(Proto => "udp", PeerAddr => "192.0.2.1", PeerPort => 9) or exit;
  print $s->sockhost;
')
[ -n "$THIS_HOST" ] || fail "this machine has no second address to stand for its tailnet address"

# server <state-id> [gate-file]: loopback answers /health with <state-id>, or
# never answers when it is `silent`, and THIS_HOST never answers. With a gate
# file nothing listens until that file exists. Sets PORT.
SERVER_PL="$TMP_ROOT/server.pl"
cat > "$SERVER_PL" <<'PERL'
use strict; use warnings; use IO::Socket::INET; use IO::Select;
my ($dead, $id, $ready, $gate) = @ARGV;
my $new = sub { IO::Socket::INET->new(LocalAddr => $_[0], LocalPort => $_[1], Listen => 20, ReuseAddr => 1) };
my ($live, $hole, $port);
for (1 .. 50) {
  $live = $new->("127.0.0.1", 0) or next;
  $port = $live->sockport;
  $hole = $new->($dead, $port) and last;
}
$hole or die "no port is free on both addresses\n";
my $say = sub { open my $o, ">", "$_[0].tmp" or die $!; print $o $_[1]; close $o; rename "$_[0].tmp", $_[0] };
if ($gate) {
  close $live;
  $say->("$ready.port", $port);
  select undef, undef, undef, 0.02 until -e $gate;
  $live = $new->("127.0.0.1", $port) or die "cannot reopen $port\n";
}
$say->($ready, $port);
my $select = IO::Select->new($live, $hole);
my @held;
while (1) {
  for my $listener ($select->can_read) {
    my $client = $listener->accept or next;
    if ($listener == $hole || $id eq "silent") { push @held, $client; next }
    while (defined(my $line = <$client>)) { last if $line =~ /\A\r?\n\z/ }
    my $body = qq({"ok":true,"app":"lavish-axi","version":"0.1.103","state_id":"$id"});
    print $client "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: " . length($body) . "\r\nConnection: close\r\n\r\n$body";
    close $client;
  }
}
PERL
server() {
  local ready="$TMP_ROOT/ready.${#SERVER_PIDS[@]}" wait_for
  perl "$SERVER_PL" "$THIS_HOST" "$1" "$ready" ${2+"$2"} &
  SERVER_PIDS+=("$!")
  wait_for=$ready
  [ -z "${2-}" ] || wait_for="$ready.port"
  for _ in $(seq 1 250); do [ -s "$wait_for" ] && break; sleep 0.02; done
  PORT=$(cat "$wait_for" 2>/dev/null)
  [ -n "$PORT" ] || fail "the socket fixture did not start"
  export READY=$ready
}

# The id Lavish reports in /health for the store at LAVISH_AXI_STATE_DIR.
STORE_ID=$(perl -MCwd=realpath -MDigest::SHA=sha256_hex -e \
  'print substr(sha256_hex(realpath($ARGV[0]) . "/state.json"), 0, 16)' "$LAVISH_AXI_STATE_DIR")

FAKEBIN=$(fm_fakebin "$TMP_ROOT/bin")
cat > "$FAKEBIN/lavish-axi" <<'SH'
#!/usr/bin/env bash
store="$LAVISH_AXI_STATE_DIR/state.json"
route() { printf '%s %s:%s\n' "$1" "${LAVISH_AXI_HOST-unset}" "${LAVISH_AXI_PORT-unset}" >> "$ROUTES"; }
case "${1-}" in
  --version) printf '0.1.103\n' ;;
  '') route list; jq -r '.sessions[] | "  \(.file),\(.status),\"\(.url)\",0"' "$store" ;;
  poll)
    route poll
    while [ ! -e "$RELEASE" ]; do sleep 0.05; done
    printf 'session:\n  status: ended\n  ended_by: user\n'
    ;;
  reply) route "reply=$(cat "$4")" ;;
  end) route end ;;
  *)
    route open
    if [ -n "${GATED-}" ]; then
      : > "$GATE"
      while [ ! -s "$READY" ]; do sleep 0.02; done
    fi
    jq '.sessions[].status = "open"' "$store" > "$store.tmp" && mv "$store.tmp" "$store"
    printf 'session:\n  status: opened\n'
    ;;
esac
SH
chmod +x "$FAKEBIN/lavish-axi"
# `tailscale serve` publishes https://THIS_HOST:8443 for the Lavish port, and
# the same host's default https port for it too.
cat > "$FAKEBIN/tailscale-serve" <<'SH'
#!/usr/bin/env bash
[ "$*" = "serve status --json" ] || exit 2
jq -n --arg n "$SERVE_NAME" --arg p "http://127.0.0.1:$SERVE_PORT" '{
  TCP: {"8443": {HTTPS: true}, "443": {HTTPS: true}},
  Web: {($n + ":8443"): {Handlers: {"/": {Proxy: $p}}}, ($n + ":443"): {Handlers: {"/": {Proxy: $p}}}}
}'
SH
chmod +x "$FAKEBIN/tailscale-serve"
export PATH="$FAKEBIN:$PATH" SERVE_NAME=$THIS_HOST SERVE_PORT=1

BOARD="$TMP_ROOT/board.html"
printf '<h1>routing</h1>\n' > "$BOARD"
REPLY="$TMP_ROOT/reply"
SESSION=0123456789abcdef

saved_link() {  # <origin> [status]: the board's saved session, and a clean slate
  perl -MJSON::PP -MCwd=realpath -e '
    my ($path, $file, $url, $status) = @ARGV;
    open my $out, ">", $path or die $!;
    print $out encode_json({ sessions => { "0123456789abcdef" => { file => realpath($file), url => $url, status => $status } } });
  ' "$LAVISH_AXI_STATE_DIR/state.json" "$BOARD" "$1/session/$SESSION" "${2:-open}"
  : > "$ROUTES"
  printf 'done' > "$REPLY"
  rm -f "$GATE"
  : > "$RELEASE"
}
routes() { sort -u "$ROUTES"; }
adapter() { LAVISH_AXI_HOST=ambient.example LAVISH_AXI_PORT=44387 "$LAVISH" "$@" 2>&1; }

# every_command_routes_to <address> <what>: arm, adopt, poll, deliver-reply and
# end each reach lavish-axi at <address> and nowhere else.
every_command_routes_to() {
  local want=$1 what=$2 out link
  link=$(jq -r '.sessions[].url' "$LAVISH_AXI_STATE_DIR/state.json"); link=${link%/session/*}

  out=$(adapter poll "$BOARD" --agent-reply-file "$REPLY") || fail "$what: poll failed: $out"
  assert_equals "$(printf 'poll %s\nreply=done %s' "$want" "$want")" "$(routes)" "$what: poll and its staged reply went elsewhere"
  assert_absent "$REPLY" "$what: poll left the accepted reply staged"

  saved_link "$link"
  out=$(adapter deliver-reply poll "$BOARD" --agent-reply-file "$REPLY") || fail "$what: deliver-reply failed: $out"
  assert_equals "reply=done $want" "$(routes)" "$what: deliver-reply went elsewhere"

  saved_link "$link"
  out=$(adapter adopt poll "$BOARD") || fail "$what: adopt failed: $out"
  assert_equals "list $want" "$(routes)" "$what: adopt went elsewhere"

  saved_link "$link"
  out=$(adapter end "$BOARD") || fail "$what: end failed: $out"
  assert_equals "end $want" "$(routes)" "$what: end went elsewhere"

  # An ended board is opened again by arm, and its listener then polls.
  saved_link "$link" ended
  rm -f "$RELEASE"
  out=$(adapter arm "$BOARD") || fail "$what: arm failed: $out"
  assert_contains "$out" "armed: " "$what: arm did not report a listener"
  for _ in $(seq 1 100); do grep -q '^poll' "$ROUTES" && break; sleep 0.05; done
  assert_equals "$(printf 'open %s\npoll %s' "$want" "$want")" "$(routes)" "$what: arm went elsewhere"
  : > "$RELEASE"
  "$LAVISH" retire "$BOARD" >/dev/null 2>&1 || true
}

test_dead_link_to_this_machine_polls_over_loopback() {
  server "$STORE_ID"
  saved_link "http://$THIS_HOST:$PORT"
  every_command_routes_to "unset:$PORT" "a saved link whose own address never answers"
  pass "arm, adopt, poll, deliver-reply and end reach the board's server over loopback when its saved link is to this machine"
}

test_unproven_loopback_keeps_the_link() {
  local started
  server feedfacefeedface
  saved_link "http://$THIS_HOST:$PORT"
  every_command_routes_to "$THIS_HOST:$PORT" "a loopback server on another store"
  server silent
  saved_link "http://$THIS_HOST:$PORT"
  started=$SECONDS
  adapter poll "$BOARD" >/dev/null || fail "poll failed beside a loopback that never answers"
  [ $((SECONDS - started)) -le 8 ] || fail "a loopback that never answers held the poll $((SECONDS - started)) seconds"
  assert_equals "poll $THIS_HOST:$PORT" "$(routes)" "an unanswered health check changed the route"
  pass "a loopback server that is not proven to own the board's store leaves the saved link's address in place"
}

test_other_machine_keeps_the_link() {
  server "$STORE_ID"
  saved_link "http://192.0.2.7:$PORT"
  every_command_routes_to "192.0.2.7:$PORT" "a link to another machine"
  pass "a link to another machine is never answered by this one's loopback server"
}

test_loopback_link_is_unchanged() {
  server "$STORE_ID"
  saved_link "http://127.0.0.1:$PORT"
  adapter poll "$BOARD" >/dev/null || fail "poll failed for a loopback link"
  assert_equals "poll 127.0.0.1:$PORT" "$(routes)" "a loopback link changed route"
  pass "a saved loopback link keeps its own address"
}

test_public_https_link_to_this_machine() {
  export FM_TAILSCALE="$FAKEBIN/tailscale-serve"
  server "$STORE_ID"
  export SERVE_PORT=$PORT
  saved_link "https://$THIS_HOST:8443"
  every_command_routes_to "unset:$PORT" "a public https link"
  saved_link "https://$THIS_HOST"
  adapter poll "$BOARD" >/dev/null || fail "poll refused an https link on the default port"
  assert_equals "poll unset:$PORT" "$(routes)" "an https link on the default port went elsewhere"
  pass "a public https link to this machine reaches the loopback port tailscale serve proxies it to"
}

test_public_https_link_starts_an_idle_server_first() {
  local out
  server "$STORE_ID" "$GATE"
  export SERVE_PORT=$PORT
  saved_link "https://$THIS_HOST:8443"
  out=$(GATED=1 adapter deliver-reply poll "$BOARD" --agent-reply-file "$REPLY") \
    || fail "a reply through an https link failed while the server was stopped: $out"
  assert_equals "$(printf 'open unset:%s\nreply=done unset:%s' "$PORT" "$PORT")" "$(cat "$ROUTES")" \
    "the reply was not sent after the board's own server was started and proven"
  pass "an https link whose server stopped itself starts that server and proves it before any reply"
}

test_unprovable_https_link_is_refused() {
  local what origin out rc
  for what in 'another machine' 'no serve entry' 'another store'; do
    server "$STORE_ID"
    export SERVE_PORT=$PORT
    origin="https://$THIS_HOST:8443"
    case "$what" in
      'another machine') origin="https://192.0.2.7:8443" ;;
      'no serve entry') origin="https://$THIS_HOST:9999" ;;
      'another store') server feedfacefeedface; export SERVE_PORT=$PORT ;;
    esac
    saved_link "$origin"
    rc=0
    out=$(adapter poll "$BOARD" --agent-reply-file "$REPLY") || rc=$?
    [ "$rc" -ne 0 ] || fail "$what: an https link that proves no server was polled"
    assert_contains "$out" "$origin" "$what: the refusal does not name the link"
    assert_equals "done" "$(cat "$REPLY" 2>/dev/null)" "$what: the refusal consumed the staged reply"
    assert_no_grep '^\(poll\|reply\)' "$ROUTES" "$what: the refused link still reached lavish-axi"
    rc=0
    adapter arm "$BOARD" >/dev/null || rc=$?
    [ "$rc" -ne 0 ] || fail "$what: arm reported a listener for a link it cannot reach"
  done
  pass "an https link that proves no server on this machine is refused and keeps the staged reply"
}

test_dead_link_to_this_machine_polls_over_loopback
test_unproven_loopback_keeps_the_link
test_other_machine_keeps_the_link
test_loopback_link_is_unchanged
test_public_https_link_to_this_machine
test_public_https_link_starts_an_idle_server_first
test_unprovable_https_link_is_refused

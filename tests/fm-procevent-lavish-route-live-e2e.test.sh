#!/usr/bin/env bash
# Live drift guard: the real lavish-axi behaves the way the ROUTING section of
# bin/fm-procevent-lavish.sh is written against. It pins three vendor facts a
# fake cannot: /health's state_id is derived from the store's real path, a
# client handed an address its server never registered replaces that server, and
# a client handed a public port starts a second server on it.
#
# It spends no model tokens, opens no browser, and uses only its own session
# store and free ports. Run it after a lavish-axi upgrade. The portable
# counterpart is tests/fm-procevent-lavish-route.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate default-on FM_LAVISH_ROUTE_LIVE lavish-axi jq curl

LAVISH="$ROOT/bin/fm-procevent-lavish.sh"
TMP_ROOT=$(fm_test_tmproot fm-procevent-lavish-route-live)
VERSION=$(lavish-axi --version)
printf '# lavish-axi %s\n' "$VERSION"
unset LAVISH_AXI_HOST LAVISH_AXI_PORT LAVISH_AXI_PUBLIC_URL LAVISH_AXI_LINK_HOST HERDR_ENV HERDR_PANE_ID HERDR_SOCKET_PATH
export LAVISH_AXI_STATE_DIR="$TMP_ROOT/lavish-state" LAVISH_AXI_NO_OPEN=1 LAVISH_AXI_TELEMETRY=0
export FM_HOME="$TMP_ROOT/home" FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims" FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=1
mkdir -p "$FM_HOME/state" "$LAVISH_AXI_STATE_DIR"
fm_test_track_procevent_home "$FM_HOME"
BOARD="$TMP_ROOT/board.html"
printf '<!doctype html><title>route</title><body style="background:#fff;color:#000">route</body>\n' > "$BOARD"

# A machine whose tailnet address and name are SERVE_NAME, so no scratch server
# binds this one's real tailnet, and whose `tailscale serve` publishes
# SERVE_NAME:PUBLIC for the scratch port.
FAKEBIN=$(fm_fakebin "$TMP_ROOT/bin")
cat > "$FAKEBIN/tailscale" <<'SH'
#!/usr/bin/env bash
case "$*" in
  'status --json') jq -n --arg n "$SERVE_NAME" '{BackendState: "Running", Self: {Online: true, DNSName: ($n + "."), TailscaleIPs: [$n]}}' ;;
  'serve status --json')
    jq -n --arg o "$SERVE_NAME:$PUBLIC" --arg port "$PUBLIC" --arg p "http://127.0.0.1:$PORT" \
      '{TCP: {($port): {HTTPS: true}}, Web: {($o): {Handlers: {"/": {Proxy: $p}}}}}' ;;
  *) exit 2 ;;
esac
SH
chmod +x "$FAKEBIN/tailscale"
export PATH="$FAKEBIN:$PATH" FM_TAILSCALE="$FAKEBIN/tailscale"

# This machine's second address, where a listener accepts and never answers on
# the port Lavish serves on loopback; the public port is one nothing listens on.
HOLE="$TMP_ROOT/hole"
perl -MIO::Socket::INET -e '
  my $new = sub { IO::Socket::INET->new(LocalAddr => $_[0], LocalPort => $_[1], Listen => 20) };
  my $host = "127.0.0.2";
  if (!$new->($host, 0)) {
    my $s = IO::Socket::INET->new(Proto => "udp", PeerAddr => "192.0.2.1", PeerPort => 9) or die;
    $host = $s->sockhost;
  }
  my ($free, $public, $hole) = ($new->("127.0.0.1", 0), $new->("127.0.0.1", 0));
  my ($port, $other) = ($free->sockport, $public->sockport);
  $hole = $new->($host, $port) or die "port $port is taken on $host\n";
  close $free; close $public;
  open my $o, ">", "$ARGV[0].tmp" or die; print $o "$host $port $other\n"; close $o;
  rename "$ARGV[0].tmp", $ARGV[0];
  my @held; while (my $c = $hole->accept) { push @held, $c }
' "$HOLE" &
HOLE_PID=$!
for _ in $(seq 1 100); do [ -s "$HOLE" ] && break; sleep 0.05; done
read -r SERVE_NAME PORT PUBLIC < "$HOLE" || fail "the silent listener did not start"
export SERVE_NAME PORT PUBLIC

on_port() { LAVISH_AXI_PORT=$1 lavish-axi "${@:2}"; }
cleanup() {
  "$LAVISH" retire "$BOARD" >/dev/null 2>&1
  on_port "$PORT" stop >/dev/null 2>&1
  on_port "$PUBLIC" stop >/dev/null 2>&1
  kill "$HOLE_PID" 2>/dev/null
  fm_test_cleanup
}
trap cleanup EXIT

health() { curl -s -m 3 "http://127.0.0.1:$PORT/health"; }
server_id() { health | jq -r .process_id; }
saved_url() { jq -r '.sessions[].url' "$LAVISH_AXI_STATE_DIR/state.json"; }
said() { jq -e --arg t "$1" '[.sessions[].chat[]? | select(.text == $t)] | length == 1' "$LAVISH_AXI_STATE_DIR/state.json" >/dev/null; }

# serves_the_board <what>: a reply and an arm both reach the running server,
# and that server is still the same process afterwards.
serves_the_board() {
  local what=$1 before out
  before=$(server_id)
  printf '%s' "$what" > "$TMP_ROOT/reply"
  out=$("$LAVISH" deliver-reply poll "$BOARD" --agent-reply-file "$TMP_ROOT/reply" 2>&1) \
    || fail "$VERSION: $what: the reply was not delivered: $out"
  said "$what" || fail "$VERSION: $what: the reply is not in the board's conversation"
  out=$("$LAVISH" arm "$BOARD" 2>&1) || fail "$VERSION: $what: arm failed: $out"
  for _ in $(seq 1 100); do health | jq -e '.listeners | length == 1' >/dev/null && break; sleep 0.1; done
  health | jq -e '.listeners | length == 1' >/dev/null || fail "$VERSION: $what: no listener reached the board's server"
  assert_equals "$before" "$(server_id)" "$VERSION: $what: the running server was replaced"
  curl -s -m 2 "http://127.0.0.1:$PUBLIC/health" >/dev/null \
    && fail "$VERSION: $what: a second server was started on the public port"
  "$LAVISH" retire "$BOARD" >/dev/null 2>&1 || true
}

LAVISH_AXI_HOST=127.0.0.1 on_port "$PORT" "$BOARD" >/dev/null || fail "$VERSION could not open the scratch board"
sed "s#http://[^/\"]*:$PORT#http://$SERVE_NAME:$PORT#g" "$LAVISH_AXI_STATE_DIR/state.json" > "$TMP_ROOT/state.json" \
  && cp "$TMP_ROOT/state.json" "$LAVISH_AXI_STATE_DIR/state.json"
assert_contains "$(saved_url)" "http://$SERVE_NAME:$PORT/session/" "the fixture did not save the silent address"
serves_the_board "a link whose address never answers"
pass "$VERSION: a board whose saved address never answers is replied to and armed on its own running server"

on_port "$PORT" stop >/dev/null
export LAVISH_AXI_PUBLIC_URL="https://$SERVE_NAME:$PUBLIC"
on_port "$PORT" "$BOARD" >/dev/null || fail "$VERSION could not reopen the board under a public URL"
case "$(saved_url)" in
  https://*) ;;
  *) printf '# %s does not know LAVISH_AXI_PUBLIC_URL, so its https links were not checked\n' "$VERSION"; exit 0 ;;
esac
assert_contains "$(saved_url)" "https://$SERVE_NAME:$PUBLIC/session/" "$VERSION did not save the public URL"
serves_the_board "a public https link"
pass "$VERSION: a board saved under LAVISH_AXI_PUBLIC_URL is replied to and armed over loopback"

on_port "$PORT" stop >/dev/null
health >/dev/null && fail "$VERSION: the scratch server did not stop"
printf 'after a stop' > "$TMP_ROOT/reply"
out=$("$LAVISH" deliver-reply poll "$BOARD" --agent-reply-file "$TMP_ROOT/reply" 2>&1) \
  || fail "$VERSION: a reply after the server stopped failed: $out"
said 'after a stop' || fail "$VERSION: the reply after a stop is not in the board's conversation"
assert_contains "$(saved_url)" "https://$SERVE_NAME:$PUBLIC/session/" "$VERSION: restarting the server lost the public link"
pass "$VERSION: a public link whose server stopped starts it again on its own port"

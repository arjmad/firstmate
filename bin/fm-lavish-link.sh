#!/usr/bin/env bash
# fm-lavish-link.sh - the phone-openable form of a Lavish session URL.
#
# Lavish prints and saves its session URL as http://<link host>:<port>/session/<id>,
# and a phone browser that forces https for tailnet names cannot open it. When
# this host's `tailscale serve` publishes an HTTPS origin whose root proxies to
# that Lavish port on loopback, the session is reachable at
# https://<serve name>[:<serve port>]/session/<id>, and that is the URL firstmate
# prints or passes on. The serve config is the authority (declared in the host's
# own configuration, read live with `tailscale serve status --json`), so nothing
# here names a host or port.
#
# A URL is rewritten only when its host is the serve name or a loopback address
# and a tailnet-only serve origin proxies its port; anything else - no
# tailscale, no serve entry, a Funnel origin (public, which a board link never
# becomes without the captain's word), another port, a non-session URL - passes
# through unchanged, so this never turns a working link into a broken one. A
# link host that is a bare Tailscale IP stays http, which a phone opens. Input
# with no session URL is printed without reading tailscale at all. Lavish's own saved session URL
# is left alone: bin/fm-procevent-lavish.sh reads the server address from it.
#
# Usage:
#   fm-lavish-link.sh <url>...   Print each URL in its phone-openable form.
#   fm-lavish-link.sh            Copy stdin to stdout, rewriting every Lavish
#                               session URL in the text.
#   fm-lavish-link.sh --loopback-port <name> <port>
#                               Print the loopback port that serve config
#                               proxies https://<name>:<port> to; exit 1 when
#                               it publishes no such tailnet-only origin.
#
# FM_TAILSCALE names the only tailscale CLI to use; unset, it is tailscale on
# PATH, then the macOS app's bundled CLI. The serve read is bounded to 5 seconds.
set -u

case "${1-}" in
  -h|--help)
    awk 'NR == 1 { next } /^set -u/ { exit } { sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"
    exit 0
    ;;
esac

tailscale_cli() {
  local cli
  local -a candidates=(tailscale /Applications/Tailscale.app/Contents/MacOS/Tailscale)
  [ -z "${FM_TAILSCALE:-}" ] || candidates=("$FM_TAILSCALE")
  for cli in "${candidates[@]}"; do
    command -v "$cli" >/dev/null 2>&1 && { printf '%s\n' "$cli"; return 0; }
  done
  return 1
}

# One "<lavish port>\t<serve name>\t<serve port>" line per HTTPS serve origin
# whose root proxies to a loopback port, or nothing.
serve_map() {
  local cli json
  cli=$(tailscale_cli) || return 0
  json=$(perl -e 'alarm shift; exec @ARGV' 5 "$cli" serve status --json 2>/dev/null) || return 0
  printf '%s' "$json" | jq -r '
    . as $root
    | ($root.Web // {}) | to_entries[]
    | (.key | capture("^(?<name>[A-Za-z0-9.-]+):(?<port>[0-9]+)$")?) as $origin
    | select($origin != null)
    | select($root.TCP[$origin.port].HTTPS == true)
    | select(($root.AllowFunnel // {})[.key] != true)
    | (.value.Handlers["/"].Proxy // "" | capture("^http://(127\\.0\\.0\\.1|localhost|\\[::1\\]):(?<port>[0-9]+)/?$")?) as $target
    | select($target != null)
    | [$target.port, ($origin.name | ascii_downcase), $origin.port] | @tsv
  ' 2>/dev/null || true
}

rewrite() {
  FM_LAVISH_SERVE_MAP=$MAP perl -pe '
    BEGIN {
      our %serve;
      for my $line (split /\n/, $ENV{FM_LAVISH_SERVE_MAP} // "") {
        my ($port, $name, $public) = split /\t/, $line;
        $serve{$port} = [$name, $public] if defined $public && !exists $serve{$port};
      }
    }
    s{\bhttp://(\[[0-9A-Fa-f:]+\]|[A-Za-z0-9._-]+):([0-9]+)(/session/[0-9a-f]{16}(?:\?[^\s"\x27<>`]*)?)}{
      my ($host, $port, $path) = ($1, $2, $3);
      my $entry = $serve{$port};
      if ($entry && (lc($host) eq $entry->[0] || $host =~ /\A(?:127\.0\.0\.1|localhost|\[::1\])\z/)) {
        "https://" . $entry->[0] . ($entry->[1] eq "443" ? "" : ":" . $entry->[1]) . $path;
      } else {
        "http://$host:$port$path";
      }
    }ge;
  '
}

if [ "${1-}" = --loopback-port ]; then
  [ "$#" -eq 3 ] || { printf 'usage: fm-lavish-link.sh --loopback-port <name> <port>\n' >&2; exit 2; }
  serve_map | awk -F '\t' -v name="$2" -v port="$3" '
    $2 == tolower(name) && $3 == port { print $1; found = 1; exit }
    END { exit !found }
  '
  exit
fi

if [ "$#" -gt 0 ]; then
  INPUT=$(printf '%s\n' "$@")
else
  INPUT=$(cat)
fi
case "$INPUT" in
  */session/*) MAP=$(serve_map) ;;
  *) MAP= ;;
esac
printf '%s\n' "$INPUT" | rewrite

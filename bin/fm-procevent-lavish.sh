#!/usr/bin/env bash
# Lavish adapter for the generic process-to-event runner.
#
# Usage:
#   fm-procevent-lavish.sh arm <artifact.html> [--for <task-id>] [--agent-reply-file <path>]
#   fm-procevent-lavish.sh classify <result-file>
#   fm-procevent-lavish.sh terminal <result-file>
#   fm-procevent-lavish.sh silent <result-file>
#   fm-procevent-lavish.sh relisten
#   fm-procevent-lavish.sh answers <result-file>
#   fm-procevent-lavish.sh reconciles <result-file>
#   fm-procevent-lavish.sh read <result-file>
#   fm-procevent-lavish.sh source-id <artifact.html>
#   fm-procevent-lavish.sh retire <artifact.html>
#   fm-procevent-lavish.sh end <artifact.html>
#   fm-procevent-lavish.sh poll <artifact.html> [--agent-reply-file <path>]
#   fm-procevent-lavish.sh deliver-reply poll <artifact.html> --agent-reply-file <path>
#   fm-procevent-lavish.sh adopt poll <artifact.html> [--agent-reply-file <path>]
#   fm-procevent-lavish.sh listed-open <artifact.html>
#
# classify   Print the lifecycle state a handler should act on: feedback, ended,
#            waiting, disconnected, interrupted, listener-active, missing, or
#            unknown.
# read       Print a structured presentation of one already-captured result so a
#            handler consumes every queued item without grepping the raw file.
#            It is read-only over the capture: it does not arm, poll, or change
#            what Lavish delivered. The freeform message (tag=message) is its
#            own labeled field, printed first and distinct from per-element
#            annotations; it is labeled SESSION-ENDING MESSAGE, and counted as
#            session_ending_message_count, only when the session ended, and is
#            otherwise CAPTAIN MESSAGE and captain_message_count. Declared and
#            presented item counts,
#            plus a completeness verdict, follow before all annotations so a
#            partial read is obvious. Each annotation retains its element uid,
#            selector, tag, and text. A non-choice freeform comment (`prompt`)
#            is printed as its own field even when a selector is also present
#            and even when that comment matches the element text, so typed
#            words are never dropped. Choice Context data is not a comment;
#            a choice carrying fm-bearings-answer.v1 context instead prints a
#            BOARD ANSWER block (question, pick, effect, values, note) and the
#            route it takes, so a handler acts on structured fields.
#            Captain-supplied body lines are visibly prefixed so they cannot
#            forge structural labels. Empty message and annotation sections
#            are reported explicitly.
#            Both table-form and list-form captures are supported; nested
#            targets and attachments are skipped while the item's own scalar
#            fields are retained. The shared parser below owns the wire format.
#            Malformed content or a declared/presented count mismatch yields
#            complete: no; inspect that verdict, not just the command's exit
#            status. A declared nonempty block parsed as empty is incomplete.
# poll       The registered listener command `arm` publishes, not a command to
#            run in a conversational turn. It runs the published blocking poll
#            and prints its response verbatim, absorbing only the one exact
#            transient interruption described below. A staged reply still
#            present when it starts is posted before the long-poll: through
#            `lavish-axi reply` when supported, otherwise through the legacy
#            best-effort `poll --agent-reply` path.
# deliver-reply
#            Run by `fm-procevent.sh register-task` under the source lock, only
#            after the task is eligible to own the board, with the listener argv
#            it is about to publish. Exit 0 once Lavish accepts the staged reply,
#            3 when the installed Lavish is a confirmed older release without
#            synchronous reply so the listener keeps the legacy path, and any
#            other status when the reply failed or the version is unknown.
# adopt      Run by `fm-procevent.sh adopt-task` with the listener argv it is
#            about to hand from a finished worker to firstmate. It proves the
#            board can still be served: an open session stays as it is, an idle
#            one is resumed with a plain `lavish-axi <artifact>` (never
#            `--reopen`), and one the captain ended from the browser exits 4 so
#            the board is retired instead. It prints `link: <url>` in the
#            phone-openable form bin/fm-lavish-link.sh gives, plus
#            `moved-from: <url>` (or `none`) when the saved session link
#            changed, so the caller can record the new link where the captain
#            will find it. Any other failure exits nonzero and nothing moves.
# listed-open
#            Exit 0 only when the Lavish server's own session listing shows the
#            artifact's canonical path `open`; the one parser of that listing.
# terminal   Exit 0 when the captured result means this Lavish source will never
#            produce another result, so the runner may retire it; any other exit
#            keeps it armed. This is the generic adapter contract bin/fm-procevent.sh
#            calls, and the only place Lavish's notion of "ended" is decided.
# silent     Exit 0 when the captured result is a routine no-op the runner should
#            record and never announce; any other exit publishes the wake. This
#            is the generic no-op contract bin/fm-procevent.sh calls, and the
#            only place Lavish's notion of "nothing was said" is decided.
#            Task-owned terminal rounds bypass generic silence so their owner
#            receives the stop-and-conclude instruction.
# relisten   Exit 0 only when the runner should keep this source's claim and poll
#            again, which is the generic seam bin/fm-procevent.sh calls after a
#            result. Lavish answers yes for exactly one shape: the captured result
#            the runner names in FM_PROCEVENT_RELISTEN_RESULT is a silent
#            interruption (see below). Every other result, and a call naming no
#            result, keeps the default of one poll per runner.
#
# AN EMPTY BOARD CLOSE IS NOT NEWS, and that is what `silent` exists to say.
# Closing a review surface that carried nothing is the single most common Lavish
# result: the captain reads a board, says nothing, and closes it. Announcing that
# put a wake in front of the handler whose entire content was that nothing
# happened. `silent` therefore holds four narrow, positively-determined shapes -
# a session this adapter classifies `ended` that carries no queued content block
# at all, `browser_disconnected`, which carries no answer while the session
# remains open, an isolated `interrupted` capture, described below, and a
# `listener-active` refusal, the server's typed LISTENER_ACTIVE answer that
# another poll already holds this board's one listener slot, which carries no
# item and leaves the board armed - and every other result stays announced.
#
# Deliberately narrow, in both directions. A `Send & End` close carrying the
# captain's actual answer arrives as `status: feedback` with `session_ended`, so
# it classifies `feedback`, never `ended`, and is announced exactly as before; so
# is any `ended` result that still carries a `prompts` or `feedback` block, which
# the published poll is not expected to produce but which must never be dropped
# on that expectation. A `waiting` session, a `missing` one, an `unknown` or
# unreadable result, and any other error all stay announced, because none of them
# positively proves nothing was said. Silence is only ever an absence this
# adapter can see in the result, never an absence it assumes.
#
# This adapter is deliberately thin. It owns only what is specific to Lavish:
# canonical source identity, the argv for the currently published poll command,
# and how to read a completed result. Ownership, durable capture, publication,
# and restart recovery all belong to bin/fm-procevent.sh.
#
# The published poll vocabulary includes feedback, ended, waiting, and
# browser_disconnected. A waiting result from this no-timeout poll means a
# second poller was present; it is not a normal idle round. browser_disconnected
# means the session remains open and is handled as a silent reconnect wait.
# ROUTING. Before each poll attempt, reply, adoption or end, resolve the
# artifact's saved URL from Lavish's own session store
# (LAVISH_AXI_STATE_DIR/state.json, default ~/.lavish-axi/state.json). Opening
# the board writes that URL; polling does not. This is a routing lookup before
# the blocking call, not presence polling or a second route record.
# Ambient/configured addresses must not retarget a reply. An unreadable or
# missing session stops before the staged reply is consumed.
#
# The saved URL is the address for a browser, and this machine may not reach
# itself on it: a firewall can accept the connection and never answer, and
# `tailscale serve` publishes https on a port Lavish does not listen on. So a
# link whose host is this machine goes to the server on loopback, once a
# bounded /health read proves that server owns this same session store:
#   - http: loopback, on the link's own port. Unproven, the link's host and
#     port are used as they are.
#   - https (LAVISH_AXI_PUBLIC_URL makes Lavish save one): loopback, on the
#     port `tailscale serve` proxies that origin to, which
#     bin/fm-lavish-link.sh reads. A server that has stopped is started by a
#     plain open of the board first. Unproven, it is refused before any staged
#     reply is consumed, because lavish-axi speaks only http: given the public
#     port it would start a second server there on the same store.
# A link to another machine keeps its host and port when it is http and is
# refused when it is https. A saved loopback link is used as it is.
#
# The loopback route leaves LAVISH_AXI_HOST unset rather than 127.0.0.1. A
# lavish-axi client that has to replace the server passes its environment on,
# and a server started with an explicit host stops serving its Tailscale
# address and saves loopback links that no other device can open.
#
# `answers` is this adapter's half of the generic keyed-answer contract in
# bin/fm-procevent.sh. It reports what the captain actually chose, as
# `<task-id>\t<answer>\t<label>` lines, and stops there. It maps nothing to a
# task, records no decision, and closes nothing: a captain answer is not special
# to Lavish, so every rule about what a keyed answer DOES belongs to the one
# intake in bin/fm-captain-hold.sh, which the runner feeds. A Lavish review is
# just an ephemeral discussion format that happens to carry answers.
#
# Only rows tagged `choice` are read. A freeform captain message is prose that may
# contain anything, and must never be able to forge a decision key.
#
# A bearings board answer (fm-bearings-answer.v1) feeds the intake only when
# it closes or defers a captain hold, and never on the captain's words alone:
#   - a decision card's picked option (`selection`) feeds with the card's
#     close mode, or as a deferral (mode `until=<YYYY-MM-DD>`) when the option
#     carries the `until` date it comes back on; an unusable date feeds nothing;
#   - an inbox item's action (`action`) feeds only for effect `close` (its
#     card-declared mode, done by default) or `hold-until` with a valid
#     `until` (mode `until=<YYYY-MM-DD>`), and never for a `blocking` item,
#     which is a worker rather than a hold; a `remind-at` names a time of day
#     the backlog cannot hold, so firstmate schedules it;
#   - a later pick on the same item replaces an earlier one, including one
#     firstmate routes or one whose date is unusable, so a superseded close
#     or deferral is never fed;
#   - an empty selection or action with a note is a note-only answer: the
#     captain's own instruction for firstmate to read, never a closure.
#   - the weekly prune card's answers (group `prune`, effect `prune`) never
#     feed it: they name rows that are not captain holds, and
#     bin/fm-backlog-prune.sh carries them out from `read`;
#   - a group's answers (group `batch`, the batch-* effects) never feed it:
#     their key names a Batch: tag rather than a task, so firstmate runs
#     bin/fm-captain-hold.sh answer-batch or defer-batch on the tag, or answers
#     each ticked member, from `read`.
# Every other effect is firstmate's to route (bearings skill), from `read`.
# `answers` and `reconciles` use the same parser as `read` for either emission
# form. Malformed content or a declared/parsed count mismatch prints a diagnostic
# to stderr and exits 3, even if valid choices were already printed to stdout;
# callers must not treat that output as a complete extraction.
#
# `read` is the presentation command summarized above; keyed intake remains
# the separate `answers` contract described here.
#
# It wraps the published `lavish-axi poll` and `lavish-axi reply` interfaces,
# verified against 0.1.80. `poll` long-polls indefinitely; `reply` exits only
# after the server confirms acceptance. Older compatible versions retain the
# legacy poll-with-reply path, without the synchronous handoff guarantee.
#
# BOUNDED QUIET RETRY, owned here and nowhere else. A live listener can be cut
# short by the server - most often because the Lavish server restarted, as an
# in-place lavish-axi upgrade does - with exactly this response while the
# session's marks remain available:
#
#   error: Lavish Editor poll response was interrupted
#   code: SERVER_ERROR
#
# optionally followed by the one `help[N]: ...` suggestion line that newer
# lavish-axi releases (verified on 0.1.83) append to every error. Nothing else
# may follow, so the whole payload carries no item and no message;
# `interrupted_payload` is the one definition of that shape. That is an internal retry, not news, so
# registering the raw poll made the generic runner capture it and wake the
# whole fleet. `poll` therefore re-runs the published poll up to
# POLL_RETRY_LIMIT times for that response, with attempt starts at least
# POLL_RETRY_DELAY_DEFAULT seconds apart. The match is deliberately narrow:
# real feedback, ended and missing sessions, any other SERVER_ERROR, whitespace
# variants, and the interruption followed by anything but that one help line
# are all printed straight through and captured normally.
#
# Once the bound is spent the interruption is printed and captured, and
# `classify` names it `interrupted`. It is still not news the first time:
# `silent` records it handled and `relisten` keeps the runner polling, so the
# source re-arms on the restarted server instead of waking its owner or
# waiting for reconcile. That re-arm happens once per outage. An interruption
# whose immediately preceding capture of the same source was also an
# interruption, captured at most POLL_INTERRUPTED_REPEAT_SECONDS earlier, means
# the server kept cutting polls across the whole retry bound twice running; it
# is announced like any other error and not relistened, so a server that stays
# broken wakes its owner instead of looping in silence. The retry and the
# re-arm verdict are Lavish facts, so the generic runner in bin/fm-procevent.sh
# stays adapter-agnostic and learns nothing about them.
#
# LOSS LIMITATION, stated plainly. The published poll destructively clears
# feedback before returning it. A result lost after that clearing and before the
# runner reads the process output is unrecoverable, and no Firstmate wrapper can
# close that source-side handoff window. Never describe this path as
# at-least-once, no-loss, or lossless. The only durability this proves is the
# runner's own: output that reached the runner is stored before it is announced.
set -u

usage() { sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; exit "${1:-2}"; }

case "${1:-}" in
  -h|--help) usage 0 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-procevent-lib.sh
. "$SCRIPT_DIR/fm-procevent-lib.sh"

die() { printf 'error: %s\n' "$1" >&2; exit 1; }

# The board's saved Lavish session, validated: its URL with `url`, its status
# with `status`, otherwise `<scheme> <host> <port>` from that URL.
saved_session() {  # <artifact> [url|status]
  perl -MJSON::PP -MCwd=realpath -MEncode=decode,FB_CROAK -e '
    use strict;
    use warnings;
    my ($path, $artifact, $want) = @ARGV;
    my $real = realpath($artifact) // die "cannot resolve board artifact\n";
    $real = decode("UTF-8", $real, FB_CROAK);
    open my $file, "<", $path or die "cannot read Lavish session store\n";
    -f $file or die "Lavish session store is not a regular file\n";
    local $/;
    my $text = <$file> // "";
    # Lavish can save a string cut mid surrogate pair, and decode_json dies on
    # the lone escape left behind, wherever in the store it sits. Rewrite each
    # unpaired \uD800-\uDFFF escape to � first; a paired escape and an
    # escaped backslash followed by "u" pass through untouched. The file and
    # url fields are still matched exactly below.
    $text =~ s{(\\\\)|(\\u[dD][89abAB][0-9a-fA-F]{2}\\u[dD][c-fC-F][0-9a-fA-F]{2})|\\u[dD][89a-fA-F][0-9a-fA-F]{2}}
      {$1 // $2 // "\\ufffd"}ge;
    my $state = eval { decode_json($text) };
    !$@ or die "invalid Lavish session store\n";
    ref($state) eq "HASH" && ref($state->{sessions}) eq "HASH"
      or die "invalid Lavish session store\n";
    my @sessions = grep {
      ref($_) eq "HASH" && defined($_->{file}) && $_->{file} eq $real
    } values %{$state->{sessions}};
    @sessions == 1 or die "board must have one saved Lavish session\n";
    my $url = $sessions[0]->{url} // "";
    $url =~ m{\A(https?)://(\[[0-9a-fA-F:]+\]|[A-Za-z0-9._-]+)(?::([0-9]+))?/session/[0-9a-f]{16}(?:\?[^\s#]*)?\z}
      or die "invalid saved Lavish session URL\n";
    my ($scheme, $host, $port) = ($1, $2, $3);
    # A public https origin on 443 is saved without its port; Lavish always
    # saves its own http address with one.
    $port //= $scheme eq "https" ? 443 : die "invalid saved Lavish session URL\n";
    $host =~ s/^\[|\]$//g;
    $host ne "0.0.0.0" && $host ne "::" && $port >= 1 && $port <= 65535
      or die "invalid saved Lavish server address\n";
    if (defined($want) && $want eq "status") { print(($sessions[0]->{status} // ""), "\n"); exit 0; }
    print defined($want) && $want eq "url" ? "$url\n" : "$scheme $host $port\n";
  ' "${LAVISH_AXI_STATE_DIR:-$HOME/.lavish-axi}/state.json" "$@"
}

# Exit 0 when <host> resolves to an address of this machine, which is one a
# socket here can bind. The lookup is cut off after 3 seconds.
host_is_this_machine() {  # <host>
  { perl -e '
    use strict;
    use warnings;
    use Socket qw(:addrinfo SOCK_STREAM);
    alarm 3;
    my ($error, @found) = getaddrinfo($ARGV[0], "0", { socktype => SOCK_STREAM });
    exit 1 if $error;
    for my $address (@found) {
      my ($failed, $numeric) = getnameinfo($address->{addr}, NI_NUMERICHOST | NI_NUMERICSERV);
      next if $failed || $numeric eq "0.0.0.0" || $numeric eq "::";
      socket(my $socket, $address->{family}, SOCK_STREAM, 0) or next;
      exit 0 if bind($socket, $address->{addr});
    }
    exit 1;
  ' "$1"; } 2>/dev/null
}

# Exit 0 when the Lavish server on this loopback port answers /health, within 3
# seconds, with the state_id of the session store saved_session reads. Lavish
# derives that id from the store's real path.
loopback_serves_store() {  # <port>
  { perl -MJSON::PP -MCwd=realpath -MDigest::SHA=sha256_hex -MIO::Socket::INET -e '
    use strict;
    use warnings;
    alarm 3;
    my ($port, $dir) = @ARGV;
    my $real = realpath($dir) // exit 1;
    my $socket = IO::Socket::INET->new(PeerAddr => "127.0.0.1", PeerPort => $port, Proto => "tcp") or exit 1;
    print $socket "GET /health HTTP/1.0\r\nHost: 127.0.0.1:$port\r\nConnection: close\r\n\r\n";
    my $response = "";
    while (sysread($socket, my $chunk, 65536)) {
      $response .= $chunk;
      exit 1 if length($response) > 1048576;
    }
    my ($head, $body) = split /\r\n\r\n/, $response, 2;
    exit 1 unless defined($body) && $head =~ m{\AHTTP/1\.[01] 200 };
    my $health = eval { decode_json($body) };
    exit 1 unless ref($health) eq "HASH" && ($health->{app} // "") eq "lavish-axi";
    exit(($health->{state_id} // "") eq substr(sha256_hex("$real/state.json"), 0, 16) ? 0 : 1);
  ' "$1" "${LAVISH_AXI_STATE_DIR:-$HOME/.lavish-axi}"; } 2>/dev/null
}

# Point lavish-axi at the board's server, as the header's ROUTING section says.
# `resume` lets a stopped server be started by opening an ended session, for
# the callers that open the board anyway.
apply_session_host() {  # <artifact> [resume]
  local endpoint scheme host port loopback=''
  endpoint=$(saved_session "$1") \
    || die "cannot resolve the board server from its Lavish session: $1"
  read -r scheme host port <<<"$endpoint"
  case "$scheme:$host" in
    http:127.0.0.1|http:localhost|http:::1) ;;
    http:*) ! host_is_this_machine "$host" || loopback=$port ;;
    https:*)
      ! host_is_this_machine "$host" \
        || loopback=$("$SCRIPT_DIR/fm-lavish-link.sh" --loopback-port "$host" "$port") || loopback=''
      ;;
  esac
  if [ -n "$loopback" ]; then
    if [ "$scheme" = https ] && ! loopback_serves_store "$loopback" \
      && { [ "${2-}" = resume ] || [ "$(saved_session "$1" status)" != ended ]; }; then
      LAVISH_AXI_NO_OPEN=1 LAVISH_AXI_PORT=$loopback env -u LAVISH_AXI_HOST \
        perl -e 'alarm shift; exec @ARGV' 20 lavish-axi "$1" >/dev/null 2>&1 || true
    fi
    if loopback_serves_store "$loopback"; then
      unset LAVISH_AXI_HOST
      export LAVISH_AXI_PORT=$loopback
      return 0
    fi
  fi
  [ "$scheme" = http ] \
    || die "no Lavish server on this machine is proven to be behind the board's saved link, so nothing was sent: $(saved_session "$1" url)"
  export LAVISH_AXI_HOST=$host LAVISH_AXI_PORT=$port
}

lavish_reply_compatible() {
  local status=0
  "$FM_ROOT/bin/fm-bootstrap.sh" lavish-reply-compatible >/dev/null 2>&1 || status=$?
  case "$status" in
    0|1) return "$status" ;;
  esac
  die "cannot confirm a supported lavish-axi version, so the staged reply was not posted; retry once \`lavish-axi --version\` reports a supported release"
}

post_lavish_reply() {  # <artifact> <reply-file>
  local output
  if ! output=$(lavish-axi reply "$1" --agent-reply-file "$2" 2>&1); then
    [ -n "$output" ] || output="lavish-axi reply exited nonzero"
    die "Lavish did not accept the staged reply: $output"
  fi
}

# Canonical identity is physical, not the path string: Lavish itself keys a
# session on the realpath of the artifact, so two names for one file are one
# source and must never become two owners.
cmd_source_id() {
  local artifact=${1-} real
  [ -n "$artifact" ] || usage
  case "$artifact" in *$'\n'*) die "artifact paths cannot contain newlines" ;; esac
  real=$(perl -MCwd=realpath -e '$p = realpath($ARGV[0]); defined($p) or exit 1; print "$p\n"' "$artifact" 2>/dev/null) \
    || die "cannot resolve the artifact path: $artifact"
  [ -f "$real" ] || die "artifact does not exist: $artifact"
  if command -v shasum >/dev/null 2>&1; then
    printf 'lavish-%s\n' "$(printf '%s' "$real" | shasum -a 256 | awk '{print substr($1,1,16)}')"
  else
    printf 'lavish-%s\n' "$(printf '%s' "$real" | sha256sum | awk '{print substr($1,1,16)}')"
  fi
}

cmd_arm() {
  local artifact='' task='' reply_file='' id real owner listening link session_error
  local -a listener=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --for)
        [ "$#" -ge 2 ] || usage
        task=$2
        shift 2
        ;;
      --agent-reply-file)
        [ "$#" -ge 2 ] || usage
        reply_file=$2
        shift 2
        ;;
      --*) usage ;;
      *)
        [ -z "$artifact" ] || usage
        artifact=$1
        shift
        ;;
    esac
  done
  [ -n "$artifact" ] || usage
  [ -z "$reply_file" ] || [ -n "$task" ] || usage
  command -v lavish-axi >/dev/null 2>&1 || die "lavish-axi is not installed"
  poll_retry_delay >/dev/null
  id=$(cmd_source_id "$artifact") || exit 1
  real=$(perl -MCwd=realpath -e '$p = realpath($ARGV[0]); defined($p) or exit 1; print "$p\n"' "$artifact" 2>/dev/null) \
    || die "cannot resolve the artifact path: $artifact"
  # Every poll routes through the board's saved session, which only opening the
  # board writes, so a never-opened board would be armed over a listener that
  # dies on its first lookup. Open it the way adoption does, never `--reopen`.
  # A session firstmate ended when it retired the board is saved but ended,
  # and a listener on it would see only `ended`; a plain open on the board's
  # own server resumes it. One the captain ended stays ended, and its listener
  # then delivers that ending round as before.
  if ! saved_session "$real" >/dev/null 2>&1 || [ "$(saved_session "$real" status 2>/dev/null)" = ended ]; then
    if saved_session "$real" >/dev/null 2>&1; then apply_session_host "$real" resume; fi
    lavish-axi "$real" >/dev/null 2>&1 || true
    session_error=$(saved_session "$real" 2>&1 >/dev/null) \
      || die "the board has no usable saved Lavish session even after opening it with lavish-axi (${session_error:-no reason given}), so no listener could reach it: $artifact"
  fi
  listener=("$SCRIPT_DIR/fm-procevent-lavish.sh" poll "$real")
  [ -z "$reply_file" ] || listener+=(--agent-reply-file "$reply_file")
  if [ -n "$task" ]; then
    FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-procevent.sh" register-task lavish "$id" "$task" -- \
      "${listener[@]}" || exit 1
  else
    # This adapter's own listener command, which runs the plain blocking form
    # with no --timeout-ms so completion is a server event, and absorbs only
    # the exact transient interruption.
    FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-procevent.sh" register lavish "$id" \
      -- "${listener[@]}" || exit 1
  fi
  # Registration is not a running listener. Readiness is the process-event
  # owner's evidence for this generation; a miss retires a source that never
  # started so arm does not leave it registered.
  listening=0
  FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-procevent.sh" ensure-listening "$id" || listening=$?
  if [ "$listening" -eq 3 ]; then
    printf 'still-listening: %s\n' "$id"
    printf 'artifact: %s\n' "$real"
    [ -z "$task" ] || printf 'owner-task: %s\n' "$task"
    printf 'note: an earlier listener is still live and serving this board; this registration takes effect only after the source is retired and armed again\n'
    exit 0
  fi
  if [ "$listening" -ne 0 ]; then
    owner=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-procevent.sh" list 2>/dev/null \
      | awk -v id="$id" '$1 == id { print $3; exit }')
    case "$owner" in
      live|orphaned|task:*/listening|task:*/round-open) ;;
      *) FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-procevent.sh" retire "$id" >/dev/null 2>&1 || true ;;
    esac
    exit 1
  fi
  printf 'armed: %s\n' "$id"
  printf 'artifact: %s\n' "$real"
  [ -z "$task" ] || printf 'owner-task: %s\n' "$task"
  link=$(saved_session "$real" url 2>/dev/null) && printf 'link: %s\n' "$(phone_link "$link")"
  return 0
}

# The server's own session listing, keyed on the canonical artifact path. Rows
# are `<file>,<status>,"<url>",<pending>`, and only a live session is `open`.
cmd_listed_open() {
  local artifact=${1-} real listing
  [ "$#" -eq 1 ] && [ -n "$artifact" ] || usage
  real=$(perl -MCwd=realpath -e '$p = realpath($ARGV[0]); defined($p) or exit 1; print "$p\n"' "$artifact" 2>/dev/null) \
    || return 1
  listing=$(lavish-axi 2>/dev/null) || return 1
  printf '%s\n' "$listing" | awk -v path="$real" '
    { line = $0; sub(/^[[:space:]]+/, "", line) }
    index(line, path ",") == 1 {
      rest = substr(line, length(path) + 2)
      split(rest, field, ",")
      if (field[1] == "open") { found = 1 }
    }
    END { exit found ? 0 : 1 }
  '
}

phone_link() {  # <url>
  local shown
  shown=$("$SCRIPT_DIR/fm-lavish-link.sh" "$1" 2>/dev/null) && [ -n "$shown" ] || shown=$1
  printf '%s\n' "$shown"
}

cmd_adopt() {
  local artifact real before after out status
  [ "$#" -ge 2 ] && [ "$1" = poll ] || usage
  artifact=$2
  command -v lavish-axi >/dev/null 2>&1 || die "lavish-axi is not installed"
  real=$(perl -MCwd=realpath -e '$p = realpath($ARGV[0]); defined($p) or exit 1; print "$p\n"' "$artifact" 2>/dev/null) \
    || die "the board artifact is gone: $artifact"
  [ -f "$real" ] || die "the board artifact is gone: $artifact"
  before=$(saved_session "$real" url 2>/dev/null) || before=''
  # Ask the server the board's saved session names, as poll and reply do.
  [ -z "$before" ] || apply_session_host "$real" resume
  if ! cmd_listed_open "$real"; then
    # A plain open resumes a session that is merely idle and refuses one the
    # captain ended from the browser; adoption never forces a reopen.
    out=$(lavish-axi "$real" 2>&1) || true
    if ! cmd_listed_open "$real"; then
      status=$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*status:[[:space:]]*//p' | head -1 | tr -d '"')
      if [ "$status" = user-ended ]; then
        printf 'the captain ended this board from the browser\n'
        exit 4
      fi
      die "the board's Lavish session is not open and could not be resumed (status ${status:-none})"
    fi
  fi
  after=$(saved_session "$real" url 2>/dev/null) || die "cannot read the board's Lavish session link"
  printf 'link: %s\n' "$(phone_link "$after")"
  if [ "$before" != "$after" ]; then
    if [ -n "$before" ]; then
      printf 'moved-from: %s\n' "$(phone_link "$before")"
    else
      printf 'moved-from: none\n'
    fi
  fi
}

cmd_deliver_reply() {
  [ "$#" -eq 4 ] && [ "$1" = poll ] && [ "$3" = --agent-reply-file ] || usage
  lavish_reply_compatible || exit 3
  apply_session_host "$2"
  post_lavish_reply "$2" "$4"
}

# End a board's Lavish session (a plain reopen still works) on the server its
# saved session names, so a board opened on another port is ended there.
cmd_end() {
  [ "$#" -eq 1 ] && [ -n "$1" ] || usage
  command -v lavish-axi >/dev/null 2>&1 || die "lavish-axi is not installed"
  # Already over (the captain ended it, or an earlier end): nothing to do.
  [ "$(saved_session "$1" status 2>/dev/null)" != ended ] || return 0
  apply_session_host "$1"
  lavish-axi end "$1"
}

cmd_retire() {
  local artifact=${1-} id
  [ -n "$artifact" ] || usage
  id=$(cmd_source_id "$artifact") || exit 1
  "$SCRIPT_DIR/fm-procevent.sh" retire "$id"
}

# The bounded quiet retry described in the header. The bound is a constant
# because it is a property of the transient response, not an operator choice;
# only the delay takes an override, so a test can exercise the real bound
# without waiting it out.
POLL_RETRY_LIMIT=12
POLL_RETRY_DELAY_DEFAULT=5
POLL_RETRY_DELAY_MIN=1
POLL_RETRY_DELAY_MAX=60
# Two interruption captures of one source this close together mean one relisten
# already met a server that kept cutting polls for a whole retry bound, so the
# second is announced. Each capture alone spends at least
# POLL_RETRY_LIMIT * POLL_RETRY_DELAY_DEFAULT seconds of quiet retries, so ten
# minutes spans a relistened repeat with room while two separate upgrades on
# different days never pair up.
POLL_INTERRUPTED_REPEAT_SECONDS=600
# How much of a response that opens with the interruption's two lines the poll
# filter holds before deciding; the help line lavish-axi appends is a few
# hundred bytes, and anything longer streams through as a genuine result.
POLL_INTERRUPTED_STAGE_BYTES=4096

# The one definition of the interruption payload: exit 0 when the whole file is
# the two exact lines, optionally followed by exactly one inline `help[N]:`
# suggestion line, 1 when it is anything else, and 2 when it cannot be read.
# Whitespace variants, a second help line, a content block, a message, and any
# other SERVER_ERROR are genuine results this adapter must never swallow.
interrupted_payload() {  # <file>
  perl -e '
    use strict;
    use warnings;
    open my $fh, "<", $ARGV[0] or exit 2;
    binmode $fh;
    local $/;
    my $bytes = <$fh>;
    defined $bytes or $bytes = "";
    close $fh or exit 2;
    exit($bytes =~ /\Aerror: Lavish Editor poll response was interrupted\ncode: SERVER_ERROR\n(?:help\[[0-9]+\]: [^\n]+\n)?\z/ ? 0 : 1);
  ' "$1"
}

# The one definition of the listener-active payload: exit 0 when the whole file
# is one `error:` line, the exact `code: LISTENER_ACTIVE` line, and at most one
# inline `help[N]:` suggestion line, 1 when it is anything else, and 2 when it
# cannot be read. Only the typed code is matched, never the human message; any
# further line, such as a content block, makes it a result that is announced.
listener_active_payload() {  # <file>
  perl -e '
    use strict;
    use warnings;
    open my $fh, "<", $ARGV[0] or exit 2;
    binmode $fh;
    local $/;
    my $bytes = <$fh>;
    defined $bytes or $bytes = "";
    close $fh or exit 2;
    exit($bytes =~ /\Aerror: [^\n]+\ncode: LISTENER_ACTIVE\n(?:help\[[0-9]+\]: [^\n]+\n)?\z/ ? 0 : 1);
  ' "$1"
}

# Stage a poll response that may be the interruption and stream anything that
# provably is not. Exit 10 when the whole response is held in <response-file>
# and nothing was printed, so the caller can test it with interrupted_payload;
# exit 0 once the response has streamed through to stdout.
# Run as `perl -e "$POLL_RESPONSE_FILTER" <response-file> <cap>` straight in the
# poll pipeline, so bash execs perl in the pipeline's child; a shell function
# there would keep an extra bash process alive beside every board's poll.
# shellcheck disable=SC2016 # Perl owns every $ expression in this literal program.
POLL_RESPONSE_FILTER='
    use strict;
    use warnings;
    my ($stage, $cap) = @ARGV;
    my $expected = "error: Lavish Editor poll response was interrupted\ncode: SERVER_ERROR\n";
    open my $staged, ">", $stage or exit 2;
    binmode STDIN;
    binmode STDOUT;
    binmode $staged;
    my ($candidate, $streaming) = ("", 0);
    sub write_all {
      my ($handle, $bytes) = @_;
      my $offset = 0;
      while ($offset < length $bytes) {
        my $written = syswrite $handle, $bytes, length($bytes) - $offset, $offset;
        exit 2 unless defined $written;
        $offset += $written;
      }
    }
    while (1) {
      my $count = sysread STDIN, my $chunk, 65536;
      exit 2 unless defined $count;
      last if $count == 0;
      my $offset = 0;
      while ($offset < $count) {
        if ($streaming) {
          write_all(*STDOUT, substr($chunk, $offset));
          last;
        }
        # Hold only the two exact lines until they match, so a response that
        # is not the interruption streams after at most that many bytes; only
        # a response that opens with them may be held up to the cap.
        my $limit = length($candidate) < length($expected) ? length($expected) : $cap + 1;
        my $take = $limit - length($candidate);
        $take = $count - $offset if $take > $count - $offset;
        my $piece = substr($chunk, $offset, $take);
        $offset += $take;
        $candidate .= $piece;
        write_all($staged, $piece);
        my $possible = length($candidate) <= length($expected)
          ? substr($expected, 0, length($candidate)) eq $candidate
          : substr($candidate, 0, length($expected)) eq $expected && length($candidate) <= $cap;
        if (!$possible) {
          write_all(*STDOUT, $candidate);
          $streaming = 1;
        }
      }
    }
    exit 10 unless $streaming;
'

# Minimum seconds between retry attempt starts. FM_LAVISH_POLL_RETRY_DELAY is a
# bounded test override; a malformed or out-of-range value is refused rather than quietly
# rounded, because silently changing a retry cadence is how a bound stops
# meaning anything.
poll_retry_delay() {
  local delay=${FM_LAVISH_POLL_RETRY_DELAY-}
  if [ -z "$delay" ]; then
    printf '%s\n' "$POLL_RETRY_DELAY_DEFAULT"
    return 0
  fi
  case "$delay" in
    *[!0-9]*) die "FM_LAVISH_POLL_RETRY_DELAY must be whole seconds from $POLL_RETRY_DELAY_MIN to $POLL_RETRY_DELAY_MAX: $delay" ;;
  esac
  [ "$delay" -ge "$POLL_RETRY_DELAY_MIN" ] && [ "$delay" -le "$POLL_RETRY_DELAY_MAX" ] \
    || die "FM_LAVISH_POLL_RETRY_DELAY must be whole seconds from $POLL_RETRY_DELAY_MIN to $POLL_RETRY_DELAY_MAX: $delay"
  printf '%s\n' "$delay"
}

poll_iteration_started() {
  perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e \
    'printf "%.6f\\n", clock_gettime(CLOCK_MONOTONIC)'
}

poll_iteration_floor_wait() {
  perl -MTime::HiRes=clock_gettime,sleep,CLOCK_MONOTONIC -e '
    my ($started, $floor) = @ARGV;
    my $remaining = $floor - (clock_gettime(CLOCK_MONOTONIC) - $started);
    sleep($remaining) if $remaining > 0;
  ' "$1" "$2"
}

cmd_poll() {
  local artifact=${1-} delay attempt=0 response cleanup_command rc filter_rc iteration_started interrupted
  local pipeline_status reply_file=''
  local reply_text='' reply_pending=0
  [ -n "$artifact" ] || usage
  if [ "$#" -eq 3 ] && [ "${2-}" = --agent-reply-file ]; then
    reply_file=$3
  elif [ "$#" -ne 1 ]; then
    usage
  fi
  command -v lavish-axi >/dev/null 2>&1 || die "lavish-axi is not installed"
  delay=$(poll_retry_delay) || exit 1
  response=$(mktemp "${TMPDIR:-/tmp}/fm-lavish-poll.XXXXXX") || die "cannot stage the poll response"
  printf -v cleanup_command 'rm -f -- %q' "$response"
  # shellcheck disable=SC2064 # $cleanup_command must expand now, while the staged path is still set.
  trap "$cleanup_command" EXIT
  # Retirement stops this listener by signalling its process group, and bash runs
  # no EXIT trap for an uncaught signal, so each one cleans up the staged
  # response and then re-raises itself with the default disposition, leaving the
  # process dying exactly as the runner expects.
  local signal
  for signal in INT TERM HUP; do
    # shellcheck disable=SC2064 # Same reason: expand now, while both are set.
    trap "$cleanup_command; trap - $signal; kill -$signal $$$FM_TRAP_SUBST_CLOSE" "$signal"
  done
  while :; do
    iteration_started=$(poll_iteration_started) || die "cannot start the poll rate governor"
    [ -f "$artifact" ] && [ ! -L "$artifact" ] && [ -r "$artifact" ] \
      || die "artifact is no longer a readable file: $artifact"
    apply_session_host "$artifact"
    # Newer Lavish builds expose a one-shot reply command whose success is the
    # server's acceptance receipt. Consume the staged file only after that
    # confirmation; older compatible builds retain the published poll reply
    # behavior and its best-effort delivery boundary.
    if [ -f "$reply_file" ] && [ ! -L "$reply_file" ]; then
      if lavish_reply_compatible; then
        post_lavish_reply "$artifact" "$reply_file"
        rm -f -- "$reply_file" || die "cannot consume agent reply file: $reply_file"
      else
        reply_text=$(cat -- "$reply_file") \
          || die "cannot read agent reply file: $reply_file"
        rm -f -- "$reply_file" || die "cannot consume agent reply file: $reply_file"
        reply_pending=1
      fi
    fi
    if [ "$reply_pending" -eq 1 ]; then
      lavish-axi poll "$artifact" --agent-reply "$reply_text" \
        | perl -e "$POLL_RESPONSE_FILTER" "$response" "$POLL_INTERRUPTED_STAGE_BYTES"
    else
      lavish-axi poll "$artifact" \
        | perl -e "$POLL_RESPONSE_FILTER" "$response" "$POLL_INTERRUPTED_STAGE_BYTES"
    fi
    pipeline_status=("${PIPESTATUS[@]}")
    reply_pending=0
    rc=${pipeline_status[0]}
    filter_rc=${pipeline_status[1]}
    case "$filter_rc" in
      0) break ;;
      10)
        interrupted=0
        interrupted_payload "$response" || interrupted=$?
        case "$interrupted" in
          0) ;;
          1) cat -- "$response"; break ;;
          *) die "cannot classify the poll response" ;;
        esac
        if [ "$attempt" -lt "$POLL_RETRY_LIMIT" ]; then
          attempt=$((attempt + 1))
          poll_iteration_floor_wait "$iteration_started" "$delay" \
            || die "cannot enforce the poll rate governor"
        else
          cat -- "$response"
          break
        fi
        ;;
      *) die "cannot classify the poll response" ;;
    esac
  done
  return "$rc"
}

# Read one field of the response's leading `session:` block. Those fields are
# INDENTED, so each is read as the first indented match inside that block rather
# than an anchored whole-line match; anchoring on "^status:" silently never
# matches and treats every ended review as feedback. Confining the read to the
# leading block is also what stops prompt payload text from forging a session
# field. <field> is a fixed field name supplied by this adapter, never by input.
session_field() {  # <result-file> <field>
  awk -v field="$2" '
    $0 == "session:" { in_s=1; next }
    in_s && $0 !~ /^[[:space:]]/ { exit }
    in_s && $0 ~ "^[[:space:]]+" field ":[[:space:]]*[A-Za-z_]+[[:space:]]*$" {
      sub("^[[:space:]]+" field ":[[:space:]]*", ""); sub(/[[:space:]]*$/, ""); print; exit }
  ' "$1"
}

# Classify a completed result into a lifecycle state for the handler.
cmd_classify() {
  local file=${1-} status error_code error_message
  [ -n "$file" ] || usage
  [ -f "$file" ] || die "result file does not exist: $file"
  status=$(session_field "$file" status)
  case "$status" in
    feedback)            printf 'feedback\n'; return 0 ;;
    ended)               printf 'ended\n'; return 0 ;;
    waiting)             printf 'waiting\n'; return 0 ;;
    browser_disconnected) printf 'disconnected\n'; return 0 ;;
  esac
  if interrupted_payload "$file"; then
    printf 'interrupted\n'
    return 0
  fi
  if listener_active_payload "$file"; then
    printf 'listener-active\n'
    return 0
  fi
  error_message=$(awk 'NR == 1 && /^error:[[:space:]]*/ { sub(/^error:[[:space:]]*/, ""); print }' "$file")
  error_code=$(awk '
    NR == 1 && /^error:[[:space:]]*/ { in_error=1; next }
    in_error && /^code:[[:space:]]*[A-Z_]+[[:space:]]*$/ {
      sub(/^code:[[:space:]]*/, ""); sub(/[[:space:]]*$/, ""); print; exit }
    in_error { exit }
  ' "$file")
  if [ "$error_code" = NOT_FOUND ] || [[ "$error_message" == "No active Lavish Editor session"* ]]; then
    printf 'missing\n'
  else
    printf 'unknown\n'
  fi
}

# Whether a captured result ends this source, for the generic runner's automatic
# retirement. Lavish's notion of "ended" lives here and nowhere else: an ended
# session produces nothing further, a missing session has nothing left to
# produce, and the published poll delivers the final feedback of a `Send & End`
# review marked with session_ended and returns only empty ended sessions after
# it. Anything else - including an unreadable result - keeps the source armed.
cmd_terminal() {
  local file=${1-}
  [ -n "$file" ] || usage
  [ -f "$file" ] || die "result file does not exist: $file"
  case "$(cmd_classify "$file")" in
    ended|missing) return 0 ;;
  esac
  case "$(session_field "$file" session_ended)" in
    true|True|TRUE) return 0 ;;
  esac
  return 1
}

# Print the shared result parser described in its own leading comment, for
# prepending to a command's perl program.
lavish_result_parser() {
  cat <<'PERL'
use strict; use warnings;
# The one reader of a captured result's queued-content block, shared by `read`,
# `answers`, and `reconciles` so the two emission forms are parsed in exactly one
# place. lavish-axi encodes its response as TOON and picks the form itself:
#
#   table form, when every item carries the same scalar fields:
#     prompts[N]{uid,prompt,selector,tag,text}:
#       "1","a comment",div#a,div,"Element text"
#   list form, when items differ, for example when some carry a nested
#   `target` object or an `attachments` table:
#     prompts[N]:
#       - uid: "1"
#         prompt: "a comment"
#         target:
#           type: table-cell
#
# Only a column-zero header opens a block, and the block is the indented lines
# that follow it. Every captain-supplied value is a single encoded line, so an
# item or field boundary is only ever an indentation the encoder wrote: in list
# form an item starts at the first item's hyphen indent, its own fields sit one
# indent deeper, and anything deeper still is skipped only beneath a field that
# opened a nested object or array. Only an item's own scalar fields are
# returned. A line or item the parser cannot fully account for is counted as
# malformed rather than dropped, and a column-zero line that names the block
# but is not a recognized header makes the whole result malformed, so a form
# this reader does not know can never look like a complete, empty result.
#
# lavish_result(<path>, <block-name-regex>) returns
# (form, declared, [item hashes], malformed), with form one of none, table,
# list, or unrecognized.
sub lavish_unescape {
  my ($v) = @_;
  $v =~ s/\\(.)/$1 eq "n" ? "\n" : $1 eq "t" ? "\t" : $1 eq "r" ? "\r" : $1/ge;
  return $v;
}
sub lavish_table_rows {
  my ($fields, $rows) = @_;
  my (@items, $malformed);
  $malformed = 0;
  for my $row (@$rows) {
    $row =~ s/^\s+//;
    my @vals;
    while (length $row) {
      if ($row =~ s/^"((?:[^"\\]|\\.)*)"//) {
        push @vals, $1;
      } else {
        $row =~ s/^([^,]*)//;
        push @vals, $1;
      }
      last unless $row =~ s/^,//;
    }
    # An unquoted prompt or text value may carry commas; rejoin the surplus
    # into that one field rather than shifting every later column.
    if (@vals > @$fields) {
      my ($preserve) = grep { $fields->[$_] eq "prompt" } 0 .. $#$fields;
      ($preserve) = grep { $fields->[$_] eq "text" } 0 .. $#$fields unless defined $preserve;
      if (defined $preserve) {
        my $count = @vals - @$fields + 1;
        my @parts = splice @vals, $preserve, $count;
        splice @vals, $preserve, 0, join(",", @parts);
      }
    }
    if (@vals != @$fields) {
      $malformed++;
      next;
    }
    my %f;
    $f{$fields->[$_]} = lavish_unescape($vals[$_]) for 0 .. $#$fields;
    push @items, \%f;
  }
  return (\@items, $malformed);
}
sub lavish_list_items {
  my ($lines) = @_;
  my (@items, $unit, $cur, $bad, $nested, %keys);
  my ($malformed, $stray) = (0, 0);
  my $finish = sub {
    return unless $cur;
    if ($bad || !%$cur) { $malformed++ } else { push @items, $cur }
    ($cur, $bad, $nested) = (undef, 0, 0);
  };
  my $field = sub {
    my ($s) = @_;
    my $key;
    if ($s =~ s/^"((?:[^"\\]|\\.)*)"//) {
      $key = lavish_unescape($1);
    } elsif ($s =~ s/^([A-Za-z_][A-Za-z0-9_.]*)//) {
      $key = $1;
    } else {
      $bad = 1;
      return;
    }
    $bad = 1 if $keys{$key}++;
    $nested = 0;
    if ($s =~ /^(?::|\[\d+\](?:\{[^}]*\})?:)\s*$/) {
      $nested = 1;
    } elsif ($s =~ /^\[\d+\]: /) {
      # An inline primitive array is not an item field this adapter reads.
    } elsif ($s =~ /^: (.*)$/) {
      my $v = $1;
      if ($v =~ /^"/) {
        if ($v =~ /^"((?:[^"\\]|\\.)*)"\s*$/) {
          $cur->{$key} = lavish_unescape($1);
        } else {
          $bad = 1;
        }
      } else {
        $v =~ s/\s+$//;
        $cur->{$key} = $v;
      }
    } else {
      $bad = 1;
    }
  };
  for my $line (@$lines) {
    $line =~ /^( *)(.*)$/s;
    my ($ind, $rest) = (length $1, $2);
    $unit = $ind if !defined($unit) && $ind > 0 && $rest =~ /^-(?: |$)/;
    if (defined($unit) && $ind == $unit && $rest =~ /^-(?: (.*))?$/s) {
      my $first = $1;
      $finish->();
      ($cur, $bad, $nested) = ({}, 0, 0);
      %keys = ();
      if (defined $first) { $field->($first) } else { $bad = 1 }
    } elsif ($cur && $ind == 2 * $unit) {
      $field->($rest);
    } elsif ($cur && $nested && $ind > 2 * $unit) {
      next;
    } elsif ($cur) {
      $bad = 1;
    } else {
      $stray = 1;
    }
  }
  $finish->();
  return (\@items, $malformed + $stray);
}
sub lavish_result {
  my ($path, $names) = @_;
  open my $fh, "<", $path or return;
  my ($form, $want, @fields, @body) = ("none", 0);
  while (my $line = <$fh>) {
    chomp $line;
    if ($form eq "none") {
      next unless $line =~ /^(?:$names)/;
      if ($line =~ /^(?:$names)\[(\d+)\]\{([^}]*)\}:\s*$/) {
        ($form, $want, @fields) = ("table", $1, split /,/, $2);
      } elsif ($line =~ /^(?:$names)\[(\d+)\]:\s*$/) {
        ($form, $want) = ("list", $1);
      } else {
        $form = "unrecognized";
        $want = $1 if $line =~ /^(?:$names)\[(\d+)\]/;
        last;
      }
      next;
    }
    last unless $line =~ /^\s/;
    last if $form eq "table" && @body >= $want;
    push @body, $line;
  }
  close $fh;
  return ($form, $want, [], 1) if $form eq "unrecognized";
  return ($form, $want, [], 0) if $form eq "none";
  my ($items, $malformed) = $form eq "table"
    ? lavish_table_rows(\@fields, \@body)
    : lavish_list_items(\@body);
  return ($form, $want, $items, $malformed);
}
PERL
}

# Whether a completed result carries any queued content block at all. The
# published response frames content as a top-level `prompts[N]{...}:` or
# `feedback[N]{...}:` table header, or a `prompts[N]:` list header, whose items
# are INDENTED, so this anchors on column zero: an indented payload line is captain-supplied text and must never be able
# to forge - or, here, to hide behind - a content header. Any recognized block
# is content regardless of its declared count, while a malformed top-level
# prompts or feedback header makes the result indeterminate.
#
# 0 = content present, 1 = provably no content, anything else = the check did
# not complete. The caller must distinguish those three, because "the check
# failed" is never proof that nothing was said.
result_has_queued_content() {  # <result-file>
  awk '
    /^(prompts|feedback)\[[0-9]+\](\{[^}]*\})?:[[:space:]]*$/ {
      verdict = "present"
      exit
    }
    /^(prompts|feedback)/ {
      verdict = "indeterminate"
      exit
    }
    END {
      if (verdict == "present") exit 0
      if (verdict == "indeterminate") exit 2
      exit 1
    }
  ' "$1"
}

# Whether an interrupted capture follows another interruption of the same
# source captured at most POLL_INTERRUPTED_REPEAT_SECONDS earlier - the bound on
# the one quiet re-arm described in the header. The predecessor is the capture
# with the previous sequence beside this one, so the verdict is read from the
# durable captures alone and stays the same on every reconcile. A predecessor
# that cannot be read, or is an interruption whose capture time cannot be read,
# counts as a repeat, so an uncertain bound announces rather than staying quiet.
interruption_repeats() {  # <result-file>
  local file=$1 base seq previous status=0
  case "$file" in *.result) ;; *) return 1 ;; esac
  base=${file%.result}
  seq=${base##*.}
  case "$seq" in ''|*[!0-9]*) return 1 ;; esac
  [ "$((10#$seq))" -gt 1 ] || return 1
  previous="${base%.*}.$((10#$seq - 1)).result"
  [ -f "$previous" ] && [ ! -L "$previous" ] || return 1
  interrupted_payload "$previous" || status=$?
  case "$status" in
    0) ;;
    1) return 1 ;;
    *) return 0 ;;
  esac
  perl -e '
    my ($previous, $current, $window) = @ARGV;
    my $then = (stat $previous)[9];
    my $now = (stat $current)[9];
    exit 0 unless defined($then) && defined($now);
    exit($now - $then > $window ? 1 : 0);
  ' "$previous" "$file" "$POLL_INTERRUPTED_REPEAT_SECONDS"
}

# Whether a captured result is a routine no-op the runner should record without
# announcing, for the generic runner's silence seam. Lavish's notion of "nothing
# was said" lives here and nowhere else: an ended session carrying no queued
# content block is a board the captain closed without saying anything, a
# disconnected window carries no answer, an isolated interruption is the
# server restarting under the listener, and a listener-active refusal is a
# second poll the server turned away while another one holds the board; the
# handler learns nothing from being told. Anything else - a real answer, a
# missing or waiting session, a repeated interruption, an unreadable result -
# is announced.
cmd_silent() {
  local file=${1-} content_rc lifecycle
  [ -n "$file" ] || usage
  [ -f "$file" ] && [ ! -L "$file" ] || die "result file does not exist: $file"
  lifecycle=$(cmd_classify "$file")
  case "$lifecycle" in disconnected|listener-active) return 0 ;; esac
  if [ "$lifecycle" = interrupted ]; then
    interruption_repeats "$file" && return 1
    return 0
  fi
  [ "$lifecycle" = ended ] || return 1
  result_has_queued_content "$file"
  content_rc=$?
  # Only a completed check that proved the result carries nothing declares
  # silence; a check that could not complete announces, like every other
  # uncertainty here.
  [ "$content_rc" -eq 1 ]
}

# Whether the runner should keep this source's claim and poll again after the
# result it names in FM_PROCEVENT_RELISTEN_RESULT. Only a silent interruption
# re-arms in place, which is what makes the restarted server's next poll start
# at once; its own bound is the repeat rule in `silent`. A call with no named
# result - the runner's empty-wait path - keeps the default of one poll.
cmd_relisten() {
  local file=${FM_PROCEVENT_RELISTEN_RESULT-}
  [ "$#" -eq 0 ] || usage
  [ -n "$file" ] && [ -f "$file" ] && [ ! -L "$file" ] || return 1
  [ "$(cmd_classify "$file")" = interrupted ] || return 1
  cmd_silent "$file"
}

# Print `key<TAB>answer<TAB>label[<TAB>mode]` for each non-reconcile structured choice the
# captain submitted in a captured result; the optional mode column relays the
# card's declared close mode (`done` or `release`), or `until=<date>` for a
# deferral, to the keyed-answer intake.
# Items come from the shared result parser above, in either emission form, and
# only items whose `tag` field is `choice` are read.
# The header owns the partial-output and failure contract.
# A freeform `message` row is captain prose and is deliberately never a
# source of decision keys. A row that does not carry both a slug-shaped `question`
# and the versioned `selection` and `note` fields inside its `Context data:` block
# is skipped.
# The question cap is 128 so any task id fits, including the long legacy
# `<origin>-decision-<key>` identities pre-collapse decks still carry; the
# security property is the slug SHAPE, which is unchanged.
cmd_choice_rows() {
  local selection=$1 file=${2-}
  [ -n "$file" ] || usage
  [ -f "$file" ] && [ ! -L "$file" ] || die "result file does not exist: $file"
  perl -MJSON::PP -e "$(lavish_result_parser)"'
    use strict; use warnings;
    my ($selection, $path) = @ARGV;
    my ($form, $want, $items, $malformed) = lavish_result($path, "prompts");
    defined $form or exit 1;
    my %seen;
    my @choices;
    for my $item (@$items) {
      my %f = %$item;
      next unless defined $f{tag} && $f{tag} eq "choice";
      my $prompt = $f{prompt};
      next unless defined $prompt && $prompt =~ /Context data:\s*(\{.*\})/s;
      my $ctx = $1;
      my $data = eval { decode_json($ctx) };
      next unless ref($data) eq "HASH";
      next unless defined($data->{schema}) && !ref($data->{schema})
        && $data->{schema} eq "fm-bearings-answer.v1";
      my $key = $data->{question};
      my $selected = exists $data->{action} ? "" : $data->{selection};
      my $note = $data->{note};
      my $item_mode;
      next if !defined($key) || ref($key) || !defined($selected) || ref($selected)
        || !defined($note) || ref($note);
      next unless length($note) <= 512;
      # A later pick on the same item replaces an earlier one even when
      # firstmate, not the intake, routes it, so a superseded close or
      # deferral is never fed.
      my $supersede = sub {
        return unless $key =~ /\A[A-Za-z0-9._-]{1,128}\z/ && defined $seen{$key};
        $choices[$seen{$key}] = undef;
        delete $seen{$key};
      };
      my $deferral = sub {
        my $until = $data->{until};
        return undef if !defined($until) || ref($until) || $until !~ /\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/;
        return "until=$until";
      };
      if (exists $data->{action}) {
        # An inbox item answer feeds the intake only when it closes or
        # defers a captain hold (header).
        my $action = $data->{action};
        my $effect = $data->{effect};
        next if !defined($action) || ref($action) || !length($action);
        next unless $action =~ /\A[A-Za-z0-9._-]{1,128}\z/;
        if (defined($data->{group}) && !ref($data->{group}) && $data->{group} eq "blocking") {
          $supersede->();
          next;
        }
        if (!defined($effect) || ref($effect)) { $supersede->(); next; }
        if ($effect eq "hold-until") {
          $item_mode = $deferral->();
          if (!defined $item_mode) { $supersede->(); next; }
        } elsif ($effect ne "close") {
          $supersede->();
          next;
        }
        $selected = $action;
      } else {
        next unless $selected =~ /\A[A-Za-z0-9._-]{1,128}\z/;
        if (exists $data->{until}) {
          $item_mode = $deferral->();
          if (!defined $item_mode) { $supersede->(); next; }
        }
      }
      next unless $key =~ /\A[A-Za-z0-9._-]{1,128}\z/;
      my $mode = "";
      if (exists $data->{close}) {
        next if !defined($data->{close}) || ref($data->{close})
          || ($data->{close} ne "done" && $data->{close} ne "release");
        $mode = $data->{close};
      }
      $mode = $item_mode if defined $item_mode;
      my $label = defined $f{text} ? $f{text} : "";
      s/[\x00-\x1f\x7f]/ /g for ($selected, $note, $label);
      $label = substr($label, 0, 512);
      if (defined $seen{$key}) { $choices[$seen{$key}] = undef }
      $seen{$key} = scalar @choices;
      push @choices, {
        key => $key, selection => $selected, note => $note,
        label => $label, mode => $mode
      };
    }
    for my $choice (grep { defined } @choices) {
      if ($selection eq "reconciles") {
        if ($choice->{selection} eq "reconcile") {
          print length($choice->{note})
            ? "$choice->{key}\t$choice->{note}\n"
            : "$choice->{key}\n";
        }
        next;
      }
      next if $choice->{selection} eq "reconcile";
      print length $choice->{mode}
        ? "$choice->{key}\t$choice->{selection}\t$choice->{label}\t$choice->{mode}\n"
        : "$choice->{key}\t$choice->{selection}\t$choice->{label}\n";
    }
    if ($malformed || @$items != $want) {
      print STDERR "error: the result is not fully accounted for: declared $want, parsed ",
        scalar(@$items), ", malformed $malformed\n";
      exit 3;
    }
  ' "$selection" "$file"
}

cmd_answers() { cmd_choice_rows answers "$@"; }
cmd_reconciles() { cmd_choice_rows reconciles "$@"; }

# Present one already-captured result for a handler. Body lines are prefixed
# so a captain-supplied string cannot forge a section label. A freeform message
# is printed before the count line and before any annotation, because that is
# the field a truncated grep of the raw capture historically dropped.
# A non-choice annotation that carries a freeform `prompt` prints that comment
# as its own field; a selector must not hide the typed words, even when the
# comment matches the captured element text. Choice rows keep Context data
# out of that field. A pure annotation has no prompt.
cmd_read() {
  local file=${1-} lifecycle session_ended
  [ -n "$file" ] || usage
  [ -f "$file" ] && [ ! -L "$file" ] || die "result file does not exist: $file"
  lifecycle=$(cmd_classify "$file")
  session_ended=$(session_field "$file" session_ended)
  perl -MJSON::PP -e "$(lavish_result_parser)"'
    use strict; use warnings;
    my ($path, $lifecycle, $session_ended) = @ARGV;
    my ($form, $want, $items, $malformed) = lavish_result($path, "prompts|feedback");
    defined $form or exit 1;
    my @parsed = @$items;
    my $presented = scalar @parsed;
    my $complete = ($presented == $want && !$malformed) ? "yes" : "no";
    my @messages;
    my @annotations;
    for my $f (@parsed) {
      my $tag = defined $f->{tag} ? $f->{tag} : "";
      if ($tag eq "message") {
        push @messages, $f;
      } else {
        push @annotations, $f;
      }
    }
    sub emit_body {
      my ($text) = @_;
      $text = "" unless defined $text;
      $text =~ s/\r\n/\n/g;
      $text =~ s/\r/\n/g;
      my @lines = split /\n/, $text, -1;
      pop @lines if @lines && $lines[-1] eq "";
      return if !@lines || (@lines == 1 && $lines[0] eq "");
      print "| $_\n" for @lines;
    }
    # A bearings board answer, read from its own versioned context. Every
    # captain-supplied value is a prefixed body line; the route line is the
    # adapter classification and matches what the answers command feeds.
    sub emit_board_answer {
      my ($prompt) = @_;
      return unless defined $prompt && $prompt =~ /Context data:\s*(\{.*\})/s;
      my $data = eval { decode_json($1) };
      return unless ref($data) eq "HASH" && defined($data->{schema}) && !ref($data->{schema})
        && $data->{schema} eq "fm-bearings-answer.v1";
      my $str = sub { my $v = shift; defined($v) && !ref($v) ? $v : "" };
      my $item = exists $data->{action};
      my $pick = $item ? $str->($data->{action}) : $str->($data->{selection});
      my $effect = $str->($data->{effect});
      my $route;
      if (!length $pick) {
        $route = "captain instruction: his note alone, never a closure, release or re-hold";
      } elsif (!$item && $pick eq "reconcile") {
        $route = "reconcile request";
      } elsif (!$item && exists $data->{until}) {
        $route = $str->($data->{until}) =~ /\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/
          ? "keyed intake (re-holds until the date)"
          : "firstmate: later with no usable date; nothing was fed";
      } elsif (!$item && $pick eq "later") {
        $route = "firstmate: later with no date; the intake refuses it, so defer it yourself";
      } elsif (!$item) {
        $route = "keyed intake (records the pick)";
      } elsif ($str->($data->{group}) eq "blocking") {
        $route = "firstmate: $effect for the blocked worker";
      } elsif ($effect eq "prune") {
        $route = "firstmate: prune (bin/fm-backlog-prune.sh apply <question> <pick> [values.picked]); nothing was fed";
      } elsif ($effect eq "batch-answer") {
        $route = "firstmate: answer-batch <batch> (with --release when close is release); nothing was fed";
      } elsif ($effect eq "batch-recommended") {
        $route = "firstmate: answer-batch <batch> --recommended; nothing was fed";
      } elsif ($effect eq "batch-defer") {
        $route = "firstmate: defer-batch <batch> --until <until>; nothing was fed";
      } elsif ($effect eq "batch-pick") {
        $route = "firstmate: answer each id in values.picked; nothing was fed";
      } elsif ($effect eq "close") {
        $route = "keyed intake (records the pick and closes)";
      } elsif ($effect eq "hold-until" && $str->($data->{until}) =~ /\A\d{4}-\d{2}-\d{2}\z/) {
        $route = "keyed intake (re-holds until the date)";
      } elsif ($effect eq "hold-until") {
        $route = "firstmate: hold-until with no usable date; nothing was fed";
      } elsif ($effect eq "remind-at") {
        $route = "firstmate: remind-at (defer to that day and bring it back at that time)";
      } else {
        $route = "firstmate: $effect";
      }
      print "BOARD ANSWER\n";
      print "question:\n"; emit_body($str->($data->{question}));
      print "kind: ", ($item ? "inbox item" : "card"), "\n";
      print "pick:\n"; emit_body(length $pick ? $pick : "(note only)");
      if (!$item && defined $data->{until} && !ref $data->{until}) {
        print "until:\n"; emit_body($data->{until});
      }
      if ($item) {
        print "effect:\n"; emit_body($effect);
        print "group:\n"; emit_body($str->($data->{group}));
        for my $k (qw(batch until at brief close)) {
          next unless defined $data->{$k} && !ref $data->{$k};
          print "$k:\n"; emit_body($data->{$k});
        }
        my $values = ref($data->{values}) eq "HASH" ? $data->{values} : {};
        print "values:\n";
        emit_body(join("\n", map { "$_=" . $str->($values->{$_}) } sort keys %$values));
      }
      print "note:\n"; emit_body($str->($data->{note}));
      print "route: $route\n";
      print "END BOARD ANSWER\n";
    }
    my $ended = $session_ended =~ /^(?:true|True|TRUE)$/;
    if (@messages) {
      my $message_label = $ended ? "SESSION-ENDING MESSAGE" : "CAPTAIN MESSAGE";
      print "$message_label\n";
      for my $i (0 .. $#messages) {
        print "$message_label PART ", ($i + 1), " of ", scalar(@messages), "\n" if @messages > 1;
        my $body = defined $messages[$i]{prompt} && length $messages[$i]{prompt}
          ? $messages[$i]{prompt}
          : (defined $messages[$i]{text} ? $messages[$i]{text} : "");
        emit_body($body);
      }
      print "END $message_label\n";
    } else {
      print "SESSION-ENDING MESSAGE: (none)\n";
    }
    print "\n";
    print "declared_items: $want\n";
    print "presented_items: $presented\n";
    print "malformed_items: $malformed\n";
    print "complete: $complete\n";
    print "lifecycle: $lifecycle\n";
    print "session_ended: ", (length $session_ended ? $session_ended : "(unset)"), "\n";
    print "annotation_count: ", scalar(@annotations), "\n";
    my $message_count_key = $ended ? "session_ending_message_count" : "captain_message_count";
    print "$message_count_key: ", scalar(@messages), "\n";
    print "\n";
    if (@annotations) {
      print "ANNOTATIONS\n";
      my $n = 0;
      for my $f (@annotations) {
        $n++;
        my $uid = defined $f->{uid} ? $f->{uid} : "";
        my $selector = defined $f->{selector} ? $f->{selector} : "";
        my $tag = defined $f->{tag} ? $f->{tag} : "";
        print "ANNOTATION $n of ", scalar(@annotations), "\n";
        print "element_uid: $uid\n";
        print "element_selector: $selector\n";
        print "tag: $tag\n";
        print "text:\n";
        my $elem = defined $f->{text} ? $f->{text} : "";
        my $comment = defined $f->{prompt} ? $f->{prompt} : "";
        my $body = length $elem ? $elem : $comment;
        emit_body($body);
        if ($tag ne "choice" && length $comment) {
          print "prompt:\n";
          emit_body($comment);
        }
        emit_board_answer($comment) if $tag eq "choice";
      }
      print "END ANNOTATIONS\n";
    } else {
      print "ANNOTATIONS: (none)\n";
    }
    print "END LAVISH RESULT ($presented of $want)\n";
  ' "$file" "$lifecycle" "$session_ended"
}

case "${1-}" in
  arm)       shift; cmd_arm "$@" ;;
  retire)    shift; cmd_retire "$@" ;;
  end)       shift; cmd_end "$@" ;;
  poll)      shift; cmd_poll "$@" ;;
  deliver-reply) shift; cmd_deliver_reply "$@" ;;
  adopt)     shift; cmd_adopt "$@" ;;
  listed-open) shift; cmd_listed_open "$@" ;;
  source-id) shift; cmd_source_id "$@" ;;
  classify)  shift; cmd_classify "$@" ;;
  terminal)  shift; cmd_terminal "$@" ;;
  silent)    shift; cmd_silent "$@" ;;
  relisten)  shift; cmd_relisten "$@" ;;
  answers)   shift; cmd_answers "$@" ;;
  reconciles) shift; cmd_reconciles "$@" ;;
  read)      shift; cmd_read "$@" ;;
  ''|-h|--help|help) usage ;;
  *) die "unknown command: $1" ;;
esac

# shellcheck shell=bash
# fm-backlog-read-lib.sh - the one read seam for scripts that parse this
# home's backlog file, and the one translation between a Fleet Tasks captain
# call's options_json and the reason prefix firstmate's captain holds carry.
# Usage: . bin/fm-tasks-axi-lib.sh; . bin/fm-backlog-transition-lib.sh;
#        . bin/fm-backlog-read-lib.sh
#
# fm_backlog_read_file <data-dir> <cache-dir> [<markdown-path>]
#   Prints the path of a markdown backlog to read, chosen by the home's
#   tasks-axi backend (bin/fm-tasks-axi-lib.sh fm_tasks_axi_backend, the one
#   switch; markdown is the default). Unless that backend resolves to
#   fleet-tasks it prints <markdown-path> (default <data-dir>/backlog.md)
#   exactly as given, whether or not it exists, so a markdown home reads what
#   it always read. For fleet-tasks it renders `tasks-axi list --json` into
#   <cache-dir>/backlog.fleet-tasks.md (written whole, then renamed into
#   place) and prints that path. The snapshot is read-only: no writer may
#   take it as the store, and a tasks-axi read of it passes --backend
#   markdown. A backend configuration that cannot be read, or a read that
#   fails or passes FM_BACKLOG_ROW_TIMEOUT_SECS (default 10), names the
#   reason on stderr, prints no path and returns 1,
#   so no reader parses stale rows; it leaves an earlier snapshot in place,
#   because another reader may have just been handed it.
#
#   The snapshot uses the grammar bin/fm-tasks-axi.sh's markdown backend
#   writes: `## In flight`, `## Queued` and `## Done` sections; `- [ ] <id> -`
#   (`- [x]` when done) lines with the bare blocked-by edges after the title
#   and then the canonical tags (repo, kind, priority, since or the closing
#   date, hold, hold-kind, hold-until); and the body indented two spaces. A
#   hold reason is stored the way bin/fm-captain-hold.sh stores one: a
#   captain call whose options_json carries a tier, options or a question is
#   rendered through fm_ft_reason_from_options, and any reason with a
#   parenthesis or a line break is fm-hold-v1 encoded
#   (bin/fm-hold-reason-lib.sh owns that encoding), so the tag region parses.
#
# fm_ft_reason_from_options <options-json>
#   Prints the `[<tier>; default: <d>; releases <ts>; options: A|B;
#   recommended: R; ask: Q] <note>` reason a captain call's options_json
#   stands for (each part only when present; tier defaults to arjun-only, as
#   the Fleet Tasks importer reads one). Prints nothing and returns 1 when the
#   object has no tier, options or question. bin/fm-captain-hold.sh
#   parse_hold_kind_prefix owns what the prefix means.
#
# fm_ft_options_from_reason <reason> [<options-json>]
#   The inverse: prints <options-json> (default {}) with tier, default,
#   releases, options (an array), recommended, ask and note set from a
#   decoded reason, dropping any of those keys the reason does not carry;
#   other keys are kept. A reason with no prefix sets only note.

# The perl subs both translations share: reason_from(\%options) and
# options_from($reason, \%options).
# shellcheck disable=SC2016  # Perl source: perl expands it, not the shell.
FM_FT_REASON_PERL='
sub reason_from {
  my ($o) = @_;
  my @opts = ref($o->{options}) eq "ARRAY" ? grep { defined && $_ ne "" } @{ $o->{options} } : ();
  my $ask = defined $o->{ask} && !ref $o->{ask} ? $o->{ask} : "";
  my $tier = defined $o->{tier} && !ref $o->{tier} ? $o->{tier} : "";
  my $note = defined $o->{note} && !ref $o->{note} ? $o->{note} : "";
  # A plain call (no tier, choices or question) is its note, as markdown stores it.
  unless ($tier ne "" || @opts || $ask ne "") {
    return $note ne "" ? $note : undef;
  }
  $tier = "arjun-only" unless $tier eq "reversible" || $tier eq "arjun-only";
  my $prefix = "[$tier";
  if ($tier eq "reversible" && defined $o->{default} && $o->{default} ne ""
      && defined $o->{releases} && $o->{releases} ne "") {
    $prefix .= "; default: $o->{default}; releases $o->{releases}";
  }
  if (@opts && defined $o->{recommended} && $o->{recommended} ne "") {
    $prefix .= "; options: " . join("|", @opts) . "; recommended: $o->{recommended}";
  }
  $prefix .= "; ask: $ask" if $ask ne "";
  return "$prefix] $note";
}
sub options_from {
  my ($reason, $o) = @_;
  delete @{$o}{qw(tier default releases options recommended ask note)};
  my $re = qr/^\[(reversible|arjun-only)(; default: ([^]]+); releases ([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z))?(; options: ([^];]+); recommended: ([^];]+))?(; ask: ([^]]+))?\] /;
  if ($reason =~ $re) {
    my $rest = substr($reason, length($&));
    $o->{tier} = $1;
    if (defined $2) { $o->{default} = $3; $o->{releases} = $4; }
    if (defined $5) { $o->{options} = [split /\|/, $6]; $o->{recommended} = $7; }
    $o->{ask} = $9 if defined $8;
    $o->{note} = $rest;
  } else {
    $o->{note} = $reason;
  }
  return $o;
}
'

fm_ft_reason_from_options() {  # <options-json>
  perl -MJSON::PP -e "$FM_FT_REASON_PERL"'
    binmode STDOUT, ":encoding(UTF-8)";
    my $o = eval { JSON::PP->new->utf8->decode($ARGV[0]) };
    exit 1 unless ref($o) eq "HASH";
    my $r = reason_from($o);
    exit 1 unless defined $r;
    print $r;
  ' -- "$1"
}

fm_ft_options_from_reason() {  # <reason> [<options-json>]
  local current=${2:-}
  [ -n "$current" ] || current='{}'
  perl -MJSON::PP -MEncode=decode -e "$FM_FT_REASON_PERL"'
    my $o = eval { JSON::PP->new->utf8->decode($ARGV[1]) };
    $o = {} unless ref($o) eq "HASH";
    print JSON::PP->new->utf8->canonical->encode(options_from(decode("UTF-8", $ARGV[0]), $o));
  ' -- "$1" "$current"
}

# Render a `tasks-axi list --json` document (stdin) as a markdown backlog.
fm_ft_render_backlog() {
  perl -MJSON::PP -MMIME::Base64=encode_base64 -MEncode=encode -e "$FM_FT_REASON_PERL"'
    use strict;
    use warnings;
    binmode STDOUT, ":encoding(UTF-8)";
    local $/;
    my $doc = JSON::PP->new->utf8->decode(<STDIN>);
    my @tasks = @{ $doc->{tasks} || [] };
    sub stored_reason {
      my ($t) = @_;
      my $reason = $t->{hold}{reason} // "";
      my $o = ref($t->{meta}) eq "HASH" ? $t->{meta}{options_json} : undef;
      my $captain = ($t->{hold}{kind} // "") eq "captain";
      if ($captain && ref($o) eq "HASH" && $reason !~ /^fm-hold-v1:/) {
        my $r = reason_from($o);
        $reason = $r if defined $r;
      }
      return $reason if $reason =~ /^fm-hold-v1:/;
      return $reason unless $reason =~ /[()\n]/;
      return "fm-hold-v1:" . encode_base64(encode("UTF-8", $reason), "");
    }
    sub line {
      my ($t) = @_;
      my $done = $t->{state} eq "done";
      # A link the title does not already carry is appended to it, the way
      # the markdown grammar keeps links in the title prose.
      my $title = $t->{title};
      my %words = map { $_ => 1 } split /\s+/, $title;
      for my $l (@{ $t->{links} || [] }) {
        next unless defined $l->{url} && !$words{$l->{url}};
        $title .= " $l->{url}";
        $words{$l->{url}} = 1;
      }
      my @parts = ($title);
      for my $d (@{ $t->{deps} || [] }) {
        push @parts, "$d->{type}: $d->{id}" unless defined $d->{reason};
      }
      push @parts, "(repo: $t->{repo})" if defined $t->{repo};
      push @parts, "(kind: $t->{kind})" if defined $t->{kind};
      push @parts, "(priority: $t->{priority})" if defined $t->{priority};
      push @parts, "(since $t->{created})" if !$done && defined $t->{created};
      if ($done && defined $t->{closed}) {
        my @kinds = map { $_->{kind} } @{ $t->{links} || [] };
        my $verb = (grep { $_ eq "pr" } @kinds) ? "merged"
          : (grep { $_ eq "report" } @kinds) ? "reported" : "done";
        push @parts, "($verb $t->{closed})";
      }
      if (ref($t->{hold}) eq "HASH") {
        push @parts, "(hold: " . stored_reason($t) . ")";
        push @parts, "(hold-kind: $t->{hold}{kind})" if defined $t->{hold}{kind};
        push @parts, "(hold-until: $t->{hold}{until})" if defined $t->{hold}{until};
      }
      for my $d (@{ $t->{deps} || [] }) {
        push @parts, "$d->{type}: $d->{id} - $d->{reason}" if defined $d->{reason};
      }
      my @out = (($done ? "- [x] " : "- [ ] ") . "$t->{id} - " . join(" ", @parts));
      if (defined $t->{body} && $t->{body} ne "") {
        push @out, map { $_ eq "" ? "" : "  $_" } split /\n/, $t->{body}, -1;
      }
      return @out;
    }
    for my $section (["In flight", "in_flight"], ["Queued", "queued"], ["Done", "done"]) {
      print "## $section->[0]\n";
      print "$_\n" for map { line($_) } grep { $_->{state} eq $section->[1] } @tasks;
      print "\n";
    }
  '
}

fm_backlog_read_file() {  # <data-dir> <cache-dir> [<markdown-path>]
  local data=$1 cache=$2 markdown=${3:-$1/backlog.md} root backend='' axi snapshot tmp status
  local secs=${FM_BACKLOG_ROW_TIMEOUT_SECS:-10}
  case "$secs" in ''|*[!0-9]*) secs=10 ;; esac
  [ "$secs" -gt 0 ] 2>/dev/null || secs=10
  # A backend configuration that cannot be read may name fleet-tasks, so it
  # fails the read rather than fall back to a backlog file that may be stale.
  # So does a data directory that cannot be resolved while the environment
  # names another backend.
  if root=$(fm_backlog_root "$data" 2>/dev/null); then
    backend=$(fm_tasks_axi_backend "$root") || {
      printf 'fm-backlog-read: the backlog backend of %s cannot be resolved\n' "$root" >&2
      return 1
    }
  elif [ "$(fm_tasks_axi_backend "${data%/*}" 2>/dev/null || printf unreadable)" != markdown ]; then
    printf 'fm-backlog-read: the data directory %s cannot be resolved, and its home may not keep a markdown backlog\n' "$data" >&2
    return 1
  fi
  if [ "$backend" != fleet-tasks ]; then
    printf '%s\n' "$markdown"
    return 0
  fi
  fm_backlog_fleet_tasks_client "$root" || return 1
  snapshot="$cache/backlog.fleet-tasks.md"
  if ! mkdir -p -- "$cache" 2>/dev/null \
      || ! tmp=$(mktemp "$cache/.backlog.fleet-tasks.XXXXXX" 2>/dev/null); then
    printf 'fm-backlog-read: cannot write a snapshot in %s\n' "$cache" >&2
    return 1
  fi
  # The checked build by path, as fm_backlog_row_show runs it.
  axi=$(type -P tasks-axi) || axi=tasks-axi
  # shellcheck disable=SC2016  # Expansion is deliberately deferred to the child shell.
  fm_run_timed "$secs" bash -c 'cd "$1" 2>/dev/null || exit 1; unset TASKS_AXI_FILE; exec "$2" list --json' \
    _ "$root" "$axi" > "$tmp.json" 2> "$tmp.err"
  status=$?
  if [ "$status" -eq 0 ] && fm_ft_render_backlog < "$tmp.json" > "$tmp" 2>> "$tmp.err" \
      && mv -f -- "$tmp" "$snapshot"; then
    rm -f -- "$tmp.json" "$tmp.err"
    printf '%s\n' "$snapshot"
    return 0
  fi
  if [ "$status" -eq 124 ]; then
    printf 'fm-backlog-read: tasks-axi list exceeded its %ss backlog read bound\n' "$secs" >&2
  else
    # tasks-axi prints its own errors on stdout, so name whichever has one.
    printf 'fm-backlog-read: the fleet-tasks backlog could not be read: %s\n' \
      "$(cat "$tmp.err" "$tmp.json" 2>/dev/null | grep -m1 .)" >&2
  fi
  rm -f -- "$tmp" "$tmp.json" "$tmp.err"
  return 1
}

# fm_ft_show_reason <data-dir> <id> <show-output>: print a `tasks-axi show`
# TOON output, on a fleet-tasks home with a captain call's hold_reason
# replaced by the reason its options_json stands for
# (fm_ft_reason_from_options), so every reader compares the same prefix a
# markdown hold stores. Any other home or row, or options with no tier,
# choices or question, prints unchanged.
fm_ft_show_reason() {  # <data-dir> <id> <show-output>
  local root json options reason
  if root=$(fm_backlog_root "$1" 2>/dev/null) \
      && [ "$(fm_tasks_axi_backend "$root" 2>/dev/null)" = fleet-tasks ] \
      && json=$(fm_backlog_row_show "$1" "$2" --json 2>/dev/null) \
      && [ "$(printf '%s' "$json" | jq -r '.task.hold.kind // empty' 2>/dev/null)" = captain ] \
      && options=$(printf '%s' "$json" | jq -c '.task.meta.options_json // empty' 2>/dev/null) \
      && [ -n "$options" ] && reason=$(fm_ft_reason_from_options "$options"); then
    printf '%s\n' "$3" | FM_SHOWN_REASON="  hold_reason: $(jq -n --arg r "$reason" '$r')" \
      awk '/^  hold_reason: / { print ENVIRON["FM_SHOWN_REASON"]; next } { print }'
    return 0
  fi
  printf '%s\n' "$3"
}


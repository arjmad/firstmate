#!/usr/bin/env bash
# fm-scorecard.sh - the audit feedback loop's scorecard line, read from this
# home's own records.
#
# Usage:
#   fm-scorecard.sh
#   fm-scorecard.sh -h | --help
#
# The noticed-queue skill's feedback-loop reference
# (.agents/skills/noticed-queue/references/feedback-loop.md) owns what the
# scorecard is for, its 2026-12-05 baseline, and the numbers it adds from
# other owners. This script prints the numbers this home's records hold, as
# one line:
#
#   scorecard <date>: backlog <n> queued (cap 250: under|over), <n> filed in
#   7 days, <n> older than 30 days, oldest <date>; calls on Arjun <n>
#   captain rows, oldest <date> (<n> captain holds, <n> live); came back <n>
#   rows in 7 days, <n> first sightings waiting; last board <name>:
#   recurrence <n>/<n> (<pct>%), retire vs machinery <n>/<n>
#
# - backlog: queued rows of bin/fm-fleet-snapshot.sh --contribution-input,
#   aged by each row's `since` date. The cap is QUEUE_CAP below; a deep sweep
#   starts only under it (drain before discover).
# - calls on Arjun: queued rows of kind `captain`, the 2026-12-05 baseline's
#   count; then every open captain hold (the snapshot's hold_bucket) and those
#   in its `live` bucket.
# - came back: rows whose body has a `Seen again <date>` or `Back <date>` line
#   (bin/fm-noticed.sh writes both) dated in the last 7 days, or a
#   `First seen` line (a second sighting) or a `Back after an earlier` line
#   (a reopen from the Done archive) on a row filed in them; first
#   sightings waiting: the lines of `bin/fm-noticed.sh sightings`.
# - last board: the newest data/audit-cross-pass-*/merged.jsonl by
#   modification time; recurrence counts its rows with a non-empty `prior_id`
#   (a string or a list), and retire vs machinery its rows whose `call` is
#   `retire` against `machinery`. A home with no board prints `last board
#   none`.
#
# FM_SCORECARD_NOW (YYYY-MM-DD) fixes the date for tests.
# Exit 0: read. Exit 1: the snapshot (or the home's backlog), the sightings
# list or a board could not be read. Exit 2: bad usage. It changes no record: its only writes are the
# snapshot's own observational cache refresh.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

QUEUE_CAP=250

usage() { awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; }

case "${1:-}" in
  -h | --help) usage; exit 0 ;;
  '') ;;
  *) usage >&2; exit 2 ;;
esac
[ $# -le 1 ] || { usage >&2; exit 2; }

die() { echo "fm-scorecard: $*" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || die "jq is not on PATH"

TODAY=${FM_SCORECARD_NOW:-$(date -u +%Y-%m-%d)}
[[ $TODAY =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "FM_SCORECARD_NOW must be YYYY-MM-DD (got $TODAY)"

snapshot=$("$SCRIPT_DIR/fm-fleet-snapshot.sh" --contribution-input) || die "could not read the backlog snapshot"
sightings=$("$SCRIPT_DIR/fm-noticed.sh" sightings) || die "could not read the first sightings"
waiting=$(printf '%s' "$sightings" | grep -c . || true)

backlog=$(printf '%s' "$snapshot" | jq -r --arg today "$TODAY" --argjson cap "$QUEUE_CAP" '
  def day: ($today | strptime("%Y-%m-%d") | mktime);
  def ago($n): (day - $n * 86400 | strftime("%Y-%m-%d"));
  def recent:
    ((capture("^(Seen again|Back) (?<d>[0-9]{4}-[0-9]{2}-[0-9]{2})") | .d)? // "") as $d
    | $d >= ago(7) and $d <= $today;
  if .backlog.present != true then error("no backlog") else . end
  | [.backlog.records[] | select(.structured)] as $rows
  | [$rows[] | select(.state == "queued")] as $queued
  | [$queued[] | .since | select(. != null)] as $since
  | [$queued[] | select(.kind == "captain")] as $calls
  | [$rows[] | select(.hold_bucket != null)] as $holds
  | [$rows[] | select(
      ((.body_lines // []) | any(recent))
      or (((.body_lines // []) | any(startswith("First seen ") or startswith("Back after an earlier ")))
          and (.since // "") >= ago(7)))] as $back
  | "backlog \($queued | length) queued (cap \($cap): \(if ($queued | length) < $cap then "under" else "over" end)), "
    + "\([$since[] | select(. >= ago(7))] | length) filed in 7 days, "
    + "\([$since[] | select(. < ago(30))] | length) older than 30 days, "
    + "oldest \($since | min // "none"); "
    + "calls on Arjun \($calls | length) captain rows, oldest \([$calls[] | .since | select(. != null)] | min // "none") "
    + "(\($holds | length) captain holds, \([$holds[] | select(.hold_bucket == "live")] | length) live); "
    + "came back \($back | length) rows in 7 days"
') || die "could not read the backlog rows from the snapshot"

board=none
# shellcheck disable=SC2012 # board paths are fm-made names; ls -t is the portable mtime sort.
newest=$(ls -t "$DATA"/audit-cross-pass-*/merged.jsonl 2>/dev/null | head -1)
if [ -n "$newest" ]; then
  name=$(basename "$(dirname "$newest")")
  board=$(jq -rs --arg name "${name#audit-cross-pass-}" '
    def nonempty: . != null and . != "" and . != [];
    length as $n
    | ([.[] | select(.prior_id | nonempty)] | length) as $p
    | "\($name): recurrence \($p)/\($n) (\(if $n > 0 then ($p * 100 / $n | round) else 0 end)%), "
      + "retire vs machinery \([.[] | select(.call == "retire")] | length)/\([.[] | select(.call == "machinery")] | length)"
  ' "$newest") || die "could not read the audit board $newest"
fi

printf 'scorecard %s: %s, %s first sightings waiting; last board %s\n' "$TODAY" "$backlog" "$waiting" "$board"

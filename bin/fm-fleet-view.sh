#!/usr/bin/env bash
# fm-fleet-view.sh - human renderer over fm-fleet-snapshot.sh.
#
# This command intentionally does not parse fleet state itself.
# It shells out to fm-fleet-snapshot.sh --json and renders that stable
# structured contract for humans.
#
# Its "Waiting Unheld" section is an action list for the heartbeat review:
# every queued row with no hold of any kind and no unresolved blocker whose
# `since` date is 7 or more days before the snapshot's own date
# (FM_FLEET_VIEW_UNHELD_DAYS), each with the action it needs - a row the
# captain owns is held for him, any other row is dispatched, dated or closed
# (fork patch, docs/fork-decisions/2026-11-20-heartbeat-lists-stale-unheld-rows.md).
#
# Its "Claimed" section lists each row an operator outside the helm holds
# through a claim, and each claim the snapshot flags for reconciliation
# (bin/fm-fleet-snapshot.sh owns claim and claim_reconcile).
#
# --compact is the short answer to a status question: one line per live worker
# and per secondmate child (the home summary's endpoints rows), one line per
# live captain call, and counts for the rest. A captain call is live by the
# snapshot's own classification - a local row's captain_actionable, and a
# secondmate's backlog captain-hold whose hold_bucket is "live" - the same
# predicate Bearings uses for Captain's Call. It lists each live call on its own
# line: it does not fold a Batch: group into one row, so a group's members that
# are not live yet appear only in Bearings
# (fork patch, docs/fork-decisions/2026-11-28-helm-quiet-output.md).
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  cat <<'EOF'
usage: fm-fleet-view.sh [--json | --compact]

Render a human fleet view from fm-fleet-snapshot.sh.
Use --json to print the underlying snapshot.
Use --compact for the short status read: one line per live worker and per
secondmate child (id, repo, current state, PR URL, age of its last status
event), one line per live captain call, and counts for everything else.
EOF
}

MODE=full
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  --json) "$SCRIPT_DIR/fm-fleet-snapshot.sh" --json; exit $? ;;
  --compact) MODE=compact ;;
  "") ;;
  *) usage >&2; exit 2 ;;
esac

command -v jq >/dev/null 2>&1 || { echo "fm-fleet-view: jq not found" >&2; exit 1; }

SNAPSHOT=$("$SCRIPT_DIR/fm-fleet-snapshot.sh" --json) || exit $?
UNHELD_DAYS=${FM_FLEET_VIEW_UNHELD_DAYS:-7}
case "$UNHELD_DAYS" in ''|*[!0-9]*) UNHELD_DAYS=7 ;; esac

# Definitions both renderers share, so the compact counts and the full view's
# sections never disagree about which rows they mean. The text is jq, so its
# $names are jq variables, not shell ones.
# shellcheck disable=SC2016
VIEW_DEFS='
  def dash($v): if $v == null or $v == "" then "-" else $v end;
  def waiting_unheld:
    ((.generated | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) - $unheld_days * 86400 | strftime("%Y-%m-%d")) as $cutoff
    | [.backlog.records[]?
       | select(.structured and .state == "queued" and .hold_kind == null and .hold_reason == null
                and .hold_until == null and ((.unresolved_blocker_ids // []) | length) == 0
                and .since != null and .since <= $cutoff)];
'

if [ "$MODE" = compact ]; then
  printf '%s\n' "$SNAPSHOT" | jq -r --argjson unheld_days "$UNHELD_DAYS" "$VIEW_DEFS"'
    def short($n): tostring | gsub("\\s+"; " ") | if length > $n then .[:($n - 1)] + "…" else . end;
    def age($s):
      if $s == null or ($s | type) != "number" then "?"
      elif $s < 60 then "\($s | floor)s"
      elif $s < 3600 then "\($s / 60 | floor)m"
      elif $s < 86400 then "\($s / 3600 | floor)h"
      else "\($s / 86400 | floor)d" end;
    def repo_of($t): $t.backlog.repo // (($t.project // "") | split("/") | last) | dash(.);
    # A child age is its status age at the summary generation plus how old
    # that summary is, so a cached ledger never reads younger than it is.
    def child_age($m; $c):
      if ($c.status_age_seconds | type) != "number" then null
      else $c.status_age_seconds + (($m.freshness.age_seconds // 0) | if type == "number" then . else 0 end) end;
    def live_mate_call: .source == "backlog" and .verb == "captain-hold" and .hold_bucket == "live";
    ([.tasks[] | select(.kind != "secondmate")]) as $workers
    | ((.secondmate_current.records // [])) as $mates
    | ([$mates[].id]) as $mate_ids
    | ([.tasks[] | select(.kind == "secondmate" and (.id as $id | $mate_ids | index($id) | not))]) as $bare_mates
    | ([.backlog.records[]? | select(.structured and .captain_actionable == true)]) as $calls
    | ([$mates[] as $m | ($m.decisions_open // [])[] | select(live_mate_call) | . + {owner:$m.id}]) as $mate_calls
    | ([$mates[] | ([(.omitted // [])[] | select(.surface == "decisions_open") | .count] | add // 0)] | add // 0) as $mate_decisions_omitted
    | ([$mates[] | (.endpoints // []) | length] | add // 0) as $children
    | ([.backlog.records[]? | select(.structured and .state == "queued")] | length) as $queued
    | ([.backlog.records[]? | select(.structured and .hold_bucket != null and .hold_bucket != "live")] | length) as $deferred
    | ([.backlog.records[]? | select(.state == "done")] | length) as $done
    | ([$workers[] | (.hints.open_decisions // []) | length] | add // 0) as $worker_decisions
    | (waiting_unheld | length) as $unheld
    | ([.backlog.records[]? | select(.structured and .claim != null)] | length) as $claimed
    | ([.backlog.records[]? | select(.structured and .claim_reconcile != null)] | length) as $reconcile
    | "Fleet \(.generated) - \($workers | length) worker(s), \(($mates | length) + ($bare_mates | length)) secondmate(s) with \($children) child(ren), \(($calls | length) + ($mate_calls | length)) live captain call(s)"
      + (if $mate_decisions_omitted > 0 then " (\($mate_decisions_omitted) secondmate decision(s) past the summary bound unclassified)" else "" end),
      (if ($workers | length) > 0 then "workers (id | repo | state | PR | last status):" else empty end),
      ($workers[]
       | "  \(.id) | \(repo_of(.)) | \(.current_state.state // "unknown") | \(dash(.pr.url)) | \(age(.paths.status_log.last_event.age_seconds)) ago"
         + (if ((.hints.captain_waits // []) | length) > 0 then " | waits on captain" else "" end)),
      (if (($mates | length) + ($bare_mates | length)) > 0 then "secondmates (id | state | ledger | queued; children: id | repo | state | PR | last status):" else empty end),
      ($mates[] as $m
       | "  \($m.id) | \($m.current.state // "unknown") | \($m.freshness.status // "unknown") | \($m.counts.queued // 0) queued"
         + ([($m.decisions_open // [])[] | select(live_mate_call | not)] | length
            | if . > 0 then " | \(.) open worker decision(s)" else "" end)
         + (if $m.current.reason != null then " | \($m.current.reason | short(100))" else "" end),
         (($m.endpoints // [])[]
          | "    \($m.id)/\(.id) | \(dash(.repo)) | \(.state // "unknown") | \(dash(.pr_url)) | \(age(child_age($m; .))) ago"),
         ([($m.omitted // [])[] | select(.surface == "endpoints") | .count] | add // 0
          | if . > 0 then "    \(.) more child(ren) past the summary bound" else empty end)),
      ($bare_mates[] | "  \(.id) | \(.current_state.state // "unknown") | no registered ledger"),
      (if (($calls | length) + ($mate_calls | length)) > 0 then "captain calls (id | title | question):" else empty end),
      ($calls[] | "  \(.id) | \(dash(.title) | short(70)) | \(dash(.hold_reason) | short(120))"),
      ($mate_calls[] | "  \(.owner)/\(.id) | \(dash(.summary) | short(70)) | \(dash(.reason) | short(120))"),
      "counts for this home: \($queued) queued (\($unheld) unheld \($unheld_days)d+), \($deferred) captain hold(s) blocked, dated or aged, \($worker_decisions) open worker decision(s), \($done) done, \((.scout_reports // []) | length) scout report(s)",
      (if ($claimed + $reconcile) > 0 then "claims on this home: \($claimed) row(s) claimed by an operator outside the helm, \($reconcile) claim(s) to reconcile (full view: Claimed)" else empty end),
      "more: bin/fm-fleet-view.sh (full view), bin/fm-bearings-snapshot.sh (captain questions in full)"
  '
  exit $?
fi

printf '%s\n' "$SNAPSHOT" | jq -r --argjson unheld_days "$UNHELD_DAYS" "$VIEW_DEFS"'
  def endpoint_exists($t):
    if $t.endpoint.exists == null then "unknown"
    elif $t.endpoint.exists then "present"
    else "absent" end;
  def endpoint_of($t):
    if $t.kind == "secondmate" then "\(endpoint_exists($t)) / \($t.endpoint.agent_alive)"
    else endpoint_exists($t) end;
  def artifact($t):
    if $t.pr.url != null then $t.pr.url
    elif $t.paths.report.present then $t.paths.report.path
    else "-" end;
  def path_of($t):
    if $t.paths.home.present then $t.paths.home.path
    elif $t.remote != null and $t.paths.home.path != null then $t.paths.home.path + " (remote on \($t.remote.host), not checked)"
    elif $t.paths.home.path != null then $t.paths.home.path + " (absent)"
    elif $t.paths.worktree.present then $t.paths.worktree.path
    elif $t.paths.worktree.path != null then $t.paths.worktree.path + " (absent)"
    else "-" end;
  def action_of($t):
    if $t.kind == "secondmate" then "\($t.actions.send) - \($t.actions.watch)"
    else $t.actions.watch end;
  def task_row($t):
    "| \($t.id) | \($t.current_state.state) / \($t.current_state.source) | \($t.kind) | \(dash($t.backlog.repo // $t.project)) | \($t.backend) | \(endpoint_of($t)) | \(artifact($t)) | \(path_of($t)) | \(action_of($t)) |";
  def blocker($r):
    if ($r.blocked_by // "") == "" then "-"
    elif ($r.blocked_reason // "") == "" then $r.blocked_by
    else "\($r.blocked_by) - \($r.blocked_reason)" end;
  def unheld_action($r):
    if $r.owned_by == "arjun" then "his own step: hold it for him (bin/fm-captain-hold.sh hold)"
    else "dispatch it, date it (hold --kind future --until), or close it" end;
  def backlog_row($r):
    "| \($r.id // "-") | \(dash($r.title // $r.raw)) | \(dash($r.repo)) | \(dash($r.kind)) | \(blocker($r)) | \(dash($r.pr_url // $r.report_path // $r.local_note)) |";

  "# Fleet View",
  "",
  "Schema: \(.schema)",
  "Home: \(.fm_home)",
  "",
  "## Under Way",
  (if (.tasks | length) == 0 then
    "No live task metadata found."
   else
    "| ID | Current | Kind | Repo/Project | Backend | Endpoint | Artifact | Path | Watch / return channel |",
    "| --- | --- | --- | --- | --- | --- | --- | --- | --- |",
    (.tasks[] | task_row(.))
   end),
  "",
  "## Queued",
  (if ([.backlog.records[]? | select(.state == "queued")] | length) == 0 then
    "No queued backlog records found."
   else
    "| ID | Title | Repo | Kind | Blocked By | Artifact |",
    "| --- | --- | --- | --- | --- | --- |",
    (.backlog.records[] | select(.state == "queued") | backlog_row(.))
   end),
  "",
  "## Claimed",
  ([.backlog.records[]? | select(.structured and (.claim != null or .claim_reconcile != null))] as $rows
   | if ($rows | length) == 0 then
       "No row is claimed by an operator outside the helm."
     else
       "Rows an operator outside the helm holds through a claim; a row marked reconcile needs its session, worktree, bound PR and pending merge checked, never a new owner by date.",
       "",
       "| ID | Title | Claimed by | Since | Reconcile |",
       "| --- | --- | --- | --- | --- |",
       ($rows[] | "| \(.id) | \(dash(.title)) | \(dash(.claim.by)) | \(dash(.claim.at)) | \(dash(.claim_reconcile)) |")
     end),
  "",
  "## Waiting Unheld",
  (waiting_unheld as $rows
   | if ($rows | length) == 0 then
       "No queued row has waited \($unheld_days) days or more without a hold."
     else
       "Each row below is queued with no hold and no blocker and was filed \($unheld_days) or more days ago; act on it this heartbeat.",
       "",
       "| ID | Title | Since | Owner | Action |",
       "| --- | --- | --- | --- | --- |",
       ($rows[] | "| \(.id) | \(dash(.title)) | \(.since) | \(dash(.owned_by)) | \(unheld_action(.)) |")
     end),
  "",
  "## Done",
  (if ([.backlog.records[]? | select(.state == "done")] | length) == 0 then
    "No done backlog records found."
   else
    "| ID | Title | Repo | Kind | Blocked By | Artifact |",
    "| --- | --- | --- | --- | --- | --- |",
    (.backlog.records[] | select(.state == "done") | backlog_row(.))
   end),
  "",
  "## Secondmates",
  .secondmate_guidance.note
'

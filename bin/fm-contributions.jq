# Projection for fm-contributions.sh; its header owns the record contract.
def supported_url:
  type == "string" and test("^https://github[.]com/[A-Za-z0-9-]+/[A-Za-z0-9._-]+/(pull|issues)/[1-9][0-9]*$");
def contribution_kind: if split("/")[-2] == "issues" then "issue" else "pr" end;
def unobserved_record:
  {url:.,kind:contribution_kind,checked_at:null,error:null,observation:null,verdict:null,seen:[],pending:[],notified:[]};
# Preserve legacy ownership and saved-record compatibility, including lookalike
# hosts accepted by the historical regex; supported_url alone gates observation.
# tests/fm-contributions.test.sh covers fresh, retained and mixed saved ownership.
def canonical_url:
  type == "string" and (test("^https://github.com/[A-Za-z0-9-]+/[A-Za-z0-9._-]+/(pull|issues)/[1-9][0-9]*$")
    or test("^https://[A-Za-z0-9.-]+/[A-Za-z0-9._/-]+/-/merge_requests/[1-9][0-9]*$"));
def sha: type == "string" and test("^[a-fA-F0-9]{40}$");
def valid_record:
  try (.schema == "fm-contributions.v1" and (.task | type == "string")
  and (.records | type == "array")
  and all(.records[]; (.url | canonical_url) and (.kind == "pr" or .kind == "issue")
    and (.pending | type == "array") and (.seen | type == "array")
    and all(.pending[]; (.token | type == "string" and length > 0))
    and all(.seen[]; type == "string")
    and ((.notified // []) | type == "array" and all(.[]; type == "string"))
    and ((.threads // []) | type == "array" and all(.[]; (.key | type == "string")
      and (.raised == null or (.raised | fromdateiso8601 | type == "number"))
      and (.acked == null or (.acked | fromdateiso8601 | type == "number"))))
    and ((.unanswered // null) == null or (.unanswered | type == "object"
      and (.source | type == "string") and (.author | type == "string")
      and (.at | fromdateiso8601 | type == "number")
      and (.raised == null or (.raised | fromdateiso8601 | type == "number"))
      and (.acked == null or (.acked | fromdateiso8601 | type == "number"))))
    and (.error == null or (.error | type == "string"))
    and (.checked_at == null or (.checked_at | fromdateiso8601 | type == "number"))
    and (.retired == null or (.retired | (.actor == "captain")
      and (.reason | type == "string" and length > 0) and (.at | fromdateiso8601 | type == "number")))
    and (.verdict == null or (.verdict | (.head | sha) and (.source | type == "string")
      and (.actor | IN("captain","fleet","maintainer","nobody")) and (.summary | type == "string")))
    and (.observation == null or (.kind as $kind | .observation |
      (.state | IN("open","closed","merged")) and (.checks | type == "array")
      and (.reviews | type == "array") and (.events | type == "array")
      and all(.checks[]; (.name | type == "string" and length > 0)
        and (.status | type == "string") and (.conclusion == null or (.conclusion | type == "string")))
      and (if $kind == "pr" then (.head | sha) and (.draft | type == "boolean")
        and (.mergeable | IN("mergeable","conflicting","unknown")) and (.can_merge | type == "boolean")
        and (.review_decision | IN("","APPROVED","CHANGES_REQUESTED","REVIEW_REQUIRED"))
        else (.ready | type == "boolean") end))))) catch false;
def duration_text($seconds):
  if $seconds < 3600 then "\($seconds / 60 | floor)m" else "\($seconds / 3600 | floor)h" end;
# Unanswered pull-request threads of one observation, keyed by event kind and id
# so an edited comment stays one thread. A signal raised in this poll counts as
# the thread's first raise.
def tracked_threads($previous; $events; $new_tokens; $now_iso):
  [$events[] | select(.unanswered == true)
    | (.token | split(":") | .[:2] | join(":")) as $key
    | {key:$key,type,source,author,at:(.at // null),
       raised:(([$previous[]? | select(.key == $key) | .raised] | first)
         // (if .token | IN($new_tokens[]) then $now_iso else null end)),
       acked:([$previous[]? | select(.key == $key) | .acked] | first // null)}
      + (if .review_bot == true then {review_bot:true} else {} end)];
def due_threads($threads; $now; $age):
  [$threads[] | (.at | try fromdateiso8601 catch null) as $at
    | (([(.acked | try fromdateiso8601 catch null), (.raised | try fromdateiso8601 catch null)] | map(select(. != null)) | max) // null) as $ref
    | ($ref == null or ($now - $ref) >= $age) as $snoozed
    | select($at != null and ($now - $at) >= $age and $snoozed)];
def reraise_event($thread; $now; $now_iso):
  duration_text($now - ($thread.at | fromdateiso8601)) as $age
  | {token:("unanswered:" + $thread.key + ":" + $now_iso),type:"unanswered",thread:$thread.key,
     source:$thread.source,head:null,author:$thread.author,age:$age,
     body:("no reply from the contribution author for " + $age)}
    + (if $thread.review_bot == true then {review_bot:true} else {} end);
def known($input; $saved):
  ([($input.tasks // [])[] | select(.kind != "secondmate")
     | select(.pr.url | canonical_url) | {task:.id,url:.pr.url}]
   + [($input.backlog.records // [])[] | select(.structured == true) as $task
      | ($task.links // [])[] | select(canonical_url) | {task:$task.id,url:.}]
   + [$saved[] | .task as $task | .records[] | {task:$task,url}])
  | unique_by([.task,.url])
  # A retired record ends that task's ownership even while a backlog link remains.
  | [$saved[] | .task as $task | .records[] | select(.retired != null) | {task:$task,url}] as $retired
  | map(select(. as $pair | any($retired[]; . == $pair) | not));
def latest_checks:
  group_by(.name) | map(sort_by([(.started_at // ""),(.id // 0)]) | last);
# Poll reads the forge once per URL, then saves that same observation for each
# owner. Compute check counts and the reason to stop from one observation.
def check_status:
  .observation as $o
  | (($o.checks // []) | latest_checks) as $checks
  | [$checks[] | select(.status == "completed" and (.conclusion == null or .conclusion == ""))] as $no_verdict
  | [$checks[] | select(.status != "completed")] as $pending
  | [$checks[] | select(.status == "completed" and .conclusion != null
      and .conclusion != "" and (.conclusion | IN("success","skipped","neutral") | not))] as $failed
  | . + {counts:{distinct_checks:($checks | length),missing_verdicts:(($no_verdict | length) + (($o.absent_checks // []) | length)),
                 pending_checks:($pending | length),failed_checks:($failed | length)}}
  | .blocker = (if $o.draft then "draft delivery"
       elif $o.mergeable != "mergeable" then "mergeability " + ($o.mergeable // "unknown")
       elif .counts.failed_checks > 0 then "checks failed"
       elif .counts.missing_verdicts > 0 then "check lane has no verdict"
       elif .counts.distinct_checks == 0 then "no reported checks; readiness unconfirmed"
       elif .counts.pending_checks > 0 then "checks still running"
       elif $o.review_decision == "CHANGES_REQUESTED" then "forge requests changes"
       else null end);
def latest_observation:
  # Terminal observations settle the URL as in poll. An interrupted write can
  # otherwise leave different heads: only the newest poll measures readiness.
  map(select(.error == null and (.observation.state | IN("merged","closed")))) as $final
  | (if $final == [] then . else $final end)
  | group_by(.checked_at) | last
  # In a tie, keep any failure or required review. Never guess between heads.
  | if (map(.observation.head) | unique | length) > 1 then
      (.[0] + {error:"conflicting contribution heads; refresh the observation",observation:null}) | check_status
    else map(check_status)
      | sort_by(.error == null, .blocker == null, .observation.review_decision != "REVIEW_REQUIRED",
                .observation.can_merge == true) | first end;
def projected($input; $saved; $now; $max_age):
  INDEX($saved[]; .task) as $index
  | [known($input; $saved) | group_by(.url)[]
    | .[0].url as $url | map(.task) as $owners
    | [$owners[] as $id | $index[$id].records[]? | select(.url == $url) | . + {task:$id}] as $records
    | ((if $records == [] then [$url | unobserved_record] else $records end) | latest_observation) as $record
    | ($record.observation // {}) as $o
    | (if $record.error == null and ($o.head | sha) then $o.head else null end) as $observed_head
    | (($record.checked_at // "") | try fromdateiso8601 catch null) as $checked
    | ($record.error == null and ($o.state | IN("merged","closed"))) as $final
    | (($final or ($checked != null and ($now - $checked) >= 0 and ($now - $checked) <= $max_age))
       and (if $record.kind == "pr" then $observed_head != null
            else $record.error == null and $record.observation != null end)
       and ($url | supported_url)) as $fresh
    # Holds, verdicts and unacknowledged signals survive their owner's endpoint.
    # Judge them all against the same observed head, never the owner's old copy.
    | ([$input.backlog.records[]? | select(.structured and .hold_bucket == "live")
         | select((.id | IN($owners[])) or ((.links // []) | index($url)) != null)] | first) as $hold
    | [$records[] | select(.verdict != null) | {task,verdict:(.verdict +
        {freshness:(if $observed_head != null and .verdict.head != $observed_head then "STALE"
                    elif $fresh then "current" else "unverified" end)})}] as $judgments
    | ([$judgments[] | select(.verdict.freshness == "STALE")] | unique_by([.verdict.head,.verdict.source])) as $stale
    | ($stale[0] // ([$judgments[] | select(.verdict.actor | IN("fleet","captain"))] | first)
       // $judgments[0]) as $judged
    | ([$records[] | select((.pending | length) > 0)]) as $incoming
    | ([$incoming[].pending[]] | unique_by(.token)) as $signals
    | ([$o.reviews[]? | select(.state != "COMMENTED")] | group_by(.user.login)
       | map(sort_by([.submitted_at,.id]) | last)
       | map(. + {freshness:(if $observed_head != null and .commit_id != $observed_head then "STALE" elif $fresh then "current" else "unverified" end)})) as $reviews
    # Authority belongs only to active owners of this head. A missing head
    # cannot establish a grant, and one owner cannot lend another its grant.
    | ([$input.tasks[]? | select(.kind != "secondmate" and .pr.url == $url and (.id | IN($owners[])))]
       | sort_by(.id != $record.task, .id)) as $active
    | [$active[] | select(.pr.head == $observed_head or (.pr.head | sha | not))] as $current
    | (([$current[] | select(.pr.head != $observed_head or .merge_authority != "attended" or .yolo != "on")] | first)
       // $current[0] // $active[0]) as $task
    | (if ($url | supported_url | not) then
         {actor:"unmeasured",reason:"unsupported forge; coverage is unmeasured"}
       elif $o.state == "merged" or $o.state == "closed" then
         if $fresh then {actor:"nobody",reason:("forge reports " + $o.state)}
         else {actor:"fleet",reason:"terminal observation needs refresh"} end
       elif $hold != null then {actor:"captain",reason:$hold.hold_reason,hold:$hold.id,task:$hold.id}
       elif $fresh | not then {actor:"fleet",reason:($record.error // "contribution not recently checked")}
       elif $stale != [] then {actor:"fleet",task:$judged.task,reason:"STALE maintainer verdict; reassess the current head"}
       elif $signals != [] then {actor:"fleet",task:$incoming[0].task,reason:(if all($signals[]; .review_bot == true)
         then "incoming review-bot finding needs triage"
         elif any($signals[]; .outside_reply == true) then "incoming issue reply needs triage"
         else "incoming maintainer signal needs triage" end)}
       elif $record.kind == "issue" then
         if $o.ready then {actor:"fleet",reason:"filed issue is ready-for-pr"}
         else {actor:"maintainer",reason:"awaiting issue triage"} end
       elif $record.blocker != null then {actor:"fleet",reason:$record.blocker}
       elif $judged.verdict.actor == "fleet" then {actor:"fleet",task:$judged.task,reason:$judged.verdict.summary}
       elif $judged.verdict.actor == "captain" then
         {actor:"fleet",task:$judged.task,reason:"record the unresolved arbitration as a captain hold"}
       elif $o.review_decision == "REVIEW_REQUIRED" then {actor:"maintainer",reason:"review required"}
       # Route the next check only. The merge gate owns all approval decisions.
       elif $o.can_merge == true and $task.merge_authority == "attended"
         and $task.yolo == "on" and $task.pr.head == $observed_head then
         {actor:"fleet",reason:"checks green; verify standing merge requirements"}
       elif $o.can_merge == true then {actor:"captain",reason:"checks green; merge approval needed"}
       else {actor:"maintainer",reason:"delivery awaits the maintainer"} end) as $action
    | {url:$url,task:($task.id // $record.task // $owners[0]),tasks:$owners,kind:$record.kind,
       checked_at:$record.checked_at,checked:$fresh,final:$final,head:($observed_head // ($task.pr.head | select(. != "")) // $o.head),
       verdict:$judged.verdict,reviews:$reviews,signals:$signals,
       stale_verdicts:(($stale | length) + ([$reviews[] | select(.freshness == "STALE")] | length))}
      + $record.counts + $action];
def summary($rows; $errors):
  {known:($rows | length),checked:([$rows[] | select(.checked)] | length),
   counts:{captain:([$rows[] | select(.actor == "captain")] | length),
     fleet:([$rows[] | select(.actor == "fleet")] | length),
     maintainer:([$rows[] | select(.actor == "maintainer")] | length),
     nobody:([$rows[] | select(.actor == "nobody")] | length)},
   unmeasured:([$rows[] | select(.actor == "unmeasured")] | length),
   complete:($errors == 0 and all($rows[]; .checked)),
   proven_clear:($errors == 0 and all($rows[]; .checked and .actor != "captain")),
   stale_verdicts:([$rows[].stale_verdicts] | add // 0),
   missing_verdicts:([$rows[].missing_verdicts] | add // 0),
   unreadable_records:$errors,
   valid_until:([$rows[] | select(.final | not) | .checked_at | try (fromdateiso8601) catch 0] | min // 0),
   captain:[$rows[] | select(.actor == "captain") | {task,url,kind,head,reason:(.reason[:240]),hold,
     verdict_freshness:.verdict.freshness,verdict_head:.verdict.head,verdict_source:.verdict.source,checked_at}]};

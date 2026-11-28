# process-event-sources: remote-reply, quota, and external adapters, and when and quota wakes

The `process-event-sources` skill reads this reference before arming a remote-reply, quota, or external source, and on a `when` or `quota` wake.

## Arming

A configured remote secondmate reply source is armed and handled through `bin/fm-procevent-remote-reply.sh`.
Its header owns exact commands, while the adapter owns cursor continuity, validated deduplicated status ingest, path-confined document fetch, acknowledgement, and re-arming after a good delta.
A continuity break is escalated once and stays unarmed until an operator deliberately rebases it.

For a recurring mid-task quota check, arm the quota adapter:

```sh
bin/fm-procevent-quota.sh arm [--interval <secs>] [--threshold <percent>] [--provider <provider>]
```

It keeps polling through unknown quota and wakes when known quota drops below the configured threshold, runway becomes `exhausted_now`, or polling fails.

An explicitly enabled external adapter registers through `bin/fm-procevent.sh register-extension`, never through a package-discovered script or package-supplied argv.
[`docs/configuration.md`](../../../../docs/configuration.md#trusted-external-process-event-adapters-configextensionsd) owns setup and [`docs/extension-bindings.md`](../../../../docs/extension-bindings.md) owns the narrow trusted-code and untrusted-evidence boundary.
Use the owner-matched retirement command registration prints, so an older package generation cannot retire its replacement.

## Handling a when or quota wake

- A `when` wake carries the watch's one terminal captured outcome and may be re-announced until handled: `bin/fm-procevent-when.sh classify <result-file>` returns `fired` (relay the success and its output); `action-failed` (relay the captured error and decide recovery); `condition-error`, `never-true`, or `rejected` (the watch stopped safely without acting - report why and decide whether to re-arm); or `ambiguous` (the action was claimed but its outcome was never captured - verify its effect manually before anything else). Every `when` outcome is terminal and the action is never retried automatically, so after handling and the skill's generic acknowledgement, run `bin/fm-procevent-when.sh retire <name>` to clean the watch's private records before any re-arm.
- A `quota` wake carries one terminal quota-check outcome: `bin/fm-procevent-quota.sh classify <result-file>` returns `low`, `exhausted`, `error`, or `unknown`. Report the provider and captured quota state, decide whether the active work should continue or move, then use the skill's generic acknowledgement. Re-arm explicitly if continued monitoring is needed.

# process-event-sources: recovering a source that is not collecting

The `process-event-sources` skill reads this reference when `bin/fm-procevent.sh reconcile` reports `failed=`, when `list` reports a source `orphaned`, when `start` refuses, and when a `process-event source stranded` or `process-event source failed to start` wake names a recovery.

Reconcile reports every launch that did not prove it took its claim within the confirm window as `failed=` and exits non-zero, so a source that cannot be started says so instead of looking armed, and it wakes you once per failure episode about it because the watcher discards that count; `start` does not fix that - if the source stays unowned, run `start` attached to read the runner's refusal, then check the source command and adapter binary the registration names, and if a later reconcile finds the source owned the episode closes on its own.
A source `list` reports as `orphaned` is one reconcile will not relaunch, because something may still be polling it; reconcile wakes you once about it, and that wake's payload says which of two recoveries applies.
If the claim's recorded pid is alive under a different identity, `bin/fm-procevent.sh start <source-id>` takes the source back once you have checked nothing is still polling it - provided the dead generation's reservation records can still be tidied; otherwise it refuses with `cannot claim source`.
For an extension source, `start` also refuses with `a live process holds the runner record` while that pid is alive; confirm the pid is not a feed runner, then remove `state/procevent/<source-id>.runner` and run `start` again.
If the runner itself died and its process group survives, `start` reports `already owned` and takes nothing back: verify whether the dead runner's polling child is still attached to the source, and once that group is empty the next reconcile reclaims the source on its own.
Nothing signals that group automatically.

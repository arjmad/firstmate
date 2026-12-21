2026-12-15: Arjun approved publishing and installing `fleet-tasks-v9` in T3 ("yes approved land all ur fixes").
The [2026-12-16 lanes v2 record](2026-12-16-fleet-tasks-lanes-v2.md) replaces this install source and the lane name.
This replaces the [v8 install source](2026-12-13-fleet-tasks-client.md) and keeps its existing capability checks.
Decision: the noticed queue's intake hold keeps its row in Fleet Tasks' `inbox` lane, as the [intake lane record](2026-12-10-noticed-intake-lane.md) intended.
Why: v8 moved every undated `external` hold to `parked`, so a newly filed idea left Launchpad's Intake view and its snooze rules; 29 ideas were there on 2026-12-15.
The client owns the lane a hold maps to, so `bin/fm-noticed.sh` is unchanged.
The server must accept `expected_lane` on `POST /api/tasks/:id/edit` (arjmad/apps PR 156) before installing this client.
The release archive has SHA-256 `7a7eebb767159351065e6b9cd98cdf24dc6171c6806377a156f0b892acd34220`.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| Pin the v9 release for new installs and upgrade instructions | `FM_TASKS_AXI_PACKAGE` and `TASKS_AXI_INSTALL` | `bin/fm-tasks-axi-lib.sh`, `tests/fm-bootstrap.test.sh` | superseded by the 2026-12-16 lanes v2 record | ed7ea46a |
| A newly filed idea on a fleet-tasks home stays in `inbox` with its intake note | `tests/fm-noticed.test.sh` | none | superseded by the 2026-12-16 lanes v2 record | ed7ea46a |

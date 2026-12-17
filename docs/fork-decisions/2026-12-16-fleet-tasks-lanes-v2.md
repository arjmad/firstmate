2026-12-16: Arjun approved the Fleet Tasks lanes v2 cutover in T3 ("go").
Decision: firstmate speaks only Fleet Tasks' 11 v2 lane names (`intake`, `ready`, `running`, `needs_you`, `waiting`, `scheduled`, `parked`, `noticed`, `ideas`, `done`, `dropped`), with no fallback to the old `inbox`, `active` and `captain` names.
This replaces the [v9 install source](2026-12-15-fleet-tasks-intake-inbox.md) with `fleet-tasks-v10`, which is version 0.2.7, and raises `FM_TASKS_AXI_MIN` to it.
Why the floor moves: every earlier fork release says 0.2.6, so bootstrap could not see a stale copy, and v7 to v9 even print the same help.
Why every fleet-tasks call checks the floor: a 0.2.6 client against a v2 store lists captain calls, unapproved ideas and running rows as ready work, and exits 0, so a bootstrap warning alone would not stop a dispatch.
Install this only together with the Fleet Tasks server that stores the v2 names: that server answers an old name with `400 lane_renamed`, and v10 refuses a row in a lane it does not know.
CI installs the same release, since the new floor refuses upstream's tasks-axi 0.2.6.
The release archive has SHA-256 `d0435905f66e1f47faa06fa5939b2941f7d03ded9766812fb9662141578ff229`.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| Pin the v10 release and raise the floor to 0.2.7 | `bin/fm-tasks-axi-lib.sh` (`FM_TASKS_AXI_PACKAGE`, `FM_TASKS_AXI_MIN`), `tests/fm-bootstrap.test.sh` (`TASKS_AXI_INSTALL`) and the fake tasks-axi versions in `tests/` | same files | carried | 35a1b8e6 |
| Every fleet-tasks call refuses a tasks-axi below the floor, and a pass kept under a lower floor does not count | `bin/fm-tasks-axi-lib.sh` (`fm_tasks_axi_at_floor`, split from `fm_tasks_axi_compatible_probe`), `bin/fm-backlog-transition-lib.sh` (`fm_backlog_fleet_tasks_scoped`), `tests/fm-backlog-read-lib.test.sh`, `docs/configuration.md` | `bin/fm-tasks-axi-lib.sh` (`fm_tasks_axi_compatible_probe`) | carried | 35a1b8e6 |
| A captain call is read by the `needs_you` lane | `bin/fm-captain-hold.sh` (`fleet_tasks_row`, `fleet_tasks_captain_hold`), `bin/fm-ft-orphans.sh` | `bin/fm-captain-hold.sh` | carried | 35a1b8e6 |
| The one Fleet Tasks stub keeps only the v2 lanes and answers an old name `400 lane_renamed`; `tests/fm-noticed.test.sh` uses it in place of its own copy | `tests/assets/fleet-tasks-stub.py`, `tests/fm-noticed.test.sh`, `tests/fm-ft-orphans.test.sh`, `tests/fm-mate-calls.test.sh`, `tests/fm-backlog-handoff.test.sh`, `tests/fm-remote-backlog-handoff.test.sh` | none | carried | 35a1b8e6 |
| CI installs tasks-axi from `FM_TASKS_AXI_PACKAGE` | `.github/workflows/ci.yml` (three Linux tasks-axi steps, the stock macOS Bash step) | same steps | carried | 35a1b8e6 |

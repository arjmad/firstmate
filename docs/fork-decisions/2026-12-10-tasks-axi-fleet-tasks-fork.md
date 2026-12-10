2026-12-10: Arjun, in the T3 backlog thread, chose to push the Fleet Tasks cutover now and to fork tasks-axi as `arjmad/tasks-axi` ("Fork as arjmad/tasks-axi").
The fork adds `tasks-axi --backend fleet-tasks`, so firstmate installs tasks-axi from the fork's packed release until upstream takes that backend.
The install source is a release tarball because `npm install -g` of a git spec fails under firstmate's npm prefix and a packed git spec ships no built `dist`.
This home's default backlog backend does not change.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| tasks-axi installs and upgrades from the fork's release tarball, named once as `FM_TASKS_AXI_PACKAGE` | `bin/fm-tasks-axi-lib.sh` (`FM_TASKS_AXI_PACKAGE`), `bin/fm-bootstrap.sh` (`install_cmd`) | `bin/fm-tasks-axi-lib.sh`, `bin/fm-bootstrap.sh` | carried | ac3e1a56 |
| A home whose tasks-axi backend resolves to `fleet-tasks` gets an `OUTDATED: tasks-axi` line, and no verbose availability line, when the installed build's `--backend` choices do not list it; the compatibility verdict is unchanged | `bin/fm-tasks-axi-lib.sh` (`fm_tasks_axi_has_backend`), `bin/fm-bootstrap.sh` (`detect_local_tools`, `tasks_axi_missing_backend`, the verbose `tasks-axi available` fact) | `bin/fm-tasks-axi-lib.sh`, `bin/fm-bootstrap.sh` | carried | ac3e1a56 |
| The bootstrap tests run under a fixture `HOME`, pin the install string once and cover the backend check | `tests/fm-bootstrap.test.sh` (`HOME`, `TASKS_AXI_INSTALL`, `add_tasks_axi`, `test_tasks_axi_selected_backend_capability`) | `tests/fm-bootstrap.test.sh` | carried | ac3e1a56 |
| The install source and the backend check are documented | `docs/configuration.md` ("Missing and outdated tool diagnostics") | `docs/configuration.md` | carried | ac3e1a56 |

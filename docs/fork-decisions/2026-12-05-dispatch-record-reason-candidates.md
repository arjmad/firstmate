PR: #407

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The typed resolver's task record keeps `reason`, the printed reason line or `null`, and `candidates`, the evaluated candidates, on every outcome it writes (deep audit 5 cap-51; row added by the 2026-12-14 upstream sync at 35a1b8e6) | `bin/fm-dispatch-resolve.sh` (`record_task` and its callers, header), `tests/fm-dispatch-resolve.test.sh`, `docs/configuration.md` ("Task record (data/<id>/dispatch-resolution.json)") | the same files | conflicted | 35a1b8e6 |

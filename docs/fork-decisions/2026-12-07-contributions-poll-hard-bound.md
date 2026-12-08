| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The contributions poll fits the watcher's per-check bound on a starved host: its URL pass indexes saved records by task once, and the whole poll runs as a bounded child of itself that is cut two seconds before the bound and never exits with the watcher's 124 | `bin/fm-contributions.sh` (header, `poll` URL pass, `poll` dispatch), `tests/fm-contributions.test.sh` | `bin/fm-contributions.sh` | carried | ac3e1a56 |

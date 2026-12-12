| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| The remote doctor fixture keeps the real `sleep`, so the Linux `--fix` server start waits its 10 s wall-clock bound instead of racing the backgrounded fake server; a fake-server start delay pins that a server needing 1 s is accepted | `tests/fm-remote-doctor.test.sh` (`new_case` sleep stub removed, fake herdr `server` start delay, slow-start Linux case, three Linux cases' `rm -f`) | `tests/fm-remote-doctor.test.sh` | carried | 5091e530 |

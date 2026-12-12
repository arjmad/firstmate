2026-12-04: Arjun answered "build" on his ideas board to having `tests/fm-gotmp.test.sh` derive the libraries its fake `bin/` links from teardown itself.
Each library teardown started sourcing broke that fixture's hand-kept `ln -s` list, and only in CI's portable serial 9, which a local run of the teardown suites does not catch; it cost one CI round on the teardown merge-publication patch.
Decision: the fixture reads the names from teardown's own `for _teardown_source in ... do` list, links every `bin/*-lib.sh` those source from their own directory, and names only the two non-library helpers teardown reaches; its stubs are written first and never replaced, and the backward-compatibility test reuses the one fixture.
No upstream proposal: the hand-kept list grew from this fork's teardown sources.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| gotmp teardown fixture derives its linked libraries from teardown's source list | `tests/fm-gotmp.test.sh` (`TEARDOWN_SOURCES`, `make_fake_root`, `test_teardown_skips_gracefully_without_tasktmp`) | `tests/fm-gotmp.test.sh` | conflicted | 5091e530 |

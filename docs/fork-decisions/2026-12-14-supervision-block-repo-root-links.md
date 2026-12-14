2026-12-14. Render the supervision block's links as repo-root paths.
The protocol docs under `docs/supervision-protocols/` link relative to their own folder.
A session reads the rendered block at the repo root or from its saved copy under `state/.digest-read/`, so those links pointed at paths that do not exist.
`render_snippet` now resolves each local link target against `docs/supervision-protocols/` and collapses `.` and `..` segments, so the source docs still read correctly in place.
This came from finding N2 of the 2026-12-14 harness antipattern audit.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| Rewrite rendered supervision links to repo-root paths | `bin/fm-supervision-instructions.sh` (`repo_root_link`, `rewrite_links`, `render_snippet`) | same file | carried | 35a1b8e6 |
| Fail on an unresolvable link in the rendered block | `tests/fm-supervision-instructions.test.sh` (`test_rendered_links_resolve_from_repo_root`) | same file | carried | 35a1b8e6 |

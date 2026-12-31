2026-11-28: Arjun ruled at the helm grill selector on a ship PR that waits for his return only because its body lacks a `Class:` line, ticking "Allow it (Recommended)".
Decision: while he is away, the away branch actor may add a missing `Class: <word>` line to a ship PR body, and nothing else on a PR; such a PR then merges on green as usual.
It supersedes the away line of the [effort-class split](2026-11-27-effort-class-split.md), under which adding that line was main's, so the PR held for the return.
Decision: `bin/fm-pr-merge.sh --add-class <word>` is the one write path, so the one-line limit is enforced where the merge gates run: away-only, GitHub-only, a known word, a brief that asks for the line, and a body with no Class line that is unchanged since the live verify; it appends that line at most once a run and reads the body back, waits a bounded settle time for a workflow the edit starts, and every live gate then reads the PR again before the merge runs as before.
A wrong Class word, or any other PR body, title, label, or comment change, still waits for him; attended merges and which PRs need the line are unchanged.
No upstream proposal: the Class line and the away posture rule are this fork's.

Superseded on 2026-12-31 by [the dropped effort target](2026-12-31-drop-effort-target.md), which removed the line and this write.

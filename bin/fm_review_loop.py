"""Read trusted, chronological run comments. No forge or model calls here."""
import base64
import hashlib
import json
import os
import re
import sys
from itertools import groupby

CAP = 3
FAMILIES = ("codex", "claude", "gemini")
SHA = r"(?:[a-f0-9]{40}|[a-f0-9]{64})"
RUN = re.compile(
    r"<!-- fm-code-review-run v1 run=(?P<run>[0-9]+-[0-9]+) "
    r"reviewer=(?P<family>codex|claude|gemini) model=(?P<model>[A-Za-z0-9._/:@-]+) "
    rf"head=(?P<head>{SHA}) findings=(?P<count>[0-9]+) "
    r"author=(?P<author>claude|codex|gemini|capture) tier=(?P<tier>standard|high|low) -->"
)
PROOF = re.compile(
    rf"<!-- fm-loop v1 base=(?P<base>[A-Za-z0-9._/-]+) merge=(?P<merge>{SHA}) "
    rf"diff=(?P<diff>{SHA}) blockers=(?P<blockers>[0-9]+) -->"
)


def route(author, tier, available=("codex", "claude"), strict=False):
    """Availability means qualified for this repo, including data access."""
    if tier == "low":
        return []
    # A capture combines edits from an unattended checkout with no model provenance.
    if author == "capture" and tier in ("standard", "high"):
        if not {"codex", "claude"}.issubset(available):
            raise ValueError("capture requires both reviewer families")
        return ["codex", "claude"]
    if tier not in ("standard", "high") or author not in FAMILIES:
        raise ValueError("confirm the author family and risk tier")
    others = [f for f in FAMILIES if f in available and f != author]
    if not others:
        raise ValueError("no independent reviewer available")
    if tier == "standard":
        return others[:1]
    if len(others) == 2:
        return others
    if strict or author not in available:
        raise ValueError("second independent family unavailable, ask the owner")
    return others + [author]  # Transitional high-tier supplemental reviewer.


RECORD = re.compile(rf"<!-- fm-code-review v1 diff=({SHA}) head=({SHA}) -->")
PUBLISHING = re.compile(r"<!-- fm-code-review-publishing v1 run=([0-9]+-[0-9]+) -->")
LINK = re.compile(r"<!-- fm-loop-record run=([0-9]+-[0-9]+) -->")
ANSWER = re.compile(r"Answered ([0-9]+-[0-9]+-(?:claude|codex|gemini)-[0-9]+): (\S.*)")
DETAILS = re.compile(r"<!-- fm-issues v1 ([A-Za-z0-9+/]+=*) -->")


def proof(findings, base, merge, diff):
    """Keep all IDs, shortening the excerpts together to fit one report."""
    items = [f"{r.get('file')}:{r.get('line')} {r.get('summary')} — {r.get('failure_scenario')}"[:1000]
             for r in findings if r.get("severity") != "nit"]
    if len(items) > 10000:
        raise ValueError("too many blockers to publish")
    marker = f"<!-- fm-loop v1 base={base} merge={merge} diff={diff} blockers={len(items)} -->"
    width = 1000
    while width:
        data = json.dumps([s[:width] for s in items], ensure_ascii=False, separators=(",", ":"))
        encoded = base64.b64encode(data.encode()).decode()
        if len(encoded) <= 56000:
            return f"{marker}\n<!-- fm-issues v1 {encoded} -->"
        width //= 2
    return marker  # Count-only evidence still requires every answer.


def issues(row, lines):
    count = int(row["blockers"])
    if count > int(row["count"]) or count > 10000:
        raise ValueError("inconsistent blocker count")
    # Early pilot markers only had counts. Keep their blockers visible too.
    items = ["See original review thread"] * count
    if len(lines) > 2 and lines[2].startswith("<!-- fm-issues"):
        match = DETAILS.fullmatch(lines[2])
        if not match:
            raise ValueError("invalid issue marker")
        items = json.loads(base64.b64decode(match[1], validate=True))
        if not isinstance(items, list) or len(items) != count or not all(isinstance(x, str) for x in items):
            raise ValueError("missing blocker evidence")
    return {f"{row['run']}-{row['family']}-{i}": item for i, item in enumerate(items, 1)}


def revision(row):
    # Legacy runs lack a patch identity, so never combine their budgets.
    if row.get("publishing"):
        return ("publishing", row["run"])
    if "diff" not in row:
        return (row["run"], row["head"], row["author"], row["tier"])
    return tuple(row[k] for k in ("head", "author", "tier", "base", "merge", "diff"))


def complete(rows):
    first = rows[0]
    if any(revision(row) != revision(first) for row in rows):
        raise ValueError("reviewers disagree on the reviewed revision or policy")
    return ("diff" in first and sorted(r["family"] for r in rows)
            == sorted(route(first["author"], first["tier"])))


def history(comments):
    runs = {}
    pending = {}
    publishing = set()
    for comment in comments:
        if comment.get("author_association") not in ("OWNER", "MEMBER", "COLLABORATOR"):
            continue
        lines = (comment.get("body") or "").splitlines()
        if not lines:
            continue
        if lines[0].startswith("<!-- fm-code-review-publishing "):
            marker = PUBLISHING.fullmatch(lines[0])
            if not marker or marker[1] in publishing or marker[1] in runs:
                raise ValueError("invalid publication marker")
            publishing.add(marker[1])
            continue
        record = RECORD.fullmatch(lines[0])
        link = LINK.fullmatch(lines[1]) if len(lines) > 1 else None
        if record and link and runs and link[1] == next(reversed(runs)):
            rows = runs[link[1]]
            answers = [m[1] for line in lines[2:] if (m := ANSWER.fullmatch(line))]
            if (complete(rows) and rows[0]["diff"] == record[1] and rows[0]["head"] == record[2]
                    and sorted(answers) == sorted(pending)):
                rows[0]["recorded"] = True
                pending.clear()
            continue
        if not lines[0].startswith("<!-- fm-code-review-run "):
            continue
        match = RUN.fullmatch(lines[0])
        if not match:
            raise ValueError("malformed review marker")
        row = match.groupdict()
        proof = PROOF.fullmatch(lines[1]) if len(lines) > 1 else None
        if proof:
            row.update(proof.groupdict())
            pending.update(issues(row, lines))
        elif len(lines) > 1 and lines[1].startswith("<!-- fm-loop"):
            raise ValueError("malformed review proof")
        key = row["run"]
        if key in runs:
            # Separate hosts may publish A1 B1 A2 B2. Only coalesce the
            # budget for the same target, never the evidence or the answers.
            for other in reversed(runs):
                first = runs[other][0]
                if (first.get("recorded") or revision(first) != revision(row)
                        or (other != key and "diff" not in row)):
                    raise ValueError("overlapping runs, reconcile with the owner")
                if other == key:
                    break
            if key != next(reversed(runs)) and complete(runs[key]):
                raise ValueError("duplicate completed run")
        runs.setdefault(key, []).append(row)
    for key in publishing:
        if key not in runs:
            # A write may have failed after posting inline findings. Never
            # infer a clean result from the absence of a completed run.
            runs[key] = [{"run": key, "publishing": True}]
    if runs:
        runs[next(reversed(runs))][0]["open"] = pending
    return list(runs.values())


# Owner decision 2026-12-14. Keep private pull request identities out of this
# public fork. These pin the original three heads and one final head per PR.
FOURTH_ROUND = frozenset({
    "18790d35464fb3437b6f4d9e8b08ffa16e5865ecaa88e2149789ebbe890ed0ad",
    "c4cbe151b42503d277b3f327d1e85019e1d96c5f04cb54f3ce2df65145ec0240",
})


def fourth_round_allowed(url, revisions, author, tier, base, merge, head):
    if CAP != 3 or not url or len(revisions) not in (3, 4):
        return False
    if any(rev[1:5] != (author, tier, base, merge) for rev in revisions):
        return False
    prior = [rev[0] for rev in revisions[:3]]
    # The launcher accepts only canonical ASCII URLs. GitHub owner and
    # repository names ignore case, but target branches do not.
    scope = [url.lower(), author, tier, base, merge, prior, head]
    key = hashlib.sha256(json.dumps(scope, separators=(",", ":")).encode()).hexdigest()
    if key not in FOURTH_ROUND:
        return False
    # gh can select an Enterprise login by default. An ambiguous host is
    # a configuration error, never a verdict that can replace a valid status.
    if os.environ.get("GH_HOST") != "github.com":
        raise ValueError("pinned review requires explicit GH_HOST=github.com")
    return True


def plan(runs, author, tier, base, head, diff, merge=None, update_from="", url=""):
    first = runs[-1][0] if runs else {}
    # Status and publish have no author flag. Read the same explicit author
    # attested by the run instead of guessing from a generic T3 branch.
    if author == "recorded":
        author = first.get("author", "codex")
    reviewers = route(author, tier)
    pending = first.get("open", {})
    unknown = any("diff" not in row for rows in runs for row in rows)
    # Two hosts can finish on the same revision before seeing each other.
    # Charge one round for consecutive identical targets. Keep every report
    # for blocker accounting and never splice partial pairs into one run.
    revisions = [key for key, _ in groupby(runs, key=lambda rows: revision(rows[0]))]
    rounds = len(revisions)
    result = dict(rounds=rounds, author=author, reviewers=reviewers, recorded=False,
                  open=pending, blockers=None if unknown else len(pending),
                  supplemental=author if author in reviewers else None)
    if first.get("publishing"):
        return dict(result, action="escalate", reason="interrupted publication, inspect the PR threads")
    extra = fourth_round_allowed(url, revisions, author, tier, base, merge, head)
    # A fourth report may only cover that exact revision, never start a fifth.
    if rounds > CAP and (not extra or revisions[-1] != (head, author, tier, base, merge, diff)):
        return dict(result, action="escalate", reason="round limit exceeded")
    if unknown:
        return dict(result, action="escalate", reason="legacy runs lack revision and blocker evidence")
    if any(not complete(rows) for rows in runs):
        return dict(result, action="escalate", reason="incomplete or duplicate reviewer evidence")
    if not reviewers:
        return dict(result, action="escalate" if pending else "checks")
    if not runs:
        return dict(result, action="full")
    same = (first["author"] == author and first["tier"] == tier
            and first["base"] == base)
    if same and first["merge"] == merge and first["diff"] == diff and first["head"] == head:
        # An interrupted capture may resume only when every report for
        # this revision is clean, including nonblocking findings.
        clean = all(int(r["count"]) == 0 for rows in reversed(runs)
                    if revision(rows[0]) == revision(first) for r in rows)
        return dict(result, action="covered", run=first["run"],
                    recorded=bool(first.get("recorded")),
                    by=" ".join(r["family"] + ":" + r["model"] for r in runs[-1]),
                    reviewed_head=first["head"], clean=clean and not pending)
    if rounds >= CAP and not extra:
        return dict(result, action="escalate", reason="three review rounds used")
    # An update-branch merge may receive a new delta review, never a
    # carried record. Require the original patch and both historical refs.
    base_update = (first["diff"] == diff and diff != head
                   and update_from == first["head"] + ":" + first["merge"])
    if same and merge and (first["merge"] == merge or base_update) and first["head"] != head:
        return dict(result, action="delta", previous=first["head"])
    return dict(result, action="escalate", reason="cannot safely limit follow-up to the new diff")


if __name__ == "__main__":
    try:
        if sys.argv[1] == "--proof":
            print(proof(json.load(sys.stdin), *sys.argv[2:]))
            sys.exit(0)
        records = history(json.loads(line) for line in sys.stdin)
        print(json.dumps(plan(records, *sys.argv[1:]), separators=(",", ":")))
    except (ValueError, KeyError, TypeError, AttributeError) as error:
        sys.exit(f"error: cannot plan review: {error}")

"""Read trusted, chronological run comments. No forge or model calls here."""
import base64
import json
import re
import sys

CAP = 3
FAMILIES = ("codex", "claude", "gemini")
SHA = r"(?:[a-f0-9]{40}|[a-f0-9]{64})"
RUN = re.compile(
    r"<!-- fm-code-review-run v1 run=(?P<run>[0-9]+-[0-9]+) "
    r"reviewer=(?P<family>codex|claude|gemini) model=(?P<model>[A-Za-z0-9._/:@-]+) "
    rf"head=(?P<head>{SHA}) findings=(?P<count>[0-9]+) "
    r"author=(?P<author>claude|codex|gemini) tier=(?P<tier>standard|high|low) -->"
)
PROOF = re.compile(
    rf"<!-- fm-loop v1 base=(?P<base>[A-Za-z0-9._/-]+) merge=(?P<merge>{SHA}) "
    rf"diff=(?P<diff>{SHA}) blockers=(?P<blockers>[0-9]+) -->"
)


def route(author, tier, available=("codex", "claude"), strict=False):
    """Availability means qualified for this repo, including data access."""
    if tier == "low":
        return []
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


RECORD = re.compile(rf"<!-- fm-code-review v1 diff=({SHA}) head={SHA} -->")
LINK = re.compile(r"<!-- fm-loop-record run=([0-9]+-[0-9]+) -->")
ANSWER = re.compile(r"Answered ([0-9]+-[0-9]+-(?:claude|codex|gemini)-[0-9]+): (\S.*)")
DETAILS = re.compile(r"<!-- fm-issues v1 ([A-Za-z0-9+/]+=*) -->")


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


def complete(rows):
    first = rows[0]
    keys = ("head", "author", "tier", "base", "merge", "diff")
    if any(any(row.get(k) != first.get(k) for k in keys) for row in rows):
        raise ValueError("reviewers disagree on the reviewed revision or policy")
    return ("diff" in first and sorted(r["family"] for r in rows)
            == sorted(route(first["author"], first["tier"])))


def history(comments):
    runs = {}
    pending = {}
    for comment in comments:
        if comment.get("author_association") not in ("OWNER", "MEMBER", "COLLABORATOR"):
            continue
        lines = (comment.get("body") or "").splitlines()
        if not lines:
            continue
        record = RECORD.fullmatch(lines[0])
        link = LINK.fullmatch(lines[1]) if len(lines) > 1 else None
        if record and link and runs and link[1] == next(reversed(runs)):
            rows = runs[link[1]]
            answers = [m[1] for line in lines[2:] if (m := ANSWER.fullmatch(line))]
            if (complete(rows) and rows[0]["diff"] == record[1]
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
        if key in runs and (key != next(reversed(runs)) or runs[key][0].get("recorded")):
            raise ValueError("overlapping runs, reconcile with the owner")
        runs.setdefault(key, []).append(row)
    if runs:
        runs[next(reversed(runs))][0]["open"] = pending
    return list(runs.values())


def plan(runs, author, tier, base, head, diff, merge=None):
    first = runs[-1][0] if runs else {}
    # Status and publish have no author flag. Read the same explicit author
    # attested by the run instead of guessing from a generic T3 branch.
    if author == "recorded":
        author = first.get("author", "codex")
    reviewers = route(author, tier)
    pending = first.get("open", {})
    unknown = any("diff" not in row for rows in runs for row in rows)
    result = dict(rounds=len(runs), author=author, reviewers=reviewers, recorded=False,
                  open=pending, blockers=None if unknown else len(pending),
                  supplemental=author if author in reviewers else None)
    if len(runs) > CAP:
        return dict(result, action="escalate", reason="round limit exceeded")
    if unknown:
        return dict(result, action="escalate", reason="legacy runs lack revision and blocker evidence")
    if not reviewers:
        return dict(result, action="escalate" if pending else "checks")
    if not runs:
        return dict(result, action="full")
    same = (complete(runs[-1]) and first["author"] == author and first["tier"] == tier
            and first["base"] == base)
    if same and first["diff"] == diff:
        return dict(result, action="covered", run=first["run"],
                    recorded=bool(first.get("recorded")),
                    by=" ".join(r["family"] + ":" + r["model"] for r in runs[-1]),
                    reviewed_head=first["head"])
    if len(runs) == CAP:
        return dict(result, action="escalate", reason="three review rounds used")
    if same and merge and first["merge"] == merge and first["head"] != head:
        return dict(result, action="delta", previous=first["head"])
    return dict(result, action="escalate", reason="cannot safely limit follow-up to the new diff")


if __name__ == "__main__":
    try:
        records = history(json.loads(line) for line in sys.stdin)
        print(json.dumps(plan(records, *sys.argv[1:])))
    except (ValueError, KeyError, TypeError, AttributeError) as error:
        sys.exit(f"error: cannot plan review: {error}")

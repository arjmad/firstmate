"""Read trusted, chronological run comments. No forge or model calls here."""
import base64
import json
import re
import sys
from itertools import groupby, zip_longest

CAP = 10
# From this round on an unresolved plan also tells the author to stop patching.
STEP_BACK = 3
STEP_BACK_ADVICE = ("Reviews are not converging. Before the next push, read every open finding together and fix "
                    "their shared cause everywhere it occurs, simplify the change or split the pull request.")
FAMILIES = ("codex", "claude", "gemini")
SHA = r"(?:[a-f0-9]{40}|[a-f0-9]{64})"
RUN = re.compile(
    r"<!-- fm-code-review-run v1 run=(?P<run>[0-9]+-[0-9]+) "
    r"reviewer=(?P<family>codex|claude|gemini) model=(?P<model>[A-Za-z0-9._/:@-]+) "
    rf"head=(?P<head>{SHA}) findings=(?P<count>[0-9]+) "
    r"author=(?P<author>claude|codex|gemini|capture) tier=(?P<tier>standard|high|low) -->"
)
PATCH = re.compile(rf"<!-- fm-patch v1 ({SHA}) -->")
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
EXTENSION = re.compile(r"<!-- fm-code-review-extension v1 pr=(https://\S+) decision=([A-Za-z0-9_][A-Za-z0-9._-]*) -->")
TRUSTED = ("OWNER", "MEMBER", "COLLABORATOR")


def extensions(comments, pr):
    """Each owner decision posted for this PR, and whether it adds a round.

    Only a grant first posted at the cap does. One spent under the lower cap
    before 2026-12-16 stays used and never adds to the present one.
    """
    granted = {}
    for i, comment in enumerate(comments):
        first = (comment.get("body") or "").partition("\n")[0].rstrip("\r")
        if (comment.get("author_association") not in TRUSTED
                or not first.startswith("<!-- fm-code-review-extension ")):
            continue
        marker = EXTENSION.fullmatch(first)
        if not marker:
            raise ValueError("malformed extension marker")
        # GitHub names are case-insensitive, so one PR has several spellings.
        if marker[1].lower() == pr.lower():
            granted.setdefault(marker[2], used(history(comments[:i])) >= CAP)
    return granted


def grantable(comments, pr, decision):
    """Refuse a grant that would add nothing, before its marker is posted."""
    if decision in extensions(comments, pr):
        raise ValueError(f"decision {decision} already granted {pr} its one extra round; another round needs a new decision")
    rounds = used(history(comments))
    if rounds < CAP:
        raise ValueError(f"{pr} has used {rounds} of {CAP} review rounds, so it needs no extra round yet")


def approval(row, pr, decision):
    """The owner's recorded words, or ValueError unless they grant pr a round.

    docs/fork-decisions/2026-12-15-review-round-extension.md owns the rule.
    """
    task = row["task"]
    meta = task.get("meta") or {}
    if task["id"] != decision:
        raise ValueError(f"the backlog answered with another row, {task['id']}")
    if task["kind"] != "captain":
        raise ValueError("the row is not a captain decision")
    if task["state"] != "done" or task.get("held") or task.get("hold"):
        raise ValueError("the decision is still open or held")
    answer = meta.get("proof_json") or {}
    words = (answer.get("captain_words") or "").strip()
    # Answers are prepended, so the body opens with the newest record. Both
    # copies must agree, because the body alone can be edited as a note.
    header, _, recorded = task["body"].partition("\n\nCaptain decision:\n")
    header = header.splitlines()
    if (not words or header[:1] != ["Resolution recorded by fm-captain-hold."]
            or "" in header or "Resolution mode: answered" not in header
            or not (recorded + "\n").startswith(words + "\n")):
        raise ValueError("the row records no answer from the owner")
    number = pr.rpartition("/")[2]
    options = meta.get("options_json") or {}
    text = "\n".join(str(part) for part in (
        task["title"], options.get("ask"), options.get("note"), task["body"]))
    named = {m[0].lower() for m in re.finditer(r"https://[\w.-]+/[\w.-]+/[\w.-]+/pull/([0-9]+)", text)
             if m[1] == number}
    if named != {pr.lower()}:
        raise ValueError(f"the decision does not name {pr} as its only pull request {number}")
    # A typed answer is judged on its own first line, because the store may keep
    # a later quoted "Answer:" line as the choice. Only a button answer, which
    # keyed_decision_text in fm-captain-hold.sh opens this way, is judged on it.
    chosen = words.splitlines()[0]
    if chosen.startswith("Captain answered this call through "):
        chosen = answer.get("captain_decision") or ""
    if not re.match(
            r"(?:(?:yes, )?(?:approve|allow|grant) )?(?:one|an) (?:extra|more|additional) (?:review )?round "
            rf"for (?:(?:PR )?#?{number}|{re.escape(pr)})(?: only)?(?:\.(?:\s|$)|$)", chosen, re.IGNORECASE):
        raise ValueError(f"the recorded answer does not approve one extra round for PR {number}: {chosen}")
    return words


def proof(findings, base, merge, diff, patch=""):
    """Keep all IDs, shortening the excerpts together to fit one report."""
    items = [f"{r.get('file')}:{r.get('line')} {r.get('summary')} — {r.get('failure_scenario')}"[:1000]
             for r in findings if r.get("severity") != "nit"]
    if len(items) > 10000:
        raise ValueError("too many blockers to publish")
    # Keep the existing proof and issues lines readable on older hosts.
    exact = f"\n<!-- fm-patch v1 {patch} -->" if patch else ""
    marker = f"<!-- fm-loop v1 base={base} merge={merge} diff={diff} blockers={len(items)} -->"
    width = 1000
    while width:
        data = json.dumps([s[:width] for s in items], ensure_ascii=False, separators=(",", ":"))
        encoded = base64.b64encode(data.encode()).decode()
        if len(encoded) <= 56000:
            return f"{marker}\n<!-- fm-issues v1 {encoded} -->{exact}"
        width //= 2
    return marker + exact  # Count-only evidence still requires every answer.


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
    if any(revision(row) != revision(first) or row.get("patch") != first.get("patch") for row in rows):
        raise ValueError("reviewers disagree on the reviewed revision or policy")
    return ("diff" in first and sorted(r["family"] for r in rows)
            == sorted(route(first["author"], first["tier"])))


def history(comments):
    runs = {}
    pending = {}
    publishing = set()
    for comment in comments:
        if comment.get("author_association") not in TRUSTED:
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
            for line in lines[2:]:
                if line.startswith("<!-- fm-patch"):
                    exact = PATCH.fullmatch(line)
                    if not exact or "patch" in row:
                        raise ValueError("invalid or duplicate patch evidence")
                    row["patch"] = exact[1]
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


def used(runs):
    """Rounds spent. Two hosts can finish on the same revision before seeing
    each other, so charge one round for consecutive identical targets. A
    run missing any required report spends none, and plan escalates it."""
    finished = [rows for rows in runs if complete(rows)]
    return sum(1 for _ in groupby(finished, key=lambda rows: revision(rows[0])))


def same_patch(local, served):
    """Compare git diff --full-index with the PR, including hunk positions."""
    index = re.compile(rb"index ([0-9a-f]{7,64})\.\.([0-9a-f]{7,64})( [0-7]+)?\n")
    for a, b in zip_longest(local, served):
        if a is None or b is None:
            return False
        if a == b:
            continue
        # Git's language driver supplies an optional heading after the
        # coordinates. No line of actual hunk content starts with '@@'.
        if a.startswith(b"@@ "):
            coordinates, marker, _ = a.partition(b" @@")
            if marker and b.startswith(coordinates + marker):
                continue
        left, right = index.fullmatch(a), index.fullmatch(b)
        if not left or not right or left[3] != right[3]:
            return False
        if not all(left[i].startswith(right[i]) for i in (1, 2)):
            return False
    return True


def plan(runs, author, tier, base, head, diff, merge=None, update_from="", extra=0):
    first = runs[-1][0] if runs else {}
    # Status and publish have no author flag. Read the same explicit author
    # attested by the run instead of guessing from a generic T3 branch.
    if author == "recorded":
        author = first.get("author", "codex")
    reviewers = route(author, tier)
    pending = first.get("open", {})
    unknown = any("diff" not in row for rows in runs for row in rows)
    # Keep every report for blocker accounting and never splice partial pairs
    # into one run.
    rounds = used(runs)
    limit = CAP + extra
    result = dict(rounds=rounds, limit=limit, author=author, reviewers=reviewers, recorded=False,
                  open=pending, blockers=None if unknown else len(pending),
                  supplemental=author if author in reviewers else None)
    if pending and STEP_BACK <= rounds < limit:
        result["step_back"] = STEP_BACK_ADVICE
    if first.get("publishing"):
        return dict(result, action="escalate", reason="interrupted publication, inspect the PR threads")
    if rounds > limit:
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
        # this revision holds no blocker. Notes hold nothing, as in a fresh run.
        clean = all(int(r["blockers"]) == 0 for rows in reversed(runs)
                    if revision(rows[0]) == revision(first) for r in rows)
        # Only consecutive reports for this revision share a round. The
        # newest verified comparison must match the live patch, even when
        # another host posted a report without the optional fingerprint.
        patch = None
        for rows in reversed(runs):
            if revision(rows[0]) != revision(first):
                break
            if "patch" in rows[0]:
                patch = rows[0]["patch"]
                break
        return dict(result, action="covered", run=first["run"],
                    recorded=bool(first.get("recorded")),
                    by=" ".join(r["family"] + ":" + r["model"] for r in runs[-1]),
                    reviewed_head=first["head"], patch=patch, clean=clean and not pending)
    if rounds == limit:
        return dict(result, action="escalate", reason=f"all {limit} review rounds used, {extra} of them by owner extension"
                    if extra else f"all {CAP} review rounds used")
    # A delta cannot answer for another tier's reviewers, so start over on
    # the whole change. The earlier rounds and open blockers still count.
    if first["tier"] != tier and first["author"] == author and first["base"] == base:
        return dict(result, action="full")
    # An update-branch merge may receive a new delta review, never a
    # carried record. Require the original patch and both historical refs.
    base_update = (first["diff"] == diff and diff != head
                   and update_from == first["head"] + ":" + first["merge"])
    if same and merge and (first["merge"] == merge or base_update) and first["head"] != head:
        return dict(result, action="delta", previous=first["head"])
    # A new merge base mixes the base's changes into the follow-up, so no
    # delta is provable. Start over on the whole change, as for a new tier.
    if same and merge and first["merge"] != merge and first["head"] != head:
        return dict(result, action="full", base_changed=True)
    return dict(result, action="escalate", reason="cannot safely limit follow-up to the new diff")


if __name__ == "__main__":
    try:
        if sys.argv[1] == "--same-patch":
            with open(sys.argv[2], "rb") as served:
                sys.exit(0 if same_patch(sys.stdin.buffer, served) else 1)
        if sys.argv[1] == "--proof":
            print(proof(json.load(sys.stdin), *sys.argv[2:]))
            sys.exit(0)
        if sys.argv[1] == "--approval":
            print(approval(json.load(sys.stdin), *sys.argv[2:]))
            sys.exit(0)
        comments = [json.loads(line) for line in sys.stdin]
        if sys.argv[1] == "--extensions":
            print("\n".join(sorted(extensions(comments, sys.argv[2]))))
            sys.exit(0)
        if sys.argv[1] == "--grantable":
            grantable(comments, *sys.argv[2:])
            sys.exit(0)
        *target, pr = sys.argv[1:]
        result = plan(history(comments), *target, extra=sum(extensions(comments, pr).values()))
        print(json.dumps(result, separators=(",", ":")))
    except (ValueError, KeyError, TypeError, AttributeError) as error:
        doing = "accept the decision" if sys.argv[1:2] in (["--approval"], ["--grantable"]) else "plan review"
        sys.exit(f"error: cannot {doing}: {error}")

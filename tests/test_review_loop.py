"""python3 -B tests/test_review_loop.py"""
import hashlib
import json
import os
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bin'))
from fm_review_loop import FAMILIES, history, plan, proof, route

HEAD, DIFF, BASE, NEXT = [c * 40 for c in "abcd"]


def comment(run="1-1", family="claude", tier="standard", *, proof=True, **overrides):
    body = (f"<!-- fm-code-review-run v1 run={run} reviewer={family} model=test "
            f"head={HEAD} findings=1 author=codex tier={tier} -->")
    if proof:
        body += f"\n<!-- fm-loop v1 base=main merge={BASE} diff={DIFF} blockers=1 -->"
    return dict({"author_association": "OWNER", "body": body}, **overrides)


def record(run="1-1", answers="", diff=DIFF):
    return dict(author_association="OWNER", body=(
        f"<!-- fm-code-review v1 diff={diff} head={HEAD} -->\n"
        f"<!-- fm-loop-record run={run} -->\n{answers}"))


def decide(*comments, tier="standard", head=HEAD, diff=DIFF, merge=BASE, base="main"):
    return plan(history(comments), "codex", tier, base, head, diff, merge)


class ReviewLoop(unittest.TestCase):
    def test_report_bounds_encoded_evidence_without_dropping_ids(self):
        row = comment()
        marker = row["body"].splitlines()[0].replace("findings=1", "findings=60")
        evidence = proof([{"summary": "☁" * 1000, "severity": "blocking"}] * 60, "main", BASE, DIFF)
        self.assertLess(len(evidence.encode()), 60000)
        result = decide(comment(body=marker + "\n" + evidence))
        self.assertEqual(result["blockers"], 60)
        self.assertIn("☁", result["open"]["1-1-claude-60"])
        with self.assertRaises(ValueError):
            proof([{}] * 10001, "main", BASE, DIFF)

    def test_routing(self):
        for author in FAMILIES:
            self.assertEqual(route(author, "low"), [])
            standard = route(author, "standard", FAMILIES)
            self.assertEqual(len(standard), 1)
            self.assertNotIn(author, standard)
            self.assertEqual(set(route(author, "high", FAMILIES)), set(FAMILIES) - {author})
        self.assertEqual(decide(tier="high")["supplemental"], "codex")
        with self.assertRaises(ValueError):
            route("codex", "high", strict=True)
        with self.assertRaises(ValueError):
            route("unknown", "standard")
        with self.assertRaises(ValueError):
            route("claude", "standard", ["claude"])

    def test_pair_requires_both_at_one_revision(self):
        a, b = [comment(family=f, tier="high") for f in ("codex", "claude")]
        self.assertEqual(decide(a, tier="high")["action"], "escalate")
        self.assertEqual(decide(a, a, tier="high")["action"], "escalate")
        result = decide(a, b, tier="high")
        self.assertEqual((result["action"], result["rounds"], result["blockers"]), ("covered", 1, 2))
        with self.assertRaises(ValueError):
            decide(a, dict(b, body=b["body"].replace(HEAD, NEXT)), tier="high")

    def test_no_unproven_coverage(self):
        self.assertEqual(decide(comment(author_association="NONE"))["action"], "full")
        for c in (comment(proof=False), comment(family="codex")):
            self.assertEqual(decide(c)["action"], "escalate")
        with self.assertRaises(ValueError):
            decide(comment(), comment("2-2"), comment())
        with self.assertRaises(ValueError):
            decide(comment(body="<!-- fm-code-review-run v1 malformed -->"))

    def test_unverified_previous_results_do_not_look_clean(self):
        result = decide(comment(proof=False), comment("2-2"))
        self.assertIsNone(result["blockers"])
        self.assertEqual(result["action"], "escalate")
        self.assertEqual(decide(comment(proof=False), tier="low")["action"], "escalate")

    def test_high_requires_identical_review_scope_and_each_answer(self):
        a, b = [comment(family=f, tier="high") for f in ("codex", "claude")]
        answer = "Answered 1-1-claude-1: confirmed contract in fixture"
        for text in (answer, answer + "\n" + answer):
            self.assertFalse(decide(a, b, record(answers=text), tier="high")["recorded"])
        ok = record(answers=answer + "\nAnswered 1-1-codex-1: verified caller input")
        self.assertTrue(decide(a, b, ok, tier="high")["recorded"])
        self.assertFalse(decide(a, b, ok, tier="high", base="release")["recorded"])

    def test_rebase_retarget_and_risk_increase(self):
        self.assertEqual(decide(comment(), head=NEXT)["action"], "delta")
        self.assertEqual(decide(comment(), diff=NEXT)["action"], "escalate")
        self.assertEqual(decide(comment(), base="release")["action"], "escalate")
        self.assertEqual(decide(comment(), tier="high")["action"], "escalate")
        self.assertEqual(decide(comment(), head=NEXT, diff=NEXT)["action"], "delta")
        self.assertEqual(decide(comment(), head=NEXT, diff=NEXT, merge=NEXT)["action"], "escalate")

    def test_only_the_current_run_and_each_named_answer_count(self):
        first = comment()
        second = comment("2-1")
        answer = "Answered 1-1-claude-1: contract confirmed in test"
        for invalid in (record(), record(answers="Answered: done"),
                        record(answers=answer, diff=NEXT), record(answers=answer.replace("1-1", "2-1")),
                        dict(record(answers=answer), author_association="NONE")):
            self.assertFalse(decide(first, invalid)["recorded"])
        ok = record(answers=answer)
        self.assertTrue(decide(first, ok)["recorded"])
        self.assertFalse(decide(first, ok, second)["recorded"])
        self.assertEqual(decide(first, ok, second)["blockers"], 1)
        self.assertEqual(decide(first, second)["blockers"], 2)

    def test_prior_blocker_survives_a_clean_follow_up_and_lower_tier(self):
        first = comment()
        clean = comment("2-2")
        clean["body"] = clean["body"].replace("blockers=1", "blockers=0")
        result = decide(first, clean, record("2-2"))
        self.assertFalse(result["recorded"])
        self.assertEqual(list(result["open"]), ["1-1-claude-1"])
        self.assertEqual(decide(first, tier="low")["action"], "escalate")

    def test_concurrent_reports_share_the_round_but_keep_all_blockers(self):
        a, b = comment(), comment("2-2")
        result = decide(a, b)
        self.assertEqual(result["rounds"], 1)
        self.assertEqual(set(result["open"]), {"1-1-claude-1", "2-2-claude-1"})
        self.assertFalse(decide(a, b, record("2-2", "Answered 2-2-claude-1: tested"))["recorded"])
        partial = comment("3-3", family="codex", tier="high")
        self.assertEqual(decide(partial, a)["action"], "escalate")

    def test_interleaved_complete_pairs_keep_their_own_evidence(self):
        a, b, c, d = [comment(run, family=f, tier="high")
                      for f in ("codex", "claude") for run in ("1-1", "2-2")]
        for rows in ((a, b, c, d), (a, b, d, c)):
            result = decide(*rows, tier="high")
            self.assertEqual((result["action"], result["rounds"], result["blockers"]),
                             ("covered", 1, 4))
            self.assertFalse(result["clean"])
        self.assertEqual(decide(a, b, d, tier="high")["action"], "escalate")
        with self.assertRaises(ValueError):
            decide(a, dict(b, body=b["body"].replace(HEAD, NEXT)), c, d, tier="high")

    def test_oversized_patch_needs_the_same_merge_base(self):
        row = comment()
        row["body"] = row["body"].replace(DIFF, HEAD)
        self.assertEqual(decide(row, diff=HEAD)["action"], "covered")
        for merge in (NEXT, None):
            self.assertEqual(decide(row, diff=HEAD, merge=merge)["action"], "escalate")

    def test_interrupt_and_low_risk_do_not_erase_missing_evidence(self):
        marker = comment(body="<!-- fm-code-review-publishing v1 run=1-1 -->")
        for tier in ("low", "standard"):
            self.assertEqual(decide(marker, tier=tier)["action"], "escalate")
            self.assertEqual(decide(marker, comment("2-2"), tier=tier)["action"], "escalate")
            self.assertEqual(decide(comment(tier="high"), tier=tier)["action"], "escalate")
        self.assertEqual(decide(marker, comment())["action"], "covered")

    def test_capture_requires_both_even_at_standard(self):
        self.assertEqual(route("capture", "standard"), ["codex", "claude"])
        with self.assertRaises(ValueError):
            route("capture", "standard", ["codex"])

    def test_matching_patch_on_another_head_is_not_recorded(self):
        ok = record(answers="Answered 1-1-claude-1: tested")
        self.assertFalse(decide(comment(), ok, head=NEXT)["recorded"])

    @patch.dict(os.environ, GH_HOST="github.com")
    def test_owner_exception_limits_review_to_one_pinned_delta(self):
        url = "https://github.com/example/project/pull/42"
        heads = [c * 40 for c in "123"]
        scope = [url, "codex", "high", "main", BASE, heads, HEAD]
        digest = hashlib.sha256(json.dumps(scope, separators=(",", ":")).encode()).hexdigest()

        def pair(i, head):
            rows = [comment(f"{i}-1", f, "high") for f in ("claude", "codex")]
            for row in rows:
                row["body"] = row["body"].replace(HEAD, head)
            return rows

        rows = [row for i, h in enumerate(heads, 1) for row in pair(i, h)]
        def check(comments, **changes):
            args = dict(author="codex", tier="high", base="main", merge=BASE,
                        head=HEAD, diff=DIFF, url=url)
            return plan(history(comments), **dict(args, **changes))

        self.assertEqual(check(rows)["action"], "escalate")
        with patch("fm_review_loop.FOURTH_ROUND", {digest}):
            mixed = url.replace("example/project", "Example/PROJECT")
            self.assertEqual(check(rows, url=mixed)["action"], "delta")
            delta = check(rows)
            self.assertEqual((delta["action"], delta["previous"]), ("delta", heads[-1]))
            self.assertEqual(delta["reviewers"], ["claude", "codex"])
            self.assertEqual(delta["blockers"], 6)
            for change in (dict(url=""), dict(url=url+"1"), dict(head=NEXT),
                           dict(base="Main"), dict(url=url.replace("github.com", "example.ghe.com")),
                           dict(merge=NEXT), dict(author="claude"),
                           dict(tier="standard"), dict(url=url.replace("example", "other"))):
                self.assertEqual(check(rows, **change)["action"], "escalate", change)
            self.assertEqual(check(pair(1, NEXT) + rows[2:])["action"], "escalate")
            final = rows + pair(4, HEAD)
            self.assertEqual(check(final[:-1])["action"], "escalate")
            covered = check(final, author="recorded")
            self.assertEqual((covered["action"], covered["blockers"]), ("covered", 8))
            self.assertFalse(covered["recorded"])
            answers = "\n".join(f"Answered {key}: tested" for key in covered["open"])
            recorded = final + [record("4-1", answers)]
            self.assertTrue(check(recorded, author="recorded", url=mixed)["recorded"])
            for host in (None, "", "company.ghe.com"):
                with self.subTest(host=host), patch.dict(os.environ):
                    if host is None:
                        del os.environ["GH_HOST"]
                    else:
                        os.environ["GH_HOST"] = host
                    for evidence in (rows, recorded):
                        with self.assertRaisesRegex(ValueError, "explicit GH_HOST=github.com"):
                            check(evidence, author="recorded")
                    self.assertEqual(check(rows, url=url+"1")["action"], "escalate")
            self.assertTrue(check(recorded, author="recorded")["recorded"])
            self.assertEqual(check(recorded, head=NEXT)["action"], "escalate")
            self.assertEqual(check(final, diff=NEXT)["action"], "escalate")
            self.assertEqual(check(rows + pair(4, NEXT))["action"], "escalate")
            self.assertEqual(check(final + pair(5, NEXT))["action"], "escalate")

    def test_cap_requires_resolution(self):
        rounds = [comment(f"{i}-2") for i in range(1, 5)]
        for row, rev, patch in zip(rounds, "efa1", "23b4"):
            row["body"] = row["body"].replace(HEAD, rev * 40).replace(DIFF, patch * 40)
        self.assertEqual(decide(*rounds[:3])["action"], "covered")
        self.assertEqual(decide(*rounds[:3], diff=NEXT)["action"], "escalate")
        self.assertEqual(decide(*rounds)["action"], "escalate")


if __name__ == "__main__":
    unittest.main()

"""python3 -B tests/test_review_loop.py"""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bin'))
from fm_review_loop import CAP, FAMILIES, STEP_BACK, approval, extensions, grantable, history, plan, proof, route

HEAD, DIFF, BASE, NEXT = [c * 40 for c in "abcd"]
PR = "https://github.com/example/repo/pull/12"
SPENT = f"all {CAP} review rounds used"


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
    return plan(history(comments), "codex", tier, base, head, diff, merge,
                extra=sum(extensions(comments, PR).values()))


def extension(decision="extra-round-a", pr=PR, **overrides):
    return dict({"author_association": "OWNER", "body": (
        f"<!-- fm-code-review-extension v1 pr={pr} decision={decision} -->\nOne extra round.")}, **overrides)


def spent(count, tier="standard"):
    """Rounds on different revisions, each leaving one blocker open."""
    rows = [comment(f"{i}-2", tier=tier) for i in range(1, count + 1)]
    for i, row in enumerate(rows, 1):
        row["body"] = row["body"].replace(HEAD, at(i)["head"]).replace(DIFF, at(i)["diff"])
    return rows


def at(i):
    """The revision that round i of spent() reviewed."""
    return {"head": f"{i:02x}" * 20, "diff": f"{i + 128:02x}" * 20}


def decision(words="Approve one extra round for PR 12. Keep all checks and hold deployment until they pass.",
             mode="answered", note=f"The app PR {PR} used all its review rounds.", chosen=None, **overrides):
    body = ("Resolution recorded by fm-captain-hold.\nDecision digest: 0\n"
            f"Resolution mode: {mode}\nResolved at: 2026-12-16T03:14:02Z\n\n"
            f"Captain decision:\n{words}\n\nOwner: arjun\n")
    return {"task": dict({
        "id": "extra-round-a", "title": "Allow one extra review round", "state": "done", "kind": "captain",
        "hold": None, "held": False, "body": body,
        "meta": {"options_json": {"ask": "Allow one extra round for 12 only?", "note": note},
                 "proof_json": {"captain_words": words, "captain_decision": chosen or words.splitlines()[0]}}},
        **overrides)}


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

    def written(self, i, *families, author="claude", tier="high"):
        """Round i's reports, one per family, on a revision of its own."""
        rows = [comment(f"{i}-2", family=family, tier=tier) for family in families]
        for row in rows:
            row["body"] = (row["body"].replace(HEAD, at(i)["head"]).replace(DIFF, at(i)["diff"])
                           .replace("author=codex", f"author={author}"))
        return rows

    def next_round(self, *rows, author="claude", tier="high", **target):
        target = dict({"head": HEAD, "diff": DIFF}, **target)
        return plan(history(rows), author, tier, "main", target["head"], target["diff"], BASE)

    def test_codex_alone_reviews_after_two_rounds_by_both(self):
        both = ("codex", "claude")
        one, two = self.written(1, *both), self.written(2, *both)
        self.assertEqual(self.next_round(*one)["reviewers"], ["codex", "claude"])
        result = self.next_round(*one, *two)
        self.assertEqual((result["action"], result["reviewers"], result["supplemental"]), ("delta", ["codex"], None))
        rows = one + two + self.written(3, "codex")
        self.assertEqual((self.next_round(*rows)["action"], self.next_round(*rows)["rounds"]), ("delta", 3))
        covered = self.next_round(*rows, **at(3))
        self.assertEqual((covered["action"], covered["by"]), ("covered", "codex:test"))
        answers = "\n".join(f"Answered {i}-2-{f}-1: tested" for i in (1, 2) for f in both) + "\nAnswered 3-2-codex-1: tested"
        ok = record("3-2", answers, diff=at(3)["diff"])
        ok["body"] = ok["body"].replace(HEAD, at(3)["head"])
        self.assertTrue(self.next_round(*rows, ok, **at(3))["recorded"])
        # An older host still runs both in a later round.
        self.assertEqual(self.next_round(*one, *two, *self.written(3, *both))["rounds"], 3)

    def test_codex_alone_is_never_enough_sooner_or_for_another_author(self):
        both = ("codex", "claude")
        early = self.written(1, *both) + self.written(2, "codex")
        self.assertEqual(self.next_round(*early)["action"], "escalate")
        late = self.written(1, *both) + self.written(2, *both) + self.written(3, "claude")
        self.assertEqual(self.next_round(*late)["action"], "escalate")
        # The same revision reviewed twice by two hosts is one round.
        twice = self.written(1, *both)
        again = [dict(row, body=row["body"].replace("run=1-2", "run=9-2")) for row in twice]
        self.assertEqual(self.next_round(*twice, *again)["reviewers"], ["codex", "claude"])
        # Rounds before the pull request became high tier do not count.
        raised = self.written(1, "codex", tier="standard") + self.written(2, "codex", tier="standard")
        self.assertEqual(self.next_round(*raised)["reviewers"], ["codex", "claude"])
        # Nor do those before it left the high tier and came back.
        back = self.written(1, *both) + self.written(2, *both) + self.written(3, "codex", tier="standard")
        result = self.next_round(*back)
        self.assertEqual((result["action"], result["reviewers"]), ("full", ["codex", "claude"]))
        back += self.written(4, *both)
        self.assertEqual(self.next_round(*back)["reviewers"], ["codex", "claude"])
        self.assertEqual(self.next_round(*back, *self.written(5, *both))["reviewers"], ["codex"])
        for author in ("codex", "capture"):
            with self.subTest(author=author):
                rows = [row for i in (1, 2) for row in self.written(i, *both, author=author)]
                self.assertEqual(sorted(self.next_round(*rows, author=author)["reviewers"]), ["claude", "codex"])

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
        self.assertEqual(decide(comment(), tier="high")["action"], "full")
        self.assertEqual(decide(comment(), head=NEXT, diff=NEXT)["action"], "delta")

    def test_a_base_update_with_other_changes_gets_a_fresh_full_review(self):
        moved = {"head": NEXT, "diff": NEXT, "merge": NEXT}
        result = decide(comment(), **moved)
        self.assertEqual((result["action"], result["rounds"], list(result["open"])), ("full", 1, ["1-1-claude-1"]))
        self.assertNotIn("previous", result)
        self.assertFalse(result["recorded"])
        # A rebase that leaves the patch alone has no provable delta either.
        self.assertEqual(decide(comment(), head=NEXT, merge=NEXT)["action"], "full")
        # The proven base update keeps its cheaper delta.
        update = plan(history([comment()]), "codex", "standard", "main", NEXT, DIFF, NEXT, f"{HEAD}:{BASE}")
        self.assertEqual((update["action"], update["previous"]), ("delta", HEAD))
        for changed in ({"base": "release"}, {"merge": None}, {"head": HEAD}):
            self.assertEqual(decide(comment(), **{**moved, **changed})["action"], "escalate")
        self.assertEqual(plan(history([comment()]), "claude", "standard", "main", NEXT, NEXT, NEXT)["action"], "escalate")
        marker = comment(body="<!-- fm-code-review-publishing v1 run=9-9 -->")
        self.assertEqual(decide(comment(), marker, **moved)["action"], "escalate")
        self.assertEqual(decide(*spent(CAP - 1), **moved)["action"], "full")
        self.assertEqual(decide(*spent(CAP), **moved)["reason"], SPENT)

    def test_tier_change_below_the_cap_gets_a_fresh_full_review(self):
        pair = [comment(family=f, tier="high") for f in ("codex", "claude")]
        for rows, tier, reviewers in (([comment()], "high", ["claude", "codex"]),
                                      (pair, "standard", ["claude"])):
            # The same patch, a later commit and a rebase all start over.
            for target in ({}, {"head": NEXT, "diff": NEXT},
                           {"head": NEXT, "diff": NEXT, "merge": NEXT}):
                with self.subTest(tier=tier, target=target):
                    result = decide(*rows, tier=tier, **target)
                    self.assertEqual((result["action"], result["rounds"], result["reviewers"]),
                                     ("full", 1, reviewers))
                    self.assertNotIn("previous", result)
                    self.assertFalse(result["recorded"])
            self.assertEqual(decide(*rows, tier=tier, base="release")["action"], "escalate")
            self.assertEqual(plan(history(rows), "claude", tier, "main", HEAD, DIFF, BASE)["action"],
                             "escalate")

    def test_open_blocker_survives_a_tier_change(self):
        first = comment()
        result = decide(first, tier="high")
        self.assertEqual((result["action"], list(result["open"])), ("full", ["1-1-claude-1"]))
        pair = [comment("2-2", family=f, tier="high") for f in ("codex", "claude")]
        result = decide(first, *pair, tier="high")
        self.assertEqual((result["action"], result["rounds"]), ("covered", 2))
        self.assertEqual(set(result["open"]), {"1-1-claude-1", "2-2-codex-1", "2-2-claude-1"})
        answers = [f"Answered {key}: tested" for key in result["open"]]
        self.assertFalse(decide(first, *pair, record("2-2", "\n".join(answers[1:])), tier="high")["recorded"])
        self.assertTrue(decide(first, *pair, record("2-2", "\n".join(answers)), tier="high")["recorded"])

    def test_tier_changes_spend_the_same_round_budget(self):
        pair = [comment("2-2", family=f, tier="high") for f in ("codex", "claude")]
        two = [comment(), *pair]
        self.assertEqual(decide(*two)["action"], "full")
        three = [*two, comment("3-3")]
        self.assertEqual((decide(*three)["action"], decide(*three)["rounds"]), ("covered", 3))
        self.assertEqual(decide(*spent(CAP - 1), tier="high")["action"], "full")
        result = decide(*spent(CAP), tier="high")
        self.assertEqual((result["action"], result["reason"]), ("escalate", SPENT))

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

    def test_a_run_that_holds_only_notes_is_clean(self):
        note = comment()
        note["body"] = note["body"].replace("blockers=1", "blockers=0")
        result = decide(note)
        self.assertEqual((result["action"], result["clean"], result["open"]), ("covered", True, {}))
        self.assertFalse(decide(comment())["clean"])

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

    def test_cap_requires_resolution(self):
        rounds = spent(CAP + 1)
        self.assertEqual(CAP, 10)
        self.assertEqual(decide(*rounds[:CAP - 1])["action"], "delta")
        self.assertEqual(decide(*rounds[:CAP], **at(CAP))["action"], "covered")
        self.assertEqual(decide(*rounds[:CAP])["reason"], SPENT)
        self.assertEqual(decide(*rounds, **at(CAP + 1))["reason"], "round limit exceeded")

    def test_unresolved_rounds_tell_the_author_to_step_back(self):
        for count in range(1, CAP + 1):
            with self.subTest(rounds=count):
                for target in ({}, at(count)):
                    self.assertEqual("step_back" in decide(*spent(count), **target), STEP_BACK <= count < CAP)
        answers = "\n".join(f"Answered {i}-2-claude-1: tested" for i in range(1, STEP_BACK + 1))
        ok = record(f"{STEP_BACK}-2", answers, diff=at(STEP_BACK)["diff"])
        ok["body"] = ok["body"].replace(HEAD, at(STEP_BACK)["head"])
        result = decide(*spent(STEP_BACK), ok, **at(STEP_BACK))
        self.assertTrue(result["recorded"])
        self.assertNotIn("step_back", result)

    def test_an_extension_adds_exactly_one_round_for_its_own_pr(self):
        rounds = spent(CAP + 1)
        capped, last = rounds[:CAP], rounds[CAP]
        self.assertEqual(decide(*capped)["reason"], SPENT)
        result = decide(*capped, extension())
        self.assertEqual((result["action"], result["rounds"], result["limit"], len(result["open"])),
                         ("delta", CAP, CAP + 1, CAP))
        self.assertEqual(decide(*capped, extension(), **at(CAP))["action"], "covered")
        result = decide(*capped, extension(), last, **at(CAP + 1))
        self.assertEqual((result["action"], result["rounds"], len(result["open"])), ("covered", CAP + 1, CAP + 1))
        # A repeated grant, such as one from a second host, is the same decision.
        for grants in ([extension()], [extension(), extension()],
                       [extension(), extension(pr=PR.replace("example/repo", "Example/Repo"))]):
            self.assertEqual(decide(*rounds, *grants)["reason"],
                             f"all {CAP + 1} review rounds used, 1 of them by owner extension")
        self.assertEqual(decide(*rounds, extension(), extension("extra-round-b"))["action"], "delta")
        for other in (extension(pr=PR + "0"), extension(pr=PR.replace("repo", "other")),
                      extension(author_association="NONE")):
            self.assertEqual(decide(*capped, other)["reason"], SPENT)
        with self.assertRaises(ValueError):
            decide(*capped, extension(body="<!-- fm-code-review-extension v1 decision=x -->"))

    def test_a_grant_spent_under_the_old_cap_adds_no_round(self):
        rounds = spent(CAP + 1)
        old = [*rounds[:3], extension(), *rounds[3:CAP]]
        self.assertEqual(decide(*old)["reason"], SPENT)
        self.assertEqual(decide(*old, extension())["reason"], SPENT)
        self.assertEqual(decide(*old, extension("extra-round-b"))["action"], "delta")
        for comments, why in ((old, "already granted"), (rounds[:CAP - 1], f"used {CAP - 1} of {CAP}")):
            with self.assertRaisesRegex(ValueError, why):
                grantable(comments, PR, "extra-round-a")
        grantable(old, PR, "extra-round-b")
        # A second host's unfinished publication is not a tenth round.
        marker = comment(body="<!-- fm-code-review-publishing v1 run=99-1 -->")
        self.assertEqual(decide(*rounds[:CAP - 1], marker)["action"], "escalate")
        with self.assertRaisesRegex(ValueError, f"used {CAP - 1} of {CAP}"):
            grantable([*rounds[:CAP - 1], marker], PR, "extra-round-b")
        self.assertFalse(any(extensions([*rounds[:CAP - 1], marker, extension()], PR).values()))
        # Nor is a high-tier run with one of its two reports.
        nine = [comment(f"{i}-2", family=f, tier="high") for i in range(1, CAP) for f in ("codex", "claude")]
        for i, row in enumerate(nine):
            row["body"] = row["body"].replace(HEAD, at(i // 2 + 1)["head"]).replace(DIFF, at(i // 2 + 1)["diff"])
        half = comment("99-1", family="codex", tier="high")
        self.assertEqual(decide(*nine, tier="high")["rounds"], CAP - 1)
        self.assertEqual(decide(*nine, half, tier="high")["action"], "escalate")
        with self.assertRaisesRegex(ValueError, f"used {CAP - 1} of {CAP}"):
            grantable([*nine, half], PR, "extra-round-b")
        grantable([*nine, half, comment("99-1", family="claude", tier="high")], PR, "extra-round-b")

    def test_an_extended_round_still_needs_every_answer_and_reviewer(self):
        rounds = spent(CAP + 1)
        capped, last, target = rounds[:CAP], rounds[CAP], at(CAP + 1)
        answers = [f"Answered {i}-2-claude-1: tested" for i in range(1, CAP + 2)]

        def recorded(lines):
            row = record(f"{CAP + 1}-2", "\n".join(lines), diff=target["diff"])
            row["body"] = row["body"].replace(HEAD, target["head"])
            return decide(*capped, extension(), last, row, **target)["recorded"]

        self.assertFalse(recorded(answers[:CAP]))
        self.assertFalse(recorded(answers[1:]))
        self.assertTrue(recorded(answers))
        half = spent(CAP + 1, tier="high")[CAP]
        self.assertEqual(decide(*capped, extension(), half, tier="high", **target)["action"], "escalate")

    def test_an_extension_covers_a_tier_change_at_the_cap(self):
        self.assertEqual(decide(*spent(CAP), tier="high")["action"], "escalate")
        result = decide(*spent(CAP), extension(), tier="high")
        self.assertEqual((result["action"], result["reviewers"], len(result["open"])),
                         ("full", ["claude", "codex"], CAP))

    def test_only_an_answer_that_approves_the_round_is_accepted(self):
        for words in ("Approve one extra round for PR 12. Keep all checks and hold deployment until they pass.",
                      "One extra round for 12 only", "Yes, allow one more review round for #12.",
                      f"Grant an additional round for {PR}"):
            with self.subTest(words=words):
                self.assertEqual(approval(decision(words), PR.replace("example", "Example"), "extra-round-a"), words)
        for words in ("Keep 12 held, services as they are", "No.", "Do not approve one extra round for PR 12.",
                      "Approve one extra round for PR 120.", "Approve one extra round for PR 13.",
                      "Approve two extra rounds for PR 12.", "One extra round for PR 12? No.",
                      "Approve one extra round for PR 12 if 13 lands.", "Arjun in T3: approve one extra round for PR 12.",
                      "Approve one extra round for PR 12, 13 and 14.", "Use that standing rule for capped reviews."):
            with self.subTest(words=words), self.assertRaises(ValueError):
                approval(decision(words), PR, "extra-round-a")
        # A button answer records labelled lines, and the store keeps the pick.
        words = "Captain answered this call through board.\nTask: extra-round-a\nAnswer: {0}\nChoice picked: {0}"
        yes, no = "One extra round for 12 only", "Keep 12 held"
        approval(decision(words.format(yes), chosen=yes), PR, "extra-round-a")
        with self.assertRaises(ValueError):
            approval(decision(words.format(no), chosen=no), PR, "extra-round-a")
        with self.assertRaises(ValueError):
            approval(decision(f"{no}.\nOriginal proposal:\nAnswer: {yes}", chosen=yes), PR, "extra-round-a")

    def test_only_a_closed_captain_decision_on_this_pr_is_accepted(self):
        older = decision()["task"]["body"]
        evidence = older.replace("answered", "reconciled").replace("Captain decision:", "Reconciliation evidence:")
        for row in (decision(kind="ship"), decision(state="queued"), decision(held=True),
                    decision(hold={"kind": "captain"}), decision(id="other"), decision(meta={}),
                    decision(meta=None), decision(body=None), decision(body="Owner: arjun"),
                    decision(body=evidence + older), decision(body=older.replace("one extra", "no extra")),
                    decision(mode="released"), decision(note="No link."),
                    decision(note=f"{PR}0"), decision(note=PR.replace("repo", "other")),
                    decision(note=f"{PR} and {PR.replace('repo', 'other')}")):
            with self.subTest(row=row), self.assertRaises((ValueError, AttributeError)):
                approval(row, PR, "extra-round-a")
        with self.assertRaises(ValueError):
            approval(decision(), PR.replace("repo", "other"), "extra-round-a")


if __name__ == "__main__":
    unittest.main()

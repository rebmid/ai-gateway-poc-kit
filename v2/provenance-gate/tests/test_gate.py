"""Tests for the fail-closed provenance gate. Run: python -m unittest discover -s v2/provenance-gate/tests -v"""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from gate import Commit, evaluate, model_allowed  # noqa: E402

APPROVED = ["gpt-5-mini", "gpt-6.*", "claude-*"]


def commit(sha="a" * 40, email="dev@example.com", key="copilot-dev-a"):
    return Commit(sha, email, {"AI-Gateway-Key": [key]} if key else {})


def row(sha, calls=3, models=("gpt-5-mini",), aliases=("gpt-5-mini",)):
    return {"Commit": sha, "KeyName": "copilot-dev-a", "Calls": calls, "Models": list(models), "Aliases": list(aliases)}


class GateTests(unittest.TestCase):
    def test_clean_commit_passes(self):
        c = commit()
        self.assertEqual(evaluate([c], [row(c.sha)], APPROVED), [])

    def test_missing_trailer_fails(self):
        c = commit(key="")
        v = evaluate([c], [], APPROVED)
        self.assertEqual([x.rule for x in v], ["missing-trailer"])

    def test_exempt_author_skips_trailer_rule(self):
        c = commit(key="", email="release-bot@example.com")
        self.assertEqual(evaluate([c], [], APPROVED, exempt_authors=["Release-Bot@example.com"]), [])

    def test_trailer_but_no_gateway_calls_fails(self):
        c = commit()
        v = evaluate([c], [], APPROVED)
        self.assertEqual([x.rule for x in v], ["no-gateway-evidence"])

    def test_zero_calls_row_counts_as_no_evidence(self):
        c = commit()
        v = evaluate([c], [row(c.sha, calls=0)], APPROVED)
        self.assertEqual([x.rule for x in v], ["no-gateway-evidence"])

    def test_no_evidence_allowed_when_switched_off(self):
        c = commit()
        self.assertEqual(evaluate([c], [], APPROVED, require_evidence=False), [])

    def test_unapproved_served_model_fails(self):
        c = commit()
        v = evaluate([c], [row(c.sha, models=("some-unapproved-model",))], APPROVED)
        self.assertEqual([x.rule for x in v], ["unapproved-model"])
        self.assertIn("some-unapproved-model", v[0].detail)

    def test_unapproved_alias_fails_even_if_served_model_is_approved(self):
        c = commit()
        v = evaluate([c], [row(c.sha, models=("gpt-5-mini",), aliases=("preview-model",))], APPROVED)
        self.assertEqual([x.rule for x in v], ["unapproved-model"])

    def test_pattern_match_is_case_insensitive(self):
        self.assertTrue(model_allowed("Claude-Sonnet-5-5", APPROVED))
        self.assertTrue(model_allowed("gpt-6.1-sol", APPROVED))
        self.assertFalse(model_allowed("gpt-4", APPROVED))

    def test_one_bad_commit_in_a_range_fails_the_range(self):
        good, bad = commit("1" * 40), commit("2" * 40, key="")
        v = evaluate([good, bad], [row(good.sha)], APPROVED)
        self.assertEqual([(x.commit, x.rule) for x in v], [("2" * 40, "missing-trailer")])


if __name__ == "__main__":
    unittest.main()

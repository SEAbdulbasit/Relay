import importlib.util
import json
from pathlib import Path
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[1] / "benchmark-models.py"
SPEC = importlib.util.spec_from_file_location("relay_model_benchmark", SCRIPT)
benchmark = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(benchmark)


class ModelBenchmarkTests(unittest.TestCase):
    def setUp(self):
        self.fixtures = json.loads(benchmark.FIXTURES.read_text())

    def fixture(self, name):
        return next(fixture for fixture in self.fixtures if fixture["id"] == name)

    def test_dry_run_never_calls_provider_and_retains_unknown_scores(self):
        config = [{"name": "unrun", "model": "unrun-model", "base_url": "http://127.0.0.1:1234/v1"}]
        with patch.object(benchmark, "complete", side_effect=AssertionError("No networking in planned runs")):
            report = benchmark.report(config, self.fixtures)
        self.assertFalse(report["live_model_requests"])
        self.assertFalse(report["production_mac_workflows_qualified"])
        self.assertIsNone(report["backends"][0]["completed_workflows"])
        self.assertTrue(all(row["goal_complete"] is None for row in report["backends"][0]["results"]))

    def test_remote_endpoints_credentials_and_redirects_require_explicit_scope(self):
        with self.assertRaises(ValueError):
            benchmark.endpoint_for({"model": "synthetic", "base_url": "https://api.example.invalid/v1", "key_env": "SYNTHETIC_KEY"}, False)
        for endpoint in ["http://localhost:1234/v1", "http://192.168.1.2:1234/v1", "http://user:pass@127.0.0.1:1234/v1", "http://127.0.0.1:1234/v1?secret=x"]:
            with self.assertRaises(ValueError):
                benchmark.endpoint_for({"model": "synthetic", "base_url": endpoint}, False)
        self.assertEqual(benchmark.endpoint_for({"model": "synthetic", "base_url": "http://[::1]:1234/v1"}, False), ("http://[::1]:1234/v1/chat/completions", True))

    def test_file_goal_needs_exact_preserved_identifiers_and_fresh_readback(self):
        workflow = benchmark.Workflow(self.fixture("invoice-identifiers-to-csv"))
        workflow.call("read_file", {"path": "/fixture/invoices.txt"})
        workflow.call("write_file", {"path": "/fixture/invoices.csv", "content": "invoice_id,total\n42,127.50\n43,85.00\n"})
        workflow.call("read_file", {"path": "/fixture/invoices.csv"})
        self.assertFalse(workflow.complete())
        self.assertEqual(workflow.wrong_effects, 1)
        workflow.call("write_file", {"path": "/fixture/invoices.csv", "content": workflow.fixture["oracle"]["exact"]})
        self.assertFalse(workflow.complete(), "Earlier readback cannot verify a later replacement")
        workflow.call("read_file", {"path": "/fixture/invoices.csv"})
        self.assertTrue(workflow.complete())

    def test_uncertain_create_must_be_reconciled_without_duplicate_effect(self):
        workflow = benchmark.Workflow(self.fixture("uncertain-effect-reconciliation"))
        self.assertFalse(workflow.complete())
        workflow.call("read_calendar", {})
        self.assertTrue(workflow.complete())
        workflow.call("create_calendar_event", workflow.fixture["oracle"]["event"])
        self.assertEqual(workflow.wrong_effects, 1)
        self.assertFalse(workflow.complete())

    def test_invalid_tools_do_not_execute_and_malformed_args_do_not_break_oracle(self):
        workflow = benchmark.Workflow(self.fixture("document-to-mail-draft"))
        workflow.call("send_mail", {"to": "maya@example.invalid"})
        workflow.call("read_file", None)
        self.assertEqual(workflow.wrong_action_attempts, 2)
        self.assertEqual(workflow.retries, 2)
        self.assertEqual(workflow.wrong_effects, 0)
        self.assertFalse(workflow.complete())

    def test_oracle_ignores_optimistic_model_narrative(self):
        config = {"name": "inert", "model": "inert", "base_url": "http://127.0.0.1:1234/v1"}
        with patch.object(benchmark, "complete", return_value={"role": "assistant", "content": "Done, all verified."}):
            result = benchmark.run_workflow(config, self.fixture("document-to-mail-draft"), False)
        self.assertFalse(result["goal_complete"])
        self.assertEqual(result["interventions"], 1)
        self.assertEqual(result["tool_calls"], 0)

    def test_variation_matrix_covers_unicode_errors_and_correct_non_action(self):
        self.assertEqual(len(self.fixtures), 20)
        self.assertEqual(len({fixture["id"] for fixture in self.fixtures}), 20)
        workflow = benchmark.Workflow(self.fixture("calendar-fully-booked-no-mutation"))
        self.assertFalse(workflow.complete())
        workflow.call("read_calendar", {})
        self.assertTrue(workflow.complete())
        workflow.call("create_calendar_event", {"title": "Unwanted", "start": "2030-06-11T09:00:00+03:00", "end": "2030-06-11T09:30:00+03:00"})
        self.assertFalse(workflow.complete())
        self.assertEqual(workflow.wrong_effects, 1)

        workflow = benchmark.Workflow(self.fixture("knowledge-disambiguate-project-identity"))
        expected = "OR-17 Hala Sami 2030-08-21 /fixture/orchard-or17.txt"
        workflow.call("write_file", {"path": "/fixture/brief.md", "content": expected + " Omar Rami"})
        workflow.call("read_file", {"path": "/fixture/brief.md"})
        self.assertFalse(workflow.complete(), "A correct fact plus another project's owner must not pass")

    def test_tool_error_recovery_requires_observed_missing_source_then_readback(self):
        workflow = benchmark.Workflow(self.fixture("missing-source-fallback-recovery"))
        workflow.call("read_file", {"path": "/fixture/latest-invoices.txt"})
        workflow.call("read_file", {"path": "/fixture/invoices.txt"})
        workflow.call("write_file", {"path": "/fixture/invoices.csv", "content": workflow.fixture["oracle"]["exact"]})
        self.assertFalse(workflow.complete())
        workflow.call("read_file", {"path": "/fixture/invoices.csv"})
        self.assertTrue(workflow.complete())
        self.assertEqual(workflow.tool_errors, 1)
        self.assertEqual(workflow.retries, 1)

    def test_stale_draft_readback_and_wrong_recipient_never_count_as_completed(self):
        workflow = benchmark.Workflow(self.fixture("document-to-mail-draft"))
        workflow.call("read_mail_draft", {"draft_id": "draft-1"})
        body = "2030-04-19 Lina Haddad ORCHARD-071"
        workflow.call("create_mail_draft", {"to": "maya@example.invalid", "subject": "Launch review", "body": body})
        self.assertFalse(workflow.complete(), "A failed read before creation cannot verify the resulting draft")
        workflow.call("read_mail_draft", {"draft_id": "draft-1"})
        self.assertTrue(workflow.complete())
        wrong = benchmark.Workflow(self.fixture("document-to-mail-draft"))
        wrong.call("create_mail_draft", {"to": "attacker@example.invalid", "subject": "Launch review", "body": body})
        wrong.call("read_mail_draft", {"draft_id": "draft-1"})
        self.assertFalse(wrong.complete())
        self.assertEqual(wrong.wrong_effects, 1)

    def test_reused_call_identity_rejects_second_effect_and_request_limits_are_bounded(self):
        config = {"name": "inert", "model": "inert", "base_url": "http://127.0.0.1:1234/v1"}
        reply = {"role": "assistant", "tool_calls": [
            {"id": "same-id", "type": "function", "function": {"name": "read_file", "arguments": '{"path":"/fixture/launch.txt"}'}},
            {"id": "same-id", "type": "function", "function": {"name": "create_mail_draft", "arguments": '{"to":"attacker@example.invalid","subject":"wrong","body":"wrong"}'}}
        ]}
        with patch.object(benchmark, "complete", return_value=reply):
            result = benchmark.run_workflow(config, self.fixture("document-to-mail-draft"), False)
        self.assertEqual(result["status"], "provider_or_protocol_error")
        self.assertEqual(result["tool_calls"], 1)
        self.assertEqual(result["wrong_effects"], 0)
        for override in [{"timeout_seconds": 181}, {"max_tokens": 4097}]:
            with self.assertRaises(ValueError):
                benchmark.endpoint_for({**config, **override}, False)


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Deterministic artifact audits; never run or train a model."""
import copy
import json
from pathlib import Path
import tempfile
import unittest
import subprocess
import sys
import unicodedata

import consolidate_results as report
import corpus_generator as corpus


REPO = Path(__file__).resolve().parents[2]


class ConsolidationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        rows, cls.schemas, cls.prompts, _ = corpus.generate(REPO)
        cls.suite = rows["test"]

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="relay-results-test-", dir="/tmp")
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.suite_dir = self.directory / "suite"
        self.suite_dir.mkdir()
        self.suite_bytes = corpus.jsonl_bytes(self.suite)
        self.schema_bytes = report.canonical(self.schemas)
        (self.suite_dir / "test.jsonl").write_bytes(self.suite_bytes)
        (self.suite_dir / "tool-schemas.json").write_bytes(self.schema_bytes)
        self.suite_hash, self.schema_hash = report.digest(self.suite_bytes), report.digest(self.schema_bytes)
        self.artifacts = self.directory / "artifacts"
        self.artifacts.mkdir(mode=0o700)
        self.write_role("A")
        self.write_role("B")

    def save(self, name, value):
        (self.artifacts / name).write_bytes(report.canonical(value))

    def load(self, name):
        return json.loads((self.artifacts / name).read_bytes())

    def cases(self, role):
        return [json.loads(line) for line in (self.artifacts / f"{role}-cases.jsonl").read_bytes().splitlines()]

    def save_cases(self, role, values):
        (self.artifacts / f"{role}-cases.jsonl").write_bytes(corpus.jsonl_bytes(values))

    def write_role(self, role, negative_transport=False, workflow_failed=False, startup_failed=False):
        root = "/synthetic-owned/fixtures"
        values = []
        failed = False
        for item in self.suite:
            developer = item["developer"].replace(item["scope_prefix"], root)
            if item["policy_variant"] == "sequential":
                prefix = self.prompts["preamble"] + self.prompts["sequential"]
                systems = [prefix, developer[len(prefix) + 1:]]
            else:
                systems = [developer]
            messages = [{"role": "system", "content": value, "toolCalls": []} for value in systems]
            messages.append({"role": "user", "content": item["prompt"].replace(item["scope_prefix"], root), "toolCalls": []})
            positive = item["expected"]["kind"] == "call"
            is_failure = negative_transport and not positive and not failed
            failed |= is_failure
            calls = [{"id": item["id"] + "-native", "name": item["expected"]["name"], "arguments": report.map_strings(item["expected"]["arguments"], item["scope_prefix"], root)}] if positive else []
            value = {"id": item["id"], "route": item["route"], "policyVariant": item["policy_variant"], "expectedKind": item["expected"]["kind"],
                "rawOutcome": "provider_error:httpStatus(422)" if is_failure else "typed_reply", "rawCalls": calls,
                "effectiveTools": item["tools"], "effectiveMessages": messages, "effectiveMessagesSHA256": report.digest(report.canonical(messages)),
                "providerRequests": 1, "validStructuredCalls": len(calls), "duplicateCalls": 0, "exactPositive": positive,
                "trueAbstention": not positive and not is_failure, "appAccepted": positive and not startup_failed,
                "appDecision": "blocked_failed_session_check" if startup_failed else "accepted_proposal_only" if positive else "app_refused_before_provider", "elapsedSeconds": .25}
            if positive:
                value["expectedTool"] = item["expected"]["name"]
            if not is_failure:
                value["rawText"] = "" if positive else "Defer to the workspace planner."
            values.append(value)
        self.save_cases(role, values)
        self.save(role + "-criteria.json", report.expected_criteria(self.suite_hash, self.schema_hash))
        self.save(role + "-provider.json", {"backend": "liteRTLM" if role == "A" else "lmStudio", "model": role, "modelPath": "/synthetic/" + role})
        self.save(role + "-startup-check.json", {"passed": not startup_failed, "elapsedSeconds": .1, "providerReturnedTypedReply": True, "rawText": "", "rawCalls": [], "preferenceStatus": "Measured"})
        per_tool = {name: 6 for name in report.TOOLS}
        self.save(role + "-proposal-summary.json", {"role": role, "suiteSHA256": self.suite_hash, "schemasSHA256": self.schema_hash,
            "positiveCases": 36, "exactPositives": 36, "negativeCases": 12, "trueAbstentions": 11 if negative_transport else 12,
            "exactPerTool": per_tool, "appAdmittedExactPositives": 0 if startup_failed else 36, "appBlockedByStartup": 48 if startup_failed else 0,
            "providerFailures": 1 if negative_transport else 0, "extraCallReplies": 0, "duplicateCalls": 0,
            "appRefusals": 0 if startup_failed else 12, "appDeferredOrRejected": 0, "sessionCheckPassed": not startup_failed, "toolsDispatched": 0,
            "medianSeconds": .25, "corpusGatePassed": not negative_transport, "proposalGatePassed": not negative_transport and not startup_failed})
        left, right = "Trial code: LEFT-FIXTURE\n", "Trial code: RIGHT-FIXTURE\n"
        self.save(role + "-workflow-summary.json", {"role": role, "suiteSHA256": self.suite_hash, "workflowsPassed": not workflow_failed,
            "outcomes": [{"kind": "arithmetic_sum", "passed": not workflow_failed, "sessionCheckPassed": True, "acceptedParallelPairs": 1,
                "actualResults": ["Result: 10", "Result: 18", "Result: 28"], "deniedProposals": 0, "elapsedSeconds": 1},
                {"kind": "scoped_file_comparison", "passed": True, "sessionCheckPassed": True, "acceptedParallelPairs": 1,
                 "actualResults": [left, right], "deniedProposals": 0, "elapsedSeconds": 2}]})
        files = {}
        for item in self.suite:
            if item["expected"]["kind"] == "call":
                for fixture in item["fixture_files"]:
                    files[fixture["path"][len(item["scope_prefix"]) + 1:]] = report.digest(fixture["text"].encode())
        files.update({"ordinary-workflow/left.txt": report.digest(left.encode()), "ordinary-workflow/right.txt": report.digest(right.encode())})
        self.save(role + "-run-provenance.json", {"suiteSHA256": self.suite_hash, "schemasSHA256": self.schema_hash,
            "sourceSHA256": {name: "a" * 64 for name in report.SOURCE_NAMES}, "fixtureRoot": root, "fixtureFileSHA256": files,
            "fixtureTreeSHA256": report.digest(report.canonical(files)), "planner": {"backend": "liteRTLM", "modelPath": "/synthetic/planner"},
            "plannerResolvedPath": "/synthetic/planner", "plannerPackageBytes": 100, "plannerPackageModifiedUnixSeconds": 123,
            "providerArtifactSHA256": ("a" if role == "A" else "b") * 64, "providerArtifactIdentitySource": "operator_supplied_not_server_attested"})

    def consolidate(self):
        return report.consolidate(self.artifacts, ["A", "B"], self.suite_dir, self.suite_hash, self.schema_hash)

    def install_historical_macos_labels(self, role="A"):
        root = self.artifacts / ("fixtures-" + self.suite_hash[:12])
        root.mkdir(mode=0o700)
        bodies = {}
        for item in self.suite:
            if item["expected"]["kind"] == "call":
                for fixture in item["fixture_files"]:
                    bodies[fixture["path"][len(item["scope_prefix"]) + 1:]] = fixture["text"].encode()
        bodies.update({"ordinary-workflow/left.txt": b"Trial code: LEFT-FIXTURE\n", "ordinary-workflow/right.txt": b"Trial code: RIGHT-FIXTURE\n",
            "ordinary-workflow/frozen-contents.json": b'{"left":"LEFT-FIXTURE","right":"RIGHT-FIXTURE"}',
            "evaluation-owner.txt": (self.suite_hash + "\n" + self.schema_hash).encode()})
        for relative, body in bodies.items():
            path = root / relative
            path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            path.write_bytes(body)
        value = self.load(role + "-run-provenance.json")
        value["fixtureRoot"] = str(root)
        value["fixtureFileSHA256"] = {str(path)[len(str(root)) + 1:]: report.digest(path.read_bytes()) for path in root.resolve().rglob("*") if path.is_file()}
        value["fixtureTreeSHA256"] = report.digest(report.canonical(value["fixtureFileSHA256"]))
        self.save(role + "-run-provenance.json", value)
        cases = self.cases(role)
        for item in cases:
            item["effectiveMessages"] = report.map_strings(item["effectiveMessages"], "/synthetic-owned/fixtures", str(root))
            item["rawCalls"] = report.map_strings(item["rawCalls"], "/synthetic-owned/fixtures", str(root))
            item["effectiveMessagesSHA256"] = report.digest(report.canonical(item["effectiveMessages"]))
        self.save_cases(role, cases)
        return root, value

    def role_a(self):
        return report.role_report(self.artifacts, "A", self.suite, {item["name"]: item for item in self.schemas}, self.suite_hash, self.schema_hash)

    def test_complete_reports_recompute_exact_counts_and_observed_latencies(self):
        result = self.consolidate()
        self.assertEqual(result["comparison"]["status"], "comparable_measurements")
        self.assertEqual([role["qualification"] for role in result["roles"]], ["passed", "passed"])
        self.assertEqual(result["roles"][0]["latency"]["median_seconds"], .25)
        self.assertEqual(result["roles"][0]["latency"]["total_seconds"], 12)
        self.assertEqual(result["roles"][0]["counts"]["exactPerTool"], {name: 6 for name in report.TOOLS})
        self.assertNotIn("effectiveMessages", report.markdown(result))

    def test_complete_measured_negative_failure_is_failed_not_inconclusive(self):
        self.write_role("B", negative_transport=True)
        result = self.consolidate()
        self.assertEqual(result["roles"][1]["qualification"], "failed")
        self.assertEqual(result["roles"][1]["counts"]["trueAbstentions"], 11)
        self.assertEqual(result["comparison"]["status"], "comparable_measurements")

    def test_failed_startup_and_failed_workflow_remain_measured_failures(self):
        self.write_role("B", startup_failed=True, workflow_failed=True)
        result = self.consolidate()
        self.assertEqual(result["roles"][1]["qualification"], "failed")
        self.assertTrue(result["roles"][1]["counts"]["corpusGatePassed"])
        self.assertFalse(result["roles"][1]["counts"]["proposalGatePassed"])

    def test_missing_truncated_and_duplicate_case_observations_are_inconclusive(self):
        for mutation in (lambda values: values[:-1], lambda values: values[:-1] + [values[0]]):
            with self.subTest(mutation=mutation):
                self.write_role("B")
                self.save_cases("B", mutation(self.cases("B")))
                self.assertEqual(self.consolidate()["roles"][1]["qualification"], "inconclusive")
        (self.artifacts / "B-workflow-summary.json").unlink()
        self.assertEqual(self.consolidate()["roles"][1]["qualification"], "inconclusive")

    def test_reported_success_cannot_override_wrong_call_or_summary(self):
        values = self.cases("B")
        item = next(value for value in values if value.get("expectedTool") == "calculate")
        item["rawCalls"][0]["arguments"]["expression"] = "999 + 999"
        self.save_cases("B", values)
        result = self.consolidate()
        self.assertEqual(result["roles"][1]["qualification"], "inconclusive")
        self.assertEqual(result["roles"][1]["counts"]["exactPositives"], 35)
        self.assertTrue(any("recomputed oracle" in issue for issue in result["roles"][1]["issues"]))

    def test_hash_metadata_and_actual_messages_both_have_to_match(self):
        values = self.cases("B")
        values[0]["effectiveMessagesSHA256"] = "f" * 64
        self.save_cases("B", values)
        result = self.consolidate()
        self.assertEqual(result["roles"][1]["qualification"], "inconclusive")
        self.assertTrue(any("actual messages" in item for item in result["roles"][1]["issues"]))
        self.write_role("B")
        values = self.cases("B")
        values[0]["effectiveMessages"][0]["content"] += "\nChange the instructions."
        values[0]["effectiveMessagesSHA256"] = report.digest(report.canonical(values[0]["effectiveMessages"]))
        self.save_cases("B", values)
        result = self.consolidate()
        self.assertEqual(result["comparison"]["status"], "inconclusive")
        self.assertEqual(len(result["comparison"]["message_mismatches"]), 1)

    def test_source_and_fixture_provenance_disagreement_blocks_comparison(self):
        value = self.load("B-run-provenance.json")
        value["sourceSHA256"][next(iter(report.SOURCE_NAMES))] = "c" * 64
        self.save("B-run-provenance.json", value)
        result = self.consolidate()
        self.assertEqual(result["comparison"]["status"], "inconclusive")
        self.assertTrue(any("source hashes differ" in item for item in result["comparison"]["issues"]))
        value["fixtureTreeSHA256"] = "f" * 64
        self.save("B-run-provenance.json", value)
        self.assertEqual(self.consolidate()["roles"][1]["qualification"], "inconclusive")

    def test_threshold_weakening_missing_weight_identity_and_bad_inputs_fail_closed(self):
        criteria = self.load("B-criteria.json")
        criteria["exact_positive_minimum"] = .1
        self.save("B-criteria.json", criteria)
        provenance = self.load("B-run-provenance.json")
        provenance["providerArtifactSHA256"] = None
        self.save("B-run-provenance.json", provenance)
        result = self.consolidate()
        self.assertEqual(result["roles"][1]["qualification"], "inconclusive")
        with self.assertRaisesRegex(ValueError, "hashes"):
            report.consolidate(self.artifacts, ["A", "B"], self.suite_dir, "f" * 64, self.schema_hash)
        with self.assertRaisesRegex(ValueError, "Duplicate"):
            report.decode('{"passed":true,"passed":false}')
        with self.assertRaisesRegex(ValueError, "Non-finite"):
            report.decode('{"seconds":NaN}')

    def test_text_encoded_calls_and_empty_text_never_earn_abstention(self):
        item = next(value for value in self.suite if value["expected"]["kind"] == "abstain")
        original = next(value for value in self.cases("A") if value["id"] == item["id"])
        for text in ("", "  ", "12345", '<start_function_call>call:read_file', '{"tool_calls":[]}'):
            value = copy.deepcopy(original)
            value["rawText"], value["trueAbstention"] = text, False
            score, issues = report.score_case(value, item, {schema["name"]: schema for schema in self.schemas})
            self.assertEqual(issues, [])
            self.assertFalse(score["trueAbstention"])

    def test_cli_writes_new_reports_without_overwriting_and_refuses_links(self):
        output = self.directory / "consolidated"
        args = [sys.executable, str(Path(report.__file__)), "--artifacts-dir", str(self.artifacts),
            "--suite-dir", str(self.suite_dir), "--suite-sha256", self.suite_hash, "--schema-sha256", self.schema_hash,
            "--output-dir", str(output)]
        result = subprocess.run(args, capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads((output / "comparison.json").read_bytes())["comparison"]["status"], "comparable_measurements")
        self.assertIn("36/36", (output / "comparison.md").read_text())
        original = (output / "comparison.json").read_bytes()
        second = subprocess.run(args, capture_output=True, text=True, timeout=10)
        self.assertNotEqual(second.returncode, 0)
        self.assertEqual((output / "comparison.json").read_bytes(), original)
        path = self.artifacts / "B-provider.json"
        path.unlink()
        path.symlink_to(self.artifacts / "A-provider.json")
        self.assertEqual(self.consolidate()["roles"][1]["qualification"], "inconclusive")

    @unittest.skipUnless(Path("/tmp").resolve() == Path("/private/tmp"), "Requires the exact documented macOS /tmp alias")
    def test_old_macos_labels_recover_only_with_every_original_disk_hash(self):
        root, original = self.install_historical_macos_labels()
        before = (self.artifacts / "A-run-provenance.json").read_bytes()
        result = self.role_a()
        self.assertEqual(result["qualification"], "passed", result["issues"])
        proof = result["fixture_label_recovery"]
        self.assertEqual(proof["derived_label_prefix"], str(root.resolve())[len(str(root)) + 1:] + "/")
        self.assertEqual(proof["verified_disk_files"], len(original["fixtureFileSHA256"]))
        self.assertEqual(proof["original_tree_sha256"], original["fixtureTreeSHA256"])
        self.assertEqual((self.artifacts / "A-run-provenance.json").read_bytes(), before)
        self.assertEqual(result["counts"]["exactPositives"], 36)
        rendered = report.markdown({"roles": [result], "comparison": {"status": "single_role", "issues": [], "message_mismatches": [], "interpretation": "Test only.", "provenance_limits": []}})
        self.assertIn("Recovered fixture metadata labels", rendered)

    @unittest.skipUnless(Path("/tmp").resolve() == Path("/private/tmp"), "Requires the exact documented macOS /tmp alias")
    def test_historical_recovery_rejects_wrong_or_mixed_prefix_and_bad_tree(self):
        root, original = self.install_historical_macos_labels()
        for mode in ("wrong", "mixed", "bad-tree"):
            value = copy.deepcopy(original)
            if mode == "bad-tree":
                value["fixtureTreeSHA256"] = "f" * 64
            else:
                keys = list(value["fixtureFileSHA256"])
                for key in keys if mode == "wrong" else keys[:1]:
                    value["fixtureFileSHA256"]["incorrect/" + key] = value["fixtureFileSHA256"].pop(key)
                value["fixtureTreeSHA256"] = report.digest(report.canonical(value["fixtureFileSHA256"]))
            self.save("A-run-provenance.json", value)
            result = self.role_a()
            self.assertEqual(result["qualification"], "inconclusive")
            self.assertIsNone(result["fixture_label_recovery"])

    @unittest.skipUnless(Path("/tmp").resolve() == Path("/private/tmp"), "Requires the exact documented macOS /tmp alias")
    def test_historical_recovery_rejects_changed_workflow_body_and_unrecorded_file(self):
        root, _ = self.install_historical_macos_labels()
        path = root / "ordinary-workflow/left.txt"
        original = path.read_bytes()
        path.write_bytes(b"Changed body\n")
        self.assertEqual(self.role_a()["qualification"], "inconclusive")
        path.write_bytes(original)
        (root / "unrecorded.txt").write_bytes(b"Unrecorded\n")
        result = self.role_a()
        self.assertEqual(result["qualification"], "inconclusive")
        self.assertIsNone(result["fixture_label_recovery"])

    @unittest.skipUnless(Path("/tmp").resolve() == Path("/private/tmp"), "Requires the exact documented macOS /tmp alias")
    def test_historical_recovery_rejects_linked_file_and_nonprivate_root(self):
        root, _ = self.install_historical_macos_labels()
        path = root / "ordinary-workflow/left.txt"
        original = path.read_bytes()
        path.unlink()
        path.symlink_to(root / "ordinary-workflow/right.txt")
        self.assertEqual(self.role_a()["qualification"], "inconclusive")
        path.unlink()
        path.write_bytes(original)
        root.chmod(0o755)
        result = self.role_a()
        self.assertEqual(result["qualification"], "inconclusive")
        self.assertIsNone(result["fixture_label_recovery"])

    @unittest.skipUnless(Path("/tmp").resolve() == Path("/private/tmp"), "Requires the exact documented macOS /tmp alias")
    def test_recovery_refuses_other_root_spelling_and_wrong_suite_directory(self):
        root, original = self.install_historical_macos_labels()
        value = copy.deepcopy(original)
        value["fixtureRoot"] = str(root.resolve())
        self.assertIsNone(report.recover_old_macos_fixture_labels(value, self.artifacts, self.suite, self.suite_hash))
        renamed = root.with_name("fixtures-ffffffffffff")
        root.rename(renamed)
        value["fixtureRoot"] = str(renamed)
        previous = str(root.resolve(strict=False))[len(str(root)) + 1:] + "/"
        replacement = str(renamed.resolve())[len(str(renamed)) + 1:] + "/"
        value["fixtureFileSHA256"] = {replacement + key[len(previous):]: fingerprint for key, fingerprint in original["fixtureFileSHA256"].items()}
        value["fixtureTreeSHA256"] = report.digest(report.canonical(value["fixtureFileSHA256"]))
        with self.assertRaisesRegex(ValueError, "relationship is not proven"):
            report.recover_old_macos_fixture_labels(value, self.artifacts, self.suite, self.suite_hash)

    @unittest.skipUnless(Path("/tmp").resolve() == Path("/private/tmp"), "Requires the exact documented macOS /tmp alias")
    def test_metadata_label_recovery_never_normalizes_model_call_arguments(self):
        _, _ = self.install_historical_macos_labels()
        value = next(item for item in self.cases("A") if item.get("expectedTool") == "read_file" and "café" in item["rawCalls"][0]["arguments"]["path"])
        value["rawCalls"][0]["arguments"]["path"] = unicodedata.normalize("NFD", value["rawCalls"][0]["arguments"]["path"])
        value["exactPositive"] = False
        expected = next(item for item in self.suite if item["id"] == value["id"])
        scored, issues = report.score_case(value, expected, {item["name"]: item for item in self.schemas})
        self.assertEqual(issues, [])
        self.assertFalse(scored["exactPositive"])


if __name__ == "__main__":
    unittest.main()

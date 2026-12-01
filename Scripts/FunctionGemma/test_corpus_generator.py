#!/usr/bin/env python3
"""Offline corpus contract checks. No inference, network or personal data."""
from collections import Counter
import copy
import json
from pathlib import Path
import re
import tempfile
import unittest

import corpus_generator as corpus


REPO = Path(__file__).resolve().parents[2]


class CorpusTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rows, cls.schemas, cls.prompts, cls.sources = corpus.generate(REPO)

    def test_frozen_case_mix_and_real_schema_arguments(self):
        self.assertEqual({key: len(value) for key, value in self.rows.items()}, {"train": 1800, "dev": 168, "test": 48})
        self.assertEqual(Counter(row["expected"].get("name") for row in self.rows["test"]), Counter({**{name: 6 for name in corpus.TOOLS}, None: 12}))
        self.assertEqual(len({row["family"] for row in self.rows["test"] if row["task"] == "abstain"}), 12)
        schemas = {schema["name"]: schema for schema in self.schemas}
        self.assertEqual(set(schemas), set(corpus.TOOLS))
        required = {"calculate": ["expression"], "list_apps": [], "read_file": ["path"], "list_files": ["path"], "search_files": ["query"], "open_app": ["app"]}
        for name, schema in schemas.items():
            self.assertEqual(schema["parameters"]["required"], required[name])
            self.assertIs(schema["parameters"]["additionalProperties"], False)
        for records in self.rows.values():
            for row in records:
                self.assertRegex(row["id"], r"^[A-Za-z0-9_-]{1,80}$")
                self.assertTrue(set(row["tools"]).issubset(schemas))
                if row["route"] == "independent_lane":
                    self.assertIn(len(row["tools"]), (1, 2))
                if row["expected"]["kind"] == "call":
                    expected = row["expected"]
                    self.assertIn(expected["name"], row["tools"])
                    self.assertEqual(set(expected["arguments"]), set(required[expected["name"]]))
                    self.assertTrue(all(isinstance(value, str) for value in expected["arguments"].values()))

    def test_deterministic_but_seed_changes_only_presentation_order(self):
        rows, schemas, prompts, sources = corpus.generate(REPO)
        self.assertEqual((rows, schemas, prompts, sources), (self.rows, self.schemas, self.prompts, self.sources))
        other, _, _, _ = corpus.generate(REPO, seed=91)
        self.assertNotEqual([r["id"] for r in self.rows["train"]], [r["id"] for r in other["train"]])
        for split in self.rows:
            actual = {row["id"]: (row["prompt"], row["expected"]) for row in self.rows[split]}
            self.assertEqual(actual, {row["id"]: (row["prompt"], row["expected"]) for row in other[split]})

    def test_real_heldout_phrases_and_values_are_disjoint(self):
        corpus.validate_splits(self.rows)
        damaged = copy.deepcopy(self.rows)
        train = next(row for row in damaged["train"] if row["task"] == "calculate")
        heldout = next(row for row in damaged["test"] if row["task"] == "calculate")
        # Different values and split labels must not hide template leakage.
        heldout["prompt"] = train["prompt"].replace(train["expected"]["arguments"]["expression"], heldout["expected"]["arguments"]["expression"])
        with self.assertRaisesRegex(ValueError, "Cross-split leakage"):
            corpus.validate_splits(damaged)

    def test_public_store_expressions_are_excluded_including_spacing(self):
        for split in ("train", "dev"):
            for row in self.rows[split]:
                if row["task"] == "calculate":
                    self.assertNotIn(re.sub(r"\s", "", row["expected"]["arguments"]["expression"]).replace("×", "*"), corpus.PUBLIC_ARITHMETIC)
        for value in ("7 + 3", "9\t* 2", "10+ 18"):
            damaged = copy.deepcopy(self.rows)
            target = next(row for row in damaged["dev"] if row["task"] == "calculate")
            target["expected"]["arguments"]["expression"] = value
            with self.assertRaisesRegex(ValueError, "public Store"):
                corpus.validate_splits(damaged)

    def test_native_training_messages_keep_dictionary_arguments_and_true_abstention(self):
        for split in ("train", "dev"):
            for row in self.rows[split]:
                exported = corpus.hf_row(row, self.schemas)
                self.assertEqual([message["role"] for message in exported["messages"]], ["developer", "user", "assistant"])
                self.assertEqual(exported["messages"][0]["content"], row["developer"])
                self.assertEqual(exported["messages"][1]["content"], row["prompt"])
                assistant = exported["messages"][-1]
                if row["expected"]["kind"] == "call":
                    self.assertEqual(len(assistant["tool_calls"]), 1)
                    self.assertEqual(assistant["tool_calls"][0]["function"]["arguments"], row["expected"]["arguments"])
                    self.assertIsInstance(assistant["tool_calls"][0]["function"]["arguments"], dict)
                else:
                    self.assertNotIn("tool_calls", assistant)
                    self.assertEqual(assistant["content"], corpus.ABSTENTION)
        self.assertTrue(all(row["route"] == "raw_negative" for row in self.rows["test"] if row["task"] == "abstain"))

    def test_menus_and_developer_policies_do_not_reveal_labels(self):
        for split, rows in self.rows.items():
            positive = [row for row in rows if row["expected"]["kind"] == "call"]
            menus = {frozenset(row["tools"]) for row in positive}
            policies = {row["developer"] for row in positive}
            for row in rows:
                self.assertIn(corpus.COMMON_POLICY, row["developer"])
                self.assertIn(len(row["tools"]), (1, 2))
                if row["expected"]["kind"] == "abstain":
                    self.assertIn(frozenset(row["tools"]), menus)
                    # Scope-only developer strings must occur with both labels;
                    # app inventory values vary, but policy and layout match.
                    if not row["known_apps"]:
                        self.assertIn(row["developer"], policies)
                    else:
                        self.assertEqual(set(row["tools"]), {"open_app", "list_apps"})

    def test_fixtures_are_synthetic_scoped_and_unicode_survives_json(self):
        for records in self.rows.values():
            for row in records:
                prefix = Path(row["scope_prefix"])
                self.assertTrue(str(prefix).startswith("/relay-synthetic/"))
                for path in row["scope_paths"] + row["fixture_directories"] + [item["path"] for item in row["fixture_files"]]:
                    self.assertTrue(Path(path).is_relative_to(prefix))
                self.assertEqual(json.loads(corpus.canonical(row)), row)
        strings = corpus.jsonl_bytes(self.rows["test"]).decode()
        self.assertIn("café", strings)
        self.assertIn("٠٠٧", strings)
        self.assertIn("9007199254740993", strings)
        self.assertIn("×", strings)

    def test_export_is_immutable_pins_sources_and_separates_heldout(self):
        with tempfile.TemporaryDirectory(prefix="relay-corpus-test-") as tmp:
            output = Path(tmp) / "new"
            manifest = corpus.write_corpus(REPO, output)
            self.assertEqual(manifest["fit_inputs_only"], ["training/train.jsonl", "training/valid.jsonl"])
            self.assertEqual((output / "tool-schemas.json").read_bytes(), (output / "holdout/tool-schemas.json").read_bytes())
            for name, metadata in manifest["files"].items():
                self.assertEqual(corpus.sha((output / name).read_bytes()), metadata["sha256"])
                self.assertEqual((output / name).stat().st_mode & 0o777, 0o600)
            for path, digest in manifest["source_files"].items():
                self.assertEqual(corpus.sha((REPO / path).read_bytes()), digest)
            exported = [json.loads(line) for line in (output / "training/train.jsonl").read_text().splitlines()]
            train_prompts = {row["messages"][1]["content"] for row in exported}
            self.assertTrue(train_prompts.isdisjoint({row["prompt"] for row in self.rows["test"]}))
            with self.assertRaises(FileExistsError):
                corpus.write_corpus(REPO, output)

    def test_schema_and_prompt_extraction_fail_closed_on_missing_contract(self):
        with tempfile.TemporaryDirectory(prefix="relay-corpus-contract-") as tmp:
            repo = Path(tmp)
            (repo / "Sources/Relay").mkdir(parents=True)
            (repo / "Sources/Relay/MacTools.swift").write_text("// no callable schemas\n")
            with self.assertRaisesRegex(ValueError, "schemas changed"):
                corpus.source_contract(repo)


if __name__ == "__main__":
    unittest.main()

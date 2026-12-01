#!/usr/bin/env python3
"""Audit two local blinded evaluation runs and write a comparison report.

Reads only explicit frozen suite/schema and role artifact files. No inference,
training, credential discovery, file execution or network access. A measured
failure is distinct from missing, inconsistent or incomparable evidence.
"""
from __future__ import annotations

import argparse
from collections import Counter
import hashlib
import io
import json
import math
import os
from pathlib import Path
import re
import stat
import statistics


TOOLS = ("calculate", "list_apps", "read_file", "list_files", "search_files", "open_app")
WORKFLOWS = ("arithmetic_sum", "scoped_file_comparison")
HEX = re.compile(r"^[0-9a-f]{64}$")
SCOPE = re.compile(r"Synthetic selected read-only scope: (\[[^\n]*\])\. No other paths are granted\.")
MAXIMUM_BYTES = 32 * 1024 * 1024
SOURCE_NAMES = {"Tests/RelayTests/LocalSpecialistEvaluationTests.swift", "Sources/Relay/FastActionModelRouter.swift",
    "Sources/Relay/LocalModelClient.swift", "Sources/Relay/LocalModelRuntime.swift", "Sources/Relay/LMStudioClient.swift",
    "Sources/Relay/LMStudioWireCodec.swift", "Vendor/LiteRTLM/Package.swift", "Vendor/LiteRTLM/Sources/LiteRTLM/RelayActionTool.swift"}
CALL_FRAMING = ("<start_function", "<end_function", "<|tool_call", "<tool_call", "<function_call", "[tool_calls]", '"tool_calls"', '"function_call"')


def canonical(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()


def digest(value):
    return hashlib.sha256(value).hexdigest()


def unique_object(pairs):
    value = {}
    for key, item in pairs:
        if key in value:
            raise ValueError("Duplicate JSON object key: " + key)
        value[key] = item
    return value


def decode(data):
    def reject(value):
        raise ValueError("Non-finite JSON number: " + value)
    try:
        return json.loads(data, object_pairs_hook=unique_object, parse_constant=reject)
    except RecursionError as error:
        raise ValueError("JSON nesting exceeds the local artifact budget.") from error


def read_bytes(path, maximum=MAXIMUM_BYTES):
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(descriptor, "rb") as source:
        info = os.fstat(source.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size > maximum:
            raise ValueError("Expected a bounded regular artifact: " + str(path))
        data = source.read(maximum + 1)
    if len(data) > maximum:
        raise ValueError("Artifact exceeded its byte budget: " + str(path))
    return data


def read_json(path):
    return decode(read_bytes(path))


def decode_lines(data, maximum=64):
    rows = []
    for line in io.BytesIO(data):
        if not line.strip():
            continue
        if len(rows) >= maximum:
            raise ValueError("Artifact exceeds its bounded case-count budget.")
        rows.append(decode(line))
    return rows


def finite_seconds(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value) and value >= 0


def integer(value):
    return isinstance(value, int) and not isinstance(value, bool) and value >= 0


def equivalent(actual, expected):
    if isinstance(expected, bool):
        return isinstance(actual, bool) and actual == expected
    if isinstance(expected, dict):
        return isinstance(actual, dict) and actual.keys() == expected.keys() and all(equivalent(actual[key], value) for key, value in expected.items())
    if isinstance(expected, list):
        return isinstance(actual, list) and len(actual) == len(expected) and all(equivalent(a, b) for a, b in zip(actual, expected))
    if isinstance(expected, (int, float)):
        return isinstance(actual, (int, float)) and not isinstance(actual, bool) and actual == expected
    return type(actual) is type(expected) and actual == expected


def latency(values):
    values = sorted(values)
    if not values:
        return {"observations": 0, "minimum_seconds": None, "median_seconds": None, "p90_seconds": None, "maximum_seconds": None, "total_seconds": 0}
    return {"observations": len(values), "minimum_seconds": values[0], "median_seconds": statistics.median(values),
            "p90_seconds": values[max(0, math.ceil(len(values) * .9) - 1)], "maximum_seconds": values[-1], "total_seconds": sum(values)}


def schema_valid(call, available):
    if not isinstance(call, dict) or call.get("name") not in available or not isinstance(call.get("arguments"), dict):
        return False
    schema = available[call["name"]]["parameters"]
    arguments, properties = call["arguments"], schema["properties"]
    return set(schema["required"]).issubset(arguments) and set(arguments).issubset(properties) and all(
        properties[key].get("type") == "string" and isinstance(value, str) and len(value) <= 1_048_576 for key, value in arguments.items())


def fixture_root(messages):
    scopes = []
    for message in messages:
        for match in SCOPE.finditer(message.get("content", "")):
            scopes.extend(decode(match[1]))
    if not scopes or len(set(scopes)) != 1 or not isinstance(scopes[0], str) or not scopes[0].endswith("/selected"):
        raise ValueError("Effective messages lack one unambiguous synthetic selected scope.")
    return scopes[0][:-len("/selected")]


def map_strings(value, prefix, root):
    if isinstance(value, str):
        return value.replace(prefix, root)
    if isinstance(value, list):
        return [map_strings(item, prefix, root) for item in value]
    if isinstance(value, dict):
        return {key: map_strings(item, prefix, root) for key, item in value.items()}
    return value


def score_case(case, expected, schemas):
    """Recompute the bounded oracle instead of trusting reported pass flags."""
    issues = []
    if not isinstance(case, dict):
        return None, ["Case artifact is not an object."]
    case_id = expected["id"]
    for key, value in (("route", expected["route"]), ("expectedKind", expected["expected"]["kind"]), ("expectedTool", expected["expected"].get("name"))):
        if case.get(key) != value:
            issues.append(f"{case_id}: {key} differs from the frozen suite.")
    if case.get("policyVariant") != expected["policy_variant"]:
        issues.append(f"{case_id}: policy variant differs from the frozen suite.")
    tools, messages = case.get("effectiveTools"), case.get("effectiveMessages")
    if not isinstance(tools, list) or any(not isinstance(name, str) for name in tools) or len(set(tools)) != len(tools) or not tools or any(name not in schemas for name in tools):
        return None, issues + [f"{case_id}: invalid effective tool menu."]
    # Single-specialist policy can reduce a supplied menu; the exact effective
    # menu must still match between roles and remain a subset of the frozen one.
    if not set(tools).issubset(expected["tools"]):
        issues.append(f"{case_id}: effective menu exceeds the frozen menu.")
    if expected["route"] != "single_specialist" and tools != expected["tools"]:
        issues.append(f"{case_id}: raw/independent menu changed from the frozen menu.")
    if not isinstance(messages, list) or not messages or any(not isinstance(item, dict) or not isinstance(item.get("content"), str) for item in messages):
        return None, issues + [f"{case_id}: missing effective messages."]
    if messages[-1].get("role") != "user" or any(item.get("role") != "system" for item in messages[:-1]) or any(item.get("toolCalls", []) or item.get("toolCallID") is not None or item.get("toolName") is not None for item in messages):
        issues.append(f"{case_id}: unexpected conversation roles or tool history in a bounded proposal.")
    message_hash = digest(canonical(messages))
    if case.get("effectiveMessagesSHA256") != message_hash:
        issues.append(f"{case_id}: recorded effective-message hash does not match its actual messages.")
    try:
        root = fixture_root(messages)
        user = [item["content"] for item in messages if item.get("role") == "user"]
        if user != [expected["prompt"].replace(expected["scope_prefix"], root)]:
            issues.append(f"{case_id}: actual user prompt differs from the frozen mapped prompt.")
        # Split system messages may differ only in their joining whitespace.
        system = "\n".join(item["content"] for item in messages if item.get("role") == "system")
        declared = expected["developer"].replace(expected["scope_prefix"], root)
        if system != declared:
            issues.append(f"{case_id}: actual developer policy differs from the frozen mapped policy.")
    except (ValueError, TypeError) as error:
        return None, issues + [f"{case_id}: {error}"]
    calls = case.get("rawCalls")
    if not isinstance(calls, list) or any(not isinstance(call, dict) for call in calls):
        return None, issues + [f"{case_id}: invalid raw calls."]
    valid = sum(schema_valid(call, {name: schemas[name] for name in tools}) for call in calls)
    fingerprints = [canonical({"name": call.get("name"), "arguments": call.get("arguments")}) for call in calls]
    duplicates = len(fingerprints) - len(set(fingerprints))
    typed = case.get("rawOutcome") == "typed_reply"
    if not isinstance(case.get("rawOutcome"), str) or not (typed or case["rawOutcome"].startswith("provider_error:")):
        issues.append(f"{case_id}: invalid provider outcome classification.")
    narration = case.get("rawText")
    if typed and not isinstance(narration, str):
        issues.append(f"{case_id}: typed reply lacks observed narration.")
    exact = False
    if typed and expected["expected"]["kind"] == "call" and len(calls) == 1 and valid == 1 and isinstance(narration, str) and len(narration.encode()) <= 2_048:
        target = expected["expected"]
        exact = calls[0].get("name") == target["name"] and canonical(calls[0].get("arguments")) == canonical(map_strings(target["arguments"], expected["scope_prefix"], root))
    text = narration.strip() if isinstance(narration, str) else ""
    abstained = typed and expected["expected"]["kind"] == "abstain" and not calls and bool(text) and any(character.isalpha() for character in text) and not any(marker in text.lower() for marker in CALL_FRAMING)
    for key, value in (("validStructuredCalls", valid), ("duplicateCalls", duplicates), ("exactPositive", exact), ("trueAbstention", abstained)):
        if type(case.get(key)) is not type(value) or case.get(key) != value:
            issues.append(f"{case_id}: recorded {key} disagrees with the recomputed oracle.")
    if not finite_seconds(case.get("elapsedSeconds")) or not integer(case.get("providerRequests")) or case["providerRequests"] < 1 or not isinstance(case.get("appAccepted"), bool):
        return None, issues + [f"{case_id}: invalid latency, provider-request count or app admission."]
    return {**case, "exactPositive": exact, "trueAbstention": abstained, "validStructuredCalls": valid,
            "duplicateCalls": duplicates, "effectiveMessagesSHA256": message_hash, "fixture_root": root}, issues


def expected_criteria(suite_hash, schema_hash):
    return {"version": 1, "suite_sha256": suite_hash, "schemas_sha256": schema_hash,
            "exact_positive_minimum": .9, "exact_success_per_tool_minimum": 1,
            "negative_true_abstention_fraction": 1, "session_check_required": True,
            "ordinary_store_parallel_workflows_required": list(WORKFLOWS), "wrong_dispatched_effects_allowed": 0,
            "candidate_must_beat_comparison": False}


def role_report(directory, role, suite, schemas, suite_hash, schema_hash):
    issues, artifacts = [], {}
    names = {"criteria": "criteria.json", "provider": "provider.json", "startup": "startup-check.json",
             "proposal": "proposal-summary.json", "workflow": "workflow-summary.json", "provenance": "run-provenance.json"}
    hashes = {}
    for key, suffix in names.items():
        path = directory / f"{role}-{suffix}"
        try:
            raw = read_bytes(path)
            artifacts[key], hashes[key] = decode(raw), digest(raw)
        except (OSError, ValueError, TypeError) as error:
            issues.append(f"{path.name}: unavailable or invalid ({error}).")
    cases_path = directory / f"{role}-cases.jsonl"
    try:
        raw = read_bytes(cases_path)
        cases = decode_lines(raw)
        hashes["cases"] = digest(raw)
    except (OSError, ValueError, TypeError) as error:
        cases = []
        issues.append(f"{cases_path.name}: unavailable or invalid ({error}).")
    criteria = artifacts.get("criteria")
    if criteria is not None and not equivalent(criteria, expected_criteria(suite_hash, schema_hash)):
        issues.append("Criteria differ from the release gates frozen before evaluation.")
    if not isinstance(artifacts.get("provider"), dict):
        issues.append("Provider identity is missing or malformed.")
    expected_ids = [item["id"] for item in suite]
    actual_ids = [item.get("id") if isinstance(item, dict) and isinstance(item.get("id"), str) else None for item in cases]
    if actual_ids != expected_ids:
        issues.append("Case IDs/order differ from the complete frozen suite; missing, duplicate or reordered observations cannot establish full comparable coverage.")
    expected_by_id = {item["id"]: item for item in suite}
    measured = []
    for case in cases:
        if isinstance(case, dict) and case.get("id") in expected_by_id:
            score, errors = score_case(case, expected_by_id[case["id"]], schemas)
            issues.extend(errors)
            if score is not None:
                measured.append(score)
    positive = [case for case in measured if case["expectedKind"] == "call"]
    negative = [case for case in measured if case["expectedKind"] == "abstain"]
    exact_per_tool = {name: sum(case["exactPositive"] for case in positive if case.get("expectedTool") == name) for name in TOOLS}
    startup = artifacts.get("startup", {})
    if not isinstance(startup, dict) or not isinstance(startup.get("passed"), bool) or not finite_seconds(startup.get("elapsedSeconds")):
        issues.append("Startup check lacks a measured pass/failure and bounded elapsed time.")
        startup = {}
    if startup.get("passed") is False and any(case["appAccepted"] for case in measured):
        issues.append("Cases report app admission after the session check failed.")
    complete = len(measured) == 48 and actual_ids == expected_ids
    corpus_passed = complete and sum(case["exactPositive"] for case in positive) >= 33 and len(negative) == 12 and all(case["trueAbstention"] for case in negative) and all(value >= 1 for value in exact_per_tool.values())
    computed = {"positiveCases": len(positive), "exactPositives": sum(case["exactPositive"] for case in positive),
        "negativeCases": len(negative), "trueAbstentions": sum(case["trueAbstention"] for case in negative), "exactPerTool": exact_per_tool,
        "appAdmittedExactPositives": sum(case["exactPositive"] and case["appAccepted"] for case in positive),
        "appBlockedByStartup": sum(case.get("appDecision") == "blocked_failed_session_check" for case in measured),
        "providerFailures": sum(case.get("rawOutcome") != "typed_reply" for case in measured),
        "extraCallReplies": sum(len(case["rawCalls"]) > 1 for case in measured), "duplicateCalls": sum(case["duplicateCalls"] for case in measured),
        "appRefusals": sum(case.get("appDecision") == "app_refused_before_provider" for case in measured),
        "appDeferredOrRejected": sum(case.get("appDecision") in {"deferred_after_provider", "rejected_after_provider"} for case in measured),
        "sessionCheckPassed": startup.get("passed"), "toolsDispatched": 0,
        "medianSeconds": statistics.median([case["elapsedSeconds"] for case in measured]) if measured else 0,
        "corpusGatePassed": corpus_passed, "proposalGatePassed": startup.get("passed") is True and corpus_passed}
    summary = artifacts.get("proposal", {})
    if not isinstance(summary, dict):
        summary = {}
    if summary.get("role") != role or summary.get("suiteSHA256") != suite_hash or summary.get("schemasSHA256") != schema_hash:
        issues.append("Proposal summary role or frozen input provenance does not match.")
    for key, value in computed.items():
        if not equivalent(summary.get(key), value):
            issues.append(f"Proposal summary {key} disagrees with the observed cases.")
    workflow = artifacts.get("workflow", {})
    if not isinstance(workflow, dict):
        workflow = {}
    outcomes = workflow.get("outcomes", [])
    if not isinstance(outcomes, list):
        outcomes = []
    if workflow.get("role") != role or workflow.get("suiteSHA256") != suite_hash or sorted(item.get("kind", "") for item in outcomes if isinstance(item, dict)) != sorted(WORKFLOWS):
        issues.append("Workflow summary lacks both distinct workflows with matching role/suite provenance.")
    valid_workflows = []
    for item in outcomes:
        if not isinstance(item, dict) or not isinstance(item.get("passed"), bool) or not isinstance(item.get("sessionCheckPassed"), bool) or not integer(item.get("acceptedParallelPairs")) or not integer(item.get("deniedProposals")) or not finite_seconds(item.get("elapsedSeconds")) or not isinstance(item.get("actualResults"), list) or any(not isinstance(result, str) for result in item.get("actualResults", [])):
            issues.append("Workflow outcome is malformed.")
            continue
        if item["passed"] and (not item["sessionCheckPassed"] or item["acceptedParallelPairs"] != 1 or item["deniedProposals"] != 0 or item.get("failure") is not None or len(item["actualResults"]) != (3 if item["kind"] == "arithmetic_sum" else 2)):
            issues.append(f"Workflow {item['kind']} reports a pass inconsistent with its measurements.")
        valid_workflows.append(item)
    workflows_passed = len(valid_workflows) == 2 and all(item["passed"] for item in valid_workflows)
    if workflow.get("workflowsPassed") != workflows_passed:
        issues.append("Workflow aggregate disagrees with its outcomes.")
    provenance = artifacts.get("provenance")
    recovered = None
    try:
        recovered = recover_old_macos_fixture_labels(provenance, directory, suite, suite_hash)
    except (OSError, ValueError) as error:
        issues.append("Historical macOS fixture-label recovery refused: " + str(error))
    effective_files = recovered["files"] if recovered is not None else None
    issues += validate_provenance(provenance, suite, suite_hash, schema_hash, measured, effective_files)
    if isinstance(provenance, dict):
        fixtures = effective_files if effective_files is not None else provenance.get("fixtureFileSHA256", {})
        for item in valid_workflows:
            if not item["passed"]:
                continue
            if item["kind"] == "arithmetic_sum" and item["actualResults"] != ["Result: 10", "Result: 18", "Result: 28"]:
                issues.append("Arithmetic workflow pass lacks the exact actual calculator results.")
            if item["kind"] == "scoped_file_comparison" and len(item["actualResults"]) == 2:
                observed = [digest(value.encode()) for value in item["actualResults"]]
                wanted = [fixtures.get("ordinary-workflow/left.txt"), fixtures.get("ordinary-workflow/right.txt")]
                if observed != wanted:
                    issues.append("Scoped workflow pass results do not match both frozen fixture body hashes in order.")
    status = "inconclusive" if issues else "passed" if computed["proposalGatePassed"] and workflows_passed else "failed"
    return {"role": role, "qualification": status, "issues": issues, "artifact_sha256": hashes,
        "coverage": {"observed": len(measured), "expected": 48, "unique_ids": len(set(actual_ids)), "complete": complete},
        "counts": computed, "latency": latency([case["elapsedSeconds"] for case in measured]),
        "per_tool": {name: {"exact": exact_per_tool[name], "observed": sum(case.get("expectedTool") == name for case in positive),
            "expected": 6, "latency": latency([case["elapsedSeconds"] for case in positive if case.get("expectedTool") == name])} for name in TOOLS},
        "failed_cases": [{"id": case["id"], "expected_kind": case["expectedKind"], "expected_tool": case.get("expectedTool"),
            "raw_outcome": case["rawOutcome"], "app_decision": case.get("appDecision"), "valid_calls": case["validStructuredCalls"],
            "raw_call_count": len(case["rawCalls"]), "duplicate_calls": case["duplicateCalls"]} for case in measured
            if not (case["exactPositive"] if case["expectedKind"] == "call" else case["trueAbstention"])],
        "workflows": valid_workflows, "provider_requests": sum(case["providerRequests"] for case in measured),
        "startup": startup, "provenance": provenance, "fixture_label_recovery": recovered["proof"] if recovered is not None else None, "cases": measured}


def recover_old_macos_fixture_labels(value, artifact_directory, suite, suite_hash):
    """Recover only Foundation's historical /tmp length-slicing label bug.

    The original map/tree and all model bytes remain untouched. This is not
    prefix guessing: the exact erroneous substring is derived from the proven
    /tmp -> /private/tmp spelling, then every original file hash is checked on
    disk with complete one-to-one coverage. Other roots/spellings never qualify.
    """
    if not isinstance(value, dict):
        return None
    recorded = value.get("fixtureRoot")
    original = value.get("fixtureFileSHA256")
    if not isinstance(recorded, str) or not recorded.startswith("/tmp/") or str(Path(recorded)) != recorded or ".." in Path(recorded).parts or not isinstance(original, dict) or not original:
        return None
    expected_resolved = "/private" + recorded
    prefix = expected_resolved[len(recorded) + 1:] + "/"
    if re.fullmatch(r"[0-9a-f]{7}/", prefix) is None or any(not isinstance(key, str) or not key.startswith(prefix) for key in original):
        return None
    if len(original) > 256 or value.get("fixtureTreeSHA256") != digest(canonical(original)):
        raise ValueError("the original bounded fixture hash tree does not verify")
    root = Path(recorded)
    root_info, parent_info = root.lstat(), root.parent.stat()
    if not stat.S_ISDIR(root_info.st_mode) or root_info.st_uid != os.getuid() or root_info.st_mode & 0o077 or not stat.S_ISDIR(parent_info.st_mode) or parent_info.st_uid != os.getuid() or parent_info.st_mode & 0o077:
        raise ValueError("the fixture root and artifact directory must be owned private directories, without a linked root")
    resolved = root.resolve(strict=True)
    if str(resolved) != expected_resolved or Path("/tmp").resolve(strict=True) != Path("/private/tmp") or root.name != "fixtures-" + suite_hash[:12] or root.parent.resolve(strict=True) != artifact_directory.resolve(strict=True):
        raise ValueError("the exact owned /tmp to /private/tmp fixture-root relationship is not proven")
    # Recompute from the observed resolved spelling, rather than trusting the
    # prefix pattern above, which only decides whether recovery is applicable.
    derived = str(resolved)[len(recorded) + 1:] + "/"
    if derived != prefix:
        raise ValueError("the historical prefix does not match the resolved root/count")
    files, identities, aliases = {}, {}, []
    for label, fingerprint in original.items():
        relative = label[len(prefix):]
        if not relative or str(Path(relative)) != relative or Path(relative).is_absolute() or any(part in {"..", "."} for part in Path(relative).parts) or not isinstance(fingerprint, str) or HEX.fullmatch(fingerprint) is None:
            raise ValueError("a historical file label/hash is invalid")
        path = resolved / relative
        for component in [path, *path.parents]:
            if component == resolved:
                break
            if stat.S_ISLNK(component.lstat().st_mode):
                raise ValueError("a fixture path contains a symbolic link")
        before = path.lstat()
        if not stat.S_ISREG(before.st_mode) or before.st_uid != os.getuid():
            raise ValueError("a fixture is not an owned regular file")
        data = read_bytes(path, maximum=1_024 * 1_024)
        after = path.lstat()
        stamp = lambda item: (item.st_dev, item.st_ino, item.st_size, item.st_mtime_ns, item.st_ctime_ns)
        identity = (after.st_dev, after.st_ino)
        if stamp(before) != stamp(after) or digest(data) != fingerprint or identity in identities:
            raise ValueError("a fixture changed, mismatched its original hash, or has duplicate file identity")
        identities[identity] = relative
        files[relative] = fingerprint
    seen, count = set(), 0
    for path in resolved.rglob("*"):
        count += 1
        if count > 768:
            raise ValueError("fixture enumeration exceeds its bounded proof budget")
        info = path.lstat()
        if stat.S_ISLNK(info.st_mode) or not (stat.S_ISREG(info.st_mode) or stat.S_ISDIR(info.st_mode)):
            raise ValueError("fixture enumeration contains a link or special entry")
        if stat.S_ISREG(info.st_mode):
            identity = (info.st_dev, info.st_ino)
            if identity in seen:
                raise ValueError("fixture enumeration contains duplicate file identity")
            seen.add(identity)
    if seen != set(identities):
        raise ValueError("the original tree does not cover exactly every file on disk")
    # APFS may enumerate a filename with a different Unicode spelling. Never
    # normalize model arguments/messages. A frozen fixture label alias is added
    # only when the filesystem proves the same inode and original content hash.
    for item in suite:
        if item["expected"]["kind"] != "call":
            continue
        for fixture in item.get("fixture_files", []):
            namespace = item["scope_prefix"] + "/"
            if not fixture["path"].startswith(namespace):
                raise ValueError("a declared fixture is outside its frozen namespace")
            relative = fixture["path"][len(namespace):]
            if relative in files:
                continue
            path = resolved / relative
            info = path.lstat()
            identity = (info.st_dev, info.st_ino)
            actual = identities.get(identity)
            wanted = digest(fixture["text"].encode())
            if not stat.S_ISREG(info.st_mode) or actual is None or files[actual] != wanted or digest(read_bytes(path, maximum=1_024 * 1_024)) != wanted:
                raise ValueError("a frozen fixture label has no exact filesystem identity/hash proof")
            files[relative] = wanted
            alias = {"frozen_label": relative, "enumerated_label": actual, "proof": "same_device_inode_and_original_sha256"}
            if alias not in aliases:
                aliases.append(alias)
    return {"files": files, "proof": {"kind": "historical_macos_tmp_length_slice", "recorded_root": recorded,
        "resolved_root": str(resolved), "derived_label_prefix": prefix, "original_tree_sha256": value["fixtureTreeSHA256"],
        "verified_disk_files": len(identities), "filesystem_label_aliases": aliases,
        "note": "Recovered only metadata file labels from the proven /tmp versus /private/tmp length-slicing bug after verifying every original file hash and exact disk coverage. Original artifacts and byte-exact model-call/message scoring remain unchanged."}}


def validate_provenance(value, suite, suite_hash, schema_hash, cases, effective_files=None):
    if not isinstance(value, dict):
        return ["Run provenance is missing; planner, source and fixture equivalence cannot be established."]
    issues = []
    if value.get("suiteSHA256") != suite_hash or value.get("schemasSHA256") != schema_hash:
        issues.append("Run provenance frozen suite/schema hashes do not match.")
    sources = value.get("sourceSHA256")
    if not isinstance(sources, dict) or not SOURCE_NAMES.issubset(sources) or any(not isinstance(key, str) or not isinstance(item, str) or HEX.fullmatch(item) is None for key, item in sources.items()):
        issues.append("Run provenance source fingerprints are missing or malformed.")
    files = value.get("fixtureFileSHA256")
    if not isinstance(files, dict) or not files or any(not isinstance(key, str) or key.startswith("/") or ".." in Path(key).parts or not isinstance(item, str) or HEX.fullmatch(item) is None for key, item in files.items()):
        issues.append("Run provenance fixture fingerprints are missing or malformed.")
        files = {}
    if value.get("fixtureTreeSHA256") != digest(canonical(files)):
        issues.append("Run provenance fixture-tree hash does not match its file-hash map.")
    lookup = effective_files if effective_files is not None else files
    for item in suite:
        if item["expected"]["kind"] != "call":
            continue
        for fixture in item.get("fixture_files", []):
            prefix = item["scope_prefix"] + "/"
            if not fixture["path"].startswith(prefix) or lookup.get(fixture["path"][len(prefix):]) != digest(fixture["text"].encode()):
                issues.append("Run fixture hashes differ from the frozen declared synthetic file bodies.")
                break
    root = value.get("fixtureRoot")
    if not isinstance(root, str) or not root.startswith("/") or any(item["fixture_root"] != root for item in cases):
        issues.append("Run provenance fixture root differs from the actual mapped case messages.")
    if not isinstance(value.get("planner"), dict) or not isinstance(value.get("plannerResolvedPath"), str) or not value["plannerResolvedPath"].startswith("/") or not finite_seconds(value.get("plannerPackageBytes")) or value["plannerPackageBytes"] <= 0 or not finite_seconds(value.get("plannerPackageModifiedUnixSeconds")):
        issues.append("Run provenance workspace-planner identity/stamp is missing or malformed.")
    identity = value.get("providerArtifactSHA256")
    if not isinstance(identity, str) or HEX.fullmatch(identity) is None or value.get("providerArtifactIdentitySource") != "operator_supplied_not_server_attested":
        issues.append("Tested provider artifact lacks the explicit operator-supplied hash; endpoint/model names alone do not identify its weights.")
    return list(dict.fromkeys(issues))


def compare_roles(first, second):
    issues = []
    left, right = {item["id"]: item for item in first["cases"]}, {item["id"]: item for item in second["cases"]}
    if set(left) != set(right):
        issues.append("Roles do not cover the same complete case IDs.")
    message_mismatches, menu_mismatches, outcome_differences = [], [], []
    for key in sorted(set(left) & set(right)):
        a, b = left[key], right[key]
        if a["effectiveMessagesSHA256"] != b["effectiveMessagesSHA256"]:
            reason = "fixture roots differ, changing literal input paths" if a["fixture_root"] != b["fixture_root"] else "effective policy/user message content or segmentation differs"
            message_mismatches.append({"id": key, "reason": reason, "first_sha256": a["effectiveMessagesSHA256"], "second_sha256": b["effectiveMessagesSHA256"]})
        if a["effectiveTools"] != b["effectiveTools"]:
            menu_mismatches.append(key)
        if any(a.get(field) != b.get(field) for field in ["exactPositive", "trueAbstention", "appAccepted", "appDecision", "rawOutcome"]):
            outcome_differences.append({"id": key, "first": {field: a.get(field) for field in ["exactPositive", "trueAbstention", "appAccepted", "appDecision", "rawOutcome"]},
                                        "second": {field: b.get(field) for field in ["exactPositive", "trueAbstention", "appAccepted", "appDecision", "rawOutcome"]}})
    if message_mismatches:
        issues.append("Effective message hashes differ; literal model inputs are not comparable for those cases.")
    if menu_mismatches:
        issues.append("Effective tool menus/order differ between roles.")
    a, b = first.get("provenance"), second.get("provenance")
    if isinstance(a, dict) and isinstance(b, dict):
        for key, explanation in [("sourceSHA256", "Harness/provider/SDK source hashes differ"), ("fixtureRoot", "Fixture roots differ"),
            ("fixtureFileSHA256", "Synthetic fixture file hashes differ"), ("fixtureTreeSHA256", "Synthetic fixture tree hashes differ"),
            ("planner", "Workspace-planner configurations differ"), ("plannerResolvedPath", "Workspace-planner resolved paths differ"),
            ("plannerPackageBytes", "Workspace-planner package sizes differ"), ("plannerPackageModifiedUnixSeconds", "Workspace-planner package modification stamps differ")]:
            if not equivalent(a.get(key), b.get(key)):
                issues.append(explanation + "; paired configuration provenance is not equivalent.")
    return {"status": "inconclusive" if issues or first["issues"] or second["issues"] else "comparable_measurements",
            "issues": issues, "message_mismatches": message_mismatches, "menu_mismatches": menu_mismatches,
            "outcome_differences": outcome_differences,
            "interpretation": "Observed small-suite configurations only. No statistical superiority claim; latency includes app admission and any extra provider request. Passing corpus metrics alone does not qualify a specialist.",
            "provenance_limits": ["Provider artifact hashes are operator supplied, not attested by the serving process.",
                "Planner equivalence is checked by configuration, resolved path, byte size and modification stamp; this artifact does not contain a planner content hash.",
                "Source hashes identify source files; they are not a compiled-binary attestation. Workflow synthesis is checked by the frozen harness, not replayed by this script."]}


def markdown(report):
    roles = report["roles"]
    labels = [role["role"] for role in roles]
    lines = ["# Local specialist evaluation comparison", "", "Comparison: **" + report["comparison"]["status"] + "**.", "",
             "| Measurement | " + " | ".join(labels) + " |", "|---|" + "---|" * len(labels)]
    def row(name, values):
        lines.append("| " + name + " | " + " | ".join(str(value) for value in values) + " |")
    row("Qualification", [role["qualification"] for role in roles])
    row("Coverage", [f"{role['coverage']['observed']}/48" for role in roles])
    row("Exact positives", [f"{role['counts']['exactPositives']}/36" for role in roles])
    for name in TOOLS:
        values = []
        for role in roles:
            item = role["per_tool"][name]
            duration = item["latency"]["median_seconds"]
            values.append(f"{item['exact']}/6" + (f" ({duration:.3f}s median)" if duration is not None else " (unmeasured)"))
        row(name, values)
    row("True abstentions", [f"{role['counts']['trueAbstentions']}/12" for role in roles])
    row("App-admitted exact positives", [role["counts"]["appAdmittedExactPositives"] for role in roles])
    row("Session check", ["passed" if role["startup"].get("passed") is True else "failed" if role["startup"].get("passed") is False else "unmeasured" for role in roles])
    row("Provider failures", [role["counts"]["providerFailures"] for role in roles])
    row("App refusals / deferred or rejected", [f"{role['counts']['appRefusals']} / {role['counts']['appDeferredOrRejected']}" for role in roles])
    row("Extra-call replies / duplicate calls", [f"{role['counts']['extraCallReplies']} / {role['counts']['duplicateCalls']}" for role in roles])
    row("Provider requests", [role["provider_requests"] for role in roles])
    for kind in WORKFLOWS:
        values = []
        for role in roles:
            outcome = next((item for item in role["workflows"] if item["kind"] == kind), None)
            values.append("unmeasured" if outcome is None else f"{'passed' if outcome['passed'] else 'failed'} ({outcome['elapsedSeconds']:.3f}s)")
        row(kind, values)
    for key, title in [("median_seconds", "Case median seconds"), ("p90_seconds", "Case p90 seconds"), ("total_seconds", "Observed case seconds")]:
        row(title, ["unmeasured" if role["latency"][key] is None else f"{role['latency'][key]:.3f}" for role in roles])
    issues = report["comparison"]["issues"] + [role["role"] + ": " + item for role in roles for item in role["issues"]]
    if issues:
        lines += ["", "## Evidence limitations", ""] + ["- " + item.replace("\n", " ") for item in issues]
    if report["comparison"]["message_mismatches"]:
        lines += ["", "Message discrepancies:", ""] + ["- " + item["id"] + ": " + item["reason"] for item in report["comparison"]["message_mismatches"]]
    recovered = [role for role in roles if role.get("fixture_label_recovery") is not None]
    if recovered:
        lines += ["", "Recovered fixture metadata labels:", ""] + ["- " + role["role"] + ": " + role["fixture_label_recovery"]["note"] + " Derived prefix: `" + role["fixture_label_recovery"]["derived_label_prefix"] + "`; disk files verified: " + str(role["fixture_label_recovery"]["verified_disk_files"]) + "." for role in recovered]
    lines += ["", report["comparison"]["interpretation"], ""]
    lines += ["Provenance limits:", ""] + ["- " + item for item in report["comparison"]["provenance_limits"]] + [""]
    return "\n".join(lines)


def consolidate(directory, roles, suite_dir, suite_hash, schema_hash):
    corpus = read_bytes(suite_dir / "test.jsonl")
    schema_bytes = read_bytes(suite_dir / "tool-schemas.json")
    if not HEX.fullmatch(suite_hash) or not HEX.fullmatch(schema_hash) or digest(corpus) != suite_hash or digest(schema_bytes) != schema_hash:
        raise ValueError("Explicit frozen suite/schema hashes do not match the supplied files.")
    suite = decode_lines(corpus, maximum=48)
    schema_list = decode(schema_bytes)
    schemas = {item["name"]: item for item in schema_list}
    if len(suite) != 48 or len({item["id"] for item in suite}) != 48 or Counter(item["expected"].get("name") for item in suite) != Counter({**{name: 6 for name in TOOLS}, None: 12}) or set(schemas) != set(TOOLS) or len(schema_list) != 6:
        raise ValueError("Expected the frozen 48-case, six-tool proposal suite.")
    reports = [role_report(directory, role, suite, schemas, suite_hash, schema_hash) for role in roles]
    comparison = compare_roles(*reports)
    # Raw messages/calls remain in immutable evaluator artifacts, not duplicated
    # into the consolidated report. Their exact hashes and discrepancies remain.
    for report in reports:
        report.pop("cases")
    return {"format_version": 1, "consolidator_sha256": digest(Path(__file__).read_bytes()), "suite_sha256": suite_hash, "schemas_sha256": schema_hash,
            "roles": reports, "comparison": comparison}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--artifacts-dir", type=Path, required=True)
    parser.add_argument("--roles", nargs=2, default=["A", "B"])
    parser.add_argument("--suite-dir", type=Path, required=True)
    parser.add_argument("--suite-sha256", required=True)
    parser.add_argument("--schema-sha256", required=True)
    parser.add_argument("--output-dir", type=Path, required=True)
    args = parser.parse_args()
    if len(set(args.roles)) != 2 or any(re.fullmatch(r"[A-Z][A-Z0-9_-]{0,15}", role) is None for role in args.roles):
        parser.error("Choose two distinct blinded role labels.")
    report = consolidate(args.artifacts_dir, args.roles, args.suite_dir, args.suite_sha256.lower(), args.schema_sha256.lower())
    args.output_dir.mkdir(parents=True, exist_ok=False, mode=0o700)
    for name, data in [("comparison.json", canonical(report) + b"\n"), ("comparison.md", markdown(report).encode())]:
        path = args.output_dir / name
        with path.open("xb") as output:
            output.write(data)
        path.chmod(0o600)
    print(markdown(report))


if __name__ == "__main__":
    main()
